//! 단일 소스 트랜스파일 — I/O 없는 순수 함수.
//!
//! 입력: 소스 문자열 + 파일 경로(확장자 감지용) + 옵션
//! 출력: 변환된 JS 코드 (allocator 소유, caller가 free)
//!
//! 용도:
//!   - main.zig의 CLI transpileFile에서 핵심 로직으로 사용
//!   - bundler에서 폴리필 Flow strip
//!   - 향후 NAPI 바인딩의 단일 파일 API

const std = @import("std");
const Scanner = @import("lexer/mod.zig").Scanner;
const Parser = @import("parser/parser.zig").Parser;
const ast_mod = @import("parser/ast.zig");
const Ast = ast_mod.Ast;
const ast_walk = @import("parser/ast_walk.zig");
const reference_walk = @import("semantic/reference_walk.zig");
const SemanticAnalyzer = @import("semantic/mod.zig").SemanticAnalyzer;
const SemanticSymbol = @import("semantic/symbol.zig").Symbol;
const ScopeId = @import("semantic/scope.zig").ScopeId;
const SemanticReference = @import("semantic/symbol.zig").Reference;
const Transformer = @import("transformer/transformer.zig").Transformer;
const es_helpers = @import("transformer/es_helpers.zig");
const runtime_helper_names = @import("runtime_helper_names.zig");
const url_path = @import("util/url_path.zig");
const TransformOptions = @import("transformer/transformer.zig").TransformOptions;
const BindingLite = @import("transformer/transformer.zig").BindingLite;
const Codegen = @import("codegen/codegen.zig").Codegen;
const cg_options = @import("codegen/options.zig");
const SourceMap = @import("codegen/sourcemap.zig");
const Mangler = @import("codegen/mod.zig").mangler;
const module_parser = @import("parser/module.zig");
const ts_auto_export = @import("parser/ts_auto_export.zig");
const qualified_type_name = @import("transformer/qualified_type_name.zig");
const LinkingMetadata = @import("bundler/domain/linking/linker.zig").LinkingMetadata;
const rt = @import("bundler/domain/emission/runtime/runtime_helpers.zig");
const Diagnostic = @import("diagnostic.zig").Diagnostic;
const OwnedDiagnostic = @import("diagnostic.zig").OwnedDiagnostic;
const string_list = @import("util/string_list.zig");
const runtime_port = @import("bundler/ports/runtime.zig");
const default_runtime = @import("bundler/mod.zig").bundler_core.default_runtime;
const transpile_options = @import("transpile/options.zig");

pub const StopAfter = transpile_options.StopAfter;
pub const TranspileOptions = transpile_options.TranspileOptions;
pub const ArtifactGeneratorRuntime = transpile_options.ArtifactGeneratorRuntime;
pub const ConfigOptionsDto = transpile_options.ConfigOptionsDto;
pub const TranspileOptionsDto = transpile_options.TranspileOptionsDto;
pub const AliasDto = transpile_options.AliasDto;
pub const ManualChunkDto = transpile_options.ManualChunkDto;
pub const LoaderDto = transpile_options.LoaderDto;
pub const MfConfigDto = transpile_options.MfConfigDto;
pub const validateMf = transpile_options.validateMf;
pub const applyTranspileSharedFields = transpile_options.applyTranspileSharedFields;
pub const optionsFromJson = transpile_options.optionsFromJson;

const SemanticRequirement = enum {
    none,
    bindings,
    full,
};

const SemanticPlanReason = enum {
    simple_ts_strip,
    disabled_by_env,
    stop_after_semantic,
    non_ts_source,
    flow_source,
    jsx_source,
    option_requires_transform_semantic,
    target_requires_downlevel,
    module_format_requires_semantic,
    ast_requires_runtime_transform,
    import_shape_requires_full_semantic,
    binding_shadow_requires_full_semantic,
    named_import_binding_elision,
};

const TransformPlan = struct {
    semantic: SemanticRequirement,
    reason: SemanticPlanReason,
    strip_types_only: bool = false,
};

/// `buildTransformPlan` 의 게이팅 입력. 각 플래그는 plan 분기에서 1회씩만 소비되므로,
/// 카테고리별로 묶어 둔다 (개별 tag 단위 정보가 필요해지면 분리).
const AstFacts = struct {
    /// `import_declaration` 노드 존재 여부. binding-lite elision 가능성 판정.
    has_import_declaration: bool = false,
    /// Declaration-level `import type` changes the source graph but must be
    /// absent from output before the standalone TypeScript path can reuse it.
    has_declaration_level_type_import: bool = false,
    /// Inline `type` specifiers are also erased from the runtime import graph.
    /// They require an exact output proof before the transform graph is reused.
    has_inline_type_import_specifier: bool = false,
    /// default / namespace import — binding-lite 는 named 만 다루므로 모두 full path 로 위임.
    has_non_named_import: bool = false,
    /// The legacy lenient source mode silently accepts TypeScript syntax. Its
    /// type-only subset can reuse the runtime graph; runtime-changing syntax is
    /// gated separately below.
    has_typescript_syntax: bool = false,
    /// class / private / decorator / TS runtime syntax / using — runtime transform needed.
    has_runtime_sensitive_syntax: bool = false,
    /// Runtime transforms whose graph edits are not certified for Flow-mode input yet.
    has_flow_runtime_syntax_without_complete_graph: bool = false,
    /// Runtime syntax whose edited graph is not certified in legacy JS parser mode.
    has_lenient_unhandled_runtime_syntax: bool = false,
    /// A const enum is safe only after every output reference is proven erased.
    has_lenient_const_enum_runtime_syntax: bool = false,
    /// Ambient string modules have no runtime semantic entries. Their entire
    /// source subtree must be erased before the lenient transform graph is used.
    has_lenient_ambient_string_module: bool = false,
    /// `declare namespace global` is also erased and skipped by the analyzer;
    /// admit it only after the edited AST proves the whole declaration absent.
    has_lenient_ambient_global_namespace: bool = false,
    /// Runtime syntax whose semantic edits still need the post-transform analyzer.
    has_unhandled_runtime_syntax: bool = false,
    /// Qualified metadata names with spellings the transform graph cannot yet
    /// split into exact base references and property names.
    has_unsupported_qualified_metadata_type_reference: bool = false,
};

pub const TranspileError = error{
    LoweringFailed,
    InvalidArtifactGeneratorRuntime,
    StaticInitializerDynamicScope,
    GeneratorNativeLexicalResume,
    GeneratorNativeLexicalNesting,
    ClassHeritageEval,
    ArrowPrivateDynamicScope,
    LoopDynamicScope,
    OutputExportsConflict,
    ParseError,
    SemanticError,
    TransformError,
    CodegenError,
    OutOfMemory,
};

/// Stable fallback for hosts without a rendered source diagnostic.
pub fn transpileErrorMessage(err: TranspileError) [:0]const u8 {
    return switch (err) {
        error.ParseError => "ParseError",
        error.SemanticError => "SemanticError",
        error.TransformError, error.LoweringFailed, error.InvalidArtifactGeneratorRuntime => "TransformError",
        error.StaticInitializerDynamicScope,
        error.ClassHeritageEval,
        error.LoopDynamicScope,
        error.GeneratorNativeLexicalResume,
        error.GeneratorNativeLexicalNesting,
        error.ArrowPrivateDynamicScope,
        error.OutputExportsConflict,
        => @import("rich_diagnostic.zig").describeFailure(err),
        error.CodegenError => "CodegenError",
        error.OutOfMemory => "OutOfMemory",
    };
}

/// 에러 발생 시 호출되는 콜백. scanner와 source가 유효한 동안 호출됨.
/// main.zig에서 코드 프레임 출력용으로 사용.
pub const ErrorCallback = *const fn (
    source: []const u8,
    file_path: []const u8,
    scanner: *const Scanner,
    errors: []const Diagnostic,
) void;

pub const TranspileResult = struct {
    /// 변환된 JS 코드. allocator 소유.
    code: []const u8,
    /// 소스맵 JSON (sourcemap=true일 때). allocator 소유. null이면 미생성.
    sourcemap: ?[]const u8 = null,
    /// 런타임 헬퍼 포함 여부
    has_helpers: bool = false,
    /// 시맨틱 에러 목록 (tsc 호환: codegen과 함께 반환).
    /// allocator 소유. 각 항목은 arena에서 복사된 OwnedDiagnostic.
    /// 파서 에러는 throw 경로라 여기 담기지 않는다 — on_error 콜백 참조.
    diagnostics: []const OwnedDiagnostic = &.{},
    /// 소스의 줄 시작 오프셋. diagnostics 렌더링에 필요.
    /// allocator 소유. diagnostics가 비었으면 비어 있을 수 있다.
    line_offsets: []const u32 = &.{},

    pub fn deinit(self: *TranspileResult, allocator: std.mem.Allocator) void {
        allocator.free(self.code);
        if (self.sourcemap) |sm| allocator.free(sm);
        for (self.diagnostics) |d| d.deinit(allocator);
        if (self.diagnostics.len > 0) allocator.free(self.diagnostics);
        if (self.line_offsets.len > 0) allocator.free(self.line_offsets);
    }
};

fn collectAstFacts(allocator: std.mem.Allocator, ast: *const Ast) error{OutOfMemory}!AstFacts {
    var facts: AstFacts = .{};

    for (ast.nodes.items) |node| {
        if (isLenientUnhandledRuntimeSyntax(ast, node)) {
            facts.has_lenient_unhandled_runtime_syntax = true;
        }
        if (std.mem.startsWith(u8, @tagName(node.tag), "ts_")) {
            facts.has_typescript_syntax = true;
        }
        switch (node.tag) {
            .import_declaration => {
                facts.has_import_declaration = true;
                const import_decl = module_parser.readImportDeclExtras(ast, node.data.extra);
                if (import_decl.is_type_only) facts.has_declaration_level_type_import = true;
                if (import_decl.specs_start <= ast.extra_data.items.len and
                    import_decl.specs_len <= ast.extra_data.items.len - import_decl.specs_start)
                {
                    var i: u32 = 0;
                    while (i < import_decl.specs_len) : (i += 1) {
                        const specifier_idx: ast_mod.NodeIndex = @fromBackingInt(
                            @intCast(ast.extra_data.items[import_decl.specs_start + i]),
                        );
                        if (specifier_idx.isNone() or @backingInt(specifier_idx) >= ast.nodes.items.len) continue;
                        const specifier = ast.getNode(specifier_idx);
                        if (specifier.tag == .import_specifier and
                            specifier.data.binary.flags == module_parser.SPEC_FLAG_TYPE_ONLY)
                        {
                            facts.has_inline_type_import_specifier = true;
                        }
                    }
                }
            },
            .import_default_specifier,
            .import_namespace_specifier,
            => facts.has_non_named_import = true,

            // Class lowering preserves source and generated binding identities in the edited graph.
            .class_declaration, .class_expression => {
                facts.has_runtime_sensitive_syntax = true;
            },

            // Private field/method lowering records source and generated identities
            // in the edited class graph, including TypeScript type-erasure mode.
            .private_identifier,
            .private_field_expression,
            => {
                facts.has_runtime_sensitive_syntax = true;
            },

            // Auto-accessor lowering records backing fields, generated getter/setter
            // scopes, and computed-key temporaries in the edited graph. Decorator
            // lowering also carries its generated identities in that same graph.
            .accessor_property => facts.has_runtime_sensitive_syntax = true,

            // Stage 3 and legacy decorator lowering record generated bindings,
            // references, and class/decorator scopes in the edited semantic graph.
            // Lenient TypeScript input can retain that graph when it has no other
            // graph-changing syntax such as erased ambient/type-only bindings.
            .decorator => {
                facts.has_runtime_sensitive_syntax = true;
            },

            // TypeScript enum lowering now records the emitted IIFE parameter
            // and initializer references in the edited semantic graph.
            .ts_enum_declaration => {
                facts.has_runtime_sensitive_syntax = true;
                facts.has_flow_runtime_syntax_without_complete_graph = true;
                const extra = node.data.extra;
                // A non-const ambient enum is erased by the transformer and
                // contributes no runtime binding to the emitted graph. Const
                // enums are admitted only after the output graph proves their
                // identity and name have no surviving binding or reference.
                // Every other nonzero/unknown flag stays on the analyzer path.
                const flags = if (extra < ast.extra_data.items.len and ast.extra_data.items.len - extra > 3)
                    ast.extra_data.items[extra + 3]
                else
                    std.math.maxInt(u32);
                if (flags == 1 or flags == 3) {
                    facts.has_lenient_const_enum_runtime_syntax = true;
                }
            },

            // Ordinary namespace IIFE parameters and exported binding edges are
            // tracked by SymbolId. A plain ambient namespace has an exact identifier
            // owner and namespace body; an ambient string module is admitted only
            // after its whole subtree is proven absent from the edited output graph.
            .ts_module_declaration => {
                facts.has_runtime_sensitive_syntax = true;
                facts.has_flow_runtime_syntax_without_complete_graph = true;
                const name_idx = node.data.binary.left;
                const name_is_valid = !name_idx.isNone() and @backingInt(name_idx) < ast.nodes.items.len;
                const name_node = if (name_is_valid) ast.getNode(name_idx) else undefined;
                const has_global_name = name_is_valid and name_node.tag == .binding_identifier and
                    std.mem.eql(u8, ast.getText(name_node.span), "global");
                const ambient_string_module = node.data.binary.flags == 1 and
                    name_is_valid and name_node.tag == .string_literal;
                const ambient_global_namespace = node.data.binary.flags == 1 and has_global_name;
                if (ambient_string_module) facts.has_lenient_ambient_string_module = true;
                if (ambient_global_namespace) facts.has_lenient_ambient_global_namespace = true;
            },

            // Import-equals is rewritten to a const declaration by the
            // transformer. Its binding and value references are retained in
            // the edited semantic graph, so it does not need post-transform
            // symbol reconstruction.
            .ts_import_equals_declaration => {
                facts.has_runtime_sensitive_syntax = true;
            },

            .ts_type_reference => {
                if (qualified_type_name.typeReferenceName(ast, node)) |name| {
                    if (std.mem.indexOfScalar(u8, name, '.') != null and
                        !(try qualified_type_name.isSimpleQualifiedPath(allocator, name)))
                    {
                        facts.has_unsupported_qualified_metadata_type_reference = true;
                    }
                } else if (std.mem.indexOfScalar(u8, ast.getText(node.span), '.') != null) {
                    facts.has_unsupported_qualified_metadata_type_reference = true;
                }
            },

            // `export = expr` preserves its value reference; lowering adds a global `module`
            // reference and an ordinary `.exports` property name.
            .ts_export_assignment => {
                facts.has_runtime_sensitive_syntax = true;
            },

            // `export as namespace` is erased and carries no runtime references or bindings.
            .ts_namespace_export_declaration => {
                facts.has_runtime_sensitive_syntax = true;
            },

            // Flow enum declaration and references have exact source SymbolIds;
            // codegen emits the declaration name through the same symbol-aware path.
            .flow_enum_declaration => {
                facts.has_runtime_sensitive_syntax = true;
            },

            // Flow component-with-ref adds the helper binding and call reference
            // to the same transform graph, including when its body lowers JSX.
            .flow_component_wrapper => {
                facts.has_runtime_sensitive_syntax = true;
            },

            .variable_declaration => {
                if (ast.variableDeclarationKind(node).isUsing()) {
                    facts.has_runtime_sensitive_syntax = true;
                    // using/await using lowering creates cleanup scopes,
                    // bindings, and helper references in the edited semantic
                    // graph. Typed .unknown input can therefore keep that graph
                    // just like .ts input; other unsupported lenient runtime
                    // syntax remains guarded by its own facts above.
                }
            },

            else => {},
        }
    }

    return facts;
}

/// The lenient const-enum retained-graph gate can accept a surviving ambient
/// external reference only with analyzer proof for that exact source node.
/// Collect that sideband only on inputs that may use the exception.
fn hasLenientAmbientConstEnum(ast: *const Ast) bool {
    for (ast.nodes.items) |node| {
        if (node.tag != .ts_enum_declaration) continue;
        const extra = node.data.extra;
        if (extra < ast.extra_data.items.len and ast.extra_data.items.len - extra > 3 and
            ast.extra_data.items[extra + 3] == 3) return true;
    }
    return false;
}

fn needsAmbientConstEnumExternalNodeProof(options: TranspileOptions, parser: *const Parser) bool {
    return options.minify_identifiers and parser.source_mode == .js_lenient and
        hasLenientAmbientConstEnum(&parser.ast);
}

/// A local const enum may be absent from the lenient analyzer's binding graph
/// while its output read remains a free identifier. Minified transform-graph
/// reuse needs exact source identity or unresolved-node evidence before detach.
fn needsLocalConstEnumExternalNodeProof(options: TranspileOptions, parser: *const Parser) bool {
    if (!options.minify_identifiers or parser.source_mode != .js_lenient or parser.is_flow) return false;
    for (parser.ast.nodes.items) |node| {
        if (node.tag != .ts_enum_declaration) continue;
        const extra = node.data.extra;
        if (extra < parser.ast.extra_data.items.len and parser.ast.extra_data.items.len - extra > 3 and
            parser.ast.extra_data.items[extra + 3] == 1) return true;
    }
    return false;
}

/// Erased imports inside an ambient namespace can leave a same-named free read
/// outside that namespace. Retaining the transform graph for that case needs
/// exact source-node evidence that the read was already unresolved.
fn needsLenientAmbientImportExternalNodeProof(options: TranspileOptions, parser: *const Parser) bool {
    if (!options.minify_identifiers or parser.source_mode != .js_lenient or parser.is_flow) return false;
    var has_ambient_namespace = false;
    var has_import = false;
    for (parser.ast.nodes.items) |node| {
        if (node.tag == .import_declaration or node.tag == .ts_import_equals_declaration) has_import = true;
        if (node.tag == .ts_module_declaration and node.data.binary.flags == 1) has_ambient_namespace = true;
        if (has_ambient_namespace and has_import) return true;
    }
    return false;
}

/// Runtime syntax that remains outside the audited transform-semantic graph in
/// lenient JavaScript mode. Keep this classifier shared by the source-fact gate
/// and the erased ambient-module containment proof below.
fn isLenientUnhandledRuntimeSyntax(ast: *const Ast, node: ast_mod.Node) bool {
    return switch (node.tag) {
        .ts_enum_declaration => blk: {
            const extra = node.data.extra;
            const flags = if (extra < ast.extra_data.items.len and ast.extra_data.items.len - extra > 3)
                ast.extra_data.items[extra + 3]
            else
                std.math.maxInt(u32);
            const is_plain_ambient_enum = flags == 2;
            break :blk flags != 0 and flags != 1 and flags != 3 and !is_plain_ambient_enum;
        },
        .ts_module_declaration => blk: {
            const name_idx = node.data.binary.left;
            const body_idx = node.data.binary.right;
            const name_is_valid = !name_idx.isNone() and @backingInt(name_idx) < ast.nodes.items.len;
            const name_node = if (name_is_valid) ast.getNode(name_idx) else undefined;
            const has_global_name = name_is_valid and name_node.tag == .binding_identifier and
                std.mem.eql(u8, ast.getText(name_node.span), "global");
            const plain_ambient_namespace = node.data.binary.flags == 1 and
                name_is_valid and name_node.tag == .binding_identifier and
                !has_global_name and
                !body_idx.isNone() and @backingInt(body_idx) < ast.nodes.items.len and
                (ast.getNode(body_idx).tag == .block_statement or
                    ast.getNode(body_idx).tag == .ts_module_declaration);
            const ambient_string_module = node.data.binary.flags == 1 and
                name_is_valid and name_node.tag == .string_literal;
            const ambient_global_namespace = node.data.binary.flags == 1 and has_global_name;
            break :blk (has_global_name and !ambient_global_namespace) or
                (node.data.binary.flags != 0 and !plain_ambient_namespace and
                    !ambient_string_module and !ambient_global_namespace);
        },
        .ts_import_equals_declaration,
        .ts_export_assignment,
        .ts_namespace_export_declaration,
        .flow_enum_declaration,
        .flow_component_wrapper,
        => true,
        else => false,
    };
}

fn isAmbientGlobalNamespaceDeclaration(ast: *const Ast, node: ast_mod.Node) bool {
    if (node.tag != .ts_module_declaration or node.data.binary.flags != 1) return false;
    const name_idx = node.data.binary.left;
    if (name_idx.isNone() or @backingInt(name_idx) >= ast.nodes.items.len) return false;
    const name_node = ast.getNode(name_idx);
    return name_node.tag == .binding_identifier and std.mem.eql(u8, ast.getText(name_node.span), "global");
}

// 한 함수 / 한 var 리스트 / 한 import 절에서 매칭되는 import 이름 수의 상한.
// 초과 시 scan 은 over-conservative 로 full route 를 택하고 mark 는 shadow 를 누락해도
// outer import 가 used 로 마킹되어 import 가 보존된다.
const binding_lite_max_shadows: usize = 64;

// default/namespace specifier 는 collectAstFacts 에서 has_non_named_import 로 잡혀
// buildTransformPlan 이 이미 full 로 라우팅하므로 여기서는 named 만 본다.
// import local 노드는 identifier_reference 로 태깅되므로 binding_identifier 필터에 자연히 빠진다.
// 함수 파라미터 / catch / block lexical shadow 는 binding-lite walker 가 scope-aware 로
// 처리한다. top-level shadow, `var` shadow, walker buffer overflow 처럼 declaration-order
// 또는 scope 의미가 애매한 케이스만 full 로 보낸다.
fn hasUnsupportedNamedImportLocalBindingShadow(ast: *const Ast) error{OutOfMemory}!bool {
    var names_buf: [binding_lite_max_shadows][]const u8 = undefined;
    var names_len: usize = 0;

    for (ast.nodes.items) |import_node| {
        if (import_node.tag != .import_declaration) continue;
        const import_decl = module_parser.readImportDeclExtras(ast, import_node.data.extra);
        if (import_decl.is_type_only) continue;
        var i: u32 = 0;
        while (i < import_decl.specs_len) : (i += 1) {
            const spec_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[import_decl.specs_start + i]));
            if (spec_idx.isNone()) continue;
            const spec = ast.getNode(spec_idx);
            if (spec.tag != .import_specifier) continue;
            if ((spec.data.binary.flags & module_parser.SPEC_FLAG_TYPE_ONLY) != 0) continue;

            const local_idx = spec.data.binary.right;
            if (local_idx.isNone()) continue;
            // barrel 파일 등 비현실적 import 수는 보수적으로 full route.
            if (names_len == names_buf.len) return true;
            names_buf[names_len] = ast.getText(ast.getNode(local_idx).span);
            names_len += 1;
        }
    }

    if (names_len == 0) return false;

    for (ast.nodes.items, 0..) |node, raw_idx| {
        if (node.tag != .program) continue;
        return scanForUnsupportedBindingLiteShadow(ast, @fromBackingInt(@intCast(raw_idx)), names_buf[0..names_len], 0, false, null);
    }
    return false;
}

// match_count 는 호출자가 누적한다. binding pattern 하나(=formal_parameters/catch param)
// 안에서는 fresh counter 로도 의미가 같지만, `var a, b, c` 처럼 한 var 리스트의
// 누적 shadow 수를 봐야 하는 경우엔 호출자가 같은 counter 를 재사용한다.
fn bindingPatternImportShadowOverflow(ast: *const Ast, idx: ast_mod.NodeIndex, names: []const []const u8, match_count: *usize) error{OutOfMemory}!bool {
    var it = try ast_walk.bindingIdentifiers(ast.allocator, ast, idx, .{ .cover_grammar_assignment = true });
    defer it.deinit();
    while (try it.next()) |leaf_idx| {
        const leaf = ast.getNode(leaf_idx);
        const name = ast.getText(leaf.span);
        if (string_list.contains(names, name)) {
            match_count.* += 1;
            if (match_count.* > binding_lite_max_shadows) return true;
        }
    }
    return false;
}

fn functionExpressionInnerName(ast: *const Ast, node: ast_mod.Node) ?[]const u8 {
    if (node.tag != .function_expression and node.tag != .function) return null;
    const name_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[node.data.extra]));
    if (name_idx.isNone()) return null;
    return ast.getText(ast.getNode(name_idx).span);
}

fn functionExpressionNameImportShadowOverflow(ast: *const Ast, node: ast_mod.Node, names: []const []const u8, match_count: *usize) bool {
    const name = functionExpressionInnerName(ast, node) orelse return false;
    if (string_list.contains(names, name)) {
        match_count.* += 1;
        if (match_count.* > binding_lite_max_shadows) return true;
    }
    return false;
}

// 함수 body 안에서 nested function/arrow 를 건너뛰며 non-lexical `var` 선언의 binding pattern 을
// 모두 방문한다. visitor 가 true 를 반환하면 즉시 abort. overflow 검사 / shadow 수집 두 사용처가
// 동일 트리 순회를 공유하도록 모은 헬퍼.
fn walkFunctionVarBindingPatterns(
    ast: *const Ast,
    idx: ast_mod.NodeIndex,
    ctx: anytype,
    comptime onBindingPattern: fn (@TypeOf(ctx), ast_mod.NodeIndex) error{OutOfMemory}!bool,
) error{OutOfMemory}!bool {
    // 반복 worklist(#4123): 깊은 좌결합 체인을 재귀로 내려가면 스택 오버플로우. scope state 가
    // 없어(function 경계 prune + var-decl 콜백 + else descend) 단순 NodeIndex 스택이면 충분.
    // comptime 콜백 + error 전파 때문에 walkPreorderIterative(비-erroring visit) 대신 inline.
    var stack: std.ArrayListUnmanaged(ast_mod.NodeIndex) = .empty;
    defer stack.deinit(ast.allocator);
    try stack.append(ast.allocator, idx);
    var child_buf: std.ArrayListUnmanaged(ast_mod.NodeIndex) = .empty;
    defer child_buf.deinit(ast.allocator);

    while (stack.pop()) |cur| {
        if (cur.isNone() or @backingInt(cur) >= ast.nodes.items.len) continue;
        const node = ast.getNode(cur);
        switch (node.tag) {
            // function/arrow scope 경계 — var 는 함수 밖으로 안 샘. prune(자식 안 봄).
            .function_declaration,
            .function_expression,
            .function,
            .arrow_function_expression,
            => continue,
            .variable_declaration => if (!ast.variableDeclarationKind(node).isLexical()) {
                const list_start = ast.extra_data.items[node.data.extra + 1];
                const list_len = ast.extra_data.items[node.data.extra + 2];
                var i: u32 = 0;
                while (i < list_len) : (i += 1) {
                    const decl_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[list_start + i]));
                    if (decl_idx.isNone()) continue;
                    const decl = ast.getNode(decl_idx);
                    if (decl.tag != .variable_declarator) continue;
                    if (try onBindingPattern(ctx, @fromBackingInt(@intCast(ast.extra_data.items[decl.data.extra])))) return true;
                }
                // var-decl 도 자식(init 등) 계속 descend — 아래 child push 로 (원본 fall-through).
            },
            else => {},
        }
        try ast_walk.collectChildrenInto(ast, node, &child_buf, ast.allocator);
        var i = child_buf.items.len;
        while (i > 0) {
            i -= 1;
            try stack.append(ast.allocator, child_buf.items[i]);
        }
    }
    return false;
}

fn scanVariableDeclarationForUnsupportedBindingLiteShadow(
    ast: *const Ast,
    node: ast_mod.Node,
    names: []const []const u8,
    scope_depth: usize,
    inside_function: bool,
    fn_shadow_count: ?*usize,
) error{OutOfMemory}!bool {
    const list_start = ast.extra_data.items[node.data.extra + 1];
    const list_len = ast.extra_data.items[node.data.extra + 2];
    // 함수 scope 안이면 호출자가 누적 카운터를 넘기고, 모듈 scope 면 statement 로컬 카운터로 폴백.
    // before snapshot 은 lex/non-lex top-level fallback 결정에 쓰는 statement-local 카운트를 분리해
    // 둔다 — 같은 함수의 다른 var statement 가 누적한 값을 자기 것으로 오인하지 않게.
    var local_count: usize = 0;
    const counter = fn_shadow_count orelse &local_count;
    const before = counter.*;
    var i: u32 = 0;
    while (i < list_len) : (i += 1) {
        const decl_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[list_start + i]));
        if (decl_idx.isNone()) continue;
        const decl = ast.getNode(decl_idx);
        if (decl.tag != .variable_declarator) continue;
        const binding_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[decl.data.extra]));
        if (try bindingPatternImportShadowOverflow(ast, binding_idx, names, counter)) return true;
        const init_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[decl.data.extra + 2]));
        if (try scanForUnsupportedBindingLiteShadow(ast, init_idx, names, scope_depth, inside_function, fn_shadow_count)) return true;
    }

    if (counter.* == before) return false;
    if (ast.variableDeclarationKind(node).isLexical()) return scope_depth == 0;
    return !inside_function;
}

/// scanForUnsupportedBindingLiteShadow 의 switch 가 tag 별로 특수 처리(=scope state 변경 또는
/// bespoke binding 검사)하는 노드인지. 이 노드들은 반복 평탄화에서 recursive scanForUnsupported
/// 로 위임한다(scope 중첩은 얕음). 그 외(generic expression 등)는 scanForUnsupported 가 곧
/// scanChildren(같은 state) 이므로 worklist 가 자식을 직접 push 해 평탄화.
///
/// ⚠️ 이 집합은 scanForUnsupportedBindingLiteShadow switch 의 **non-`else` arm 전부**와 정확히
/// 일치해야 한다. 빠지면(과거 .variable_declaration/.binding_identifier 누락) 그 노드가 generic
/// 으로 처리돼 top-level lexical shadow / binding-name 검사를 건너뛴다(→ `.bindings` 오판,
/// `import { Foo } from …; const Foo = 1` 가 full semantic 으로 안 올라감). 단위 테스트
/// "ambiguous or overflowing named import shadows keep full semantic" 가 drift 를 잡는다.
fn isScopeOrSpecialForBindingLite(tag: ast_mod.Node.Tag) bool {
    return switch (tag) {
        .program,
        .block_statement,
        .function_body,
        .formal_parameters,
        .catch_clause,
        .function_declaration,
        .function_expression,
        .function,
        .arrow_function_expression,
        .variable_declaration,
        .binding_identifier,
        => true,
        else => false,
    };
}

fn scanChildrenForUnsupportedBindingLiteShadow(
    ast: *const Ast,
    node: ast_mod.Node,
    names: []const []const u8,
    child_scope_depth: usize,
    inside_function: bool,
    fn_shadow_count: ?*usize,
) error{OutOfMemory}!bool {
    // 반복 worklist(#4123): 원본은 scanForUnsupported↔scanChildren 상호재귀라 깊은 좌결합 체인
    // (`+` 등, 같은 scope state)에서 스택 오버플로우였다(실측 — named-import + 40000항). generic
    // 노드는 scanForUnsupported(generic)=scanChildren(같은 state) 이므로 자식을 직접 push 해
    // 평탄화하고, scope/special 노드만 recursive scanForUnsupported 로 위임(scope 중첩=얕음).
    // worklist state(child_scope_depth/inside_function/fn_shadow_count)는 generic descent 내내
    // 불변이라 단순 NodeIndex 스택으로 충분(scope 노드는 자체 재귀로 state 재유도).
    const Push = struct {
        fn go(
            a: *const Ast,
            n: ast_mod.Node,
            st: *std.ArrayListUnmanaged(ast_mod.NodeIndex),
            cb: *std.ArrayListUnmanaged(ast_mod.NodeIndex),
        ) error{OutOfMemory}!void {
            try ast_walk.collectChildrenInto(a, n, cb, a.allocator);
            var i = cb.items.len; // 소스 순서 보존: 역순 push → LIFO pop 이 forward
            while (i > 0) {
                i -= 1;
                try st.append(a.allocator, cb.items[i]);
            }
        }
    };

    var stack: std.ArrayListUnmanaged(ast_mod.NodeIndex) = .empty;
    defer stack.deinit(ast.allocator);
    var child_buf: std.ArrayListUnmanaged(ast_mod.NodeIndex) = .empty;
    defer child_buf.deinit(ast.allocator);

    try Push.go(ast, node, &stack, &child_buf); // seed: node 의 직계 자식 (원본 순회 대상)

    while (stack.pop()) |cur| {
        if (cur.isNone() or @backingInt(cur) >= ast.nodes.items.len) continue;
        const cnode = ast.getNode(cur);
        if (isScopeOrSpecialForBindingLite(cnode.tag)) {
            if (try scanForUnsupportedBindingLiteShadow(ast, cur, names, child_scope_depth, inside_function, fn_shadow_count)) return true;
        } else {
            try Push.go(ast, cnode, &stack, &child_buf);
        }
    }
    return false;
}

// 함수/arrow scope 의 params + body 를 같은 카운터로 한 번씩만 순회. arrow 와 function 양쪽이 공유.
fn scanFunctionScopeParamsAndBody(
    ast: *const Ast,
    params_idx: ast_mod.NodeIndex,
    body_idx: ast_mod.NodeIndex,
    names: []const []const u8,
    scope_depth: usize,
    inside_function: bool,
    fn_shadow_count: *usize,
) error{OutOfMemory}!bool {
    if (try scanForUnsupportedBindingLiteShadow(ast, params_idx, names, scope_depth, inside_function, fn_shadow_count)) return true;
    return scanForUnsupportedBindingLiteShadow(ast, body_idx, names, scope_depth + 1, true, fn_shadow_count);
}

fn scanFunctionForUnsupportedBindingLiteShadow(
    ast: *const Ast,
    node: ast_mod.Node,
    names: []const []const u8,
    scope_depth: usize,
    inside_function: bool,
) error{OutOfMemory}!bool {
    const e = node.data.extra;
    // function_expression / function 의 extras[0] 은 inner-only self-name 이라 outer scope binding
    // 으로 스캔하면 안 되고 함수-스코프 카운터에만 누적한다. function_declaration 은 extras[0] 이
    // outer 에 노출되는 binding 이므로 일반 스캔 경로 (fn_shadow_count=null) 를 그대로 탄다.
    const is_function_expression = node.tag != .function_declaration;
    // 한 함수 scope 안에서 누적되는 shadow 수. 함수-식 self-name + params + body 안 var binding 합산.
    // BindingLite collector (markBindingLiteFunctionScope) 가 모으는 set 과 동일 — overflow 시 fallback.
    var fn_shadow_count: usize = 0;
    if (is_function_expression and functionExpressionNameImportShadowOverflow(ast, node, names, &fn_shadow_count)) return true;
    if (!is_function_expression and try scanForUnsupportedBindingLiteShadow(ast, @fromBackingInt(@intCast(ast.extra_data.items[e])), names, scope_depth, inside_function, null)) return true;
    return scanFunctionScopeParamsAndBody(
        ast,
        @fromBackingInt(@intCast(ast.extra_data.items[e + 1])),
        @fromBackingInt(@intCast(ast.extra_data.items[e + 2])),
        names,
        scope_depth,
        inside_function,
        &fn_shadow_count,
    );
}

fn scanForUnsupportedBindingLiteShadow(
    ast: *const Ast,
    idx: ast_mod.NodeIndex,
    names: []const []const u8,
    scope_depth: usize,
    inside_function: bool,
    fn_shadow_count: ?*usize,
) error{OutOfMemory}!bool {
    if (idx.isNone()) return false;
    const node = ast.getNode(idx);
    switch (node.tag) {
        // scope_depth: program 은 0, block/body 진입마다 +1. inside_function: function/arrow body
        // 이하 ancestry. 두 값을 함께 쓰는 이유는 scanVariableDeclarationForUnsupp 의 return 두 줄이
        // truth table — top-level lexical (lex && depth==0) 또는 모듈-스코프 var (!lex && !inside_function)
        // 만 import 를 가리는 fallback 조건이고, 함수 내 var 는 nearest function scope 에만 머물러 outer
        // use 를 안 가린다.
        .program => return scanChildrenForUnsupportedBindingLiteShadow(ast, node, names, 0, false, null),
        .block_statement => return scanChildrenForUnsupportedBindingLiteShadow(ast, node, names, scope_depth + 1, inside_function, fn_shadow_count),
        .function_body => return scanChildrenForUnsupportedBindingLiteShadow(ast, node, names, scope_depth + 1, true, fn_shadow_count),
        .formal_parameters => {
            var local_count: usize = 0;
            const counter = fn_shadow_count orelse &local_count;
            return bindingPatternImportShadowOverflow(ast, idx, names, counter);
        },
        .catch_clause => {
            // catch 매개변수는 catch block scope 에만 binding 되어 BindingLite 의 함수-scope shadow set
            // 에 합산되지 않는다. 단일 catch 안 overflow 만 별도 fresh counter 로 검사한다.
            var local_count: usize = 0;
            if (try bindingPatternImportShadowOverflow(ast, node.data.binary.left, names, &local_count)) return true;
            return scanForUnsupportedBindingLiteShadow(ast, node.data.binary.right, names, scope_depth + 1, inside_function, fn_shadow_count);
        },
        .function_declaration,
        .function_expression,
        .function,
        => return scanFunctionForUnsupportedBindingLiteShadow(ast, node, names, scope_depth, inside_function),
        .arrow_function_expression => {
            const e = node.data.extra;
            // arrow 도 자기 function scope 를 가지므로 새 카운터를 연다. function 과 같은 헬퍼 공유.
            var arrow_shadow_count: usize = 0;
            return scanFunctionScopeParamsAndBody(
                ast,
                @fromBackingInt(@intCast(ast.extra_data.items[e])),
                @fromBackingInt(@intCast(ast.extra_data.items[e + 1])),
                names,
                scope_depth,
                inside_function,
                &arrow_shadow_count,
            );
        },
        .variable_declaration => return scanVariableDeclarationForUnsupportedBindingLiteShadow(ast, node, names, scope_depth, inside_function, fn_shadow_count),
        .binding_identifier => return string_list.contains(names, ast.getText(node.span)),
        else => return scanChildrenForUnsupportedBindingLiteShadow(ast, node, names, scope_depth, inside_function, fn_shadow_count),
    }
}

fn optionsRequireTransformSemantic(options: TranspileOptions) bool {
    return options.artifact_generator_runtime != null or
        options.minify_identifiers or
        options.keep_names or
        options.minify_syntax or
        options.minify_whitespace or
        options.drop_console or
        options.drop_debugger or
        options.drop_labels.len > 0 or
        options.define.len > 0 or
        !options.use_define_for_class_fields or
        options.experimental_decorators or
        options.emit_decorator_metadata or
        options.react_refresh or
        options.react_refresh_hook_signatures;
}

/// The transform semantic editor carries identifier IDs, references, and output
/// scopes through JavaScript and TypeScript lowering paths whose semantic edits
/// are complete, including enum IIFEs and React Refresh registrations. Refresh
/// handles and hook signatures are added before `finishSemanticEdit`; their
/// component refs carry source SymbolIds and their runtime hooks are explicit
/// globals. Keep still-unhandled runtime-generating TS/Flow constructs outside
/// this graph until their edits are complete.
fn canMangleWithTransformSemantic(options: TranspileOptions, parser: *const Parser) bool {
    const facts = collectAstFacts(parser.allocator, &parser.ast) catch return false;
    return canMangleWithTransformFacts(options, parser, facts, false, false, false, false, false);
}

/// After transformation, admit an erased const enum only when its exact source
/// SymbolId has no binding or attached reference left in output. A surviving
/// local read may remain as an external reference only with an exact source
/// binding origin and no same-named output binding. A local enum without a
/// source SymbolId is safe only when its decoded name has no output binding or
/// reference. An ambient enum reference may survive only when the analyzer
/// classified that exact node as unresolved and its emitted name stays reserved.
fn canMangleWithTransformSemanticAfterEdit(
    options: TranspileOptions,
    parser: *const Parser,
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
) bool {
    return canMangleWithTransformSemanticAfterEditAndRuntimeImportEqualsProof(
        options,
        parser,
        transformer,
        root,
        null,
        null,
    );
}

fn canMangleWithTransformSemanticAfterEditAndRuntimeImportEqualsProof(
    options: TranspileOptions,
    parser: *const Parser,
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
    runtime_import_equals_graph_proof: ?bool,
    runtime_import_identity_snapshot: ?RuntimeImportIdentitySnapshot,
) bool {
    return canMangleWithTransformSemanticAfterEditWithTypeImportShadowSnapshot(
        options,
        parser,
        transformer,
        root,
        runtime_import_equals_graph_proof,
        runtime_import_identity_snapshot,
        null,
    );
}

fn canMangleWithTransformSemanticAfterEditWithTypeImportShadowSnapshot(
    options: TranspileOptions,
    parser: *const Parser,
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
    runtime_import_equals_graph_proof: ?bool,
    runtime_import_identity_snapshot: ?RuntimeImportIdentitySnapshot,
    type_import_shadow_snapshot: ?TypeImportShadowIdentitySnapshot,
) bool {
    const facts = collectAstFacts(parser.allocator, &parser.ast) catch return false;
    const may_admit_erased_const_enum = facts.has_lenient_const_enum_runtime_syntax and
        !facts.has_lenient_unhandled_runtime_syntax and
        constEnumIdentitiesAreAbsentOrExternalInOutput(transformer, root);
    const may_admit_erased_ambient_string_module = facts.has_lenient_ambient_string_module and
        erasedAmbientStringModuleContainsLenientGraphBlockers(transformer, root);
    const may_admit_erased_ambient_global_namespace = facts.has_lenient_ambient_global_namespace and
        !facts.has_lenient_unhandled_runtime_syntax and
        erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(transformer, root);
    const may_admit_erased_js_imports = parser.source_mode == .js_lenient and
        !parser.is_flow and facts.has_import_declaration and
        erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(transformer, root);
    const may_admit_erased_ts_type_imports = parser.source_mode == .ts and
        (facts.has_declaration_level_type_import or facts.has_inline_type_import_specifier) and
        ((onlyErasableTypeImports(&parser.ast) and
            erasedTypeImportDeclarationsHaveNoOutputSemanticFactsWithShadowSnapshot(
                transformer,
                root,
                type_import_shadow_snapshot,
            )) or
            (onlyErasableTypeImportsAndStableRuntimeImports(
                parser.allocator,
                &parser.ast,
                transformer.parser_node_count,
            ) and
                (!facts.has_declaration_level_type_import or
                    erasedTypeImportDeclarationsHaveNoOutputSemanticFactsWithShadowSnapshot(
                        transformer,
                        root,
                        type_import_shadow_snapshot,
                    )) and
                erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
                    transformer,
                    root,
                    runtime_import_identity_snapshot,
                ) and
                runtimeImportsHaveExactOutputIdentity(transformer, root, runtime_import_identity_snapshot)));
    const may_admit_erased_ambient_namespace_import_equals = parser.source_mode == .js_lenient and
        !parser.is_flow and facts.has_lenient_unhandled_runtime_syntax and
        erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(transformer, root);
    const may_admit_runtime_import_equals = parser.source_mode == .js_lenient and
        !parser.is_flow and facts.has_lenient_unhandled_runtime_syntax and
        (runtime_import_equals_graph_proof orelse
            runtimeImportEqualsBindingsHaveExactOutputIdentity(transformer, root));
    const can_mangle = canMangleWithTransformFacts(
        options,
        parser,
        facts,
        may_admit_erased_const_enum,
        may_admit_erased_ambient_string_module,
        may_admit_erased_ambient_global_namespace,
        may_admit_erased_js_imports or may_admit_erased_ts_type_imports,
        may_admit_erased_ambient_namespace_import_equals or may_admit_runtime_import_equals,
    );
    return can_mangle and (parser.source_mode != .ts or
        (!facts.has_declaration_level_type_import and !facts.has_inline_type_import_specifier) or
        may_admit_erased_ts_type_imports);
}

/// Reuse a transform graph for erased imports only after proving that none of
/// their exact identities or decoded local names survive in output. TypeScript
/// additionally has a narrow mixed case for fully erased type imports beside
/// separately declared plain named or side-effect runtime imports whose source
/// identities survive. Attributes on type-only declarations are safe only
/// after the exact post-transform erasure proof succeeds.
fn onlyErasableTypeImports(ast: *const Ast) bool {
    var found_import = false;
    for (ast.nodes.items) |node| {
        if (node.tag != .import_declaration) continue;
        found_import = true;
        if (node.data.extra >= ast.extra_data.items.len or
            ast.extra_data.items.len - node.data.extra < 6) return false;
        const import_decl = module_parser.readImportDeclExtras(ast, node.data.extra);
        const inline_type_only = importDeclarationHasOnlyInlineTypeSpecifiers(ast, import_decl);
        if ((!import_decl.is_type_only and
            !inline_type_only) or
            import_decl.phase != .none or
            (import_decl.attrs_len != 0 and !import_decl.is_type_only and !inline_type_only) or
            import_decl.attrs_start > ast.extra_data.items.len or
            import_decl.attrs_len > ast.extra_data.items.len - import_decl.attrs_start or
            import_decl.specs_len == 0 or import_decl.specs_start > ast.extra_data.items.len or
            import_decl.specs_len > ast.extra_data.items.len - import_decl.specs_start) return false;
    }
    return found_import;
}

/// A declaration-level type import may share a source file with plain
/// named/default/namespace runtime imports, unbound side-effect imports, or
/// inline type specifiers mixed into a value import. Import attributes are
/// allowed when the output identity proof verifies their exact AST nodes.
/// Unsupported shapes and import phases remain conservative.
fn onlyErasableTypeImportsAndStableRuntimeImports(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    source_count: u32,
) bool {
    if (source_count == 0 or source_count > ast.nodes.items.len) return false;
    var found_type_import = false;
    var found_runtime_import = false;
    for (ast.nodes.items[0..source_count]) |node| {
        if (node.tag != .import_declaration) continue;
        if (node.data.extra >= ast.extra_data.items.len or
            ast.extra_data.items.len - node.data.extra < 6) return false;
        const import_decl = module_parser.readImportDeclExtras(ast, node.data.extra);
        if (import_decl.phase != .none or
            import_decl.attrs_start > ast.extra_data.items.len or
            import_decl.attrs_len > ast.extra_data.items.len - import_decl.attrs_start or
            import_decl.specs_start > ast.extra_data.items.len or
            import_decl.specs_len > ast.extra_data.items.len - import_decl.specs_start) return false;

        if (import_decl.is_type_only) {
            if (import_decl.specs_len == 0) return false;
            found_type_import = true;
            continue;
        }
        if (importDeclarationHasOnlyInlineTypeSpecifiers(ast, import_decl)) {
            found_type_import = true;
            continue;
        }

        // Side-effect imports (including `import {} from`) have no local
        // semantic identity. The output proof still requires the exact
        // declaration and source literal to survive unchanged.
        if (import_decl.specs_len == 0) {
            found_runtime_import = true;
            continue;
        }
        var declaration_has_runtime_specifier = false;
        var i: u32 = 0;
        while (i < import_decl.specs_len) : (i += 1) {
            const spec_idx: ast_mod.NodeIndex = @fromBackingInt(
                @intCast(ast.extra_data.items[import_decl.specs_start + i]),
            );
            if (spec_idx.isNone() or @backingInt(spec_idx) >= ast.nodes.items.len) return false;
            const spec = ast.getNode(spec_idx);
            switch (spec.tag) {
                .import_specifier => {
                    if (spec.data.binary.flags == module_parser.SPEC_FLAG_TYPE_ONLY) {
                        found_type_import = true;
                        continue;
                    }
                    if (spec.data.binary.flags != 0 or spec.data.binary.left.isNone() or
                        spec.data.binary.right.isNone() or
                        @backingInt(spec.data.binary.left) >= ast.nodes.items.len or
                        @backingInt(spec.data.binary.right) >= ast.nodes.items.len) return false;
                    declaration_has_runtime_specifier = true;
                },
                .import_default_specifier, .import_namespace_specifier => {
                    if (!isValidSourceTextSpan(ast, spec.span)) return false;
                    declaration_has_runtime_specifier = true;
                },
                else => return false,
            }
        }
        found_runtime_import = found_runtime_import or declaration_has_runtime_specifier;
    }
    return found_type_import and found_runtime_import and importLocalNamesAreUnique(allocator, ast, source_count);
}

fn importLocalNamesAreUnique(allocator: std.mem.Allocator, ast: *const Ast, source_count: u32) bool {
    if (source_count == 0 or source_count > ast.nodes.items.len) return false;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(allocator);
    for (ast.nodes.items[0..source_count]) |node| {
        if (node.tag != .import_declaration) continue;
        if (node.data.extra >= ast.extra_data.items.len or ast.extra_data.items.len - node.data.extra < 6)
            return false;
        const import_decl = module_parser.readImportDeclExtras(ast, node.data.extra);
        if (import_decl.specs_start > ast.extra_data.items.len or
            import_decl.specs_len > ast.extra_data.items.len - import_decl.specs_start) return false;
        if (import_decl.specs_len == 0) continue;
        var i: u32 = 0;
        while (i < import_decl.specs_len) : (i += 1) {
            const spec_idx: ast_mod.NodeIndex = @fromBackingInt(
                @intCast(ast.extra_data.items[import_decl.specs_start + i]),
            );
            if (spec_idx.isNone() or @backingInt(spec_idx) >= ast.nodes.items.len) return false;
            const spec = ast.getNode(spec_idx);
            const local_span = switch (spec.tag) {
                .import_default_specifier, .import_namespace_specifier => spec.span,
                .import_specifier => blk: {
                    const local_idx = spec.data.binary.right;
                    if (local_idx.isNone() or @backingInt(local_idx) >= ast.nodes.items.len) return false;
                    const local = ast.getNode(local_idx);
                    if (local.tag != .identifier_reference) return false;
                    break :blk local.span;
                },
                else => return false,
            };
            if (!isValidSourceTextSpan(ast, local_span)) return false;
            const name = Scanner.decodeIdentifierEscapesAlloc(allocator, ast.getText(local_span)) catch return false;
            if (name.len == 0 or names.contains(name)) return false;
            names.put(allocator, name, {}) catch return false;
        }
    }
    return true;
}

const RuntimeImportSpecifierIdentity = struct {
    import_span: @import("lexer/token.zig").Span,
    specifier_index: ast_mod.NodeIndex,
    specifier_node: ast_mod.Node,
    imported_index: ?ast_mod.NodeIndex,
    imported_node: ?ast_mod.Node,
    local_index: ast_mod.NodeIndex,
    local_node: ast_mod.Node,
    symbol_id: u32,
    symbol_scope: @import("semantic/scope.zig").ScopeId,
    symbol_name: @import("lexer/token.zig").Span,
    symbol_declaration: @import("lexer/token.zig").Span,
};

const RuntimeImportDeclarationIdentity = struct {
    span: @import("lexer/token.zig").Span,
    source_index: ast_mod.NodeIndex,
    source_node: ast_mod.Node,
    attributes: []const RuntimeImportAttributeIdentity,
    specifiers: []const RuntimeImportSpecifierIdentity,
};

const RuntimeImportAttributeIdentity = struct {
    index: ast_mod.NodeIndex,
    node: ast_mod.Node,
    key_index: ast_mod.NodeIndex,
    key_node: ast_mod.Node,
    value_index: ast_mod.NodeIndex,
    value_node: ast_mod.Node,
};

const RuntimeImportReferenceIdentity = struct {
    reference: @import("semantic/symbol.zig").Reference,
    node: ast_mod.Node,
};

const RuntimeImportIdentitySnapshot = struct {
    declarations: []const RuntimeImportDeclarationIdentity,
    references: []const RuntimeImportReferenceIdentity,
    inline_type_specifiers: []const RuntimeImportSpecifierIdentity,
};

const TypeImportShadowIdentity = struct {
    name: []const u8,
    node_index: u32,
    node: ast_mod.Node,
    is_binding: bool,
    symbol_id: u32,
    symbol: SemanticSymbol,
    reference: ?SemanticReference,
};

const TypeImportShadowIdentitySnapshot = struct {
    identities: []const TypeImportShadowIdentity,
};

/// Capture source runtime bindings and value references that share a decoded
/// name with an erased type import. The transform proof later compares these
/// exact node, SymbolId, symbol metadata, and ScopeId identities before it
/// allows a same-name output occurrence to retain the semantic graph.
fn captureTypeImportShadowIdentitySnapshot(
    allocator: std.mem.Allocator,
    parser: *const Parser,
    analyzer: *const SemanticAnalyzer,
) error{OutOfMemory}!?TypeImportShadowIdentitySnapshot {
    const ast = &parser.ast;
    const source_count = @min(ast.nodes.items.len, analyzer.symbol_ids.items.len);
    if (source_count == 0) return null;

    var imported_names: std.StringHashMapUnmanaged(void) = .empty;
    defer imported_names.deinit(allocator);
    var imported_symbol_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer imported_symbol_ids.deinit(allocator);

    for (ast.nodes.items[0..source_count]) |node| {
        if (node.tag != .import_declaration) continue;
        if (node.data.extra >= ast.extra_data.items.len or ast.extra_data.items.len - node.data.extra < 6)
            return null;
        const import_decl = module_parser.readImportDeclExtras(ast, node.data.extra);
        if (import_decl.phase != .none or import_decl.specs_start > ast.extra_data.items.len or
            import_decl.specs_len > ast.extra_data.items.len - import_decl.specs_start) return null;
        if (import_decl.specs_len == 0) continue;

        var i: u32 = 0;
        while (i < import_decl.specs_len) : (i += 1) {
            const specifier_index: ast_mod.NodeIndex = @fromBackingInt(
                @intCast(ast.extra_data.items[import_decl.specs_start + i]),
            );
            if (specifier_index.isNone() or @backingInt(specifier_index) >= source_count) return null;
            const specifier = ast.getNode(specifier_index);
            const local_index, const local_node, const is_type_local = switch (specifier.tag) {
                .import_default_specifier, .import_namespace_specifier => .{
                    specifier_index,
                    specifier,
                    import_decl.is_type_only,
                },
                .import_specifier => blk: {
                    const flags = specifier.data.binary.flags;
                    if (flags != 0 and flags != module_parser.SPEC_FLAG_TYPE_ONLY) return null;
                    const local = specifier.data.binary.right;
                    if (local.isNone() or @backingInt(local) >= source_count) return null;
                    const local_node = ast.getNode(local);
                    if (local_node.tag != .identifier_reference) return null;
                    break :blk .{
                        local,
                        local_node,
                        import_decl.is_type_only or flags == module_parser.SPEC_FLAG_TYPE_ONLY,
                    };
                },
                else => return null,
            };
            if (!is_type_local) continue;
            if (!isValidSourceTextSpan(ast, local_node.span) or
                local_node.span.start < node.span.start or local_node.span.end > node.span.end) return null;
            const name = Scanner.decodeIdentifierEscapesAlloc(allocator, ast.getText(local_node.span)) catch return null;
            if (name.len == 0 or imported_names.contains(name)) return null;
            imported_names.put(allocator, name, {}) catch return error.OutOfMemory;

            const raw = @backingInt(local_index);
            if (raw >= analyzer.symbol_ids.items.len) return null;
            const symbol_id = analyzer.symbol_ids.items[raw] orelse return null;
            if (symbol_id >= analyzer.symbols.items.len or imported_symbol_ids.contains(symbol_id)) return null;
            const symbol = analyzer.symbols.items[symbol_id];
            if (symbol.kind != .import_binding or symbol.scope_id.isNone() or
                symbol.scope_id.toIndex() >= analyzer.scope_maps.items.len or
                symbol.name.start != local_node.span.start or symbol.name.end != local_node.span.end or
                symbol.declaration_span.start < node.span.start or
                symbol.declaration_span.end > node.span.end or
                symbol.declaration_span.end <= symbol.declaration_span.start or
                analyzer.scope_maps.items[symbol.scope_id.toIndex()].get(name) != @as(?usize, @intCast(symbol_id))) return null;
            imported_symbol_ids.put(allocator, symbol_id, {}) catch return error.OutOfMemory;
        }
    }
    if (imported_names.count() == 0) return null;

    var identities: std.ArrayListUnmanaged(TypeImportShadowIdentity) = .empty;
    defer identities.deinit(allocator);
    var seen_reference_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen_reference_nodes.deinit(allocator);

    for (ast.nodes.items[0..source_count], 0..) |node, raw| {
        if (node.tag != .binding_identifier or !isValidSourceTextSpan(ast, node.span)) continue;
        const name = Scanner.decodeIdentifierEscapesAlloc(allocator, ast.getText(node.span)) catch return null;
        if (!imported_names.contains(name)) continue;
        const symbol_id = analyzer.symbol_ids.items[raw] orelse continue;
        if (imported_symbol_ids.contains(symbol_id) or symbol_id >= analyzer.symbols.items.len) continue;
        const symbol = analyzer.symbols.items[symbol_id];
        if (symbol.kind == .import_binding or symbol.synthetic_kind != null or
            symbol.synthetic_owner_id != null or symbol.synthetic_name.len != 0 or
            symbol.scope_id.isNone() or symbol.scope_id.toIndex() >= analyzer.scope_maps.items.len or
            !isValidSourceTextSpan(ast, symbol.name) or !isValidSourceTextSpan(ast, symbol.declaration_span) or
            symbol.name.start != node.span.start or symbol.name.end != node.span.end or
            symbol.declaration_span.start > node.span.start or symbol.declaration_span.end < node.span.end or
            analyzer.scope_maps.items[symbol.scope_id.toIndex()].get(name) != @as(?usize, @intCast(symbol_id))) return null;
        identities.append(allocator, .{
            .name = name,
            .node_index = @intCast(raw),
            .node = node,
            .is_binding = true,
            .symbol_id = symbol_id,
            .symbol = symbol,
            .reference = null,
        }) catch return error.OutOfMemory;
    }

    for (analyzer.references.items) |reference| {
        if (!reference.isValueUse() or reference.node_index.isNone()) continue;
        const raw = @backingInt(reference.node_index);
        if (raw >= source_count or seen_reference_nodes.contains(raw)) continue;
        const node = ast.getNode(reference.node_index);
        if (node.tag != .identifier_reference or !isValidSourceTextSpan(ast, node.span)) continue;
        const name = Scanner.decodeIdentifierEscapesAlloc(allocator, ast.getText(node.span)) catch return null;
        if (!imported_names.contains(name)) continue;
        if (@backingInt(reference.symbol_id) >= analyzer.symbols.items.len or
            analyzer.symbol_ids.items[raw] != @as(?u32, @intCast(@backingInt(reference.symbol_id)))) return null;
        const symbol_id = @backingInt(reference.symbol_id);
        if (imported_symbol_ids.contains(symbol_id)) continue;
        const symbol = analyzer.symbols.items[symbol_id];
        if (symbol.kind == .import_binding or symbol.synthetic_kind != null or
            symbol.synthetic_owner_id != null or symbol.synthetic_name.len != 0 or
            symbol.scope_id.isNone() or symbol.scope_id.toIndex() >= analyzer.scope_maps.items.len or
            reference.scope_id.isNone() or reference.scope_id.toIndex() >= analyzer.scopes.items.len or
            !isValidSourceTextSpan(ast, symbol.name) or !isValidSourceTextSpan(ast, symbol.declaration_span) or
            analyzer.scope_maps.items[symbol.scope_id.toIndex()].get(name) != @as(?usize, @intCast(symbol_id))) return null;
        try seen_reference_nodes.put(allocator, raw, {});
        try identities.append(allocator, .{
            .name = name,
            .node_index = raw,
            .node = node,
            .is_binding = false,
            .symbol_id = symbol_id,
            .symbol = symbol,
            .reference = reference,
        });
    }

    return .{ .identities = try identities.toOwnedSlice(allocator) };
}

/// Capture exact source identities before the standalone transformer takes
/// ownership of and mutates the parser AST. Side-effect imports contribute an
/// exact declaration/source anchor but no binding rows. This is intentionally
/// limited to the narrow mixed-import proof so ordinary transpilation pays no cost.
fn captureRuntimeImportIdentitySnapshot(
    allocator: std.mem.Allocator,
    parser: *const Parser,
    analyzer: *const SemanticAnalyzer,
) error{OutOfMemory}!?RuntimeImportIdentitySnapshot {
    const ast = &parser.ast;
    if (!onlyErasableTypeImportsAndStableRuntimeImports(
        allocator,
        ast,
        @intCast(ast.nodes.items.len),
    )) return null;

    var declarations: std.ArrayListUnmanaged(RuntimeImportDeclarationIdentity) = .empty;
    defer declarations.deinit(allocator);
    var runtime_symbol_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer runtime_symbol_ids.deinit(allocator);
    var inline_type_specifiers: std.ArrayListUnmanaged(RuntimeImportSpecifierIdentity) = .empty;
    defer inline_type_specifiers.deinit(allocator);
    var inline_type_symbol_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer inline_type_symbol_ids.deinit(allocator);

    for (ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .import_declaration) continue;
        if (node.data.extra >= ast.extra_data.items.len or ast.extra_data.items.len - node.data.extra < 6)
            return null;
        const import_decl = module_parser.readImportDeclExtras(ast, node.data.extra);
        if (import_decl.is_type_only or importDeclarationHasOnlyInlineTypeSpecifiers(ast, import_decl)) continue;
        if (!isValidSourceTextSpan(ast, node.span) or import_decl.source.isNone() or
            @backingInt(import_decl.source) >= ast.nodes.items.len or
            import_decl.specs_start > ast.extra_data.items.len or
            import_decl.specs_len > ast.extra_data.items.len - import_decl.specs_start or
            import_decl.attrs_start > ast.extra_data.items.len or
            import_decl.attrs_len > ast.extra_data.items.len - import_decl.attrs_start) return null;

        const source_index = import_decl.source;
        const source_node = ast.getNode(source_index);
        if (source_node.tag != .string_literal or !isValidSourceTextSpan(ast, source_node.span)) return null;

        var attributes: std.ArrayListUnmanaged(RuntimeImportAttributeIdentity) = .empty;
        defer attributes.deinit(allocator);
        var attribute_index: u32 = 0;
        while (attribute_index < import_decl.attrs_len) : (attribute_index += 1) {
            const index: ast_mod.NodeIndex = @fromBackingInt(
                @intCast(ast.extra_data.items[import_decl.attrs_start + attribute_index]),
            );
            if (index.isNone() or @backingInt(index) >= ast.nodes.items.len) return null;
            const node_identity = ast.getNode(index);
            if (node_identity.tag != .import_attribute or node_identity.data.binary.flags != 0 or
                !isValidSourceTextSpan(ast, node_identity.span) or
                node_identity.span.start < node.span.start or node_identity.span.end > node.span.end) return null;
            const key_index = node_identity.data.binary.left;
            const value_index = node_identity.data.binary.right;
            if (key_index.isNone() or value_index.isNone() or
                @backingInt(key_index) >= ast.nodes.items.len or
                @backingInt(value_index) >= ast.nodes.items.len) return null;
            const key_node = ast.getNode(key_index);
            const value_node = ast.getNode(value_index);
            if (key_node.tag != .string_literal or value_node.tag != .string_literal or
                !isValidSourceTextSpan(ast, key_node.span) or
                !isValidSourceTextSpan(ast, value_node.span) or
                key_node.span.start < node_identity.span.start or key_node.span.end > node_identity.span.end or
                value_node.span.start < node_identity.span.start or value_node.span.end > node_identity.span.end) return null;
            attributes.append(allocator, .{
                .index = index,
                .node = node_identity,
                .key_index = key_index,
                .key_node = key_node,
                .value_index = value_index,
                .value_node = value_node,
            }) catch return error.OutOfMemory;
        }

        var specifiers: std.ArrayListUnmanaged(RuntimeImportSpecifierIdentity) = .empty;
        defer specifiers.deinit(allocator);
        var i: u32 = 0;
        while (i < import_decl.specs_len) : (i += 1) {
            const specifier_index: ast_mod.NodeIndex = @fromBackingInt(
                @intCast(ast.extra_data.items[import_decl.specs_start + i]),
            );
            if (specifier_index.isNone() or @backingInt(specifier_index) >= ast.nodes.items.len) return null;
            const specifier_node = ast.getNode(specifier_index);
            if (specifier_node.tag == .import_specifier and
                specifier_node.data.binary.flags == module_parser.SPEC_FLAG_TYPE_ONLY)
            {
                const imported = specifier_node.data.binary.left;
                const local = specifier_node.data.binary.right;
                if (imported.isNone() or local.isNone() or
                    @backingInt(imported) >= ast.nodes.items.len or
                    @backingInt(local) >= ast.nodes.items.len) return null;
                const imported_node = ast.getNode(imported);
                const local_node = ast.getNode(local);
                if ((imported_node.tag != .identifier_reference and imported_node.tag != .string_literal) or
                    local_node.tag != .identifier_reference or
                    !isValidSourceTextSpan(ast, imported_node.span) or
                    !isValidSourceTextSpan(ast, local_node.span) or
                    !isValidSourceTextSpan(ast, specifier_node.span) or
                    specifier_node.span.start < node.span.start or specifier_node.span.end > node.span.end or
                    imported_node.span.start < specifier_node.span.start or imported_node.span.end > specifier_node.span.end or
                    local_node.span.start < specifier_node.span.start or local_node.span.end > specifier_node.span.end or
                    @backingInt(local) >= analyzer.symbol_ids.items.len) return null;
                const local_symbol_id = analyzer.symbol_ids.items[@backingInt(local)] orelse return null;
                if (local_symbol_id >= analyzer.symbols.items.len) return null;
                const symbol = analyzer.symbols.items[local_symbol_id];
                if (symbol.kind != .import_binding or symbol.scope_id.isNone() or
                    symbol.scope_id.toIndex() >= analyzer.scopes.items.len or
                    symbol.name.start != local_node.span.start or symbol.name.end != local_node.span.end or
                    symbol.declaration_span.start < node.span.start or
                    symbol.declaration_span.end > node.span.end or
                    symbol.declaration_span.end <= symbol.declaration_span.start or
                    runtime_symbol_ids.contains(local_symbol_id) or
                    inline_type_symbol_ids.contains(local_symbol_id)) return null;
                inline_type_symbol_ids.put(allocator, local_symbol_id, {}) catch return error.OutOfMemory;
                inline_type_specifiers.append(allocator, .{
                    .import_span = node.span,
                    .specifier_index = specifier_index,
                    .specifier_node = specifier_node,
                    .imported_index = imported,
                    .imported_node = imported_node,
                    .local_index = local,
                    .local_node = local_node,
                    .symbol_id = local_symbol_id,
                    .symbol_scope = symbol.scope_id,
                    .symbol_name = symbol.name,
                    .symbol_declaration = symbol.declaration_span,
                }) catch return error.OutOfMemory;
                continue;
            }
            var imported_index: ?ast_mod.NodeIndex = null;
            var imported_node: ?ast_mod.Node = null;
            const local_index = switch (specifier_node.tag) {
                .import_specifier => blk: {
                    if (specifier_node.data.binary.flags != 0) return null;
                    const imported = specifier_node.data.binary.left;
                    const local = specifier_node.data.binary.right;
                    if (imported.isNone() or local.isNone() or
                        @backingInt(imported) >= ast.nodes.items.len or
                        @backingInt(local) >= ast.nodes.items.len) return null;
                    imported_index = imported;
                    imported_node = ast.getNode(imported);
                    break :blk local;
                },
                .import_default_specifier, .import_namespace_specifier => specifier_index,
                else => return null,
            };
            const local_node = ast.getNode(local_index);
            const local_tag_is_valid = switch (specifier_node.tag) {
                .import_specifier => local_node.tag == .identifier_reference,
                .import_default_specifier, .import_namespace_specifier => local_node.tag == specifier_node.tag,
                else => false,
            };
            if (!local_tag_is_valid or !isValidSourceTextSpan(ast, local_node.span)) return null;
            if (imported_node) |node_identity| {
                if ((node_identity.tag != .identifier_reference and node_identity.tag != .string_literal) or
                    !isValidSourceTextSpan(ast, node_identity.span)) return null;
            }
            if (@backingInt(local_index) >= analyzer.symbol_ids.items.len) return null;
            const local_symbol_id = analyzer.symbol_ids.items[@backingInt(local_index)] orelse return null;
            if (local_symbol_id >= analyzer.symbols.items.len) return null;
            const symbol = analyzer.symbols.items[local_symbol_id];
            if (symbol.kind != .import_binding or symbol.scope_id.isNone() or
                symbol.scope_id.toIndex() >= analyzer.scopes.items.len or
                symbol.name.start != local_node.span.start or symbol.name.end != local_node.span.end or
                symbol.declaration_span.start < node.span.start or
                symbol.declaration_span.end > node.span.end or
                symbol.declaration_span.end <= symbol.declaration_span.start or
                runtime_symbol_ids.contains(local_symbol_id) or
                inline_type_symbol_ids.contains(local_symbol_id)) return null;
            runtime_symbol_ids.put(allocator, local_symbol_id, {}) catch return error.OutOfMemory;
            specifiers.append(allocator, .{
                .import_span = node.span,
                .specifier_index = specifier_index,
                .specifier_node = specifier_node,
                .imported_index = imported_index,
                .imported_node = imported_node,
                .local_index = local_index,
                .local_node = local_node,
                .symbol_id = local_symbol_id,
                .symbol_scope = symbol.scope_id,
                .symbol_name = symbol.name,
                .symbol_declaration = symbol.declaration_span,
            }) catch return error.OutOfMemory;
        }
        declarations.append(allocator, .{
            .span = node.span,
            .source_index = source_index,
            .source_node = source_node,
            .attributes = try attributes.toOwnedSlice(allocator),
            .specifiers = try specifiers.toOwnedSlice(allocator),
        }) catch return error.OutOfMemory;
        _ = raw;
    }
    if (declarations.items.len == 0) return null;

    var references: std.ArrayListUnmanaged(RuntimeImportReferenceIdentity) = .empty;
    defer references.deinit(allocator);
    for (analyzer.references.items) |reference| {
        const symbol_id = @backingInt(reference.symbol_id);
        if (!runtime_symbol_ids.contains(symbol_id) or !reference.isValueUse()) continue;
        if (reference.node_index.isNone() or @backingInt(reference.node_index) >= ast.nodes.items.len) return null;
        const node = ast.getNode(reference.node_index);
        if ((node.tag != .identifier_reference and node.tag != .assignment_target_identifier) or
            reference.scope_id.isNone() or reference.scope_id.toIndex() >= analyzer.scopes.items.len) return null;
        references.append(allocator, .{ .reference = reference, .node = node }) catch return error.OutOfMemory;
    }

    return .{
        .declarations = try declarations.toOwnedSlice(allocator),
        .references = try references.toOwnedSlice(allocator),
        .inline_type_specifiers = try inline_type_specifiers.toOwnedSlice(allocator),
    };
}

/// Lenient JavaScript mode reuses the transform graph only for erased imports:
/// type-only declarations or inline-only type imports, or value-form imports
/// structurally inside an erased ambient namespace. Attributes on type-only
/// imports are admitted only when the same proof establishes that their full
/// declaration is erased. Import SymbolIds may not survive; a same-named output
/// reference is allowed in TypeScript only when it resolves through an exact,
/// distinct runtime SymbolId. Lenient ambient imports may retain only their
/// exact unresolved source reads.
fn erasedImportDeclarationsHaveNoOutputSemanticFacts(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
) bool {
    return erasedImportDeclarationsHaveNoOutputSemanticFactsForTypeImports(transformer, root, false, false, false);
}

fn erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
) bool {
    return erasedImportDeclarationsHaveNoOutputSemanticFactsForTypeImports(transformer, root, false, true, true);
}

fn erasedTypeImportDeclarationsHaveNoOutputSemanticFacts(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
) bool {
    return erasedImportDeclarationsHaveNoOutputSemanticFactsForTypeImports(transformer, root, true, false, false);
}

fn erasedTypeImportDeclarationsHaveNoOutputSemanticFactsWithShadowSnapshot(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
    snapshot: ?TypeImportShadowIdentitySnapshot,
) bool {
    return erasedImportDeclarationsHaveNoOutputSemanticFactsForTypeImportsWithShadowSnapshot(
        transformer,
        root,
        true,
        false,
        false,
        snapshot,
    );
}

fn isExactUnresolvedSourceRead(
    transformer: *const Transformer,
    output_reference_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    raw: u32,
    expected_name: []const u8,
) bool {
    const source_count = transformer.parser_node_count;
    if (raw >= source_count or raw >= transformer.ast.nodes.items.len or
        raw >= transformer.symbol_ids.items.len or !output_reference_nodes.contains(raw) or
        transformer.ast.getNode(@fromBackingInt(raw)).tag != .identifier_reference or
        transformer.symbol_ids.items[raw] != null) return false;
    if (transformer.reference_origin_map.get(raw)) |origin| {
        if (origin != raw) return false;
    }
    const unresolved_write_nodes = transformer.unresolved_reference_write_nodes orelse return false;
    if (unresolved_write_nodes.contains(raw)) return false;
    const unresolved_nodes = transformer.unresolved_reference_nodes orelse return false;
    if (!unresolved_nodes.contains(raw)) return false;
    const unresolved_names = transformer.unresolved_references orelse return false;
    var names = unresolved_names.keyIterator();
    while (names.next()) |name| {
        if (Scanner.identifierNamesEqual(name.*, expected_name)) return true;
    }
    return false;
}

fn importAttributesHaveExactSourceStructure(
    ast: *const ast_mod.Ast,
    source_count: u32,
    import_node: ast_mod.Node,
    import_decl: module_parser.ImportDeclExtras,
) bool {
    if (import_decl.attrs_start > ast.extra_data.items.len or
        import_decl.attrs_len > ast.extra_data.items.len - import_decl.attrs_start or
        import_decl.source.isNone() or @backingInt(import_decl.source) >= source_count or
        source_count > ast.nodes.items.len or !isValidSourceTextSpan(ast, import_node.span)) return false;
    const source_node = ast.getNode(import_decl.source);
    if (source_node.tag != .string_literal or !isValidSourceTextSpan(ast, source_node.span) or
        source_node.span.start < import_node.span.start or source_node.span.end > import_node.span.end) return false;

    var source_attribute_count: u32 = 0;
    for (ast.nodes.items[0..source_count]) |candidate| {
        if (candidate.tag != .import_attribute) continue;
        if (candidate.span.start >= source_node.span.end and candidate.span.end <= import_node.span.end) {
            source_attribute_count += 1;
        }
    }
    if (source_attribute_count != import_decl.attrs_len) return false;

    var previous_attribute_start: ?u32 = null;
    var attribute_offset: u32 = 0;
    while (attribute_offset < import_decl.attrs_len) : (attribute_offset += 1) {
        const raw = ast.extra_data.items[import_decl.attrs_start + attribute_offset];
        const attribute_index: ast_mod.NodeIndex = @fromBackingInt(@intCast(raw));
        if (attribute_index.isNone() or raw >= source_count) return false;
        const attribute = ast.getNode(attribute_index);
        if (attribute.tag != .import_attribute or attribute.data.binary.flags != 0 or
            !isValidSourceTextSpan(ast, attribute.span) or
            attribute.span.start < source_node.span.end or attribute.span.end > import_node.span.end or
            (previous_attribute_start != null and attribute.span.start <= previous_attribute_start.?)) return false;
        previous_attribute_start = attribute.span.start;
        for (ast.extra_data.items[import_decl.attrs_start .. import_decl.attrs_start + attribute_offset]) |previous_raw| {
            if (previous_raw == raw) return false;
        }

        const key_index = attribute.data.binary.left;
        const value_index = attribute.data.binary.right;
        if (key_index.isNone() or value_index.isNone() or
            @backingInt(key_index) >= source_count or @backingInt(value_index) >= source_count) return false;
        const key_node = ast.getNode(key_index);
        const value_node = ast.getNode(value_index);
        if (key_node.tag != .string_literal or value_node.tag != .string_literal or
            !isValidSourceTextSpan(ast, key_node.span) or !isValidSourceTextSpan(ast, value_node.span) or
            key_node.span.start < attribute.span.start or key_node.span.end > attribute.span.end or
            value_node.span.start < attribute.span.start or value_node.span.end > attribute.span.end) return false;
    }
    return true;
}

/// A TypeScript type import may share its spelling with a nested runtime
/// binding. Once the import is erased, that spelling is safe only when the
/// surviving source node still names a different, exact local SymbolId and
/// every surviving value reference resolves to that same binding.
fn scopeResolvesNameToSymbol(
    transformer: *const Transformer,
    start: ScopeId,
    name: []const u8,
    expected_symbol_id: u32,
) bool {
    var current = start;
    var hops: usize = 0;
    while (!current.isNone() and hops <= transformer.scopes.len) : (hops += 1) {
        const scope_index = current.toIndex();
        if (scope_index >= transformer.scopes.len or scope_index >= transformer.scope_maps.len) return false;
        if (transformer.scope_maps[scope_index].get(name)) |symbol_id| {
            return symbol_id == expected_symbol_id;
        }
        current = transformer.scopes[scope_index].parent;
    }
    return false;
}

fn typeImportShadowSymbolMatches(expected: SemanticSymbol, actual: SemanticSymbol) bool {
    return expected.name.start == actual.name.start and expected.name.end == actual.name.end and
        expected.scope_id == actual.scope_id and expected.origin_scope == actual.origin_scope and
        expected.kind == actual.kind and std.meta.eql(expected.decl_flags, actual.decl_flags) and
        expected.declaration_span.start == actual.declaration_span.start and
        expected.declaration_span.end == actual.declaration_span.end and
        expected.synthetic_kind == actual.synthetic_kind and
        std.mem.eql(u8, expected.synthetic_name, actual.synthetic_name) and
        std.mem.eql(u8, expected.output_name_hint, actual.output_name_hint) and
        expected.synthetic_owner_id == actual.synthetic_owner_id;
}

fn exactTypeImportShadowSnapshotIdentity(
    maybe_snapshot: ?TypeImportShadowIdentitySnapshot,
    raw: u32,
    node: ast_mod.Node,
    expected_name: []const u8,
    symbol_id: u32,
    symbol: SemanticSymbol,
    is_binding: bool,
    reference: ?SemanticReference,
) bool {
    const snapshot = maybe_snapshot orelse return false;
    var match: ?TypeImportShadowIdentity = null;
    for (snapshot.identities) |identity| {
        if (identity.node_index != raw or identity.is_binding != is_binding or
            !std.mem.eql(u8, identity.name, expected_name)) continue;
        if (match != null) return false;
        match = identity;
    }
    const expected = match orelse return false;
    if (!sameNodeValue(expected.node, node) or expected.symbol_id != symbol_id or
        !typeImportShadowSymbolMatches(expected.symbol, symbol)) return false;
    if (is_binding) return expected.reference == null and reference == null;

    const expected_reference = expected.reference orelse return false;
    const actual_reference = reference orelse return false;
    // Type-import erasure may shift statement ordinals. The semantic identity
    // proof therefore fixes the exact node, symbol, scope, and use flags while
    // deliberately excluding stmt_idx/scope_stmt_idx.
    return expected_reference.node_index == actual_reference.node_index and
        expected_reference.declaration_node_index == actual_reference.declaration_node_index and
        expected_reference.scope_id == actual_reference.scope_id and
        expected_reference.symbol_id == actual_reference.symbol_id and
        std.meta.eql(expected_reference.flags, actual_reference.flags);
}

fn exactDistinctOutputTypeImportShadowIdentity(
    transformer: *const Transformer,
    raw: u32,
    node: ast_mod.Node,
    expected_name: []const u8,
    erased_import_symbol_ids: *const std.AutoHashMapUnmanaged(u32, void),
    is_binding: bool,
    maybe_shadow_snapshot: ?TypeImportShadowIdentitySnapshot,
) bool {
    const ast = transformer.ast;
    if (raw >= transformer.parser_node_count or raw >= transformer.symbol_ids.items.len or
        !isValidAstTextSpan(ast, node.span)) return false;
    if (is_binding) {
        if (node.tag != .binding_identifier) return false;
    } else if (node.tag != .identifier_reference) return false;

    const node_name = Scanner.decodeIdentifierEscapesAlloc(transformer.allocator, ast.getText(node.span)) catch return false;
    if (!std.mem.eql(u8, node_name, expected_name)) return false;
    const symbol_id = transformer.symbol_ids.items[raw] orelse return false;
    if (erased_import_symbol_ids.contains(symbol_id) or symbol_id >= transformer.symbols.len) return false;
    const symbol = transformer.symbols[symbol_id];
    if (symbol.kind == .import_binding or symbol.synthetic_kind != null or
        symbol.synthetic_owner_id != null or symbol.synthetic_name.len != 0 or
        symbol.scope_id.isNone() or symbol.scope_id.toIndex() >= transformer.scopes.len or
        symbol.scope_id.toIndex() >= transformer.scope_maps.len or
        !isValidAstTextSpan(ast, symbol.name) or !isValidAstTextSpan(ast, symbol.declaration_span)) return false;
    const symbol_name = Scanner.decodeIdentifierEscapesAlloc(
        transformer.allocator,
        ast.getText(symbol.name),
    ) catch return false;
    if (!std.mem.eql(u8, symbol_name, expected_name) or
        transformer.scope_maps[symbol.scope_id.toIndex()].get(expected_name) != @as(?usize, @intCast(symbol_id))) return false;

    if (is_binding) {
        if (symbol.name.start != node.span.start or symbol.name.end != node.span.end or
            symbol.declaration_span.start > node.span.start or symbol.declaration_span.end < node.span.end) return false;
        return exactTypeImportShadowSnapshotIdentity(
            maybe_shadow_snapshot,
            raw,
            node,
            expected_name,
            symbol_id,
            symbol,
            true,
            null,
        );
    }

    if (transformer.reference_origin_map.get(raw)) |origin| {
        if (origin != raw) return false;
    }
    if (transformer.unresolved_reference_nodes) |unresolved| {
        if (unresolved.contains(raw)) return false;
    }
    if (transformer.unresolved_reference_write_nodes) |unresolved_writes| {
        if (unresolved_writes.contains(raw)) return false;
    }

    var matching_reference: ?SemanticReference = null;
    for (transformer.references) |reference| {
        if (reference.node_index.isNone() or @backingInt(reference.node_index) != raw) continue;
        if (matching_reference != null) return false;
        matching_reference = reference;
    }
    const reference = matching_reference orelse return false;
    if (@backingInt(reference.symbol_id) != symbol_id or !reference.isValueUse() or
        reference.scope_id.isNone() or reference.scope_id.toIndex() >= transformer.scopes.len or
        !scopeResolvesNameToSymbol(transformer, reference.scope_id, expected_name, symbol_id)) return false;
    return exactTypeImportShadowSnapshotIdentity(
        maybe_shadow_snapshot,
        raw,
        node,
        expected_name,
        symbol_id,
        symbol,
        false,
        reference,
    );
}

/// Prove that inline `type` specifiers mixed into a surviving TypeScript value
/// import are erased without leaving their exact binding identity or decoded
/// local name in the output graph. The source specifier identities are captured
/// before transformation because the import's specifier list is edited in place.
fn erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
    maybe_snapshot: ?RuntimeImportIdentitySnapshot,
) bool {
    const snapshot = maybe_snapshot orelse return false;
    if (snapshot.inline_type_specifiers.len == 0) return true;
    const ast = transformer.ast;
    const source_count = transformer.parser_node_count;
    if (root.isNone() or source_count == 0 or source_count > ast.nodes.items.len or
        source_count > transformer.symbol_ids.items.len) return false;

    const output_reachable = ast_walk.collectReachableNodeIndicesFrom(
        transformer.allocator,
        ast,
        root,
    ) catch return false;
    defer transformer.allocator.free(output_reachable);
    var output_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_nodes.deinit(transformer.allocator);
    for (output_reachable) |raw| {
        output_nodes.put(transformer.allocator, raw, {}) catch return false;
    }
    const output_references = reference_walk.collectIdentifierReferences(
        transformer.allocator,
        ast,
        root,
    ) catch return false;
    defer transformer.allocator.free(output_references);
    var output_reference_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_reference_nodes.deinit(transformer.allocator);
    for (output_references) |reference| {
        output_reference_nodes.put(transformer.allocator, @backingInt(reference), {}) catch return false;
    }

    var erased_symbols: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer erased_symbols.deinit(transformer.allocator);
    var erased_names: std.StringHashMapUnmanaged(void) = .empty;
    defer erased_names.deinit(transformer.allocator);
    for (snapshot.inline_type_specifiers) |identity| {
        const specifier_raw = @backingInt(identity.specifier_index);
        const local_raw = @backingInt(identity.local_index);
        const imported_index = identity.imported_index orelse return false;
        const imported_node = identity.imported_node orelse return false;
        const imported_raw = @backingInt(imported_index);
        if (specifier_raw >= source_count or local_raw >= source_count or imported_raw >= source_count or
            specifier_raw >= ast.nodes.items.len or local_raw >= ast.nodes.items.len or
            imported_raw >= ast.nodes.items.len or !isValidSourceTextSpan(ast, identity.import_span)) return false;
        if (!sameNodeValue(identity.specifier_node, ast.getNode(identity.specifier_index)) or
            !sameNodeValue(identity.local_node, ast.getNode(identity.local_index)) or
            !sameNodeValue(imported_node, ast.getNode(imported_index)) or
            !isValidSourceTextSpan(ast, identity.specifier_node.span) or
            !isValidSourceTextSpan(ast, identity.local_node.span) or
            !isValidSourceTextSpan(ast, imported_node.span) or
            identity.specifier_node.tag != .import_specifier or
            identity.specifier_node.data.binary.flags != module_parser.SPEC_FLAG_TYPE_ONLY or
            identity.specifier_node.span.start < identity.import_span.start or
            identity.specifier_node.span.end > identity.import_span.end or
            identity.local_node.tag != .identifier_reference or
            imported_node.span.start < identity.specifier_node.span.start or
            imported_node.span.end > identity.specifier_node.span.end or
            identity.local_node.span.start < identity.specifier_node.span.start or
            identity.local_node.span.end > identity.specifier_node.span.end or
            output_nodes.contains(specifier_raw) or output_nodes.contains(imported_raw) or
            output_nodes.contains(local_raw)) return false;

        var matching_imports: usize = 0;
        for (ast.nodes.items[0..source_count]) |node| {
            if (node.tag == .import_declaration and std.meta.eql(node.span, identity.import_span)) {
                matching_imports += 1;
            }
        }
        if (matching_imports != 1) return false;

        const source_subtree = ast_walk.collectReachableNodeIndicesFrom(
            transformer.allocator,
            ast,
            identity.specifier_index,
        ) catch return false;
        defer transformer.allocator.free(source_subtree);
        for (source_subtree) |raw| {
            if (raw >= source_count or output_nodes.contains(raw)) return false;
        }

        const local_name = Scanner.decodeIdentifierEscapesAlloc(
            transformer.allocator,
            ast.getText(identity.local_node.span),
        ) catch return false;
        if (local_name.len == 0 or erased_names.contains(local_name)) return false;
        erased_names.put(transformer.allocator, local_name, {}) catch return false;

        const symbol_id = transformer.symbol_ids.items[local_raw] orelse return false;
        if (symbol_id != identity.symbol_id or symbol_id >= transformer.symbols.len or
            erased_symbols.contains(symbol_id)) return false;
        const symbol = transformer.symbols[symbol_id];
        const scope_idx = symbol.scope_id.toIndex();
        if (symbol.kind != .import_binding or symbol.scope_id != identity.symbol_scope or
            scope_idx >= transformer.scopes.len or scope_idx >= transformer.scope_maps.len or
            transformer.scope_maps[scope_idx].get(local_name) != @as(?usize, @intCast(symbol_id)) or
            !std.meta.eql(symbol.name, identity.symbol_name) or
            !std.meta.eql(symbol.declaration_span, identity.symbol_declaration)) return false;
        erased_symbols.put(transformer.allocator, symbol_id, {}) catch return false;
    }

    for (output_reachable) |raw| {
        const node = ast.getNode(@fromBackingInt(@intCast(raw)));
        if (raw < transformer.symbol_ids.items.len) {
            if (transformer.symbol_ids.items[raw]) |symbol_id| {
                if (erased_symbols.contains(symbol_id)) return false;
            }
        }
        if (node.tag != .binding_identifier and !output_reference_nodes.contains(raw) and
            node.tag != .jsx_identifier) continue;
        if (!isValidAstTextSpan(ast, node.span)) return false;
        const name = Scanner.decodeIdentifierEscapesAlloc(
            transformer.allocator,
            ast.getText(node.span),
        ) catch return false;
        if (erased_names.contains(name)) {
            if (!output_reference_nodes.contains(raw) or
                !exactErasedTypeImportExternalReference(
                    transformer,
                    output_reachable,
                    &output_nodes,
                    &output_reference_nodes,
                    raw,
                    name,
                )) return false;
            continue;
        }
    }
    for (transformer.references) |reference| {
        if (!reference.node_index.isNone() and erased_symbols.contains(@backingInt(reference.symbol_id)) and
            output_nodes.contains(@backingInt(reference.node_index)) and
            output_reference_nodes.contains(@backingInt(reference.node_index))) return false;
    }
    return true;
}

fn erasedImportDeclarationsHaveNoOutputSemanticFactsForTypeImports(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
    type_imports_only: bool,
    allow_attributed_lenient_type_imports: bool,
    allow_exact_unresolved_ambient_namespace_reads: bool,
) bool {
    return erasedImportDeclarationsHaveNoOutputSemanticFactsForTypeImportsWithShadowSnapshot(
        transformer,
        root,
        type_imports_only,
        allow_attributed_lenient_type_imports,
        allow_exact_unresolved_ambient_namespace_reads,
        null,
    );
}

fn erasedImportDeclarationsHaveNoOutputSemanticFactsForTypeImportsWithShadowSnapshot(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
    type_imports_only: bool,
    allow_attributed_lenient_type_imports: bool,
    allow_exact_unresolved_ambient_namespace_reads: bool,
    maybe_shadow_snapshot: ?TypeImportShadowIdentitySnapshot,
) bool {
    const ast = transformer.ast;
    const source_count = transformer.parser_node_count;
    if (root.isNone() or source_count == 0 or source_count > ast.nodes.items.len or
        source_count > transformer.symbol_ids.items.len) return false;

    const output_reachable = ast_walk.collectReachableNodeIndicesFrom(
        transformer.allocator,
        ast,
        root,
    ) catch return false;
    defer transformer.allocator.free(output_reachable);
    var output_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_nodes.deinit(transformer.allocator);
    var output_export_local_reference_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_export_local_reference_nodes.deinit(transformer.allocator);
    for (output_reachable) |raw| {
        const output_node = ast.getNode(@fromBackingInt(@intCast(raw)));
        output_nodes.put(transformer.allocator, raw, {}) catch return false;
        if (output_node.tag == .export_specifier and (output_node.data.binary.flags & 1) == 0) {
            const local_reference = output_node.data.binary.left;
            if (local_reference.isNone() or @backingInt(local_reference) >= ast.nodes.items.len) return false;
            output_export_local_reference_nodes.put(
                transformer.allocator,
                @backingInt(local_reference),
                {},
            ) catch return false;
        }
    }

    const output_references = reference_walk.collectIdentifierReferences(
        transformer.allocator,
        ast,
        root,
    ) catch return false;
    defer transformer.allocator.free(output_references);
    var output_reference_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_reference_nodes.deinit(transformer.allocator);
    for (output_references) |reference| {
        output_reference_nodes.put(
            transformer.allocator,
            @backingInt(reference),
            {},
        ) catch return false;
    }

    var import_names: std.StringHashMapUnmanaged(void) = .empty;
    defer import_names.deinit(transformer.allocator);
    var unresolved_ambient_import_read_names: std.StringHashMapUnmanaged(void) = .empty;
    defer unresolved_ambient_import_read_names.deinit(transformer.allocator);
    var import_symbol_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer import_symbol_ids.deinit(transformer.allocator);
    var ambient_namespace_import_proofs: std.AutoHashMapUnmanaged(u32, bool) = .empty;
    defer ambient_namespace_import_proofs.deinit(transformer.allocator);
    var ambient_namespace_import_proofs_initialized = false;
    var found_import = false;

    for (ast.nodes.items[0..source_count], 0..) |node, raw| {
        if (node.tag != .import_declaration) continue;
        found_import = true;
        if (!isValidSourceTextSpan(ast, node.span)) return false;
        if (node.data.extra >= ast.extra_data.items.len or
            ast.extra_data.items.len - node.data.extra < 6) return false;
        const import_decl = module_parser.readImportDeclExtras(ast, node.data.extra);
        const inline_type_only = importDeclarationHasOnlyInlineTypeSpecifiers(ast, import_decl);
        if (type_imports_only and !import_decl.is_type_only and !inline_type_only) continue;
        if (import_decl.phase != .none or
            import_decl.specs_start > ast.extra_data.items.len or
            import_decl.specs_len > ast.extra_data.items.len - import_decl.specs_start or
            import_decl.attrs_start > ast.extra_data.items.len or import_decl.source.isNone() or
            @backingInt(import_decl.source) >= source_count or
            import_decl.attrs_len > ast.extra_data.items.len - import_decl.attrs_start) return false;
        const source_node = ast.getNode(import_decl.source);
        if (source_node.tag != .string_literal or !isValidSourceTextSpan(ast, source_node.span) or
            source_node.span.start < node.span.start or
            source_node.span.end > node.span.end or source_node.span.end <= source_node.span.start) return false;
        if (!importAttributesHaveExactSourceStructure(ast, source_count, node, import_decl)) return false;

        if (import_decl.specs_len == 0) return false;
        if (output_nodes.contains(@intCast(raw))) return false;
        var inside_erased_ambient_namespace = false;
        if (allow_exact_unresolved_ambient_namespace_reads or
            (!import_decl.is_type_only and !inline_type_only))
        {
            if (!ambient_namespace_import_proofs_initialized) {
                if (!collectErasedAmbientNamedNamespaceImportProofs(
                    transformer,
                    &output_nodes,
                    &ambient_namespace_import_proofs,
                )) return false;
                ambient_namespace_import_proofs_initialized = true;
            }
            inside_erased_ambient_namespace = ambient_namespace_import_proofs.get(@intCast(raw)) orelse false;
        }
        if (!import_decl.is_type_only and !inline_type_only and !inside_erased_ambient_namespace) return false;
        const attributes_are_proven_erased = if (type_imports_only)
            import_decl.is_type_only or inline_type_only
        else
            (allow_attributed_lenient_type_imports and
                (import_decl.is_type_only or inline_type_only)) or
                inside_erased_ambient_namespace;
        if (import_decl.attrs_len != 0 and !attributes_are_proven_erased) return false;

        const source_subtree = ast_walk.collectReachableNodeIndicesFrom(
            transformer.allocator,
            ast,
            @fromBackingInt(@intCast(raw)),
        ) catch return false;
        defer transformer.allocator.free(source_subtree);
        for (source_subtree) |source_raw| {
            if (source_raw >= source_count or source_raw >= transformer.symbol_ids.items.len or
                output_nodes.contains(source_raw)) return false;
        }

        var i: u32 = 0;
        while (i < import_decl.specs_len) : (i += 1) {
            const spec_idx: ast_mod.NodeIndex = @fromBackingInt(
                @intCast(ast.extra_data.items[import_decl.specs_start + i]),
            );
            if (spec_idx.isNone() or @backingInt(spec_idx) >= source_count) return false;
            const spec_node = ast.getNode(spec_idx);
            if (!isValidSourceTextSpan(ast, spec_node.span) or spec_node.span.start < node.span.start or
                spec_node.span.end > node.span.end) return false;
            const local_idx, const local_span = switch (spec_node.tag) {
                .import_default_specifier, .import_namespace_specifier => blk: {
                    if (!import_decl.is_type_only and !inside_erased_ambient_namespace) return false;
                    break :blk .{ spec_idx, spec_node.span };
                },
                .import_specifier => blk: {
                    const flags = spec_node.data.binary.flags;
                    if ((flags != 0 and flags != module_parser.SPEC_FLAG_TYPE_ONLY) or
                        (!import_decl.is_type_only and flags != module_parser.SPEC_FLAG_TYPE_ONLY and
                            !inside_erased_ambient_namespace)) return false;
                    const local = spec_node.data.binary.right;
                    if (local.isNone() or @backingInt(local) >= source_count) return false;
                    break :blk .{ local, ast.getNode(local).span };
                },
                else => return false,
            };
            if (!isValidSourceTextSpan(ast, local_span) or local_span.start < node.span.start or
                local_span.end > node.span.end) return false;
            const local_name = Scanner.decodeIdentifierEscapesAlloc(
                transformer.allocator,
                ast.getText(local_span),
            ) catch return false;
            if (local_name.len == 0) return false;
            if (import_names.contains(local_name)) return false;
            import_names.put(transformer.allocator, local_name, {}) catch return false;
            if (allow_exact_unresolved_ambient_namespace_reads and inside_erased_ambient_namespace)
                unresolved_ambient_import_read_names.put(transformer.allocator, local_name, {}) catch return false;

            const local_raw = @backingInt(local_idx);
            if (transformer.symbol_ids.items[local_raw]) |symbol_id| {
                if (symbol_id >= transformer.symbols.len) return false;
                const symbol = transformer.symbols[symbol_id];
                const scope_idx = symbol.scope_id.toIndex();
                if (symbol.kind != .import_binding or symbol.scope_id.isNone() or
                    scope_idx >= transformer.scopes.len or scope_idx >= transformer.scope_maps.len or
                    transformer.scope_maps[scope_idx].get(local_name) != @as(?usize, @intCast(symbol_id)) or
                    symbol.name.start != local_span.start or symbol.name.end != local_span.end or
                    symbol.declaration_span.start < node.span.start or
                    symbol.declaration_span.end > node.span.end or
                    symbol.declaration_span.end <= symbol.declaration_span.start or
                    import_symbol_ids.contains(symbol_id)) return false;
                import_symbol_ids.put(transformer.allocator, symbol_id, {}) catch return false;
            }
        }
    }
    if (!found_import or import_names.count() == 0) return false;

    for (output_reachable) |raw| {
        const output_node = ast.getNode(@fromBackingInt(@intCast(raw)));
        if (raw < transformer.symbol_ids.items.len) {
            if (transformer.symbol_ids.items[raw]) |symbol_id| {
                if (import_symbol_ids.contains(symbol_id)) return false;
            }
        }
        const is_output_binding = output_node.tag == .binding_identifier;
        const is_output_reference = output_reference_nodes.contains(@intCast(raw)) or
            output_node.tag == .assignment_target_identifier or output_node.tag == .jsx_identifier;
        if (!is_output_binding and !is_output_reference) continue;
        if (!isValidAstTextSpan(ast, output_node.span)) return false;
        const output_name = Scanner.decodeIdentifierEscapesAlloc(
            transformer.allocator,
            ast.getText(output_node.span),
        ) catch return false;
        if (transformer.erased_type_import_external_references.contains(@intCast(raw))) {
            if (!type_imports_only or is_output_binding or
                output_export_local_reference_nodes.contains(@intCast(raw)) or
                !exactErasedTypeImportExternalReference(
                    transformer,
                    output_reachable,
                    &output_nodes,
                    &output_reference_nodes,
                    @intCast(raw),
                    output_name,
                )) return false;
            continue;
        }
        if (!import_names.contains(output_name)) continue;
        if (is_output_binding) {
            if (!type_imports_only or !exactDistinctOutputTypeImportShadowIdentity(
                transformer,
                @intCast(raw),
                output_node,
                output_name,
                &import_symbol_ids,
                true,
                maybe_shadow_snapshot,
            )) return false;
            continue;
        }
        if (allow_exact_unresolved_ambient_namespace_reads and
            unresolved_ambient_import_read_names.contains(output_name) and
            !output_export_local_reference_nodes.contains(@intCast(raw)) and
            output_node.tag == .identifier_reference and
            isExactUnresolvedSourceRead(transformer, &output_reference_nodes, @intCast(raw), output_name)) continue;
        if (type_imports_only and !output_export_local_reference_nodes.contains(@intCast(raw)) and
            exactDistinctOutputTypeImportShadowIdentity(
                transformer,
                @intCast(raw),
                output_node,
                output_name,
                &import_symbol_ids,
                false,
                maybe_shadow_snapshot,
            )) continue;
        return false;
    }
    return true;
}

/// Prove that each supported runtime import remains the same source-backed
/// declaration after transformation. Named imports also require their local
/// binding and every surviving value reference to retain exact source SymbolId
/// and reference ScopeId; side-effect imports have no local graph rows.
fn runtimeImportsHaveExactOutputIdentity(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
    maybe_snapshot: ?RuntimeImportIdentitySnapshot,
) bool {
    const snapshot = maybe_snapshot orelse return false;
    const output_ast = transformer.ast;
    const source_count = transformer.parser_node_count;
    if (root.isNone() or source_count == 0 or source_count > output_ast.nodes.items.len or
        source_count > transformer.symbol_ids.items.len or snapshot.declarations.len == 0) return false;

    const output_reachable = ast_walk.collectReachableNodeIndicesFrom(
        transformer.allocator,
        output_ast,
        root,
    ) catch return false;
    defer transformer.allocator.free(output_reachable);
    var output_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_nodes.deinit(transformer.allocator);
    for (output_reachable) |raw| output_nodes.put(transformer.allocator, raw, {}) catch return false;

    const output_references = reference_walk.collectIdentifierReferences(
        transformer.allocator,
        output_ast,
        root,
    ) catch return false;
    defer transformer.allocator.free(output_references);
    var output_reference_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_reference_nodes.deinit(transformer.allocator);
    for (output_references) |reference| {
        output_reference_nodes.put(
            transformer.allocator,
            @backingInt(reference),
            {},
        ) catch return false;
    }

    var runtime_symbol_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer runtime_symbol_ids.deinit(transformer.allocator);
    var matched_output_imports: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer matched_output_imports.deinit(transformer.allocator);
    for (snapshot.declarations) |source_import| {
        if (!isValidSourceTextSpan(output_ast, source_import.span)) return false;
        var output_import: ?ast_mod.NodeIndex = null;
        for (output_reachable) |output_raw| {
            const candidate_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(output_raw));
            const candidate = output_ast.getNode(candidate_idx);
            if (candidate.tag != .import_declaration or !std.meta.eql(candidate.span, source_import.span)) continue;
            if (output_import != null) return false;
            output_import = candidate_idx;
        }
        const output_import_idx = output_import orelse return false;
        const output_import_raw = @backingInt(output_import_idx);
        const output_import_node = output_ast.getNode(output_import_idx);
        if (output_import_node.data.extra >= output_ast.extra_data.items.len or
            output_ast.extra_data.items.len - output_import_node.data.extra < 6) return false;
        const output_decl = module_parser.readImportDeclExtras(output_ast, output_import_node.data.extra);
        if (output_decl.is_type_only or output_decl.phase != .none or
            output_decl.attrs_len != source_import.attributes.len or
            output_decl.specs_len != source_import.specifiers.len or
            output_decl.source != source_import.source_index or output_decl.specs_start > output_ast.extra_data.items.len or
            output_decl.specs_len > output_ast.extra_data.items.len - output_decl.specs_start or
            output_decl.attrs_start > output_ast.extra_data.items.len or
            output_decl.attrs_len > output_ast.extra_data.items.len - output_decl.attrs_start or
            !output_nodes.contains(@backingInt(source_import.source_index)) or
            !sameNodeValue(source_import.source_node, output_ast.getNode(source_import.source_index))) return false;
        if (matched_output_imports.contains(output_import_raw)) return false;
        matched_output_imports.put(transformer.allocator, output_import_raw, {}) catch return false;
        for (source_import.attributes, 0..) |attribute_identity, attribute_offset| {
            const source_attribute_raw = @backingInt(attribute_identity.index);
            const key_raw = @backingInt(attribute_identity.key_index);
            const value_raw = @backingInt(attribute_identity.value_index);
            const output_attribute_raw = output_ast.extra_data.items[output_decl.attrs_start + attribute_offset];
            if (source_attribute_raw >= source_count or source_attribute_raw >= output_ast.nodes.items.len or
                key_raw >= source_count or key_raw >= output_ast.nodes.items.len or
                value_raw >= source_count or value_raw >= output_ast.nodes.items.len or
                attribute_identity.node.tag != .import_attribute or
                attribute_identity.node.data.binary.flags != 0 or
                attribute_identity.node.data.binary.left != attribute_identity.key_index or
                attribute_identity.node.data.binary.right != attribute_identity.value_index or
                attribute_identity.key_node.tag != .string_literal or
                attribute_identity.value_node.tag != .string_literal or
                !isValidSourceTextSpan(output_ast, attribute_identity.node.span) or
                !isValidSourceTextSpan(output_ast, attribute_identity.key_node.span) or
                !isValidSourceTextSpan(output_ast, attribute_identity.value_node.span) or
                attribute_identity.node.span.start < source_import.span.start or
                attribute_identity.node.span.end > source_import.span.end or
                attribute_identity.key_node.span.start < attribute_identity.node.span.start or
                attribute_identity.key_node.span.end > attribute_identity.node.span.end or
                attribute_identity.value_node.span.start < attribute_identity.node.span.start or
                attribute_identity.value_node.span.end > attribute_identity.node.span.end or
                source_attribute_raw != output_attribute_raw or
                !sameNodeValue(attribute_identity.node, output_ast.getNode(attribute_identity.index)) or
                !sameNodeValue(attribute_identity.key_node, output_ast.getNode(attribute_identity.key_index)) or
                !sameNodeValue(attribute_identity.value_node, output_ast.getNode(attribute_identity.value_index))) return false;
        }
        var i: usize = 0;
        while (i < source_import.specifiers.len) : (i += 1) {
            const spec_identity = source_import.specifiers[i];
            const source_spec_raw = @backingInt(spec_identity.specifier_index);
            const output_spec_raw = output_ast.extra_data.items[output_decl.specs_start + i];
            const imported_identity_matches = if (spec_identity.imported_index) |imported_index| blk: {
                const imported_node = spec_identity.imported_node orelse return false;
                break :blk output_nodes.contains(@backingInt(imported_index)) and
                    sameNodeValue(imported_node, output_ast.getNode(imported_index));
            } else spec_identity.specifier_node.tag != .import_specifier and
                spec_identity.imported_node == null;
            const source_slot_matches = source_spec_raw < source_count and source_spec_raw == output_spec_raw;
            if (!source_slot_matches or
                !output_nodes.contains(source_spec_raw) or
                !sameNodeValue(spec_identity.specifier_node, output_ast.getNode(spec_identity.specifier_index)) or
                !output_nodes.contains(@backingInt(spec_identity.local_index)) or
                !imported_identity_matches or
                !sameNodeValue(spec_identity.local_node, output_ast.getNode(spec_identity.local_index))) return false;

            const local_name = Scanner.decodeIdentifierEscapesAlloc(
                transformer.allocator,
                output_ast.getText(spec_identity.local_node.span),
            ) catch return false;
            if (local_name.len == 0 or !isValidSourceTextSpan(output_ast, spec_identity.local_node.span)) return false;
            const local_raw = @backingInt(spec_identity.local_index);
            const symbol_id = transformer.symbol_ids.items[local_raw] orelse return false;
            if (symbol_id != spec_identity.symbol_id) return false;
            if (symbol_id >= transformer.symbols.len) return false;
            const symbol = transformer.symbols[symbol_id];
            const scope_idx = symbol.scope_id.toIndex();
            if (symbol.kind != .import_binding or symbol.scope_id != spec_identity.symbol_scope or
                scope_idx >= transformer.scopes.len or scope_idx >= transformer.scope_maps.len or
                transformer.scope_maps[scope_idx].get(local_name) != @as(?usize, @intCast(symbol_id)) or
                !std.meta.eql(symbol.name, spec_identity.symbol_name) or
                !std.meta.eql(symbol.declaration_span, spec_identity.symbol_declaration) or
                runtime_symbol_ids.contains(symbol_id)) return false;
            runtime_symbol_ids.put(transformer.allocator, symbol_id, {}) catch return false;
        }
    }
    if (matched_output_imports.count() != snapshot.declarations.len) return false;

    var output_import_count: usize = 0;
    for (output_reachable) |raw| {
        if (output_ast.getNode(@fromBackingInt(@intCast(raw))).tag != .import_declaration) continue;
        output_import_count += 1;
        if (!matched_output_imports.contains(raw)) return false;
    }
    if (output_import_count != matched_output_imports.count()) return false;

    for (output_references) |reference_idx| {
        const raw = @backingInt(reference_idx);
        if (raw >= transformer.symbol_ids.items.len) return false;
        const symbol_id = transformer.symbol_ids.items[raw] orelse continue;
        if (!runtime_symbol_ids.contains(symbol_id)) continue;
        if (raw >= source_count) return false;
        var matching_rows: usize = 0;
        for (transformer.references) |reference| {
            if (reference.node_index != reference_idx or @backingInt(reference.symbol_id) != symbol_id or
                !reference.isValueUse()) continue;
            if (reference.scope_id.isNone() or reference.scope_id.toIndex() >= transformer.scopes.len) return false;
            for (snapshot.references) |source_reference| {
                if (source_reference.reference.node_index == reference_idx and
                    @backingInt(source_reference.reference.symbol_id) == symbol_id and
                    std.meta.eql(source_reference.reference, reference) and
                    sameNodeValue(source_reference.node, output_ast.getNode(reference_idx)))
                {
                    matching_rows += 1;
                }
            }
        }
        if (matching_rows != 1) return false;
    }

    for (snapshot.references) |source_reference| {
        const reference = source_reference.reference;
        const raw = @backingInt(reference.node_index);
        if (raw >= source_count or !output_nodes.contains(raw) or
            !output_reference_nodes.contains(raw) or
            transformer.symbol_ids.items[raw] != @as(?u32, @intCast(@backingInt(reference.symbol_id))) or
            !sameNodeValue(source_reference.node, output_ast.getNode(reference.node_index))) return false;
        var matching_rows: usize = 0;
        for (transformer.references) |current| {
            if (current.node_index == reference.node_index and
                @backingInt(current.symbol_id) == @backingInt(reference.symbol_id) and
                current.isValueUse() and std.meta.eql(current, reference)) matching_rows += 1;
        }
        if (matching_rows != 1) return false;
    }

    for (transformer.references) |reference| {
        if (!runtime_symbol_ids.contains(@backingInt(reference.symbol_id)) or !reference.isValueUse()) continue;
        var matching_source_rows: usize = 0;
        for (snapshot.references) |source_reference| {
            if (std.meta.eql(source_reference.reference, reference)) matching_source_rows += 1;
        }
        if (matching_source_rows != 1) return false;
    }
    return true;
}

fn sameNodeValue(expected: ast_mod.Node, actual: ast_mod.Node) bool {
    if (expected.tag != actual.tag or !std.meta.eql(expected.span, actual.span)) return false;
    return switch (expected.tag) {
        .identifier_reference,
        .binding_identifier,
        .string_literal,
        .assignment_target_identifier,
        .import_default_specifier,
        .import_namespace_specifier,
        => std.meta.eql(expected.data.string_ref, actual.data.string_ref),
        .import_specifier => std.meta.eql(expected.data.binary, actual.data.binary),
        .import_attribute => std.meta.eql(expected.data.binary, actual.data.binary),
        else => false,
    };
}

fn importDeclarationHasOnlyInlineTypeSpecifiers(
    ast: *const Ast,
    import_decl: module_parser.ImportDeclExtras,
) bool {
    if (import_decl.is_type_only or import_decl.specs_len == 0 or
        import_decl.specs_start > ast.extra_data.items.len or
        import_decl.specs_len > ast.extra_data.items.len - import_decl.specs_start) return false;
    var i: u32 = 0;
    while (i < import_decl.specs_len) : (i += 1) {
        const spec_idx: ast_mod.NodeIndex = @fromBackingInt(
            @intCast(ast.extra_data.items[import_decl.specs_start + i]),
        );
        if (spec_idx.isNone() or @backingInt(spec_idx) >= ast.nodes.items.len) return false;
        const spec = ast.getNode(spec_idx);
        if (spec.tag != .import_specifier or
            spec.data.binary.flags != module_parser.SPEC_FLAG_TYPE_ONLY) return false;
    }
    return true;
}

fn importDeclarationHasInlineTypeSpecifier(
    ast: *const Ast,
    import_decl: module_parser.ImportDeclExtras,
) bool {
    if (import_decl.is_type_only or import_decl.specs_len == 0 or
        import_decl.specs_start > ast.extra_data.items.len or
        import_decl.specs_len > ast.extra_data.items.len - import_decl.specs_start) return false;
    var i: u32 = 0;
    while (i < import_decl.specs_len) : (i += 1) {
        const spec_idx: ast_mod.NodeIndex = @fromBackingInt(
            @intCast(ast.extra_data.items[import_decl.specs_start + i]),
        );
        if (spec_idx.isNone() or @backingInt(spec_idx) >= ast.nodes.items.len) return false;
        const spec = ast.getNode(spec_idx);
        if (spec.tag == .import_specifier and
            spec.data.binary.flags == module_parser.SPEC_FLAG_TYPE_ONLY) return true;
    }
    return false;
}

fn isValidSourceTextSpan(ast: *const Ast, span: @import("lexer/token.zig").Span) bool {
    return span.start & Ast.STRING_TABLE_BIT == 0 and span.end & Ast.STRING_TABLE_BIT == 0 and
        span.start < span.end and span.end <= ast.source.len;
}

fn isSingleIdentifierSourceText(allocator: std.mem.Allocator, source_text: []const u8) bool {
    var scanner = Scanner.init(allocator, source_text) catch return false;
    defer scanner.deinit();
    scanner.next() catch return false;
    if (scanner.token.kind != .identifier or scanner.token.span.start != 0 or
        scanner.token.span.end != source_text.len) return false;
    scanner.next() catch return false;
    return scanner.token.kind == .eof;
}

fn isValidAstTextSpan(ast: *const Ast, span: @import("lexer/token.zig").Span) bool {
    const start_is_string_table = span.start & Ast.STRING_TABLE_BIT != 0;
    const end_is_string_table = span.end & Ast.STRING_TABLE_BIT != 0;
    if (start_is_string_table != end_is_string_table) return false;
    const start = @as(usize, @intCast(span.start & ~Ast.STRING_TABLE_BIT));
    const end = @as(usize, @intCast(span.end & ~Ast.STRING_TABLE_BIT));
    const text_len = if (start_is_string_table) ast.string_table.items.len else ast.source.len;
    return start < end and end <= text_len;
}

/// A value-form import in `declare namespace N { ... }` is still type-only.
/// Admit it only if its import node is an actual descendant of an ambient named
/// namespace whose complete source subtree has no output node, SymbolId, or
/// analyzer-owned declaration.
fn collectErasedAmbientNamedNamespaceImportProofs(
    transformer: *const Transformer,
    output_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    import_proofs: *std.AutoHashMapUnmanaged(u32, bool),
) bool {
    const ast = transformer.ast;
    const source_count = transformer.parser_node_count;
    if (source_count == 0 or source_count > ast.nodes.items.len or
        source_count > transformer.symbol_ids.items.len) return false;

    // A non-global ambient namespace can contain a nested global augmentation.
    // Do not let the outer namespace's erased-subtree proof accidentally
    // attribute imports from that global augmentation to the outer namespace.
    var global_namespace_imports: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer global_namespace_imports.deinit(transformer.allocator);
    for (ast.nodes.items[0..source_count], 0..) |node, raw| {
        if (node.tag != .ts_module_declaration or node.data.binary.flags != 1) continue;
        if (!isValidSourceTextSpan(ast, node.span)) return false;
        const name_idx = node.data.binary.left;
        if (name_idx.isNone() or @backingInt(name_idx) >= source_count) continue;
        const name_node = ast.getNode(name_idx);
        if (name_node.tag != .binding_identifier) continue;
        if (!isValidSourceTextSpan(ast, name_node.span)) return false;
        const namespace_name = Scanner.decodeIdentifierEscapesAlloc(
            transformer.allocator,
            ast.getText(name_node.span),
        ) catch return false;
        if (!std.mem.eql(u8, namespace_name, "global")) continue;
        const global_subtree = ast_walk.collectReachableNodeIndicesFrom(
            transformer.allocator,
            ast,
            @fromBackingInt(@intCast(raw)),
        ) catch return false;
        defer transformer.allocator.free(global_subtree);
        for (global_subtree) |source_raw| {
            if (source_raw >= source_count) return false;
            if (ast.getNode(@fromBackingInt(@intCast(source_raw))).tag == .import_declaration)
                global_namespace_imports.put(transformer.allocator, source_raw, {}) catch return false;
        }
    }

    for (ast.nodes.items[0..source_count], 0..) |node, raw| {
        if (node.tag != .ts_module_declaration or node.data.binary.flags != 1) continue;
        if (!isValidSourceTextSpan(ast, node.span)) return false;
        const name_idx = node.data.binary.left;
        if (name_idx.isNone() or @backingInt(name_idx) >= source_count) continue;
        const name_node = ast.getNode(name_idx);
        if (name_node.tag != .binding_identifier) continue;
        if (!isValidSourceTextSpan(ast, name_node.span)) return false;
        const namespace_name = Scanner.decodeIdentifierEscapesAlloc(
            transformer.allocator,
            ast.getText(name_node.span),
        ) catch return false;
        if (std.mem.eql(u8, namespace_name, "global")) continue;
        const body_idx = node.data.binary.right;
        if (body_idx.isNone() or @backingInt(body_idx) >= source_count) continue;
        const body_tag = ast.getNode(body_idx).tag;
        if (body_tag != .block_statement and body_tag != .ts_module_block) continue;

        const namespace_subtree = ast_walk.collectReachableNodeIndicesFrom(
            transformer.allocator,
            ast,
            @fromBackingInt(@intCast(raw)),
        ) catch return false;
        defer transformer.allocator.free(namespace_subtree);
        var namespace_imports: std.ArrayList(u32) = .empty;
        defer namespace_imports.deinit(transformer.allocator);
        var erased_namespace = true;
        for (namespace_subtree) |source_raw| {
            if (source_raw >= source_count or source_raw >= transformer.symbol_ids.items.len) {
                erased_namespace = false;
                continue;
            }
            const source_node = ast.getNode(@fromBackingInt(@intCast(source_raw)));
            if (source_node.tag == .import_declaration) {
                if (global_namespace_imports.contains(source_raw)) continue;
                namespace_imports.append(transformer.allocator, source_raw) catch return false;
            }
            if (output_nodes.contains(source_raw) or transformer.symbol_ids.items[source_raw] != null) {
                erased_namespace = false;
            }
        }
        if (namespace_imports.items.len == 0) continue;
        if (erased_namespace) {
            for (transformer.symbols) |symbol| {
                if (!isValidSourceTextSpan(ast, symbol.name) or
                    !isValidSourceTextSpan(ast, symbol.declaration_span)) return false;
                if (symbol.declaration_span.end > symbol.declaration_span.start and
                    symbol.declaration_span.start >= node.span.start and
                    symbol.declaration_span.end <= node.span.end)
                {
                    erased_namespace = false;
                    break;
                }
            }
        }
        for (namespace_imports.items) |source_raw| {
            if (import_proofs.contains(source_raw)) continue;
            import_proofs.put(transformer.allocator, source_raw, erased_namespace) catch return false;
        }
    }
    return true;
}

/// Import-equals inside `declare namespace N` is erased with the ambient
/// namespace, even though standalone import-equals normally emits a `const`.
/// Keep the lenient transform graph only when every such declaration is inside
/// a named, non-global ambient namespace whose complete subtree has no output
/// nodes, SymbolIds, or analyzer-owned declarations. A same-named surviving
/// reference is permitted only as an exact unresolved source read.
fn erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
) bool {
    const ast = transformer.ast;
    const source_count = transformer.parser_node_count;
    if (root.isNone() or source_count == 0 or source_count > ast.nodes.items.len or
        source_count > transformer.symbol_ids.items.len) return false;

    const output_reachable = ast_walk.collectReachableNodeIndicesFrom(
        transformer.allocator,
        ast,
        root,
    ) catch return false;
    defer transformer.allocator.free(output_reachable);
    var output_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_nodes.deinit(transformer.allocator);
    var output_export_local_reference_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_export_local_reference_nodes.deinit(transformer.allocator);
    for (output_reachable) |raw| {
        const output_node = ast.getNode(@fromBackingInt(@intCast(raw)));
        output_nodes.put(transformer.allocator, raw, {}) catch return false;
        if (output_node.tag == .export_specifier and (output_node.data.binary.flags & 1) == 0) {
            const local_reference = output_node.data.binary.left;
            if (local_reference.isNone() or @backingInt(local_reference) >= ast.nodes.items.len) return false;
            output_export_local_reference_nodes.put(
                transformer.allocator,
                @backingInt(local_reference),
                {},
            ) catch return false;
        }
    }

    const output_references = reference_walk.collectIdentifierReferences(
        transformer.allocator,
        ast,
        root,
    ) catch return false;
    defer transformer.allocator.free(output_references);
    var output_reference_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_reference_nodes.deinit(transformer.allocator);
    for (output_references) |reference| {
        output_reference_nodes.put(
            transformer.allocator,
            @backingInt(reference),
            {},
        ) catch return false;
    }

    var import_names: std.StringHashMapUnmanaged(void) = .empty;
    defer import_names.deinit(transformer.allocator);
    var unresolved_ambient_import_read_names: std.StringHashMapUnmanaged(void) = .empty;
    defer unresolved_ambient_import_read_names.deinit(transformer.allocator);
    var covered_import_equals: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer covered_import_equals.deinit(transformer.allocator);
    var found_import_equals = false;

    for (ast.nodes.items[0..source_count]) |node| {
        if (node.tag != .ts_import_equals_declaration) continue;
        found_import_equals = true;
        if (!isValidSourceTextSpan(ast, node.span) or
            node.data.binary.flags != 0) return false;
        const local_idx = node.data.binary.left;
        const value_idx = node.data.binary.right;
        if (local_idx.isNone() or @backingInt(local_idx) >= source_count or
            value_idx.isNone() or @backingInt(value_idx) >= source_count) return false;
        const local_node = ast.getNode(local_idx);
        if (local_node.tag != .identifier_reference or
            !isValidSourceTextSpan(ast, local_node.span) or
            local_node.span.start < node.span.start or local_node.span.end > node.span.end or
            !isSingleIdentifierSourceText(
                transformer.allocator,
                ast.getText(local_node.span),
            )) return false;
        const local_name = Scanner.decodeIdentifierEscapesAlloc(
            transformer.allocator,
            ast.getText(local_node.span),
        ) catch return false;
        if (local_name.len == 0 or import_names.contains(local_name)) return false;
        import_names.put(transformer.allocator, local_name, {}) catch return false;
    }
    if (!found_import_equals or import_names.count() == 0) return false;

    for (ast.nodes.items[0..source_count], 0..) |node, raw| {
        if (node.tag != .ts_module_declaration or node.data.binary.flags != 1) continue;
        if (!isValidSourceTextSpan(ast, node.span)) return false;
        const name_idx = node.data.binary.left;
        const body_idx = node.data.binary.right;
        if (name_idx.isNone() or @backingInt(name_idx) >= source_count or
            body_idx.isNone() or @backingInt(body_idx) >= source_count) return false;
        const name_node = ast.getNode(name_idx);
        if (name_node.tag != .binding_identifier or !isValidSourceTextSpan(ast, name_node.span) or
            name_node.span.start < node.span.start or name_node.span.end > node.span.end or
            !isSingleIdentifierSourceText(
                transformer.allocator,
                ast.getText(name_node.span),
            )) continue;
        const namespace_name = Scanner.decodeIdentifierEscapesAlloc(
            transformer.allocator,
            ast.getText(name_node.span),
        ) catch return false;
        const is_global_namespace = std.mem.eql(u8, namespace_name, "global");
        const body_tag = ast.getNode(body_idx).tag;
        if (body_tag != .block_statement and body_tag != .ts_module_declaration and
            body_tag != .ts_module_block) continue;

        const namespace_subtree = ast_walk.collectReachableNodeIndicesFrom(
            transformer.allocator,
            ast,
            @fromBackingInt(@intCast(raw)),
        ) catch return false;
        defer transformer.allocator.free(namespace_subtree);
        var namespace_import_equals: std.ArrayList(u32) = .empty;
        defer namespace_import_equals.deinit(transformer.allocator);
        var namespace_is_erased = !output_nodes.contains(@intCast(raw));
        for (namespace_subtree) |source_raw| {
            if (source_raw >= source_count or source_raw >= transformer.symbol_ids.items.len) return false;
            const source_node = ast.getNode(@fromBackingInt(@intCast(source_raw)));
            if (source_node.tag == .ts_import_equals_declaration) {
                namespace_import_equals.append(transformer.allocator, source_raw) catch return false;
            }
            if (output_nodes.contains(source_raw) or transformer.symbol_ids.items[source_raw] != null) {
                namespace_is_erased = false;
            }
        }
        if (namespace_import_equals.items.len == 0) continue;
        // A global augmentation may be nested beneath another ambient
        // namespace in malformed or future parser shapes; never let the outer
        // namespace proof accidentally admit its import-equals declaration.
        if (is_global_namespace) return false;
        if (namespace_is_erased) {
            for (transformer.symbols) |symbol| {
                if (!isValidSourceTextSpan(ast, symbol.name) or
                    !isValidSourceTextSpan(ast, symbol.declaration_span)) return false;
                if (symbol.declaration_span.end > symbol.declaration_span.start and
                    symbol.declaration_span.start >= node.span.start and
                    symbol.declaration_span.end <= node.span.end)
                {
                    namespace_is_erased = false;
                    break;
                }
            }
        }
        if (!namespace_is_erased) return false;
        for (namespace_import_equals.items) |source_raw| {
            if (covered_import_equals.contains(source_raw)) continue;
            covered_import_equals.put(transformer.allocator, source_raw, {}) catch return false;
            const import_node = ast.getNode(@fromBackingInt(source_raw));
            const local_idx = import_node.data.binary.left;
            if (local_idx.isNone() or @backingInt(local_idx) >= source_count) return false;
            const local_node = ast.getNode(local_idx);
            if (local_node.tag != .identifier_reference or !isValidSourceTextSpan(ast, local_node.span)) return false;
            const local_name = Scanner.decodeIdentifierEscapesAlloc(
                transformer.allocator,
                ast.getText(local_node.span),
            ) catch return false;
            if (!import_names.contains(local_name)) return false;
            unresolved_ambient_import_read_names.put(transformer.allocator, local_name, {}) catch return false;
        }
    }

    // `ts_import_equals_declaration` is only the allowed lenient blocker here.
    // Any other unsupported runtime syntax, or one outside a proven ambient
    // namespace, keeps the existing analyzer fallback.
    for (ast.nodes.items[0..source_count], 0..) |node, raw| {
        if (!isLenientUnhandledRuntimeSyntax(ast, node)) continue;
        if (node.tag != .ts_import_equals_declaration or
            !covered_import_equals.contains(@intCast(raw))) return false;
    }
    if (covered_import_equals.count() == 0) return false;

    for (output_reachable) |raw| {
        const output_node = ast.getNode(@fromBackingInt(@intCast(raw)));
        const is_output_binding = output_node.tag == .binding_identifier;
        const is_output_reference = output_reference_nodes.contains(@intCast(raw)) or
            output_node.tag == .jsx_identifier;
        if (!is_output_binding and !is_output_reference) continue;
        if (!isValidAstTextSpan(ast, output_node.span)) return false;
        const output_name = Scanner.decodeIdentifierEscapesAlloc(
            transformer.allocator,
            ast.getText(output_node.span),
        ) catch return false;
        if (!import_names.contains(output_name)) continue;
        if (is_output_binding) return false;
        if (unresolved_ambient_import_read_names.contains(output_name) and
            !output_export_local_reference_nodes.contains(@intCast(raw)) and
            output_node.tag == .identifier_reference and
            isExactUnresolvedSourceRead(transformer, &output_reference_nodes, @intCast(raw), output_name)) continue;
        return false;
    }
    return true;
}

/// A runtime import-equals binding can keep the source semantic graph in
/// lenient JavaScript mode when the transform emits exactly one binding with
/// the source SymbolId and every RHS reference keeps its source identity.
/// Ambient import-equals declarations have no analyzed binding and stay on
/// the separate erased-subtree proof above.
fn runtimeImportEqualsBindingsHaveExactOutputIdentity(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
) bool {
    const BindingSummary = struct {
        count: usize = 0,
        span_start: u32 = 0,
        span_end: u32 = 0,
    };
    const ast = transformer.ast;
    const source_count = transformer.parser_node_count;
    if (root.isNone() or source_count == 0 or source_count > ast.nodes.items.len or
        source_count > transformer.symbol_ids.items.len) return false;

    const output_reachable = ast_walk.collectReachableNodeIndicesFrom(
        transformer.allocator,
        ast,
        root,
    ) catch return false;
    defer transformer.allocator.free(output_reachable);
    const output_references = reference_walk.collectIdentifierReferences(
        transformer.allocator,
        ast,
        root,
    ) catch return false;
    defer transformer.allocator.free(output_references);

    var output_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_nodes.deinit(transformer.allocator);
    for (output_reachable) |raw| {
        output_nodes.put(transformer.allocator, raw, {}) catch return false;
    }

    var output_bindings: std.AutoHashMapUnmanaged(u32, BindingSummary) = .empty;
    defer output_bindings.deinit(transformer.allocator);
    for (output_reachable) |raw| {
        if (raw >= transformer.symbol_ids.items.len) return false;
        const node = ast.getNode(@fromBackingInt(@intCast(raw)));
        if (node.tag != .binding_identifier) continue;
        const symbol_id = transformer.symbol_ids.items[raw] orelse return false;
        if (symbol_id >= transformer.symbols.len) return false;
        var summary = output_bindings.get(symbol_id) orelse @as(BindingSummary, .{});
        if (summary.count == 0) {
            summary.span_start = node.span.start;
            summary.span_end = node.span.end;
        }
        summary.count += 1;
        output_bindings.put(transformer.allocator, symbol_id, summary) catch return false;
    }

    var output_reference_ids: std.AutoHashMapUnmanaged(u32, ?u32) = .empty;
    defer output_reference_ids.deinit(transformer.allocator);
    var output_reference_counts: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    defer output_reference_counts.deinit(transformer.allocator);
    for (output_references) |reference| {
        const raw = @backingInt(reference);
        if (raw >= ast.nodes.items.len or raw >= transformer.symbol_ids.items.len or
            output_reference_ids.contains(raw)) return false;
        const symbol_id = transformer.symbol_ids.items[raw];
        output_reference_ids.put(transformer.allocator, raw, symbol_id) catch return false;
        if (symbol_id) |sid| {
            const count = output_reference_counts.get(sid) orelse 0;
            output_reference_counts.put(transformer.allocator, sid, count + 1) catch return false;
        }
    }

    var source_reference_ids: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer source_reference_ids.deinit(transformer.allocator);
    for (transformer.references) |reference| {
        const raw = @backingInt(reference.node_index);
        if (raw >= source_count) continue;
        const symbol_id = @backingInt(reference.symbol_id);
        if (symbol_id >= transformer.symbols.len or source_reference_ids.contains(raw)) return false;
        source_reference_ids.put(transformer.allocator, raw, symbol_id) catch return false;
    }

    var import_equals_symbol_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer import_equals_symbol_ids.deinit(transformer.allocator);
    var found_import_equals = false;
    for (ast.nodes.items[0..source_count], 0..) |node, raw| {
        if (isLenientUnhandledRuntimeSyntax(ast, node) and node.tag != .ts_import_equals_declaration) {
            return false;
        }
        if (node.tag != .ts_import_equals_declaration) continue;
        found_import_equals = true;
        if (!isValidSourceTextSpan(ast, node.span) or node.data.binary.flags != 0 or
            output_nodes.contains(@intCast(raw))) return false;

        const local_idx = node.data.binary.left;
        const value_idx = node.data.binary.right;
        if (local_idx.isNone() or @backingInt(local_idx) >= source_count or
            value_idx.isNone() or @backingInt(value_idx) >= source_count) return false;
        const local_node = ast.getNode(local_idx);
        if (local_node.tag != .identifier_reference or !isValidSourceTextSpan(ast, local_node.span) or
            local_node.span.start < node.span.start or local_node.span.end > node.span.end) return false;
        const local_raw = @backingInt(local_idx);
        const symbol_id = transformer.symbol_ids.items[local_raw] orelse return false;
        if (symbol_id >= transformer.symbols.len) return false;
        const symbol = transformer.symbols[symbol_id];
        if (symbol.scope_id.isNone() or @backingInt(symbol.scope_id) >= transformer.scopes.len or
            symbol.kind != .variable_const or
            symbol.name.start != local_node.span.start or symbol.name.end != local_node.span.end or
            symbol.declaration_span.start != node.span.start or symbol.declaration_span.end != node.span.end)
        {
            return false;
        }

        const binding_summary = output_bindings.get(symbol_id) orelse return false;
        if (binding_summary.count != 1 or binding_summary.span_start != local_node.span.start or
            binding_summary.span_end != local_node.span.end or import_equals_symbol_ids.contains(symbol_id)) return false;
        import_equals_symbol_ids.put(transformer.allocator, symbol_id, {}) catch return false;

        const rhs_references = reference_walk.collectIdentifierReferences(
            transformer.allocator,
            ast,
            value_idx,
        ) catch return false;
        defer transformer.allocator.free(rhs_references);
        for (rhs_references) |source_ref| {
            if (@backingInt(source_ref) >= source_count) return false;
            const source_ref_node = ast.getNode(source_ref);
            if (source_ref_node.tag != .identifier_reference or !isValidSourceTextSpan(ast, source_ref_node.span)) {
                return false;
            }
            const source_ref_symbol = source_reference_ids.get(@backingInt(source_ref));
            if (source_ref_symbol) |sid| {
                if (sid >= transformer.symbols.len or sid == symbol_id) return false;
            }
            const source_ref_name = Scanner.decodeIdentifierEscapesAlloc(
                transformer.allocator,
                ast.getText(source_ref_node.span),
            ) catch return false;
            if (source_ref_symbol) |sid| {
                const expected_name = transformer.symbols[sid].name;
                if (!isValidSourceTextSpan(ast, expected_name)) return false;
                const decoded_expected_name = Scanner.decodeIdentifierEscapesAlloc(
                    transformer.allocator,
                    ast.getText(expected_name),
                ) catch return false;
                if (!std.mem.eql(u8, source_ref_name, decoded_expected_name)) return false;
            } else {
                const unresolved = transformer.unresolved_references orelse return false;
                if (!unresolved.contains(source_ref_name)) return false;
            }
            const output_ref_symbol = output_reference_ids.get(@backingInt(source_ref)) orelse return false;
            if (output_ref_symbol != source_ref_symbol or !isValidAstTextSpan(ast, source_ref_node.span)) return false;
        }
    }
    if (!found_import_equals) return false;

    var source_alias_reference_counts: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    defer source_alias_reference_counts.deinit(transformer.allocator);
    var source_reference_iterator = source_reference_ids.iterator();
    while (source_reference_iterator.next()) |entry| {
        const raw = entry.key_ptr.*;
        const symbol_id = entry.value_ptr.*;
        if (!import_equals_symbol_ids.contains(symbol_id)) continue;
        const reference: ast_mod.NodeIndex = @fromBackingInt(@intCast(raw));
        const node = ast.getNode(reference);
        if (node.tag != .identifier_reference or !isValidSourceTextSpan(ast, node.span)) return false;
        const symbol = transformer.symbols[symbol_id];
        if (!isValidSourceTextSpan(ast, symbol.name) or
            !std.mem.eql(u8, ast.getText(node.span), ast.getText(symbol.name))) return false;
        const output_symbol_id = output_reference_ids.get(raw) orelse return false;
        if (output_symbol_id != symbol_id) return false;
        const count = source_alias_reference_counts.get(symbol_id) orelse 0;
        source_alias_reference_counts.put(transformer.allocator, symbol_id, count + 1) catch return false;
    }

    var import_equals_symbol_iterator = import_equals_symbol_ids.keyIterator();
    while (import_equals_symbol_iterator.next()) |symbol_id| {
        const source_count_for_alias = source_alias_reference_counts.get(symbol_id.*) orelse 0;
        const output_count_for_alias = output_reference_counts.get(symbol_id.*) orelse 0;
        if (source_count_for_alias != output_count_for_alias) return false;
    }
    return true;
}

fn hasReachableOutputBindingNamed(
    transformer: *const Transformer,
    reachable: []const u32,
    decoded_name: []const u8,
) bool {
    for (reachable) |raw| {
        if (raw >= transformer.ast.nodes.items.len) return true;
        const node = transformer.ast.nodes.items[raw];
        if (node.tag == .binding_identifier and
            Scanner.identifierValueEquals(transformer.ast.getText(node.span), decoded_name)) return true;
    }
    return false;
}

const ErasedTypeImportExternalCandidate = struct {
    import_node_index: ast_mod.NodeIndex,
    import_node: ast_mod.Node,
    import_local_node_index: ast_mod.NodeIndex,
    import_local_node: ast_mod.Node,
    inline_specifier_identity: ?RuntimeImportSpecifierIdentity,
    import_symbol_id: u32,
    import_symbol: SemanticSymbol,
    reference_node_index: ast_mod.NodeIndex,
    reference_node: ast_mod.Node,
    reference: SemanticReference,
};

const ErasedTypeImportLocalCandidate = struct {
    import_node_index: ast_mod.NodeIndex,
    import_node: ast_mod.Node,
    import_local_node_index: ast_mod.NodeIndex,
    import_local_node: ast_mod.Node,
    inline_specifier_identity: ?RuntimeImportSpecifierIdentity,
};

/// A declaration-level `import type`, an all-inline-type import, or an inline
/// type specifier in a mixed import can leave malformed value reads after
/// erasure. Detach only an exact source read and carry explicit external-name
/// evidence. Writes, generated aliases, captures, and same-named output
/// bindings stay on the analyzer fallback path.
fn detachErasedTypeImportExternalReads(
    allocator: std.mem.Allocator,
    transformer: *Transformer,
    analyzer: *SemanticAnalyzer,
    root: ast_mod.NodeIndex,
    maybe_shadow_snapshot: ?TypeImportShadowIdentitySnapshot,
    maybe_runtime_import_identity_snapshot: ?RuntimeImportIdentitySnapshot,
) Transformer.Error!bool {
    if (maybe_shadow_snapshot == null) return false;
    if (root.isNone() or transformer.parser_node_count == 0 or
        transformer.parser_node_count > transformer.ast.nodes.items.len or
        transformer.parser_node_count > transformer.symbol_ids.items.len) return false;

    const reachable = ast_walk.collectReachableNodeIndicesFrom(allocator, transformer.ast, root) catch
        return error.OutOfMemory;
    defer allocator.free(reachable);
    var reachable_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer reachable_nodes.deinit(allocator);
    for (reachable) |raw| try reachable_nodes.put(allocator, raw, {});

    const output_references = reference_walk.collectIdentifierReferences(
        allocator,
        transformer.ast,
        root,
    ) catch return error.OutOfMemory;
    defer allocator.free(output_references);
    var output_reference_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_reference_nodes.deinit(allocator);
    for (output_references) |reference| try output_reference_nodes.put(allocator, @backingInt(reference), {});

    var candidates: std.ArrayListUnmanaged(ErasedTypeImportExternalCandidate) = .empty;
    defer candidates.deinit(allocator);
    var import_locals: std.ArrayListUnmanaged(ErasedTypeImportLocalCandidate) = .empty;
    defer import_locals.deinit(allocator);
    var candidate_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer candidate_nodes.deinit(allocator);
    var seen_import_symbols: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen_import_symbols.deinit(allocator);

    for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |import_node, import_raw| {
        if (import_node.tag != .import_declaration or import_node.data.extra >= transformer.ast.extra_data.items.len or
            transformer.ast.extra_data.items.len - import_node.data.extra < 6) continue;
        const import_decl = module_parser.readImportDeclExtras(transformer.ast, import_node.data.extra);
        if (import_decl.phase != .none or import_decl.specs_start > transformer.ast.extra_data.items.len or
            import_decl.specs_len > transformer.ast.extra_data.items.len - import_decl.specs_start) continue;
        const inline_type_only = importDeclarationHasOnlyInlineTypeSpecifiers(transformer.ast, import_decl);
        if (!import_decl.is_type_only and !inline_type_only) continue;

        var spec_offset: u32 = 0;
        while (spec_offset < import_decl.specs_len) : (spec_offset += 1) {
            const spec_raw = transformer.ast.extra_data.items[import_decl.specs_start + spec_offset];
            if (spec_raw >= transformer.parser_node_count) continue;
            const spec_index: ast_mod.NodeIndex = @fromBackingInt(@intCast(spec_raw));
            const spec_node = transformer.ast.getNode(spec_index);
            const local_index = switch (spec_node.tag) {
                .import_specifier => if ((import_decl.is_type_only and spec_node.data.binary.flags == 0) or
                    (inline_type_only and spec_node.data.binary.flags == module_parser.SPEC_FLAG_TYPE_ONLY))
                    spec_node.data.binary.right
                else
                    continue,
                .import_default_specifier, .import_namespace_specifier => if (import_decl.is_type_only)
                    spec_index
                else
                    continue,
                else => continue,
            };
            if (local_index.isNone() or @backingInt(local_index) >= transformer.parser_node_count) continue;
            const local_raw = @backingInt(local_index);
            const local_node = transformer.ast.getNode(local_index);
            if ((local_node.tag != .identifier_reference and
                local_node.tag != .import_default_specifier and
                local_node.tag != .import_namespace_specifier) or
                !isValidSourceTextSpan(transformer.ast, local_node.span) or
                local_raw >= transformer.symbol_ids.items.len) continue;
            try import_locals.append(allocator, .{
                .import_node_index = @fromBackingInt(@intCast(import_raw)),
                .import_node = import_node,
                .import_local_node_index = local_index,
                .import_local_node = local_node,
                .inline_specifier_identity = null,
            });
        }
    }

    if (maybe_runtime_import_identity_snapshot) |runtime_snapshot| {
        for (runtime_snapshot.inline_type_specifiers) |identity| {
            const imported_index = identity.imported_index orelse return false;
            const imported_node = identity.imported_node orelse return false;
            const local_raw = @backingInt(identity.local_index);
            const specifier_raw = @backingInt(identity.specifier_index);
            const imported_raw = @backingInt(imported_index);
            if (local_raw >= transformer.parser_node_count or specifier_raw >= transformer.parser_node_count or
                imported_raw >= transformer.parser_node_count or
                local_raw >= transformer.ast.nodes.items.len or
                specifier_raw >= transformer.ast.nodes.items.len or
                imported_raw >= transformer.ast.nodes.items.len or
                identity.import_span.start >= identity.specifier_node.span.start or
                identity.import_span.end <= identity.specifier_node.span.end or
                identity.specifier_node.tag != .import_specifier or
                identity.specifier_node.data.binary.flags != module_parser.SPEC_FLAG_TYPE_ONLY or
                identity.specifier_node.data.binary.right != identity.local_index or
                identity.specifier_node.data.binary.left != imported_index or
                identity.local_node.tag != .identifier_reference or
                !sameNodeValue(identity.specifier_node, transformer.ast.getNode(identity.specifier_index)) or
                !sameNodeValue(identity.local_node, transformer.ast.getNode(identity.local_index)) or
                !sameNodeValue(imported_node, transformer.ast.getNode(imported_index))) return false;

            var matching_import: ?ast_mod.NodeIndex = null;
            for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
                if (node.tag != .import_declaration or !std.meta.eql(node.span, identity.import_span)) continue;
                if (matching_import != null) return false;
                matching_import = @fromBackingInt(@intCast(raw));
            }
            const import_index = matching_import orelse return false;
            const import_node = transformer.ast.getNode(import_index);
            if (import_node.data.extra >= transformer.ast.extra_data.items.len or
                transformer.ast.extra_data.items.len - import_node.data.extra < 6) return false;
            const import_decl = module_parser.readImportDeclExtras(transformer.ast, import_node.data.extra);
            if (import_decl.is_type_only or import_decl.phase != .none or
                import_decl.specs_start > transformer.ast.extra_data.items.len or
                import_decl.specs_len > transformer.ast.extra_data.items.len - import_decl.specs_start or
                !isValidSourceTextSpan(transformer.ast, identity.local_node.span) or
                !isValidSourceTextSpan(transformer.ast, imported_node.span) or
                !isValidSourceTextSpan(transformer.ast, identity.specifier_node.span)) return false;
            try import_locals.append(allocator, .{
                .import_node_index = import_index,
                .import_node = import_node,
                .import_local_node_index = identity.local_index,
                .import_local_node = identity.local_node,
                .inline_specifier_identity = identity,
            });
        }
    }

    for (import_locals.items) |local_candidate| {
        const import_node = local_candidate.import_node;
        const local_index = local_candidate.import_local_node_index;
        const local_node = local_candidate.import_local_node;
        const local_raw = @backingInt(local_index);
        if (local_raw >= transformer.parser_node_count or local_raw >= transformer.symbol_ids.items.len or
            local_raw >= transformer.ast.nodes.items.len or
            !sameNodeValue(local_node, transformer.ast.getNode(local_index))) return false;
        if (local_candidate.inline_specifier_identity) |identity| {
            const imported_index = identity.imported_index orelse return false;
            const imported_node = identity.imported_node orelse return false;
            if (identity.specifier_index.isNone() or @backingInt(identity.specifier_index) >= transformer.parser_node_count or
                @backingInt(imported_index) >= transformer.parser_node_count or
                @backingInt(identity.specifier_index) >= transformer.ast.nodes.items.len or
                @backingInt(imported_index) >= transformer.ast.nodes.items.len or
                !std.meta.eql(identity.import_span, import_node.span) or
                identity.local_index != local_index or
                identity.specifier_node.tag != .import_specifier or
                identity.specifier_node.data.binary.flags != module_parser.SPEC_FLAG_TYPE_ONLY or
                identity.specifier_node.data.binary.right != local_index or
                identity.specifier_node.data.binary.left != imported_index or
                !sameNodeValue(identity.specifier_node, transformer.ast.getNode(identity.specifier_index)) or
                !sameNodeValue(imported_node, transformer.ast.getNode(imported_index))) return false;
        }
        const symbol_id = transformer.symbol_ids.items[local_raw] orelse continue;
        if (symbol_id >= transformer.symbols.len or seen_import_symbols.contains(symbol_id)) continue;
        const raw_local_name = transformer.ast.getText(local_node.span);
        const local_name = Scanner.decodeIdentifierEscapesAlloc(allocator, raw_local_name) catch continue;
        defer if (local_name.ptr != raw_local_name.ptr) allocator.free(local_name);
        if (local_name.len == 0) continue;
        const symbol = transformer.symbols[symbol_id];
        if (symbol.kind != .import_binding or symbol.scope_id.isNone() or
            symbol.scope_id.toIndex() >= transformer.scope_maps.len or
            transformer.scope_maps[symbol.scope_id.toIndex()].get(local_name) != @as(?usize, @intCast(symbol_id)) or
            symbol.name.start != local_node.span.start or symbol.name.end != local_node.span.end or
            symbol.declaration_span.start < import_node.span.start or
            symbol.declaration_span.end > import_node.span.end) continue;
        if (local_candidate.inline_specifier_identity) |identity| {
            if (symbol_id != identity.symbol_id or symbol.scope_id != identity.symbol_scope or
                !std.meta.eql(symbol.name, identity.symbol_name) or
                !std.meta.eql(symbol.declaration_span, identity.symbol_declaration)) return false;
        }

        if (hasReachableOutputBindingNamed(transformer, reachable, local_name)) continue;

        var found_reference = false;
        var safe = true;
        for (transformer.references) |reference| {
            if (@backingInt(reference.symbol_id) != symbol_id or reference.flags.declare) continue;
            if (reference.node_index.isNone()) {
                safe = false;
                break;
            }
            const reference_raw = @backingInt(reference.node_index);
            if (!reachable_nodes.contains(reference_raw)) continue;
            if (reference_raw >= transformer.parser_node_count or
                reference_raw >= transformer.ast.nodes.items.len or
                reference_raw >= transformer.symbol_ids.items.len or
                transformer.symbol_ids.items[reference_raw] != @as(?u32, symbol_id) or
                !output_reference_nodes.contains(reference_raw) or
                transformer.ast.getNode(reference.node_index).tag != .identifier_reference or
                !std.meta.eql(reference.flags, .{ .read = true }) or
                reference.scope_id.isNone() or reference.scope_id.toIndex() >= transformer.scopes.len or
                !scopeResolvesNameToSymbol(transformer, reference.scope_id, local_name, symbol_id) or
                !Scanner.identifierNamesEqual(
                    transformer.ast.getText(transformer.ast.getNode(reference.node_index).span),
                    local_name,
                ) or
                (transformer.reference_origin_map.get(reference_raw) orelse reference_raw) != reference_raw or
                transformer.erased_type_import_external_references.contains(reference_raw) or
                candidate_nodes.contains(reference_raw))
            {
                safe = false;
                break;
            }
            try candidate_nodes.put(allocator, reference_raw, {});
            try candidates.append(allocator, .{
                .import_node_index = local_candidate.import_node_index,
                .import_node = import_node,
                .import_local_node_index = local_index,
                .import_local_node = local_node,
                .inline_specifier_identity = local_candidate.inline_specifier_identity,
                .import_symbol_id = symbol_id,
                .import_symbol = symbol,
                .reference_node_index = reference.node_index,
                .reference_node = transformer.ast.getNode(reference.node_index),
                .reference = reference,
            });
            found_reference = true;
        }
        if (!safe or !found_reference) {
            // Candidates are committed only after every live read for this
            // imported SymbolId passes the exact source-node checks.
            if (!safe) return false;
            continue;
        }
        try seen_import_symbols.put(allocator, symbol_id, {});
    }
    if (candidates.items.len == 0) return false;

    // A source ID with any other reachable output reference cannot be detached
    // as an external name, even if the ordinary reference table omitted it.
    for (output_references) |reference_index| {
        const raw = @backingInt(reference_index);
        if (raw >= transformer.symbol_ids.items.len) continue;
        const maybe_id = transformer.symbol_ids.items[raw] orelse continue;
        if (!seen_import_symbols.contains(maybe_id)) continue;
        if (!candidate_nodes.contains(raw)) return false;
    }

    const SemanticEditor = @import("semantic/editor.zig").SemanticEditor;
    var editor = SemanticEditor.init(
        allocator,
        transformer.ast,
        analyzer.symbols.items,
        analyzer.scopes.items,
        analyzer.scope_maps.items,
        analyzer.scope_owner_map,
        analyzer.references.items,
        analyzer.symbol_ids.items,
        analyzer.helper_scope_map,
    ) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
    defer editor.deinit();

    try transformer.explicit_global_reference_nodes.ensureUnusedCapacity(allocator, @intCast(candidates.items.len));
    try transformer.erased_type_import_external_references.ensureUnusedCapacity(allocator, @intCast(candidates.items.len));
    for (candidates.items) |candidate| {
        editor.removeReference(candidate.reference_node_index) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else false;
        };
    }
    const edited = editor.finish() catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
    analyzer.applyEdit(edited);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    for (candidates.items) |candidate| {
        const reference_raw = @backingInt(candidate.reference_node_index);
        if (reference_raw < transformer.symbol_ids.items.len) transformer.symbol_ids.items[reference_raw] = null;
        transformer.explicit_global_reference_nodes.putAssumeCapacity(reference_raw, {});
        transformer.erased_type_import_external_references.putAssumeCapacity(reference_raw, .{
            .import_node = candidate.import_node,
            .import_node_index = candidate.import_node_index,
            .import_local_node = candidate.import_local_node,
            .import_local_node_index = candidate.import_local_node_index,
            .inline_specifier = if (candidate.inline_specifier_identity) |identity| .{
                .specifier_index = identity.specifier_index,
                .specifier_node = identity.specifier_node,
                .imported_index = identity.imported_index.?,
                .imported_node = identity.imported_node.?,
            } else null,
            .import_symbol_id = candidate.import_symbol_id,
            .import_symbol = candidate.import_symbol,
            .reference_node = candidate.reference_node,
            .reference = candidate.reference,
        });
    }
    return true;
}

fn exactErasedTypeImportExternalReference(
    transformer: *const Transformer,
    output_reachable: []const u32,
    output_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    output_reference_nodes: *const std.AutoHashMapUnmanaged(u32, void),
    output_reference_raw: u32,
    decoded_name: []const u8,
) bool {
    if (output_reference_raw >= transformer.ast.nodes.items.len or
        output_reference_raw >= transformer.symbol_ids.items.len or
        !output_nodes.contains(output_reference_raw) or
        !output_reference_nodes.contains(output_reference_raw) or
        transformer.ast.getNode(@fromBackingInt(output_reference_raw)).tag != .identifier_reference or
        transformer.symbol_ids.items[output_reference_raw] != null or
        !transformer.explicit_global_reference_nodes.contains(output_reference_raw) or
        hasReachableOutputBindingNamed(transformer, output_reachable, decoded_name)) return false;

    const proof = transformer.erased_type_import_external_references.get(output_reference_raw) orelse return false;
    const import_raw = @backingInt(proof.import_node_index);
    const local_raw = @backingInt(proof.import_local_node_index);
    if (import_raw >= transformer.parser_node_count or import_raw >= transformer.ast.nodes.items.len or
        local_raw >= transformer.parser_node_count or local_raw >= transformer.ast.nodes.items.len or
        proof.import_node_index.isNone() or proof.import_local_node_index.isNone() or
        output_reference_raw >= transformer.parser_node_count or
        proof.import_symbol_id >= transformer.symbols.len or
        proof.import_node.tag != .import_declaration or
        transformer.ast.getNode(proof.import_node_index).tag != .import_declaration or
        !std.meta.eql(proof.import_node.span, transformer.ast.getNode(proof.import_node_index).span) or
        proof.import_node.data.extra != transformer.ast.getNode(proof.import_node_index).data.extra or
        !sameNodeValue(proof.import_local_node, transformer.ast.getNode(proof.import_local_node_index)) or
        !sameNodeValue(proof.reference_node, transformer.ast.getNode(@fromBackingInt(output_reference_raw))) or
        (proof.import_local_node.tag != .identifier_reference and
            proof.import_local_node.tag != .import_default_specifier and
            proof.import_local_node.tag != .import_namespace_specifier) or
        proof.reference_node.tag != .identifier_reference or
        transformer.symbol_ids.items[local_raw] != @as(?u32, proof.import_symbol_id) or
        proof.reference.node_index != @as(ast_mod.NodeIndex, @fromBackingInt(output_reference_raw)) or
        @backingInt(proof.reference.symbol_id) != proof.import_symbol_id or
        !std.meta.eql(proof.reference.flags, .{ .read = true }) or
        proof.reference.scope_id.isNone() or
        proof.reference.scope_id.toIndex() >= transformer.scopes.len) return false;

    const import_decl = module_parser.readImportDeclExtras(transformer.ast, proof.import_node.data.extra);
    var local_specifier_matches: usize = 0;
    if (proof.inline_specifier) |inline_proof| {
        const specifier_raw = @backingInt(inline_proof.specifier_index);
        const imported_raw = @backingInt(inline_proof.imported_index);
        if (import_decl.is_type_only or import_decl.phase != .none or
            import_decl.specs_len == 0 or
            import_decl.specs_start > transformer.ast.extra_data.items.len or
            import_decl.specs_len > transformer.ast.extra_data.items.len - import_decl.specs_start or
            specifier_raw >= transformer.parser_node_count or imported_raw >= transformer.parser_node_count or
            specifier_raw >= transformer.ast.nodes.items.len or imported_raw >= transformer.ast.nodes.items.len or
            output_nodes.contains(specifier_raw) or output_nodes.contains(imported_raw) or
            output_nodes.contains(local_raw) or
            inline_proof.specifier_index.isNone() or
            inline_proof.specifier_node.tag != .import_specifier or
            inline_proof.specifier_node.data.binary.flags != module_parser.SPEC_FLAG_TYPE_ONLY or
            inline_proof.specifier_node.data.binary.left != inline_proof.imported_index or
            inline_proof.specifier_node.data.binary.right != proof.import_local_node_index or
            !std.meta.eql(inline_proof.specifier_node.span, transformer.ast.getNode(inline_proof.specifier_index).span) or
            !std.meta.eql(inline_proof.imported_node.span, transformer.ast.getNode(inline_proof.imported_index).span) or
            !sameNodeValue(inline_proof.specifier_node, transformer.ast.getNode(inline_proof.specifier_index)) or
            !sameNodeValue(inline_proof.imported_node, transformer.ast.getNode(inline_proof.imported_index)) or
            !isValidSourceTextSpan(transformer.ast, inline_proof.specifier_node.span) or
            !isValidSourceTextSpan(transformer.ast, inline_proof.imported_node.span) or
            inline_proof.specifier_node.span.start < proof.import_node.span.start or
            inline_proof.specifier_node.span.end > proof.import_node.span.end or
            inline_proof.imported_node.span.start < inline_proof.specifier_node.span.start or
            inline_proof.imported_node.span.end > inline_proof.specifier_node.span.end) return false;

        var matching_source_imports: usize = 0;
        for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
            if (node.tag != .import_declaration or
                !std.meta.eql(node.span, proof.import_node.span)) continue;
            if (raw != import_raw) return false;
            matching_source_imports += 1;
        }
        if (matching_source_imports != 1) return false;
        var matching_output_imports: usize = 0;
        for (output_reachable) |raw| {
            const output_node = transformer.ast.getNode(@fromBackingInt(@intCast(raw)));
            if (output_node.tag == .import_declaration and
                std.meta.eql(output_node.span, proof.import_node.span)) matching_output_imports += 1;
        }
        if (matching_output_imports != 1) return false;
        local_specifier_matches = 1;
    } else {
        const inline_type_only = importDeclarationHasOnlyInlineTypeSpecifiers(transformer.ast, import_decl);
        if ((!import_decl.is_type_only and !inline_type_only) or import_decl.phase != .none or
            import_decl.specs_start > transformer.ast.extra_data.items.len or
            import_decl.specs_len > transformer.ast.extra_data.items.len - import_decl.specs_start) return false;
        var spec_offset: u32 = 0;
        while (spec_offset < import_decl.specs_len) : (spec_offset += 1) {
            const spec_raw = transformer.ast.extra_data.items[import_decl.specs_start + spec_offset];
            if (spec_raw >= transformer.parser_node_count) return false;
            const spec_index: ast_mod.NodeIndex = @fromBackingInt(@intCast(spec_raw));
            const spec = transformer.ast.getNode(spec_index);
            const is_local_specifier = switch (spec.tag) {
                .import_specifier => spec.data.binary.right == proof.import_local_node_index and
                    ((import_decl.is_type_only and spec.data.binary.flags == 0) or
                        (inline_type_only and spec.data.binary.flags == module_parser.SPEC_FLAG_TYPE_ONLY)),
                .import_default_specifier, .import_namespace_specifier => import_decl.is_type_only and
                    spec_index == proof.import_local_node_index,
                else => false,
            };
            if (!is_local_specifier) continue;
            local_specifier_matches += 1;
        }
    }
    if (local_specifier_matches != 1) return false;

    const ast_local_name = Scanner.decodeIdentifierEscapesAlloc(
        transformer.allocator,
        transformer.ast.getText(proof.import_local_node.span),
    ) catch return false;
    const output_name = Scanner.decodeIdentifierEscapesAlloc(
        transformer.allocator,
        transformer.ast.getText(proof.reference_node.span),
    ) catch {
        if (ast_local_name.ptr != transformer.ast.getText(proof.import_local_node.span).ptr)
            transformer.allocator.free(ast_local_name);
        return false;
    };
    defer if (output_name.ptr != transformer.ast.getText(proof.reference_node.span).ptr)
        transformer.allocator.free(output_name);
    defer if (ast_local_name.ptr != transformer.ast.getText(proof.import_local_node.span).ptr)
        transformer.allocator.free(ast_local_name);
    if (!std.mem.eql(u8, ast_local_name, decoded_name) or
        !std.mem.eql(u8, output_name, decoded_name)) return false;

    if (!scopeResolvesNameToSymbol(
        transformer,
        proof.reference.scope_id,
        ast_local_name,
        proof.import_symbol_id,
    )) return false;

    const symbol = transformer.symbols[proof.import_symbol_id];
    if (!typeImportShadowSymbolMatches(proof.import_symbol, symbol) or
        symbol.kind != .import_binding or symbol.scope_id.isNone() or
        symbol.scope_id.toIndex() >= transformer.scope_maps.len or
        transformer.scope_maps[symbol.scope_id.toIndex()].get(ast_local_name) !=
            @as(?usize, @intCast(proof.import_symbol_id))) return false;
    for (transformer.references) |reference| {
        if (reference.node_index == @as(ast_mod.NodeIndex, @fromBackingInt(output_reference_raw))) return false;
    }
    return true;
}

fn hasExactErasedConstEnumExternalReferenceOrigin(
    transformer: *const Transformer,
    reachable: []const u32,
    enum_symbol_ids: *const std.AutoHashMapUnmanaged(u32, void),
    output_reference_raw: u32,
    decoded_name: []const u8,
) bool {
    if (output_reference_raw >= transformer.ast.nodes.items.len or
        transformer.ast.nodes.items[output_reference_raw].tag != .identifier_reference or
        !transformer.explicit_global_reference_nodes.contains(output_reference_raw)) return false;
    const binding_raw = transformer.erased_const_enum_external_reference_origins.get(output_reference_raw) orelse return false;
    if (binding_raw >= transformer.parser_node_count or binding_raw >= transformer.ast.nodes.items.len or
        binding_raw >= transformer.symbol_ids.items.len or
        transformer.ast.nodes.items[binding_raw].tag != .binding_identifier or
        hasReachableOutputBindingNamed(transformer, reachable, decoded_name)) return false;
    const symbol_id = transformer.symbol_ids.items[binding_raw] orelse return false;
    if (symbol_id >= transformer.symbols.len or !enum_symbol_ids.contains(symbol_id)) return false;
    const source_binding = transformer.ast.nodes.items[binding_raw];
    const symbol = transformer.symbols[symbol_id];
    if (symbol.scope_id.isNone() or symbol.name.start != source_binding.span.start or
        symbol.name.end != source_binding.span.end) return false;

    var declaration_matches: usize = 0;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
        if (node.tag != .ts_enum_declaration) continue;
        const extra = node.data.extra;
        if (extra >= transformer.ast.extra_data.items.len or transformer.ast.extra_data.items.len - extra <= 3 or
            transformer.ast.extra_data.items[extra + 3] != 1 or
            transformer.ast.extra_data.items[extra] != binding_raw) continue;
        declaration_matches += 1;
        if (std.mem.indexOfScalar(u32, reachable, @intCast(raw)) != null) return false;
        const binding: ast_mod.NodeIndex = @fromBackingInt(@intCast(binding_raw));
        const source_name = transformer.ast.getText(transformer.ast.getNode(binding).span);
        if (!Scanner.identifierValueEquals(source_name, decoded_name)) return false;
    }
    return declaration_matches == 1;
}

fn constEnumIdentitiesAreAbsentOrExternalInOutput(transformer: *const Transformer, root: ast_mod.NodeIndex) bool {
    const ast = transformer.ast;
    const source_count = transformer.parser_node_count;
    if (root.isNone() or source_count == 0 or source_count > ast.nodes.items.len or
        source_count > transformer.symbol_ids.items.len) return false;
    const reachable = ast_walk.collectReachableNodeIndicesFrom(transformer.allocator, ast, root) catch return false;
    defer transformer.allocator.free(reachable);
    // The AST tag alone also covers static member/property names. Use the
    // reference walk for evaluated edges and include JSX names, which that walk
    // deliberately leaves outside its identifier-reference contract.
    const identifier_references = reference_walk.collectIdentifierReferences(
        transformer.allocator,
        ast,
        root,
    ) catch return false;
    defer transformer.allocator.free(identifier_references);
    var output_identifier_reference_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_identifier_reference_nodes.deinit(transformer.allocator);
    for (identifier_references) |reference| {
        output_identifier_reference_nodes.put(
            transformer.allocator,
            @backingInt(reference),
            {},
        ) catch return false;
    }

    var enum_symbol_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer enum_symbol_ids.deinit(transformer.allocator);
    var enum_names: std.StringHashMapUnmanaged(void) = .empty;
    defer enum_names.deinit(transformer.allocator);
    var unproven_local_enum_names: std.StringHashMapUnmanaged(void) = .empty;
    defer unproven_local_enum_names.deinit(transformer.allocator);
    var ambient_const_enum_names: std.StringHashMapUnmanaged(void) = .empty;
    defer ambient_const_enum_names.deinit(transformer.allocator);
    var found_const_enum = false;
    for (ast.nodes.items[0..source_count]) |node| {
        if (node.tag != .ts_enum_declaration) continue;
        const extra = node.data.extra;
        if (extra >= ast.extra_data.items.len or ast.extra_data.items.len - extra <= 3) return false;
        const flags = ast.extra_data.items[extra + 3];
        if (flags != 1 and flags != 3) continue;
        const is_ambient_const_enum = flags == 3;
        found_const_enum = true;

        const name_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[extra]));
        if (name_idx.isNone() or @backingInt(name_idx) >= source_count) return false;
        const name_node = ast.getNode(name_idx);
        if (name_node.tag != .binding_identifier or name_node.span.start < node.span.start or
            name_node.span.end > node.span.end) return false;
        const enum_name = Scanner.decodeIdentifierEscapesAlloc(
            transformer.allocator,
            ast.getText(name_node.span),
        ) catch return false;
        if (enum_name.len == 0) return false;
        if (transformer.symbol_ids.items[@backingInt(name_idx)]) |enum_symbol_id| {
            if (enum_symbol_id >= transformer.symbols.len) return false;
            const symbol = transformer.symbols[enum_symbol_id];
            if (symbol.scope_id.isNone()) return false;
            if (symbol.name.start != name_node.span.start or symbol.name.end != name_node.span.end) return false;
            enum_symbol_ids.put(transformer.allocator, enum_symbol_id, {}) catch return false;
        } else if (!is_ambient_const_enum) {
            // Lenient JavaScript analysis has no SymbolId for a local const
            // enum erased by the transformer. Its identity can be irrelevant
            // only when no same-named binding or reference survives in output;
            // otherwise the source graph cannot distinguish a shadow.
            unproven_local_enum_names.put(transformer.allocator, enum_name, {}) catch return false;
        }
        enum_names.put(transformer.allocator, enum_name, {}) catch return false;
        if (is_ambient_const_enum)
            ambient_const_enum_names.put(transformer.allocator, enum_name, {}) catch return false;
    }
    if (!found_const_enum) return false;

    for (reachable) |raw| {
        const output_node = ast.getNode(@fromBackingInt(@intCast(raw)));
        const output_symbol_id = if (raw < transformer.symbol_ids.items.len)
            transformer.symbol_ids.items[raw]
        else
            null;
        const is_output_binding = output_node.tag == .binding_identifier;
        const is_output_reference = output_identifier_reference_nodes.contains(@intCast(raw)) or
            output_node.tag == .jsx_identifier;
        if (is_output_binding or is_output_reference) {
            const output_name = Scanner.decodeIdentifierEscapesAlloc(
                transformer.allocator,
                ast.getText(output_node.span),
            ) catch return false;
            if (unproven_local_enum_names.contains(output_name)) {
                return false;
            }
        }
        if (output_node.tag == .ts_enum_declaration) {
            const extra = output_node.data.extra;
            if (extra >= ast.extra_data.items.len or ast.extra_data.items.len - extra <= 3) return false;
            const flags = ast.extra_data.items[extra + 3];
            if (flags == 1 or flags == 3) return false;
        }
        if (output_symbol_id) |symbol_id| {
            if ((is_output_binding or is_output_reference) and enum_symbol_ids.contains(symbol_id))
                return false;
            if (is_output_binding or is_output_reference) {
                const output_name = Scanner.decodeIdentifierEscapesAlloc(
                    transformer.allocator,
                    ast.getText(output_node.span),
                ) catch return false;
                if (ambient_const_enum_names.contains(output_name)) return false;
            }
        } else if (is_output_binding or is_output_reference) {
            const output_name = Scanner.decodeIdentifierEscapesAlloc(
                transformer.allocator,
                ast.getText(output_node.span),
            ) catch return false;
            if (enum_names.contains(output_name)) {
                if (ambient_const_enum_names.contains(output_name)) {
                    const unresolved = transformer.unresolved_references orelse return false;
                    const unresolved_nodes = transformer.unresolved_reference_nodes orelse return false;
                    if (output_node.tag != .identifier_reference or raw >= source_count or
                        !unresolved.contains(output_name) or !unresolved_nodes.contains(@intCast(raw))) return false;
                } else if (!hasExactErasedConstEnumExternalReferenceOrigin(
                    transformer,
                    reachable,
                    &enum_symbol_ids,
                    @intCast(raw),
                    output_name,
                )) return false;
            }
        }
    }
    return true;
}

const AmbientNamespaceKind = enum {
    string_module,
    global_namespace,
};

/// Ambient namespaces are type-only and the analyzer deliberately skips their
/// subtrees. Reuse the transform graph only when each declaration of the
/// requested kind and every source node beneath it are absent from output, with
/// no transform identity or semantic symbol attached to the subtree.
fn erasedAmbientNamespaceHasNoOutputSemanticFacts(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
    expected_kind: AmbientNamespaceKind,
) bool {
    const ast = transformer.ast;
    if (root.isNone() or transformer.parser_node_count == 0 or
        transformer.parser_node_count > ast.nodes.items.len) return false;
    const output_reachable = ast_walk.collectReachableNodeIndicesFrom(transformer.allocator, ast, root) catch return false;
    defer transformer.allocator.free(output_reachable);

    var output_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer output_nodes.deinit(transformer.allocator);
    for (output_reachable) |raw| {
        output_nodes.put(transformer.allocator, raw, {}) catch return false;
    }

    var found_namespace = false;
    for (ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .ts_module_declaration or node.data.binary.flags != 1) continue;
        if (raw >= transformer.parser_node_count) return false;
        const name_idx = node.data.binary.left;
        if (name_idx.isNone() or @backingInt(name_idx) >= ast.nodes.items.len) return false;
        const name_node = ast.getNode(name_idx);
        const matches_kind = switch (expected_kind) {
            .string_module => name_node.tag == .string_literal,
            .global_namespace => name_node.tag == .binding_identifier and
                std.mem.eql(u8, ast.getText(name_node.span), "global"),
        };
        if (!matches_kind) continue;
        found_namespace = true;

        if (output_nodes.contains(@intCast(raw))) return false;
        const body_idx = node.data.binary.right;
        if (!body_idx.isNone()) {
            if (@backingInt(body_idx) >= ast.nodes.items.len) return false;
            const body_tag = ast.getNode(body_idx).tag;
            if (body_tag != .block_statement and body_tag != .ts_module_block) return false;
        }

        const source_subtree = ast_walk.collectReachableNodeIndicesFrom(
            transformer.allocator,
            ast,
            @fromBackingInt(@intCast(raw)),
        ) catch return false;
        defer transformer.allocator.free(source_subtree);
        for (source_subtree) |source_raw| {
            if (source_raw >= transformer.parser_node_count or output_nodes.contains(source_raw) or
                source_raw >= transformer.symbol_ids.items.len) return false;
            if (transformer.symbol_ids.items[source_raw] != null) return false;
        }

        // Ambient declarations are skipped by SemanticAnalyzer. Treat any
        // symbol whose source declaration lies inside this module as evidence
        // that the skip/ownership assumption no longer holds.
        for (transformer.symbols) |symbol| {
            if (symbol.declaration_span.end > symbol.declaration_span.start and
                symbol.declaration_span.start >= node.span.start and
                symbol.declaration_span.end <= node.span.end) return false;
        }
    }
    return found_namespace;
}

fn erasedAmbientStringModuleHasNoOutputSemanticFacts(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
) bool {
    return erasedAmbientNamespaceHasNoOutputSemanticFacts(transformer, root, .string_module);
}

/// An ambient external module is type-only, so its analyzer-skipped subtree may
/// contain syntax that would normally force lenient-mode reanalysis. Admit that
/// syntax only when the existing exact erasure proof succeeds and every import
/// or otherwise unsupported node is structurally inside one of those erased
/// source subtrees.
fn erasedAmbientStringModuleContainsLenientGraphBlockers(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
) bool {
    if (!erasedAmbientStringModuleHasNoOutputSemanticFacts(transformer, root)) return false;

    const ast = transformer.ast;
    const source_count = transformer.parser_node_count;
    if (source_count == 0 or source_count > ast.nodes.items.len) return false;

    var ambient_subtree_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer ambient_subtree_nodes.deinit(transformer.allocator);
    var found_module = false;
    for (ast.nodes.items[0..source_count], 0..) |node, raw| {
        if (node.tag != .ts_module_declaration or node.data.binary.flags != 1) continue;
        const name_idx = node.data.binary.left;
        if (name_idx.isNone() or @backingInt(name_idx) >= ast.nodes.items.len) return false;
        if (ast.getNode(name_idx).tag != .string_literal) continue;
        found_module = true;

        const subtree = ast_walk.collectReachableNodeIndicesFrom(
            transformer.allocator,
            ast,
            @fromBackingInt(@intCast(raw)),
        ) catch return false;
        defer transformer.allocator.free(subtree);
        for (subtree) |source_raw| {
            if (source_raw >= source_count) return false;
            ambient_subtree_nodes.put(transformer.allocator, source_raw, {}) catch return false;
        }
    }
    if (!found_module) return false;

    for (ast.nodes.items[0..source_count], 0..) |node, raw| {
        if (node.tag != .import_declaration and !isLenientUnhandledRuntimeSyntax(ast, node) and
            !isAmbientGlobalNamespaceDeclaration(ast, node)) continue;
        if (!ambient_subtree_nodes.contains(@intCast(raw))) return false;
    }
    return true;
}

fn erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(
    transformer: *const Transformer,
    root: ast_mod.NodeIndex,
) bool {
    return erasedAmbientNamespaceHasNoOutputSemanticFacts(transformer, root, .global_namespace);
}

fn canMangleWithTransformFacts(
    options: TranspileOptions,
    parser: *const Parser,
    facts: AstFacts,
    exact_const_enum_graph: bool,
    exact_ambient_string_module_graph: bool,
    exact_ambient_global_namespace_graph: bool,
    exact_erased_import_graph: bool,
    exact_lenient_import_equals_graph: bool,
) bool {
    if (!options.minify_identifiers) return false;

    // emitDecoratorMetadata has a complete exact graph for TypeScript and
    // JavaScript legacy decorators. Flow type nodes serialize to generated
    // runtime metadata references (Object for Flow-only type shapes), whose
    // lexical identities the transform graph records. Flow is supported only
    // in JavaScript parser modes; mixed TS/Flow input stays on the analyzer.
    const metadata_mode_supported = options.experimental_decorators and if (parser.is_flow)
        (parser.source_mode != .ts and !facts.has_typescript_syntax)
    else switch (parser.source_mode) {
        .ts, .js_strict => true,
        .js_lenient => !facts.has_typescript_syntax,
    };
    if (options.emit_decorator_metadata and parser.ast.has_decorator and
        !metadata_mode_supported) return false;

    // Flow's type-only syntax does not change the exact graph edits made by
    // legacy decorator lowering. Keep Flow runtime constructs without complete
    // graph support behind the facts gate below.

    if (parser.is_flow) return !facts.has_flow_runtime_syntax_without_complete_graph;
    if (parser.source_mode == .ts) {
        return !facts.has_unhandled_runtime_syntax and
            !(options.emit_decorator_metadata and facts.has_unsupported_qualified_metadata_type_reference);
    }
    // Parser-removed `declare` names stay out of the runtime AST. Their sideband
    // is consumed by type-only export elision before analysis and does not make
    // the emitted semantic graph differ from the transform graph.
    if (parser.source_mode == .js_lenient) return (!facts.has_import_declaration or
        exact_ambient_string_module_graph or exact_erased_import_graph) and
        (!facts.has_typescript_syntax or
            ((!facts.has_lenient_unhandled_runtime_syntax or exact_ambient_string_module_graph or
                exact_lenient_import_equals_graph) and
                (!facts.has_lenient_const_enum_runtime_syntax or exact_const_enum_graph) and
                (!facts.has_lenient_ambient_string_module or exact_ambient_string_module_graph) and
                (!facts.has_lenient_ambient_global_namespace or exact_ambient_global_namespace_graph or
                    exact_ambient_string_module_graph)));
    if (parser.source_mode != .js_strict) return false;
    return true;
}

/// Single-file CommonJS codegen emits these free identifiers after the transform
/// semantic graph is built. Reserve them before mangling so a source binding cannot
/// be assigned one of those names, just as the post-transform analyzer used to do.
fn reserveCommonJsCodegenNames(allocator: std.mem.Allocator, reserved: *std.StringHashMapUnmanaged(void)) !void {
    const names = [_][]const u8{
        cg_options.default_cjs_exports_name,
        cg_options.default_cjs_module_name,
        "require",
        "Object",
        "__dirname",
        "__filename",
    };
    for (names) |name| try reserved.put(allocator, name, {});
}

/// New explicit-global references created during lowering are not present in
/// the parser's unresolved-name table. Reserve their names when the edited
/// transform graph drives mangling so a generated global cannot be captured.
fn reserveGeneratedExternalNames(
    allocator: std.mem.Allocator,
    reserved: *std.StringHashMapUnmanaged(void),
    ast: *const Ast,
    root: ast_mod.NodeIndex,
    symbol_ids: []const ?u32,
    explicit_global_nodes: []const u32,
) !void {
    const reachable = try ast_walk.collectReachableNodeIndicesFrom(allocator, ast, root);
    defer allocator.free(reachable);
    var reachable_set: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer reachable_set.deinit(allocator);
    for (reachable) |raw| try reachable_set.put(allocator, raw, {});

    for (explicit_global_nodes) |raw| {
        if (!reachable_set.contains(raw) or raw >= ast.nodes.items.len) continue;
        if (raw < symbol_ids.len and symbol_ids[raw] != null) continue;
        const node = ast.nodes.items[raw];
        switch (node.tag) {
            .identifier_reference, .assignment_target_identifier => {},
            else => continue,
        }
        const name = ast.getText(node.data.string_ref);
        if (name.len > 0) {
            try reserved.put(allocator, name, {});
            const decoded = try Scanner.decodeIdentifierEscapesAlloc(allocator, name);
            if (decoded.ptr != name.ptr) try reserved.put(allocator, decoded, {});
        }
    }
}

const StandaloneScopeSymbolMatch = union(enum) {
    none,
    unique: u32,
    ambiguous,
};

fn standaloneScopeSymbolMatches(transformer: *const Transformer, symbol_id: usize, scope: ScopeId, name: []const u8) bool {
    if (symbol_id >= transformer.symbols.len) return false;
    const symbol = transformer.symbols[symbol_id];
    if (symbol.scope_id != scope) return false;
    const symbol_name = if (symbol.synthetic_name.len > 0)
        symbol.synthetic_name
    else
        transformer.ast.getText(symbol.name);
    return Scanner.identifierNamesEqual(symbol_name, name);
}

fn findStandaloneScopeSymbol(transformer: *const Transformer, scope: ScopeId, name: []const u8) StandaloneScopeSymbolMatch {
    var found: ?u32 = null;
    for (transformer.symbols, 0..) |_, symbol_id| {
        if (!standaloneScopeSymbolMatches(transformer, symbol_id, scope, name)) continue;
        if (found != null and found.? != symbol_id) return .ambiguous;
        found = @intCast(symbol_id);
    }
    return if (found) |symbol_id| .{ .unique = symbol_id } else .none;
}

/// Return only a SymbolId that owns this exact lexical scope and spelling.
/// A stale map row may point at an outer same-name symbol, so recover a bad row
/// only from one existing local Symbol record. This never creates or reanalyzes
/// identities; ambiguity and contradictory map state fail closed.
/// Reports why the transformer gave up.
fn loweringError(transformer: *const Transformer, err: Transformer.Error, allocator: std.mem.Allocator, on_error: anytype, source: []const u8, file_path: []const u8, scanner: *const Scanner) TranspileError {
    const failure = transformer.failure orelse return if (err == error.OutOfMemory) error.OutOfMemory else error.TransformError;
    const message = failure.message(allocator) catch return error.OutOfMemory;
    if (on_error) |cb| cb(source, file_path, scanner, &.{.{
        .span = failure.span orelse .{ .start = 0, .end = 0 },
        .message = message,
        .kind = .semantic,
    }});
    return error.LoweringFailed;
}

fn standaloneScopeSymbolId(transformer: *const Transformer, scope: ScopeId, name: []const u8) error{TransformError}!?u32 {
    if (scope.isNone() or scope.toIndex() >= transformer.scope_maps.len or
        scope.toIndex() >= transformer.scopes.len) return error.TransformError;
    if (transformer.scope_maps[scope.toIndex()].get(name)) |mapped| {
        if (standaloneScopeSymbolMatches(transformer, mapped, scope, name)) return @intCast(mapped);
        return switch (findStandaloneScopeSymbol(transformer, scope, name)) {
            .unique => |symbol_id| @as(?u32, symbol_id),
            .none, .ambiguous => error.TransformError,
        };
    }
    return null;
}

/// Without identifier mangling there is no Mangler reservation pass to keep a
/// transform-created global out of a same-named lexical binding. Rename only
/// the exact source bindings visible from each marked output reference, and
/// expose those names to codegen by SymbolId. This is the standalone equivalent
/// of the bundler's explicit-global shadow resolution; the semantic graph and
/// its SymbolIds remain untouched.
fn reserveStandaloneExplicitGlobalShadows(
    allocator: std.mem.Allocator,
    transformer: *Transformer,
    root: ast_mod.NodeIndex,
    explicit_global_nodes: []const u32,
    output_names: *std.AutoHashMapUnmanaged(u32, []const u8),
) !void {
    if (explicit_global_nodes.len == 0 or root.isNone() or
        transformer.scopes.len == 0 or transformer.scope_maps.len == 0) return;

    const ParentFrame = struct { node: ast_mod.NodeIndex, parent: ?u32 };
    var stack: std.ArrayList(ParentFrame) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, .{ .node = root, .parent = null });
    var parents: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer parents.deinit(allocator);
    var ambiguous: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer ambiguous.deinit(allocator);
    var visited: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer visited.deinit(allocator);
    while (stack.pop()) |frame| {
        if (frame.node.isNone() or @backingInt(frame.node) >= transformer.ast.nodes.items.len) continue;
        const raw = @backingInt(frame.node);
        if (visited.contains(raw)) {
            if (frame.parent) |parent| {
                if (parents.get(raw)) |first_parent| {
                    if (first_parent != parent) try ambiguous.put(allocator, raw, {});
                }
            }
            continue;
        }
        try visited.put(allocator, raw, {});
        if (frame.parent) |parent| try parents.put(allocator, raw, parent);
        var children = ast_walk.children(transformer.ast, transformer.ast.getNode(frame.node));
        while (children.next()) |child| {
            if (!child.isNone()) try stack.append(allocator, .{ .node = child, .parent = raw });
        }
    }

    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    defer reserved.deinit(allocator);
    for (transformer.symbols) |symbol| {
        try reserveStandaloneOutputName(allocator, &reserved, transformer.ast.getText(symbol.name));
        try reserveStandaloneOutputName(allocator, &reserved, symbol.synthetic_name);
        try reserveStandaloneOutputName(allocator, &reserved, symbol.output_name_hint);
    }
    if (transformer.unresolved_references) |unresolved| {
        var names = unresolved.keyIterator();
        while (names.next()) |name| try reserveStandaloneOutputName(allocator, &reserved, name.*);
    }
    var taken = transformer.synthetic_taken.keyIterator();
    while (taken.next()) |name| try reserveStandaloneOutputName(allocator, &reserved, name.*);
    if (transformer.block_rename_map) |*renames| {
        var names = renames.valueIterator();
        while (names.next()) |name| try reserveStandaloneOutputName(allocator, &reserved, name.*);
    }
    var existing_overrides = output_names.iterator();
    while (existing_overrides.next()) |entry| try reserveStandaloneOutputName(allocator, &reserved, entry.value_ptr.*);
    for (explicit_global_nodes) |raw| {
        if (!visited.contains(raw) or raw >= transformer.ast.nodes.items.len) continue;
        const node = transformer.ast.nodes.items[raw];
        if (node.tag != .identifier_reference and node.tag != .assignment_target_identifier) continue;
        if (raw < transformer.symbol_ids.items.len and transformer.symbol_ids.items[raw] != null) continue;
        try reserveStandaloneOutputName(allocator, &reserved, transformer.ast.getText(node.data.string_ref));
    }

    var renamed_symbols: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer renamed_symbols.deinit(allocator);
    for (explicit_global_nodes) |raw| {
        if (!visited.contains(raw) or raw >= transformer.ast.nodes.items.len) continue;
        const node = transformer.ast.nodes.items[raw];
        if (node.tag != .identifier_reference and node.tag != .assignment_target_identifier) continue;
        if (raw < transformer.symbol_ids.items.len and transformer.symbol_ids.items[raw] != null) continue;
        const decoded = try Scanner.decodeIdentifierEscapesAlloc(allocator, transformer.ast.getText(node.data.string_ref));
        if (decoded.len == 0) continue;

        var use_scope: ?u32 = null;
        var node_cursor: ?u32 = raw;
        var node_hops: usize = 0;
        while (node_cursor) |current| : (node_hops += 1) {
            if (node_hops > transformer.ast.nodes.items.len) return error.TransformError;
            if (ambiguous.contains(current)) break;
            if (transformer.scope_owner_map.get(current)) |scope| {
                use_scope = scope;
                break;
            }
            node_cursor = parents.get(current);
        }
        var scope = use_scope orelse continue;

        // Match the bundler's dynamic-scope boundary: a dynamic scope at the
        // root disables these local spelling overrides; a nearer dynamic
        // scope stops the walk before changing bindings at or above it.
        if (transformer.scopes[0].blocksMangling()) continue;

        var scope_hops_again: usize = 0;
        while (true) : (scope_hops_again += 1) {
            if (scope >= transformer.scopes.len or scope_hops_again >= transformer.scopes.len)
                return error.TransformError;
            const scope_index: usize = @intCast(scope);
            const current_scope = transformer.scopes[scope_index];
            if (scope_index >= transformer.scope_maps.len) return error.TransformError;
            if (current_scope.blocksMangling()) break;
            if (try standaloneScopeSymbolId(transformer, @fromBackingInt(scope), decoded)) |local_symbol| {
                const symbol_id = try @import("semantic/native_name_affinity.zig").representative(
                    transformer.symbols,
                    @fromBackingInt(local_symbol),
                );
                const output_symbol = @backingInt(symbol_id);
                const selected_name = output_names.get(output_symbol) orelse
                    transformer.ast.getText(transformer.symbols[output_symbol].name);
                if (Scanner.identifierValueEquals(selected_name, decoded) and !renamed_symbols.contains(output_symbol)) {
                    var suffix: u32 = 1;
                    while (true) : (suffix += 1) {
                        const candidate = try std.fmt.allocPrint(allocator, "{s}${d}", .{ decoded, suffix });
                        if (reserved.contains(candidate)) continue;
                        try reserveStandaloneOutputName(allocator, &reserved, candidate);
                        try output_names.put(allocator, output_symbol, candidate);
                        try renamed_symbols.put(allocator, output_symbol, {});
                        break;
                    }
                }
            }
            if (current_scope.blocksMangling()) break;
            const parent_scope = transformer.scopes[scope].parent;
            if (parent_scope.isNone()) break;
            scope = parent_scope.toIndex();
        }
    }
}

fn reserveStandaloneOutputName(
    allocator: std.mem.Allocator,
    reserved: *std.StringHashMapUnmanaged(void),
    name: []const u8,
) !void {
    if (name.len == 0) return;
    try reserved.put(allocator, name, {});
    const decoded = try Scanner.decodeIdentifierEscapesAlloc(allocator, name);
    if (decoded.ptr != name.ptr) try reserved.put(allocator, decoded, {});
}

/// Globals that the texts of inline helpers name.
const inline_helper_globals = [_][]const u8{
    "Array",           "BigInt", "Error",   "Function",   "Map",       "Math",           "Object",
    "Promise",         "Proxy",  "RegExp",  "RangeError", "Reflect",   "Set",            "String",
    "SuppressedError", "Symbol", "WeakMap", "WeakSet",    "TypeError", "ReferenceError", "Buffer",
    "Uint8Array",      "atob",
};

fn inlineHelperText(allocator: std.mem.Allocator, transformer: *const Transformer, minify: bool) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try rt.appendRuntimeHelpersWithStandaloneLocalNames(&text, allocator, transformer.runtime_helpers, minify, transformer.runtime_es5_compat, .{
        .spread_intrinsics_isolated = transformer.spread_intrinsics_isolated,
        .spread_props = if (transformer.spread_props_used) "__spreadProps" else null,
        .spread_values = if (transformer.spread_values_used) "__spreadValues" else null,
        .native_setter = if (transformer.native_setter_used) "__nativeSetter" else null,
        .suspension_invoke = if (transformer.suspension_invoke_used) "__suspensionInvoke" else null,
        .class_methods = if (transformer.class_methods_used) "__classMethods" else null,
    });
    return text.items;
}

/// The helpers stand at the top of the file, so a variable of the file with the name of a global
/// that they use would be read by them: `const Object = 9` broke the `__extends` above it.
/// The mangler does not hand these names out. A proven root source binding that keeps its name,
/// because nothing is mangled or because it is exported, gets a collision-free SID-keyed one.
/// Match the existing explicit-global policy at dynamic-scope boundaries.
fn reserveStandaloneHelperGlobalShadows(
    allocator: std.mem.Allocator,
    transformer: *const Transformer,
    mangled_names: ?*const std.AutoHashMapUnmanaged(u32, []const u8),
    output_names: *std.AutoHashMapUnmanaged(u32, []const u8),
) !void {
    if (transformer.scopes.len == 0 or transformer.scopes[0].blocksMangling()) return;
    var helper_text: ?[]const u8 = null;
    var free_names: ?es_helpers.PrivateNameAllocator = null;
    defer if (free_names) |*names| names.deinit();
    for (transformer.symbols, 0..) |symbol, sid| {
        if (symbol.synthetic_kind != null or symbol.scope_id.isNone()) continue;
        const owner = symbol.scope_id.toIndex();
        if (owner >= transformer.scopes.len or owner >= transformer.scope_maps.len) return error.TransformError;
        const scope = transformer.scopes[owner];
        if (!scope.parent.isNone() or (scope.kind != .global and scope.kind != .module)) continue;
        const source_name = transformer.ast.getText(symbol.name);
        for (inline_helper_globals) |global| {
            if (!Scanner.identifierValueEquals(source_name, global)) continue;
            if (mangled_names) |names| if (names.get(@intCast(sid))) |name| if (!std.mem.eql(u8, name, global)) continue;
            const text = helper_text orelse try inlineHelperText(allocator, transformer, false);
            helper_text = text;
            if (countIdentifierOccurrences(text, global) == 0) continue;
            // Selection comes from the actual Symbol record above. This map
            // check proves that its source scope still publishes that SID.
            var found = false;
            var bindings = transformer.scope_maps[owner].iterator();
            while (bindings.next()) |binding| {
                if (binding.value_ptr.* != sid) continue;
                if (!Scanner.identifierValueEquals(binding.key_ptr.*, global)) return error.TransformError;
                found = true;
            }
            if (!found) continue;
            const selected = output_names.get(@intCast(sid)) orelse source_name;
            if (!Scanner.identifierValueEquals(selected, global)) continue;
            if (free_names == null) {
                free_names = try es_helpers.PrivateNameAllocator.init(allocator, transformer.ast);
                var existing_names = output_names.valueIterator();
                while (existing_names.next()) |name| {
                    const decoded = try Scanner.decodeIdentifierEscapesAlloc(allocator, name.*);
                    if (!free_names.?.reserved.contains(decoded))
                        try free_names.?.reserved.put(allocator, try allocator.dupe(u8, decoded), {});
                }
            }
            try output_names.put(allocator, @intCast(sid), try free_names.?.makeUniqueName(global));
        }
    }
}

/// Runtime helper preambles are emitted as text, so the mangler cannot see the
/// locals declared inside a helper body. A helper referenced from a helper body
/// (another helper, or itself) could otherwise receive a short name that one
/// of those locals shadows (`r.value instanceof i`). Keep such helpers on their
/// fixed spelling; helpers referenced only from user code still shrink (#5449).
fn keepHelpersReferencedFromHelperBodies(
    allocator: std.mem.Allocator,
    helpers: @import("transformer/transformer.zig").RuntimeHelpers,
    minify_whitespace: bool,
    es5_compat: bool,
    runtime_helper_aliases: *const std.StringHashMapUnmanaged([]const u8),
    symbols: []const @import("semantic/symbol.zig").Symbol,
    ast: *const Ast,
    keep: *std.DynamicBitSet,
    reserved: *std.StringHashMapUnmanaged(void),
) !void {
    var preamble: std.ArrayList(u8) = .empty;
    defer preamble.deinit(allocator);
    try rt.appendRuntimeHelpers(&preamble, allocator, helpers, minify_whitespace, es5_compat);
    for (symbols, 0..) |sym, i| {
        if (sym.synthetic_kind != .runtime_helper_preamble) continue;
        const name = if (sym.synthetic_name.len > 0) sym.synthetic_name else ast.getText(sym.name);
        // A source binding can force the transform-time helper spelling to a
        // collision-free alias (for example `__await2`). The static template
        // still contains the canonical spelling until emission rewrites it,
        // so count that canonical spelling when deciding whether the helper
        // must keep its name. Otherwise the mangler can choose a template-local
        // name such as `n`, which is shadowed by `step(n, r)` in the raw async
        // generator helper.
        var template_name = name;
        var aliases = runtime_helper_aliases.iterator();
        while (aliases.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.*, name)) {
                template_name = entry.key_ptr.*;
                break;
            }
        }
        // One occurrence is the helper's own `var name =` declaration.
        if (countIdentifierOccurrences(preamble.items, template_name) < 2) continue;
        keep.set(i);
        try reserved.put(allocator, name, {});
    }
}

fn countIdentifierOccurrences(text: []const u8, name: []const u8) usize {
    if (name.len == 0) return 0;
    var count: usize = 0;
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, text, start, name)) |pos| {
        start = pos + 1;
        if (pos > 0 and isIdentifierByte(text[pos - 1])) continue;
        const end = pos + name.len;
        if (end < text.len and isIdentifierByte(text[end])) continue;
        count += 1;
    }
    return count;
}

fn isIdentifierByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

/// Flow enum codegen inserts these free identifiers without AST reference
/// nodes. Reserve them so minified source bindings cannot capture the runtime.
fn reserveFlowEnumCodegenNames(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    reserved: *std.StringHashMapUnmanaged(void),
) error{OutOfMemory}!void {
    for (ast.nodes.items) |node| {
        if (node.tag != .flow_enum_declaration) continue;
        try reserved.put(allocator, "require", {});
        try reserved.put(allocator, "Symbol", {});
        return;
    }
}

/// ES2022 and newer targets can still require lowering. The syntax check
/// below rejects using declarations and classes, and inspects each regexp.
/// Codegen preserves the hashbang for every target. Any other unsupported
/// feature, including a future flag or an explicit override, needs the editor.
fn targetAllowsUnchangedJavaScript(options: *const TranspileOptions) bool {
    const target = options.es_target orelse return !options.unsupported.hasAny();
    if (@backingInt(target) < @backingInt(TransformOptions.compat.ESTarget.es2022)) return false;
    var remaining = options.unsupported;
    remaining.hashbang = false;
    remaining.using = false;
    remaining.decorator_auto_accessor = false;
    remaining.regex_duplicate_named_groups = false;
    remaining.regex_modifiers = false;
    return !remaining.hasAny();
}

/// This is an output optimization only. Keep JS on the full source semantic
/// plan, including its diagnostics and exact declaration anchors. Only accept
/// syntax for which this target has no edits to make. New syntax must go
/// through the editor until proven inert.
fn isUnchangedJavaScriptCandidate(options: TranspileOptions, parser: *const Parser, analyzer: *const SemanticAnalyzer, flags: runtime_port.Flags) bool {
    return !flags.transpile_fast_path_disabled and !flags.debug_symbol_coverage and
        !flags.debug_synthetic_coverage and options.stop_after == null and
        !optionsRequireTransformSemantic(options) and targetAllowsUnchangedJavaScript(&options) and
        options.module_format == .esm and
        parser.source_mode == .js_strict and !parser.is_flow and !parser.ast.has_jsx and !parser.ast.has_decorator and
        analyzer.errors.items.len == 0 and analyzer.scopes.items.len != 0 and !analyzer.scopes.items[0].blocksMangling();
}

fn unchangedJavaScriptSyntax(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    options: *const TransformOptions,
    root: ast_mod.NodeIndex,
    reachable: *ast_walk.NodeMap(void),
) error{OutOfMemory}!bool {
    for (ast.nodes.items, 0..) |node, raw| switch (node.tag) {
        // Parsing a ? (b = f()) : c speculatively tries a typed arrow.
        // Its parameter and return type can stay in the arena after rollback.
        // A unary alternative like !1 also leaves a failed type (.invalid).
        // Only ignore nodes outside the program, including for failed types.
        .assignment_pattern,
        .invalid,
        .ts_type_reference,
        .ts_parenthesized_type,
        .ts_literal_type,
        .ts_null_keyword,
        .ts_void_keyword,
        .ts_undefined_keyword,
        .ts_this_type,
        .ts_type_query,
        .ts_type_literal,
        .ts_tuple_type,
        => {
            if (reachable.values.len == 0) reachable.* = try ast_walk.reachableSet(allocator, ast, root);
            if (reachable.contains(@intCast(raw))) return false;
        },
        .variable_declaration => if (ast.variableDeclarationKind(node).isUsing()) return false,
        .function_expression, .function_declaration => if (ast.functionBodyBlock(node) == null or
            ast.readExtra(node.data.extra, ast_mod.FunctionExtra.flags) != 0) return false,
        .formal_parameter => if (!ast.readExtraNode(node.data.extra, ast_mod.FormalParameterExtra.default).isNone()) return false,
        .regexp_literal => if (options.regexpMayNeedLowering(ast, node)) return false,
        .program, .elision, .boolean_literal, .null_literal, .numeric_literal, .string_literal, .this_expression => {},
        .identifier_reference, .binding_identifier, .assignment_target_identifier => {},
        .array_expression, .object_expression, .object_property, .computed_property_key => {},
        .unary_expression, .update_expression, .binary_expression, .logical_expression => {},
        .computed_member_expression, .static_member_expression, .call_expression, .new_expression => {},
        .conditional_expression, .assignment_expression, .sequence_expression, .parenthesized_expression => {},
        .block_statement, .empty_statement, .expression_statement, .if_statement, .switch_statement, .switch_case => {},
        .while_statement, .do_while_statement, .for_statement, .for_in_statement, .for_of_statement => {},
        .break_statement, .continue_statement, .return_statement, .throw_statement, .try_statement, .catch_clause => {},
        .labeled_statement, .debugger_statement, .directive, .hashbang => {},
        .variable_declarator, .formal_parameters, .function_body => {},
        else => return false,
    };
    return true;
}

fn buildTransformPlan(
    allocator: std.mem.Allocator,
    options: TranspileOptions,
    parser: *const Parser,
    ast: *const Ast,
    fast_path_disabled: bool,
) error{OutOfMemory}!TransformPlan {
    if (fast_path_disabled) return .{ .semantic = .full, .reason = .disabled_by_env };
    if (options.stop_after == .semantic) return .{ .semantic = .full, .reason = .stop_after_semantic };

    // Flow 는 `non_ts_source` 보다 먼저 분류 — `// @flow` 주석이 붙은 `.js` 입력이
    // generic JS fallback 으로 잘못 집계되지 않도록 한다.
    if (parser.is_flow) return .{ .semantic = .full, .reason = .flow_source };
    // JS 파일은 보존 의미가 TS 와 달라 (값 import 가 type-only 라도 side-effect 가능 등)
    // fast path 적용 범위에서 제외 — full semantic 경로에서 진단 손실 없이 처리.
    if (parser.source_mode != .ts) return .{ .semantic = .full, .reason = .non_ts_source };
    if (ast.has_jsx) return .{ .semantic = .full, .reason = .jsx_source };

    if (optionsRequireTransformSemantic(options)) {
        return .{ .semantic = .full, .reason = .option_requires_transform_semantic };
    }
    if (options.unsupported.hasAny() or options.es_target != null) {
        return .{ .semantic = .full, .reason = .target_requires_downlevel };
    }
    if (options.module_format != .esm) {
        return .{ .semantic = .full, .reason = .module_format_requires_semantic };
    }

    // 파서가 `export = expr` 을 NodeIndex.none 으로 drop 하므로 (parser/module.zig) AST tag
    // 검사로는 잡을 수 없음 — 소스 substring 으로만 감지 가능. 이후 facts 게이트보다 비싼
    // 스캔이지만, runtime-sensitive 검사보다 먼저 short-circuit 되는 편이 일관됨.
    if (std.mem.indexOf(u8, ast.source, "export =") != null) {
        return .{ .semantic = .full, .reason = .ast_requires_runtime_transform };
    }

    const facts = try collectAstFacts(allocator, ast);
    if (facts.has_non_named_import) {
        return .{ .semantic = .full, .reason = .import_shape_requires_full_semantic };
    }
    if (facts.has_runtime_sensitive_syntax) {
        return .{ .semantic = .full, .reason = .ast_requires_runtime_transform };
    }
    if (facts.has_import_declaration) {
        if (try hasUnsupportedNamedImportLocalBindingShadow(ast)) {
            return .{ .semantic = .full, .reason = .binding_shadow_requires_full_semantic };
        }
        return .{
            .semantic = .bindings,
            .reason = .named_import_binding_elision,
            .strip_types_only = true,
        };
    }

    return .{
        .semantic = .none,
        .reason = .simple_ts_strip,
        .strip_types_only = true,
    };
}

fn collectBindingLite(allocator: std.mem.Allocator, ast: *const Ast) !BindingLite {
    var bindings: std.ArrayList(BindingLite.NamedImport) = .empty;
    errdefer bindings.deinit(allocator);

    for (ast.nodes.items) |node| {
        if (node.tag != .import_declaration) continue;
        const import_decl = module_parser.readImportDeclExtras(ast, node.data.extra);
        if (import_decl.is_type_only) continue;
        var i: u32 = 0;
        while (i < import_decl.specs_len) : (i += 1) {
            const spec_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[import_decl.specs_start + i]));
            if (spec_idx.isNone()) continue;
            const spec = ast.getNode(spec_idx);
            if (spec.tag != .import_specifier) continue;
            if ((spec.data.binary.flags & module_parser.SPEC_FLAG_TYPE_ONLY) != 0) continue;

            const local_idx = spec.data.binary.right;
            if (local_idx.isNone()) continue;
            const local = ast.getNode(local_idx);
            try bindings.append(allocator, .{ .local_name = ast.getText(local.span) });
        }
    }

    var lite = BindingLite{ .named_imports = try bindings.toOwnedSlice(allocator) };
    if (lite.named_imports.len == 0) return lite;
    const no_shadowed_names: []const []const u8 = &.{};
    for (ast.nodes.items, 0..) |node, raw_idx| {
        if (node.tag != .program) continue;
        try markBindingLiteValueUses(ast, @fromBackingInt(@intCast(raw_idx)), &lite, true, no_shadowed_names);
        break;
    }
    return lite;
}

fn markBindingLiteUse(lite: *BindingLite, name: []const u8, shadowed_names: []const []const u8) void {
    if (string_list.contains(shadowed_names, name)) return;
    for (lite.named_imports) |*binding| {
        if (std.mem.eql(u8, binding.local_name, name)) {
            binding.used_as_value = true;
            return;
        }
    }
}

fn appendBindingLiteShadowName(buf: [][]const u8, len: *usize, name: []const u8) void {
    if (string_list.contains(buf[0..len.*], name)) return;
    // 상한 초과 shadow 는 그대로 두면 outer import 가 used 로 잘못 마킹될 위험이 있다 — over-conservative
    // 로 동작해 import 유지. 실제로는 한 함수에 binding_lite_max_shadows 개 동시 shadow 는 비현실적.
    if (len.* >= buf.len) return;
    buf[len.*] = name;
    len.* += 1;
}

fn collectBindingLitePatternShadows(ast: *const Ast, idx: ast_mod.NodeIndex, lite: *const BindingLite, buf: [][]const u8, len: *usize) error{OutOfMemory}!void {
    if (len.* >= buf.len) return;
    var it = try ast_walk.bindingIdentifiers(ast.allocator, ast, idx, .{ .cover_grammar_assignment = true });
    defer it.deinit();
    while (try it.next()) |leaf_idx| {
        const leaf = ast.getNode(leaf_idx);
        // import 이름과 매칭되는 binding 만 shadow set 에 추가. cover-grammar 결과인
        // identifier_reference / assignment_target_identifier 도 동일 처리.
        const name = ast.getText(leaf.span);
        if (lite.namedImportValueUse(name) != null) appendBindingLiteShadowName(buf, len, name);
    }
}

fn collectBindingLiteVariableDeclarationShadows(ast: *const Ast, node: ast_mod.Node, lite: *const BindingLite, buf: [][]const u8, len: *usize) error{OutOfMemory}!void {
    const list_start = ast.extra_data.items[node.data.extra + 1];
    const list_len = ast.extra_data.items[node.data.extra + 2];
    var i: u32 = 0;
    while (i < list_len) : (i += 1) {
        const decl_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[list_start + i]));
        if (decl_idx.isNone()) continue;
        const decl = ast.getNode(decl_idx);
        if (decl.tag != .variable_declarator) continue;
        try collectBindingLitePatternShadows(ast, @fromBackingInt(@intCast(ast.extra_data.items[decl.data.extra])), lite, buf, len);
    }
}

fn collectBindingLiteFunctionVarShadows(ast: *const Ast, idx: ast_mod.NodeIndex, lite: *const BindingLite, buf: [][]const u8, len: *usize) error{OutOfMemory}!void {
    const Ctx = struct {
        ast: *const Ast,
        lite: *const BindingLite,
        buf: [][]const u8,
        len: *usize,
    };
    const visit = struct {
        fn onBindingPattern(c: Ctx, binding_idx: ast_mod.NodeIndex) error{OutOfMemory}!bool {
            try collectBindingLitePatternShadows(c.ast, binding_idx, c.lite, c.buf, c.len);
            // buf 가 가득 차면 더 append 해도 silent drop 이라 더 순회할 이유가 없다.
            return c.len.* >= c.buf.len;
        }
    }.onBindingPattern;
    _ = try walkFunctionVarBindingPatterns(
        ast,
        idx,
        Ctx{ .ast = ast, .lite = lite, .buf = buf, .len = len },
        visit,
    );
}

fn collectBindingLiteFunctionExpressionNameShadow(ast: *const Ast, node: ast_mod.Node, lite: *const BindingLite, buf: [][]const u8, len: *usize) void {
    const name = functionExpressionInnerName(ast, node) orelse return;
    if (lite.namedImportValueUse(name) != null) appendBindingLiteShadowName(buf, len, name);
}

fn collectBindingLiteListLexicalShadows(ast: *const Ast, list: ast_mod.NodeList, lite: *const BindingLite, buf: [][]const u8, len: *usize) error{OutOfMemory}!void {
    if (list.start + list.len > ast.extra_data.items.len) return;
    var i: u32 = 0;
    while (i < list.len) : (i += 1) {
        const child_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(ast.extra_data.items[list.start + i]));
        if (child_idx.isNone()) continue;
        const child = ast.getNode(child_idx);
        if (child.tag == .variable_declaration and ast.variableDeclarationKind(child).isLexical()) {
            try collectBindingLiteVariableDeclarationShadows(ast, child, lite, buf, len);
        }
    }
}

fn markBindingLiteBlockScope(
    ast: *const Ast,
    node: ast_mod.Node,
    lite: *BindingLite,
    parent_shadowed: []const []const u8,
) error{OutOfMemory}!void {
    var shadow_buf: [binding_lite_max_shadows][]const u8 = undefined;
    var shadow_len: usize = 0;
    for (parent_shadowed) |name| appendBindingLiteShadowName(&shadow_buf, &shadow_len, name);
    try collectBindingLiteListLexicalShadows(ast, node.data.list, lite, &shadow_buf, &shadow_len);
    try markBindingLiteListValueUses(ast, node.data.list, lite, true, shadow_buf[0..shadow_len]);
}

fn markBindingPatternDefaultValueUses(ast: *const Ast, idx: ast_mod.NodeIndex, lite: *BindingLite, shadowed_names: []const []const u8) error{OutOfMemory}!void {
    if (idx.isNone()) return;
    const node = ast.getNode(idx);
    switch (node.tag) {
        .assignment_pattern,
        .assignment_expression,
        .assignment_target_with_default,
        => {
            try markBindingPatternDefaultValueUses(ast, node.data.binary.left, lite, shadowed_names);
            try markBindingLiteValueUses(ast, node.data.binary.right, lite, true, shadowed_names);
        },
        .array_pattern,
        .object_pattern,
        => try markBindingLiteListValueUses(ast, node.data.list, lite, false, shadowed_names),
        .binding_rest_element,
        .rest_element,
        .assignment_target_rest,
        => try markBindingPatternDefaultValueUses(ast, node.data.unary.operand, lite, shadowed_names),
        .binding_property,
        .assignment_target_property_identifier,
        .assignment_target_property_property,
        => try markBindingPatternDefaultValueUses(ast, node.data.binary.right, lite, shadowed_names),
        else => {},
    }
}

fn markBindingLiteListValueUses(ast: *const Ast, list: ast_mod.NodeList, lite: *BindingLite, value_context: bool, shadowed_names: []const []const u8) error{OutOfMemory}!void {
    if (list.start + list.len > ast.extra_data.items.len) return;
    var i: u32 = 0;
    while (i < list.len) : (i += 1) {
        try markBindingLiteValueUses(ast, @fromBackingInt(@intCast(ast.extra_data.items[list.start + i])), lite, value_context, shadowed_names);
    }
}

fn markBindingLiteFunctionScope(
    ast: *const Ast,
    lite: *BindingLite,
    parent_shadowed: []const []const u8,
    node: ast_mod.Node,
    params_idx: ast_mod.NodeIndex,
    body_idx: ast_mod.NodeIndex,
) error{OutOfMemory}!void {
    var shadow_buf: [binding_lite_max_shadows][]const u8 = undefined;
    var shadow_len: usize = 0;
    for (parent_shadowed) |name| appendBindingLiteShadowName(&shadow_buf, &shadow_len, name);
    collectBindingLiteFunctionExpressionNameShadow(ast, node, lite, &shadow_buf, &shadow_len);
    try collectBindingLitePatternShadows(ast, params_idx, lite, &shadow_buf, &shadow_len);
    try collectBindingLiteFunctionVarShadows(ast, body_idx, lite, &shadow_buf, &shadow_len);
    const combined = shadow_buf[0..shadow_len];
    try markBindingLiteValueUses(ast, params_idx, lite, false, combined);
    try markBindingLiteValueUses(ast, body_idx, lite, true, combined);
}

fn markBindingLiteValueUses(ast: *const Ast, idx: ast_mod.NodeIndex, lite: *BindingLite, value_context: bool, shadowed_names: []const []const u8) error{OutOfMemory}!void {
    // 반복 worklist(#4123): 원본은 generic descent(switch 의 else / value_context=true 인
    // assignment_expression)에서 같은 (value_context, shadowed_names)로 자식을 재귀 → 깊은
    // 좌결합 체인(`+` 등)에서 스택 오버플로우(실측 — named-import + 40000항). switch 본체를
    // markBindingLiteValueUsesNode(special→handled/true, generic→false)로 추출하고 generic
    // 노드만 worklist 로 평탄화한다. special 케이스의 sub-part 재귀(binding pattern/scope/value
    // 식)는 다시 이 wrapper 를 타며, 깊은 value 식은 generic→worklist 로 평탄화되어 얕다.
    // generic descent 동안 (value_context, shadowed_names)는 불변 → 단순 NodeIndex 스택으로 충분.
    const Push = struct {
        fn go(
            a: *const Ast,
            n: ast_mod.Node,
            st: *std.ArrayListUnmanaged(ast_mod.NodeIndex),
            cb: *std.ArrayListUnmanaged(ast_mod.NodeIndex),
        ) error{OutOfMemory}!void {
            try ast_walk.collectChildrenInto(a, n, cb, a.allocator);
            var i = cb.items.len; // 소스 순서 보존: 역순 push → LIFO pop 이 forward
            while (i > 0) {
                i -= 1;
                try st.append(a.allocator, cb.items[i]);
            }
        }
    };

    var stack: std.ArrayListUnmanaged(ast_mod.NodeIndex) = .empty;
    defer stack.deinit(ast.allocator);
    var child_buf: std.ArrayListUnmanaged(ast_mod.NodeIndex) = .empty;
    defer child_buf.deinit(ast.allocator);

    try stack.append(ast.allocator, idx);
    while (stack.pop()) |cur| {
        if (try markBindingLiteValueUsesNode(ast, cur, lite, value_context, shadowed_names)) continue; // special: 자체 처리됨
        // generic 노드: 자식을 같은 (value_context, shadowed_names)로 descend.
        try Push.go(ast, ast.getNode(cur), &stack, &child_buf);
    }
}

/// markBindingLiteValueUses 의 per-node 처리. special 케이스(자체적으로 sub-part 를 적절한
/// value_context 로 재귀)는 true 를, generic(자식을 같은 state 로 내려가야 하는 노드)은 false 를
/// 반환한다. wrapper(markBindingLiteValueUses)가 false 노드의 자식 descent 를 worklist 로 평탄화한다.
fn markBindingLiteValueUsesNode(ast: *const Ast, idx: ast_mod.NodeIndex, lite: *BindingLite, value_context: bool, shadowed_names: []const []const u8) error{OutOfMemory}!bool {
    // children() 는 extra_data 값을 그대로 yield 하므로(범위 검증 안 함) none 외에 out-of-range 도
    // 가능 → getNode 전 bounds 가드(true=처리됨 취급, wrapper 는 자식 push 안 함). scanChildren 동일.
    if (idx.isNone() or @backingInt(idx) >= ast.nodes.items.len) return true;
    const node = ast.getNode(idx);

    if (Transformer.isTypeOnlyNode(node.tag) or node.tag.isTypeOnlyDeclaration()) return true;

    switch (node.tag) {
        .identifier_reference,
        .assignment_target_identifier,
        => {
            if (value_context) markBindingLiteUse(lite, ast.getText(node.span), shadowed_names);
            return true;
        },
        .binding_identifier,
        .import_declaration,
        .import_specifier,
        .import_default_specifier,
        .import_namespace_specifier,
        .import_attribute,
        => return true,
        .block_statement,
        .function_body,
        => {
            try markBindingLiteBlockScope(ast, node, lite, shadowed_names);
            return true;
        },
        .catch_clause => {
            var shadow_buf: [binding_lite_max_shadows][]const u8 = undefined;
            var shadow_len: usize = 0;
            for (shadowed_names) |name| appendBindingLiteShadowName(&shadow_buf, &shadow_len, name);
            try collectBindingLitePatternShadows(ast, node.data.binary.left, lite, &shadow_buf, &shadow_len);
            try markBindingLiteValueUses(ast, node.data.binary.right, lite, true, shadow_buf[0..shadow_len]);
            return true;
        },
        .try_statement => {
            try markBindingLiteValueUses(ast, node.data.ternary.a, lite, true, shadowed_names);
            try markBindingLiteValueUses(ast, node.data.ternary.b, lite, true, shadowed_names);
            try markBindingLiteValueUses(ast, node.data.ternary.c, lite, true, shadowed_names);
            return true;
        },
        .export_specifier => {
            try markBindingLiteValueUses(ast, node.data.binary.left, lite, true, shadowed_names);
            return true;
        },
        .export_named_declaration => {
            const x = module_parser.readExportNamedExtras(ast, node.data.extra);
            try markBindingLiteValueUses(ast, x.decl, lite, true, shadowed_names);
            try markBindingLiteListValueUses(ast, .{ .start = x.specs_start, .len = x.specs_len }, lite, true, shadowed_names);
            return true;
        },
        .variable_declaration => {
            const list_start = ast.extra_data.items[node.data.extra + 1];
            const list_len = ast.extra_data.items[node.data.extra + 2];
            try markBindingLiteListValueUses(ast, .{ .start = list_start, .len = list_len }, lite, true, shadowed_names);
            return true;
        },
        .variable_declarator => {
            try markBindingPatternDefaultValueUses(ast, @fromBackingInt(@intCast(ast.extra_data.items[node.data.extra])), lite, shadowed_names);
            try markBindingLiteValueUses(ast, @fromBackingInt(@intCast(ast.extra_data.items[node.data.extra + 2])), lite, true, shadowed_names);
            return true;
        },
        .function_declaration,
        .function_expression,
        .function,
        => {
            const e = node.data.extra;
            try markBindingLiteFunctionScope(
                ast,
                lite,
                shadowed_names,
                node,
                @fromBackingInt(@intCast(ast.extra_data.items[e + 1])),
                @fromBackingInt(@intCast(ast.extra_data.items[e + 2])),
            );
            return true;
        },
        .arrow_function_expression => {
            const e = node.data.extra;
            try markBindingLiteFunctionScope(
                ast,
                lite,
                shadowed_names,
                node,
                @fromBackingInt(@intCast(ast.extra_data.items[e])),
                @fromBackingInt(@intCast(ast.extra_data.items[e + 1])),
            );
            return true;
        },
        .formal_parameters => {
            try markBindingLiteListValueUses(ast, node.data.list, lite, false, shadowed_names);
            return true;
        },
        .assignment_pattern,
        .assignment_target_with_default,
        => {
            try markBindingLiteValueUses(ast, node.data.binary.left, lite, false, shadowed_names);
            try markBindingLiteValueUses(ast, node.data.binary.right, lite, true, shadowed_names);
            return true;
        },
        // `(Foo = Bar()) =>` 같이 cover-grammar 로 패턴 자리에 남은 assignment_expression 은
        // value_context=false (formal_parameters 진입) 에서만 LHS=binding/RHS=value 로 쪼갠다.
        // expression context (`Foo = expr;`) 는 LHS 가 assignment_target_identifier 라 default
        // child walk 로 그대로 value_context=true 가 전파돼야 import 가 use 마킹된다(generic descent).
        .assignment_expression => {
            if (!value_context) {
                try markBindingLiteValueUses(ast, node.data.binary.left, lite, false, shadowed_names);
                try markBindingLiteValueUses(ast, node.data.binary.right, lite, true, shadowed_names);
                return true;
            }
        },
        .formal_parameter => {
            const e = node.data.extra;
            try markBindingPatternDefaultValueUses(ast, @fromBackingInt(@intCast(ast.extra_data.items[e])), lite, shadowed_names);
            try markBindingLiteValueUses(ast, @fromBackingInt(@intCast(ast.extra_data.items[e + 2])), lite, true, shadowed_names);
            return true;
        },
        .object_property => {
            const key = node.data.binary.left;
            const value = node.data.binary.right;
            if (value.isNone()) {
                try markBindingLiteValueUses(ast, key, lite, true, shadowed_names);
            } else {
                const key_node = ast.getNode(key);
                if (key_node.tag == .computed_property_key) try markBindingLiteValueUses(ast, key, lite, true, shadowed_names);
                try markBindingLiteValueUses(ast, value, lite, true, shadowed_names);
            }
            return true;
        },
        .static_member_expression,
        .private_field_expression,
        => {
            try markBindingLiteValueUses(ast, @fromBackingInt(@intCast(ast.extra_data.items[node.data.extra])), lite, true, shadowed_names);
            return true;
        },
        else => {},
    }

    // generic 노드(else, 또는 value_context=true 인 assignment_expression): wrapper 가 descend.
    return false;
}

/// Resolve the standalone helper's output spelling through the exact semantic
/// helper SymbolId. Name-only fallback remains for low-level transformers
/// without semantic ownership.
const StandaloneRuntimeHelperNameResolver = struct {
    transformer: *Transformer,
    final_renames: ?*const std.AutoHashMapUnmanaged(u32, []const u8) = null,
    final_output_names: ?*const std.AutoHashMapUnmanaged(u32, []const u8) = null,

    fn resolve(self: StandaloneRuntimeHelperNameResolver, base_name: []const u8, minify: bool) TranspileError![]const u8 {
        const transformer = self.transformer;
        const canonical_name = runtime_helper_names.helperName(base_name, minify);
        if (!transformer.semantic_edit_enabled or transformer.options.emit_runtime_helper_imports)
            return es_helpers.resolveRuntimeHelperName(transformer, canonical_name) catch return error.OutOfMemory;

        const symbol_id = transformer.runtime_helper_symbol_ids.get(base_name) orelse return error.TransformError;
        const raw_id = @backingInt(symbol_id);
        if (raw_id >= transformer.symbols.len) return error.TransformError;
        const symbol = transformer.symbols[raw_id];
        if (symbol.kind != .import_binding or symbol.synthetic_kind != .runtime_helper_preamble or
            !isRuntimeHelperStagingName(canonical_name, symbol.synthetic_name))
            return error.TransformError;
        if (self.final_renames) |renames| {
            if (renames.get(@intCast(raw_id))) |renamed| return renamed;
        }
        if (self.final_output_names) |names| {
            return names.get(@intCast(raw_id)) orelse error.TransformError;
        }
        return symbol.synthetic_name;
    }
};

/// Early collision resolution may append a numeric suffix to a helper's
/// canonical staging spelling. Keep the exact SymbolId check tied to that
/// helper family, so a corrupted helper-name index cannot return another
/// helper's otherwise-valid preamble binding.
fn isRuntimeHelperStagingName(canonical_name: []const u8, staging_name: []const u8) bool {
    if (std.mem.eql(u8, canonical_name, staging_name)) return true;
    if (!std.mem.startsWith(u8, staging_name, canonical_name)) return false;
    const suffix = staging_name[canonical_name.len..];
    if (suffix.len == 0) return false;
    const counter = std.fmt.parseInt(u32, suffix, 10) catch return false;
    return counter >= 2;
}

/// Choose late standalone names after lowering, from exact SymbolIds and the
/// complete output symbol set. Runtime helpers and generated locals consume
/// the same map for their emitted declarations and references.
fn buildStandaloneLateOutputNameOverrides(
    allocator: std.mem.Allocator,
    transformer: *const Transformer,
) TranspileError!std.AutoHashMapUnmanaged(u32, []const u8) {
    try validateDeferredOutputNameSymbols(allocator, transformer);
    var overrides: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    var reserved: std.StringHashMapUnmanaged(void) = .empty;
    defer reserved.deinit(allocator);
    var enum_source_symbols: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer enum_source_symbols.deinit(allocator);

    // An enum IIFE parameter intentionally shadows its own source enum
    // binding: `((E) => { E[E.A]... })(E || {})`. Keep that one source SID
    // available as the parameter's base name, while still reserving every
    // other source/generated name. The declaration span maps the virtual
    // parameter back to the exact enum name node, including merged enums.
    var needs_names = false;
    for (transformer.symbols) |symbol| {
        if (!shouldUseStandaloneLateOutputName(transformer, symbol)) continue;
        needs_names = true;
        if (symbol.synthetic_kind != .enum_iife_parameter) continue;
        if (enumIifeSourceSymbolId(transformer, symbol)) |source_id|
            try enum_source_symbols.put(allocator, source_id, {});
    }

    if (!needs_names) return overrides;

    for (transformer.symbols, 0..) |symbol, raw_id| {
        if (shouldUseStandaloneLateOutputName(transformer, symbol) or
            enum_source_symbols.contains(@intCast(raw_id))) continue;
        const raw_name = if (symbol.synthetic_name.len > 0)
            symbol.synthetic_name
        else
            transformer.ast.getText(symbol.name);
        if (raw_name.len > 0) try reserved.put(allocator, raw_name, {});
    }
    if (transformer.unresolved_references) |unresolved| {
        var names = unresolved.keyIterator();
        while (names.next()) |name| try reserved.put(allocator, name.*, {});
    }
    var generated_names = transformer.synthetic_taken.keyIterator();
    while (generated_names.next()) |name| {
        if (!isStandaloneLateOutputNameBase(transformer, name.*)) try reserved.put(allocator, name.*, {});
    }
    if (transformer.block_rename_map) |*renames| {
        var names = renames.valueIterator();
        while (names.next()) |name| try reserved.put(allocator, name.*, {});
    }

    for (transformer.symbols, 0..) |symbol, raw_id| {
        if (!shouldUseStandaloneLateOutputName(transformer, symbol)) continue;
        const base_name = if (symbol.output_name_hint.len > 0)
            symbol.output_name_hint
        else
            transformer.late_output_name_bases.get(symbol.synthetic_name) orelse symbol.synthetic_name;
        if (base_name.len == 0) return error.TransformError;

        var candidate = base_name;
        var suffix: usize = 2;
        while (try standaloneHelperNameIsUsed(
            allocator,
            transformer,
            &reserved,
            &enum_source_symbols,
            candidate,
        )) : (suffix += 1) {
            candidate = try std.fmt.allocPrint(allocator, "{s}{d}", .{ base_name, suffix });
        }
        try reserved.put(allocator, candidate, {});
        try overrides.put(allocator, @intCast(raw_id), candidate);
    }
    return overrides;
}

/// A deferred staging spelling must be represented by a late-name symbol.
/// Without this check a producer can reserve a readable output name, forget to
/// mark its exact SymbolId, and silently emit the staging spelling instead.
fn validateDeferredOutputNameSymbols(allocator: std.mem.Allocator, transformer: *const Transformer) TranspileError!void {
    if (transformer.late_output_name_bases.count() == 0) return;
    const State = enum { pending, found };
    var deferred: std.StringHashMapUnmanaged(State) = .empty;
    defer deferred.deinit(allocator);
    var entries = transformer.late_output_name_bases.iterator();
    while (entries.next()) |entry| {
        const staging_name = entry.key_ptr.*;
        if (staging_name.len == 0 or entry.value_ptr.len == 0) return error.TransformError;
        try deferred.put(allocator, staging_name, .pending);
    }
    for (transformer.symbols) |symbol| {
        const state = deferred.getPtr(symbol.synthetic_name) orelse continue;
        if (!shouldUseStandaloneLateOutputName(transformer, symbol)) return error.TransformError;
        state.* = .found;
    }
    var states = deferred.valueIterator();
    while (states.next()) |state| {
        if (state.* != .found) return error.TransformError;
    }
}

fn isStandaloneLateOutputNameSymbol(symbol: @import("semantic/symbol.zig").Symbol) bool {
    return es_helpers.isStandaloneLateOutputNameSymbol(symbol);
}

fn shouldUseStandaloneLateOutputName(transformer: *const Transformer, symbol: @import("semantic/symbol.zig").Symbol) bool {
    if (!isStandaloneLateOutputNameSymbol(symbol)) return false;
    return switch (symbol.synthetic_kind orelse return false) {
        .namespace_iife_parameter, .enum_iife_parameter => es_helpers.canUseLateStandaloneOutputName(transformer, symbol.scope_id),
        else => true,
    };
}

fn enumIifeSourceSymbolId(transformer: *const Transformer, parameter: @import("semantic/symbol.zig").Symbol) ?u32 {
    for (transformer.ast.nodes.items) |node| {
        if (node.tag != .ts_enum_declaration or
            node.span.start != parameter.declaration_span.start or
            node.span.end != parameter.declaration_span.end) continue;
        const extra = node.data.extra;
        if (extra >= transformer.ast.extra_data.items.len) return null;
        const name_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(transformer.ast.extra_data.items[extra]));
        if (name_idx.isNone()) return null;
        const name_raw = @backingInt(name_idx);
        if (name_raw >= transformer.symbol_ids.items.len) return null;
        return transformer.symbol_ids.items[name_raw];
    }
    return null;
}

fn isStandaloneLateOutputNameBase(transformer: *const Transformer, name: []const u8) bool {
    for (transformer.symbols) |symbol| {
        if (shouldUseStandaloneLateOutputName(transformer, symbol) and
            (std.mem.eql(u8, symbol.synthetic_name, name) or std.mem.eql(u8, symbol.output_name_hint, name))) return true;
    }
    return false;
}

fn standaloneHelperNameIsUsed(
    allocator: std.mem.Allocator,
    transformer: *const Transformer,
    reserved: *const std.StringHashMapUnmanaged(void),
    enum_source_symbols: *const std.AutoHashMapUnmanaged(u32, void),
    candidate: []const u8,
) TranspileError!bool {
    if (reserved.contains(candidate)) return true;
    const decode_scratch = try allocator.alloc(u8, candidate.len);
    defer allocator.free(decode_scratch);

    for (transformer.symbols, 0..) |symbol, raw_id| {
        if (shouldUseStandaloneLateOutputName(transformer, symbol) or
            enum_source_symbols.contains(@intCast(raw_id))) continue;
        const raw_name = if (symbol.synthetic_name.len > 0)
            symbol.synthetic_name
        else
            transformer.ast.getText(symbol.name);
        if (raw_name.len > 0 and Scanner.identifierTextEqualsAscii(raw_name, candidate, decode_scratch)) return true;
    }
    if (transformer.unresolved_references) |unresolved| {
        var names = unresolved.keyIterator();
        while (names.next()) |name| {
            if (Scanner.identifierTextEqualsAscii(name.*, candidate, decode_scratch)) return true;
        }
    }
    return false;
}

fn standaloneRuntimeHelperSymbolName(
    transformer: *Transformer,
    base_name: []const u8,
    minify: bool,
) TranspileError![]const u8 {
    return (StandaloneRuntimeHelperNameResolver{ .transformer = transformer }).resolve(base_name, minify);
}

/// 소스 문자열을 트랜스파일한다. I/O 없음, 순수 함수.
///
/// file_path는 확장자 감지용으로만 사용 (실제 파일 읽기 안 함).
/// 반환된 code/sourcemap은 allocator 소유 — caller가 deinit() 해야 함.
pub fn transpile(
    allocator: std.mem.Allocator,
    source: []const u8,
    file_path: []const u8,
    options: TranspileOptions,
) TranspileError!TranspileResult {
    return transpileWithCallback(allocator, source, file_path, options, null);
}

/// 에러 콜백 포함 트랜스파일. 파서/시맨틱 에러 시 콜백을 호출한 뒤 에러를 반환.
pub fn transpileWithCallback(
    allocator: std.mem.Allocator,
    source: []const u8,
    file_path: []const u8,
    options: TranspileOptions,
    on_error: ?ErrorCallback,
) TranspileError!TranspileResult {
    return transpileConfigured(allocator, source, file_path, options, on_error, default_runtime.snapshot(1));
}

/// Nested compiler calls share the owning build's flags and diagnostics.
pub fn transpileWithRuntime(
    allocator: std.mem.Allocator,
    source: []const u8,
    file_path: []const u8,
    options: TranspileOptions,
    snapshot: runtime_port.Snapshot,
) TranspileError!TranspileResult {
    return transpileConfigured(allocator, source, file_path, options, null, snapshot);
}

/// `.d.ts` / `.d.mts` / `.d.cts` 는 declaration-only 파일 — 모든 runtime 의미가
/// 없는 type-only 컨텐츠라 transpile 결과가 빈 출력. parse/transform/codegen 단계
/// 자체를 skip 하는 게 정확 (tsc/Babel 동작과 일치). D12 의 parser 측 ambient 면제
/// 와 별개로, output 차원에서도 ambient declaration 을 emit 하지 않도록 한다.
fn isDeclarationFile(file_path: []const u8) bool {
    return std.mem.endsWith(u8, file_path, ".d.ts") or
        std.mem.endsWith(u8, file_path, ".d.mts") or
        std.mem.endsWith(u8, file_path, ".d.cts");
}

/// Whether the program's directive prologue already contains a literal
/// `"use strict"`/`'use strict'` directive. Module input is implicitly strict,
/// but an explicit directive (when present) is emitted by codegen already.
fn hasProgramUseStrictDirective(ast: *const Ast, root: ast_mod.NodeIndex) bool {
    if (root.isNone()) return false;
    const program = ast.getNode(root);
    if (program.tag != .program) return false;
    const list = program.data.list;
    const indices = ast.extra_data.items[list.start .. list.start + list.len];
    for (indices) |raw_idx| {
        const node_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(raw_idx));
        if (node_idx.isNone()) continue;
        const node = ast.getNode(node_idx);
        if (node.tag == .hashbang) continue;
        if (node.tag != .directive) return false;
        const span = node.span;
        if (span.start > span.end or span.end > ast.source.len) return false;
        const text = ast.source[span.start..span.end];
        if (text.len >= 2 and std.mem.eql(u8, text[1 .. text.len - 1], "use strict")) return true;
    }
    return false;
}

/// transpile phase 별 arena 누적 capacity 스냅샷 (RFC_TRANSFORMER_OWN_AST PR-3 측정).
/// `ZNTC_MEM_PROFILE=1` 일 때만 stderr 로 phase 경계 증분 출력 — 단일 arena 라 phase 별
/// alloc 의 직접 분리는 불가하나, queryCapacity 증분이 각 phase 가 추가한 메모리의 proxy.
/// 평소엔 enabled=false 라 snap() 이 즉시 return (hot path 영향 0).
/// ⚠️ queryCapacity 는 reserved high-water mark — 마지막 arena BufNode 의 미사용 tail 에
/// fit 하는 alloc (clone, codegen output) 은 증분 0 으로 *과소측정*. 실제 phase 비용은
/// peak RSS 로 봐야 한다 (RFC §11.3 참조).
const MemProfile = struct {
    enabled: bool,
    prev: usize = 0,

    diagnostics: runtime_port.Diagnostics,

    fn snap(self: *MemProfile, arena: *std.heap.ArenaAllocator, label: []const u8) void {
        if (!self.enabled) return;
        const cap = arena.queryCapacity();
        const delta = cap -| self.prev;
        const to_mb = struct {
            fn f(b: usize) f64 {
                return @as(f64, @floatFromInt(b)) / (1024.0 * 1024.0);
            }
        }.f;
        self.diagnostics.emit(
            .raw,
            "[mem] {s:<10} arena={d:>11} B ({d:>8.1} MB)  Δ +{d:>8.1} MB\n",
            .{ label, cap, to_mb(cap), to_mb(delta) },
        );
        self.prev = cap;
    }
};

/// The debug published-graph report and the mandatory name-planning gate
/// consume the same actual edited graph and typed retirement/history roots.
fn standaloneOutputNormalForm(
    allocator: std.mem.Allocator,
    transformer: *const Transformer,
    analyzer: *const SemanticAnalyzer,
    root: ast_mod.NodeIndex,
    pre_transform_scope_count: usize,
    pre_transform_scope_history_event_count: usize,
    minified: bool,
) std.mem.Allocator.Error!@import("transformer/symbol_coverage.zig").OutputNormalFormReport {
    const cov = @import("transformer/symbol_coverage.zig");
    // Between the semantic edit and the identity check only a syntax
    // minifier can change reachability. Never lend it a pre-minification set.
    const reachable: ?std.DynamicBitSet = known: {
        if (minified) break :known null;
        const set = transformer.output_reachable orelse break :known null;
        if (set.values.len != transformer.ast.nodes.items.len) break :known null;
        if (std.debug.runtime_safety) {
            var current = try @import("parser/ast_walk.zig").reachableSet(allocator, transformer.ast, root);
            defer current.deinit(allocator);
            std.debug.assert(current.present.eql(set.present));
        }
        break :known .{ .allocator = allocator, .unmanaged = set.present };
    };
    return cov.checkOutputNormalFormQuiet(allocator, transformer.ast, root, transformer.parser_node_count, transformer.symbol_ids.items, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, &analyzer.scope_owner_map, analyzer.references.items, transformer.helper_ref_nodes.items, &analyzer.helper_scope_map, &analyzer.unresolved_reference_nodes, &transformer.explicit_global_reference_nodes, &transformer.reference_origin_map, .{
        .require_declaration_anchors = true,
        .reachable = if (reachable) |*set| set else null,
        .minified = minified,
        .known_output_names = if (transformer.block_rename_map) |*names| names else null,
        .namespace_member_owners = &analyzer.namespace_member_owners,
        .namespace_declaration_owners = &analyzer.namespace_declaration_owners,
        .pre_transform_scope_count = pre_transform_scope_count,
        .pre_transform_scope_history_event_count = pre_transform_scope_history_event_count,
        .erased_const_enum_external_origins = &transformer.erased_const_enum_external_reference_origins,
    }, &analyzer.source_owned_retirements, .{
        .node_scope_provenance = &analyzer.node_scope_provenance,
        .scope_history = &analyzer.scope_history,
        .runtime_helper_symbols = &transformer.runtime_helper_symbol_ids,
        .class_self_symbols = &transformer.class_self_symbol_map,
        .namespace_member_owners = &analyzer.namespace_member_owners,
        .namespace_declaration_owners = &analyzer.namespace_declaration_owners,
    });
}

fn requireStandaloneOutputNormalForm(
    backing: std.mem.Allocator,
    file_path: []const u8,
    transformer: *const Transformer,
    analyzer: *const SemanticAnalyzer,
    root: ast_mod.NodeIndex,
    pre_transform_scope_count: usize,
    pre_transform_scope_history_event_count: usize,
    minified: bool,
) error{ OutOfMemory, TransformError }!void {
    // The coverage reports and their traversal tables are consumed here.
    // Release them before code generation builds its own tables.
    var audit = std.heap.ArenaAllocator.init(backing);
    defer audit.deinit();
    const allocator = audit.allocator();
    var normal = try standaloneOutputNormalForm(
        allocator,
        transformer,
        analyzer,
        root,
        pre_transform_scope_count,
        pre_transform_scope_history_event_count,
        minified,
    );
    defer normal.deinit(allocator);
    if (normal.hasCompleteOutputIdentityBeforeNames()) return;
    if (@import("builtin").is_test) {
        const trace = transformer.ast.trace orelse return error.TransformError;
        trace.diagnostics.emit(.raw, "R1_OUTPUT_INVALID file={s}\n", .{file_path});
        trace.diagnostics.compilerAudit(file_path, .{ .strict = &normal.strict });
        trace.diagnostics.audit(.output, file_path, &normal.exact);
        trace.diagnostics.emit(.raw, "R1_RETIREMENT_STATE_INVALID count={d} scope_boundary_missing={d} scope_boundary_mismatch={d} unproven_binding_scope_delegations={d}\n", .{ normal.retirement_state_mismatch, normal.scope_boundary_missing, normal.scope_boundary_mismatch, normal.unproven_binding_scope_delegations });
    }
    return error.TransformError;
}

/// The output check sees exactly the source program inspected above. Leave
/// no reachability cache behind if the editor needs to normalize that graph.
fn canEmitUnchangedJavaScript(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    transformer: *Transformer,
    analyzer: *const SemanticAnalyzer,
    source_root: ast_mod.NodeIndex,
) error{OutOfMemory}!bool {
    transformer.ast.assertInvariants();
    var reachable: ast_walk.NodeMap(void) = .empty;
    defer reachable.deinit(allocator);
    if (!try unchangedJavaScriptSyntax(allocator, transformer.ast, &transformer.options, source_root, &reachable)) return false;

    const previous = transformer.output_reachable;
    transformer.output_reachable = if (reachable.values.len == 0) null else &reachable;
    defer transformer.output_reachable = previous;
    requireStandaloneOutputNormalForm(
        allocator,
        file_path,
        transformer,
        analyzer,
        source_root,
        analyzer.scopes.items.len,
        analyzer.scope_history.events.len,
        false,
    ) catch |err| switch (err) {
        error.TransformError => return false,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return true;
}

/// Both standalone stages use the same arena and AST. The output check
/// reads the IDs from the transformer, as does codegen. Keep the original
/// array there only on success. The editor needs its own writable copy and
/// the analyzer's original slots if either the syntax or identity check fails.
fn takeUnchangedJavaScriptIds(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    transformer: *Transformer,
    analyzer: *SemanticAnalyzer,
    root: ast_mod.NodeIndex,
) error{OutOfMemory}!bool {
    if (transformer.ast != analyzer.ast or transformer.semantic_source_ast != analyzer.ast or
        analyzer.symbol_ids.items.len != analyzer.ast.nodes.items.len or transformer.symbol_ids.capacity != 0 or
        transformer.allocator.ptr != analyzer.allocator.ptr or transformer.allocator.vtable != analyzer.allocator.vtable)
        return false;

    var accepted = false;
    std.mem.swap(std.ArrayList(?u32), &transformer.symbol_ids, &analyzer.symbol_ids);
    defer if (!accepted) std.mem.swap(std.ArrayList(?u32), &transformer.symbol_ids, &analyzer.symbol_ids);
    accepted = try canEmitUnchangedJavaScript(allocator, file_path, transformer, analyzer, root);
    return accepted;
}

fn transpileWithCallbackInternal(
    allocator: std.mem.Allocator,
    source: []const u8,
    file_path: []const u8,
    options: TranspileOptions,
    on_error: ?ErrorCallback,
    fast_path_disabled: bool,
) TranspileError!TranspileResult {
    // Tests compare both transform plans under the same remaining settings.
    var snapshot = default_runtime.snapshot(1);
    snapshot.flags.transpile_fast_path_disabled = fast_path_disabled;
    return transpileConfigured(allocator, source, file_path, options, on_error, snapshot);
}

fn transpileConfigured(
    allocator: std.mem.Allocator,
    source: []const u8,
    file_path: []const u8,
    options: TranspileOptions,
    on_error: ?ErrorCallback,
    snapshot: runtime_port.Snapshot,
) TranspileError!TranspileResult {
    if (options.artifact_generator_runtime) |runtime| {
        if (runtime.module_specifier.len == 0 or runtime.public_key.len == 0 or
            !std.unicode.utf8ValidateSlice(runtime.module_specifier) or
            !std.unicode.utf8ValidateSlice(runtime.public_key) or
            isDeclarationFile(file_path) or
            (options.stop_after != null and options.stop_after != .codegen))
            return error.InvalidArtifactGeneratorRuntime;
    }
    // `.d.ts` declaration 파일: 전체 type-only → 빈 출력 (D12.5).
    if (isDeclarationFile(file_path)) return .{ .code = try allocator.dupe(u8, "") };

    // 단일 arena (RFC_TRANSFORMER_OWN_AST PR-2 후): clone 회피로 parser.ast 가 transformer.ast
    // 와 동일 instance — 이른 deinit 으로 회수할 영역 자체가 없어 PR #3941 의 parser_arena/
    // transformer_arena 2-arena 구조는 의미 없음. 단일 arena 로 환원.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    var mem_profile: MemProfile = .{ .enabled = snapshot.flags.mem_profile, .diagnostics = snapshot.diagnostics };
    mem_profile.snap(&arena, "start");

    // 1. 파싱
    var scanner = Scanner.init(arena_alloc, source) catch return error.OutOfMemory;

    // --stop-after=scan: 파서 호출 없이 토큰 drain 만 수행 (profile/debug 용).
    // Scanner 가 lazy 이므로 next() 로 EOF 까지 소비해야 실제 tokenization 비용이 발생.
    if (options.stop_after == .scan) {
        scanner.next() catch return error.ParseError;
        while (scanner.token.kind != .eof) {
            scanner.next() catch return error.ParseError;
        }
        return .{ .code = try allocator.dupe(u8, "") };
    }

    var parser = Parser.init(arena_alloc, &scanner);
    parser.ast.trace = &snapshot.trace;
    parser.configureFromExtension(std.fs.path.extension(file_path));
    parser.configureAmbientFromPath(file_path);

    if (parser.source_mode != .ts) {
        if (options.flow) {
            parser.is_flow = true;
            scanner.has_flow_pragma = true;
            if (!parser.is_module) {
                parser.is_module = true;
                scanner.is_module = true;
                parser.is_unambiguous = true;
            }
        } else {
            parser.configureFlowFromPath(file_path);
        }
    }
    if (options.jsx_in_js and parser.source_mode != .ts) {
        parser.is_jsx = true;
    }
    parser.moves_function_code = options.unsupported.movesFunctionCode();
    parser.writes_module_this = options.module_format == .cjs;
    const extension = std.fs.path.extension(file_path);
    parser.is_known_module = std.mem.eql(u8, extension, ".mjs") or std.mem.eql(u8, extension, ".mts");
    const source_root = parser.parse() catch return error.ParseError;
    mem_profile.snap(&arena, "parse");
    // Ast 가 arena 안에 살아 Ast.deinit() 가 호출되지 않으므로, intern stats dump 를
    // arena 해제 직전(LIFO) 에 명시 호출. ZNTC_STRING_INTERN_STATS=1 일 때만 출력.
    defer parser.ast.dumpStringInternStatsIfEnabled();
    if (parser.errors.items.len > 0) {
        if (on_error) |cb| cb(source, file_path, &scanner, parser.errors.items);
        return error.ParseError;
    }

    if (options.stop_after == .parse) {
        return .{ .code = try allocator.dupe(u8, "") };
    }

    // The transformer removes what only TypeScript needs, and the file is still a module.
    var converts_module = false;
    var replaces_exports = false;
    if (options.module_format == .cjs) {
        const list = parser.ast.getNode(source_root).data.list;
        for (parser.ast.extra_data.items[list.start..][0..list.len]) |raw| switch (parser.ast.nodes.items[raw].tag) {
            .import_declaration, .export_named_declaration, .export_default_declaration, .export_all_declaration, .ts_import_equals_declaration => converts_module = true,
            .ts_export_assignment => replaces_exports = true,
            else => {},
        };
    }
    const transform_plan = try buildTransformPlan(arena_alloc, options, &parser, &parser.ast, snapshot.flags.transpile_fast_path_disabled);
    // 포맷 문자열을 변경하면 `tests/benchmark/profile.ts` 의 `tracePlan` 정규식도
    // 함께 갱신해야 한다 — `semantic=...`, `reason=...` 키 이름을 그대로 유지.
    snapshot.trace.print(
        .transform_plan,
        "file={s} semantic={s} reason={s} strip_types_only={}\n",
        .{ file_path, @tagName(transform_plan.semantic), @tagName(transform_plan.reason), transform_plan.strip_types_only },
    );

    // 2. Semantic analysis
    // TS 모듈에서 `type X = ...; export { X };` 같은 패턴을 자동 type-only export 로
    // elision (Babel preset-typescript 동작). analyzer 진입 전 pre-pass 로 SPEC_FLAG_TYPE_ONLY
    // 비트를 마킹 → transformer 의 `.export_specifier` 디스패치가 자동 drop. .full /
    // .bindings / .none 모든 경로에서 동일 비트 기반.
    //
    // Flow 는 별도 type system 이라 제외 (flow_ 태그 처리는 별도 영역). non-TS 입력은
    // type alias 자체가 없어 helper 가 early return.
    if (parser.source_mode == .ts and !parser.is_flow) {
        try ts_auto_export.markAutoTypeOnlyExportSpecifiers(arena_alloc, &parser.ast, null, null, options.verbatim_module_syntax);
    }

    var analyzer_storage: ?SemanticAnalyzer = null;
    var binding_lite_storage: ?BindingLite = null;
    if (transform_plan.semantic == .full) {
        analyzer_storage = SemanticAnalyzer.init(arena_alloc, &parser.ast);
        var analyzer = &analyzer_storage.?;
        analyzer.is_strict_mode = parser.is_strict_mode;
        analyzer.is_module = parser.is_module;
        analyzer.is_ts = parser.source_mode == .ts;
        analyzer.is_flow = parser.is_flow;
        analyzer.es_target = options.es_target;
        analyzer.unsupported = options.unsupported;
        analyzer.writes_commonjs = options.module_format == .cjs;
        analyzer.collect_unresolved_reference_nodes = true;
        analyzer.enable_source_external_origins = true;
        // Every full graph carries its source declaration witnesses before any edit.
        // Syntax-only lowering consumes the same graph as identifier minification.
        analyzer.enable_exact_declaration_anchors = true;
        analyzer.reject_parameter_decorators = !options.experimental_decorators;
        analyzer.analyze() catch return error.SemanticError;
        // tsc 호환: 시맨틱 에러가 있어도 codegen 을 진행한다 — 콜백으로 stderr 통지 후
        // 변환 결과도 함께 반환.
        if (analyzer.errors.items.len > 0) {
            if (on_error) |cb| cb(source, file_path, &scanner, analyzer.errors.items);
        }
    } else if (transform_plan.semantic == .bindings) {
        binding_lite_storage = try collectBindingLite(arena_alloc, &parser.ast);
    }
    mem_profile.snap(&arena, "semantic");

    if (options.stop_after == .semantic) {
        return .{ .code = try allocator.dupe(u8, "") };
    }

    // 3. Identifier mangling (--minify-identifiers) 은 변환 **뒤**에 한다 (아래 4.5).
    var mangle_result: ?Mangler.ManglerResult = null;
    defer if (mangle_result) |*mr| mr.deinit();

    // 4. 변환
    const transform_opts: TransformOptions = .{
        .drop_console = options.drop_console,
        .drop_debugger = options.drop_debugger,
        .drop_labels = options.drop_labels,
        .define = options.define,
        .use_define_for_class_fields = options.use_define_for_class_fields,
        .experimental_decorators = options.experimental_decorators,
        .emit_decorator_metadata = options.emit_decorator_metadata,
        .verbatim_module_syntax = options.verbatim_module_syntax,
        .unsupported = options.unsupported,
        // JSX lowering: JSX가 있는 모듈에서만 활성화
        .jsx_transform = parser.ast.has_jsx,
        // standalone JSX import 도 AST binding 으로 만들어 semantic edit 에 연결한다.
        .emit_jsx_runtime_imports = parser.ast.has_jsx,
        .jsx_runtime = options.jsx_runtime,
        .jsx_factory = options.jsx_factory,
        .jsx_fragment = options.jsx_fragment,
        .jsx_import_source = options.jsx_import_source,
        .jsx_filename = file_path,
        // #1621: standalone transpile 경로도 minify 시 runtime helper 축약 이름 사용.
        .minify_whitespace = options.minify_whitespace,
        .keep_names = options.keep_names,
        // Non-minified standalone output chooses helper aliases after all
        // generated SymbolIds are registered, immediately before codegen.
        .defer_runtime_helper_name_resolution = !options.minify_identifiers,
        .react_refresh = options.react_refresh,
        .react_refresh_hook_signatures = options.react_refresh_hook_signatures,
    };
    // per-file JSX pragma (D026): tsconfig/CLI 보다 우선 — graph pre-pass 와 동일 경로.
    const effective_opts = transform_opts.withModuleJsxPragmas(&parser.ast);
    if (effective_opts.jsxClassicPragmaIgnoredUnderAutomatic(&parser.ast)) {
        snapshot.diagnostics.emit(.warn, "zntc: {s}: {s}", .{ file_path, TransformOptions.jsx_pragma_ignored_msg });
    }
    // RFC_TRANSFORMER_OWN_AST PR-2: clone 회피 — transformer 가 parser.ast 의 ownership 을
    // 양도받아 *동일 instance* 를 직접 mutate. cloneForTransformer 의 deep copy 회피로
    // 87MB synthetic 기준 peak RSS -84 MB (-2.6%, n=30 p<0.0001) 절감 (clone 배열이
    // 이미 pre-warm 된 상태라 RFC 초기 추정 -580 MB 보다 작음). transpile path 전용 —
    // bundler 의 graph cache / HMR re-process 는 원본 보존 의무라 init 유지.
    // 위 `defer parser.ast.dumpStringInternStatsIfEnabled()` 가 stats 를 dump 하므로
    // 여기서 별도 defer 불필요 — parser.ast 와 transformer.ast 가 같은 instance.
    const pre_transform_scope_count = if (analyzer_storage) |*analyzer| analyzer.scopes.items.len else 0;
    const pre_transform_scope_history_event_count = if (analyzer_storage) |*analyzer| analyzer.scope_history.events.len else 0;
    var runtime_import_identity_snapshot: ?RuntimeImportIdentitySnapshot = null;
    var type_import_shadow_snapshot: ?TypeImportShadowIdentitySnapshot = null;
    if (options.minify_identifiers and parser.source_mode == .ts) {
        if (analyzer_storage) |*analyzer| {
            type_import_shadow_snapshot = captureTypeImportShadowIdentitySnapshot(
                arena_alloc,
                &parser,
                analyzer,
            ) catch return error.OutOfMemory;
            runtime_import_identity_snapshot = captureRuntimeImportIdentitySnapshot(
                arena_alloc,
                &parser,
                analyzer,
            ) catch return error.OutOfMemory;
        }
    }
    var transformer = try Transformer.initFromOwnedAst(arena_alloc, &parser.ast, effective_opts);
    var emit_source = false;
    if (analyzer_storage) |*analyzer| {
        transformer.symbols = analyzer.symbols.items;
        transformer.references = analyzer.references.items;
        transformer.scopes = analyzer.scopes.items;
        transformer.scope_maps = analyzer.scope_maps.items;
        transformer.scope_owner_map = analyzer.scope_owner_map;
        transformer.node_scope_provenance = analyzer.node_scope_provenance;
        transformer.source_owned_retirements = analyzer.source_owned_retirements;
        transformer.scope_history = analyzer.scope_history;
        transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
        transformer.helper_scope_map = analyzer.helper_scope_map;
        transformer.namespace_member_owners = &analyzer.namespace_member_owners;
        transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
        transformer.semantic_edit_enabled = true;
        transformer.detach_erased_const_enum_external_reads = needsLocalConstEnumExternalNodeProof(options, &parser);
        transformer.unresolved_references = &analyzer.unresolved_references;
        // Standalone codegen and its optional post-transform mangler must keep
        // transform-created globals free even when debug coverage is disabled.
        // The producer already marks these exact nodes; retain that sidecar so
        // codegen can deconflict only the source bindings visible from them.
        transformer.record_explicit_global_references = true;
        emit_source = isUnchangedJavaScriptCandidate(options, &parser, analyzer, snapshot.flags) and
            try takeUnchangedJavaScriptIds(allocator, file_path, &transformer, analyzer, source_root);
        if (!emit_source) transformer.initSymbolIdsOwned(analyzer.ast, analyzer.symbol_ids.items) catch return error.TransformError;
    } else if (binding_lite_storage) |*binding_lite| {
        transformer.binding_lite = binding_lite;
    }
    transformer.line_offsets = scanner.line_offsets.items;
    // 누락 검사기가 합성 노드를 빼도록 기록을 켠다(검사기가 켜졌을 때만 — 평소 비용 없음).
    if (snapshot.flags.debug_symbol_coverage or snapshot.flags.debug_synthetic_coverage) transformer.synthetic_idents = .empty;
    if (analyzer_storage) |*analyzer| {
        if (analyzer.collect_unresolved_reference_nodes) {
            transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
            transformer.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
        }
    }
    if (snapshot.flags.debug_symbol_coverage) {
        if (analyzer_storage) |*analyzer| {
            const coverage = @import("transformer/symbol_coverage.zig");
            const source_scope_owner_audit = coverage.checkExactWithCompleteSourceScopeOwners(
                arena_alloc,
                transformer.ast,
                source_root,
                transformer.parser_node_count,
                analyzer.symbol_ids.items,
                analyzer.symbols.items,
                analyzer.scopes.items,
                analyzer.scope_maps.items,
                &analyzer.scope_owner_map,
                analyzer.references.items,
                transformer.helper_ref_nodes.items,
                &analyzer.helper_scope_map,
                &analyzer.unresolved_reference_nodes,
                &transformer.explicit_global_reference_nodes,
                &transformer.reference_origin_map,
            ) catch return error.OutOfMemory;
            snapshot.diagnostics.audit(.source_scope_owners, file_path, &source_scope_owner_audit);
        }
    }
    const root = if (emit_source) source_root else transformer.transform() catch |err| return loweringError(&transformer, err, arena_alloc, on_error, source, file_path, &scanner);
    if (transformer.unsupported_class_heritage_eval_span) |span| {
        if (on_error) |cb| cb(source, file_path, &scanner, &.{.{
            .code = .class_heritage_eval,
            .span = span,
            .message = TransformOptions.class_heritage_eval_msg,
            .kind = .semantic,
        }});
        return error.ClassHeritageEval;
    }
    if (transformer.unsupported_loop_dynamic_scope_span) |span| {
        if (on_error) |cb| cb(source, file_path, &scanner, &.{.{
            .code = .loop_dynamic_scope,
            .span = span,
            .message = TransformOptions.loop_dynamic_scope_msg,
            .kind = .semantic,
        }});
        return error.LoopDynamicScope;
    }
    if (transformer.unsupported_generator_native_lexical) |finding| {
        const is_resume = finding.reason == .across_resume;
        if (on_error) |cb| cb(source, file_path, &scanner, &.{.{
            .code = if (is_resume) .generator_native_lexical_resume else .generator_native_lexical_nesting,
            .span = finding.span,
            .message = if (is_resume) TransformOptions.generator_native_lexical_resume_msg else TransformOptions.generator_native_lexical_nesting_msg,
            .kind = .semantic,
        }});
        if (is_resume) return error.GeneratorNativeLexicalResume;
        return error.GeneratorNativeLexicalNesting;
    }
    if (transformer.unsupported_arrow_private_scope_span) |span| {
        if (on_error) |cb| cb(source, file_path, &scanner, &.{.{
            .code = .arrow_private_dynamic_scope,
            .span = span,
            .message = TransformOptions.arrow_private_dynamic_scope_msg,
            .kind = .semantic,
        }});
        return error.ArrowPrivateDynamicScope;
    }
    if (transformer.used_unsupported_static_initializer_dynamic_scope)
        return error.StaticInitializerDynamicScope;
    if (transformer.spread_props_used)
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__spreadProps", options.minify_whitespace);
    if (transformer.spread_values_used)
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__spreadValues", options.minify_whitespace);
    if (transformer.class_methods_used)
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__classMethods", options.minify_whitespace);
    if (transformer.runtime_helpers.values or transformer.runtime_helpers.async_values) {
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__values", options.minify_whitespace);
    }
    if (transformer.runtime_helpers.await_helper or transformer.runtime_helpers.async_generator or transformer.runtime_helpers.yield_star) {
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__await", options.minify_whitespace);
    }
    if (transformer.runtime_helpers.native_parameter_named_property) {
        // __namedProperty calls __name inside the helper template rather than
        // through a transformed AST reference, so reserve that preamble's
        // exact identity before standalone output-name resolution.
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__name", options.minify_whitespace);
    }
    if (transformer.runtime_helpers.class_static_private_field) {
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__classCheckPrivateStaticAccess", options.minify_whitespace);
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__classCheckPrivateStaticFieldDescriptor", options.minify_whitespace);
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__classStaticPrivateFieldSpecGet", options.minify_whitespace);
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__classStaticPrivateFieldSpecSet", options.minify_whitespace);
    }
    if (transformer.runtime_helpers.spread_array) {
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__arrayLikeToArray", options.minify_whitespace);
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__toConsumableArray", options.minify_whitespace);
    }
    if (transformer.runtime_helpers.derived_constructor) {
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__assertThisInitialized", options.minify_whitespace);
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__assertThisUninitialized", options.minify_whitespace);
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__possibleConstructorReturn", options.minify_whitespace);
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__nativeCtorThis", options.minify_whitespace);
    }
    if (transformer.runtime_helpers.legacy_decorator) {
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__decorateClass", options.minify_whitespace);
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__decorateParam", options.minify_whitespace);
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__defProp2", options.minify_whitespace);
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__getOwnPropDesc", options.minify_whitespace);
    }
    if (transformer.runtime_helpers.es_decorator) {
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__esDecorate", options.minify_whitespace);
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__runInitializers", options.minify_whitespace);
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__setFunctionName", options.minify_whitespace);
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__propKey", options.minify_whitespace);
    }
    // Reserve a typed candidate before mangling. A raw name call may be emitted
    // later, but a no-rename file must not execute an unused runtime preamble.
    var has_compiler_class_name_alias = false;
    if (transformer.block_rename_map) |*aliases| {
        const symbols = if (transformer.semantic_editor) |*editor| editor.symbols.items else transformer.symbols;
        var ids = aliases.keyIterator();
        while (ids.next()) |sid| {
            if (sid.* >= symbols.len) return error.TransformError;
            const symbol = symbols[sid.*];
            if (symbol.synthetic_kind == null and symbol.kind == .class_decl) {
                has_compiler_class_name_alias = true;
                break;
            }
        }
    }
    if (options.keep_names or has_compiler_class_name_alias)
        try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__name", options.minify_whitespace);
    var output_program: reference_walk.Program = .{};
    var output_reachable: @import("parser/ast_walk.zig").NodeMap(void) = .empty;
    if (!emit_source) {
        if (analyzer_storage) |*analyzer| {
            // The transformer took the analyzer's map header by value and kept
            // adding classes to it; a put that grows the map frees the backing the
            // analyzer's copy still points at. Hand the live map back instead of
            // copying the stale header over it (#5757).
            analyzer.class_self_symbol_map = transformer.class_self_symbol_map;
            if (options.minify_syntax)
                transformer.output_program = &output_program
            else
                transformer.output_reachable = &output_reachable;
            if (transformer.finishSemanticEdit() catch |err| return loweringError(&transformer, err, arena_alloc, on_error, source, file_path, &scanner)) |edited| {
                analyzer.applyEdit(edited);
                transformer.symbols = analyzer.symbols.items;
                transformer.references = analyzer.references.items;
                transformer.scopes = analyzer.scopes.items;
                transformer.scope_maps = analyzer.scope_maps.items;
                transformer.scope_owner_map = analyzer.scope_owner_map;
                transformer.node_scope_provenance = analyzer.node_scope_provenance;
                transformer.source_owned_retirements = analyzer.source_owned_retirements;
                transformer.scope_history = analyzer.scope_history;
                transformer.helper_scope_map = analyzer.helper_scope_map;
            }
        }
    }
    if (options.minify_identifiers) {
        if (analyzer_storage) |*analyzer| {
            _ = try detachErasedTypeImportExternalReads(
                arena_alloc,
                &transformer,
                analyzer,
                root,
                type_import_shadow_snapshot,
                runtime_import_identity_snapshot,
            );
        }
    }
    mem_profile.snap(&arena, "transform");

    // #4760: 트랜스포머가 새로 만든 사용자 식별자 노드의 심볼 ID 누락 측정(디버그 전용).
    if (snapshot.flags.debug_symbol_coverage) {
        if (analyzer_storage) |*analyzer| {
            const coverage = @import("transformer/symbol_coverage.zig");
            var report = coverage.check(arena_alloc, transformer.ast, root, transformer.parser_node_count, transformer.symbol_ids.items, analyzer.symbols.items, if (transformer.synthetic_idents) |*s| s else null) catch return error.OutOfMemory;
            snapshot.diagnostics.compilerAudit(file_path, .{ .symbols = .{ .allocator = arena_alloc, .report = &report } });
            const exact = coverage.checkSourceSlots(
                arena_alloc,
                transformer.ast,
                root,
                transformer.parser_node_count,
                analyzer.symbol_ids.items,
                analyzer.symbols.items,
                analyzer.scopes.items,
                analyzer.scope_maps.items,
                &analyzer.scope_owner_map,
                analyzer.references.items,
                transformer.helper_ref_nodes.items,
                &analyzer.helper_scope_map,
                &analyzer.unresolved_reference_nodes,
                &transformer.explicit_global_reference_nodes,
                &transformer.reference_origin_map,
                &analyzer.namespace_member_owners,
                &analyzer.namespace_declaration_owners,
                pre_transform_scope_count,
                &transformer.erased_const_enum_external_reference_origins,
                &analyzer.source_owned_retirements,
            ) catch return error.OutOfMemory;
            // Source slots stay observable, but only the normal form below
            // describes the published output graph.
            snapshot.diagnostics.audit(.source_slots, file_path, &exact);
            var normal = try standaloneOutputNormalForm(arena_alloc, &transformer, analyzer, root, pre_transform_scope_count, pre_transform_scope_history_event_count, false);
            defer normal.deinit(arena_alloc);
            if (normal.hasCompleteOutputIdentityBeforeNames()) {
                snapshot.diagnostics.audit(.output, file_path, &normal.exact);
            } else {
                snapshot.diagnostics.emit(.raw, "zntc: symbol-identity-output-normal-form-rejected {s}: retirement_state_mismatch={d} unproven_binding_scope_delegations={d}\n", .{ file_path, normal.retirement_state_mismatch, normal.unproven_binding_scope_delegations });
                snapshot.diagnostics.audit(.rejected_output, file_path, &normal.exact);
                snapshot.diagnostics.compilerAudit(file_path, .{ .strict = &normal.strict });
            }
        }
    }
    if (snapshot.flags.debug_synthetic_coverage) {
        if (analyzer_storage) |*analyzer| {
            const coverage = @import("transformer/symbol_coverage.zig");
            var report = coverage.checkStrictWithExactExternalEvidence(
                arena_alloc,
                transformer.ast,
                root,
                transformer.parser_node_count,
                transformer.symbol_ids.items,
                analyzer.symbols.items,
                analyzer.scopes.items,
                &analyzer.scope_owner_map,
                analyzer.references.items,
                if (transformer.synthetic_idents) |*s| s else null,
                .{
                    .unresolved_reference_nodes = &analyzer.unresolved_reference_nodes,
                    .explicit_global_reference_nodes = &transformer.explicit_global_reference_nodes,
                    .reference_origin_map = &transformer.reference_origin_map,
                },
            ) catch return error.OutOfMemory;
            snapshot.diagnostics.compilerAudit(file_path, .{ .strict = &report });
        }
    }

    // #4210: 다운레벨 못한 ES2025 inline modifier 그룹이 출력에 보존됨 → loud 진단
    // (transform-driven — 실제 fold bail 을 정확 반영, graph pre-pass 와 동일 메시지).
    if (transformer.used_unsupported_modifier) {
        snapshot.diagnostics.emit(.warn, "zntc: {s}: {s}", .{ file_path, TransformOptions.regex_modifier_unsupported_msg });
    }
    if (transformer.used_unsupported_exponentiation) {
        snapshot.diagnostics.emit(.warn, "zntc: {s}: {s}", .{ file_path, TransformOptions.exponentiation_dynamic_scope_msg });
    }
    if (transformer.used_unsupported_object_accessor_eval) {
        snapshot.diagnostics.emit(.warn, "zntc: {s}: {s}", .{ file_path, TransformOptions.object_accessor_eval_msg });
    }
    if (transformer.used_unsupported_object_accessor_with) {
        snapshot.diagnostics.emit(.warn, "zntc: {s}: {s}", .{ file_path, TransformOptions.object_accessor_with_msg });
    }
    if (transformer.used_unsupported_arrow_dynamic_scope) {
        snapshot.diagnostics.emit(.warn, "zntc: {s}: {s}", .{ file_path, TransformOptions.arrow_dynamic_scope_msg });
    }
    if (transformer.used_unsupported_arrow_dynamic_eval) {
        snapshot.diagnostics.emit(.warn, "zntc: {s}: {s}", .{ file_path, TransformOptions.arrow_dynamic_eval_msg });
    }
    if (transformer.used_unsupported_lowered_eval_new_target) {
        snapshot.diagnostics.emit(.warn, "zntc: {s}: {s}", .{ file_path, TransformOptions.lowered_eval_new_target_msg });
    }
    if (transformer.used_unsupported_lowered_eval_arguments) {
        snapshot.diagnostics.emit(.warn, "zntc: {s}: {s}", .{ file_path, TransformOptions.lowered_eval_arguments_msg });
    }

    if (options.stop_after == .transform) {
        return .{ .code = try allocator.dupe(u8, "") };
    }

    if (options.minify_syntax) minify_transaction: {
        const analyzer = &(analyzer_storage.?);
        const minify_mod = @import("transformer/minify.zig");
        const SemanticEditor = @import("semantic/editor.zig").SemanticEditor;
        const KnownFunction = @import("semantic/editor.zig").KnownUnreachableFunction;
        // Optional syntax optimization publishes AST and semantic rows together.
        // Snapshot ownership remains in this call's arena, never in its output.
        const original_ast = try transformer.ast.cloneForTransformer(arena_alloc);
        var published = false;
        defer if (!published) {
            transformer.ast.* = original_ast;
            transformer.ast.trace = &snapshot.trace;
        };
        var editor = SemanticEditor.init(arena_alloc, transformer.ast, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, analyzer.scope_owner_map, analyzer.references.items, transformer.symbol_ids.items, analyzer.helper_scope_map) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        };
        editor.importScopeHistory(analyzer.scope_history) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        };
        editor.importSourceOwnedRetirements(analyzer.source_owned_retirements) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        };
        editor.importNodeScopeProvenance(analyzer.node_scope_provenance) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        };
        var source_functions: std.ArrayList(KnownFunction) = .empty;
        const source_program = try reference_walk.reuseProgram(arena_alloc, transformer.ast, root, transformer.output_program);
        for (source_program.nodes) |raw| {
            const node = transformer.ast.nodes.items[raw];
            const slot: u32 = switch (node.tag) {
                .function_declaration, .function_expression => @import("parser/ast.zig").FunctionExtra.params,
                .arrow_function_expression => 0,
                else => continue,
            };
            const scope = editor.scope_owner_map.get(raw) orelse continue;
            const body = transformer.ast.readExtraNode(node.data.extra, slot + 1);
            try source_functions.append(arena_alloc, .{
                .owner = @fromBackingInt(raw),
                .scope = @fromBackingInt(scope),
                .params = transformer.ast.readExtraNode(node.data.extra, slot),
                .body = body,
                .body_scope = if (editor.scope_owner_map.get(@backingInt(body))) |value| @fromBackingInt(value) else .none,
            });
        }
        const retirement = if (source_functions.items.len != 0) editor.captureFunctionRetirementSources(source_functions.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        } else null;
        const function_name_sources = editor.captureFunctionNameEnvironments(root, &transformer.native_arguments_declaration_origins) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        };
        const static_capture_sources = editor.captureStaticCaptureAliases(root, transformer.completed_static_class_captures) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        };
        var candidate_origins = try transformer.reference_origin_map.clone(arena_alloc);
        var candidate_class_self = try transformer.class_self_symbol_map.clone(arena_alloc);
        var journal = minify_mod.SemanticJournal.init(arena_alloc, analyzer.references.items, .{ .domain = transformer.ast, .root = root, .symbol_ids = transformer.symbol_ids.items, .owners = &analyzer.scope_owner_map, .expressions = &analyzer.node_scope_provenance, .class_self = &transformer.class_self_symbol_map, .symbols = analyzer.symbols.items, .scopes = analyzer.scopes.items, .source_scope_count = analyzer.scope_history.source_scopes.len, .source_epoch = @intCast(analyzer.scope_history.events.len), .scope_maps = analyzer.scope_maps.items, .program = &source_program }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.TransformError,
        };
        var dead_audit: minify_mod.DeadToplevelAudit = .{ .trace = snapshot.trace };
        const ctx: minify_mod.MinifyCtx = .{
            .dead_toplevel_audit = if (snapshot.trace.enabled(.dead_toplevel_audit)) &dead_audit else null,
            .symbols = analyzer.symbols.items,
            .symbol_ids = editor.symbol_ids.items,
            // Candidate IDs remain private until the AST and complete graph
            // publish together below.
            .symbol_ids_mut = editor.symbol_ids.items,
            .semantic_journal = &journal,
            .reachable = &source_program.reachable,
            .scopes = analyzer.scopes.items,
            .unresolved_globals = null,
            .references = analyzer.references.items,
            .allow_top_level_inline = options.minify_syntax,
            .keep_script_globals = true,
            .preserve_inferred_names = options.keep_names or !options.minify_identifiers,
        };
        minify_mod.minify(transformer.ast, ctx, arena_alloc, root);
        // S4b: 단일 파일 모드에서도 const → let 변환 후 mergeDecls — esbuild parity.
        if (options.minify_syntax) try minify_mod.convertConstToLetPreservingFromRoot(
            transformer.ast,
            root,
            transformer.ast.preserve_lexical_declaration_indices.items,
            arena_alloc,
        );
        minify_mod.mergeDeclsWithPolicy(transformer.ast, root, null, &.{}, arena_alloc, !snapshot.flags.decl_coalesce_disabled);
        // Reopen the same producer graph; minification reports exact source/
        // target edges instead of asking an analyzer to rediscover identities.
        const minified_program = try reference_walk.collectProgram(arena_alloc, transformer.ast, root);
        const live = &minified_program.reachable;
        const receipt = journal.applyReferenceAndOwnerEdits(&editor, root, &minified_program, &candidate_origins, &candidate_class_self) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        };
        defer journal.freeApplicationReceipt(receipt);
        if (retirement) |plan| {
            const selected = try plan.selectDead(arena_alloc, live, receipt);
            if (selected.len != 0 and !(editor.retireSelectedSourceOwnedFunctions(plan, selected, receipt) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => break :minify_transaction,
            })) break :minify_transaction;
        }
        _ = editor.retireFunctionNameEnvironments(function_name_sources, receipt, .{
            .node_scope_provenance = &editor.node_scope_provenance,
            .scope_history = &transformer.scope_history,
            .runtime_helper_symbols = &transformer.runtime_helper_symbol_ids,
            .class_self_symbols = &candidate_class_self,
            .namespace_member_owners = &analyzer.namespace_member_owners,
            .namespace_declaration_owners = &analyzer.namespace_declaration_owners,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        };
        _ = editor.retireStaticCaptureAliases(static_capture_sources, receipt, .{
            .node_scope_provenance = &editor.node_scope_provenance,
            .scope_history = &transformer.scope_history,
            .runtime_helper_symbols = &transformer.runtime_helper_symbol_ids,
            .class_self_symbols = &candidate_class_self,
            .namespace_member_owners = &analyzer.namespace_member_owners,
            .namespace_declaration_owners = &analyzer.namespace_declaration_owners,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        };
        journal.retireDiscardedGeneratedBranches(&editor, root, receipt) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        };
        journal.retireInlinedBindings(&editor, root, receipt) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        };
        journal.retireDeadDeclarationAnchors(&editor, live, &candidate_class_self) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        };
        editor.output_nodes = &live.present;
        analyzer.applyEdit(editor.finish() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => break :minify_transaction,
        });
        transformer.reference_origin_map = candidate_origins;
        transformer.class_self_symbol_map = candidate_class_self;
        published = true;
        transformer.symbol_ids = analyzer.symbol_ids;
        transformer.symbols = analyzer.symbols.items;
        transformer.references = analyzer.references.items;
        transformer.scopes = analyzer.scopes.items;
        transformer.scope_maps = analyzer.scope_maps.items;
        transformer.scope_owner_map = analyzer.scope_owner_map;
        transformer.node_scope_provenance = analyzer.node_scope_provenance;
        transformer.source_owned_retirements = analyzer.source_owned_retirements;
        transformer.scope_history = analyzer.scope_history;
        transformer.helper_scope_map = analyzer.helper_scope_map;
        analyzer.class_self_symbol_map = transformer.class_self_symbol_map;
    }

    // Check the actual output graph before selecting names. Unchanged JS
    // already passed this same gate and has no helper, edit or minifier work.
    if (emit_source) {
        snapshot.trace.print(.transform_plan, "file={s} output=source\n", .{file_path});
    } else if (analyzer_storage) |*a| try requireStandaloneOutputNormalForm(
        allocator,
        file_path,
        &transformer,
        a,
        root,
        pre_transform_scope_count,
        pre_transform_scope_history_event_count,
        options.minify_syntax,
    );
    const explicit_global_ref_nodes = try transformer.ownedExplicitGlobalRefNodes(arena_alloc);
    if (options.minify_identifiers and analyzer_storage != null) {
        if (snapshot.flags.debug_symbol_coverage) {
            snapshot.diagnostics.emit(.raw, "zntc: symbol-identity-transpile-mode {s}: semantic_graph=retained\n", .{file_path});
        }
        const post = &analyzer_storage.?;
        if (post.symbols.items.len > 0 and post.scope_maps.items.len > 0) {
            // Preserve source export/import roles in this same edited identity
            // space. No post-analysis SID correspondence is constructed.
            var keep = std.DynamicBitSet.initEmpty(arena_alloc, post.symbols.items.len) catch return error.OutOfMemory;
            var reserved: std.StringHashMapUnmanaged(void) = .empty;
            var unresolved_it = post.unresolved_references.keyIterator();
            while (unresolved_it.next()) |k| reserved.put(arena_alloc, k.*, {}) catch return error.OutOfMemory;
            try @import("semantic/source_external_origin.zig").reserveOutputNames(arena_alloc, transformer.ast, root, transformer.symbol_ids.items, &post.node_scope_provenance, &reserved);
            if (options.module_format == .cjs) {
                reserveCommonJsCodegenNames(arena_alloc, &reserved) catch return error.OutOfMemory;
            }
            reserveFlowEnumCodegenNames(arena_alloc, transformer.ast, &reserved) catch return error.OutOfMemory;
            const helper_text = try inlineHelperText(arena_alloc, &transformer, options.minify_whitespace);
            for (inline_helper_globals) |global| {
                if (countIdentifierOccurrences(helper_text, global) != 0) try reserved.put(arena_alloc, global, {});
            }
            if (options.keep_names) {
                const staging_name = try standaloneRuntimeHelperSymbolName(&transformer, "__name", options.minify_whitespace);
                try reserved.put(arena_alloc, staging_name, {});
                const helper = transformer.runtime_helper_symbol_ids.get("__name") orelse return error.TransformError;
                if (@backingInt(helper) >= post.symbols.items.len) return error.TransformError;
                keep.set(@backingInt(helper));
            }
            reserveGeneratedExternalNames(
                arena_alloc,
                &reserved,
                transformer.ast,
                root,
                transformer.symbol_ids.items,
                explicit_global_ref_nodes,
            ) catch return error.OutOfMemory;
            for (transformer.symbol_ids.items) |maybe_id| {
                const id = maybe_id orelse continue;
                if (id >= post.symbols.items.len or !Mangler.preservesName(post.symbols.items[id]) or keep.isSet(id)) continue;
                keep.set(id);
                reserved.put(arena_alloc, transformer.ast.getText(post.symbols.items[id].name), {}) catch return error.OutOfMemory;
            }
            if (transformer.runtime_helpers.hasAny()) {
                keepHelpersReferencedFromHelperBodies(
                    arena_alloc,
                    transformer.runtime_helpers,
                    options.minify_whitespace,
                    transformer.runtime_es5_compat,
                    &transformer.runtime_helper_aliases,
                    post.symbols.items,
                    transformer.ast,
                    &keep,
                    &reserved,
                ) catch return error.OutOfMemory;
            }
            mangle_result = Mangler.mangle(arena_alloc, .{
                .preserve_jsx_components = options.jsx_runtime == .preserve,
                .scopes = post.scopes.items,
                .symbols = post.symbols.items,
                .scope_maps = post.scope_maps.items,
                .references = post.references.items,
                .source = source,
                .ast = transformer.ast,
                // 코드가 참조하는 전역(`Set`, `Map` …)을 예약한다. 없으면 바인딩이 많아 3글자
                // 이름까지 가면 `var Set = …` 처럼 전역을 가린다. 번들 경로는
                // `Linker.collectReservedGlobals` 가 같은 일을 한다.
                .external_reserved = &reserved,
                .skip_symbols = keep,
                .block_scopes = !options.unsupported.block_scoping,
            }) catch null;
        }
    }

    // Codegen resolves these after all transformed symbols are known. Compute
    // the same map before post-minify analysis so helper references can be
    // checked under the spelling that the emitted preamble will use.
    var standalone_late_output_name_overrides: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    const use_late_helper_names = transformer.options.defer_runtime_helper_name_resolution and
        transformer.semantic_edit_enabled and
        !transformer.options.emit_runtime_helper_imports;
    if (use_late_helper_names) {
        standalone_late_output_name_overrides = try buildStandaloneLateOutputNameOverrides(arena_alloc, &transformer);
        if ((transformer.runtime_helpers.hasAny() or transformer.jsx_import_info.hasImports()) and
            standalone_late_output_name_overrides.count() == 0)
            return error.TransformError;
    }

    // Syntax minification mutates the AST; identifier minification builds the
    // final SymbolId-to-name map. Audit after both decisions so syntax-only,
    // identifier-only, and combined minification all pass through this gate.
    if (snapshot.flags.debug_symbol_coverage and (options.minify_syntax or options.minify_identifiers)) {
        // The fresh graph below is an independent oracle only. Output uses
        // the producer's edited SID/ScopeId space, including syntax edits.
        const audit_graph = &(analyzer_storage.?);
        const audit_symbol_ids = transformer.symbol_ids.items;
        const audit_helper_nodes = transformer.helper_ref_nodes.items;
        const audit_class_self = &transformer.class_self_symbol_map;
        // Runtime helper declarations live in the emitted preamble, outside
        // the AST being reanalyzed here. Give helper callsites the exact name
        // the preamble/codegen resolver will emit, then restore their AST
        // spellings before normal codegen. Otherwise a source binding with the
        // helper's staging name can be mistaken for the helper's output target.
        // With new names for the variables, a helper gets a name here that nothing in the source
        // has: the tree still has the names of the source. The new names are compared below.
        var post_minify_helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
        var helper_scope_entries = audit_graph.helper_scope_map.iterator();
        while (helper_scope_entries.next()) |entry| {
            try post_minify_helper_scope_map.put(arena_alloc, entry.key_ptr.*, entry.value_ptr.*);
        }
        var helper_output_names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
        const HelperNameRewrite = struct {
            node_raw: u32,
            original_span: @import("lexer/token.zig").Span,
        };
        var helper_name_rewrites: std.ArrayListUnmanaged(HelperNameRewrite) = .empty;
        defer for (helper_name_rewrites.items) |rewrite| {
            transformer.ast.nodes.items[rewrite.node_raw].data.string_ref = rewrite.original_span;
        };

        if (transformer.semantic_edit_enabled and
            !transformer.options.emit_runtime_helper_imports)
        {
            var final_helper_renames: ?*const std.AutoHashMapUnmanaged(u32, []const u8) = null;
            if (mangle_result) |*result| final_helper_renames = &result.renames;
            const helper_name_resolver: StandaloneRuntimeHelperNameResolver = .{
                .transformer = &transformer,
                .final_renames = final_helper_renames,
                .final_output_names = if (use_late_helper_names) &standalone_late_output_name_overrides else null,
            };

            for (audit_helper_nodes) |raw| {
                if (raw >= transformer.ast.nodes.items.len or raw >= audit_symbol_ids.len) continue;
                const node = transformer.ast.nodes.items[raw];
                if (node.tag != .identifier_reference) continue;
                const helper_id = audit_symbol_ids[raw] orelse continue;
                if (helper_id >= audit_graph.symbols.items.len or
                    audit_graph.symbols.items[helper_id].synthetic_kind != .runtime_helper_preamble)
                    continue;

                var helper_base_name: ?[]const u8 = null;
                var runtime_helper_ids = transformer.runtime_helper_symbol_ids.iterator();
                while (runtime_helper_ids.next()) |entry| {
                    if (@backingInt(entry.value_ptr.*) == helper_id) {
                        helper_base_name = entry.key_ptr.*;
                        break;
                    }
                }
                const base_name = helper_base_name orelse return error.TransformError;
                const final_name = try helper_name_resolver.resolve(base_name, options.minify_whitespace);
                try helper_output_names.put(arena_alloc, helper_id, final_name);
                const output_name = if (mangle_result != null) try std.fmt.allocPrint(arena_alloc, "$zntc_helper_{d}", .{helper_id}) else final_name;
                if (post_minify_helper_scope_map.get(output_name)) |existing_id| {
                    if (existing_id != helper_id) return error.TransformError;
                } else {
                    try post_minify_helper_scope_map.put(arena_alloc, output_name, helper_id);
                }

                const original_span = node.data.string_ref;
                if (std.mem.eql(u8, transformer.ast.getText(original_span), output_name)) continue;
                try helper_name_rewrites.append(arena_alloc, .{
                    .node_raw = raw,
                    .original_span = original_span,
                });
                transformer.ast.nodes.items[raw].data.string_ref = try transformer.ast.addString(output_name);
            }
        }

        const post_minify_coverage = @import("transformer/symbol_coverage.zig");
        var post_minify_analyzer = SemanticAnalyzer.init(arena_alloc, transformer.ast);
        post_minify_analyzer.is_strict_mode = parser.is_strict_mode;
        post_minify_analyzer.is_module = parser.is_module;
        post_minify_analyzer.collect_unresolved_reference_nodes = true;
        post_minify_analyzer.analyze() catch return error.SemanticError;
        var post_minify_report = try post_minify_coverage.checkPostMinifyWithNativeOwners(
            arena_alloc,
            transformer.ast,
            root,
            audit_symbol_ids,
            post_minify_analyzer.symbol_ids.items,
            audit_graph.symbols.items,
            post_minify_analyzer.symbols.items,
            audit_graph.references.items,
            audit_helper_nodes,
            &post_minify_helper_scope_map,
            &post_minify_analyzer.unresolved_reference_nodes,
            &transformer.explicit_global_reference_nodes,
            audit_class_self,
            &post_minify_analyzer.class_self_symbol_map,
            .{ .scopes = audit_graph.scopes.items, .scope_owner_map = &audit_graph.scope_owner_map },
            .{ .scopes = post_minify_analyzer.scopes.items, .scope_owner_map = &post_minify_analyzer.scope_owner_map },
        );
        if (mangle_result) |*result| {
            const names = try arena_alloc.alloc(?[]const u8, audit_graph.symbols.items.len);
            for (names, audit_graph.symbols.items, 0..) |*name, symbol, i| name.* = helper_output_names.get(@intCast(i)) orelse
                result.renames.get(@intCast(i)) orelse
                (if (transformer.block_rename_map) |*renames| renames.get(@intCast(i)) else null) orelse
                if (symbol.synthetic_name.len > 0) symbol.synthetic_name else transformer.ast.getText(symbol.name);
            // The same names in the scopes that a new analysis finds in the output.
            const fresh = try arena_alloc.alloc(?[]const u8, post_minify_analyzer.symbols.items.len);
            @memset(fresh, null);
            for (transformer.ast.nodes.items, 0..) |node, raw| {
                if (node.tag != .binding_identifier or raw >= audit_symbol_ids.len or raw >= post_minify_analyzer.symbol_ids.items.len) continue;
                const actual = audit_symbol_ids[raw] orelse continue;
                const resolved = post_minify_analyzer.symbol_ids.items[raw] orelse continue;
                if (actual < names.len and resolved < fresh.len) fresh[resolved] = names[actual];
            }
            post_minify_report.wrong_reference_target +=
                post_minify_coverage.countHiddenReferences(audit_graph.references.items, audit_graph.scopes.items, audit_graph.scope_maps.items, audit_graph.symbols.items, names) +
                post_minify_coverage.countHiddenReferences(post_minify_analyzer.references.items, post_minify_analyzer.scopes.items, post_minify_analyzer.scope_maps.items, post_minify_analyzer.symbols.items, fresh);
        }
        snapshot.diagnostics.compilerAudit(file_path, .{ .post_minify = &post_minify_report });
    }

    // 5. Mangling 메타데이터 구성. skip_nodes는 arena-owned이라 별도 deinit 불필요
    // (함수 종료 시 arena.deinit으로 일괄 해제).
    var mangle_metadata: ?LinkingMetadata = null;

    if (mangle_result) |*mr| {
        const node_count = transformer.ast.nodes.items.len;
        mangle_metadata = .{
            .skip_nodes = std.DynamicBitSet.initEmpty(arena_alloc, node_count) catch return error.OutOfMemory,
            // mr.renames 는 이제 unmanaged map. LinkingMetadata.renames 도 unmanaged 라
            // backing handle 을 그대로 빌린다. 소유권은 mr 에 남아 mr.deinit()
            // 이 해제 — mangle_metadata 는 deinit 되지 않으므로 double-free 없음.
            .renames = mr.renames,
            .final_exports = null,
            // Minification and codegen consume the same live identity map.
            .symbol_ids = transformer.symbol_ids.items,
            // 단일 파일 transpile: codegen 의 scope-hoisted 전용 분기를 타지 않도록 false.
            .is_bundle_context = false,
            .allocator = arena_alloc,
        };
    }

    // 6. 코드 생성
    // All output consumers share the producer's live map, with or without
    // identifier/syntax minification. Graphless callers retain their empty map.
    const codegen_symbol_ids = transformer.symbol_ids.items;
    var has_helpers = transformer.runtime_helpers.hasAny() or transformer.spread_props_used or transformer.spread_values_used or
        transformer.class_methods_used or transformer.native_setter_used or transformer.suspension_invoke_used;
    var helper_final_renames: ?*const std.AutoHashMapUnmanaged(u32, []const u8) = null;
    if (mangle_result) |*mr| helper_final_renames = &mr.renames;
    const helper_name_resolver: StandaloneRuntimeHelperNameResolver = .{
        .transformer = &transformer,
        .final_renames = helper_final_renames,
        .final_output_names = if (use_late_helper_names) &standalone_late_output_name_overrides else null,
    };
    const keep_names_helper_name = if (options.keep_names or has_compiler_class_name_alias or transformer.runtime_helpers.keep_names)
        try helper_name_resolver.resolve("__name", options.minify_whitespace)
    else
        null;
    // Block aliases and final helper names refer to these same producer SIDs.
    const codegen_transform_name_overrides: ?*const std.AutoHashMapUnmanaged(u32, []const u8) =
        if (transformer.block_rename_map) |*names| names else null;
    var codegen_symbol_name_overrides_storage: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    if (codegen_transform_name_overrides) |names| {
        var entries = names.iterator();
        while (entries.next()) |entry| try codegen_symbol_name_overrides_storage.put(
            arena_alloc,
            entry.key_ptr.*,
            entry.value_ptr.*,
        );
    }
    if (use_late_helper_names) {
        var entries = standalone_late_output_name_overrides.iterator();
        while (entries.next()) |entry| {
            if (codegen_symbol_name_overrides_storage.get(entry.key_ptr.*)) |existing| {
                if (!std.mem.eql(u8, existing, entry.value_ptr.*))
                    return error.TransformError;
            } else {
                try codegen_symbol_name_overrides_storage.put(arena_alloc, entry.key_ptr.*, entry.value_ptr.*);
            }
        }
    }
    if (analyzer_storage != null) {
        try reserveStandaloneHelperGlobalShadows(arena_alloc, &transformer, helper_final_renames, &codegen_symbol_name_overrides_storage);
        reserveStandaloneExplicitGlobalShadows(
            arena_alloc,
            &transformer,
            root,
            explicit_global_ref_nodes,
            &codegen_symbol_name_overrides_storage,
        ) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.TransformError;
    }
    const codegen_symbol_name_overrides: ?*const std.AutoHashMapUnmanaged(u32, []const u8) =
        if (codegen_symbol_name_overrides_storage.count() > 0) &codegen_symbol_name_overrides_storage else null;
    const helper_preamble = if (has_helpers) blk: {
        var buf: std.ArrayList(u8) = .empty;
        var local_names: rt.StandaloneRuntimeHelperLocalNames = .{
            .strict_output = hasProgramUseStrictDirective(transformer.ast, root) or
                if (options.module_format == .cjs) parser.is_strict_mode else parser.is_module,
        };
        if (transformer.runtime_helpers.extends)
            local_names.extends = try helper_name_resolver.resolve("__extends", options.minify_whitespace);
        if (transformer.runtime_helpers.generator)
            local_names.generator = try helper_name_resolver.resolve("__generator", options.minify_whitespace);
        if (transformer.runtime_helpers.rest)
            local_names.rest = try helper_name_resolver.resolve("__rest", options.minify_whitespace);
        if (transformer.runtime_helpers.spread_array) {
            local_names.array_like_to_array = try helper_name_resolver.resolve("__arrayLikeToArray", options.minify_whitespace);
            local_names.to_consumable_array = try helper_name_resolver.resolve("__toConsumableArray", options.minify_whitespace);
        }
        if (transformer.runtime_helpers.derived_constructor) {
            local_names.assert_this_initialized = try helper_name_resolver.resolve("__assertThisInitialized", options.minify_whitespace);
            local_names.assert_this_uninitialized = try helper_name_resolver.resolve("__assertThisUninitialized", options.minify_whitespace);
            local_names.possible_constructor_return = try helper_name_resolver.resolve("__possibleConstructorReturn", options.minify_whitespace);
            local_names.native_ctor_this = try helper_name_resolver.resolve("__nativeCtorThis", options.minify_whitespace);
        }
        if (transformer.runtime_helpers.class_call_check)
            local_names.class_call_check = try helper_name_resolver.resolve("__classCallCheck", options.minify_whitespace);
        local_names.spread_intrinsics_isolated = transformer.spread_intrinsics_isolated;
        if (transformer.spread_props_used)
            local_names.spread_props = try helper_name_resolver.resolve("__spreadProps", options.minify_whitespace);
        if (transformer.spread_values_used)
            local_names.spread_values = try helper_name_resolver.resolve("__spreadValues", options.minify_whitespace);
        if (transformer.native_setter_used)
            local_names.native_setter = try helper_name_resolver.resolve("__nativeSetter", options.minify_whitespace);
        if (transformer.suspension_invoke_used)
            local_names.suspension_invoke = try helper_name_resolver.resolve("__suspensionInvoke", options.minify_whitespace);
        if (transformer.class_methods_used)
            local_names.class_methods = try helper_name_resolver.resolve("__classMethods", options.minify_whitespace);
        if (transformer.class_define_property_used)
            local_names.class_define_property = try helper_name_resolver.resolve("__classDefineProperty", options.minify_whitespace);
        if (transformer.runtime_helpers.class_private_method_init)
            local_names.class_private_method_init = try helper_name_resolver.resolve("__classPrivateMethodInit", options.minify_whitespace);
        if (transformer.runtime_helpers.class_private_method_get)
            local_names.class_private_method_get = try helper_name_resolver.resolve("__classPrivateMethodGet", options.minify_whitespace);
        if (transformer.runtime_helpers.class_private_field_set)
            local_names.class_private_field_set = try helper_name_resolver.resolve("__classPrivateFieldSet", options.minify_whitespace);
        if (transformer.runtime_helpers.call_super)
            local_names.call_super = try helper_name_resolver.resolve("__callSuper", options.minify_whitespace);
        if (transformer.runtime_helpers.super_get)
            local_names.super_get = try helper_name_resolver.resolve("__superGet", options.minify_whitespace);
        if (transformer.runtime_helpers.super_set)
            local_names.super_set = try helper_name_resolver.resolve("__superSet", options.minify_whitespace);
        if (transformer.runtime_helpers.async_helper)
            local_names.async_helper = try helper_name_resolver.resolve("__async", options.minify_whitespace);
        if (transformer.runtime_helpers.async_generator)
            local_names.async_generator = try helper_name_resolver.resolve("__asyncGenerator", options.minify_whitespace);
        if (transformer.runtime_helpers.await_helper or transformer.runtime_helpers.async_generator or transformer.runtime_helpers.yield_star)
            local_names.await_helper = try helper_name_resolver.resolve("__await", options.minify_whitespace);
        if (transformer.runtime_helpers.async_values)
            local_names.async_values = try helper_name_resolver.resolve("__asyncValues", options.minify_whitespace);
        if (transformer.runtime_helpers.values or transformer.runtime_helpers.async_values)
            local_names.values = try helper_name_resolver.resolve("__values", options.minify_whitespace);
        if (transformer.runtime_helpers.using_ctx) {
            local_names.using = try helper_name_resolver.resolve("__using", options.minify_whitespace);
            local_names.call_dispose = try helper_name_resolver.resolve("__callDispose", options.minify_whitespace);
        }
        if (transformer.runtime_helpers.class_static_private_field) {
            local_names.class_static_private_access = try helper_name_resolver.resolve("__classCheckPrivateStaticAccess", options.minify_whitespace);
            local_names.class_static_private_descriptor = try helper_name_resolver.resolve("__classCheckPrivateStaticFieldDescriptor", options.minify_whitespace);
            local_names.class_static_private_get = try helper_name_resolver.resolve("__classStaticPrivateFieldSpecGet", options.minify_whitespace);
            local_names.class_static_private_set = try helper_name_resolver.resolve("__classStaticPrivateFieldSpecSet", options.minify_whitespace);
        }
        if (transformer.runtime_helpers.read)
            local_names.read = try helper_name_resolver.resolve("__read", options.minify_whitespace);
        if (transformer.runtime_helpers.public_field)
            local_names.public_field = try helper_name_resolver.resolve("__publicField", options.minify_whitespace);
        if (transformer.runtime_helpers.to_property_key)
            local_names.to_property_key = try helper_name_resolver.resolve("__toPropertyKey", options.minify_whitespace);
        if (transformer.runtime_helpers.pow)
            local_names.pow = try helper_name_resolver.resolve("__pow", options.minify_whitespace);
        if (transformer.runtime_helpers.native_parameter_named_property)
            local_names.native_parameter_named_property = try helper_name_resolver.resolve("__namedProperty", options.minify_whitespace);
        if (transformer.runtime_helpers.wrap_regex)
            local_names.wrap_regex = try helper_name_resolver.resolve("__wrapRegExp", options.minify_whitespace);
        if (transformer.runtime_helpers.yield_star)
            local_names.yield_star = try helper_name_resolver.resolve("__yieldStar", options.minify_whitespace);
        if (transformer.runtime_helpers.keep_names)
            local_names.keep_names = keep_names_helper_name orelse return error.TransformError;
        if (transformer.runtime_helpers.tdz)
            local_names.tdz = try helper_name_resolver.resolve("__tdz", options.minify_whitespace);
        if (transformer.runtime_helpers.metadata)
            local_names.metadata = try helper_name_resolver.resolve("__metadata", options.minify_whitespace);
        if (transformer.runtime_helpers.legacy_decorator) {
            local_names.decorate_class = try helper_name_resolver.resolve("__decorateClass", options.minify_whitespace);
            local_names.decorate_param = try helper_name_resolver.resolve("__decorateParam", options.minify_whitespace);
            local_names.def_prop_2 = try helper_name_resolver.resolve("__defProp2", options.minify_whitespace);
            local_names.get_own_prop_desc = try helper_name_resolver.resolve("__getOwnPropDesc", options.minify_whitespace);
        }
        if (transformer.runtime_helpers.es_decorator) {
            local_names.es_decorate = try helper_name_resolver.resolve("__esDecorate", options.minify_whitespace);
            local_names.run_initializers = try helper_name_resolver.resolve("__runInitializers", options.minify_whitespace);
            local_names.set_function_name = try helper_name_resolver.resolve("__setFunctionName", options.minify_whitespace);
            local_names.prop_key = try helper_name_resolver.resolve("__propKey", options.minify_whitespace);
        }
        if (transformer.runtime_helpers.tagged_template_literal)
            local_names.tagged_template_literal = try helper_name_resolver.resolve("__taggedTemplateLiteral", options.minify_whitespace);
        var inline_helpers = transformer.runtime_helpers;
        if (options.artifact_generator_runtime) |runtime| {
            // The import declaration must use the producer-owned artifact
            // helper binding, never a recovered output spelling or Source SID.
            if (!transformer.semantic_edit_enabled or transformer.options.emit_runtime_helper_imports or
                !transformer.runtime_helpers.generator or analyzer_storage == null or
                analyzer_storage.?.scope_maps.items.len == 0 or
                analyzer_storage.?.scope_maps.items[0].contains("require"))
                return error.InvalidArtifactGeneratorRuntime;
            const local = local_names.generator orelse return error.InvalidArtifactGeneratorRuntime;
            const specifier = try std.json.Stringify.valueAlloc(arena_alloc, runtime.module_specifier, .{ .escape_unicode = true });
            const key = try std.json.Stringify.valueAlloc(arena_alloc, runtime.public_key, .{ .escape_unicode = true });
            try buf.print(arena_alloc, "var {s}=require({s})[{s}];\n", .{ local, specifier, key });
            inline_helpers.generator = false;
        }
        rt.appendRuntimeHelpersWithStandaloneLocalNames(
            &buf,
            arena_alloc,
            inline_helpers,
            options.minify_whitespace,
            transformer.runtime_es5_compat,
            local_names,
        ) catch
            return error.OutOfMemory;
        // Helper declarations and cross-helper references carry their selected local names.
        break :blk buf.items;
    } else if (options.artifact_generator_runtime != null) return error.InvalidArtifactGeneratorRuntime else "";
    // CJS codegen removes module strictness, and TypeScript sources are also
    // parsed as strict scripts. Preserve either source mode before generated
    // helpers and user statements unless the emitted directive already exists.
    const needs_cjs_source_strict = options.module_format == .cjs and parser.is_strict_mode and
        !hasProgramUseStrictDirective(transformer.ast, root);
    var program_preamble: []const u8 = if (needs_cjs_source_strict) blk: {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(arena_alloc, "\"use strict\";");
        if (!options.minify_whitespace) try buf.append(arena_alloc, '\n');
        try buf.appendSlice(arena_alloc, helper_preamble);
        break :blk buf.items;
    } else helper_preamble;
    var cg = Codegen.initWithOptions(arena_alloc, transformer.ast, .{
        .module_format = options.module_format,
        .program_preamble = program_preamble,
        .minify_whitespace = options.minify_whitespace,
        .minify_syntax = options.minify_syntax,
        .keep_names = options.keep_names,
        .keep_names_static_block = !options.unsupported.class_static_block,
        .keep_names_helper_name = keep_names_helper_name,
        .sourcemap = options.sourcemap,
        .lower_unicode_brace = options.unsupported.unicode_brace_escape,
        .lower_arrow = options.unsupported.arrow,
        .quote_style = options.quote_style,
        .linking_metadata = if (mangle_metadata) |*mm| mm else null,
        .semantic_symbol_ids = codegen_symbol_ids,
        .semantic_symbols = if (analyzer_storage) |*analyzer| analyzer.symbols.items else &.{},
        .semantic_symbol_name_overrides = codegen_symbol_name_overrides,
        .source_binding_aliases = codegen_transform_name_overrides,
        .semantic_scope_maps = if (analyzer_storage) |*analyzer| analyzer.scope_maps.items else &.{},
        .generated_iife_scope_owner_map = if (analyzer_storage) |*analyzer| &analyzer.scope_owner_map else null,
        .require_generated_iife_symbols = true,
        .namespace_declaration_owners = if (analyzer_storage) |*analyzer| &analyzer.namespace_declaration_owners else null,
        .destructuring_temp_bindings = &transformer.destructuring_temp_bindings,
        .platform = options.platform,
        .source_root = options.source_root,
        .sources_content = options.sources_content,
        .assert_no_raw_private_syntax = options.unsupported.requiresPrivateDownlevel(),
        // JSX: Transformer가 이미 call_expression으로 lowering 완료. codegen에 JSX 옵션 불필요.
    });
    var commonjs_metadata: LinkingMetadata = undefined;
    var commonjs_tail: []const u8 = "";
    if (converts_module) {
        const unresolved = &analyzer_storage.?.unresolved_references;
        const globals = try arena_alloc.alloc([]const u8, unresolved.count());
        var names = unresolved.keyIterator();
        for (globals) |*name| name.* = names.next().?.*;
        const converted = @import("transpile/commonjs.zig").convert(arena_alloc, &cg, root, .{
            .node_mode = parser.is_known_module,
            .interop = options.es_module_interop,
            .exports = if (replaces_exports) .none else options.output_exports,
            .globals = globals,
            .shorten_names = options.minify_identifiers,
            .es5 = options.unsupported.arrow,
        }) catch |err| return switch (err) {
            error.OutOfMemory, error.OutputExportsConflict => |known| known,
            else => error.CodegenError,
        };
        commonjs_metadata = converted.metadata;
        commonjs_tail = converted.tail;
        program_preamble = try std.mem.concat(arena_alloc, u8, &.{ program_preamble, converted.head });
        cg.options.program_preamble = program_preamble;
        cg.options.linking_metadata = &commonjs_metadata;
        cg.options.module_format = .esm;
        cg.options.replace_import_meta = true;
    }
    if (options.module_format == .cjs and (options.platform == .browser or options.platform == .neutral) and
        @import("codegen/calls.zig").readsImportMetaUrl(transformer.ast))
    {
        var name: []const u8 = "__zntcFileUrl";
        while (std.mem.indexOf(u8, transformer.ast.source, name) != null) name = try std.mem.concat(arena_alloc, u8, &.{ name, "_" });
        const declaration = @import("bundler/domain/emission/runtime/browser_worker_base.zig").declare(arena_alloc, name, true, options.minify_whitespace) catch return error.CodegenError;
        program_preamble = try std.mem.concat(arena_alloc, u8, &.{ program_preamble, declaration });
        cg.options.program_preamble = program_preamble;
        cg.options.browser_worker_base = name;
    }
    cg.comments = scanner.comments.items;
    if (options.sourcemap) {
        cg.addSourceFile(file_path) catch {};
        cg.line_offsets = scanner.line_offsets.items;
    }
    var output = cg.generate(root) catch return error.CodegenError;
    if ((options.keep_names or has_compiler_class_name_alias) and cg.keep_names_used and !transformer.runtime_helpers.keep_names) {
        // Demand is known only after the selected names and emit contexts are
        // resolved. Re-emit with the helper before user code so source maps and
        // directive/hashbang boundaries use the final preamble from the start.
        // No parser/analyzer or semantic edit is repeated.
        var with_name: std.ArrayList(u8) = .empty;
        // Retain the already selected generator import policy when this late
        // name demand requires another codegen pass. No helper is re-inlined.
        try with_name.appendSlice(arena_alloc, program_preamble);
        rt.appendRuntimeHelpersWithStandaloneLocalNames(&with_name, arena_alloc, .{ .keep_names = true }, options.minify_whitespace, transformer.runtime_es5_compat, .{ .keep_names = keep_names_helper_name orelse return error.TransformError }) catch return error.OutOfMemory;
        var final_options = cg.options;
        final_options.program_preamble = with_name.items;
        cg = Codegen.initWithOptions(arena_alloc, transformer.ast, final_options);
        cg.comments = scanner.comments.items;
        if (options.sourcemap) {
            cg.addSourceFile(file_path) catch {};
            cg.line_offsets = scanner.line_offsets.items;
        }
        output = cg.generate(root) catch return error.CodegenError;
        transformer.runtime_helpers.keep_names = true;
        has_helpers = true;
    }
    if (commonjs_tail.len > 0) {
        const separator = if (options.minify_whitespace or std.mem.endsWith(u8, output, "\n")) "" else "\n";
        output = try std.mem.concat(arena_alloc, u8, &.{ output, separator, commonjs_tail });
    }
    if (options.ascii_only and !options.charset_utf8) {
        const rewritten = @import("codegen/output_text.zig").rewrite(arena_alloc, output, 0, .{
            .ascii_only = true,
            .brace_escapes = !options.unsupported.unicode_brace_escape,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Output of a source with errors, which are reported.
            error.UnreadableOutput => null,
        };
        if (rewritten) |result| {
            if (cg.sm_builder) |*sm| result.edits.moveAll(&sm.mappings);
            output = result.text;
        }
    }
    mem_profile.snap(&arena, "generate");

    // JSX runtime import 는 위 transformer finalize 단계에서 semantic ID 가 붙은 AST 노드로 생성.

    // Runtime helpers are emitted through codegen after directives/hashbang,
    // before user statements, so strict mode and generated source positions agree.

    // 8. Sentry Debug ID (UUID v4) — sourcemap_debug_ids 활성화 시 생성
    var debug_id_buf: [36]u8 = undefined;
    const debug_id: ?[]const u8 = if (options.sourcemap_debug_ids) blk: {
        // 결정론적 debugId — 입력 source 해시 기반 (reproducible build, io 불필요).
        SourceMap.generateUuidV4(&debug_id_buf, source);
        break :blk &debug_id_buf;
    } else null;

    // 9. 소스맵 생성. map.file 필드는 출력 파일명을 가리켜야 함 (Source Map Rev3
    // spec — source path 가 아닌 *생성된* 파일). caller 가 sourcemap_output_filename
    // 을 알려주면 그 값을, 아니면 빈 문자열 (spec 상 optional 필드 — invalid 한
    // source path 보다 안전. CLI 는 main.zig 에서 자동 set, library/NAPI 호출자는
    // 직접 전달 권장). #2217.
    const map_file_name: []const u8 = options.sourcemap_output_filename;
    var sourcemap_json: ?[]const u8 = null;
    if (options.sourcemap) {
        if (cg.sm_builder) |*sm| {
            sm.debug_id = debug_id;
            if (sm.generateJSON(map_file_name) catch null) |sm_json| {
                sourcemap_json = allocator.dupe(u8, sm_json) catch null;
            }
        }
    }

    // 10. footer 부착: sourceMappingURL (#2217) + debugId.
    // sourcemap_output_filename 이 있으면 `//# sourceMappingURL=<file>.map` 도 emit.
    // debugId 와 함께 부착하면 Sentry/DevTools 가 둘 다 인식.
    const need_sm_footer = options.sourcemap and
        sourcemap_json != null and
        options.sourcemap_output_filename.len > 0;
    const final_output = if (debug_id != null or need_sm_footer) blk: {
        var buf: std.ArrayList(u8) = .empty;
        buf.appendSlice(arena_alloc, output) catch break :blk output;
        if (output.len > 0 and output[output.len - 1] != '\n') {
            buf.append(arena_alloc, '\n') catch break :blk output;
        }
        if (need_sm_footer) {
            buf.appendSlice(arena_alloc, "//# sourceMappingURL=") catch break :blk output;
            url_path.append(&buf, arena_alloc, options.sourcemap_output_filename, .markup) catch break :blk output;
            buf.appendSlice(arena_alloc, ".map\n") catch break :blk output;
        }
        if (debug_id) |did| {
            buf.appendSlice(arena_alloc, "//# debugId=") catch break :blk output;
            buf.appendSlice(arena_alloc, did) catch break :blk output;
            buf.append(arena_alloc, '\n') catch break :blk output;
        }
        break :blk buf.items;
    } else output;
    // emit = generate 이후 jsx/css/runtime-helper prepend + sourcemap footer 까지 포함.
    mem_profile.snap(&arena, "emit");

    // Arena 밖으로 복제 (arena는 함수 종료 시 defer로 해제 — line 167).
    // mangle_metadata.skip_nodes는 arena-owned이므로 별도 deinit 불필요.
    const result_code = allocator.dupe(u8, final_output) catch return error.OutOfMemory;
    errdefer allocator.free(result_code);

    // 시맨틱 에러 복사: arena → allocator. 실패 시 이미 복사된 항목들 roll back.
    const semantic_errors: []const Diagnostic = if (analyzer_storage) |*analyzer|
        analyzer.errors.items
    else
        &.{};
    const owned_diagnostics: []const OwnedDiagnostic = if (semantic_errors.len == 0) &.{} else blk: {
        const buf = allocator.alloc(OwnedDiagnostic, semantic_errors.len) catch return error.OutOfMemory;
        var filled: usize = 0;
        errdefer {
            for (buf[0..filled]) |d| d.deinit(allocator);
            allocator.free(buf);
        }
        for (semantic_errors) |d| {
            buf[filled] = try OwnedDiagnostic.init(d, allocator);
            filled += 1;
        }
        break :blk buf;
    };
    errdefer {
        for (owned_diagnostics) |d| d.deinit(allocator);
        if (owned_diagnostics.len > 0) allocator.free(owned_diagnostics);
    }

    // line_offsets도 복사 (diagnostics 렌더링용). 에러 없으면 생략.
    const owned_line_offsets: []const u32 = if (semantic_errors.len == 0)
        &.{}
    else
        allocator.dupe(u32, scanner.line_offsets.items) catch return error.OutOfMemory;

    return .{
        .code = result_code,
        .sourcemap = sourcemap_json,
        .has_helpers = has_helpers,
        .diagnostics = owned_diagnostics,
        .line_offsets = owned_line_offsets,
    };
}

fn testTransformPlan(source: []const u8, file_path: []const u8, options: TranspileOptions) !TransformPlan {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(std.fs.path.extension(file_path));
    parser.configureAmbientFromPath(file_path);
    if (parser.source_mode != .ts) {
        if (options.flow) {
            parser.is_flow = true;
            scanner.has_flow_pragma = true;
            if (!parser.is_module) {
                parser.is_module = true;
                scanner.is_module = true;
                parser.is_unambiguous = true;
            }
        } else {
            parser.configureFlowFromPath(file_path);
        }
    }
    if (options.jsx_in_js and parser.source_mode != .ts) {
        parser.is_jsx = true;
    }
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    return buildTransformPlan(allocator, options, &parser, &parser.ast, false);
}

test "#4819 downlevel JS script mangling reuses transform semantic graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "function read(argument) { const local = argument + 1; return local; }");
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".cjs");
    _ = try parser.parse();
    try std.testing.expect(!parser.is_module);
    const minify: TranspileOptions = .{ .minify_identifiers = true };
    try std.testing.expect(canMangleWithTransformSemantic(minify, &parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .module_format = .cjs,
    }, &parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{ .minify_identifiers = true, .minify_syntax = true }, &parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{ .minify_identifiers = true, .unsupported = TransformOptions.compat.fromESTarget(.es5) }, &parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{ .minify_identifiers = true, .drop_console = true }, &parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .define = &.{.{ .key = "__VALUE__", .value = "e" }},
    }, &parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .use_define_for_class_fields = false,
    }, &parser));
    parser.is_module = true;
    try std.testing.expect(canMangleWithTransformSemantic(minify, &parser));
    parser.is_module = false;
    parser.ast.has_jsx = true;
    try std.testing.expect(canMangleWithTransformSemantic(minify, &parser));
}

test "#4819 extensionless JavaScript gate classifies retained and reanalyzed TypeScript syntax" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(
        allocator,
        "function read(value) { const local = value + 1; return local; }",
    );
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    _ = try parser.parse();
    try std.testing.expect(parser.source_mode == .js_lenient);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &parser));

    const retained_sources = [_][]const u8{
        "const value: number = 1;",
        "type Value = string; const value: Value = 'x';",
        "interface Value { name: string } const value: Value = { name: 'x' };",
        "const value = 1 as number;",
        "const value = 1 satisfies number;",
        "function read<T>(value: T): T { return value; }",
        "class Value { amount: number = 1; }",
        "namespace Mixed { export class Box { amount: number = 1; } } console.log(new Mixed.Box().amount);",
        "function seal(value: any): any { return value; } @seal class Counter { accessor amount: number = 1; }",
        "function seal(value: any): any { return value; } @seal class Box { amount: number = 1; }",
        "type Alias = number; function seal(value: any): any { return value; } @seal class Box { amount: Alias = 1; }",
    };
    for (retained_sources) |source| {
        var typed_scanner = try Scanner.init(allocator, source);
        var typed_parser = Parser.init(allocator, &typed_scanner);
        typed_parser.configureFromExtension(".unknown");
        _ = try typed_parser.parse();
        try std.testing.expect(typed_parser.source_mode == .js_lenient);
        try std.testing.expect(canMangleWithTransformSemantic(minify, &typed_parser));
    }

    const retained_type_only_sources = [_][]const u8{
        "declare const value: number; console.log(value);",
        "declare let value: number; console.log(value);",
        "declare var value: number; console.log(value);",
        "declare function value(): number; console.log(value());",
        "declare class Value { amount: number; }",
        "declare abstract class Value { amount: number; }",
        "declare const first: number, second: string; console.log(first, second);",
        "declare const { value, nested: { child } }: { value: number; nested: { child: number } }; console.log(value, child);",
        "declare const [first, second]: [number, number]; console.log(first, second);",
        "declare enum Ambient { A = 1 } console.log(Ambient.A);",
        "declare namespace Ambient { export const amount: number; } console.log(Ambient.amount);",
        "declare namespace Ambient.Nested { export const amount: number; } console.log(Ambient.Nested.amount);",
        "declare interface Shape { amount: number; } const value: Shape = { amount: 1 }; console.log(value.amount);",
        "declare type Amount = number; const value: Amount = 1; console.log(value);",
    };
    for (retained_type_only_sources) |source| {
        var typed_scanner = try Scanner.init(allocator, source);
        var typed_parser = Parser.init(allocator, &typed_scanner);
        typed_parser.configureFromExtension(".unknown");
        _ = try typed_parser.parse();
        try std.testing.expectEqual(@as(usize, 0), typed_parser.errors.items.len);
        try std.testing.expect(canMangleWithTransformSemantic(minify, &typed_parser));
    }

    const reanalyzed_sources = [_][]const u8{
        "declare const enum Ambient { A } console.log(typeof Ambient);",
        "const enum Value { A } console.log(Value.A);",
        "declare module 'ambient' { export const value: number; }",
        "declare namespace global { export const value: number; } console.log(global.value);",
        "import type { Value } from './types'; const value: Value = {} as Value;",
    };
    for (reanalyzed_sources) |source| {
        var typed_scanner = try Scanner.init(allocator, source);
        var typed_parser = Parser.init(allocator, &typed_scanner);
        typed_parser.configureFromExtension(".unknown");
        _ = try typed_parser.parse();
        try std.testing.expect(typed_parser.source_mode == .js_lenient);
        try std.testing.expect(!canMangleWithTransformSemantic(minify, &typed_parser));
    }

    var ambient_scanner = try Scanner.init(
        allocator,
        "declare module 'ambient' { import type { Value } from './types'; export const value: Value; } " ++
            "const live = 42; console.log(live);",
    );
    var ambient_parser = Parser.init(allocator, &ambient_scanner);
    ambient_parser.configureFromExtension(".unknown");
    const source_root = try ambient_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), ambient_parser.errors.items.len);
    try std.testing.expect(!canMangleWithTransformSemantic(minify, &ambient_parser));

    var analyzer = SemanticAnalyzer.init(allocator, &ambient_parser.ast);
    defer analyzer.deinit();
    try analyzer.analyze();
    var transformer = try Transformer.init(allocator, &ambient_parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    const output_root = try transformer.visitNode(source_root);
    try std.testing.expect(erasedAmbientStringModuleHasNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(erasedAmbientStringModuleContainsLenientGraphBlockers(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &ambient_parser, &transformer, output_root));

    var module_idx: ?ast_mod.NodeIndex = null;
    var binding_idx: ?ast_mod.NodeIndex = null;
    for (ambient_parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .ts_module_declaration or node.data.binary.flags != 1 or
            ambient_parser.ast.getNode(node.data.binary.left).tag != .string_literal) continue;
        module_idx = @fromBackingInt(@intCast(raw));
        for (ambient_parser.ast.nodes.items, 0..) |child, child_raw| {
            if (child.tag == .binding_identifier and child.span.start >= node.span.start and child.span.end <= node.span.end) {
                binding_idx = @fromBackingInt(@intCast(child_raw));
                break;
            }
        }
        break;
    }
    const module_node_idx = module_idx orelse return error.MissingAmbientStringModule;
    const source_binding_idx = binding_idx orelse return error.MissingAmbientModuleBinding;
    const module_raw = @backingInt(module_node_idx);
    const binding_raw = @backingInt(source_binding_idx);
    const original_module = transformer.ast.nodes.items[module_raw];
    const original_binding_id = transformer.symbol_ids.items[binding_raw];

    try std.testing.expect(!erasedAmbientStringModuleHasNoOutputSemanticFacts(&transformer, .none));
    try std.testing.expect(!erasedAmbientStringModuleContainsLenientGraphBlockers(&transformer, .none));
    try std.testing.expect(!erasedAmbientStringModuleHasNoOutputSemanticFacts(&transformer, module_node_idx));
    try std.testing.expect(!erasedAmbientStringModuleContainsLenientGraphBlockers(&transformer, module_node_idx));
    try std.testing.expect(!erasedAmbientStringModuleHasNoOutputSemanticFacts(&transformer, source_binding_idx));
    try std.testing.expect(!erasedAmbientStringModuleContainsLenientGraphBlockers(&transformer, source_binding_idx));

    transformer.ast.nodes.items[module_raw].data.binary.flags = 0;
    try std.testing.expect(!erasedAmbientStringModuleHasNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(!erasedAmbientStringModuleContainsLenientGraphBlockers(&transformer, output_root));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &ambient_parser, &transformer, output_root));
    transformer.ast.nodes.items[module_raw] = original_module;

    const name_idx = original_module.data.binary.left;
    const name_raw = @backingInt(name_idx);
    const original_name = transformer.ast.nodes.items[name_raw];
    transformer.ast.nodes.items[name_raw].tag = .binding_identifier;
    try std.testing.expect(!erasedAmbientStringModuleHasNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(!erasedAmbientStringModuleContainsLenientGraphBlockers(&transformer, output_root));
    transformer.ast.nodes.items[name_raw] = original_name;

    transformer.ast.nodes.items[module_raw].data.binary.right = @fromBackingInt(
        @intCast(transformer.ast.nodes.items.len + 1),
    );
    try std.testing.expect(!erasedAmbientStringModuleHasNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(!erasedAmbientStringModuleContainsLenientGraphBlockers(&transformer, output_root));
    transformer.ast.nodes.items[module_raw] = original_module;
    transformer.ast.nodes.items[module_raw].data.binary.right = name_idx;
    try std.testing.expect(!erasedAmbientStringModuleHasNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(!erasedAmbientStringModuleContainsLenientGraphBlockers(&transformer, output_root));
    transformer.ast.nodes.items[module_raw] = original_module;

    transformer.symbol_ids.items[binding_raw] = 0;
    try std.testing.expect(!erasedAmbientStringModuleHasNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(!erasedAmbientStringModuleContainsLenientGraphBlockers(&transformer, output_root));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &ambient_parser, &transformer, output_root));
    transformer.symbol_ids.items[binding_raw] = original_binding_id;

    const Symbol = @import("semantic/symbol.zig").Symbol;
    var fake_symbols = [_]Symbol{.{
        .name = transformer.ast.getNode(source_binding_idx).span,
        .scope_id = .none,
        .kind = .variable_let,
        .declaration_span = original_module.span,
    }};
    const original_symbols = transformer.symbols;
    transformer.symbols = &fake_symbols;
    try std.testing.expect(!erasedAmbientStringModuleHasNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(!erasedAmbientStringModuleContainsLenientGraphBlockers(&transformer, output_root));
    transformer.symbols = original_symbols;

    const original_symbol_ids = try allocator.dupe(?u32, transformer.symbol_ids.items);
    defer allocator.free(original_symbol_ids);
    transformer.symbol_ids.shrinkRetainingCapacity(0);
    try std.testing.expect(!erasedAmbientStringModuleHasNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(!erasedAmbientStringModuleContainsLenientGraphBlockers(&transformer, output_root));
    transformer.symbol_ids.clearRetainingCapacity();
    try transformer.symbol_ids.appendSlice(allocator, original_symbol_ids);

    var import_scanner = try Scanner.init(allocator, "import { value } from './values'; console.log(value);");
    var import_parser = Parser.init(allocator, &import_scanner);
    import_parser.configureFromExtension(".mjs");
    import_parser.source_mode = .js_lenient;
    _ = try import_parser.parse();
    try std.testing.expect(import_parser.is_module);
    try std.testing.expect(!canMangleWithTransformSemantic(minify, &import_parser));

    var import_equals_scanner = try Scanner.init(allocator, "import Runtime = require('runtime'); console.log(Runtime.value);");
    var import_equals_parser = Parser.init(allocator, &import_equals_scanner);
    import_equals_parser.configureFromExtension(".mjs");
    import_equals_parser.source_mode = .js_lenient;
    _ = try import_equals_parser.parse();
    try std.testing.expect(import_equals_parser.is_module);
    try std.testing.expect(!canMangleWithTransformSemantic(minify, &import_equals_parser));
}

test "#6193 erased ambient module proof rejects lenient syntax outside its subtree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "declare module 'ambient' { import type { Value } from './types'; export const value: Value; } " ++
        "import { outside } from './outside'; console.log(outside);";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".mjs");
    parser.source_mode = .js_lenient;
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.is_module);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.enable_exact_declaration_anchors = true;
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    try analyzer.analyze();
    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.visitNode(source_root);

    try std.testing.expect(erasedAmbientStringModuleHasNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(!erasedAmbientStringModuleContainsLenientGraphBlockers(&transformer, output_root));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
}

test "#6193 declaration-level type import reuse requires exact output erasure proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "declare module 'ambient' { import type { Shape } from './shape'; export const value: Shape; } " ++
        "console.log(({ Shape: 42 }).Shape); function noop() { return 0; }";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.visitNode(source_root);

    var import_raw: ?usize = null;
    var local_raw: ?usize = null;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
        if (node.tag != .import_declaration) continue;
        import_raw = raw;
        const import_decl = module_parser.readImportDeclExtras(transformer.ast, node.data.extra);
        if (import_decl.specs_len != 1) return error.UnexpectedTypeImportSpecifierCount;
        const spec_idx: ast_mod.NodeIndex = @fromBackingInt(
            @intCast(transformer.ast.extra_data.items[import_decl.specs_start]),
        );
        const spec = transformer.ast.getNode(spec_idx);
        if (spec.tag != .import_specifier) return error.UnexpectedTypeImportSpecifier;
        local_raw = @backingInt(spec.data.binary.right);
        break;
    }
    const import_index = import_raw orelse return error.MissingTypeImportDeclaration;
    const local_index = local_raw orelse return error.MissingTypeImportBinding;
    const import_node_index: ast_mod.NodeIndex = @fromBackingInt(@intCast(import_index));
    const import_node = transformer.ast.getNode(import_node_index);
    const import_extra = import_node.data.extra;
    var original_extra: [6]u32 = undefined;
    @memcpy(&original_extra, transformer.ast.extra_data.items[import_extra .. import_extra + 6]);
    const original_local = transformer.ast.nodes.items[local_index];
    const original_local_symbol = transformer.symbol_ids.items[local_index];
    const source_node_index: ast_mod.NodeIndex = @fromBackingInt(@intCast(original_extra[2]));
    const original_source_node = transformer.ast.getNode(source_node_index);
    const original_source_node_raw = @backingInt(source_node_index);
    const import_spec_idx: ast_mod.NodeIndex = @fromBackingInt(
        @intCast(transformer.ast.extra_data.items[original_extra[0]]),
    );
    const original_import_spec = transformer.ast.getNode(import_spec_idx);
    const original_parser_node_count = transformer.parser_node_count;

    try std.testing.expect(erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));

    const output_reachable = try ast_walk.collectReachableNodeIndicesFrom(allocator, transformer.ast, output_root);
    defer allocator.free(output_reachable);
    var output_shape_raw: ?usize = null;
    for (output_reachable) |raw| {
        const node = transformer.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (node.tag == .binding_identifier or node.span.end <= node.span.start or
            !std.mem.eql(u8, transformer.ast.getText(node.span), "Shape")) continue;
        output_shape_raw = raw;
        break;
    }
    const output_shape_index = output_shape_raw orelse return error.MissingOutputPropertyShape;
    const original_output_shape = transformer.ast.nodes.items[output_shape_index];
    try std.testing.expect(original_output_shape.tag != .jsx_identifier);

    const Symbol = @import("semantic/symbol.zig").Symbol;
    const original_transformer_symbols = transformer.symbols;
    const exact_import_symbol_index = original_transformer_symbols.len;
    const exact_import_symbol_id: u32 = @intCast(exact_import_symbol_index);
    const exact_import_symbols = try allocator.alloc(Symbol, exact_import_symbol_index + 1);
    @memcpy(exact_import_symbols[0..exact_import_symbol_index], original_transformer_symbols);
    exact_import_symbols[exact_import_symbol_index] = .{
        .name = transformer.ast.getNode(@fromBackingInt(@intCast(local_index))).span,
        .scope_id = @fromBackingInt(@intCast(0)),
        .kind = .import_binding,
        .declaration_span = original_import_spec.span,
    };
    transformer.symbols = exact_import_symbols;
    transformer.symbol_ids.items[local_index] = exact_import_symbol_id;
    const original_scope_map_value = analyzer.scope_maps.items[0].get("Shape");
    try analyzer.scope_maps.items[0].put(allocator, "Shape", exact_import_symbol_index);
    try std.testing.expect(erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    exact_import_symbols[exact_import_symbol_index].kind = .variable_const;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    exact_import_symbols[exact_import_symbol_index].kind = .import_binding;
    exact_import_symbols[exact_import_symbol_index].scope_id = .none;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    exact_import_symbols[exact_import_symbol_index].scope_id = @fromBackingInt(@intCast(transformer.scopes.len));
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    const wrong_scope_index = blk: {
        for (transformer.scope_maps, 0..) |scope_map, scope_idx| {
            if (scope_idx != 0 and scope_map.get("Shape") != @as(?usize, 0)) break :blk scope_idx;
        }
        return error.MissingAlternateScopeForHostileCheck;
    };
    exact_import_symbols[exact_import_symbol_index].scope_id = @fromBackingInt(@intCast(wrong_scope_index));
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    exact_import_symbols[exact_import_symbol_index].scope_id = @fromBackingInt(@intCast(0));
    exact_import_symbols[exact_import_symbol_index].name.end -= 1;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    exact_import_symbols[exact_import_symbol_index].name = transformer.ast.getNode(@fromBackingInt(@intCast(local_index))).span;
    exact_import_symbols[exact_import_symbol_index].declaration_span.end = import_node.span.end + 1;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    exact_import_symbols[exact_import_symbol_index].declaration_span = original_import_spec.span;
    try std.testing.expect(output_shape_index < transformer.symbol_ids.items.len);
    const original_output_shape_symbol = transformer.symbol_ids.items[output_shape_index];
    transformer.symbol_ids.items[output_shape_index] = exact_import_symbol_id;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.symbol_ids.items[output_shape_index] = original_output_shape_symbol;
    transformer.ast.nodes.items[output_shape_index].tag = .jsx_identifier;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[output_shape_index] = original_output_shape;
    transformer.symbol_ids.items[local_index] = original_local_symbol;
    transformer.symbols = original_transformer_symbols;
    if (original_scope_map_value) |symbol_id| {
        try analyzer.scope_maps.items[0].put(allocator, "Shape", symbol_id);
    } else {
        _ = analyzer.scope_maps.items[0].remove("Shape");
    }

    // Hostile controls: malformed root, reachable declaration, wrong declaration
    // kind/phase/attributes, missing or malformed specifier metadata, and lost
    // source binding identity/span must all fail closed.
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, .none));
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, import_node_index));

    transformer.ast.extra_data.items[import_extra + 3] &= ~(@as(u32, 1) << 4);
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[import_extra + 3] = original_extra[3];

    transformer.ast.extra_data.items[import_extra + 3] = (original_extra[3] & ~@as(u32, 0xF)) | 1;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[import_extra + 3] = original_extra[3];

    transformer.ast.extra_data.items[import_extra + 5] = 1;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[import_extra + 5] = original_extra[5];

    transformer.ast.extra_data.items[import_extra + 1] = 0;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[import_extra + 1] = original_extra[1];

    transformer.ast.extra_data.items[import_extra] = @intCast(transformer.ast.extra_data.items.len);
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[import_extra] = original_extra[0];

    transformer.ast.extra_data.items[import_extra + 2] = @intCast(transformer.parser_node_count + 1);
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[import_extra + 2] = original_extra[2];

    transformer.ast.extra_data.items[import_extra + 4] = @intCast(transformer.ast.extra_data.items.len + 1);
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[import_extra + 4] = original_extra[4];

    transformer.ast.nodes.items[original_source_node_raw].tag = .identifier_reference;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[original_source_node_raw] = original_source_node;

    transformer.ast.nodes.items[@backingInt(import_spec_idx)].span = .{
        .start = import_node.span.start - 1,
        .end = original_import_spec.span.end,
    };
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(import_spec_idx)] = original_import_spec;

    transformer.ast.nodes.items[import_index].data.extra = @intCast(transformer.ast.extra_data.items.len - 5);
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[import_index] = import_node;

    transformer.ast.nodes.items[local_index].span = .{
        .start = import_node.span.end,
        .end = import_node.span.end + 1,
    };
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[local_index] = original_local;

    transformer.symbol_ids.items[local_index] = @intCast(transformer.symbols.len);
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.symbol_ids.items[local_index] = original_local_symbol;

    transformer.parser_node_count = @intCast(import_index);
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.parser_node_count = original_parser_node_count;
    try std.testing.expectEqualSlices(u32, &original_extra, transformer.ast.extra_data.items[import_extra .. import_extra + 6]);

    const hostile_source = "declare namespace Types { import type { Shape } from './shape'; export const value: Shape; } " ++
        "console.log(typeof Shape);";
    var hostile_scanner = try Scanner.init(allocator, hostile_source);
    var hostile_parser = Parser.init(allocator, &hostile_scanner);
    hostile_parser.configureFromExtension(".unknown");
    const hostile_source_root = try hostile_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), hostile_parser.errors.items.len);
    var hostile_analyzer = SemanticAnalyzer.init(allocator, &hostile_parser.ast);
    defer hostile_analyzer.deinit();
    hostile_analyzer.is_module = hostile_parser.is_module;
    hostile_analyzer.is_strict_mode = hostile_parser.is_strict_mode;
    try hostile_analyzer.analyze();
    var hostile_transformer = try Transformer.init(allocator, &hostile_parser.ast, .{});
    defer hostile_transformer.deinit();
    try hostile_transformer.initSymbolIds(hostile_analyzer.symbol_ids.items);
    hostile_transformer.symbols = hostile_analyzer.symbols.items;
    hostile_transformer.references = hostile_analyzer.references.items;
    hostile_transformer.scopes = hostile_analyzer.scopes.items;
    hostile_transformer.scope_maps = hostile_analyzer.scope_maps.items;
    hostile_transformer.scope_owner_map = hostile_analyzer.scope_owner_map;
    hostile_transformer.node_scope_provenance = hostile_analyzer.node_scope_provenance;
    hostile_transformer.source_owned_retirements = hostile_analyzer.source_owned_retirements;
    hostile_transformer.scope_history = hostile_analyzer.scope_history;
    hostile_transformer.helper_scope_map = hostile_analyzer.helper_scope_map;
    hostile_transformer.namespace_member_owners = &hostile_analyzer.namespace_member_owners;
    hostile_transformer.namespace_declaration_owners = &hostile_analyzer.namespace_declaration_owners;
    hostile_transformer.semantic_edit_enabled = true;
    hostile_transformer.unresolved_references = &hostile_analyzer.unresolved_references;
    const hostile_output_root = try hostile_transformer.visitNode(hostile_source_root);
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(
        &hostile_transformer,
        hostile_output_root,
    ));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(
        minify,
        &hostile_parser,
        &hostile_transformer,
        hostile_output_root,
    ));
}

test "#6193 detached named default namespace and standalone inline type import proofs reject fifteen graph mutations each" {
    const sources = [_][]const u8{
        "import type { Shape } from './types'; globalThis.Shape = 21; console.log(Shape);",
        "import type Shape from './types'; globalThis.Shape = 21; console.log(Shape);",
        "import type * as Shape from './types'; globalThis.Shape = 21; console.log(Shape);",
        "import { type Shape } from './types'; globalThis.Shape = 21; console.log(Shape);",
    };
    for (sources) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var scanner = try Scanner.init(allocator, source);
        var parser = Parser.init(allocator, &scanner);
        parser.configureFromExtension(".ts");
        const source_root = try parser.parse();
        try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

        var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
        defer analyzer.deinit();
        analyzer.is_ts = true;
        analyzer.is_module = parser.is_module;
        analyzer.is_strict_mode = parser.is_strict_mode;
        analyzer.collect_unresolved_reference_nodes = true;
        analyzer.enable_exact_declaration_anchors = true;
        analyzer.enable_source_external_origins = true;
        try analyzer.analyze();
        const shadow_snapshot = (try captureTypeImportShadowIdentitySnapshot(
            allocator,
            &parser,
            &analyzer,
        )) orelse return error.MissingTypeImportShadowSnapshot;
        const runtime_import_snapshot = try captureRuntimeImportIdentitySnapshot(
            allocator,
            &parser,
            &analyzer,
        );

        var transformer = try Transformer.init(allocator, &parser.ast, .{});
        defer transformer.deinit();
        try transformer.initSymbolIds(analyzer.symbol_ids.items);
        transformer.symbols = analyzer.symbols.items;
        transformer.references = analyzer.references.items;
        transformer.scopes = analyzer.scopes.items;
        transformer.scope_maps = analyzer.scope_maps.items;
        transformer.scope_owner_map = analyzer.scope_owner_map;
        transformer.node_scope_provenance = analyzer.node_scope_provenance;
        transformer.helper_scope_map = analyzer.helper_scope_map;
        transformer.namespace_member_owners = &analyzer.namespace_member_owners;
        transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
        transformer.semantic_edit_enabled = true;
        transformer.unresolved_references = &analyzer.unresolved_references;
        transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
        transformer.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
        const output_root = try transformer.visitNode(source_root);
        if (try transformer.finishSemanticEdit()) |edited| {
            analyzer.applyEdit(edited);
            transformer.symbols = analyzer.symbols.items;
            transformer.references = analyzer.references.items;
            transformer.scopes = analyzer.scopes.items;
            transformer.scope_maps = analyzer.scope_maps.items;
            transformer.scope_owner_map = analyzer.scope_owner_map;
            transformer.node_scope_provenance = analyzer.node_scope_provenance;
            transformer.helper_scope_map = analyzer.helper_scope_map;
        }
        try std.testing.expect(try detachErasedTypeImportExternalReads(
            allocator,
            &transformer,
            &analyzer,
            output_root,
            shadow_snapshot,
            runtime_import_snapshot,
        ));

        const GraphProof = struct {
            fn accepts(
                output_transformer: *const Transformer,
                root: ast_mod.NodeIndex,
                snapshot: TypeImportShadowIdentitySnapshot,
            ) bool {
                return erasedImportDeclarationsHaveNoOutputSemanticFactsForTypeImportsWithShadowSnapshot(
                    output_transformer,
                    root,
                    true,
                    false,
                    false,
                    snapshot,
                );
            }
        };
        try std.testing.expect(GraphProof.accepts(&transformer, output_root, shadow_snapshot));

        var proof_iterator = transformer.erased_type_import_external_references.iterator();
        const proof_entry = proof_iterator.next() orelse return error.MissingDetachedExternalReferenceProof;
        const reference_raw = proof_entry.key_ptr.*;
        const original_proof = proof_entry.value_ptr.*;
        try std.testing.expect(proof_iterator.next() == null);
        var detected_mutations: usize = 0;

        _ = transformer.explicit_global_reference_nodes.remove(reference_raw);
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        try transformer.explicit_global_reference_nodes.put(allocator, reference_raw, {});
        detected_mutations += 1;

        _ = transformer.erased_type_import_external_references.remove(reference_raw);
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        try transformer.erased_type_import_external_references.put(allocator, reference_raw, original_proof);
        detected_mutations += 1;

        const proof = transformer.erased_type_import_external_references.getPtr(reference_raw).?;
        proof.import_node_index = .none;
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        proof.* = original_proof;
        detected_mutations += 1;

        proof.import_node.data.extra += 1;
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        proof.* = original_proof;
        detected_mutations += 1;

        proof.import_local_node_index = .none;
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        proof.* = original_proof;
        detected_mutations += 1;

        proof.import_symbol_id ^= 1;
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        proof.* = original_proof;
        detected_mutations += 1;

        proof.reference.node_index = .none;
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        proof.* = original_proof;
        detected_mutations += 1;

        proof.reference.symbol_id = @fromBackingInt(@intCast(original_proof.import_symbol_id ^ 1));
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        proof.* = original_proof;
        detected_mutations += 1;

        proof.reference.flags = .{ .write = true };
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        proof.* = original_proof;
        detected_mutations += 1;

        proof.reference.scope_id = .none;
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        proof.* = original_proof;
        detected_mutations += 1;

        const reference_node_raw = @backingInt(original_proof.reference.node_index);
        const original_reference_node = transformer.ast.nodes.items[reference_node_raw];
        transformer.ast.nodes.items[reference_node_raw].span.end -= 1;
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        transformer.ast.nodes.items[reference_node_raw] = original_reference_node;
        detected_mutations += 1;

        proof.import_local_node.span.end -= 1;
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        proof.* = original_proof;
        detected_mutations += 1;

        const local_raw = @backingInt(original_proof.import_local_node_index);
        const original_local_symbol_id = transformer.symbol_ids.items[local_raw];
        transformer.symbol_ids.items[local_raw] = null;
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        transformer.symbol_ids.items[local_raw] = original_local_symbol_id;
        detected_mutations += 1;

        const import_symbol_scope = transformer.symbols[original_proof.import_symbol_id].scope_id.toIndex();
        const import_scope_name = transformer.ast.getText(original_proof.import_local_node.span);
        const mutable_scope_maps = @constCast(transformer.scope_maps);
        const original_scope_symbol = mutable_scope_maps[import_symbol_scope].get(import_scope_name);
        _ = mutable_scope_maps[import_symbol_scope].remove(import_scope_name);
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        try mutable_scope_maps[import_symbol_scope].put(
            allocator,
            import_scope_name,
            original_scope_symbol orelse return error.MissingOriginalImportedScopeBinding,
        );
        detected_mutations += 1;

        const original_references = transformer.references;
        const residual_references = try allocator.alloc(SemanticReference, original_references.len + 1);
        @memcpy(residual_references[0..original_references.len], original_references);
        residual_references[original_references.len] = original_proof.reference;
        transformer.references = residual_references;
        try std.testing.expect(!GraphProof.accepts(&transformer, output_root, shadow_snapshot));
        transformer.references = original_references;
        detected_mutations += 1;

        try std.testing.expectEqual(@as(usize, 15), detected_mutations);
    }
}

test "#6193 mixed inline type import external reads require exact surviving runtime import identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "import { type Shape, runtimeValue as amount } from './values.mjs' with { \"resolution-mode\": \"import\" }; " ++
        "globalThis.Shape = 21; console.log(Shape + amount);";

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_ts = true;
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_exact_declaration_anchors = true;
    analyzer.enable_source_external_origins = true;
    try analyzer.analyze();
    const shadow_snapshot = (try captureTypeImportShadowIdentitySnapshot(
        allocator,
        &parser,
        &analyzer,
    )) orelse return error.MissingTypeImportShadowSnapshot;
    const runtime_snapshot = (try captureRuntimeImportIdentitySnapshot(
        allocator,
        &parser,
        &analyzer,
    )) orelse return error.MissingRuntimeImportIdentitySnapshot;
    try std.testing.expectEqual(@as(usize, 1), runtime_snapshot.inline_type_specifiers.len);
    try std.testing.expectEqual(@as(usize, 1), runtime_snapshot.declarations.len);

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    transformer.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
    const output_root = try transformer.visitNode(source_root);
    if (try transformer.finishSemanticEdit()) |edited| {
        analyzer.applyEdit(edited);
        transformer.symbols = analyzer.symbols.items;
        transformer.references = analyzer.references.items;
        transformer.scopes = analyzer.scopes.items;
        transformer.scope_maps = analyzer.scope_maps.items;
        transformer.scope_owner_map = analyzer.scope_owner_map;
        transformer.helper_scope_map = analyzer.helper_scope_map;
    }
    try std.testing.expect(try detachErasedTypeImportExternalReads(
        allocator,
        &transformer,
        &analyzer,
        output_root,
        shadow_snapshot,
        runtime_snapshot,
    ));

    const GraphProof = struct {
        fn accepts(
            output_transformer: *const Transformer,
            root: ast_mod.NodeIndex,
            snapshot: RuntimeImportIdentitySnapshot,
        ) bool {
            return erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
                output_transformer,
                root,
                snapshot,
            ) and runtimeImportsHaveExactOutputIdentity(output_transformer, root, snapshot);
        }
    };
    try std.testing.expect(erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_snapshot,
    ));
    try std.testing.expect(runtimeImportsHaveExactOutputIdentity(&transformer, output_root, runtime_snapshot));

    var proof_iterator = transformer.erased_type_import_external_references.iterator();
    const proof_entry = proof_iterator.next() orelse return error.MissingDetachedExternalReferenceProof;
    const reference_raw = proof_entry.key_ptr.*;
    const original_proof = proof_entry.value_ptr.*;
    try std.testing.expect(original_proof.inline_specifier != null);
    try std.testing.expect(proof_iterator.next() == null);
    var detected_mutations: usize = 0;

    _ = transformer.explicit_global_reference_nodes.remove(reference_raw);
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    try transformer.explicit_global_reference_nodes.put(allocator, reference_raw, {});
    detected_mutations += 1;

    _ = transformer.erased_type_import_external_references.remove(reference_raw);
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    try transformer.erased_type_import_external_references.put(allocator, reference_raw, original_proof);
    detected_mutations += 1;

    const proof = transformer.erased_type_import_external_references.getPtr(reference_raw).?;
    proof.inline_specifier = null;
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    proof.* = original_proof;
    detected_mutations += 1;

    var inline_proof = proof.inline_specifier.?;
    inline_proof.specifier_index = .none;
    proof.inline_specifier = inline_proof;
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    proof.* = original_proof;
    detected_mutations += 1;

    inline_proof = proof.inline_specifier.?;
    inline_proof.imported_index = .none;
    proof.inline_specifier = inline_proof;
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    proof.* = original_proof;
    detected_mutations += 1;

    inline_proof = proof.inline_specifier.?;
    inline_proof.specifier_node.data.binary.flags = 0;
    proof.inline_specifier = inline_proof;
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    proof.* = original_proof;
    detected_mutations += 1;

    inline_proof = proof.inline_specifier.?;
    inline_proof.specifier_node.data.binary.right = .none;
    proof.inline_specifier = inline_proof;
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    proof.* = original_proof;
    detected_mutations += 1;

    inline_proof = proof.inline_specifier.?;
    inline_proof.imported_node.span.end -= 1;
    proof.inline_specifier = inline_proof;
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    proof.* = original_proof;
    detected_mutations += 1;

    proof.import_node.span.end -= 1;
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    proof.* = original_proof;
    detected_mutations += 1;

    proof.reference.flags = .{ .write = true };
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    proof.* = original_proof;
    detected_mutations += 1;

    const specifier_raw = @backingInt(original_proof.inline_specifier.?.specifier_index);
    const original_specifier = transformer.ast.nodes.items[specifier_raw];
    transformer.ast.nodes.items[specifier_raw].data.binary.flags = 0;
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    transformer.ast.nodes.items[specifier_raw] = original_specifier;
    detected_mutations += 1;

    const original_references = transformer.references;
    const residual_references = try allocator.alloc(SemanticReference, original_references.len + 1);
    @memcpy(residual_references[0..original_references.len], original_references);
    residual_references[original_references.len] = original_proof.reference;
    transformer.references = residual_references;
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    transformer.references = original_references;
    detected_mutations += 1;

    const runtime_import_identity = runtime_snapshot.declarations[0];
    try std.testing.expectEqual(@as(usize, 1), runtime_import_identity.attributes.len);
    const output_reachable = try ast_walk.collectReachableNodeIndicesFrom(
        allocator,
        transformer.ast,
        output_root,
    );
    defer allocator.free(output_reachable);
    var output_import_extra: ?u32 = null;
    for (output_reachable) |raw| {
        const node = transformer.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (node.tag == .import_declaration and
            std.meta.eql(node.span, runtime_import_identity.span))
        {
            output_import_extra = node.data.extra;
            break;
        }
    }
    const import_extra = output_import_extra orelse return error.MissingAttributedRuntimeImport;
    const attribute_start_slot = import_extra + 4;
    const attribute_len_slot = import_extra + 5;
    const original_attribute_start = transformer.ast.extra_data.items[attribute_start_slot];
    const original_attribute_len = transformer.ast.extra_data.items[attribute_len_slot];

    transformer.ast.extra_data.items[attribute_len_slot] = 0;
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    transformer.ast.extra_data.items[attribute_len_slot] = original_attribute_len;
    detected_mutations += 1;

    transformer.ast.extra_data.items[attribute_start_slot] = std.math.maxInt(u32);
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    transformer.ast.extra_data.items[attribute_start_slot] = original_attribute_start;
    detected_mutations += 1;

    const attribute_raw = transformer.ast.extra_data.items[original_attribute_start];
    const original_attribute_node = transformer.ast.nodes.items[attribute_raw];
    transformer.ast.nodes.items[attribute_raw].data.binary.flags = 1;
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    transformer.ast.nodes.items[attribute_raw] = original_attribute_node;
    detected_mutations += 1;

    const mutable_attributes = @constCast(runtime_import_identity.attributes);
    const original_attribute_identity = mutable_attributes[0];
    mutable_attributes[0].value_index = mutable_attributes[0].key_index;
    try std.testing.expect(!GraphProof.accepts(&transformer, output_root, runtime_snapshot));
    mutable_attributes[0] = original_attribute_identity;
    detected_mutations += 1;

    try std.testing.expectEqual(@as(usize, 16), detected_mutations);
}

test "#6193 erased type import permits only exact same-name runtime bindings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "import type { Model } from './types'; " ++
        "function read(Model: number) { function nested() { return Model; } " ++
        "const value: Model = Model + 1; return nested() + value; } " ++
        "console.log(read(4));";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_ts = true;
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_exact_declaration_anchors = true;
    analyzer.enable_source_external_origins = true;
    try analyzer.analyze();
    const shadow_snapshot = (try captureTypeImportShadowIdentitySnapshot(
        allocator,
        &parser,
        &analyzer,
    )) orelse return error.MissingTypeImportShadowSnapshot;
    const TypeImportProof = struct {
        fn canMangle(
            options: TranspileOptions,
            source_parser: *const Parser,
            output_transformer: *const Transformer,
            output_root: ast_mod.NodeIndex,
            snapshot: TypeImportShadowIdentitySnapshot,
        ) bool {
            return canMangleWithTransformSemanticAfterEditWithTypeImportShadowSnapshot(
                options,
                source_parser,
                output_transformer,
                output_root,
                null,
                null,
                snapshot,
            );
        }
    };

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.scope_history = analyzer.scope_history;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    transformer.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
    const output_root = try transformer.visitNode(source_root);

    var type_import_local_raw: ?u32 = null;
    var runtime_binding_raw: ?u32 = null;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
        if (node.tag == .import_declaration) {
            const import_decl = module_parser.readImportDeclExtras(transformer.ast, node.data.extra);
            if (import_decl.specs_len != 1) return error.UnexpectedTypeImportSpecifierCount;
            const spec_index: ast_mod.NodeIndex = @fromBackingInt(
                @intCast(transformer.ast.extra_data.items[import_decl.specs_start]),
            );
            const specifier = transformer.ast.getNode(spec_index);
            if (specifier.tag != .import_specifier) return error.UnexpectedTypeImportSpecifier;
            type_import_local_raw = @backingInt(specifier.data.binary.right);
        } else if (node.tag == .binding_identifier and isValidAstTextSpan(transformer.ast, node.span) and
            std.mem.eql(u8, transformer.ast.getText(node.span), "Model"))
        {
            runtime_binding_raw = @intCast(raw);
        }
    }
    const import_raw = type_import_local_raw orelse return error.MissingTypeImportBinding;
    const binding_raw = runtime_binding_raw orelse return error.MissingRuntimeShadowBinding;
    const imported_symbol_id = transformer.symbol_ids.items[import_raw] orelse return error.MissingTypeImportSymbol;
    const binding_symbol_id = transformer.symbol_ids.items[binding_raw] orelse return error.MissingRuntimeShadowSymbol;
    if (imported_symbol_id == binding_symbol_id) return error.TypeImportAndRuntimeBindingShareSymbol;

    const reachable = try ast_walk.collectReachableNodeIndicesFrom(allocator, transformer.ast, output_root);
    defer allocator.free(reachable);
    const closure_name_start = (std.mem.indexOf(u8, source, "return Model;") orelse return error.MissingClosureRead) + "return ".len;
    var runtime_reference_raw: ?u32 = null;
    var runtime_reference_row: ?usize = null;
    var alternate_reference_scope: ?ScopeId = null;
    for (reachable) |raw| {
        const node = transformer.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (node.tag != .identifier_reference or !isValidAstTextSpan(transformer.ast, node.span) or
            !std.mem.eql(u8, transformer.ast.getText(node.span), "Model") or
            raw >= transformer.symbol_ids.items.len or transformer.symbol_ids.items[raw] != binding_symbol_id) continue;
        var matching_row: ?usize = null;
        for (transformer.references, 0..) |reference, index| {
            if (!reference.node_index.isNone() and @backingInt(reference.node_index) == raw) {
                if (matching_row != null) return error.DuplicateRuntimeShadowReference;
                matching_row = index;
            }
        }
        const reference_row = matching_row orelse return error.MissingRuntimeShadowReferenceRow;
        if (node.span.start == closure_name_start) {
            runtime_reference_raw = @intCast(raw);
            runtime_reference_row = reference_row;
        } else if (alternate_reference_scope == null) {
            alternate_reference_scope = transformer.references[reference_row].scope_id;
        }
    }
    const reference_raw = runtime_reference_raw orelse return error.MissingRuntimeShadowReference;
    const reference_index = runtime_reference_row orelse return error.MissingRuntimeShadowReferenceRow;
    const alternate_scope = alternate_reference_scope orelse return error.MissingAlternateRuntimeShadowScope;
    const binding_symbol = transformer.symbols[binding_symbol_id];
    const binding_scope = binding_symbol.scope_id.toIndex();
    if (binding_scope >= transformer.scope_maps.len or
        transformer.scope_maps[binding_scope].get("Model") != @as(?usize, @intCast(binding_symbol_id)))
    {
        return error.MissingRuntimeShadowScopeBinding;
    }
    try std.testing.expect(alternate_scope != transformer.references[reference_index].scope_id);
    try std.testing.expect(scopeResolvesNameToSymbol(
        &transformer,
        alternate_scope,
        "Model",
        @intCast(binding_symbol_id),
    ));

    try std.testing.expect(erasedTypeImportDeclarationsHaveNoOutputSemanticFactsWithShadowSnapshot(
        &transformer,
        output_root,
        shadow_snapshot,
    ));
    try std.testing.expect(TypeImportProof.canMangle(minify, &parser, &transformer, output_root, shadow_snapshot));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));

    // Each mutation is independently restored so the next hostile case starts
    // from the exact valid graph. These target the output binding, value edge,
    // reference scope, and the lexical map used to disambiguate the shared name.
    const original_reference_symbol_id = transformer.symbol_ids.items[reference_raw];
    transformer.symbol_ids.items[reference_raw] = null;
    try std.testing.expect(!TypeImportProof.canMangle(minify, &parser, &transformer, output_root, shadow_snapshot));
    transformer.symbol_ids.items[reference_raw] = original_reference_symbol_id;

    transformer.symbol_ids.items[reference_raw] = imported_symbol_id;
    try std.testing.expect(!TypeImportProof.canMangle(minify, &parser, &transformer, output_root, shadow_snapshot));
    transformer.symbol_ids.items[reference_raw] = original_reference_symbol_id;

    const original_binding_symbol_id = transformer.symbol_ids.items[binding_raw];
    transformer.symbol_ids.items[binding_raw] = imported_symbol_id;
    try std.testing.expect(!TypeImportProof.canMangle(minify, &parser, &transformer, output_root, shadow_snapshot));
    transformer.symbol_ids.items[binding_raw] = original_binding_symbol_id;

    const original_reference = transformer.references[reference_index];
    const mutable_references = @constCast(transformer.references);
    mutable_references[reference_index].symbol_id = @fromBackingInt(@intCast(imported_symbol_id));
    try std.testing.expect(!TypeImportProof.canMangle(minify, &parser, &transformer, output_root, shadow_snapshot));
    mutable_references[reference_index] = original_reference;

    mutable_references[reference_index].scope_id = @fromBackingInt(@intCast(0));
    try std.testing.expect(!TypeImportProof.canMangle(minify, &parser, &transformer, output_root, shadow_snapshot));
    mutable_references[reference_index] = original_reference;

    // A different valid nested scope still resolves to the same parameter ID.
    // Name-resolution alone accepts this mutation; the source ScopeId snapshot
    // must reject it as an identity change.
    mutable_references[reference_index].scope_id = alternate_scope;
    try std.testing.expect(scopeResolvesNameToSymbol(&transformer, alternate_scope, "Model", binding_symbol_id));
    try std.testing.expect(!TypeImportProof.canMangle(minify, &parser, &transformer, output_root, shadow_snapshot));
    mutable_references[reference_index] = original_reference;

    mutable_references[reference_index].scope_id = @fromBackingInt(@intCast(transformer.scopes.len + 1));
    try std.testing.expect(!TypeImportProof.canMangle(minify, &parser, &transformer, output_root, shadow_snapshot));
    mutable_references[reference_index] = original_reference;

    const original_binding_name = binding_symbol.name;
    const mutable_symbols = @constCast(transformer.symbols);
    mutable_symbols[binding_symbol_id].name.end -= 1;
    try std.testing.expect(!TypeImportProof.canMangle(minify, &parser, &transformer, output_root, shadow_snapshot));
    mutable_symbols[binding_symbol_id].name = original_binding_name;

    const mutable_scope_maps = @constCast(transformer.scope_maps);
    const original_scope_binding = mutable_scope_maps[binding_scope].get("Model");
    _ = mutable_scope_maps[binding_scope].remove("Model");
    try std.testing.expect(!TypeImportProof.canMangle(minify, &parser, &transformer, output_root, shadow_snapshot));
    try mutable_scope_maps[binding_scope].put(allocator, "Model", original_scope_binding orelse return error.MissingOriginalScopeBinding);

    const original_reference_origin = transformer.reference_origin_map.get(reference_raw);
    try transformer.reference_origin_map.put(allocator, reference_raw, reference_raw + 1);
    try std.testing.expect(!TypeImportProof.canMangle(minify, &parser, &transformer, output_root, shadow_snapshot));
    if (original_reference_origin) |origin| {
        try transformer.reference_origin_map.put(allocator, reference_raw, origin);
    } else {
        _ = transformer.reference_origin_map.remove(reference_raw);
    }

    const original_references = transformer.references;
    const missing_reference_rows = try allocator.alloc(SemanticReference, original_references.len - 1);
    @memcpy(missing_reference_rows[0..reference_index], original_references[0..reference_index]);
    @memcpy(missing_reference_rows[reference_index..], original_references[reference_index + 1 ..]);
    transformer.references = missing_reference_rows;
    try std.testing.expect(!TypeImportProof.canMangle(minify, &parser, &transformer, output_root, shadow_snapshot));
    transformer.references = original_references;

    const duplicate_reference_rows = try allocator.alloc(SemanticReference, original_references.len + 1);
    @memcpy(duplicate_reference_rows[0..original_references.len], original_references);
    duplicate_reference_rows[original_references.len] = original_reference;
    transformer.references = duplicate_reference_rows;
    try std.testing.expect(!TypeImportProof.canMangle(minify, &parser, &transformer, output_root, shadow_snapshot));
}

test "#6193 erased ambient namespace import-equals requires exact subtree proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "declare namespace Types { import Shape = require('./shape'); export const global: number; " ++
        "export const value: Shape; } console.log(({ Shape: 42, Color: 43 }).Color); function noop() { return 0; }";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.visitNode(source_root);

    try std.testing.expect(erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(
        minify,
        &parser,
        &transformer,
        output_root,
    ));

    var namespace_index: ?ast_mod.NodeIndex = null;
    var import_equals_index: ?ast_mod.NodeIndex = null;
    var local_index: ?ast_mod.NodeIndex = null;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
        if (node.tag == .ts_module_declaration and node.data.binary.flags == 1) {
            namespace_index = @fromBackingInt(@intCast(raw));
        }
        if (node.tag == .ts_import_equals_declaration) {
            import_equals_index = @fromBackingInt(@intCast(raw));
            local_index = node.data.binary.left;
        }
    }
    const namespace_idx = namespace_index orelse return error.MissingAmbientNamespace;
    const import_equals_idx = import_equals_index orelse return error.MissingImportEquals;
    const local_idx = local_index orelse return error.MissingImportEqualsLocal;
    const namespace_raw = @backingInt(namespace_idx);
    const import_equals_raw = @backingInt(import_equals_idx);
    const local_raw = @backingInt(local_idx);
    const original_namespace = transformer.ast.nodes.items[namespace_raw];
    const original_import_equals = transformer.ast.nodes.items[import_equals_raw];
    const original_local = transformer.ast.nodes.items[local_raw];
    const original_local_symbol = transformer.symbol_ids.items[local_raw];
    const original_parser_node_count = transformer.parser_node_count;

    const namespace_name_raw = @backingInt(original_namespace.data.binary.left);
    const original_namespace_name = transformer.ast.nodes.items[namespace_name_raw];
    var global_binding_span: ?@TypeOf(original_local.span) = null;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count]) |node| {
        if (node.tag == .binding_identifier and isValidSourceTextSpan(&parser.ast, node.span) and
            std.mem.eql(u8, parser.ast.getText(node.span), "global") and
            node.span.start >= original_namespace.span.start and node.span.end <= original_namespace.span.end)
        {
            global_binding_span = node.span;
            break;
        }
    }
    const global_span = global_binding_span orelse return error.MissingGlobalNameForHostileCheck;

    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        .none,
    ));
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        namespace_idx,
    ));

    transformer.ast.nodes.items[namespace_name_raw].span = global_span;
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    transformer.ast.nodes.items[namespace_name_raw] = original_namespace_name;

    transformer.ast.nodes.items[namespace_raw].data.binary.flags = 0;
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    transformer.ast.nodes.items[namespace_raw] = original_namespace;

    transformer.ast.nodes.items[import_equals_raw].data.binary.flags = 1;
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    transformer.ast.nodes.items[import_equals_raw] = original_import_equals;

    transformer.symbol_ids.items[local_raw] = 0;
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    transformer.symbol_ids.items[local_raw] = original_local_symbol;

    transformer.ast.nodes.items[local_raw].tag = .binding_identifier;
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    transformer.ast.nodes.items[local_raw] = original_local;

    transformer.ast.nodes.items[local_raw].span.end = original_import_equals.span.end;
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    transformer.ast.nodes.items[local_raw] = original_local;

    transformer.ast.nodes.items[import_equals_raw].data.binary.right = @fromBackingInt(
        @intCast(transformer.parser_node_count),
    );
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    transformer.ast.nodes.items[import_equals_raw] = original_import_equals;

    const original_symbol_ids = try allocator.dupe(?u32, transformer.symbol_ids.items);
    defer allocator.free(original_symbol_ids);
    transformer.symbol_ids.shrinkRetainingCapacity(0);
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    transformer.symbol_ids.clearRetainingCapacity();
    try transformer.symbol_ids.appendSlice(allocator, original_symbol_ids);

    const Symbol = @import("semantic/symbol.zig").Symbol;
    const original_symbols = transformer.symbols;
    var fake_symbols = [_]Symbol{.{
        .name = original_local.span,
        .scope_id = .none,
        .kind = .variable_const,
        .declaration_span = original_import_equals.span,
    }};
    transformer.symbols = &fake_symbols;
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    transformer.symbols = original_symbols;

    const output_references = try reference_walk.collectIdentifierReferences(
        allocator,
        transformer.ast,
        output_root,
    );
    defer allocator.free(output_references);
    if (output_references.len == 0) return error.MissingOutputReference;
    const output_reference_raw = @backingInt(output_references[0]);
    const original_output_reference = transformer.ast.nodes.items[output_reference_raw];
    transformer.ast.nodes.items[output_reference_raw].span = original_local.span;
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    transformer.ast.nodes.items[output_reference_raw] = original_output_reference;

    transformer.parser_node_count = @intCast(import_equals_raw);
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    transformer.parser_node_count = original_parser_node_count;

    const outside_unhandled_source = "declare namespace Types { import Shape = require('./shape'); export const value: Shape; } " ++
        "const runtimeValue = 74; export = runtimeValue;";
    var outside_unhandled_scanner = try Scanner.init(allocator, outside_unhandled_source);
    var outside_unhandled_parser = Parser.init(allocator, &outside_unhandled_scanner);
    outside_unhandled_parser.configureFromExtension(".mjs");
    outside_unhandled_parser.source_mode = .js_lenient;
    const outside_unhandled_root = try outside_unhandled_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), outside_unhandled_parser.errors.items.len);
    var outside_unhandled_analyzer = SemanticAnalyzer.init(allocator, &outside_unhandled_parser.ast);
    defer outside_unhandled_analyzer.deinit();
    outside_unhandled_analyzer.is_module = outside_unhandled_parser.is_module;
    outside_unhandled_analyzer.is_strict_mode = outside_unhandled_parser.is_strict_mode;
    try outside_unhandled_analyzer.analyze();
    var outside_unhandled_transformer = try Transformer.init(
        allocator,
        &outside_unhandled_parser.ast,
        .{},
    );
    defer outside_unhandled_transformer.deinit();
    try outside_unhandled_transformer.initSymbolIds(outside_unhandled_analyzer.symbol_ids.items);
    outside_unhandled_transformer.symbols = outside_unhandled_analyzer.symbols.items;
    outside_unhandled_transformer.references = outside_unhandled_analyzer.references.items;
    outside_unhandled_transformer.scopes = outside_unhandled_analyzer.scopes.items;
    outside_unhandled_transformer.scope_maps = outside_unhandled_analyzer.scope_maps.items;
    outside_unhandled_transformer.scope_owner_map = outside_unhandled_analyzer.scope_owner_map;
    outside_unhandled_transformer.node_scope_provenance = outside_unhandled_analyzer.node_scope_provenance;
    outside_unhandled_transformer.source_owned_retirements = outside_unhandled_analyzer.source_owned_retirements;
    outside_unhandled_transformer.scope_history = outside_unhandled_analyzer.scope_history;
    outside_unhandled_transformer.helper_scope_map = outside_unhandled_analyzer.helper_scope_map;
    outside_unhandled_transformer.namespace_member_owners = &outside_unhandled_analyzer.namespace_member_owners;
    outside_unhandled_transformer.namespace_declaration_owners = &outside_unhandled_analyzer.namespace_declaration_owners;
    outside_unhandled_transformer.semantic_edit_enabled = true;
    outside_unhandled_transformer.unresolved_references = &outside_unhandled_analyzer.unresolved_references;
    const outside_unhandled_output = try outside_unhandled_transformer.visitNode(outside_unhandled_root);
    const outside_unhandled_facts = try collectAstFacts(
        allocator,
        &outside_unhandled_parser.ast,
    );
    try std.testing.expect(outside_unhandled_facts.has_lenient_unhandled_runtime_syntax);
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &outside_unhandled_transformer,
        outside_unhandled_output,
    ));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(
        minify,
        &outside_unhandled_parser,
        &outside_unhandled_transformer,
        outside_unhandled_output,
    ));
}

test "#6193 lenient runtime import-equals retains only exact output identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "namespace N { import Assert = require('node:assert/strict'); " ++
        "export function run() { Assert.equal(40 + 2, 42); return 42; } } console.log(N.run());";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.transform();

    try std.testing.expect(runtimeImportEqualsBindingsHaveExactOutputIdentity(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));

    var import_equals_raw: ?usize = null;
    var local_raw: ?usize = null;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
        if (node.tag != .ts_import_equals_declaration) continue;
        import_equals_raw = raw;
        local_raw = @backingInt(node.data.binary.left);
    }
    const import_raw = import_equals_raw orelse return error.MissingImportEquals;
    const local = local_raw orelse return error.MissingImportEqualsLocal;
    const original_local_symbol = transformer.symbol_ids.items[local];
    const local_symbol = original_local_symbol orelse return error.MissingImportEqualsSymbol;
    const original_import = transformer.ast.nodes.items[import_raw];
    const original_parser_node_count = transformer.parser_node_count;

    const output_reachable = try ast_walk.collectReachableNodeIndicesFrom(allocator, transformer.ast, output_root);
    defer allocator.free(output_reachable);
    var output_binding_raw: ?usize = null;
    var alternate_binding_raw: ?usize = null;
    for (output_reachable) |raw| {
        const output_node = transformer.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (output_node.tag != .binding_identifier or raw >= transformer.symbol_ids.items.len) continue;
        if (transformer.symbol_ids.items[raw] == local_symbol and
            output_node.span.start == transformer.ast.getNode(@fromBackingInt(@intCast(local))).span.start and
            output_node.span.end == transformer.ast.getNode(@fromBackingInt(@intCast(local))).span.end)
        {
            output_binding_raw = raw;
        } else if (alternate_binding_raw == null and transformer.symbol_ids.items[raw] != local_symbol) {
            alternate_binding_raw = raw;
        }
    }
    const binding_raw = output_binding_raw orelse return error.MissingOutputImportEqualsBinding;
    const alternate_raw = alternate_binding_raw orelse return error.MissingAlternateOutputBinding;
    const original_output_binding_symbol = transformer.symbol_ids.items[binding_raw];
    const original_alternate_symbol = transformer.symbol_ids.items[alternate_raw];

    transformer.symbol_ids.items[binding_raw] = null;
    try std.testing.expect(!runtimeImportEqualsBindingsHaveExactOutputIdentity(&transformer, output_root));
    transformer.symbol_ids.items[binding_raw] = original_output_binding_symbol;

    transformer.symbol_ids.items[alternate_raw] = local_symbol;
    try std.testing.expect(!runtimeImportEqualsBindingsHaveExactOutputIdentity(&transformer, output_root));
    transformer.symbol_ids.items[alternate_raw] = original_alternate_symbol;

    transformer.symbol_ids.items[alternate_raw] = null;
    try std.testing.expect(!runtimeImportEqualsBindingsHaveExactOutputIdentity(&transformer, output_root));
    transformer.symbol_ids.items[alternate_raw] = original_alternate_symbol;

    const rhs_references = try reference_walk.collectIdentifierReferences(
        allocator,
        transformer.ast,
        original_import.data.binary.right,
    );
    defer allocator.free(rhs_references);
    if (rhs_references.len == 0) return error.MissingImportEqualsRhsReference;
    const rhs_reference = rhs_references[0];
    const rhs_raw = @backingInt(rhs_reference);
    const original_rhs_symbol = transformer.symbol_ids.items[rhs_raw];
    transformer.symbol_ids.items[rhs_raw] = std.math.maxInt(u32);
    try std.testing.expect(!runtimeImportEqualsBindingsHaveExactOutputIdentity(&transformer, output_root));
    transformer.symbol_ids.items[rhs_raw] = original_rhs_symbol;

    var source_alias_reference: ?ast_mod.NodeIndex = null;
    for (transformer.references) |reference| {
        if (@backingInt(reference.symbol_id) == local_symbol and
            @backingInt(reference.node_index) != local)
        {
            source_alias_reference = reference.node_index;
            break;
        }
    }
    const alias_reference = source_alias_reference orelse return error.MissingAliasReference;
    const output_alias_raw = @backingInt(alias_reference);
    const original_output_alias_symbol = transformer.symbol_ids.items[output_alias_raw];
    transformer.symbol_ids.items[output_alias_raw] = null;
    try std.testing.expect(!runtimeImportEqualsBindingsHaveExactOutputIdentity(&transformer, output_root));
    transformer.symbol_ids.items[output_alias_raw] = original_output_alias_symbol;

    transformer.symbol_ids.items[local] = null;
    try std.testing.expect(!runtimeImportEqualsBindingsHaveExactOutputIdentity(&transformer, output_root));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    transformer.symbol_ids.items[local] = original_local_symbol;

    const original_alias_scope = analyzer.symbols.items[local_symbol].scope_id;
    analyzer.symbols.items[local_symbol].scope_id = .none;
    try std.testing.expect(!runtimeImportEqualsBindingsHaveExactOutputIdentity(&transformer, output_root));
    analyzer.symbols.items[local_symbol].scope_id = original_alias_scope;

    transformer.ast.nodes.items[import_raw].data.binary.flags = 1;
    try std.testing.expect(!runtimeImportEqualsBindingsHaveExactOutputIdentity(&transformer, output_root));
    transformer.ast.nodes.items[import_raw] = original_import;

    transformer.parser_node_count = @intCast(import_raw);
    try std.testing.expect(!runtimeImportEqualsBindingsHaveExactOutputIdentity(&transformer, output_root));
    transformer.parser_node_count = original_parser_node_count;

    const mixed_source = "namespace N { import Alias = require('./alias'); } " ++
        "const value = 1; export = value;";
    var mixed_scanner = try Scanner.init(allocator, mixed_source);
    var mixed_parser = Parser.init(allocator, &mixed_scanner);
    mixed_parser.configureFromExtension(".mjs");
    mixed_parser.source_mode = .js_lenient;
    const mixed_root = try mixed_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), mixed_parser.errors.items.len);
    var mixed_analyzer = SemanticAnalyzer.init(allocator, &mixed_parser.ast);
    defer mixed_analyzer.deinit();
    mixed_analyzer.is_module = mixed_parser.is_module;
    mixed_analyzer.is_strict_mode = mixed_parser.is_strict_mode;
    try mixed_analyzer.analyze();
    var mixed_transformer = try Transformer.init(allocator, &mixed_parser.ast, .{});
    defer mixed_transformer.deinit();
    try mixed_transformer.initSymbolIds(mixed_analyzer.symbol_ids.items);
    mixed_transformer.symbols = mixed_analyzer.symbols.items;
    mixed_transformer.references = mixed_analyzer.references.items;
    mixed_transformer.scopes = mixed_analyzer.scopes.items;
    mixed_transformer.scope_maps = mixed_analyzer.scope_maps.items;
    mixed_transformer.scope_owner_map = mixed_analyzer.scope_owner_map;
    mixed_transformer.node_scope_provenance = mixed_analyzer.node_scope_provenance;
    mixed_transformer.source_owned_retirements = mixed_analyzer.source_owned_retirements;
    mixed_transformer.scope_history = mixed_analyzer.scope_history;
    mixed_transformer.helper_scope_map = mixed_analyzer.helper_scope_map;
    mixed_transformer.namespace_member_owners = &mixed_analyzer.namespace_member_owners;
    mixed_transformer.namespace_declaration_owners = &mixed_analyzer.namespace_declaration_owners;
    mixed_transformer.semantic_edit_enabled = true;
    mixed_transformer.unresolved_references = &mixed_analyzer.unresolved_references;
    const mixed_output = try mixed_transformer.visitNode(mixed_root);
    try std.testing.expect(!runtimeImportEqualsBindingsHaveExactOutputIdentity(&mixed_transformer, mixed_output));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &mixed_parser, &mixed_transformer, mixed_output));
}

test "#6193 duplicate ambient import-equals locals keep analyzer fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "declare namespace Types { import Shape = require('./shape'); " ++
        "import \\u0053hape = require('./other-shape'); export const value: Shape; } console.log(75);";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.visitNode(source_root);

    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(
        minify,
        &parser,
        &transformer,
        output_root,
    ));
}

test "#6193 inline type-only import specifiers require exact output erasure proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "declare module 'ambient' { import { type Shape } from './shape'; export const value: Shape; } " ++
        "console.log(({ Shape: 42 }).Shape);";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.visitNode(source_root);

    var import_raw: ?usize = null;
    var specifier_raw: ?usize = null;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
        if (node.tag != .import_declaration) continue;
        const import_decl = module_parser.readImportDeclExtras(transformer.ast, node.data.extra);
        if (import_decl.specs_len != 1) return error.UnexpectedInlineTypeImportSpecifierCount;
        const specifier: ast_mod.NodeIndex = @fromBackingInt(
            @intCast(transformer.ast.extra_data.items[import_decl.specs_start]),
        );
        const spec_node = transformer.ast.getNode(specifier);
        if (spec_node.tag != .import_specifier) return error.UnexpectedInlineTypeImportSpecifier;
        import_raw = raw;
        specifier_raw = @backingInt(specifier);
        break;
    }
    const import_index = import_raw orelse return error.MissingInlineTypeImportDeclaration;
    const specifier_index = specifier_raw orelse return error.MissingInlineTypeImportSpecifier;
    try std.testing.expect(erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));

    const original_specifier = transformer.ast.nodes.items[specifier_index];
    transformer.ast.nodes.items[specifier_index].data.binary.flags = 0;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    // The enclosing ambient string module independently proves complete erasure.
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    transformer.ast.nodes.items[specifier_index] = original_specifier;

    transformer.ast.nodes.items[specifier_index].data.binary.flags = module_parser.SPEC_FLAG_TYPE_ONLY | 2;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[specifier_index] = original_specifier;

    const output_reachable = try ast_walk.collectReachableNodeIndicesFrom(allocator, transformer.ast, output_root);
    defer allocator.free(output_reachable);
    var same_name_node: ?usize = null;
    for (output_reachable) |raw| {
        const node = transformer.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (node.span.end > node.span.start and std.mem.eql(u8, transformer.ast.getText(node.span), "Shape")) {
            same_name_node = raw;
            break;
        }
    }
    const same_name_index = same_name_node orelse return error.MissingOutputShapeProperty;
    const same_name_span = transformer.ast.nodes.items[same_name_index].span;
    var output_literal: ?usize = null;
    for (output_reachable) |raw| {
        const node = transformer.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (node.tag == .numeric_literal and std.mem.eql(u8, transformer.ast.getText(node.span), "42")) {
            output_literal = raw;
            break;
        }
    }
    const output_literal_index = output_literal orelse return error.MissingOutputNumericLiteral;
    const original_output_literal = transformer.ast.nodes.items[output_literal_index];
    transformer.ast.nodes.items[output_literal_index].tag = .identifier_reference;
    transformer.ast.nodes.items[output_literal_index].span = same_name_span;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[output_literal_index] = original_output_literal;

    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(
        &transformer,
        @fromBackingInt(@intCast(import_index)),
    ));
}

test "#6193 attributed ambient type imports require exact subtree erasure proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "declare namespace Types { import type { Shape } from './shape' " ++
        "with { 'resolution-mode': 'import' }; export const value: Shape; } console.log(64);";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.visitNode(source_root);

    var import_raw: ?usize = null;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
        if (node.tag == .import_declaration) {
            import_raw = raw;
            break;
        }
    }
    const import_index = import_raw orelse return error.MissingAttributedAmbientTypeImport;
    const import_node = transformer.ast.nodes.items[import_index];
    const import_extra = import_node.data.extra;
    const import_decl = module_parser.readImportDeclExtras(transformer.ast, import_extra);
    const specifier_idx: ast_mod.NodeIndex = @fromBackingInt(
        @intCast(transformer.ast.extra_data.items[import_decl.specs_start]),
    );
    const local_idx = transformer.ast.getNode(specifier_idx).data.binary.right;
    const local_raw = @backingInt(local_idx);
    try std.testing.expect(import_decl.is_type_only);
    try std.testing.expect(import_decl.attrs_len > 0);
    try std.testing.expect(erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(
        &transformer,
        @fromBackingInt(@intCast(import_index)),
    ));
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, .none));

    const original_import = transformer.ast.nodes.items[import_index];
    transformer.ast.nodes.items[import_index].data.extra = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[import_index] = original_import;
    transformer.ast.nodes.items[import_index].span.end = @intCast(transformer.ast.source.len + 1);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[import_index] = original_import;

    const attrs_start_slot = @as(usize, import_extra) + 4;
    const attrs_len_slot = attrs_start_slot + 1;
    const original_attrs_start = transformer.ast.extra_data.items[attrs_start_slot];
    const original_attrs_len = transformer.ast.extra_data.items[attrs_len_slot];
    transformer.ast.extra_data.items[attrs_len_slot] = 0;
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[attrs_len_slot] = original_attrs_len;
    transformer.ast.extra_data.items[attrs_start_slot] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[attrs_start_slot] = original_attrs_start;
    transformer.ast.extra_data.items[attrs_len_slot] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[attrs_len_slot] = original_attrs_len;
    const attribute_raw_slot = @as(usize, original_attrs_start);
    const original_attribute_raw = transformer.ast.extra_data.items[attribute_raw_slot];
    transformer.ast.extra_data.items[attribute_raw_slot] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[attribute_raw_slot] = original_attribute_raw;
    const attribute_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(original_attribute_raw));
    const original_attribute = transformer.ast.nodes.items[@backingInt(attribute_idx)];
    transformer.ast.nodes.items[@backingInt(attribute_idx)].data.binary.flags = 1;
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(attribute_idx)] = original_attribute;
    transformer.ast.nodes.items[@backingInt(attribute_idx)].span.end = @intCast(transformer.ast.source.len + 1);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(attribute_idx)] = original_attribute;
    const attribute_key_idx = original_attribute.data.binary.left;
    const original_attribute_key = transformer.ast.nodes.items[@backingInt(attribute_key_idx)];
    transformer.ast.nodes.items[@backingInt(attribute_key_idx)].tag = .identifier_reference;
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(attribute_key_idx)] = original_attribute_key;

    const phase_slot = @as(usize, import_extra) + 3;
    const original_phase = transformer.ast.extra_data.items[phase_slot];
    transformer.ast.extra_data.items[phase_slot] = @backingInt(module_parser.ImportPhase.defer_);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[phase_slot] = original_phase;

    const source_slot = @as(usize, import_extra) + 2;
    const original_source = transformer.ast.extra_data.items[source_slot];
    transformer.ast.extra_data.items[source_slot] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[source_slot] = original_source;
    const source_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(original_source));
    const original_source_node = transformer.ast.nodes.items[@backingInt(source_idx)];
    transformer.ast.nodes.items[@backingInt(source_idx)].span.end = @intCast(transformer.ast.source.len + 1);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(source_idx)] = original_source_node;

    const specs_start_slot = @as(usize, import_extra);
    const original_specs_start = transformer.ast.extra_data.items[specs_start_slot];
    transformer.ast.extra_data.items[specs_start_slot] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[specs_start_slot] = original_specs_start;
    const original_specifier_raw = transformer.ast.extra_data.items[original_specs_start];
    transformer.ast.extra_data.items[original_specs_start] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[original_specs_start] = original_specifier_raw;

    const original_specifier = transformer.ast.nodes.items[@backingInt(specifier_idx)];
    transformer.ast.nodes.items[@backingInt(specifier_idx)].span.end = @intCast(transformer.ast.source.len + 1);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(specifier_idx)] = original_specifier;
    const original_local = transformer.ast.nodes.items[local_raw];
    transformer.ast.nodes.items[local_raw].span.end = @intCast(transformer.ast.source.len + 1);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[local_raw] = original_local;
    transformer.ast.nodes.items[@backingInt(specifier_idx)].data.binary.flags = module_parser.SPEC_FLAG_TYPE_ONLY | 2;
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(specifier_idx)] = original_specifier;

    const original_local_symbol = transformer.symbol_ids.items[local_raw];
    transformer.symbol_ids.items[local_raw] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.symbol_ids.items[local_raw] = original_local_symbol;

    const output_reachable = try ast_walk.collectReachableNodeIndicesFrom(allocator, transformer.ast, output_root);
    defer allocator.free(output_reachable);
    var output_number: ?usize = null;
    for (output_reachable) |raw| {
        const node = transformer.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (node.tag == .numeric_literal and std.mem.eql(u8, transformer.ast.getText(node.span), "64")) {
            output_number = raw;
            break;
        }
    }
    const output_number_index = output_number orelse return error.MissingAttributedAmbientOutputNumber;
    const original_output_number = transformer.ast.nodes.items[output_number_index];
    transformer.ast.nodes.items[output_number_index].tag = .binding_identifier;
    transformer.ast.nodes.items[output_number_index].span = transformer.ast.getNode(local_idx).span;
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[output_number_index] = original_output_number;
    transformer.ast.nodes.items[output_number_index].tag = .identifier_reference;
    transformer.ast.nodes.items[output_number_index].span = transformer.ast.getNode(local_idx).span;
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[output_number_index] = original_output_number;
}

test "#6193 lenient inline-only attributed imports require exact output erasure proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "namespace Types { import { type Shape } from './shape' " ++
        "with { 'resolution-mode': 'import' }; export const value: Shape = { answer: 64 }; } " ++
        "console.log(Types.value.answer);";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);
    const facts = try collectAstFacts(allocator, &parser.ast);
    try std.testing.expect(!facts.has_declaration_level_type_import);
    try std.testing.expect(facts.has_inline_type_import_specifier);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.enable_exact_declaration_anchors = true;
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.visitNode(source_root);

    var import_raw: ?usize = null;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
        if (node.tag == .import_declaration) {
            import_raw = raw;
            break;
        }
    }
    const import_index = import_raw orelse return error.MissingLenientInlineTypeImport;
    const import_node = transformer.ast.nodes.items[import_index];
    const import_extra = import_node.data.extra;
    const import_decl = module_parser.readImportDeclExtras(transformer.ast, import_extra);
    try std.testing.expect(!import_decl.is_type_only);
    try std.testing.expect(importDeclarationHasOnlyInlineTypeSpecifiers(transformer.ast, import_decl));
    try std.testing.expect(import_decl.attrs_len > 0);
    try std.testing.expect(erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(
        &transformer,
        source_root,
    ));
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, .none));

    const attrs_start_slot = @as(usize, import_extra) + 4;
    const attrs_len_slot = attrs_start_slot + 1;
    const original_attrs_start = transformer.ast.extra_data.items[attrs_start_slot];
    const original_attrs_len = transformer.ast.extra_data.items[attrs_len_slot];
    transformer.ast.extra_data.items[attrs_len_slot] = 0;
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[attrs_len_slot] = original_attrs_len;
    transformer.ast.extra_data.items[attrs_start_slot] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[attrs_start_slot] = original_attrs_start;
    transformer.ast.extra_data.items[attrs_len_slot] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[attrs_len_slot] = original_attrs_len;

    const attribute_raw_slot = @as(usize, original_attrs_start);
    const original_attribute_raw = transformer.ast.extra_data.items[attribute_raw_slot];
    transformer.ast.extra_data.items[attribute_raw_slot] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[attribute_raw_slot] = original_attribute_raw;
    const attribute_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(original_attribute_raw));
    const original_attribute = transformer.ast.nodes.items[@backingInt(attribute_idx)];
    transformer.ast.nodes.items[@backingInt(attribute_idx)].data.binary.flags = 1;
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(attribute_idx)] = original_attribute;
    transformer.ast.nodes.items[@backingInt(attribute_idx)].span.end = @intCast(transformer.ast.source.len + 1);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(attribute_idx)] = original_attribute;
    const attribute_key_idx = original_attribute.data.binary.left;
    const original_attribute_key = transformer.ast.nodes.items[@backingInt(attribute_key_idx)];
    transformer.ast.nodes.items[@backingInt(attribute_key_idx)].tag = .identifier_reference;
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(attribute_key_idx)] = original_attribute_key;

    const phase_slot = @as(usize, import_extra) + 3;
    const original_phase = transformer.ast.extra_data.items[phase_slot];
    transformer.ast.extra_data.items[phase_slot] = @backingInt(module_parser.ImportPhase.defer_);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[phase_slot] = original_phase;
    const source_slot = @as(usize, import_extra) + 2;
    const original_source = transformer.ast.extra_data.items[source_slot];
    transformer.ast.extra_data.items[source_slot] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[source_slot] = original_source;
    const source_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(original_source));
    const original_source_node = transformer.ast.nodes.items[@backingInt(source_idx)];
    transformer.ast.nodes.items[@backingInt(source_idx)].span.end = @intCast(transformer.ast.source.len + 1);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(source_idx)] = original_source_node;

    const specs_start_slot = @as(usize, import_extra);
    const original_specs_start = transformer.ast.extra_data.items[specs_start_slot];
    transformer.ast.extra_data.items[specs_start_slot] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[specs_start_slot] = original_specs_start;
    const original_specifier_raw = transformer.ast.extra_data.items[original_specs_start];
    transformer.ast.extra_data.items[original_specs_start] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[original_specs_start] = original_specifier_raw;
    const specifier_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(original_specifier_raw));
    const original_specifier = transformer.ast.nodes.items[@backingInt(specifier_idx)];
    const local_idx = original_specifier.data.binary.right;
    const local_raw = @backingInt(local_idx);
    transformer.ast.nodes.items[@backingInt(specifier_idx)].span.end = @intCast(transformer.ast.source.len + 1);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(specifier_idx)] = original_specifier;
    const original_local = transformer.ast.nodes.items[local_raw];
    transformer.ast.nodes.items[local_raw].span.end = @intCast(transformer.ast.source.len + 1);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[local_raw] = original_local;
    transformer.ast.nodes.items[@backingInt(specifier_idx)].data.binary.flags = module_parser.SPEC_FLAG_TYPE_ONLY | 2;
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(specifier_idx)] = original_specifier;
    const original_local_symbol = transformer.symbol_ids.items[local_raw];
    transformer.symbol_ids.items[local_raw] = std.math.maxInt(u32);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.symbol_ids.items[local_raw] = original_local_symbol;

    const output_reachable = try ast_walk.collectReachableNodeIndicesFrom(allocator, transformer.ast, output_root);
    defer allocator.free(output_reachable);
    var output_number: ?usize = null;
    for (output_reachable) |raw| {
        const node = transformer.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (node.tag == .numeric_literal and std.mem.eql(u8, transformer.ast.getText(node.span), "64")) {
            output_number = raw;
            break;
        }
    }
    const output_number_index = output_number orelse return error.MissingLenientInlineTypeOutputNumber;
    const original_output_number = transformer.ast.nodes.items[output_number_index];
    transformer.ast.nodes.items[output_number_index].tag = .binding_identifier;
    transformer.ast.nodes.items[output_number_index].span = transformer.ast.getNode(local_idx).span;
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[output_number_index] = original_output_number;
    transformer.ast.nodes.items[output_number_index].tag = .identifier_reference;
    transformer.ast.nodes.items[output_number_index].span = transformer.ast.getNode(local_idx).span;
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[output_number_index] = original_output_number;
}

test "#6193 erased ambient import reads need exact unresolved source identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "declare namespace Types { import type { Shape } from './shape'; " ++
        "export const value: Shape; } console.log(typeof Shape);";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);
    try std.testing.expect(needsLenientAmbientImportExternalNodeProof(minify, &parser));

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.collect_unresolved_reference_nodes = needsLenientAmbientImportExternalNodeProof(minify, &parser);
    try analyzer.analyze();
    try std.testing.expect(analyzer.unresolved_references.contains("Shape"));

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    transformer.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
    const output_root = try transformer.visitNode(source_root);

    try std.testing.expect(erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    const output_references = try reference_walk.collectIdentifierReferences(allocator, transformer.ast, output_root);
    defer allocator.free(output_references);
    var shape_reference: ?ast_mod.NodeIndex = null;
    for (output_references) |reference| {
        if (transformer.ast.getNode(reference).tag == .identifier_reference and
            Scanner.identifierNamesEqual(transformer.ast.getText(transformer.ast.getNode(reference).span), "Shape"))
        {
            shape_reference = reference;
            break;
        }
    }
    const shape_reference_index = shape_reference orelse return error.MissingUnresolvedShapeRead;
    const shape_raw = @backingInt(shape_reference_index);
    try std.testing.expect(shape_raw < transformer.parser_node_count);
    try std.testing.expect(transformer.unresolved_reference_nodes.?.contains(shape_raw));

    _ = analyzer.unresolved_reference_nodes.remove(shape_raw);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try analyzer.unresolved_reference_nodes.put(allocator, shape_raw, {});

    try std.testing.expect(analyzer.unresolved_references.remove("Shape"));
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    const restored_shape_name = try allocator.dupe(u8, "Shape");
    try analyzer.unresolved_references.put(allocator, restored_shape_name, {});

    const original_reference_node = transformer.ast.nodes.items[shape_raw];
    transformer.ast.nodes.items[shape_raw].tag = .assignment_target_identifier;
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[shape_raw] = original_reference_node;

    try transformer.reference_origin_map.put(allocator, shape_raw, shape_raw + 1);
    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    _ = transformer.reference_origin_map.remove(shape_raw);
    try std.testing.expect(erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
}

test "#6193 erased ambient import-equals reads need exact unresolved source identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "declare namespace Types { import Shape = require('./shape'); " ++
        "export const value: Shape; } console.log(typeof Shape);";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);
    try std.testing.expect(needsLenientAmbientImportExternalNodeProof(minify, &parser));

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.collect_unresolved_reference_nodes = needsLenientAmbientImportExternalNodeProof(minify, &parser);
    try analyzer.analyze();
    try std.testing.expect(analyzer.unresolved_references.contains("Shape"));

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    transformer.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
    const output_root = try transformer.visitNode(source_root);

    try std.testing.expect(erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    const output_references = try reference_walk.collectIdentifierReferences(allocator, transformer.ast, output_root);
    defer allocator.free(output_references);
    var shape_reference: ?ast_mod.NodeIndex = null;
    for (output_references) |reference| {
        if (transformer.ast.getNode(reference).tag == .identifier_reference and
            Scanner.identifierNamesEqual(transformer.ast.getText(transformer.ast.getNode(reference).span), "Shape"))
        {
            shape_reference = reference;
            break;
        }
    }
    const shape_reference_index = shape_reference orelse return error.MissingImportEqualsShapeRead;
    const shape_raw = @backingInt(shape_reference_index);
    try std.testing.expect(shape_raw < transformer.parser_node_count);
    try std.testing.expect(transformer.unresolved_reference_nodes.?.contains(shape_raw));

    _ = analyzer.unresolved_reference_nodes.remove(shape_raw);
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(&transformer, output_root));
    try analyzer.unresolved_reference_nodes.put(allocator, shape_raw, {});

    try std.testing.expect(analyzer.unresolved_references.remove("Shape"));
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(&transformer, output_root));
    const restored_shape_name = try allocator.dupe(u8, "Shape");
    try analyzer.unresolved_references.put(allocator, restored_shape_name, {});

    const original_reference_node = transformer.ast.nodes.items[shape_raw];
    transformer.ast.nodes.items[shape_raw].tag = .assignment_target_identifier;
    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[shape_raw] = original_reference_node;
}

test "#6193 erased ambient import-equals export locals stay on reanalysis" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "import type { Marker } from './marker'; " ++
        "declare namespace Types { import Shape = require('./shape'); export const value: Shape; } " ++
        "export { Shape };";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    parser.is_module = true;
    scanner.is_module = true;
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.enable_exact_declaration_anchors = true;
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.collect_unresolved_reference_nodes = needsLenientAmbientImportExternalNodeProof(minify, &parser);
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    transformer.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
    const output_root = try transformer.visitNode(source_root);

    try std.testing.expect(!erasedAmbientNamedNamespaceImportEqualsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
}

test "#6193 erased ambient import export locals stay on reanalysis" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "import type { Marker } from './marker'; " ++
        "declare namespace Types { import type { Shape } from './shape'; export const value: Shape; } " ++
        "export { Shape };";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    parser.is_module = true;
    scanner.is_module = true;
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.enable_exact_declaration_anchors = true;
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.collect_unresolved_reference_nodes = needsLenientAmbientImportExternalNodeProof(minify, &parser);
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    transformer.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
    const output_root = try transformer.visitNode(source_root);

    try std.testing.expect(!erasedLenientJsImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
}

test "#6193 ambient namespace value imports require exact subtree erasure proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "const global = 1; declare namespace Types { import { Shape, Color } from './shape' with { type: 'json' }; " ++
        "export const value: Shape & Color; } console.log(({ Shape: 42 }).Shape);";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.visitNode(source_root);

    var import_raw: ?usize = null;
    var namespace_raw: ?usize = null;
    var namespace_name_raw: ?usize = null;
    var global_name_raw: ?usize = null;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
        if (node.tag == .import_declaration) import_raw = raw;
        if (node.tag == .binding_identifier and std.mem.eql(u8, transformer.ast.getText(node.span), "global")) {
            global_name_raw = raw;
        }
        if (node.tag != .ts_module_declaration or node.data.binary.flags != 1) continue;
        const name_idx = node.data.binary.left;
        if (name_idx.isNone() or @backingInt(name_idx) >= transformer.parser_node_count) continue;
        if (!std.mem.eql(u8, transformer.ast.getText(transformer.ast.getNode(name_idx).span), "Types")) continue;
        namespace_raw = raw;
        namespace_name_raw = @backingInt(name_idx);
    }
    const import_index = import_raw orelse return error.MissingAmbientValueImport;
    const namespace_index = namespace_raw orelse return error.MissingAmbientNamespace;
    const namespace_name_index = namespace_name_raw orelse return error.MissingAmbientNamespaceName;
    const global_name_index = global_name_raw orelse return error.MissingGlobalName;
    const original_import = transformer.ast.nodes.items[import_index];
    try std.testing.expect(erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(
        &transformer,
        @fromBackingInt(@intCast(namespace_name_index)),
    ));

    transformer.ast.nodes.items[import_index].span.end = @intCast(transformer.ast.source.len + 1);
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[import_index] = original_import;

    const original_namespace = transformer.ast.nodes.items[namespace_index];
    transformer.ast.nodes.items[namespace_index].data.binary.flags = 0;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    transformer.ast.nodes.items[namespace_index] = original_namespace;

    transformer.ast.nodes.items[namespace_index].span.end = @intCast(transformer.ast.source.len + 1);
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[namespace_index] = original_namespace;

    transformer.ast.nodes.items[namespace_index].data.binary.right = .none;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[namespace_index] = original_namespace;

    const namespace_body_index = @backingInt(original_namespace.data.binary.right);
    const original_namespace_body = transformer.ast.nodes.items[namespace_body_index];
    try std.testing.expect(
        original_namespace_body.tag == .block_statement or original_namespace_body.tag == .ts_module_block,
    );
    transformer.ast.nodes.items[namespace_body_index].data.list.len = 0;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[namespace_body_index] = original_namespace_body;

    transformer.ast.nodes.items[namespace_body_index].tag = .program;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[namespace_body_index] = original_namespace_body;

    const original_name = transformer.ast.nodes.items[namespace_name_index];
    transformer.ast.nodes.items[namespace_name_index].tag = .string_literal;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[namespace_name_index] = original_name;

    transformer.ast.nodes.items[namespace_name_index].span.end = @intCast(transformer.ast.source.len + 1);
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[namespace_name_index] = original_name;

    transformer.ast.nodes.items[namespace_name_index].span = transformer.ast.nodes.items[global_name_index].span;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[namespace_name_index] = original_name;

    const original_namespace_symbol = transformer.symbol_ids.items[namespace_name_index];
    transformer.symbol_ids.items[namespace_name_index] = 0;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.symbol_ids.items[namespace_name_index] = original_namespace_symbol;

    const original_symbols = transformer.symbols;
    const Symbol = @import("semantic/symbol.zig").Symbol;
    var hostile_symbols = [_]Symbol{.{
        .name = original_name.span,
        .scope_id = .none,
        .kind = .variable_const,
        .declaration_span = original_namespace.span,
    }};
    transformer.symbols = &hostile_symbols;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.symbols = original_symbols;

    const import_decl = module_parser.readImportDeclExtras(
        transformer.ast,
        transformer.ast.nodes.items[import_index].data.extra,
    );
    const import_extra = transformer.ast.nodes.items[import_index].data.extra;
    const attrs_start_slot = @as(usize, import_extra) + 4;
    const attrs_len_slot = attrs_start_slot + 1;
    const original_attrs_start = transformer.ast.extra_data.items[attrs_start_slot];
    const original_attrs_len = transformer.ast.extra_data.items[attrs_len_slot];
    try std.testing.expect(original_attrs_len > 0);
    transformer.ast.extra_data.items[attrs_start_slot] = @intCast(transformer.ast.extra_data.items.len);
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[attrs_start_slot] = original_attrs_start;

    transformer.ast.extra_data.items[attrs_len_slot] = std.math.maxInt(u32);
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.extra_data.items[attrs_len_slot] = original_attrs_len;

    try std.testing.expectEqual(@as(u32, 2), import_decl.specs_len);
    const first_spec_index: ast_mod.NodeIndex = @fromBackingInt(
        @intCast(transformer.ast.extra_data.items[import_decl.specs_start]),
    );
    const second_spec_index: ast_mod.NodeIndex = @fromBackingInt(
        @intCast(transformer.ast.extra_data.items[import_decl.specs_start + 1]),
    );
    const first_spec = transformer.ast.getNode(first_spec_index);
    const original_second_spec = transformer.ast.getNode(second_spec_index);
    transformer.ast.nodes.items[@backingInt(second_spec_index)].data.binary.right = first_spec.data.binary.right;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(second_spec_index)] = original_second_spec;

    const output_reachable = try ast_walk.collectReachableNodeIndicesFrom(allocator, transformer.ast, output_root);
    defer allocator.free(output_reachable);
    var same_name_span = transformer.ast.nodes.items[0].span;
    var found_same_name = false;
    var output_number: ?usize = null;
    for (output_reachable) |raw| {
        const output_node = transformer.ast.getNode(@fromBackingInt(@intCast(raw)));
        const text = transformer.ast.getText(output_node.span);
        if (output_node.span.end > output_node.span.start and std.mem.eql(u8, text, "Shape")) {
            same_name_span = output_node.span;
            found_same_name = true;
        }
        if (output_node.tag == .numeric_literal and std.mem.eql(u8, text, "42")) output_number = raw;
    }
    if (!found_same_name) return error.MissingOutputShapeName;
    const number_index = output_number orelse return error.MissingOutputNumber;
    const original_output_number = transformer.ast.nodes.items[number_index];
    transformer.ast.nodes.items[number_index].tag = .identifier_reference;
    transformer.ast.nodes.items[number_index].span = same_name_span;
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[number_index] = original_output_number;

    transformer.ast.nodes.items[number_index].tag = .identifier_reference;
    transformer.ast.nodes.items[number_index].span = .{
        .start = @intCast(transformer.ast.source.len),
        .end = @intCast(transformer.ast.source.len + 1),
    };
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[number_index] = original_output_number;

    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(
        &transformer,
        @fromBackingInt(@intCast(import_index)),
    ));
}

test "#6193 ambient const enum external references require source proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "declare const enum Ambient { Value = 42 } const enum Local { Value = 5 } " ++
        "const live = 1; console.log(typeof Ambient, Local.Value, live);";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);
    try std.testing.expect(needsAmbientConstEnumExternalNodeProof(minify, &parser));
    try std.testing.expect(!needsAmbientConstEnumExternalNodeProof(.{}, &parser));

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.collect_unresolved_reference_nodes = true;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);
    try std.testing.expect(analyzer.unresolved_references.contains("Ambient"));

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    const output_root = try transformer.visitNode(source_root);

    try std.testing.expect(constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));

    var enum_raw: ?usize = null;
    var enum_name_raw: ?usize = null;
    var local_enum_name_raw: ?usize = null;
    var ambient_reference_raw: ?usize = null;
    var unrelated_unresolved_raw: ?usize = null;
    var live_symbol_id: ?u32 = null;
    for (parser.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
        if (node.tag == .ts_enum_declaration) {
            const extra = node.data.extra;
            const name_raw: usize = @intCast(transformer.ast.extra_data.items[extra]);
            const name_node = transformer.ast.getNode(@fromBackingInt(@intCast(name_raw)));
            const name = transformer.ast.getText(name_node.span);
            if (std.mem.eql(u8, name, "Ambient")) {
                enum_raw = raw;
                enum_name_raw = name_raw;
            } else if (std.mem.eql(u8, name, "Local")) {
                local_enum_name_raw = name_raw;
            }
        } else if (node.tag == .identifier_reference and
            std.mem.eql(u8, transformer.ast.getText(node.span), "Ambient"))
        {
            ambient_reference_raw = raw;
        } else if (node.tag == .identifier_reference and
            std.mem.eql(u8, transformer.ast.getText(node.span), "console"))
        {
            unrelated_unresolved_raw = raw;
        } else if (node.tag == .binding_identifier and
            std.mem.eql(u8, transformer.ast.getText(node.span), "live"))
        {
            live_symbol_id = transformer.symbol_ids.items[raw];
        }
    }
    const source_enum_raw = enum_raw orelse return error.MissingAmbientConstEnum;
    const name_raw = enum_name_raw orelse return error.MissingAmbientConstEnumName;
    const local_name_raw = local_enum_name_raw orelse return error.MissingLocalConstEnumName;
    const external_reference_raw = ambient_reference_raw orelse return error.MissingAmbientEnumReference;
    const unrelated_reference_raw = unrelated_unresolved_raw orelse return error.MissingUnrelatedExternalReference;
    const local_symbol_id = live_symbol_id orelse return error.MissingLiveSymbolId;
    const local_enum_symbol_id = transformer.symbol_ids.items[local_name_raw] orelse return error.MissingLocalConstEnumSymbolId;
    const local_enum_name_span = transformer.ast.getNode(@fromBackingInt(@intCast(local_name_raw))).span;
    const enum_extra = transformer.ast.nodes.items[source_enum_raw].data.extra;
    const original_enum = transformer.ast.nodes.items[source_enum_raw];
    const original_enum_name = transformer.ast.nodes.items[name_raw];
    const original_enum_name_id = transformer.symbol_ids.items[name_raw];
    const original_reference = transformer.ast.nodes.items[external_reference_raw];
    const original_reference_id = transformer.symbol_ids.items[external_reference_raw];
    const original_flags = transformer.ast.extra_data.items[enum_extra + 3];

    // 1. Missing output root.
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, .none));
    // 2. A root at the erased source declaration cannot prove output safety.
    const source_enum_root: ast_mod.NodeIndex = @fromBackingInt(@intCast(source_enum_raw));
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, source_enum_root));

    // 3. Missing source-node boundary.
    const original_source_count = transformer.parser_node_count;
    transformer.parser_node_count = 0;
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.parser_node_count = original_source_count;

    // 4. Truncated source boundary hides the const enum.
    transformer.parser_node_count = @intCast(source_enum_raw);
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.parser_node_count = original_source_count;

    // 5. A shortened identity vector cannot establish the source partition.
    const original_symbol_ids = try allocator.dupe(?u32, transformer.symbol_ids.items);
    defer allocator.free(original_symbol_ids);
    transformer.symbol_ids.shrinkRetainingCapacity(0);
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.symbol_ids.clearRetainingCapacity();
    try transformer.symbol_ids.appendSlice(allocator, original_symbol_ids);

    // 6. Malformed enum-extra offset.
    transformer.ast.nodes.items[source_enum_raw].data.extra = @intCast(transformer.ast.extra_data.items.len);
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.ast.nodes.items[source_enum_raw] = original_enum;

    // 7. The source enum name must remain a binding node.
    transformer.ast.nodes.items[name_raw].tag = .string_literal;
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.ast.nodes.items[name_raw] = original_enum_name;

    // 8. The name span must remain inside its declaration.
    transformer.ast.nodes.items[source_enum_raw].span.end = original_enum_name.span.start;
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.ast.nodes.items[source_enum_raw] = original_enum;

    // 9. A const enum without the ambient flag must carry a real source SymbolId.
    transformer.ast.extra_data.items[enum_extra + 3] = 1;
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.ast.extra_data.items[enum_extra + 3] = original_flags;

    // 10. The unresolved-name set alone cannot prove a reference when detached.
    transformer.unresolved_references = null;
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.unresolved_references = &analyzer.unresolved_references;

    // 11. An empty unresolved set cannot authorize the surviving external name.
    var empty_unresolved: std.StringHashMapUnmanaged(void) = .empty;
    transformer.unresolved_references = &empty_unresolved;
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.unresolved_references = &analyzer.unresolved_references;

    // 12. The exact node proof is required, even when the decoded name is reserved.
    transformer.unresolved_reference_nodes = null;
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;

    // 13. A different unresolved source node cannot authorize this reference.
    var unrelated_unresolved: std.AutoHashMapUnmanaged(u32, void) = .empty;
    try unrelated_unresolved.put(allocator, @intCast(unrelated_reference_raw), {});
    transformer.unresolved_reference_nodes = &unrelated_unresolved;
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;

    // 14. A surviving same-name binding identity must not be treated as external.
    transformer.symbol_ids.items[external_reference_raw] = local_symbol_id;
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.symbol_ids.items[external_reference_raw] = original_reference_id;

    // 15. A bound reference to another const enum must not escape identity checks.
    transformer.symbol_ids.items[external_reference_raw] = local_enum_symbol_id;
    transformer.ast.nodes.items[external_reference_raw].span = local_enum_name_span;
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.symbol_ids.items[external_reference_raw] = original_reference_id;
    transformer.ast.nodes.items[external_reference_raw] = original_reference;

    // 16. A binding-shaped output node is not an unresolved source reference.
    transformer.ast.nodes.items[external_reference_raw].tag = .binding_identifier;
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.ast.nodes.items[external_reference_raw] = original_reference;

    // 17. A wrong node-to-enum identity cannot inherit the ambient exception.
    transformer.symbol_ids.items[name_raw] = local_enum_symbol_id;
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.symbol_ids.items[name_raw] = original_enum_name_id;

    // 18. An unproven non-ambient const enum cannot inherit the external exception.
    const OriginalSymbol = @import("semantic/symbol.zig").Symbol;
    const original_symbols = transformer.symbols;
    const fake_symbols = try allocator.alloc(OriginalSymbol, original_symbols.len + 1);
    defer allocator.free(fake_symbols);
    @memcpy(fake_symbols[0..original_symbols.len], original_symbols);
    const fake_symbol_id: u32 = @intCast(original_symbols.len);
    fake_symbols[fake_symbol_id] = original_symbols[local_symbol_id];
    fake_symbols[fake_symbol_id].name = original_enum_name.span;
    transformer.symbols = fake_symbols;
    transformer.symbol_ids.items[name_raw] = fake_symbol_id;
    transformer.ast.extra_data.items[enum_extra + 3] = 1;
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.ast.extra_data.items[enum_extra + 3] = original_flags;
    transformer.symbol_ids.items[name_raw] = original_enum_name_id;
    transformer.symbols = original_symbols;

    // 19. A node at the end of the source partition is not source evidence.
    transformer.parser_node_count = @intCast(external_reference_raw);
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.parser_node_count = original_source_count;

    // 20. Invalid source bounds fail closed.
    transformer.parser_node_count = @intCast(transformer.ast.nodes.items.len + 1);
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    transformer.parser_node_count = original_source_count;
}

test "#6193 erased nested const enum may lack source identity when its output name is absent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "function read() { const enum Status { Ready = 42 } return Status.Ready; } " ++
        "console.log(read());";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;

    var enum_binding: ?usize = null;
    for (parser.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
        if (node.tag != .binding_identifier or
            !std.mem.eql(u8, parser.ast.getText(node.span), "Status")) continue;
        enum_binding = raw;
        break;
    }
    const enum_binding_raw = enum_binding orelse return error.MissingNestedConstEnumBinding;
    const source_id = transformer.symbol_ids.items[enum_binding_raw] orelse return error.MissingInitialNestedEnumIdentity;
    const output_root = try transformer.visitNode(source_root);
    try std.testing.expect(constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));

    // Initial analysis now supplies this identity. Preserve the erased-input
    // proof's older missing-ID boundary without depending on that binder bug.
    transformer.symbol_ids.items[enum_binding_raw] = null;
    try std.testing.expect(constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    transformer.symbol_ids.items[enum_binding_raw] = source_id;
}

test "#4819 detached erased local const enum reads fail closed without exact origin proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "function read(){const enum Status{Ready=42}return typeof Status}console.log(read());";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);
    try std.testing.expect(needsLocalConstEnumExternalNodeProof(minify, &parser));

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    const source_scope_count = analyzer.scopes.items.len;

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.detach_erased_const_enum_external_reads = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;

    // This independent raw-slot diagnostic fixture intentionally preserves the
    // old binding witness. Production driver-owned retirement is exercised by
    // the standalone/Graph const-enum regressions, not this legacy oracle.
    const output_root = try transformer.visitNode(source_root);
    transformer.ast.transformed_root = output_root;
    const edited = (try transformer.finishSemanticEdit()) orelse return error.MissingSemanticEdit;
    analyzer.applyEdit(edited);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;

    try std.testing.expectEqual(@as(usize, 1), transformer.erased_const_enum_external_reference_origins.count());
    try std.testing.expect(constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));

    const report_exact = struct {
        fn run(
            allocator_: std.mem.Allocator,
            t: *const Transformer,
            analyzer_: *const SemanticAnalyzer,
            root: ast_mod.NodeIndex,
            scope_count: usize,
        ) !@import("transformer/symbol_coverage.zig").ExactReport {
            return @import("transformer/symbol_coverage.zig").checkExactWithNamespaceMetadataAndDeclarationAnchors(
                allocator_,
                t.ast,
                root,
                t.parser_node_count,
                t.symbol_ids.items,
                analyzer_.symbols.items,
                analyzer_.scopes.items,
                analyzer_.scope_maps.items,
                &analyzer_.scope_owner_map,
                analyzer_.references.items,
                t.helper_ref_nodes.items,
                &analyzer_.helper_scope_map,
                &analyzer_.unresolved_reference_nodes,
                &t.explicit_global_reference_nodes,
                &t.reference_origin_map,
                &analyzer_.namespace_member_owners,
                &analyzer_.namespace_declaration_owners,
                scope_count,
                &t.erased_const_enum_external_reference_origins,
            );
        }
    }.run;
    const baseline = try report_exact(allocator, &transformer, &analyzer, output_root, source_scope_count);
    try std.testing.expect(baseline.isClean());

    var origin_iter = transformer.erased_const_enum_external_reference_origins.keyIterator();
    const output_reference_raw = origin_iter.next().?.*;
    const source_binding_raw = transformer.erased_const_enum_external_reference_origins.get(output_reference_raw).?;

    // Removing the exact origin keeps the stale source scope entry visible as
    // a shadow, so both the graph-reuse gate and exact audit must reject it.
    try std.testing.expect(transformer.erased_const_enum_external_reference_origins.remove(output_reference_raw));
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    const missing_origin = try report_exact(allocator, &transformer, &analyzer, output_root, source_scope_count);
    try std.testing.expectEqual(@as(usize, 1), missing_origin.shadowed_external_reference);
    try std.testing.expect(!missing_origin.isClean());
    try transformer.erased_const_enum_external_reference_origins.put(allocator, output_reference_raw, source_binding_raw);

    // Explicit-global provenance is independently required; origin metadata
    // alone cannot make a bound output identifier external.
    try std.testing.expect(transformer.explicit_global_reference_nodes.remove(output_reference_raw));
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    const missing_external_marker = try report_exact(allocator, &transformer, &analyzer, output_root, source_scope_count);
    try std.testing.expect(!missing_external_marker.isClean());
    try transformer.explicit_global_reference_nodes.put(allocator, output_reference_raw, {});

    // An origin that points at the enum declaration rather than its binding
    // cannot authorize the output name, even if the map key is correct.
    var enum_decl_raw: ?u32 = null;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
        if (node.tag == .ts_enum_declaration) {
            enum_decl_raw = @intCast(raw);
            break;
        }
    }
    const wrong_origin = enum_decl_raw orelse return error.MissingConstEnumDeclaration;
    try transformer.erased_const_enum_external_reference_origins.put(allocator, output_reference_raw, wrong_origin);
    try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    try transformer.erased_const_enum_external_reference_origins.put(allocator, output_reference_raw, source_binding_raw);
    const restored = try report_exact(allocator, &transformer, &analyzer, output_root, source_scope_count);
    try std.testing.expect(restored.isClean());
}

test "#6193 extensionless ambient global namespace retains the graph only after exact erasure proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "declare namespace global { export const injected: number; } " ++
        "console.log(global.injected);";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);
    try std.testing.expect(!canMangleWithTransformSemantic(minify, &parser));

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), analyzer.symbols.items.len);
    try std.testing.expect(analyzer.unresolved_references.contains("global"));

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.visitNode(source_root);
    try std.testing.expect(erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));

    var namespace_raw: ?usize = null;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count], 0..) |node, raw| {
        if (node.tag != .ts_module_declaration or node.data.binary.flags != 1) continue;
        const name_idx = node.data.binary.left;
        if (name_idx.isNone() or @backingInt(name_idx) >= transformer.ast.nodes.items.len) continue;
        const name_node = transformer.ast.getNode(name_idx);
        if (name_node.tag == .binding_identifier and
            std.mem.eql(u8, transformer.ast.getText(name_node.span), "global"))
        {
            namespace_raw = raw;
            break;
        }
    }
    const module_raw = namespace_raw orelse return error.MissingAmbientGlobalNamespace;
    const module_idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(module_raw));
    const name_idx = transformer.ast.getNode(module_idx).data.binary.left;
    const name_raw = @backingInt(name_idx);
    const original_module = transformer.ast.nodes.items[module_raw];
    const original_name = transformer.ast.nodes.items[name_raw];
    const original_name_id = transformer.symbol_ids.items[name_raw];
    const original_symbol_ids = try allocator.dupe(?u32, transformer.symbol_ids.items);
    defer allocator.free(original_symbol_ids);

    // Ten hostile controls: malformed/retained namespace shapes, lost exact
    // graph metadata, and a declaration identity leaking into the output.
    try std.testing.expect(!erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(&transformer, .none));
    try std.testing.expect(!erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(&transformer, module_idx));

    transformer.ast.nodes.items[module_raw].data.binary.flags = 0;
    try std.testing.expect(!erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[module_raw] = original_module;

    transformer.ast.nodes.items[name_raw].tag = .string_literal;
    try std.testing.expect(!erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[name_raw] = original_name;

    transformer.ast.nodes.items[module_raw].data.binary.right = @fromBackingInt(
        @intCast(transformer.ast.nodes.items.len + 1),
    );
    try std.testing.expect(!erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[module_raw] = original_module;

    transformer.ast.nodes.items[module_raw].data.binary.right = name_idx;
    try std.testing.expect(!erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[module_raw] = original_module;

    transformer.symbol_ids.items[name_raw] = 0;
    try std.testing.expect(!erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(&transformer, output_root));
    transformer.symbol_ids.items[name_raw] = original_name_id;

    const Symbol = @import("semantic/symbol.zig").Symbol;
    var fake_symbols = [_]Symbol{.{
        .name = original_module.span,
        .scope_id = .none,
        .kind = .variable_let,
        .declaration_span = original_module.span,
    }};
    const original_symbols = transformer.symbols;
    transformer.symbols = &fake_symbols;
    try std.testing.expect(!erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(&transformer, output_root));
    transformer.symbols = original_symbols;

    transformer.symbol_ids.shrinkRetainingCapacity(0);
    try std.testing.expect(!erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(&transformer, output_root));
    transformer.symbol_ids.clearRetainingCapacity();
    try transformer.symbol_ids.appendSlice(allocator, original_symbol_ids);

    const original_parser_node_count = transformer.parser_node_count;
    transformer.parser_node_count = 0;
    try std.testing.expect(!erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(&transformer, output_root));
    transformer.parser_node_count = original_parser_node_count;

    const body_idx = original_module.data.binary.right;
    const body_raw = @backingInt(body_idx);
    const original_body = transformer.ast.nodes.items[body_raw];
    transformer.ast.nodes.items[body_raw].tag = .identifier_reference;
    try std.testing.expect(!erasedAmbientGlobalNamespaceHasNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[body_raw] = original_body;

    var result = try transpile(allocator, source, "input.unknown", minify);
    defer result.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "console.log(global.injected)") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "declare namespace") == null);
}

test "#4819 extensionless JavaScript enum retains its exact transform graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "const base = 40; enum Color { Red = base, Green = Red + 1 }");
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(.{ .minify_identifiers = true }, &parser));

    for (parser.ast.nodes.items) |node| {
        if (node.tag != .ts_enum_declaration) continue;
        parser.ast.extra_data.items[node.data.extra + 3] = 4;
        break;
    }
    try std.testing.expect(!canMangleWithTransformSemantic(.{ .minify_identifiers = true }, &parser));
}

test "#4819 extensionless JavaScript namespace retains its exact transform graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "const seed = 40; namespace Counter { export const value = seed; export enum Kind { Low = 1, High = Low + 1 } export function increment(step: number) { return value + step; } } namespace Counter.Nested { export const answer = Counter.increment(Counter.Kind.High); }";
    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(.{ .minify_identifiers = true }, &parser));

    for (parser.ast.nodes.items) |*node| {
        if (node.tag != .ts_module_declaration) continue;
        node.data.binary.flags = 2;
        break;
    }
    try std.testing.expect(!canMangleWithTransformSemantic(.{ .minify_identifiers = true }, &parser));
}

test "#4819 extensionless TypeScript classes retain supported class graphs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    const source = "const seed: number = 40; class Base { value: number; constructor(value: number) { this.value = value; } read(step: number): number { return this.value + step; } } function create(Super: any): any { const captured: number = seed + 2; return class Base extends Super { constructor(value: number) { super(value); this.captured = captured; } read(step: number): number { const captured: number = 1000; return super.read(step) + this.captured + captured; } } }";
    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &parser));

    const retained_type_only_sources = [_][]const u8{
        "declare const externalValue: number; function seal(value: any): any { return value; } @seal class Box { value: number = externalValue; }",
        "declare class External { value: number; }",
    };
    for (retained_type_only_sources) |retained_source| {
        var retained_scanner = try Scanner.init(allocator, retained_source);
        var retained_parser = Parser.init(allocator, &retained_scanner);
        retained_parser.configureFromExtension(".unknown");
        _ = try retained_parser.parse();
        try std.testing.expectEqual(@as(usize, 0), retained_parser.errors.items.len);
        try std.testing.expect(canMangleWithTransformSemantic(minify, &retained_parser));
    }

    var unsupported_scanner = try Scanner.init(allocator, "declare module 'ambient' { export const value: number; }");
    var unsupported_parser = Parser.init(allocator, &unsupported_scanner);
    unsupported_parser.configureFromExtension(".unknown");
    _ = try unsupported_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), unsupported_parser.errors.items.len);
    try std.testing.expect(!canMangleWithTransformSemantic(minify, &unsupported_parser));
}

test "#4819 extensionless TypeScript private fields retain their graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "class Vault { #value: number; constructor(value: number) { this.#value = value; } #read(step: number): number { const value = 1000; return this.#value + step + value; } read(step: number): number { return this.#read(step); } }";
    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);
    try std.testing.expect(canMangleWithTransformSemantic(.{ .minify_identifiers = true }, &parser));
}

test "#4819 extensionless TypeScript auto-accessors retain their graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "const seed: number = 40; class Counter { accessor value: number = seed; static accessor count: number = 1; add(step: number): number { this.value += step; return this.value; } }";
    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);
    try std.testing.expect(canMangleWithTransformSemantic(.{ .minify_identifiers = true }, &parser));
}

test "#4819 class lowering reuses transform semantic graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "class Box extends Base { read() { return super.read(); } }");
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".cjs");
    _ = try parser.parse();
    try std.testing.expect(!parser.is_module);
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
    }, &parser));

    var unsupported_scanner = try Scanner.init(
        allocator,
        "import Runtime = require('runtime'); interface Resource { value: number; } " ++
            "function run(resource: Resource) { using local: Resource = resource; return Runtime.wrap(local); }",
    );
    var unsupported_parser = Parser.init(allocator, &unsupported_scanner);
    unsupported_parser.configureFromExtension(".mjs");
    unsupported_parser.source_mode = .js_lenient;
    _ = try unsupported_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), unsupported_parser.errors.items.len);
    try std.testing.expect(unsupported_parser.is_module);
    try std.testing.expect(!canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
    }, &unsupported_parser));
}

test "#4819 React Refresh output reuses transform semantic graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(
        allocator,
        "function App() { const value = useState(1); return value; }",
    );
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".tsx");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .react_refresh = true,
    }, &parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .react_refresh = true,
        .react_refresh_hook_signatures = true,
    }, &parser));
}

test "#4819 type-erased TypeScript reuses transform semantic graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "type Alias = number; interface Shape { amount: Alias } const value: Alias = 1;");
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    const minify: TranspileOptions = .{ .minify_identifiers = true };
    try std.testing.expect(canMangleWithTransformSemantic(minify, &parser));

    var namespace_scanner = try Scanner.init(
        allocator,
        "namespace N { export const value = 1; export function read() { return value; } }",
    );
    var namespace_parser = Parser.init(allocator, &namespace_scanner);
    namespace_parser.configureFromExtension(".ts");
    _ = try namespace_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), namespace_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &namespace_parser));

    var import_equals_scanner = try Scanner.init(
        allocator,
        "namespace Source { export let value = 40; } import Alias = Source; console.log(Alias.value + 2);",
    );
    var import_equals_parser = Parser.init(allocator, &import_equals_scanner);
    import_equals_parser.configureFromExtension(".ts");
    _ = try import_equals_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), import_equals_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &import_equals_parser));

    var export_equals_scanner = try Scanner.init(allocator, "const value = 1; export = value;");
    var export_equals_parser = Parser.init(allocator, &export_equals_scanner);
    export_equals_parser.configureFromExtension(".ts");
    _ = try export_equals_parser.parse();
    try std.testing.expect(canMangleWithTransformSemantic(minify, &export_equals_parser));

    var namespace_export_scanner = try Scanner.init(allocator, "export as namespace TypeOnlyGlobal;");
    var namespace_export_parser = Parser.init(allocator, &namespace_export_scanner);
    namespace_export_parser.configureFromExtension(".ts");
    _ = try namespace_export_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), namespace_export_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &namespace_export_parser));

    var enum_scanner = try Scanner.init(allocator, "enum Color { Red }");
    var enum_parser = Parser.init(allocator, &enum_scanner);
    enum_parser.configureFromExtension(".ts");
    _ = try enum_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), enum_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &enum_parser));

    var decorator_scanner = try Scanner.init(allocator, "function dec(value: any) {} class Box { @dec method() {} }");
    var decorator_parser = Parser.init(allocator, &decorator_scanner);
    decorator_parser.configureFromExtension(".ts");
    _ = try decorator_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), decorator_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &decorator_parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
    }, &decorator_parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
        .emit_decorator_metadata = true,
    }, &decorator_parser));

    var qualified_metadata_scanner = try Scanner.init(
        allocator,
        "namespace Types { export class Local {} } function decorate(value: Types.Local) {} " ++
            "class Box { @decorate method(value: Types.Local) {} }",
    );
    var qualified_metadata_parser = Parser.init(allocator, &qualified_metadata_scanner);
    qualified_metadata_parser.configureFromExtension(".ts");
    _ = try qualified_metadata_parser.parse();
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
        .emit_decorator_metadata = true,
    }, &qualified_metadata_parser));

    var unsupported_qualified_metadata_scanner = try Scanner.init(
        allocator,
        "namespace Types { export class Local {} } function decorate(value: Types /* comment */ . Local) {} " ++
            "class Box { @decorate method(value: Types /* comment */ . Local) {} }",
    );
    var unsupported_qualified_metadata_parser = Parser.init(allocator, &unsupported_qualified_metadata_scanner);
    unsupported_qualified_metadata_parser.configureFromExtension(".ts");
    _ = try unsupported_qualified_metadata_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), unsupported_qualified_metadata_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
        .emit_decorator_metadata = true,
    }, &unsupported_qualified_metadata_parser));

    var class_scanner = try Scanner.init(
        allocator,
        "class Base { constructor(public value: number) {} read(): number { return this.value; } } " ++
            "class Box extends Base { amount: number = 2; read(): number { return super.read() + this.amount; } }",
    );
    var class_parser = Parser.init(allocator, &class_scanner);
    class_parser.configureFromExtension(".ts");
    _ = try class_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), class_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &class_parser));

    var static_block_scanner = try Scanner.init(
        allocator,
        "function run(value: number) { class Box { static { const local = 99; Box.result = local + value; } } return Box.result; }",
    );
    var static_block_parser = Parser.init(allocator, &static_block_scanner);
    static_block_parser.configureFromExtension(".ts");
    _ = try static_block_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), static_block_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &static_block_parser));

    var private_class_scanner = try Scanner.init(
        allocator,
        "class Base { baseValue(): number { return 7; } } " ++
            "function make(value: number) { const args = value + 1; return class Generated extends Base { " ++
            "#state = args; static #count = 0; " ++
            "constructor(offset: number) { super(); this.#state += offset; Generated.#count++; } " ++
            "#read(delta: number): number { return this.#state + delta + super.baseValue(); } " ++
            "get value(): number { const args = 1000; return this.#read(2) + args; } " ++
            "evaluated(): number { return eval('args'); } " ++
            "hasState(target: object): boolean { return #state in target; } " ++
            "static count(): number { return Generated.#count; } " ++
            "static hasCount(target: object): boolean { return #count in target; } }; }",
    );
    var private_class_parser = Parser.init(allocator, &private_class_scanner);
    private_class_parser.configureFromExtension(".ts");
    _ = try private_class_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), private_class_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &private_class_parser));

    var accessor_scanner = try Scanner.init(
        allocator,
        "function make(value: number) { const outer = value + 1; return class Generated { " ++
            "accessor value = outer; static accessor count = 0; " ++
            "constructor(delta: number) { this.value += delta; Generated.count++; } " ++
            "}; }",
    );
    var accessor_parser = Parser.init(allocator, &accessor_scanner);
    accessor_parser.configureFromExtension(".ts");
    _ = try accessor_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), accessor_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &accessor_parser));
}

test "#6193 TypeScript declaration and inline-only type imports require exact output erasure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "import type { Shape } from './types' with { \"resolution-mode\": \"import\" }; " ++
        "type Alias = Shape; " ++
        "const shape: Alias = { value: 3 }; function read(input: Shape): number { " ++
        "const output: number = input.value; return output; } console.log(read(shape));";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .ts);
    const source_facts = try collectAstFacts(allocator, &parser.ast);
    try std.testing.expect(source_facts.has_declaration_level_type_import);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &parser));
    try std.testing.expect(onlyErasableTypeImports(&parser.ast));

    var import_extra: ?u32 = null;
    for (parser.ast.nodes.items) |node| {
        if (node.tag == .import_declaration) {
            import_extra = node.data.extra;
            break;
        }
    }
    const import_extra_index = import_extra orelse return error.MissingDeclarationTypeImportExtra;
    const attrs_start_slot = import_extra_index + 4;
    const attrs_len_slot = import_extra_index + 5;
    const original_attrs_start = parser.ast.extra_data.items[attrs_start_slot];
    const original_attrs_len = parser.ast.extra_data.items[attrs_len_slot];
    parser.ast.extra_data.items[attrs_start_slot] = std.math.maxInt(u32);
    try std.testing.expect(!onlyErasableTypeImports(&parser.ast));
    parser.ast.extra_data.items[attrs_start_slot] = original_attrs_start;
    parser.ast.extra_data.items[attrs_len_slot] = std.math.maxInt(u32);
    try std.testing.expect(!onlyErasableTypeImports(&parser.ast));
    parser.ast.extra_data.items[attrs_len_slot] = original_attrs_len;

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.enable_exact_declaration_anchors = true;
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_ts = true;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.visitNode(source_root);

    try std.testing.expect(erasedTypeImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(!erasedImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    // The original source tree still contains the import and must not prove
    // output erasure merely because the parser mode is TypeScript.
    try std.testing.expect(!erasedTypeImportDeclarationsHaveNoOutputSemanticFacts(&transformer, source_root));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, source_root));

    var output_import_extra: ?u32 = null;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count]) |node| {
        if (node.tag == .import_declaration) {
            output_import_extra = node.data.extra;
            break;
        }
    }
    const output_import_extra_index = output_import_extra orelse
        return error.MissingOutputDeclarationTypeImportExtra;
    const output_attrs_len_slot = output_import_extra_index + 5;
    const original_output_attrs_len = transformer.ast.extra_data.items[output_attrs_len_slot];
    transformer.ast.extra_data.items[output_attrs_len_slot] = std.math.maxInt(u32);
    try std.testing.expect(!erasedTypeImportDeclarationsHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
    ));
    transformer.ast.extra_data.items[output_attrs_len_slot] = original_output_attrs_len;

    var import_local: ?ast_mod.NodeIndex = null;
    for (transformer.ast.nodes.items[0..transformer.parser_node_count]) |node| {
        if (node.tag != .import_declaration) continue;
        const import_decl = module_parser.readImportDeclExtras(transformer.ast, node.data.extra);
        const specifier: ast_mod.NodeIndex = @fromBackingInt(
            @intCast(transformer.ast.extra_data.items[import_decl.specs_start]),
        );
        const specifier_node = transformer.ast.getNode(specifier);
        import_local = specifier_node.data.binary.right;
        break;
    }
    const import_local_idx = import_local orelse return error.MissingDeclarationTypeImportLocal;
    const imported_symbol = transformer.symbol_ids.items[@backingInt(import_local_idx)] orelse
        return error.MissingDeclarationTypeImportSymbol;
    const output_reachable = try ast_walk.collectReachableNodeIndicesFrom(allocator, transformer.ast, output_root);
    defer allocator.free(output_reachable);
    var output_read: ?ast_mod.NodeIndex = null;
    for (output_reachable) |raw| {
        const index: ast_mod.NodeIndex = @fromBackingInt(@intCast(raw));
        const node = transformer.ast.getNode(index);
        if (node.tag == .identifier_reference and std.mem.eql(u8, transformer.ast.getText(node.span), "shape")) {
            output_read = index;
            break;
        }
    }
    const output_read_idx = output_read orelse return error.MissingOutputShapeReference;
    const original_output_symbol = transformer.symbol_ids.items[@backingInt(output_read_idx)];
    transformer.symbol_ids.items[@backingInt(output_read_idx)] = imported_symbol;
    try std.testing.expect(!erasedTypeImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.symbol_ids.items[@backingInt(output_read_idx)] = original_output_symbol;

    // A generated or edited reference can carry a different SymbolId while
    // still spelling the erased import's name. The textual collision check
    // must independently reject that output graph too.
    const original_output_span = transformer.ast.getNode(output_read_idx).span;
    transformer.ast.nodes.items[@backingInt(output_read_idx)].span =
        transformer.ast.getNode(import_local_idx).span;
    try std.testing.expect(!erasedTypeImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    transformer.ast.nodes.items[@backingInt(output_read_idx)].span = original_output_span;

    var inline_scanner = try Scanner.init(allocator, "import { type Shape } from './types'; const value: Shape = { value: 4 };");
    var inline_parser = Parser.init(allocator, &inline_scanner);
    inline_parser.configureFromExtension(".ts");
    _ = try inline_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), inline_parser.errors.items.len);
    const inline_facts = try collectAstFacts(allocator, &inline_parser.ast);
    try std.testing.expect(!inline_facts.has_declaration_level_type_import);
    try std.testing.expect(inline_facts.has_inline_type_import_specifier);
    try std.testing.expect(onlyErasableTypeImports(&inline_parser.ast));

    var inline_alias_scanner = try Scanner.init(
        allocator,
        "import { type Shape as Alias } from './types'; const value: Alias = { value: 5 };",
    );
    var inline_alias_parser = Parser.init(allocator, &inline_alias_scanner);
    inline_alias_parser.configureFromExtension(".ts");
    _ = try inline_alias_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), inline_alias_parser.errors.items.len);
    try std.testing.expect(onlyErasableTypeImports(&inline_alias_parser.ast));

    var attributed_inline_only_scanner = try Scanner.init(
        allocator,
        "import { type Shape } from './types' with { \"resolution-mode\": \"import\" }; const value: Shape = { value: 6 };",
    );
    var attributed_inline_only_parser = Parser.init(allocator, &attributed_inline_only_scanner);
    attributed_inline_only_parser.configureFromExtension(".ts");
    _ = try attributed_inline_only_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), attributed_inline_only_parser.errors.items.len);
    try std.testing.expect(onlyErasableTypeImports(&attributed_inline_only_parser.ast));

    var mixed_runtime_scanner = try Scanner.init(
        allocator,
        "import type { Item } from './types'; import { type Flag, runtimeValue } from './values';",
    );
    var mixed_runtime_parser = Parser.init(allocator, &mixed_runtime_scanner);
    mixed_runtime_parser.configureFromExtension(".ts");
    _ = try mixed_runtime_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), mixed_runtime_parser.errors.items.len);
    try std.testing.expect(!onlyErasableTypeImports(&mixed_runtime_parser.ast));
    try std.testing.expect(onlyErasableTypeImportsAndStableRuntimeImports(
        allocator,
        &mixed_runtime_parser.ast,
        @intCast(mixed_runtime_parser.ast.nodes.items.len),
    ));

    var attributed_mixed_runtime_scanner = try Scanner.init(
        allocator,
        "import type { Item } from './types'; import { type Flag, default as runtimeValue } from './values.json' with { type: 'json' };",
    );
    var attributed_mixed_runtime_parser = Parser.init(allocator, &attributed_mixed_runtime_scanner);
    attributed_mixed_runtime_parser.configureFromExtension(".ts");
    _ = try attributed_mixed_runtime_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), attributed_mixed_runtime_parser.errors.items.len);
    try std.testing.expect(onlyErasableTypeImportsAndStableRuntimeImports(
        allocator,
        &attributed_mixed_runtime_parser.ast,
        @intCast(attributed_mixed_runtime_parser.ast.nodes.items.len),
    ));

    var attributed_inline_scanner = try Scanner.init(
        allocator,
        "import type { Item } from './types'; import { type Flag } from './types' with { \"resolution-mode\": \"import\" };",
    );
    var attributed_inline_parser = Parser.init(allocator, &attributed_inline_scanner);
    attributed_inline_parser.configureFromExtension(".ts");
    _ = try attributed_inline_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), attributed_inline_parser.errors.items.len);
    try std.testing.expect(onlyErasableTypeImports(&attributed_inline_parser.ast));
    try std.testing.expect(!onlyErasableTypeImportsAndStableRuntimeImports(
        allocator,
        &attributed_inline_parser.ast,
        @intCast(attributed_inline_parser.ast.nodes.items.len),
    ));
}

test "#6193 erased type imports admit only stable runtime imports and attributes" {
    const Case = struct {
        name: []const u8,
        source: []const u8,
        expected: bool,
    };
    const cases = [_]Case{
        .{
            .name = "single side-effect import after erased type import",
            .source = "import type { Shape } from './types'; import './effects';",
            .expected = true,
        },
        .{
            .name = "multiple side-effect imports",
            .source = "import type { Shape } from './types'; import './first'; import './second';",
            .expected = true,
        },
        .{
            .name = "side-effect-only source does not satisfy the mixed import proof",
            .source = "import './effects';",
            .expected = false,
        },
        .{
            .name = "erased type import without a runtime edge is not a mixed import graph",
            .source = "import type { Shape } from './types';",
            .expected = false,
        },
        .{
            .name = "empty named import is a runtime module edge",
            .source = "import type { Shape } from './types'; import {} from './effects';",
            .expected = true,
        },
        .{
            .name = "side-effect import before erased type import",
            .source = "import './effects'; import type { Shape } from './types';",
            .expected = true,
        },
        .{
            .name = "attributed declaration type import beside side effect",
            .source = "import type { Shape } from './types' with { 'resolution-mode': 'import' }; import './effects';",
            .expected = true,
        },
        .{
            .name = "side-effect import beside separate named runtime import",
            .source = "import type { Shape } from './types'; import { value } from './values'; import './effects';",
            .expected = true,
        },
        .{
            .name = "inline type specifier beside a named runtime specifier",
            .source = "import type { Shape } from './types'; import { type Flag, value as runtimeValue } from './values';",
            .expected = true,
        },
        .{
            .name = "multiple inline type specifiers beside runtime value",
            .source = "import type { Shape } from './types'; import { type Flag as Trait, value, type Base } from './values';",
            .expected = true,
        },
        .{
            .name = "attributed inline-only type import beside a side-effect runtime import",
            .source = "import { type Shape } from './types' with { 'resolution-mode': 'import' }; import './effects';",
            .expected = true,
        },
        .{
            .name = "attributed side-effect import without local bindings is eligible",
            .source = "import type { Shape } from './types'; import './effects' with { type: 'json' };",
            .expected = true,
        },
        .{
            .name = "attributed empty named import without local bindings is eligible",
            .source = "import type { Shape } from './types'; import {} from './effects' with { type: 'json' };",
            .expected = true,
        },
        .{
            .name = "phased runtime import remains conservative",
            .source = "import type { Shape } from './types'; import defer * as effects from './effects';",
            .expected = false,
        },
        .{
            .name = "inline-only type import and side-effect runtime import are eligible",
            .source = "import { type Shape } from './types'; import './effects';",
            .expected = true,
        },
        .{
            .name = "default runtime binding has an exact local identity",
            .source = "import type { Shape } from './types'; import value from './values'; import './effects';",
            .expected = true,
        },
        .{
            .name = "namespace runtime binding has an exact local identity",
            .source = "import type { Shape } from './types'; import * as values from './values'; import './effects';",
            .expected = true,
        },
        .{
            .name = "attributed default runtime binding is eligible for exact identity proof",
            .source = "import type { Shape } from './types'; import value from './values' with { type: 'json' };",
            .expected = true,
        },
        .{
            .name = "attributed namespace runtime binding is eligible for exact identity proof",
            .source = "import type { Shape } from './types'; import * as values from './values' with { type: 'json' };",
            .expected = true,
        },
        .{
            .name = "attributed named runtime binding is eligible for exact identity proof",
            .source = "import type { Shape } from './types'; import { value } from './values' with { type: 'json' };",
            .expected = true,
        },
        .{
            .name = "attributed inline type specifier beside runtime value is eligible",
            .source = "import type { Shape } from './types'; import { type Flag, value } from './values' with { type: 'json' };",
            .expected = true,
        },
        .{
            .name = "default and namespace runtime bindings may coexist",
            .source = "import type { Shape } from './types'; import value from './values'; import * as values from './other';",
            .expected = true,
        },
        .{
            .name = "default and named runtime bindings may share an import declaration",
            .source = "import type { Shape } from './types'; import value, { extra } from './values';",
            .expected = true,
        },
        .{
            .name = "duplicate default and type import locals remain ambiguous",
            .source = "import type { Shape as Shared } from './types'; import Shared from './values';",
            .expected = false,
        },
        .{
            .name = "duplicate namespace and type import locals remain ambiguous",
            .source = "import type { Shape as Shared } from './types'; import * as Shared from './values';",
            .expected = false,
        },
        .{
            .name = "duplicate local names remain ambiguous",
            .source = "import type { Shape as Shared } from './types'; import { value as Shared } from './values'; import './effects';",
            .expected = false,
        },
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for (cases) |case| {
        var scanner = try Scanner.init(allocator, case.source);
        var parser = Parser.init(allocator, &scanner);
        parser.configureFromExtension(".ts");
        _ = try parser.parse();
        if (parser.errors.items.len != 0) std.debug.print("invalid mixed import case: {s}\n", .{case.name});
        try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
        try std.testing.expectEqual(
            case.expected,
            onlyErasableTypeImportsAndStableRuntimeImports(
                allocator,
                &parser.ast,
                @intCast(parser.ast.nodes.items.len),
            ),
        );
    }
}

test "#6193 erased declaration and inline type imports preserve runtime identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "import type { Shape } from './types' with { \"resolution-mode\": \"import\" }; " ++
        "import { type Flag as Trait, runtimeValue as amount } from './values' with { 'resolution-mode': 'import' }; " ++
        "import defaultValue from './default' with { 'resolution-mode': 'import' }; " ++
        "import * as namespaceValue from './namespace' with { 'resolution-mode': 'require' }; " ++
        "import { namedValue } from './named' with { 'resolution-mode': 'import' }; " ++
        "import './effect.json' with { type: 'json' }; " ++
        "function read(value: Trait): number { return amount + defaultValue + namespaceValue.extra + namedValue; } console.log(read({ flag: true }));";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    const source_facts = try collectAstFacts(allocator, &parser.ast);
    try std.testing.expect(source_facts.has_declaration_level_type_import);
    try std.testing.expect(onlyErasableTypeImportsAndStableRuntimeImports(
        allocator,
        &parser.ast,
        @intCast(parser.ast.nodes.items.len),
    ));

    var duplicate_import_scanner = try Scanner.init(
        allocator,
        "import type { Shape as Shared } from './types'; " ++
            "import { runtimeValue as Shared } from './values';",
    );
    var duplicate_import_parser = Parser.init(allocator, &duplicate_import_scanner);
    duplicate_import_parser.configureFromExtension(".ts");
    _ = try duplicate_import_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), duplicate_import_parser.errors.items.len);
    try std.testing.expect(!onlyErasableTypeImportsAndStableRuntimeImports(
        allocator,
        &duplicate_import_parser.ast,
        @intCast(duplicate_import_parser.ast.nodes.items.len),
    ));

    var attributed_runtime_scanner = try Scanner.init(
        allocator,
        "import type { Shape } from './types' with { \"resolution-mode\": \"import\" }; " ++
            "import { runtimeValue as amount } from './values' with { \"resolution-mode\": \"import\" };",
    );
    var attributed_runtime_parser = Parser.init(allocator, &attributed_runtime_scanner);
    attributed_runtime_parser.configureFromExtension(".ts");
    _ = try attributed_runtime_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), attributed_runtime_parser.errors.items.len);
    try std.testing.expect(onlyErasableTypeImportsAndStableRuntimeImports(
        allocator,
        &attributed_runtime_parser.ast,
        @intCast(attributed_runtime_parser.ast.nodes.items.len),
    ));

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.enable_exact_declaration_anchors = true;
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_ts = true;
    try analyzer.analyze();
    const runtime_import_identity_snapshot = (try captureRuntimeImportIdentitySnapshot(
        allocator,
        &parser,
        &analyzer,
    )) orelse return error.MissingRuntimeImportIdentitySnapshot;

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.visitNode(source_root);

    try std.testing.expect(erasedTypeImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    try std.testing.expect(runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    var side_effect_identity: ?RuntimeImportDeclarationIdentity = null;
    for (runtime_import_identity_snapshot.declarations) |declaration| {
        if (declaration.specifiers.len == 0 and declaration.attributes.len == 1) {
            side_effect_identity = declaration;
            break;
        }
    }
    const side_effect_import = side_effect_identity orelse return error.MissingAttributedSideEffectImport;
    const side_effect_reachable = try ast_walk.collectReachableNodeIndicesFrom(
        allocator,
        transformer.ast,
        output_root,
    );
    defer allocator.free(side_effect_reachable);
    var side_effect_output_node: ?ast_mod.Node = null;
    for (side_effect_reachable) |raw| {
        const candidate = transformer.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (candidate.tag == .import_declaration and std.meta.eql(candidate.span, side_effect_import.span)) {
            side_effect_output_node = candidate;
            break;
        }
    }
    const side_effect_output = side_effect_output_node orelse return error.MissingOutputAttributedSideEffectImport;
    const side_effect_extra = side_effect_output.data.extra;
    const side_effect_attrs_start_slot = side_effect_extra + 4;
    const side_effect_attrs_len_slot = side_effect_extra + 5;
    const side_effect_attrs_start = transformer.ast.extra_data.items[side_effect_attrs_start_slot];
    const side_effect_attrs_len = transformer.ast.extra_data.items[side_effect_attrs_len_slot];
    const side_effect_attribute = side_effect_import.attributes[0];
    const side_effect_attribute_raw = @backingInt(side_effect_attribute.index);
    const side_effect_attribute_node = transformer.ast.nodes.items[side_effect_attribute_raw];

    transformer.ast.extra_data.items[side_effect_attrs_len_slot] = 0;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.extra_data.items[side_effect_attrs_len_slot] = side_effect_attrs_len;
    transformer.ast.extra_data.items[side_effect_attrs_start_slot] = std.math.maxInt(u32);
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.extra_data.items[side_effect_attrs_start_slot] = side_effect_attrs_start;
    transformer.ast.extra_data.items[side_effect_attrs_start] = @backingInt(side_effect_attribute.key_index);
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.extra_data.items[side_effect_attrs_start] = side_effect_attribute_raw;
    transformer.ast.nodes.items[side_effect_attribute_raw].data.binary.right = side_effect_attribute.key_index;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[side_effect_attribute_raw] = side_effect_attribute_node;

    var attributed_default_import: ?RuntimeImportDeclarationIdentity = null;
    for (runtime_import_identity_snapshot.declarations) |declaration| {
        if (declaration.attributes.len != 1 or declaration.specifiers.len != 1 or
            declaration.specifiers[0].specifier_node.tag != .import_default_specifier) continue;
        attributed_default_import = declaration;
        break;
    }
    const default_import_identity = attributed_default_import orelse return error.MissingAttributedDefaultImport;
    var default_output_node: ?ast_mod.Node = null;
    for (side_effect_reachable) |raw| {
        const candidate = transformer.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (candidate.tag == .import_declaration and std.meta.eql(candidate.span, default_import_identity.span)) {
            default_output_node = candidate;
            break;
        }
    }
    const default_output = default_output_node orelse return error.MissingOutputAttributedDefaultImport;
    const default_extra = default_output.data.extra;
    const default_attrs_start_slot = default_extra + 4;
    const default_attrs_len_slot = default_extra + 5;
    const default_attrs_start = transformer.ast.extra_data.items[default_attrs_start_slot];
    const default_attrs_len = transformer.ast.extra_data.items[default_attrs_len_slot];
    const default_attribute = default_import_identity.attributes[0];
    const default_attribute_raw = @backingInt(default_attribute.index);
    const default_attribute_node = transformer.ast.nodes.items[default_attribute_raw];

    transformer.ast.extra_data.items[default_attrs_len_slot] = 0;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.extra_data.items[default_attrs_len_slot] = default_attrs_len;
    transformer.ast.extra_data.items[default_attrs_start_slot] = std.math.maxInt(u32);
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.extra_data.items[default_attrs_start_slot] = default_attrs_start;
    transformer.ast.extra_data.items[default_attrs_start] = @backingInt(default_attribute.key_index);
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.extra_data.items[default_attrs_start] = default_attribute_raw;
    transformer.ast.nodes.items[default_attribute_raw].data.binary.right = default_attribute.key_index;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[default_attribute_raw] = default_attribute_node;
    const default_key_raw = @backingInt(default_attribute.key_index);
    const default_key_node = transformer.ast.nodes.items[default_key_raw];
    transformer.ast.nodes.items[default_key_raw].span.end -= 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[default_key_raw] = default_key_node;
    const default_value_raw = @backingInt(default_attribute.value_index);
    const default_value_node = transformer.ast.nodes.items[default_value_raw];
    transformer.ast.nodes.items[default_value_raw].span.end -= 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[default_value_raw] = default_value_node;
    try std.testing.expect(canMangleWithTransformSemanticAfterEditAndRuntimeImportEqualsProof(
        minify,
        &parser,
        &transformer,
        output_root,
        null,
        runtime_import_identity_snapshot,
    ));
    try std.testing.expect(!erasedTypeImportDeclarationsHaveNoOutputSemanticFacts(&transformer, source_root));
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        source_root,
        runtime_import_identity_snapshot,
    ));

    var runtime_local: ?ast_mod.NodeIndex = null;
    var erased_type_local: ?ast_mod.NodeIndex = null;
    var erased_type_source: ?ast_mod.NodeIndex = null;
    var inline_type_local: ?ast_mod.NodeIndex = null;
    for (parser.ast.nodes.items[0..transformer.parser_node_count]) |node| {
        if (node.tag != .import_declaration) continue;
        const import_decl = module_parser.readImportDeclExtras(&parser.ast, node.data.extra);
        if (import_decl.is_type_only) {
            if (import_decl.specs_len == 0) continue;
            const specifier: ast_mod.NodeIndex = @fromBackingInt(
                @intCast(parser.ast.extra_data.items[import_decl.specs_start]),
            );
            const specifier_node = parser.ast.getNode(specifier);
            const local = if (specifier_node.tag == .import_specifier)
                specifier_node.data.binary.right
            else
                specifier;
            erased_type_local = local;
            erased_type_source = import_decl.source;
            continue;
        }
        var i: u32 = 0;
        while (i < import_decl.specs_len) : (i += 1) {
            const specifier: ast_mod.NodeIndex = @fromBackingInt(
                @intCast(parser.ast.extra_data.items[import_decl.specs_start + i]),
            );
            const specifier_node = parser.ast.getNode(specifier);
            if (specifier_node.tag != .import_specifier) continue;
            const local = specifier_node.data.binary.right;
            if (specifier_node.data.binary.flags == module_parser.SPEC_FLAG_TYPE_ONLY) {
                inline_type_local = local;
            } else if (specifier_node.data.binary.flags == 0) {
                runtime_local = local;
            }
        }
    }
    const runtime_local_idx = runtime_local orelse return error.MissingRuntimeImportLocal;
    const erased_type_local_idx = erased_type_local orelse return error.MissingDeclarationTypeImportLocal;
    const erased_type_source_idx = erased_type_source orelse return error.MissingDeclarationTypeImportSource;
    const inline_type_local_idx = inline_type_local orelse return error.MissingInlineTypeImportLocal;
    const runtime_symbol = transformer.symbol_ids.items[@backingInt(runtime_local_idx)] orelse
        return error.MissingRuntimeImportSymbol;
    const erased_type_symbol = transformer.symbol_ids.items[@backingInt(erased_type_local_idx)] orelse
        return error.MissingDeclarationTypeImportSymbol;
    const inline_type_symbol = transformer.symbol_ids.items[@backingInt(inline_type_local_idx)] orelse
        return error.MissingInlineTypeImportSymbol;
    if (runtime_import_identity_snapshot.inline_type_specifiers.len != 1) return error.UnexpectedInlineTypeImportCount;
    const inline_type_identity = runtime_import_identity_snapshot.inline_type_specifiers[0];
    try std.testing.expectEqual(inline_type_symbol, inline_type_identity.symbol_id);
    if (runtime_import_identity_snapshot.declarations[0].attributes.len != 1)
        return error.UnexpectedRuntimeImportAttributeCount;
    const runtime_attribute_identity = runtime_import_identity_snapshot.declarations[0].attributes[0];

    var attributed_import_extra: ?u32 = null;
    const attributed_output_reachable = try ast_walk.collectReachableNodeIndicesFrom(
        allocator,
        transformer.ast,
        output_root,
    );
    defer allocator.free(attributed_output_reachable);
    for (attributed_output_reachable) |raw| {
        const node = transformer.ast.getNode(@fromBackingInt(@intCast(raw)));
        if (node.tag == .import_declaration and
            std.meta.eql(node.span, runtime_import_identity_snapshot.declarations[0].span))
        {
            attributed_import_extra = node.data.extra;
            break;
        }
    }
    const attributed_extra = attributed_import_extra orelse return error.MissingAttributedRuntimeImport;
    const attributes_start_slot = attributed_extra + 4;
    const attributes_len_slot = attributed_extra + 5;
    const original_attributes_start = transformer.ast.extra_data.items[attributes_start_slot];
    const original_attributes_len = transformer.ast.extra_data.items[attributes_len_slot];
    transformer.ast.extra_data.items[attributes_len_slot] = 0;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.extra_data.items[attributes_len_slot] = original_attributes_len;
    transformer.ast.extra_data.items[attributes_start_slot] = std.math.maxInt(u32);
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.extra_data.items[attributes_start_slot] = original_attributes_start;

    const attribute_raw = @backingInt(runtime_attribute_identity.index);
    const original_attribute = transformer.ast.nodes.items[attribute_raw];
    transformer.ast.nodes.items[attribute_raw].data.binary.right = runtime_attribute_identity.key_index;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[attribute_raw] = original_attribute;

    transformer.ast.nodes.items[attribute_raw].span.start -= 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[attribute_raw] = original_attribute;

    const mutable_attributes = @constCast(runtime_import_identity_snapshot.declarations[0].attributes);
    const original_attribute_identity = mutable_attributes[0];
    mutable_attributes[0].node.data.binary.right = mutable_attributes[0].key_index;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_attributes[0] = original_attribute_identity;

    mutable_attributes[0].value_index = mutable_attributes[0].key_index;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_attributes[0] = original_attribute_identity;

    mutable_attributes[0].node.span.start += 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_attributes[0] = original_attribute_identity;

    transformer.ast.extra_data.items[original_attributes_start] =
        @intCast(@backingInt(runtime_attribute_identity.key_index));
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.extra_data.items[original_attributes_start] = @intCast(attribute_raw);

    const key_raw = @backingInt(runtime_attribute_identity.key_index);
    const original_key_node = transformer.ast.nodes.items[key_raw];
    transformer.ast.nodes.items[key_raw].span = .{
        .start = original_key_node.span.end,
        .end = original_key_node.span.start,
    };
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[key_raw] = original_key_node;

    transformer.ast.nodes.items[key_raw].span.start += 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[key_raw] = original_key_node;

    const value_raw = @backingInt(runtime_attribute_identity.value_index);
    const original_value_node = transformer.ast.nodes.items[value_raw];
    transformer.ast.nodes.items[value_raw].span.end -= 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[value_raw] = original_value_node;

    const original_inline_symbol = transformer.symbol_ids.items[@backingInt(inline_type_local_idx)];
    transformer.symbol_ids.items[@backingInt(inline_type_local_idx)] = runtime_symbol;
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.symbol_ids.items[@backingInt(inline_type_local_idx)] = original_inline_symbol;

    const mutable_inline_identities = @constCast(runtime_import_identity_snapshot.inline_type_specifiers);
    mutable_inline_identities[0].symbol_id = runtime_symbol;
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_inline_identities[0] = inline_type_identity;

    var runtime_reference: ?usize = null;
    for (transformer.references, 0..) |reference, index| {
        if (@backingInt(reference.symbol_id) == runtime_symbol and reference.isValueUse()) {
            runtime_reference = index;
            break;
        }
    }
    const runtime_reference_index = runtime_reference orelse return error.MissingRuntimeImportReference;
    const inline_hostile_reference_raw = @backingInt(transformer.references[runtime_reference_index].node_index);
    const inline_hostile_reference_node = transformer.ast.nodes.items[inline_hostile_reference_raw];
    transformer.ast.nodes.items[inline_hostile_reference_raw].span =
        transformer.ast.getNode(inline_type_local_idx).span;
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[inline_hostile_reference_raw] = inline_hostile_reference_node;

    const inline_hostile_reference_symbol = transformer.symbol_ids.items[inline_hostile_reference_raw];
    transformer.symbol_ids.items[inline_hostile_reference_raw] = inline_type_symbol;
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.symbol_ids.items[inline_hostile_reference_raw] = inline_hostile_reference_symbol;

    const original_references = transformer.references;
    const mutable_references = try allocator.dupe(@import("semantic/symbol.zig").Reference, original_references);
    transformer.references = mutable_references;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        null,
    ));
    const original_reference = mutable_references[runtime_reference_index];
    mutable_references[runtime_reference_index].symbol_id = @fromBackingInt(@intCast(inline_type_symbol));
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_references[runtime_reference_index] = original_reference;
    mutable_references[runtime_reference_index].symbol_id = @fromBackingInt(@intCast(erased_type_symbol));
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    try std.testing.expect(!canMangleWithTransformSemanticAfterEditAndRuntimeImportEqualsProof(
        minify,
        &parser,
        &transformer,
        output_root,
        null,
        runtime_import_identity_snapshot,
    ));
    mutable_references[runtime_reference_index] = original_reference;

    const runtime_reference_raw = @backingInt(original_reference.node_index);
    const original_reference_node = transformer.ast.getNode(original_reference.node_index);
    const original_reference_symbol = transformer.symbol_ids.items[runtime_reference_raw];
    transformer.symbol_ids.items[runtime_reference_raw] = erased_type_symbol;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.symbol_ids.items[runtime_reference_raw] = original_reference_symbol;

    const original_binding_symbol = transformer.symbol_ids.items[@backingInt(runtime_local_idx)];
    transformer.symbol_ids.items[@backingInt(runtime_local_idx)] = erased_type_symbol;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.symbol_ids.items[@backingInt(runtime_local_idx)] = original_binding_symbol;

    const original_symbol = transformer.symbols[runtime_symbol];
    if (transformer.scopes.len < 2) return error.MissingAlternativeRuntimeImportScope;
    const alternative_scope = @as(u32, if (original_symbol.scope_id.toIndex() == 0) 1 else 0);
    const inline_scope_index = inline_type_identity.symbol_scope.toIndex();
    const inline_local_name = transformer.ast.getText(inline_type_identity.local_node.span);
    const mutable_scope_maps = @constCast(transformer.scope_maps);
    const inline_scope_map_value = mutable_scope_maps[inline_scope_index].get(inline_local_name) orelse
        return error.MissingInlineTypeImportScopeMapEntry;
    const alternative_scope_map_value = mutable_scope_maps[alternative_scope].get(inline_local_name);
    try mutable_scope_maps[alternative_scope].put(allocator, inline_local_name, inline_type_symbol);

    const original_inline_scope = mutable_inline_identities[0].symbol_scope;
    mutable_inline_identities[0].symbol_scope = @fromBackingInt(@intCast(alternative_scope));
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_inline_identities[0].symbol_scope = original_inline_scope;

    const original_inline_name_span = mutable_inline_identities[0].symbol_name;
    mutable_inline_identities[0].symbol_name.start += 1;
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_inline_identities[0].symbol_name = original_inline_name_span;

    const original_inline_declaration_span = mutable_inline_identities[0].symbol_declaration;
    mutable_inline_identities[0].symbol_declaration.start += 1;
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_inline_identities[0].symbol_declaration = original_inline_declaration_span;

    const original_inline_node = mutable_inline_identities[0].specifier_node;
    mutable_inline_identities[0].specifier_node.data.binary.flags = 0;
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_inline_identities[0].specifier_node = original_inline_node;

    const original_inline_specifier_span = mutable_inline_identities[0].specifier_node.span;
    mutable_inline_identities[0].specifier_node.span.start += 1;
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_inline_identities[0].specifier_node.span = original_inline_specifier_span;

    const original_inline_imported_node = mutable_inline_identities[0].imported_node.?;
    mutable_inline_identities[0].imported_node.?.span.start += 1;
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_inline_identities[0].imported_node = original_inline_imported_node;

    const original_inline_local_index = mutable_inline_identities[0].local_index;
    mutable_inline_identities[0].local_index = runtime_local_idx;
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_inline_identities[0].local_index = original_inline_local_index;

    const inline_local_node_raw = @backingInt(inline_type_identity.local_index);
    const original_inline_local_node = transformer.ast.nodes.items[inline_local_node_raw];
    const original_inline_local_identity = mutable_inline_identities[0].local_node;
    const reversed_inline_local_span: @import("lexer/token.zig").Span = .{
        .start = original_inline_local_node.span.end,
        .end = original_inline_local_node.span.start,
    };
    transformer.ast.nodes.items[inline_local_node_raw].span = reversed_inline_local_span;
    mutable_inline_identities[0].local_node.span = reversed_inline_local_span;
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[inline_local_node_raw] = original_inline_local_node;
    mutable_inline_identities[0].local_node = original_inline_local_identity;

    const original_inline_import_span = mutable_inline_identities[0].import_span;
    mutable_inline_identities[0].import_span.start += 1;
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_inline_identities[0].import_span = original_inline_import_span;

    const inline_symbol_original = transformer.symbols[inline_type_symbol];
    @constCast(transformer.symbols)[inline_type_symbol].scope_id = @fromBackingInt(@intCast(alternative_scope));
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    @constCast(transformer.symbols)[inline_type_symbol] = inline_symbol_original;

    try mutable_scope_maps[inline_scope_index].put(allocator, inline_local_name, runtime_symbol);
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    try mutable_scope_maps[inline_scope_index].put(allocator, inline_local_name, inline_scope_map_value);
    if (alternative_scope_map_value) |value| {
        try mutable_scope_maps[alternative_scope].put(allocator, inline_local_name, value);
    } else {
        _ = mutable_scope_maps[alternative_scope].remove(inline_local_name);
    }

    const mutable_specifier_identities = @constCast(runtime_import_identity_snapshot.declarations[0].specifiers);
    const original_snapshot_symbol_id = mutable_specifier_identities[0].symbol_id;
    mutable_specifier_identities[0].symbol_id = erased_type_symbol;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_specifier_identities[0].symbol_id = original_snapshot_symbol_id;

    const original_snapshot_symbol_scope = mutable_specifier_identities[0].symbol_scope;
    mutable_specifier_identities[0].symbol_scope = @fromBackingInt(@intCast(alternative_scope));
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_specifier_identities[0].symbol_scope = original_snapshot_symbol_scope;

    @constCast(transformer.symbols)[runtime_symbol].scope_id = @fromBackingInt(@intCast(alternative_scope));
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    @constCast(transformer.symbols)[runtime_symbol] = original_symbol;

    const original_reference_scope = mutable_references[runtime_reference_index].scope_id;
    const alternative_reference_scope = @as(u32, if (original_reference_scope.toIndex() == 0) 1 else 0);
    mutable_references[runtime_reference_index].scope_id = @fromBackingInt(@intCast(alternative_reference_scope));
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_references[runtime_reference_index].scope_id = original_reference_scope;

    const mutable_reference_identities = @constCast(runtime_import_identity_snapshot.references);
    const original_snapshot_reference_scope = mutable_reference_identities[0].reference.scope_id;
    mutable_reference_identities[0].reference.scope_id = @fromBackingInt(@intCast(alternative_reference_scope));
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    mutable_reference_identities[0].reference.scope_id = original_snapshot_reference_scope;

    const reachable_before_import_mutations = try ast_walk.collectReachableNodeIndicesFrom(
        allocator,
        transformer.ast,
        output_root,
    );
    defer allocator.free(reachable_before_import_mutations);
    var output_runtime_import: ?ast_mod.NodeIndex = null;
    for (reachable_before_import_mutations) |raw| {
        const idx: ast_mod.NodeIndex = @fromBackingInt(@intCast(raw));
        const node = transformer.ast.getNode(idx);
        if (node.tag != .import_declaration or
            !std.meta.eql(node.span, runtime_import_identity_snapshot.declarations[0].span)) continue;
        output_runtime_import = idx;
        break;
    }
    const output_runtime_import_idx = output_runtime_import orelse return error.MissingOutputRuntimeImport;
    const output_runtime_import_node = transformer.ast.getNode(output_runtime_import_idx);
    const runtime_import_extra = output_runtime_import_node.data.extra;
    const original_output_import_span = output_runtime_import_node.span;
    transformer.ast.nodes.items[@backingInt(output_runtime_import_idx)].span =
        parser.ast.getNode(erased_type_source_idx).span;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[@backingInt(output_runtime_import_idx)].span = original_output_import_span;

    const runtime_specs_start = transformer.ast.extra_data.items[runtime_import_extra];
    const original_runtime_spec = transformer.ast.extra_data.items[runtime_specs_start];
    transformer.ast.extra_data.items[runtime_specs_start] = @backingInt(erased_type_local_idx);
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.extra_data.items[runtime_specs_start] = original_runtime_spec;

    const original_runtime_phase = transformer.ast.extra_data.items[runtime_import_extra + 3];
    transformer.ast.extra_data.items[runtime_import_extra + 3] = 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.extra_data.items[runtime_import_extra + 3] = original_runtime_phase;

    const original_runtime_source = transformer.ast.extra_data.items[runtime_import_extra + 2];
    transformer.ast.extra_data.items[runtime_import_extra + 2] = @backingInt(erased_type_source_idx);
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.extra_data.items[runtime_import_extra + 2] = original_runtime_source;

    const runtime_source_idx = runtime_import_identity_snapshot.declarations[0].source_index;
    const original_runtime_source_node = transformer.ast.getNode(runtime_source_idx);
    transformer.ast.nodes.items[@backingInt(runtime_source_idx)].span =
        parser.ast.getNode(erased_type_source_idx).span;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[@backingInt(runtime_source_idx)] = original_runtime_source_node;

    const runtime_specifier_identity = runtime_import_identity_snapshot.declarations[0].specifiers[0];
    const original_runtime_specifier_node = transformer.ast.getNode(runtime_specifier_identity.specifier_index);
    transformer.ast.nodes.items[@backingInt(runtime_specifier_identity.specifier_index)].span =
        runtime_specifier_identity.local_node.span;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[@backingInt(runtime_specifier_identity.specifier_index)] = original_runtime_specifier_node;

    const runtime_imported_index = runtime_specifier_identity.imported_index orelse
        return error.MissingRuntimeImportedIdentity;
    const original_runtime_imported_node = transformer.ast.getNode(runtime_imported_index);
    transformer.ast.nodes.items[@backingInt(runtime_imported_index)].span =
        runtime_specifier_identity.local_node.span;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[@backingInt(runtime_imported_index)] = original_runtime_imported_node;

    const original_local_node = transformer.ast.getNode(runtime_local_idx);
    transformer.ast.nodes.items[@backingInt(runtime_local_idx)].span = original_reference_node.span;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[@backingInt(runtime_local_idx)] = original_local_node;

    transformer.ast.nodes.items[runtime_reference_raw].span =
        transformer.ast.getNode(runtime_local_idx).span;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[runtime_reference_raw] = original_reference_node;
    transformer.references = original_references;

    var default_identity: ?RuntimeImportSpecifierIdentity = null;
    var namespace_identity: ?RuntimeImportSpecifierIdentity = null;
    for (runtime_import_identity_snapshot.declarations) |declaration| {
        for (declaration.specifiers) |specifier| {
            switch (specifier.specifier_node.tag) {
                .import_default_specifier => default_identity = specifier,
                .import_namespace_specifier => namespace_identity = specifier,
                else => {},
            }
        }
    }
    const default_specifier = default_identity orelse return error.MissingDefaultImportIdentity;
    const namespace_specifier = namespace_identity orelse return error.MissingNamespaceImportIdentity;
    const default_local_raw = @backingInt(default_specifier.local_index);
    const original_default_symbol = transformer.symbol_ids.items[default_local_raw];
    transformer.symbol_ids.items[default_local_raw] = erased_type_symbol;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.symbol_ids.items[default_local_raw] = original_default_symbol;

    const namespace_local_raw = @backingInt(namespace_specifier.local_index);
    const original_namespace_symbol = transformer.symbol_ids.items[namespace_local_raw];
    transformer.symbol_ids.items[namespace_local_raw] = erased_type_symbol;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.symbol_ids.items[namespace_local_raw] = original_namespace_symbol;

    const original_default_node = transformer.ast.nodes.items[default_local_raw];
    transformer.ast.nodes.items[default_local_raw].span.start += 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[default_local_raw] = original_default_node;

    const original_namespace_node = transformer.ast.nodes.items[namespace_local_raw];
    transformer.ast.nodes.items[namespace_local_raw].span.start += 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(
        &transformer,
        output_root,
        runtime_import_identity_snapshot,
    ));
    transformer.ast.nodes.items[namespace_local_raw] = original_namespace_node;
}

test "#4819 JavaScript and Flow legacy decorators reuse the transform semantic graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const minify: TranspileOptions = .{ .minify_identifiers = true };
    const legacy: TranspileOptions = .{ .minify_identifiers = true, .experimental_decorators = true };

    var js_scanner = try Scanner.init(
        allocator,
        "function decorate(target) { return target; } @decorate class Box { @decorate method() {} }",
    );
    var js_parser = Parser.init(allocator, &js_scanner);
    js_parser.configureFromExtension(".js");
    _ = try js_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), js_parser.errors.items.len);
    try std.testing.expect(!js_parser.is_flow);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &js_parser));
    try std.testing.expect(canMangleWithTransformSemantic(legacy, &js_parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
        .emit_decorator_metadata = true,
    }, &js_parser));
    try std.testing.expect(!canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .emit_decorator_metadata = true,
    }, &js_parser));

    var unknown_scanner = try Scanner.init(
        allocator,
        "function decorate(target) { return target; } @decorate class Box {}",
    );
    var unknown_parser = Parser.init(allocator, &unknown_scanner);
    unknown_parser.configureFromExtension(".unknown");
    _ = try unknown_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), unknown_parser.errors.items.len);
    try std.testing.expect(unknown_parser.source_mode == .js_lenient);
    try std.testing.expect(!unknown_parser.is_flow);
    try std.testing.expect(canMangleWithTransformSemantic(legacy, &unknown_parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
        .emit_decorator_metadata = true,
    }, &unknown_parser));

    var unknown_ts_scanner = try Scanner.init(
        allocator,
        "type Alias = number; function decorate(target) { return target; } " ++
            "@decorate class Box { value: Alias = 1; }",
    );
    var unknown_ts_parser = Parser.init(allocator, &unknown_ts_scanner);
    unknown_ts_parser.configureFromExtension(".unknown");
    _ = try unknown_ts_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), unknown_ts_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(legacy, &unknown_ts_parser));
    try std.testing.expect(!canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
        .emit_decorator_metadata = true,
    }, &unknown_ts_parser));

    var flow_scanner = try Scanner.init(
        allocator,
        "// @flow\nfunction decorate(target) { return target; } @decorate class Box {}",
    );
    var flow_parser = Parser.init(allocator, &flow_scanner);
    flow_parser.configureFromExtension(".js");
    _ = try flow_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), flow_parser.errors.items.len);
    try std.testing.expect(flow_parser.is_flow);
    try std.testing.expect(canMangleWithTransformSemantic(legacy, &flow_parser));

    var unknown_flow_scanner = try Scanner.init(
        allocator,
        "// @flow\nfunction decorate(target) { return target; } @decorate class Box {}",
    );
    var unknown_flow_parser = Parser.init(allocator, &unknown_flow_scanner);
    unknown_flow_parser.configureFromExtension(".unknown");
    _ = try unknown_flow_parser.parse();
    try std.testing.expect(unknown_flow_parser.is_flow);
    try std.testing.expect(unknown_flow_parser.source_mode == .js_lenient);
    try std.testing.expect(canMangleWithTransformSemantic(legacy, &unknown_flow_parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
        .emit_decorator_metadata = true,
    }, &unknown_flow_parser));

    var mixed_flow_scanner = try Scanner.init(
        allocator,
        "type Alias = number; function decorate(target) { return target; } @decorate class Box {}",
    );
    var mixed_flow_parser = Parser.init(allocator, &mixed_flow_scanner);
    mixed_flow_parser.configureFromExtension(".ts");
    _ = try mixed_flow_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), mixed_flow_parser.errors.items.len);
    mixed_flow_parser.is_flow = true;
    try std.testing.expect(!canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
        .emit_decorator_metadata = true,
    }, &mixed_flow_parser));

    var complex_flow_scanner = try Scanner.init(
        allocator,
        "// @flow\nfunction decorate(target, key, descriptor) { return descriptor; } " ++
            "const key = 'read'; class Box { #value: number = 7; @decorate [key](delta: number): number { " ++
            "return this.#value + delta; } }",
    );
    var complex_flow_parser = Parser.init(allocator, &complex_flow_scanner);
    complex_flow_parser.configureFromExtension(".js");
    _ = try complex_flow_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), complex_flow_parser.errors.items.len);
    try std.testing.expect(complex_flow_parser.is_flow);
    try std.testing.expect(canMangleWithTransformSemantic(legacy, &complex_flow_parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
    }, &complex_flow_parser));

    try std.testing.expect(!canMangleWithTransformSemantic(.{
        .experimental_decorators = true,
    }, &flow_parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
        .emit_decorator_metadata = true,
    }, &flow_parser));
    try std.testing.expect(!canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .emit_decorator_metadata = true,
    }, &flow_parser));

    var incomplete_flow_scanner = try Scanner.init(
        allocator,
        "namespace N { export const value = 1; } @decorate class Box {}",
    );
    var incomplete_flow_parser = Parser.init(allocator, &incomplete_flow_scanner);
    incomplete_flow_parser.configureFromExtension(".ts");
    _ = try incomplete_flow_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), incomplete_flow_parser.errors.items.len);
    incomplete_flow_parser.is_flow = true;
    try std.testing.expect(!canMangleWithTransformSemantic(legacy, &incomplete_flow_parser));
}

test "#4819 decorator metadata without decorators keeps the transform semantic graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct {
        extension: []const u8,
        source: []const u8,
        experimental_decorators: bool,
    }{
        .{ .extension = ".js", .source = "const value = 1;", .experimental_decorators = true },
        .{ .extension = ".js", .source = "function read(value) { return value; }", .experimental_decorators = true },
        .{ .extension = ".mjs", .source = "export function read() { return 1; }", .experimental_decorators = true },
        .{ .extension = ".ts", .source = "const value: number = 1;", .experimental_decorators = false },
        .{ .extension = ".ts", .source = "function read(value: number): number { return value; }", .experimental_decorators = false },
        .{ .extension = ".ts", .source = "export class Box { value: number = 1; }", .experimental_decorators = false },
        .{ .extension = ".ts", .source = "import type { Shape } from './shape'; let value: Shape;", .experimental_decorators = false },
        .{ .extension = ".js", .source = "// @flow\nconst value: number = 1;", .experimental_decorators = true },
        .{ .extension = ".js", .source = "// @flow\nfunction read(value: number): number { return value; }", .experimental_decorators = true },
        .{ .extension = ".js", .source = "// @flow\ntype Shape = { value: number }; const shape: Shape = { value: 1 };", .experimental_decorators = true },
    };

    for (cases) |case| {
        var scanner = try Scanner.init(allocator, case.source);
        var parser = Parser.init(allocator, &scanner);
        parser.configureFromExtension(case.extension);
        _ = try parser.parse();
        try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
        try std.testing.expect(!parser.ast.has_decorator);
        try std.testing.expect(canMangleWithTransformSemantic(.{
            .minify_identifiers = true,
            .experimental_decorators = case.experimental_decorators,
            .emit_decorator_metadata = true,
        }, &parser));

        const file_path = try std.fmt.allocPrint(allocator, "input{s}", .{case.extension});
        var result = try transpile(std.testing.allocator, case.source, file_path, .{
            .minify_identifiers = true,
            .experimental_decorators = case.experimental_decorators,
            .emit_decorator_metadata = true,
        });
        defer result.deinit(std.testing.allocator);
        var output_scanner = try Scanner.init(allocator, result.code);
        var output_parser = Parser.init(allocator, &output_scanner);
        output_parser.configureFromExtension(".js");
        _ = try output_parser.parse();
        try std.testing.expectEqual(@as(usize, 0), output_parser.errors.items.len);
    }

    var ts_scanner = try Scanner.init(allocator, "function decorate(value: Function) {} @decorate class Box {}");
    var ts_parser = Parser.init(allocator, &ts_scanner);
    ts_parser.configureFromExtension(".ts");
    _ = try ts_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), ts_parser.errors.items.len);
    try std.testing.expect(ts_parser.ast.has_decorator);
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
        .emit_decorator_metadata = true,
    }, &ts_parser));
    try std.testing.expect(!canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .emit_decorator_metadata = true,
    }, &ts_parser));

    var ts_flow_scanner = try Scanner.init(allocator, "function decorate(target) {} @decorate class Box {}");
    var ts_flow_parser = Parser.init(allocator, &ts_flow_scanner);
    ts_flow_parser.configureFromExtension(".ts");
    _ = try ts_flow_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), ts_flow_parser.errors.items.len);
    ts_flow_parser.is_flow = true;
    try std.testing.expect(!canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
        .emit_decorator_metadata = true,
    }, &ts_flow_parser));
}

test "#4819 Flow Stage 3 and legacy decorators reuse the transform semantic graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "// @flow\nfunction dec(value, context) { return value; } " ++
        "@dec class Box { @dec read(input) { return input; } }";
    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".js");
    _ = try parser.parse();
    try std.testing.expect(parser.is_flow);
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(.{ .minify_identifiers = true }, &parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .experimental_decorators = true,
    }, &parser));
    try std.testing.expect(!canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .emit_decorator_metadata = true,
    }, &parser));
}

test "#4819 native and downlevel using reuse the transform graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const minify: TranspileOptions = .{ .minify_identifiers = true };
    const ts_source = "function run(resource: any) { using local = resource; return local; } " ++
        "async function wait(resource: any) { await using local = resource; return local; }";

    var ts_scanner = try Scanner.init(allocator, ts_source);
    var ts_parser = Parser.init(allocator, &ts_scanner);
    ts_parser.configureFromExtension(".ts");
    _ = try ts_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), ts_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &ts_parser));
    const downlevel: TranspileOptions = .{
        .minify_identifiers = true,
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
    };
    try std.testing.expect(canMangleWithTransformSemantic(downlevel, &ts_parser));

    var flow_scanner = try Scanner.init(allocator, "// @flow\nfunction run(resource) { using local = resource; return local; }");
    var flow_parser = Parser.init(allocator, &flow_scanner);
    flow_parser.configureFromExtension(".js");
    _ = try flow_parser.parse();
    try std.testing.expect(flow_parser.is_flow);
    try std.testing.expectEqual(@as(usize, 0), flow_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &flow_parser));
    try std.testing.expect(canMangleWithTransformSemantic(downlevel, &flow_parser));

    var js_scanner = try Scanner.init(allocator, "function run(resource) { using local = resource; return local; }");
    var js_parser = Parser.init(allocator, &js_scanner);
    js_parser.configureFromExtension(".js");
    _ = try js_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), js_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(downlevel, &js_parser));

    var result = try transpile(allocator, "function run(resource: any) { using local = resource; return local; }", "input.ts", minify);
    defer result.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "using ") != null);

    var downlevel_result = try transpile(
        allocator,
        "async function wait(resource: any, _stack: any, _error: any, _hasError: any, _: any, __using: any, __callDispose: any) { " ++
            "using local = resource; await using asyncLocal = resource; return local + asyncLocal + _stack; }",
        "input.ts",
        downlevel,
    );
    defer downlevel_result.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, downlevel_result.code, "__using") == null);
    try std.testing.expect(std.mem.indexOf(u8, downlevel_result.code, "__callDispose") == null);
    var output_scanner = try Scanner.init(allocator, downlevel_result.code);
    var output_parser = Parser.init(allocator, &output_scanner);
    output_parser.configureFromExtension(".mjs");
    _ = try output_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), output_parser.errors.items.len);
    for (output_parser.ast.nodes.items) |node| {
        if (node.tag == .variable_declaration) {
            try std.testing.expect(!output_parser.ast.variableDeclarationKind(node).isUsing());
        }
    }
    var output_analyzer = SemanticAnalyzer.init(allocator, &output_parser.ast);
    output_analyzer.is_module = true;
    try output_analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), output_analyzer.errors.items.len);
}

test "#6193 inline-only attributed type imports retain the exact edited graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "import { type Shape } from './types' with { \"resolution-mode\": \"import\" }; " ++
        "const value: Shape = { value: 6 }; console.log(value.value);";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    const facts = try collectAstFacts(allocator, &parser.ast);
    try std.testing.expect(facts.has_inline_type_import_specifier);
    try std.testing.expect(onlyErasableTypeImports(&parser.ast));

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.enable_exact_declaration_anchors = true;
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_ts = true;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.transform();

    try std.testing.expect(erasedTypeImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    try std.testing.expect(!erasedTypeImportDeclarationsHaveNoOutputSemanticFacts(&transformer, source_root));
}

test "#6193 inline type runtime import attributes retain exact graph without declaration type import" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "import { type Shape, default as data } from './values.json' with { type: 'json' }; " ++
        "const item: Shape = { value: data.value }; console.log(item.value);";
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    const facts = try collectAstFacts(allocator, &parser.ast);
    try std.testing.expect(!facts.has_declaration_level_type_import);
    try std.testing.expect(facts.has_inline_type_import_specifier);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.enable_exact_declaration_anchors = true;
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_ts = true;
    try analyzer.analyze();
    const snapshot = (try captureRuntimeImportIdentitySnapshot(allocator, &parser, &analyzer)) orelse
        return error.MissingRuntimeImportIdentitySnapshot;

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.transform();

    try std.testing.expect(onlyErasableTypeImportsAndStableRuntimeImports(
        allocator,
        &parser.ast,
        transformer.parser_node_count,
    ));
    try std.testing.expectEqual(@as(usize, 1), snapshot.inline_type_specifiers.len);
    try std.testing.expectEqual(@as(usize, 1), snapshot.declarations.len);
    try std.testing.expectEqual(@as(usize, 1), snapshot.declarations[0].attributes.len);
    try std.testing.expect(erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        output_root,
        snapshot,
    ));
    try std.testing.expect(runtimeImportsHaveExactOutputIdentity(&transformer, output_root, snapshot));
    try std.testing.expect(canMangleWithTransformSemanticAfterEditAndRuntimeImportEqualsProof(
        minify,
        &parser,
        &transformer,
        output_root,
        null,
        snapshot,
    ));
    try std.testing.expect(!erasedInlineTypeImportSpecifiersHaveNoOutputSemanticFacts(
        &transformer,
        source_root,
        snapshot,
    ));
}

test "#6193 side-effect import retains the graph without binding identity rows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "import type { Shape } from './types'; import './effects'; " ++
        "type Alias = Shape; const value: Alias = { answer: 42 }; console.log(value.answer);";
    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.enable_exact_declaration_anchors = true;
    defer analyzer.deinit();
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.is_ts = true;
    try analyzer.analyze();
    const snapshot = (try captureRuntimeImportIdentitySnapshot(allocator, &parser, &analyzer)) orelse
        return error.MissingRuntimeImportIdentitySnapshot;
    try std.testing.expectEqual(@as(usize, 1), snapshot.declarations.len);
    try std.testing.expectEqual(@as(usize, 0), snapshot.declarations[0].specifiers.len);
    try std.testing.expectEqual(@as(usize, 0), snapshot.references.len);

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.semantic_edit_enabled = true;
    transformer.unresolved_references = &analyzer.unresolved_references;
    const output_root = try transformer.visitNode(source_root);

    try std.testing.expect(erasedTypeImportDeclarationsHaveNoOutputSemanticFacts(&transformer, output_root));
    try std.testing.expect(runtimeImportsHaveExactOutputIdentity(&transformer, output_root, snapshot));
    try std.testing.expect(canMangleWithTransformSemanticAfterEditAndRuntimeImportEqualsProof(
        .{ .minify_identifiers = true },
        &parser,
        &transformer,
        output_root,
        null,
        snapshot,
    ));
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(&transformer, output_root, null));

    const output_import_index = blk: {
        const reachable = try ast_walk.collectReachableNodeIndicesFrom(allocator, transformer.ast, output_root);
        defer allocator.free(reachable);
        for (reachable) |raw| {
            const index: ast_mod.NodeIndex = @fromBackingInt(@intCast(raw));
            const node = transformer.ast.getNode(index);
            if (node.tag != .import_declaration) continue;
            break :blk index;
        }
        return error.MissingSideEffectImport;
    };
    const output_import = transformer.ast.getNode(output_import_index);
    const import_extra = output_import.data.extra;
    const output_decl = module_parser.readImportDeclExtras(transformer.ast, import_extra);
    const original_import_node = transformer.ast.nodes.items[@backingInt(output_import_index)];
    transformer.ast.nodes.items[@backingInt(output_import_index)].span.end += 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(&transformer, output_root, snapshot));
    transformer.ast.nodes.items[@backingInt(output_import_index)] = original_import_node;

    const original_source_index = transformer.ast.extra_data.items[import_extra + 2];
    const type_import_source = blk: {
        for (transformer.ast.nodes.items[0..transformer.parser_node_count]) |node| {
            if (node.tag != .import_declaration) continue;
            const import_decl = module_parser.readImportDeclExtras(transformer.ast, node.data.extra);
            if (import_decl.is_type_only) break :blk @backingInt(import_decl.source);
        }
        return error.MissingDeclarationTypeImportSource;
    };
    transformer.ast.extra_data.items[import_extra + 2] = type_import_source;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(&transformer, output_root, snapshot));
    transformer.ast.extra_data.items[import_extra + 2] = original_source_index;

    const source_raw = @backingInt(output_decl.source);
    const original_source_node = transformer.ast.nodes.items[source_raw];
    transformer.ast.nodes.items[source_raw].data.string_ref.start += 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(&transformer, output_root, snapshot));
    transformer.ast.nodes.items[source_raw] = original_source_node;

    const original_attrs_start = transformer.ast.extra_data.items[import_extra + 4];
    const original_attrs_len = transformer.ast.extra_data.items[import_extra + 5];
    transformer.ast.extra_data.items[import_extra + 4] = std.math.maxInt(u32);
    transformer.ast.extra_data.items[import_extra + 5] = 0;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(&transformer, output_root, snapshot));
    transformer.ast.extra_data.items[import_extra + 4] = original_attrs_start;
    transformer.ast.extra_data.items[import_extra + 5] = original_attrs_len;

    transformer.ast.extra_data.items[import_extra + 5] = 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(&transformer, output_root, snapshot));
    transformer.ast.extra_data.items[import_extra + 5] = original_attrs_len;

    const original_phase = transformer.ast.extra_data.items[import_extra + 3];
    transformer.ast.extra_data.items[import_extra + 3] = @backingInt(module_parser.ImportPhase.defer_);
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(&transformer, output_root, snapshot));
    transformer.ast.extra_data.items[import_extra + 3] = original_phase;

    const original_specs_start = transformer.ast.extra_data.items[import_extra];
    const original_specs_len = transformer.ast.extra_data.items[import_extra + 1];
    transformer.ast.extra_data.items[import_extra] = 0;
    transformer.ast.extra_data.items[import_extra + 1] = 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(&transformer, output_root, snapshot));
    transformer.ast.extra_data.items[import_extra] = original_specs_start;
    transformer.ast.extra_data.items[import_extra + 1] = original_specs_len;

    const mutable_snapshot_declarations = @constCast(snapshot.declarations);
    const original_snapshot_span = mutable_snapshot_declarations[0].span;
    mutable_snapshot_declarations[0].span.end += 1;
    try std.testing.expect(!runtimeImportsHaveExactOutputIdentity(&transformer, output_root, snapshot));
    mutable_snapshot_declarations[0].span = original_snapshot_span;

    try std.testing.expect(runtimeImportsHaveExactOutputIdentity(&transformer, output_root, snapshot));
}

test "#6193 lenient typed using reuses exact transform graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "interface Resource { value: number; [Symbol.dispose](): void; [Symbol.asyncDispose](): Promise<void>; } " ++
        "function run(resource: Resource) { using local: Resource = resource; return local; } " ++
        "async function wait(resource: Resource) { await using local: Resource = resource; return local; }";
    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".unknown");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(parser.source_mode == .js_lenient);
    const facts = try collectAstFacts(allocator, &parser.ast);
    try std.testing.expect(facts.has_typescript_syntax);
    try std.testing.expect(!facts.has_lenient_unhandled_runtime_syntax);

    const minify: TranspileOptions = .{ .minify_identifiers = true };
    try std.testing.expect(canMangleWithTransformSemantic(minify, &parser));
    try std.testing.expect(canMangleWithTransformSemantic(.{
        .minify_identifiers = true,
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
    }, &parser));
}

test "#4819 standalone using locals choose final spellings from their SymbolIds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var result = try transpile(
        allocator,
        "var _stack = 1, _error = 2, _hasError = 3, _ = 4; " ++
            "function run(resource, nextResource) { " ++
            "{ using local = resource; } { using next = nextResource; } " ++
            "return [_stack, _error, _hasError, _]; }",
        "input.mjs",
        .{ .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer result.deinit(allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.code, "var _stack2 = []") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "var _stack22 = []") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "_error2 = void 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "_error22 = void 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "_hasError2 = false") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "_hasError22 = false") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "catch (_2)") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "__callDispose(_stack2, _error2, _hasError2)") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "__callDispose(_stack22, _error22, _hasError22)") != null);
}

test "#6003 using temps avoid names visible through statically known direct eval" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // Each source form evaluates to code that reads the corresponding generated
    // name, while the source has no literal spelling for that identifier.
    // A raw source scan therefore misses a binding that direct eval can read.
    const cases = [_]struct { eval_source: []const u8, name: []const u8, output_fragment: []const u8 }{
        .{ .eval_source = "eval('typeof \\\\u005fstack')", .name = "_stack", .output_fragment = "var _stack2 = []" },
        .{ .eval_source = "eval(\"typeof \\\\u005ferror\")", .name = "_error", .output_fragment = "_error2 = void 0" },
        .{ .eval_source = "eval('typeof ' + '\\\\u005fhasError')", .name = "_hasError", .output_fragment = "_hasError2 = false" },
        .{ .eval_source = "eval(('typeof \\\\u005f'))", .name = "_", .output_fragment = "catch (_2)" },
        .{ .eval_source = "eval(`typeof \\\\u005fstack`)", .name = "_stack", .output_fragment = "var _stack2 = []" },
        .{ .eval_source = "eval('typeof \\u005ferror')", .name = "_error", .output_fragment = "_error2 = void 0" },
        .{ .eval_source = "eval('typeof \\x5fhasError')", .name = "_hasError", .output_fragment = "_hasError2 = false" },
        .{ .eval_source = "eval('typeof ' + '\\\\u005f' + 'stack')", .name = "_stack", .output_fragment = "var _stack2 = []" },
        .{ .eval_source = "eval(`typeof ${'\\\\u005f'}error`)", .name = "_error", .output_fragment = "_error2 = void 0" },
        .{ .eval_source = "const source = 'typeof \\\\u005f'; eval(source)", .name = "_", .output_fragment = "catch (_2)" },
    };

    for (cases) |case| {
        const eval_source = case.eval_source;
        try std.testing.expect(std.mem.indexOf(u8, eval_source, case.name) == null);
        const source = try std.fmt.allocPrint(
            allocator,
            "function run(resource) {{ using item = resource; {s}; }}",
            .{eval_source},
        );
        var result = try transpile(
            allocator,
            source,
            "input.mjs",
            .{ .unsupported = TransformOptions.compat.fromESTarget(.es5) },
        );
        defer result.deinit(allocator);

        try std.testing.expect(std.mem.indexOf(u8, result.code, case.output_fragment) != null);
    }
}

test "#6003 using-created loop and export bindings avoid escaped eval names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { source: []const u8, output_fragment: []const u8 }{
        .{
            .source = "export function run(resources) { for (using item of resources) { return eval('typeof \\\\u005fusing'); } }",
            .output_fragment = "_using2",
        },
        .{
            .source = "using resource = {}; export default 1; eval('typeof \\\\u005fdefault');",
            .output_fragment = "_default2",
        },
    };

    for (cases) |case| {
        var result = try transpile(
            allocator,
            case.source,
            "input.mjs",
            .{ .unsupported = TransformOptions.compat.fromESTarget(.es5) },
        );
        defer result.deinit(allocator);

        try std.testing.expect(std.mem.indexOf(u8, result.code, case.output_fragment) != null);
    }
}

test "#6003 for-in helper bindings avoid escaped eval names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { source: []const u8, output_fragment: []const u8 }{
        .{
            .source = "function* run(value) { for (let key in value) { eval('typeof \\\\u005fkeys'); yield key; } }",
            .output_fragment = "_keys2",
        },
        .{
            .source = "function* run(value) { for (let key in value) { eval('typeof \\\\u005fidx'); yield key; } }",
            .output_fragment = "_idx2",
        },
    };
    for (cases) |case| {
        var result = try transpile(
            allocator,
            case.source,
            "input.mjs",
            .{ .unsupported = TransformOptions.compat.fromESTarget(.es5) },
        );
        defer result.deinit(allocator);
        try std.testing.expect(std.mem.indexOf(u8, result.code, case.output_fragment) != null);
    }
}

test "#6003 moved TLA default export avoids escaped eval-visible facade names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source = "await ready; export default 1; eval('typeof \\\\u005fdefault');";
    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".mjs");
    const program = try parser.parse();
    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
        .tla_module_awaited = true,
    });
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.current_scope = transformer.programScope();

    _ = try transformer.visitNode(program);
    var found_facade = false;
    for (transformer.ast.nodes.items) |node| {
        if (node.tag != .binding_identifier) continue;
        if (std.mem.eql(u8, transformer.ast.getText(node.data.string_ref), "_default2")) {
            found_facade = true;
            break;
        }
    }
    try std.testing.expect(found_facade);
}

test "#4819 nested top-level using blocks register distinct exact temp identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        "const RLong = (nLong, log) => ({ [Symbol.dispose]() { log.push('d' + nLong); } });\n" ++
        "const log = [];\n" ++
        "{ using aLong = RLong(1, log); { using bLong = RLong(2, log); log.push('inner'); } log.push('outer'); }\n" ++
        "console.log(log.join());\n";
    var result = try transpile(
        allocator,
        source,
        "input.mjs",
        .{ .unsupported = TransformOptions.compat.fromESTarget(.es5) },
    );
    defer result.deinit(allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.code, "var _stack = []") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "var _stack2 = []") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "__callDispose(_stack, _error, _hasError)") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "__callDispose(_stack2, _error2, _hasError2)") != null);
}

test "#4819 ten hostile using-owner shapes keep generated temps unique" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixtures = [_][]const u8{
        "{ using a = one; { using b = two; } }",
        "{ using a = one; } { using b = two; }",
        "if (flag) { using a = one; } else { using b = two; }",
        "try { using a = one; } finally { using b = two; }",
        "switch (value) { case 0: { using a = one; break; } default: { using b = two; } }",
        "function run() { { using a = one; } { using b = two; } }",
        "const run = function() { { using a = one; } { using b = two; } };",
        "const run = () => { { using a = one; } { using b = two; } };",
        "while (flag) { { using a = one; } { using b = two; } break; }",
        "class C { method() { { using a = one; } { using b = two; } } }",
    };

    for (fixtures) |fixture| {
        const source = try std.fmt.allocPrint(allocator, "const one = {{}}, two = {{}}; {s}", .{fixture});
        var result = try transpile(
            allocator,
            source,
            "input.mjs",
            .{ .unsupported = TransformOptions.compat.fromESTarget(.es5) },
        );
        defer result.deinit(allocator);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "var _stack = []") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "var _stack2 = []") != null);
    }
}

test "#4819 using temp codegen detects ten corrupted SymbolId table entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        "const RLong = (nLong, log) => ({ [Symbol.dispose]() { log.push('d' + nLong); } });\n" ++
        "const log = [];\n" ++
        "{ using aLong = RLong(1, log); { using bLong = RLong(2, log); log.push('inner'); } log.push('outer'); }\n" ++
        "console.log(log.join());\n";
    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".mjs");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
        .defer_runtime_helper_name_resolution = true,
    });
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.semantic_edit_enabled = true;

    const root = try transformer.transform();
    if (try transformer.finishSemanticEdit()) |edited| analyzer.applyEdit(edited);

    var names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    var generated_ids: [5]u32 = undefined;
    var generated_count: usize = 0;
    for (analyzer.symbols.items, 0..) |symbol, raw_id| {
        if (symbol.synthetic_kind != .standalone_temp_binding) continue;
        const id: u32 = @intCast(raw_id);
        try names.put(allocator, id, try std.fmt.allocPrint(allocator, "__using_sid_{d}", .{id}));
        if (generated_count < generated_ids.len) {
            generated_ids[generated_count] = id;
            generated_count += 1;
        }
    }
    try std.testing.expectEqual(generated_ids.len, generated_count);

    const generate = struct {
        fn code(
            alloc: std.mem.Allocator,
            ast: *Ast,
            program: ast_mod.NodeIndex,
            semantic: *const SemanticAnalyzer,
            ids: []const ?u32,
            overrides: *const std.AutoHashMapUnmanaged(u32, []const u8),
        ) ![]const u8 {
            var codegen = Codegen.initWithOptions(alloc, ast, .{
                .minify_whitespace = true,
                .semantic_symbol_ids = ids,
                .semantic_symbols = semantic.symbols.items,
                .semantic_scope_maps = semantic.scope_maps.items,
                .generated_iife_scope_owner_map = &semantic.scope_owner_map,
                .semantic_symbol_name_overrides = overrides,
            });
            defer codegen.deinit();
            return alloc.dupe(u8, try codegen.generate(program));
        }
    }.code;

    const expected = try generate(allocator, transformer.ast, root, &analyzer, analyzer.symbol_ids.items, &names);
    for (generated_ids) |id| {
        const expected_name = names.get(id) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, expected, expected_name) != null);
    }

    const Mutation = struct { node: u32, symbol_id: ?u32 };
    var bindings: [5]u32 = undefined;
    var references: [5]u32 = undefined;
    for (generated_ids, 0..) |id, i| {
        var found_binding = false;
        var found_reference = false;
        for (transformer.ast.nodes.items, 0..) |node, raw_node| {
            if (raw_node >= analyzer.symbol_ids.items.len or analyzer.symbol_ids.items[raw_node] != id) continue;
            if (!found_binding and node.tag == .binding_identifier) {
                bindings[i] = @intCast(raw_node);
                found_binding = true;
            }
            if (!found_reference and (node.tag == .identifier_reference or node.tag == .assignment_target_identifier)) {
                references[i] = @intCast(raw_node);
                found_reference = true;
            }
            if (found_binding and found_reference) break;
        }
        try std.testing.expect(found_binding and found_reference);
    }

    var mutations: [10]Mutation = undefined;
    for (0..5) |i| {
        mutations[i] = .{ .node = bindings[i], .symbol_id = null };
        mutations[i + 5] = .{ .node = references[i], .symbol_id = generated_ids[(i + 1) % generated_ids.len] };
    }
    var detected: usize = 0;
    for (mutations) |mutation| {
        const mutant_ids = try allocator.dupe(?u32, analyzer.symbol_ids.items);
        mutant_ids[mutation.node] = mutation.symbol_id;
        const mutant = try generate(allocator, transformer.ast, root, &analyzer, mutant_ids, &names);
        try std.testing.expect(!std.mem.eql(u8, expected, mutant));
        detected += 1;
    }
    try std.testing.expectEqual(mutations.len, detected);
}

test "#4819 standalone mangling names namespace IIFE parameters from their SymbolIds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);

    // So many names that `hot` gets a longer one. The namespace parameter has a
    // name of its own from its SymbolId, so it cannot capture `hot`.
    for (0..1841) |i| {
        const declaration = try std.fmt.allocPrint(allocator, "const v{d} = {d}; void v{d};\n", .{ i, i, i });
        try source.appendSlice(allocator, declaration);
    }
    try source.appendSlice(
        allocator,
        "const hot = 42;\n" ++
            "namespace N { export function read() { return hot; } }\n" ++
            "if (N.read() !== 42) throw new Error('namespace capture');\n",
    );

    var result = try transpile(allocator, source.items, "input.ts", .{ .minify_identifiers = true });
    defer result.deinit(allocator);
    const end = std.mem.lastIndexOf(u8, result.code, " = 42;").?;
    const hot = result.code[std.mem.lastIndexOfScalar(u8, result.code[0..end], ' ').? + 1 .. end];
    try std.testing.expect(!std.mem.eql(u8, hot, "hot"));
    const read = try std.fmt.allocPrint(allocator, "return {s};", .{hot});
    const parameter = try std.fmt.allocPrint(allocator, "({s}) ", .{hot});
    try std.testing.expect(std.mem.indexOf(u8, result.code[end..], read) != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code[end..], parameter) == null);
}

test "#4819 TypeScript JSX lowering reuses the transform graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const automatic: TranspileOptions = .{ .minify_identifiers = true, .jsx_runtime = .automatic };
    const automatic_source = "const _jsx = 1, _jsxs = 2, _Fragment = 3; " ++
        "export function View() { return <><div value={_jsx} /><span>{_jsxs + _Fragment}</span></>; }";

    var automatic_scanner = try Scanner.init(allocator, automatic_source);
    var automatic_parser = Parser.init(allocator, &automatic_scanner);
    automatic_parser.configureFromExtension(".tsx");
    _ = try automatic_parser.parse();
    try std.testing.expect(automatic_parser.ast.has_jsx);
    try std.testing.expectEqual(@as(usize, 0), automatic_parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(automatic, &automatic_parser));

    var automatic_result = try transpile(allocator, automatic_source, "input.tsx", automatic);
    defer automatic_result.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, automatic_result.code, "react/jsx-runtime") != null);
    var automatic_output_scanner = try Scanner.init(allocator, automatic_result.code);
    var automatic_output_parser = Parser.init(allocator, &automatic_output_scanner);
    automatic_output_parser.configureFromExtension(".mjs");
    _ = try automatic_output_parser.parse();
    var automatic_output_analyzer = SemanticAnalyzer.init(allocator, &automatic_output_parser.ast);
    automatic_output_analyzer.is_module = true;
    try automatic_output_analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), automatic_output_analyzer.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), automatic_output_analyzer.unresolved_references.count());

    const classic: TranspileOptions = .{
        .minify_identifiers = true,
        .jsx_runtime = .classic,
        .jsx_factory = "h",
        .jsx_fragment = "Frag",
        .unsupported = TransformOptions.compat.fromESTarget(.es5),
    };
    const classic_source = "const h = (type, props) => ({ type, props }), Frag = {}; " ++
        "export const View = () => <><div /></>;";
    var classic_scanner = try Scanner.init(allocator, classic_source);
    var classic_parser = Parser.init(allocator, &classic_scanner);
    classic_parser.configureFromExtension(".tsx");
    _ = try classic_parser.parse();
    try std.testing.expect(classic_parser.ast.has_jsx);
    try std.testing.expect(canMangleWithTransformSemantic(classic, &classic_parser));

    var classic_result = try transpile(allocator, classic_source, "input.tsx", classic);
    defer classic_result.deinit(allocator);
    var classic_output_scanner = try Scanner.init(allocator, classic_result.code);
    var classic_output_parser = Parser.init(allocator, &classic_output_scanner);
    classic_output_parser.configureFromExtension(".mjs");
    _ = try classic_output_parser.parse();
    var classic_output_analyzer = SemanticAnalyzer.init(allocator, &classic_output_parser.ast);
    classic_output_analyzer.is_module = true;
    try classic_output_analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), classic_output_analyzer.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), classic_output_analyzer.unresolved_references.count());
}

test "#4819 Flow match, enum, classes, private fields, and accessors reuse the transform graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const minify: TranspileOptions = .{ .minify_identifiers = true };

    var scanner = try Scanner.init(allocator, "// @flow\ntype Alias = number; const value: Alias = 1;");
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".js");
    _ = try parser.parse();
    try std.testing.expect(parser.is_flow);
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &parser));

    const runtime_sources = [_]struct { source: []const u8, path: []const u8, tag: ast_mod.Node.Tag }{
        .{ .source = "// @flow\nenum Color { Red }", .path = ".js", .tag = .flow_enum_declaration },
        .{ .source = "// @flow\nfunction classify(value) { return match (value) { 1 => 'one', _ => 'other' }; }", .path = ".js", .tag = .conditional_expression },
        .{ .source = "// @flow\ncomponent Card(ref?: mixed, ...props: { label?: string }) { return null; }", .path = ".js", .tag = .flow_component_wrapper },
        .{ .source = "// @flow\nclass Box { read(value: number): number { return value; } }", .path = ".js", .tag = .class_declaration },
        .{ .source = "// @flow\nclass Vault { #value: number = 0; read(value: number) { this.#value = value; return this.#value; } }", .path = ".js", .tag = .private_field_expression },
        .{ .source = "// @flow\nclass Counter { accessor value: number = 0; add(value: number) { this.value += value; return this.value; } }", .path = ".js", .tag = .accessor_property },
        .{ .source = "// @flow\nfunction dec(value, context) { return value; } @dec class Box { @dec read(input) { return input; } }", .path = ".js", .tag = .decorator },
    };
    for (runtime_sources) |item| {
        var runtime_scanner = try Scanner.init(allocator, item.source);
        var runtime_parser = Parser.init(allocator, &runtime_scanner);
        runtime_parser.configureFromExtension(item.path);
        _ = try runtime_parser.parse();
        try std.testing.expect(runtime_parser.is_flow);
        try std.testing.expectEqual(@as(usize, 0), runtime_parser.errors.items.len);
        var has_runtime_tag = false;
        for (runtime_parser.ast.nodes.items) |node| {
            if (node.tag == item.tag) has_runtime_tag = true;
        }
        try std.testing.expect(has_runtime_tag);
        try std.testing.expectEqual(
            item.tag == .conditional_expression or
                item.tag == .flow_enum_declaration or
                item.tag == .flow_component_wrapper or
                item.tag == .class_declaration or
                item.tag == .private_field_expression or
                item.tag == .accessor_property or
                item.tag == .decorator,
            canMangleWithTransformSemantic(minify, &runtime_parser),
        );
    }

    var jsx_scanner = try Scanner.init(allocator, "// @flow\nconst view = <div />;");
    var jsx_parser = Parser.init(allocator, &jsx_scanner);
    jsx_parser.configureFromExtension(".jsx");
    _ = try jsx_parser.parse();
    try std.testing.expect(jsx_parser.is_flow);
    try std.testing.expect(jsx_parser.ast.has_jsx);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &jsx_parser));

    var flow_component_jsx_scanner = try Scanner.init(allocator, "// @flow\ncomponent Card(ref?: mixed, ...props: { label?: string }) { return <div />; }");
    var flow_component_jsx_parser = Parser.init(allocator, &flow_component_jsx_scanner);
    flow_component_jsx_parser.configureFromExtension(".jsx");
    _ = try flow_component_jsx_parser.parse();
    try std.testing.expect(flow_component_jsx_parser.is_flow);
    try std.testing.expect(flow_component_jsx_parser.ast.has_jsx);
    try std.testing.expect(canMangleWithTransformSemantic(minify, &flow_component_jsx_parser));
}

test "#4819 Flow component and JSX lowering retain generated and source identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const options: TranspileOptions = .{ .flow = true, .minify_identifiers = true, .jsx_runtime = .automatic };
    const source = "// @flow\nimport React from 'react'; " ++
        "export component View(ref?: mixed, value: number, ...props: { label?: string }) { " ++
        "return <><div value={value + _jsx + _jsxs + _Fragment + View_withRef} />{props.label}</>; } " ++
        "const _jsx = 1, _jsxs = 2, _Fragment = 3, View_withRef = 4;";

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".jsx");
    _ = try parser.parse();
    try std.testing.expect(parser.is_flow);
    try std.testing.expect(parser.ast.has_jsx);
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(options, &parser));

    var result = try transpile(allocator, source, "input.jsx", options);
    defer result.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "React.forwardRef") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "react/jsx-runtime") != null);

    var output_scanner = try Scanner.init(allocator, result.code);
    var output_parser = Parser.init(allocator, &output_scanner);
    output_parser.configureFromExtension(".mjs");
    _ = try output_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), output_parser.errors.items.len);
    var output_analyzer = SemanticAnalyzer.init(allocator, &output_parser.ast);
    output_analyzer.is_module = true;
    try output_analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), output_analyzer.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), output_analyzer.unresolved_references.count());

    // The `forwardRef` argument must resolve to the generated helper function,
    // not to the colliding source binding `View_withRef`.
    var helper_symbol: ?u32 = null;
    var forward_ref_argument_symbol: ?u32 = null;
    for (output_parser.ast.nodes.items) |node| {
        if (node.tag == .function_declaration) {
            const name_raw = output_parser.ast.extra_data.items[node.data.extra + ast_mod.FunctionExtra.name];
            const name_index: usize = name_raw;
            if (name_index < output_analyzer.symbol_ids.items.len)
                helper_symbol = output_analyzer.symbol_ids.items[name_index];
        }
        if (node.tag != .call_expression) continue;
        const call_extra = node.data.extra;
        if (call_extra + 2 >= output_parser.ast.extra_data.items.len) continue;
        const callee: ast_mod.NodeIndex = @fromBackingInt(@intCast(output_parser.ast.extra_data.items[call_extra]));
        if (callee.isNone() or output_parser.ast.getNode(callee).tag != .static_member_expression) continue;
        const member_extra = output_parser.ast.getNode(callee).data.extra;
        if (member_extra + 1 >= output_parser.ast.extra_data.items.len) continue;
        const property: ast_mod.NodeIndex = @fromBackingInt(@intCast(output_parser.ast.extra_data.items[member_extra + 1]));
        if (property.isNone() or !std.mem.eql(u8, output_parser.ast.getText(output_parser.ast.getNode(property).span), "forwardRef")) continue;
        const args_start = output_parser.ast.extra_data.items[call_extra + 1];
        const args_len = output_parser.ast.extra_data.items[call_extra + 2];
        if (args_len != 1 or args_start >= output_parser.ast.extra_data.items.len) continue;
        const argument: ast_mod.NodeIndex = @fromBackingInt(@intCast(output_parser.ast.extra_data.items[args_start]));
        const argument_raw = @backingInt(argument);
        if (argument_raw < output_analyzer.symbol_ids.items.len)
            forward_ref_argument_symbol = output_analyzer.symbol_ids.items[argument_raw];
    }
    try std.testing.expect(helper_symbol != null);
    try std.testing.expect(forward_ref_argument_symbol != null);
    try std.testing.expectEqual(helper_symbol, forward_ref_argument_symbol);

    var source_collision_symbol: ?u32 = null;
    for (output_parser.ast.nodes.items) |node| {
        if (node.tag != .variable_declarator) continue;
        const extra = node.data.extra;
        if (extra + 2 >= output_parser.ast.extra_data.items.len) continue;
        const binding: ast_mod.NodeIndex = @fromBackingInt(@intCast(output_parser.ast.extra_data.items[extra]));
        const initializer: ast_mod.NodeIndex = @fromBackingInt(@intCast(output_parser.ast.extra_data.items[extra + 2]));
        if (binding.isNone() or initializer.isNone()) continue;
        const value = output_parser.ast.getNode(initializer);
        if (value.tag != .numeric_literal or !std.mem.eql(u8, output_parser.ast.getText(value.span), "4")) continue;
        const binding_raw = @backingInt(binding);
        if (binding_raw < output_analyzer.symbol_ids.items.len)
            source_collision_symbol = output_analyzer.symbol_ids.items[binding_raw];
    }
    try std.testing.expect(source_collision_symbol != null);
    try std.testing.expect(source_collision_symbol.? != helper_symbol.?);
    var source_collision_reads: usize = 0;
    for (output_parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .identifier_reference or raw >= output_analyzer.symbol_ids.items.len) continue;
        if (output_analyzer.symbol_ids.items[raw] == source_collision_symbol) source_collision_reads += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), source_collision_reads);
}

test "#4819 Flow ref-component helper is finalized through its exact SymbolId" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        \\// @flow
        \\const View_withRef = 'source';
        \\const React = { forwardRef: (fn) => fn };
        \\component View(ref?: mixed, ...props: { label?: string }) { return props.label; }
    ;

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".js");
    _ = try parser.parse();
    try std.testing.expect(parser.is_flow);
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_module = true;
    analyzer.is_flow = true;
    try analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), analyzer.errors.items.len);

    var transformer = try Transformer.init(allocator, &parser.ast, .{
        .defer_runtime_helper_name_resolution = true,
        .jsx_filename = "/src/input.js",
    });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;

    _ = try transformer.transform();
    const edited = (try transformer.finishSemanticEdit()).?;
    const SyntheticKind = @import("semantic/symbol.zig").SyntheticKind;
    const SymbolKind = @import("semantic/symbol.zig").SymbolKind;
    var helper_id: ?u32 = null;
    var source_collision_id: ?u32 = null;
    for (edited.symbols.items, 0..) |symbol, raw_id| {
        if (symbol.synthetic_kind == .standalone_generated_binding) helper_id = @intCast(raw_id);
        if (symbol.kind == .variable_const and
            std.mem.eql(u8, transformer.ast.getText(symbol.name), "View_withRef"))
        {
            source_collision_id = @intCast(raw_id);
        }
    }
    const helper = helper_id orelse return error.MissingFlowComponentHelperSymbol;
    const helper_symbol = edited.symbols.items[helper];
    try std.testing.expectEqual(SymbolKind.function_decl, helper_symbol.kind);
    try std.testing.expectEqual(@as(?SyntheticKind, .standalone_generated_binding), helper_symbol.synthetic_kind);
    try std.testing.expect(source_collision_id != null);
    try std.testing.expect(source_collision_id.? != helper);
    try std.testing.expectEqualStrings("View_withRef2", helper_symbol.synthetic_name);
    try std.testing.expectEqualStrings(
        "View_withRef",
        transformer.late_output_name_bases.get(helper_symbol.synthetic_name) orelse return error.MissingFlowComponentHelperOutputNameBase,
    );

    var binding_count: usize = 0;
    var read_count: usize = 0;
    var reference_count: usize = 0;
    for (transformer.ast.nodes.items, 0..) |node, raw_node| {
        if (node.tag != .binding_identifier or raw_node >= edited.symbol_ids.len) continue;
        if (edited.symbol_ids[raw_node] == helper) binding_count += 1;
    }
    for (edited.references) |reference| {
        if (@backingInt(reference.symbol_id) != helper) continue;
        reference_count += 1;
        if (reference.flags.read) read_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), binding_count);
    try std.testing.expect(reference_count > 0);
    try std.testing.expect(read_count > 0);
}

test "#4819 Flow ref-component standalone output applies the helper SymbolId name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        \\// @flow
        \\const View_withRef = 'source';
        \\const React = { forwardRef: (fn) => fn };
        \\component View(ref?: mixed, ...props: { label?: string }) { return props.label; }
    ;
    var result = try transpile(allocator, source, "/src/input.js", .{ .flow = true });
    defer result.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "function View_withRef2") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "React.forwardRef(View_withRef2)") != null);

    var output_scanner = try Scanner.init(allocator, result.code);
    var output_parser = Parser.init(allocator, &output_scanner);
    output_parser.configureFromExtension(".mjs");
    _ = try output_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), output_parser.errors.items.len);
    var output_analyzer = SemanticAnalyzer.init(allocator, &output_parser.ast);
    output_analyzer.is_module = true;
    try output_analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), output_analyzer.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), output_analyzer.unresolved_references.count());
}

test "#4819 Flow ref-component helper keeps direct-eval candidate names reserved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        \\// @flow
        \\const View_withRef = 'source';
        \\const React = { forwardRef: (fn) => fn };
        \\component View(ref?: mixed, ...props: { label?: string }) { eval('View_withRef2'); return props.label; }
    ;
    var result = try transpile(allocator, source, "/src/input.js", .{ .flow = true });
    defer result.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "function View_withRef3") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "React.forwardRef(View_withRef3)") != null);
}

test "#4819 Flow component and JSX lowering retain graph in classic runtime" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const options: TranspileOptions = .{
        .flow = true,
        .minify_identifiers = true,
        .jsx_runtime = .classic,
    };
    const source = "// @flow\nimport React from 'react'; " ++
        "export component View(ref?: mixed, value: number, ...props: { label?: string }) { " ++
        "return <div>{value + View_withRef + (props.label ? 1 : 0)}</div>; } " ++
        "const View_withRef = 4;";

    var result = try transpile(allocator, source, "input.jsx", options);
    defer result.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "React.forwardRef") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "React.createElement") != null);

    var output_scanner = try Scanner.init(allocator, result.code);
    var output_parser = Parser.init(allocator, &output_scanner);
    output_parser.configureFromExtension(".mjs");
    _ = try output_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), output_parser.errors.items.len);
    var output_analyzer = SemanticAnalyzer.init(allocator, &output_parser.ast);
    output_analyzer.is_module = true;
    try output_analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), output_analyzer.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), output_analyzer.unresolved_references.count());
}

test "#4819 Flow JSX lowering reuses the transform graph without a component wrapper" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const options: TranspileOptions = .{ .flow = true, .minify_identifiers = true, .jsx_runtime = .automatic };
    const source = "// @flow\nconst _jsx = 1, _jsxs = 2, _Fragment = 3; " ++
        "export function View(props: { value: number }) { return <><div value={_jsx} /><span>{_jsxs + _Fragment + props.value}</span></>; }";

    var scanner = try Scanner.init(allocator, source);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".jsx");
    _ = try parser.parse();
    try std.testing.expect(parser.is_flow);
    try std.testing.expect(parser.ast.has_jsx);
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(canMangleWithTransformSemantic(options, &parser));

    var result = try transpile(allocator, source, "input.jsx", options);
    defer result.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "react/jsx-runtime") != null);

    var output_scanner = try Scanner.init(allocator, result.code);
    var output_parser = Parser.init(allocator, &output_scanner);
    output_parser.configureFromExtension(".mjs");
    _ = try output_parser.parse();
    try std.testing.expectEqual(@as(usize, 0), output_parser.errors.items.len);
    var output_analyzer = SemanticAnalyzer.init(allocator, &output_parser.ast);
    output_analyzer.is_module = true;
    try output_analyzer.analyze();
    try std.testing.expectEqual(@as(usize, 0), output_analyzer.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), output_analyzer.unresolved_references.count());
}

/// fast 와 full 양쪽 경로의 출력이 expected 와 일치하는지 검증. parity 만으로는
/// 둘이 *동일하게 잘못된* 출력을 내도 통과해버리므로, expected ground truth (Babel
/// preset-typescript 출력 기반) 도 함께 확정.
fn expectTranspileOutput(
    source: []const u8,
    expected: []const u8,
    file_path: []const u8,
    options: TranspileOptions,
) !void {
    var fast = try transpileWithCallbackInternal(
        std.testing.allocator,
        source,
        file_path,
        options,
        null,
        false,
    );
    defer fast.deinit(std.testing.allocator);

    var full = try transpileWithCallbackInternal(
        std.testing.allocator,
        source,
        file_path,
        options,
        null,
        true,
    );
    defer full.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(expected, fast.code);
    try std.testing.expectEqualStrings(expected, full.code);
}

fn expectFastFullParity(
    expected: SemanticRequirement,
    source: []const u8,
    file_path: []const u8,
    options: TranspileOptions,
) !void {
    const plan = try testTransformPlan(source, file_path, options);
    try std.testing.expectEqual(expected, plan.semantic);

    var fast = try transpileWithCallbackInternal(
        std.testing.allocator,
        source,
        file_path,
        options,
        null,
        false,
    );
    defer fast.deinit(std.testing.allocator);

    var full = try transpileWithCallbackInternal(
        std.testing.allocator,
        source,
        file_path,
        options,
        null,
        true,
    );
    defer full.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(full.code, fast.code);
    try std.testing.expectEqual(full.has_helpers, fast.has_helpers);
    try std.testing.expectEqual(@as(usize, 0), fast.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 0), full.diagnostics.len);
}

test "deep left-assoc binary chain does not overflow the stack (#4123)" {
    // `0 + 1 + 2 + … (N항)` 은 N-deep 좌편향 BinaryExpression 트리. 재귀 visitor
    // (semantic visitNode / transformer visitBinaryNode / codegen emitBinary)가 이 깊이에서
    // 스택 오버플로우했다(#4123, depth ~5000 에서 SIGSEGV). 좌 스파인 반복 평탄화 후 정상 처리.
    const n: usize = 20000; // pre-fix 크래시 임계(~4000-5000) 를 넉넉히 초과.
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(std.testing.allocator);
    try src.appendSlice(std.testing.allocator, "const x = 0");
    var buf: [24]u8 = undefined;
    var i: usize = 1;
    while (i < n) : (i += 1) {
        try src.appendSlice(std.testing.allocator, try std.fmt.bufPrint(&buf, " + {d}", .{i}));
    }
    try src.appendSlice(std.testing.allocator, ";\n");

    // full=true 로 semantic 경로(#3)까지 포함해 세 site 모두 거친다.
    var result = try transpileWithCallbackInternal(
        std.testing.allocator,
        src.items,
        "input.js",
        .{},
        null,
        true,
    );
    defer result.deinit(std.testing.allocator);

    // 크래시 없이 도달 + 진단 0 + 출력이 모든 `+`(N-1 개)를 보존(codegen 정확성).
    try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    try std.testing.expectEqual(n - 1, std.mem.count(u8, result.code, "+"));
}

test "deep binary chain with minify does not overflow (#4123 flag-gated walkers)" {
    // `const x = a + a + … (N항)` (a=immutable const, x single-use) 를 minify_syntax 로 처리하면
    // single-use inline 판정이 `allInnerReferencesImmutable` 로 깊은 체인을 순회한다(주 커버 대상).
    // 재귀판이면 여기서 스택 오버플로우(#4123). 반복(walkPreorderIterative) 변환 후 정상.
    // (decrementRefs/containsDirectEval/hasTopLevelAwait 의 깊은-체인 비크래시는 CLI e2e 로 확인.)
    const n: usize = 20000;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(std.testing.allocator);
    try src.appendSlice(std.testing.allocator, "const a = 1;\nconst x = a");
    var i: usize = 1;
    while (i < n) : (i += 1) try src.appendSlice(std.testing.allocator, " + a");
    try src.appendSlice(std.testing.allocator, ";\nconsole.log(x);\n");

    var result = try transpileWithCallbackInternal(
        std.testing.allocator,
        src.items,
        "input.js",
        .{ .minify_syntax = true },
        null,
        true,
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
}

test "deep chain under named-import binding-lite shadow scan does not overflow (#4123 PR-2c)" {
    // `.ts` + named import → fast-path 의 buildTransformPlan 이 hasUnsupportedNamedImportLocalBindingShadow
    // → scanForUnsupportedBindingLiteShadow ↔ scanChildrenForUnsupportedBindingLiteShadow 로 top-level
    // 식을 순회한다. 깊은 좌결합 체인(`a + a + …`)이 그 generic descent 를 N-deep **상호재귀**시켜
    // SIGSEGV 였다(#4123, named-import + 수만 항 실측). 반복 worklist 변환 후 정상 — shadow 없으니
    // plan 은 `.bindings` 로 해소돼야 한다(크래시 없이 도달했다는 증거). fast_path_disabled=false 로
    // 호출해야 이 스캔 경로를 탄다(true 면 buildTransformPlan 이 즉시 .full 반환하고 스캔 skip).
    const n: usize = 20000; // pre-fix 크래시 임계(수천 항)를 넉넉히 초과.
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(std.testing.allocator);
    try src.appendSlice(std.testing.allocator, "import { Foo, Bar } from \"./m\";\nconst a = 1;\nconst r = a");
    var i: usize = 1;
    while (i < n) : (i += 1) try src.appendSlice(std.testing.allocator, " + a");
    try src.appendSlice(std.testing.allocator, ";\nFoo();\nBar(r);\n");

    const plan = try testTransformPlan(src.items, "input.ts", .{});
    try std.testing.expectEqual(SemanticRequirement.bindings, plan.semantic);
    try std.testing.expectEqual(SemanticPlanReason.named_import_binding_elision, plan.reason);
}

test "deep chain using named import does not overflow value-use marking (#4123 PR-2c)" {
    // semantic=.bindings 경로(named-import elision)는 markBindingLiteValueUses 로 import 사용처를
    // 마킹하며 식 전체를 순회한다(generic descent = 같은 value_context 로 자식 재귀). import 를 깊은
    // 좌결합 체인에서 쓰면 N-deep 재귀 → SIGSEGV 였다(#4123). switch 본체를 per-node 함수로 추출 후
    // generic 노드만 worklist 로 평탄화해 해소. fast_path_disabled=false 로 호출해 .bindings 실행
    // 경로(markBindingLiteValueUses)를 탄다. Foo 가 쓰이므로 import 는 보존(elision 안 됨).
    const n: usize = 20000;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(std.testing.allocator);
    try src.appendSlice(std.testing.allocator, "import { Foo } from \"./m\";\nexport const r = Foo");
    var i: usize = 1;
    while (i < n) : (i += 1) try src.appendSlice(std.testing.allocator, " + Foo");
    try src.appendSlice(std.testing.allocator, ";\n");

    var result = try transpileWithCallbackInternal(
        std.testing.allocator,
        src.items,
        "input.ts",
        .{},
        null,
        false, // fast-path enabled → .bindings 경로(markBindingLiteValueUses) 실행
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "Foo") != null);
}

test "TransformPlan: simple TypeScript strip skips semantic" {
    const plan = try testTransformPlan(
        "export const x: number = 1;\nexport function f(v: string): string { return v; }\ninterface Foo { x: number }\ntype Bar = string;\n",
        "input.ts",
        .{},
    );

    try std.testing.expectEqual(SemanticRequirement.none, plan.semantic);
    try std.testing.expectEqual(SemanticPlanReason.simple_ts_strip, plan.reason);
    try std.testing.expect(plan.strip_types_only);
}

test "TransformPlan: runtime-sensitive syntax keeps full semantic" {
    const cases = [_]struct {
        source: []const u8,
        reason: SemanticPlanReason,
    }{
        .{ .source = "enum Color { Red }\n", .reason = .ast_requires_runtime_transform },
        .{ .source = "namespace N { export const x = 1 }\n", .reason = .ast_requires_runtime_transform },
        .{ .source = "class C { #x = 1 }\n", .reason = .ast_requires_runtime_transform },
    };

    for (cases) |case| {
        const plan = try testTransformPlan(case.source, "input.ts", .{});
        try std.testing.expectEqual(SemanticRequirement.full, plan.semantic);
        try std.testing.expectEqual(case.reason, plan.reason);
    }
}

test "TransformPlan: Flow source is classified before generic non-TS source" {
    const flow_plan = try testTransformPlan("// @flow\nconst value: string = 'x';\n", "input.js", .{ .flow = true });
    try std.testing.expectEqual(SemanticRequirement.full, flow_plan.semantic);
    try std.testing.expectEqual(SemanticPlanReason.flow_source, flow_plan.reason);

    const js_plan = try testTransformPlan("const value = 1;\n", "input.js", .{});
    try std.testing.expectEqual(SemanticRequirement.full, js_plan.semantic);
    try std.testing.expectEqual(SemanticPlanReason.non_ts_source, js_plan.reason);
}

test "TransformPlan: named import TypeScript strip uses binding-lite semantic" {
    const plan = try testTransformPlan(
        "import { type A, B } from './bar';\nexport const x: A = B();\n",
        "input.ts",
        .{},
    );

    try std.testing.expectEqual(SemanticRequirement.bindings, plan.semantic);
    try std.testing.expectEqual(SemanticPlanReason.named_import_binding_elision, plan.reason);
    try std.testing.expect(plan.strip_types_only);
}

test "TransformPlan: scope-local named import shadows stay on binding-lite route" {
    const cases = [_]struct {
        name: []const u8,
        source: []const u8,
    }{
        .{
            .name = "block lexical shadow with outer value use",
            .source =
            \\import { Foo } from "./lib";
            \\{ const Foo = 1; Foo; }
            \\Foo();
            ,
        },
        .{
            .name = "catch binding shadow with try body value use",
            .source =
            \\import { Foo } from "./lib";
            \\try { Foo(); } catch (Foo) { Foo; }
            ,
        },
        .{
            .name = "nested block shadow with outer value use",
            .source =
            \\import { Foo } from "./lib";
            \\{
            \\  { const Foo = 1; Foo; }
            \\  Foo();
            \\}
            ,
        },
        .{
            .name = "block lexical shadow covers earlier references in the same block",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\{
            \\  Foo;
            \\  const Foo = Bar();
            \\}
            \\Foo();
            ,
        },
        .{
            .name = "function var shadow with outer value use",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\function f() { var Foo = Bar(); return Foo; }
            \\Foo();
            ,
        },
        .{
            .name = "function block var shadow stays function scoped",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\function f() {
            \\  if (ok) { var Foo = Bar(); }
            \\  return Foo;
            \\}
            \\Foo();
            ,
        },
        .{
            .name = "named function expression self-name shadows import locally",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\const fn = function Foo() { return Foo; };
            \\Foo();
            \\Bar();
            ,
        },
        .{
            .name = "named function expression self-name shadows parameter default",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\const fn = function Foo(value = Foo) { return value; };
            \\Bar();
            ,
        },
    };

    for (cases) |case| {
        const plan = try testTransformPlan(case.source, "input.ts", .{});
        std.testing.expectEqual(SemanticRequirement.bindings, plan.semantic) catch |err| {
            std.debug.print("scope-local route failed for case '{s}', reason={s}\n", .{ case.name, @tagName(plan.reason) });
            return err;
        };
    }
}

test "TransformPlan: ambiguous or overflowing named import shadows keep full semantic" {
    const top_level = try testTransformPlan(
        "import { Foo } from './x';\nconst Foo = 1;\nexport { Foo };\n",
        "input.ts",
        .{},
    );
    try std.testing.expectEqual(SemanticRequirement.full, top_level.semantic);
    try std.testing.expectEqual(SemanticPlanReason.binding_shadow_requires_full_semantic, top_level.reason);

    const top_level_block_var_shadow = try testTransformPlan(
        "import { Foo } from './x';\n{ var Foo = 1; }\nFoo();\n",
        "input.ts",
        .{},
    );
    try std.testing.expectEqual(SemanticRequirement.full, top_level_block_var_shadow.semantic);
    try std.testing.expectEqual(SemanticPlanReason.binding_shadow_requires_full_semantic, top_level_block_var_shadow.reason);

    const function_decl_shadow = try testTransformPlan(
        "import { Foo } from './x';\nfunction outer() { function Foo() {} return Foo; }\n",
        "input.ts",
        .{},
    );
    try std.testing.expectEqual(SemanticRequirement.full, function_decl_shadow.semantic);
    try std.testing.expectEqual(SemanticPlanReason.binding_shadow_requires_full_semantic, function_decl_shadow.reason);

    const function_var_shadow = try testTransformPlan(
        "import { Foo } from './x';\nfunction f() { var Foo = 1; return Foo; }\n",
        "input.ts",
        .{},
    );
    try std.testing.expectEqual(SemanticRequirement.bindings, function_var_shadow.semantic);
    try std.testing.expectEqual(SemanticPlanReason.named_import_binding_elision, function_var_shadow.reason);

    var function_expression_overflow_source: std.ArrayList(u8) = .empty;
    defer function_expression_overflow_source.deinit(std.testing.allocator);
    try function_expression_overflow_source.appendSlice(std.testing.allocator, "import { Foo");
    var j: usize = 0;
    while (j < 64) : (j += 1) {
        try function_expression_overflow_source.print(std.testing.allocator, ", I{d}", .{j});
    }
    try function_expression_overflow_source.appendSlice(std.testing.allocator, " } from './x';\nconst fn = function Foo(");
    j = 0;
    while (j < 64) : (j += 1) {
        try function_expression_overflow_source.print(std.testing.allocator, "I{d},", .{j});
    }
    try function_expression_overflow_source.appendSlice(std.testing.allocator, ") { return Foo; };\n");
    const function_expression_overflow_plan = try testTransformPlan(function_expression_overflow_source.items, "input.ts", .{});
    try std.testing.expectEqual(SemanticRequirement.full, function_expression_overflow_plan.semantic);
    try std.testing.expectEqual(SemanticPlanReason.binding_shadow_requires_full_semantic, function_expression_overflow_plan.reason);

    var overflow_source: std.ArrayList(u8) = .empty;
    defer overflow_source.deinit(std.testing.allocator);
    try overflow_source.appendSlice(std.testing.allocator, "import {");
    var i: usize = 0;
    while (i < 65) : (i += 1) {
        try overflow_source.print(std.testing.allocator, " I{d},", .{i});
    }
    try overflow_source.appendSlice(std.testing.allocator, " } from './x';\nfunction f(");
    i = 0;
    while (i < 65) : (i += 1) {
        try overflow_source.print(std.testing.allocator, "I{d},", .{i});
    }
    try overflow_source.appendSlice(std.testing.allocator, ") {}\n");
    const overflow_plan = try testTransformPlan(overflow_source.items, "input.ts", .{});
    try std.testing.expectEqual(SemanticRequirement.full, overflow_plan.semantic);
    try std.testing.expectEqual(SemanticPlanReason.binding_shadow_requires_full_semantic, overflow_plan.reason);
}

test "TransformPlan: default and namespace imports keep full semantic" {
    const default_plan = try testTransformPlan("import Foo from './bar';\nexport const x = 1;\n", "input.ts", .{});
    try std.testing.expectEqual(SemanticRequirement.full, default_plan.semantic);
    try std.testing.expectEqual(SemanticPlanReason.import_shape_requires_full_semantic, default_plan.reason);

    const namespace_plan = try testTransformPlan("import * as Foo from './bar';\nexport const x = 1;\n", "input.ts", .{});
    try std.testing.expectEqual(SemanticRequirement.full, namespace_plan.semantic);
    try std.testing.expectEqual(SemanticPlanReason.import_shape_requires_full_semantic, namespace_plan.reason);
}

test "TransformPlan: semantic-sensitive options keep full semantic" {
    const compat = @import("transformer/compat.zig");

    const minify_plan = try testTransformPlan("export const x: number = 1;\n", "input.ts", .{
        .minify_identifiers = true,
    });
    try std.testing.expectEqual(SemanticRequirement.full, minify_plan.semantic);
    try std.testing.expectEqual(SemanticPlanReason.option_requires_transform_semantic, minify_plan.reason);

    const cjs_plan = try testTransformPlan("export const x: number = 1;\n", "input.ts", .{
        .module_format = .cjs,
    });
    try std.testing.expectEqual(SemanticRequirement.full, cjs_plan.semantic);
    try std.testing.expectEqual(SemanticPlanReason.module_format_requires_semantic, cjs_plan.reason);

    const downlevel_plan = try testTransformPlan("export const x: number = 1;\n", "input.ts", .{
        .unsupported = compat.fromESTarget(.es5),
        .es_target = .es5,
    });
    try std.testing.expectEqual(SemanticRequirement.full, downlevel_plan.semantic);
    try std.testing.expectEqual(SemanticPlanReason.target_requires_downlevel, downlevel_plan.reason);
}

test "ES2019 optional catch binding: synthesized name avoids outer variable shadow (#4415)" {
    // target < es2019 의 빈 catch{} lowering 이 합성하는 binding 이름이 catch body 가
    // 참조하는 외부 변수(_a)를 섀도잉하면, body 가 잡힌 에러 객체를 읽는 silent
    // miscompile 이 된다. full semantic 경로에서 충돌 회피가 동작하는지 검증.
    const compat = @import("transformer/compat.zig");
    var result = try transpileWithCallbackInternal(
        std.testing.allocator,
        "let _a = 5;\ntry { x(); } catch { _a; }\n",
        "input.ts",
        .{ .unsupported = compat.fromESTarget(.es2018), .es_target = .es2018 },
        null,
        true,
    );
    defer result.deinit(std.testing.allocator);

    // 외부 _a 를 피해 다른 이름을 써야 한다.
    try std.testing.expect(std.mem.indexOf(u8, result.code, "catch (_unused)") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "catch (_a)") == null);
    // catch 파라미터는 그 자체로 선언이므로 hoist 된 `var _` 누수가 없어야 한다.
    try std.testing.expect(std.mem.indexOf(u8, result.code, "var _") == null);
}

test "TransformPlan parity: fast TS strip matches full semantic output" {
    const cases = [_]struct {
        name: []const u8,
        source: []const u8,
    }{
        .{
            .name = "exported const with primitive annotation",
            .source =
            \\export const value: number = 1;
            ,
        },
        .{
            .name = "function params and return annotations",
            .source =
            \\export function add(a: number, b: number): number {
            \\  return a + b;
            \\}
            ,
        },
        .{
            .name = "interface and type-only declarations",
            .source =
            \\interface User { id: string; age?: number }
            \\type Maybe<T> = T | null;
            \\export const id: Maybe<string> = "a";
            ,
        },
        .{
            .name = "generic function and type parameters",
            .source =
            \\export function first<T extends { id: string }>(items: T[]): T | undefined {
            \\  return items[0];
            \\}
            ,
        },
        .{
            .name = "TS expression wrappers",
            .source =
            \\const raw: unknown = "value";
            \\export const a = raw as string;
            \\export const b = raw satisfies unknown;
            \\export const c = (raw as string)!;
            ,
        },
        .{
            .name = "default function declaration",
            .source =
            \\export default function main(input: string): string {
            \\  return input;
            \\}
            ,
        },
        .{
            .name = "directives and comments",
            .source =
            \\"use client";
            \\// keep the directive at the top
            \\export const action: () => void = () => {};
            ,
        },
        // D10 (ajv jtd.ts): `type X = ...; export { X };` — Babel preset-typescript 의
        // 자동 type-only export elision. full semantic 은 SPEC_FLAG_TYPE_ONLY 마킹으로
        // specifier 를 제거하므로 fast path 도 동일 출력이어야 한다.
        .{
            .name = "auto type-only export elision (type alias)",
            .source =
            \\type JTDOptions = { a: number };
            \\export { JTDOptions };
            ,
        },
        .{
            .name = "auto type-only export elision (interface)",
            .source =
            \\interface IFoo { a: number }
            \\export { IFoo };
            ,
        },
        .{
            .name = "auto type-only export elision (mixed type + value)",
            .source =
            \\type Bar = number;
            \\const baz = 1;
            \\export { Bar, baz };
            ,
        },
    };

    for (cases) |case| {
        expectFastFullParity(.none, case.source, "input.ts", .{}) catch |err| {
            std.debug.print("fast/full parity failed for case '{s}'\n", .{case.name});
            return err;
        };
    }
}

// D10 declaration merging — type alias 와 동명 value (const / class / function 등) 가
// 공존하면 value 우선이어야 한다 (Babel preset-typescript 동작). 이전 회귀: 모든
// 경로에서 export 가 잘못 drop 되어 runtime ReferenceError 가 발생했다. parity 테스트는
// "fast/full 둘 다 똑같이 잘못된" 케이스도 통과시키므로 expected output 으로 ground
// truth 확정.
test "TS auto type-only export: declaration merging preserves value binding" {
    try expectTranspileOutput(
        \\const X = 1;
        \\type X = number;
        \\export { X };
        \\
    ,
        \\const X = 1;
        \\export { X };
        \\
    ,
        "input.ts",
        .{},
    );

    try expectTranspileOutput(
        \\class C {}
        \\type C = string;
        \\export { C };
        \\
    ,
        \\class C {
        \\}
        \\export { C };
        \\
    ,
        "input.ts",
        .{},
    );

    try expectTranspileOutput(
        \\function f() {}
        \\type f = number;
        \\export { f };
        \\
    ,
        \\function f() {
        \\}
        \\export { f };
        \\
    ,
        "input.ts",
        .{},
    );

    // enum 은 value (IIFE 형태로 전개되어도 export 가 유지되어야 함)
    try expectTranspileOutput(
        \\enum E { A }
        \\export { E };
        \\
    ,
        \\var E;
        \\E = /* @__PURE__ */ (function(E) {"use strict";E[E["A"]=0]="A";return E;})(E || {});
        \\export { E };
        \\
    ,
        "input.ts",
        .{},
    );
}

test "#4819 minified enum IIFE parameter uses its SymbolId rename" {
    const source =
        \\const _Self = 23;
        \\enum Self { Self = 1, Next = Self.Self + 2 }
        \\console.log(_Self, Self.Next);
    ;
    var result = try transpile(std.testing.allocator, source, "input.ts", .{ .minify_identifiers = true });
    defer result.deinit(std.testing.allocator);

    // Both the generated IIFE parameter and its virtual enum-member references
    // must use the final name selected for that exact SymbolId.
    try std.testing.expect(std.mem.indexOf(u8, result.code, "_Self") == null);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var scanner = try Scanner.init(arena.allocator(), result.code);
    var parser = Parser.init(arena.allocator(), &scanner);
    parser.configureFromExtension(".js");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
}

test "TS auto type-only export: named alias of default interface is elided" {
    try expectTranspileOutput(
        \\export default interface _Shape { value: number }
        \\export { _Shape as PublicShape };
        \\console.log("DEFAULT_INTERFACE_OK");
        \\
    ,
        \\console.log("DEFAULT_INTERFACE_OK");
        \\
    ,
        "input.ts",
        .{},
    );
}

// D13: top-level `declare class/function/var` 의 name 은 type-only binding.
// `export { X as Y };` 가 declare 만 reference 하면 specifier 가 자동 elide (Babel
// preset-typescript 동작). parser 가 top-level declare 를 strip 해 AST 에 사라지므로
// markAutoTypeOnlyExportSpecifiers 가 별도 sideband (`ast.type_only_binding_names`) 에서
// name 을 조회해야 한다.
test "Transpile: .d.ts declaration file emits empty output (D12.5)" {
    // tsc/Babel: `.d.ts` 는 declaration-only 파일이라 transpile 결과가 빈 출력.
    // 이전 ZNTC 는 ambient const initializer 면제만 처리하고 codegen 단계에서
    // 그대로 emit 해 `export const x;` 같은 invalid JS 가 나옴.
    try expectTranspileOutput(
        \\export const urlAlphabet: string;
        \\export const nanoid: () => string;
        \\
    ,
        "",
        "index.d.ts",
        .{},
    );

    // `.d.mts` / `.d.cts` 동일 처리
    try expectTranspileOutput(
        \\export const x: number;
    ,
        "",
        "lib.d.mts",
        .{},
    );

    try expectTranspileOutput(
        \\export const x: number;
    ,
        "",
        "lib.d.cts",
        .{},
    );

    // 일반 `.ts` 는 영향 없음 (regression guard)
    try expectTranspileOutput(
        \\export const x = 1;
        \\
    ,
        "export const x = 1;\n",
        "input.ts",
        .{},
    );
}

test "TS auto type-only export: default/namespace import + type alias mixed export (D13 layout)" {
    // collectAutoTypeOnlyDeclNames 가 default/namespace import specifier 의 local
    // 이름을 `extra_data[spec.data.extra]` 로 잘못 읽던 layout 버그 (D13 회귀).
    // 실제 layout 은 spec_node.span (string_ref) — 파서가 별도 name 노드 없이
    // 직접 저장 (codegen/analyzer 와 동일). 오독 시 default/namespace import 가
    // value_names 에 미등록 → markAutoTypeOnlyExportSpecifiers 가 같은 export
    // 블록의 type alias 와 함께 잘못 처리 → `Export 'T' is not defined` (ZNTC1201).
    //
    // 주의: D20 (forward `export {}; import default/namespace`) 은 별개 — analyzer
    // 의 import predeclare 가 필요해 bundler runtime-helper scope 모델 재설계 RFC.
    // 이 fix 는 layout 오독만 해결 (import 가 export 보다 *뒤* 인 forward 케이스는
    // 여전히 ZNTC1201 — RFC 범위).
    try expectTranspileOutput(
        \\import Foo from './foo';
        \\type T = number;
        \\export { Foo, T };
        \\
    ,
        \\import Foo from "./foo";
        \\export { Foo };
        \\
    ,
        "input.ts",
        .{},
    );

    // namespace import + type alias mixed
    try expectTranspileOutput(
        \\import * as ns from './mod';
        \\type T = number;
        \\export { ns, T };
        \\
    ,
        \\import * as ns from "./mod";
        \\export { ns };
        \\
    ,
        "input.ts",
        .{},
    );

    // default import alone, exported — value 보존 (회귀 가드)
    try expectTranspileOutput(
        \\import Foo from './foo';
        \\export { Foo };
        \\
    ,
        \\import Foo from "./foo";
        \\export { Foo };
        \\
    ,
        "input.ts",
        .{},
    );
}

test "TS auto type-only export: top-level declare bindings elide rename specifier (D13)" {
    // export declare class — Babel: `export {};` (ZNTC codegen 은 빈 export 통째 drop)
    try expectTranspileOutput(
        \\export declare class Foo {}
        \\export { Foo as Bar };
        \\
    ,
        \\
    ,
        "input.ts",
        .{},
    );

    // export declare function (단독 통과는 simple_ts_strip 인데, 다른 케이스도 동등)
    try expectTranspileOutput(
        \\export declare function _lte(): number;
        \\export { _lte as _max };
        \\
    ,
        \\
    ,
        "input.ts",
        .{},
    );

    // namespace import 가 선행해도 동일 — 쓰지 않는 namespace import 는 tsc 처럼 지운다(#5595)
    try expectTranspileOutput(
        \\import * as foo from "./foo";
        \\export declare function _lte(): number;
        \\export { _lte as _max };
        \\
    ,
        \\
    ,
        "input.ts",
        .{},
    );

    // non-export declare 도 동일
    try expectTranspileOutput(
        \\declare class Foo {}
        \\export { Foo };
        \\
    ,
        \\
    ,
        "input.ts",
        .{},
    );

    // declaration merging: value class 와 declare class 가 공존하면 value 우선
    try expectTranspileOutput(
        \\class A {}
        \\declare class B {}
        \\export { A, B };
        \\
    ,
        \\class A {
        \\}
        \\export { A };
        \\
    ,
        "input.ts",
        .{},
    );

    // declare namespace — ts_module_declaration 은 binary layout. extras[0] 으로 잘못
    // 읽으면 OOB panic. binary.left = name idx 가 정답.
    try expectTranspileOutput(
        \\declare namespace Foo {}
        \\export { Foo as Bar };
        \\
    ,
        \\
    ,
        "input.ts",
        .{},
    );

    // declare module "..." — binary.left 가 string_literal 이라 name 등록 skip.
    // 자체로 strip, 빈 export 도 strip.
    try expectTranspileOutput(
        \\declare module "*.svg" { const src: string; export default src; }
        \\export const value = 1;
        \\
    ,
        \\export const value = 1;
        \\
    ,
        "input.ts",
        .{},
    );
}

test "TransformPlan parity: binding-lite named import elision matches full semantic output" {
    const cases = [_]struct {
        name: []const u8,
        source: []const u8,
        options: TranspileOptions = .{},
    }{
        .{
            .name = "inline type specifier removed and value specifier kept",
            .source =
            \\import { type A, B } from "./lib";
            \\export const value: A = B();
            ,
        },
        .{
            .name = "named import used only in type annotation is removed",
            .source =
            \\import { A } from "./lib";
            \\export function f(value: A): void {}
            ,
        },
        .{
            .name = "named import used in value expression is kept",
            .source =
            \\import { B } from "./lib";
            \\export const value = B();
            ,
        },
        .{
            .name = "aliased named import follows local binding",
            .source =
            \\import { Foo as Bar, Used } from "./lib";
            \\export type T = Bar;
            \\export const value = Used();
            ,
        },
        .{
            .name = "string named import follows alias binding",
            .source =
            \\import { "x" as x, y } from "./lib";
            \\export type T = typeof y;
            \\export const value = x();
            ,
        },
        .{
            .name = "multiple declarations and side effect import",
            .source =
            \\import "./setup";
            \\import { A, B } from "./a";
            \\import { C as D } from "./b";
            \\export type T = A | D;
            \\export const value = B();
            ,
        },
        .{
            .name = "export specifier is value use",
            .source =
            \\import { A } from "./lib";
            \\export { A };
            ,
        },
        .{
            .name = "computed property key is value use",
            .source =
            \\import { A } from "./lib";
            \\export const value = { [A]: 1 };
            ,
        },
        .{
            .name = "shorthand property is value use",
            .source =
            \\import { A } from "./lib";
            \\export const value = { A };
            ,
        },
        .{
            .name = "default parameter initializer is value use",
            .source =
            \\import { A } from "./lib";
            \\export function f(value = A()) {
            \\  return value;
            \\}
            ,
        },
        .{
            .name = "nested function body reference is value use",
            .source =
            \\import { A } from "./lib";
            \\export function outer() {
            \\  return function inner() {
            \\    return A();
            \\  };
            \\}
            ,
        },
        .{
            .name = "function parameter shadow does not keep import",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\export function f(Foo = Foo) {
            \\  return Foo;
            \\}
            \\export const value = Bar();
            ,
        },
        .{
            .name = "arrow parameter shadow does not hide outer value use",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\export const before = Foo();
            \\export const fn = (Foo) => Foo;
            \\export const after = Bar();
            ,
        },
        .{
            .name = "parameter shadow default can still use another import",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\export function f(Foo = Bar()) {
            \\  return Foo;
            \\}
            ,
        },
        .{
            .name = "object destructuring parameter shadows import",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\export function f({ Foo }) {
            \\  return Foo;
            \\}
            \\export const value = Bar();
            ,
        },
        .{
            .name = "object destructuring parameter default uses another import",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\export function f({ x: Foo = Bar() }) {
            \\  return Foo;
            \\}
            ,
        },
        .{
            .name = "array destructuring parameter default uses another import",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\export function f([Foo = Bar()]) {
            \\  return Foo;
            \\}
            ,
        },
        .{
            .name = "rest parameter shadows import",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\export function f(...Foo) {
            \\  return Foo.length;
            \\}
            \\export const value = Bar();
            ,
        },
        .{
            .name = "nested function parameter shadow does not hide outer value use",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\export function outer() {
            \\  const first = Foo();
            \\  function inner(Foo = Bar()) {
            \\    return Foo;
            \\  }
            \\  return first + inner();
            \\}
            ,
        },
        .{
            .name = "nested arrow parameter shadow does not hide outer value use",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\export const outer = () => {
            \\  const inner = (Foo = Bar()) => Foo;
            \\  return Foo() + inner();
            \\};
            ,
        },
        .{
            .name = "catch binding shadow does not hide try body import use",
            .source =
            \\import { Foo } from "./lib";
            \\try { Foo(); } catch (Foo) { Foo; }
            ,
        },
        .{
            .name = "block lexical shadow does not hide outer import use",
            .source =
            \\import { Foo } from "./lib";
            \\{ const Foo = 1; Foo; }
            \\Foo();
            ,
        },
        .{
            .name = "nested block lexical shadow does not hide outer import use",
            .source =
            \\import { Foo } from "./lib";
            \\{
            \\  { const Foo = 1; Foo; }
            \\  Foo();
            \\}
            ,
        },
        .{
            .name = "nested function catch and block shadows stay scoped",
            .source =
            \\import { Foo, Bar, Baz } from "./lib";
            \\export function outer(Foo = Bar()) {
            \\  try {
            \\    Baz();
            \\  } catch (Bar) {
            \\    { const Baz = Bar; Baz; }
            \\  }
            \\  return Foo;
            \\}
            \\export const value = Bar();
            ,
        },
        .{
            .name = "function var shadow does not keep import",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\export function f() {
            \\  var Foo = Bar();
            \\  return Foo;
            \\}
            ,
        },
        .{
            .name = "nested function var shadow does not hide outer value use",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\export const before = Foo();
            \\export function outer() {
            \\  if (ok) { var Foo = Bar(); }
            \\  return Foo;
            \\}
            ,
        },
        .{
            .name = "named function expression self-name does not keep import",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\export const fn = function Foo() {
            \\  return Foo;
            \\};
            \\export const value = Bar();
            ,
        },
        .{
            .name = "named function expression self-name does not hide outer value use",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\export const fn = function Foo(value = Foo) {
            \\  return value;
            \\};
            \\export const value = Foo() + Bar();
            ,
        },
        .{
            .name = "local declaration initializer can use another import",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\{
            \\  const Foo = Bar();
            \\  Foo;
            \\}
            ,
        },
        .{
            .name = "type-only import use mixed with value import use",
            .source =
            \\import { Foo, Bar, type Baz } from "./lib";
            \\type T = Foo | Baz;
            \\{ const Foo = 1; Foo; }
            \\export const value: T = Bar();
            ,
        },
        .{
            .name = "block lexical shadow covers declaration initializer order",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\{
            \\  Foo;
            \\  const Foo = Bar();
            \\}
            \\Foo();
            ,
        },
        .{
            .name = "destructuring local shadow initializer can use another import",
            .source =
            \\import { Foo, Bar } from "./lib";
            \\{
            \\  const { value: Foo = Bar() } = source;
            \\  Foo;
            \\}
            ,
        },
        .{
            // assignment_expression LHS (`Foo = expr`) 가 expression context 에서 walker arm
            // 에 잡혀 value_context=false 로 강제되면 import 가 잘못 elide 된다 — regression guard.
            .name = "assignment to imported name in expression keeps import",
            .source =
            \\import { Foo } from "./lib";
            \\Foo = something();
            ,
        },
        .{
            .name = "verbatim keeps value import but removes inline type specifier",
            .source =
            \\import { type A, B } from "./lib";
            \\export function f(value: A): void {}
            ,
            .options = .{ .verbatim_module_syntax = true },
        },
    };

    for (cases) |case| {
        expectFastFullParity(.bindings, case.source, "input.ts", case.options) catch |err| {
            std.debug.print("binding-lite parity failed for case '{s}'\n", .{case.name});
            return err;
        };
    }
}

test "TransformPlan: full-route guards for binding-lite follow-up" {
    const compat = @import("transformer/compat.zig");
    const cases = [_]struct {
        name: []const u8,
        source: []const u8,
        path: []const u8 = "input.ts",
        options: TranspileOptions = .{},
    }{
        .{ .name = "default import", .source = "import Foo from './x';\nexport const x = 1;\n" },
        .{ .name = "namespace import", .source = "import * as Foo from './x';\nexport const x = 1;\n" },
        .{ .name = "jsx", .source = "import { Foo } from './x';\nexport const x = <Foo />;\n", .path = "input.tsx" },
        .{ .name = "enum", .source = "import { Foo } from './x';\nenum E { A }\n" },
        .{ .name = "namespace", .source = "import { Foo } from './x';\nnamespace N { export const x = 1 }\n" },
        .{ .name = "import equals", .source = "import { Foo } from './x';\nimport Bar = require('bar');\n" },
        .{ .name = "export assignment", .source = "import { Foo } from './x';\nexport = Foo;\n" },
        .{ .name = "class", .source = "import { Foo } from './x';\nclass C {}\n" },
        .{ .name = "private", .source = "import { Foo } from './x';\nconst obj = Foo.#x;\n" },
        .{ .name = "decorator", .source = "import { Foo } from './x';\n@dec class C {}\n" },
        .{ .name = "using", .source = "import { Foo } from './x';\nusing resource = Foo();\n" },
        .{ .name = "minify", .source = "import { Foo } from './x';\nFoo();\n", .options = .{ .minify_syntax = true } },
        .{ .name = "define", .source = "import { Foo } from './x';\nFoo();\n", .options = .{ .define = &.{.{ .key = "DEBUG", .value = "false" }} } },
        .{ .name = "drop", .source = "import { Foo } from './x';\nconsole.log(Foo);\n", .options = .{ .drop_console = true } },
        .{ .name = "cjs", .source = "import { Foo } from './x';\nFoo();\n", .options = .{ .module_format = .cjs } },
        .{ .name = "downlevel", .source = "import { Foo } from './x';\nFoo();\n", .options = .{ .unsupported = compat.fromESTarget(.es5), .es_target = .es5 } },
        .{ .name = "flow", .source = "import { Foo } from './x';\nexport const x: Foo = 1;\n", .path = "input.js", .options = .{ .flow = true } },
    };

    for (cases) |case| {
        const plan = testTransformPlan(case.source, case.path, case.options) catch |err| {
            std.debug.print("full-route guard parse failed for case '{s}'\n", .{case.name});
            return err;
        };
        std.testing.expectEqual(SemanticRequirement.full, plan.semantic) catch |err| {
            std.debug.print("full-route guard failed for case '{s}', reason={s}\n", .{ case.name, @tagName(plan.reason) });
            return err;
        };
    }
}

test "#4390 refresh hook-sig: _s component ref follows mangler rename" {
    // 컴포넌트 App 이 minify_identifiers 로 rename 되면 _s(Component, "sig") 의
    // Component 참조도 같은 이름을 따라야 한다. symbol_id 미전파 시 _s(App, ...) 로
    // 남아 dangling reference (App 는 rename 되어 더 이상 존재하지 않음).
    const src =
        \\function App() {
        \\  const x = useState(0);
        \\  useEffect(() => {}, []);
        \\  return null;
        \\}
    ;
    var r = try transpile(std.testing.allocator, src, "/src/App.tsx", .{
        .react_refresh = true,
        .react_refresh_hook_signatures = true,
        .minify_identifiers = true,
    });
    defer r.deinit(std.testing.allocator);
    // 컴포넌트가 rename 됐고, 등록 대입(`_c = <이름>`)과 서명 호출(`_s(<이름>, …)`)의 인자도
    // 같은 이름을 가리켜야 한다. `_c`·`_s` 자신도 합성 바인딩이라 짧은 이름으로 바뀔 수 있다.
    const fn_start = (std.mem.indexOf(u8, r.code, "function ") orelse return error.TestUnexpectedResult) + "function ".len;
    const fn_end = std.mem.indexOfScalarPos(u8, r.code, fn_start, '(') orelse return error.TestUnexpectedResult;
    const comp = r.code[fn_start..fn_end];
    try std.testing.expect(!std.mem.eql(u8, comp, "App"));
    const assign = try std.fmt.allocPrint(std.testing.allocator, " = {s};", .{comp});
    defer std.testing.allocator.free(assign);
    const sig_call = try std.fmt.allocPrint(std.testing.allocator, "({s}, \"useState", .{comp});
    defer std.testing.allocator.free(sig_call);
    try std.testing.expect(std.mem.indexOf(u8, r.code, assign) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, sig_call) != null);
    // dangling 원본 이름 참조가 남으면 안 된다.
    try std.testing.expect(std.mem.indexOf(u8, r.code, "(App,") == null);
}

test "#4819 React Refresh standalone handles emit their exact late SymbolId names" {
    const source =
        \\const _c = 1, _c2 = 2, _s = 3, _s2 = 4;
        \\function App() { useState(0); return null; }
        \\function Button() { useEffect(() => {}, []); return null; }
    ;
    var result = try transpile(std.testing.allocator, source, "/src/App.tsx", .{
        .react_refresh = true,
        .react_refresh_hook_signatures = true,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.code, "var _c3,_c22;") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "var _s3 = $RefreshSig$();") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "var _s22 = $RefreshSig$();") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "_c3 = App;") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "_c22 = Button;") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "_s3(App,") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "_s22(Button,") != null);
}

test "#4493 구조분해 할당의 shorthand+기본값 프로퍼티도 rename 을 따라간다" {
    // `({stackWeight = 1} = o)` 는 cover grammar 로
    // assignment_target_property_identifier(left=바인딩, right=기본값, flags=shorthand_with_default)
    // 가 된다. codegen 이 이걸 longhand `key:value=default` 로 펼칠 때 value 위치를
    // 원본 span 으로 복사하면 mangler rename 을 건너뛴다 → 미선언 전역에 대입되고
    // (strict ESM 에선 ReferenceError) 진짜 지역 변수는 영영 대입되지 않는다.
    const src =
        \\export function buildStacks(boxes) {
        \\  let pos, stack, stackWeight;
        \\  ({ position: pos, options: { stack, stackWeight = 1 } } = boxes);
        \\  return pos + stack + stackWeight;
        \\}
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer r.deinit(std.testing.allocator);
    // key(프로퍼티 이름) 는 보존되고 value(바인딩) 는 rename 되어야 한다.
    // 버그 시: `stackWeight:stackWeight=1` (value 가 원본 이름 그대로).
    try std.testing.expect(std.mem.indexOf(u8, r.code, "stackWeight:stackWeight=") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "stackWeight:") != null);
    // 기본값 없는 shorthand(`stack`) 도 같은 규칙 — 이미 정상이던 대조군.
    try std.testing.expect(std.mem.indexOf(u8, r.code, "stack:stack") == null);
}

test "#4493 최상위(비중첩) 구조분해 할당의 shorthand+기본값도 동일" {
    // 중첩은 트리거 조건이 아니다 — 선언(`let {x = 1} = o`)이 아니라 **할당**
    // (`({x = 1} = o)`) 형태이기만 하면 최상위에서도 샌다.
    const src =
        \\export function f(o) {
        \\  let stackWeight;
        \\  ({ stackWeight = 1 } = o);
        \\  return stackWeight;
        \\}
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "stackWeight:stackWeight=") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "stackWeight:") != null);
}

test "#4493 TS namespace export 도 shorthand+기본값에서 ns 치환을 따라간다" {
    // 같은 raw-span 복사가 mangler rename 뿐 아니라 **ns_prefix 치환**(`x` → `N.x`) 도
    // 건너뛰었다. minify 와 무관하게 터지는 표면 — 수정 전에는 `({x:x=1}=o)` 로 방출돼
    // 자유변수(전역) 에 대입되고 `N.x` 는 초기값 그대로 남았다 (무성 오염).
    const src =
        \\namespace N {
        \\  export let x = 0;
        \\  export function f(o: any) { ({ x = 1 } = o); return x; }
        \\}
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.ts", .{});
    defer r.deinit(std.testing.allocator);
    // 대입 대상이 ns 멤버여야 한다. `x:x=1` 이면 전역에 대입 → N.x 는 영영 안 바뀐다.
    try std.testing.expect(std.mem.indexOf(u8, r.code, "N.x=1") != null or
        std.mem.indexOf(u8, r.code, "N.x = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "x:x=1") == null);
}

test "ES5 derived class fields retain outer reads across renamed branch locals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const source =
        \\const label = "outer", log = [];
        \\class Base { constructor(value) { this.value = value; } }
        \\class Child extends Base {
        \\  field = label + ":" + this.value;
        \\  constructor(flag) {
        \\    if (flag) { let label = "first"; super(7); log.push(label); }
        \\    else { let label = "second"; super(9); log.push(label); }
        \\    log.push(this.field, label);
        \\  }
        \\}
        \\new Child(true);
        \\new Child(false);
        \\console.log(JSON.stringify(log));
    ;
    const compat = @import("transformer/compat.zig");
    const expected = "[\"first\",\"outer:7\",\"outer\",\"second\",\"outer:9\",\"outer\"]\n";
    const options = [_]TranspileOptions{
        .{ .unsupported = compat.fromESTarget(.es5), .es_target = .es5 },
        .{ .unsupported = compat.fromESTarget(.es5), .es_target = .es5, .minify_whitespace = true, .minify_identifiers = true, .minify_syntax = true },
    };
    for (options) |option| {
        var result = try transpile(allocator, source, "input.js", option);
        defer result.deinit(allocator);
        const runtime = try std.process.run(allocator, std.testing.io, .{
            .argv = &.{ "node", "-e", result.code },
            .stdout_limit = .limited(16384),
            .stderr_limit = .limited(16384),
        });
        try std.testing.expect(runtime.term == .exited and runtime.term.exited == 0);
        try std.testing.expectEqualStrings(expected, runtime.stdout);
    }
}

test "#4493 es5 다운레벨의 중첩 구조분해 대입 타겟도 rename 을 따라간다" {
    // es5 에서는 codegen 이 아니라 transformer 가 구조분해를 풀어낸다
    // (`{s, w = 1}` → `s = _ref.s, w = _ref.w === void 0 ? 1 : _ref.w`).
    // 이때 합성한 대입 타겟 노드에 symbol_id 를 물려주지 않으면 mangler rename 이
    // 스킵돼 원본 이름으로 대입된다 — 같은 #4493 이 다른 emit 경로로 재현된다.
    const src =
        \\export function buildStacks(box) {
        \\  var pos, stack, stackWeight;
        \\  ({ position: pos, options: { stack, stackWeight = 1 } } = box);
        \\  return pos + stack + stackWeight;
        \\}
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
        .minify_syntax = true,
        .es_target = .es5,
        .unsupported = @import("transformer/compat.zig").fromESTarget(.es5),
    });
    defer r.deinit(std.testing.allocator);
    // 원본 이름으로의 **대입**이 남으면 미선언 전역 대입이다. `,` 앞을 붙여 대입 타겟만
    // 본다 — `_b.stackWeight===void 0` 같은 프로퍼티 읽기와 헷갈리지 않게.
    try std.testing.expect(std.mem.indexOf(u8, r.code, ",stack=") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, ",stackWeight=") == null);
    // 프로퍼티 읽기(`.stack` / `.stackWeight`)는 그대로 남아야 한다.
    try std.testing.expect(std.mem.indexOf(u8, r.code, ".stack") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, ".stackWeight") != null);
}

test "#4762 es5 기본값 매개변수의 기본값 검사도 매개변수 rename 을 따라간다" {
    // es5 는 `opts = {}` 를 본문 `opts = opts === void 0 ? {} : opts` 로 낮춘다. 이 세 참조를
    // 새 노드로 만들며 심볼을 물려주지 않으면, minify 가 매개변수 선언만 바꾸고 검사는
    // 원래 이름으로 남아 호출마다 ReferenceError 가 난다.
    const src =
        \\export function f(alpha, opts = { k: 2 }) { return alpha + opts.k; }
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
        .es_target = .es5,
        .unsupported = @import("transformer/compat.zig").fromESTarget(.es5),
    });
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "opts") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "===void 0?{k:2}:") != null);
}

test "#4760 es5 상태 기계가 대입·선언으로 접은 블록 바인딩도 rename 을 따라간다" {
    // 상태 기계는 `const value = …` 를 `value$1 = …` 대입으로 접고 `var value$1` 을 wrapper
    // 최상단에 올린다. 두 노드가 원래 바인딩의 심볼을 받지 못하면 minify 가 참조만 바꿔
    // `value$1=_step.value;return[4,n]` 처럼 갈라진다.
    const src =
        \\export function* gen(items) {
        \\  for (const value of items) {
        \\    const doubled = yield value;
        \\    record(doubled);
        \\  }
        \\}
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
        .es_target = .es5,
        .unsupported = @import("transformer/compat.zig").fromESTarget(.es5),
    });
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "value$") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "doubled") == null);

    // catch 파라미터·구조분해 선언은 이름만 모아 `name$N` 으로 바꾸는 경로로 올라간다.
    const src2 =
        \\export function* gen2(source) {
        \\  try { yield 1; } catch (failure) { record(failure); }
        \\  { const { first, second } = source; yield first; record(second); }
        \\}
    ;
    var r2 = try transpile(std.testing.allocator, src2, "/src/b.js", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
        .es_target = .es5,
        .unsupported = @import("transformer/compat.zig").fromESTarget(.es5),
    });
    defer r2.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r2.code, "failure") == null);
    try std.testing.expect(std.mem.indexOf(u8, r2.code, "first$") == null);
    try std.testing.expect(std.mem.indexOf(u8, r2.code, "second$") == null);
}

test "#4760 es5 루프 캡처 `_loop` 의 매개변수·인자·끌어올린 var 도 rename 을 따라간다" {
    // 클로저가 헤더 let 을 캡처하면 본문을 `_loop(index)` 로 뽑는다. 매개변수·인자와 본문
    // `var` 를 바깥으로 올린 선언은 이름으로 새로 만들어져, 심볼이 없으면 minify 가 원래
    // 이름으로 찍어 `_loop(index)` 가 미선언 참조가 된다.
    const src =
        \\export function collect(limit) {
        \\  const getters = [];
        \\  for (let index = 0; index < limit; index++) {
        \\    var latest = index * 2;
        \\    getters.push(() => index + latest);
        \\  }
        \\  return getters;
        \\}
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
        .es_target = .es5,
        .unsupported = @import("transformer/compat.zig").fromESTarget(.es5),
    });
    defer r.deinit(std.testing.allocator);
    // TDZ diagnostics retain source names as strings. Verify the actual
    // emitted binding/reference names, independently of diagnostic text.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, r.code);
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".mjs");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    for (parser.ast.nodes.items) |node| {
        switch (node.tag) {
            .binding_identifier, .identifier_reference, .assignment_target_identifier => {},
            else => continue,
        }
        const name = try Scanner.decodeIdentifierEscapesAlloc(allocator, parser.ast.getText(node.data.string_ref));
        try std.testing.expect(!std.mem.eql(u8, name, "index"));
        try std.testing.expect(!std.mem.eql(u8, name, "latest"));
    }
    const actual = try std.process.run(allocator, std.testing.io, .{ .argv = &.{
        "node",                                                                                                                                      "--input-type=module", "-e",
        "const m=await import('data:text/javascript,'+encodeURIComponent(process.argv[1]));console.log(JSON.stringify(m.collect(3).map(fn=>fn())))", r.code,
    } });
    try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
    try std.testing.expectEqualStrings("[4,5,6]\n", actual.stdout);
    try std.testing.expectEqualStrings("", actual.stderr);
}

test "#4819 extracted loop names are finalized from their exact SymbolIds" {
    const source =
        \\function collect(limit) {
        \\  const readers = [];
        \\  for (let first = 0; first < limit; first++) readers.push(() => first);
        \\  for (let second = 0; second < limit; second++) readers.push(() => second);
        \\  return readers;
        \\}
    ;
    const compat = @import("transformer/compat.zig");
    var result = try transpile(std.testing.allocator, source, "/src/a.js", .{
        .unsupported = compat.fromESTarget(.es5),
        .es_target = .es5,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.code, "var _loop = function") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "var _loop2 = function") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "__zntc_loop") == null);
}

test "#4819 standalone for-of step names are finalized from their exact SymbolIds" {
    const source =
        \\function collect(_step, _step2) {
        \\  for (const first of [1]) void first;
        \\  for (const second of [2]) void second;
        \\}
    ;
    const compat = @import("transformer/compat.zig");
    var result = try transpile(std.testing.allocator, source, "/src/a.js", .{
        .unsupported = compat.fromESTarget(.es5),
        .es_target = .es5,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.code, "_step3") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "_step4") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "__zntc_step") == null);
}

test "#4819 standalone for-await step names are finalized from their exact SymbolIds" {
    const source =
        \\async function collect(_step, _step2) {
        \\  for await (const first of [1]) void first;
        \\  for await (const second of [2]) void second;
        \\}
    ;
    const compat = @import("transformer/compat.zig");
    var result = try transpile(std.testing.allocator, source, "/src/a.js", .{
        .unsupported = compat.fromESTarget(.es2017),
        .es_target = .es2017,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.code, "_step3") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "_step4") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "__zntc_step") == null);
}

test "#4819 standalone object-super home names are finalized from exact parameter SymbolIds" {
    const source =
        \\var _obj = 10;
        \\var _obj2 = 20;
        \\var base = { read() { return this.input; } };
        \\var methods = { read() { return super.read() + 1; } };
        \\Object.setPrototypeOf(methods, base);
        \\console.log(methods.read.call({ input: 41 }), _obj, _obj2);
    ;
    const compat = @import("transformer/compat.zig");
    var result = try transpile(std.testing.allocator, source, "/src/a.js", .{
        .unsupported = compat.fromESTarget(.es5),
        .es_target = .es5,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.code, "_obj3") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "__zntc_object_home") == null);
}

test "#4819 standalone extracted-loop control-flow results are finalized from exact SymbolIds" {
    const source =
        \\function run(_ret, _ret2) {
        \\  const readers = [];
        \\  for (let index = 0; index < 3; index++) {
        \\    readers.push(() => index);
        \\    if (index === 1) return readers.map((read) => read()).join(",");
        \\  }
        \\  return "none";
        \\}
        \\console.log(run(10, 20));
    ;
    const compat = @import("transformer/compat.zig");
    var result = try transpile(std.testing.allocator, source, "/src/a.js", .{
        .unsupported = compat.fromESTarget(.es5),
        .es_target = .es5,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.code, "_ret3") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "__zntc_loop_ret") == null);
}

test "#4819 standalone tagged-template cache names are finalized from exact SymbolIds" {
    const source =
        \\const _templateObject = "source one";
        \\const _templateObject2 = "source two";
        \\function tag(strings, value) { return strings[0] + value + strings[1]; }
        \\function first() { return tag`a${1}b`; }
        \\function second() { return tag`c${2}d`; }
        \\console.log(first(), second(), _templateObject, _templateObject2);
    ;
    const compat = @import("transformer/compat.zig");
    var result = try transpile(std.testing.allocator, source, "/src/a.js", .{
        .unsupported = compat.fromESTarget(.es5),
        .es_target = .es5,
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.code, "_templateObject3") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "_templateObject4") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "__zntc_template_object") == null);
}

test "#4759 이름 줄이기는 낮춘·접은 뒤 코드로 한다 — 새 노드도 같은 이름을 따른다" {
    // 구문 접기가 `(0, holder).n` 을 `holder.n` 으로 바꾸며 만든 새 노드는 변환 전 분석의
    // 심볼이 없다. 변환 전 스코프로 이름을 지으면 선언만 바뀌고 이 참조는 원래 이름으로 남는다.
    const src =
        \\const holder = { n() { return 1; } };
        \\console.log(typeof (0, holder).n, holder.n());
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "holder") == null);
}

test "minify 가 짓는 이름은 코드가 참조하는 전역을 가리지 않는다" {
    // 바인딩이 많으면 2글자 이름까지 간다. 코드가 전역 `ee` 를 참조하는데 바인딩 하나가
    // `ee` 로 바뀌면 그 참조가 전역 대신 지역 변수를 읽는다 (큰 파일에선 `var Set = …`).
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(std.testing.allocator);
    try src.appendSlice(std.testing.allocator, "export function big(seed) {\n");
    for (0..80) |i| try src.print(std.testing.allocator, "  let value{d} = seed + {d};\n", .{ i, i });
    try src.appendSlice(std.testing.allocator, "  return [");
    for (0..80) |i| try src.print(std.testing.allocator, "value{d}, ", .{i});
    try src.appendSlice(std.testing.allocator, "ee];\n}\n");

    var r = try transpile(std.testing.allocator, src.items, "/src/a.js", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
    });
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "let ee=") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "ee]") != null);
}

test "#4759 변환 뒤 재분석으로 이름을 지어도 export·클래스 식 이름은 보존한다" {
    // TS `export = Box` 는 변환 뒤 `module.exports = Box` 라 재분석에선 export 가 아니다.
    // 변환 전 분석의 "이름 보존" 판정을 재분석 심볼로 옮기지 않으면 `class t` 가 된다.
    var r = try transpile(std.testing.allocator, "class Box { v = 1; greet() { return this.v; } }\nconst helperValue = 2;\nexport = Box;\nconsole.log(helperValue);", "/src/app.ts", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
    });
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "class Box") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "module.exports=Box") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "helperValue") == null);

    // es5 는 클래스 식을 함수로 낮춰 재분석에선 클래스 식 이름이 아니다 — `.name` 이 바뀌면 안 된다.
    var r2 = try transpile(std.testing.allocator, "const Holder = class InnerName { static who() { return InnerName.name; } };\nconsole.log(Holder.who());", "/src/b.js", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
        .es_target = .es5,
        .unsupported = @import("transformer/compat.zig").fromESTarget(.es5),
    });
    defer r2.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r2.code, "function InnerName(") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2.code, "Holder") == null);
}

test "stage 3 데코레이터 헬퍼 호출은 minify 에서 preamble 과 같은 짧은 이름을 쓴다" {
    // minify 는 헬퍼 정의를 `$eD`·`$rI` 로 줄이는데, 데코레이터 변환이 원래 이름
    // (`__esDecorate(…)`) 으로 불러 `ReferenceError: __esDecorate is not defined` 였다.
    var r = try transpile(std.testing.allocator,
        \\function logged(value, ctx) { return value; }
        \\export class Service { @logged run() { return 1; } static total = 2; }
    , "/src/a.ts", .{
        .minify_whitespace = true,
    });
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "__esDecorate(") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "__runInitializers(") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "$eD(") != null);
}

test "#4819 standalone final-name policy separates late IDs from other output owners" {
    const Symbol = @import("semantic/symbol.zig").Symbol;
    const SyntheticKind = @import("semantic/symbol.zig").SyntheticKind;

    const make_symbol = struct {
        fn withKind(kind: ?SyntheticKind) Symbol {
            return .{
                .name = .EMPTY,
                .scope_id = .none,
                .kind = .variable_var,
                .declaration_span = .EMPTY,
                .synthetic_kind = kind,
            };
        }
    }.withKind;

    try std.testing.expect(isStandaloneLateOutputNameSymbol(make_symbol(.runtime_helper_preamble)));
    try std.testing.expect(isStandaloneLateOutputNameSymbol(make_symbol(.block_scoping_loop_ret_binding)));
    try std.testing.expect(isStandaloneLateOutputNameSymbol(make_symbol(.standalone_temp_binding)));
    try std.testing.expect(isStandaloneLateOutputNameSymbol(make_symbol(.standalone_generated_binding)));
    try std.testing.expect(isStandaloneLateOutputNameSymbol(make_symbol(.namespace_iife_parameter)));
    try std.testing.expect(isStandaloneLateOutputNameSymbol(make_symbol(.enum_iife_parameter)));
    try std.testing.expect(!isStandaloneLateOutputNameSymbol(make_symbol(.default_export)));
    try std.testing.expect(!isStandaloneLateOutputNameSymbol(make_symbol(.require_shim_local)));
    try std.testing.expect(!isStandaloneLateOutputNameSymbol(make_symbol(null)));
}

test "#4819 standalone namespace and enum IIFE parameters resolve late names by exact SymbolId" {
    const Symbol = @import("semantic/symbol.zig").Symbol;
    const Scope = @import("semantic/scope.zig").Scope;
    const ScopeKind = @import("semantic/scope.zig").ScopeKind;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var transformer = try Transformer.init(allocator, &ast, .{
        .defer_runtime_helper_name_resolution = true,
    });
    defer transformer.deinit();
    transformer.semantic_edit_enabled = true;
    var scopes = [_]Scope{
        .{ .parent = .none, .kind = .module, .is_strict = true },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .function, .is_strict = true },
    };
    transformer.scopes = &scopes;

    const namespace_source = try transformer.ast.addString("_Namespace");
    const namespace_staging = try transformer.ast.addString("_namespaceParam");
    const enum_source = try transformer.ast.addString("_Color");
    const enum_staging = try transformer.ast.addString("_enumParam");
    const duplicate_staging = try transformer.ast.addString("_namespaceParam2");
    var symbols = [_]Symbol{
        .{
            .name = namespace_source,
            .scope_id = .none,
            .kind = .variable_let,
            .declaration_span = namespace_source,
        },
        .{
            .name = namespace_staging,
            .scope_id = @fromBackingInt(@intCast(1)),
            .kind = .parameter,
            .declaration_span = namespace_staging,
            .synthetic_kind = .namespace_iife_parameter,
            .synthetic_name = "_namespaceParam",
            .output_name_hint = "_Namespace",
        },
        .{
            .name = enum_source,
            .scope_id = .none,
            .kind = .variable_let,
            .declaration_span = enum_source,
        },
        .{
            .name = enum_staging,
            .scope_id = @fromBackingInt(@intCast(1)),
            .kind = .parameter,
            .declaration_span = enum_staging,
            .synthetic_kind = .enum_iife_parameter,
            .synthetic_name = "_enumParam",
            .output_name_hint = "_Color",
        },
        .{
            .name = duplicate_staging,
            .scope_id = @fromBackingInt(@intCast(1)),
            .kind = .parameter,
            .declaration_span = duplicate_staging,
            .synthetic_kind = .namespace_iife_parameter,
            .synthetic_name = "_namespaceParam2",
            .output_name_hint = "_Namespace",
        },
    };
    transformer.symbols = &symbols;

    var unresolved: std.StringHashMapUnmanaged(void) = .empty;
    try unresolved.put(allocator, "_Namespace2", {});
    transformer.unresolved_references = &unresolved;
    try transformer.synthetic_taken.put(allocator, "_Color2", {});
    var block_renames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    try block_renames.put(allocator, 99, "_Color3");
    transformer.block_rename_map = block_renames;

    var names = try buildStandaloneLateOutputNameOverrides(allocator, &transformer);
    defer names.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), names.count());
    try std.testing.expectEqualStrings("_Namespace3", names.get(1).?);
    try std.testing.expectEqualStrings("_Color4", names.get(3).?);
    try std.testing.expectEqualStrings("_Namespace4", names.get(4).?);
    try std.testing.expect(names.get(0) == null);
    try std.testing.expect(names.get(2) == null);

    // A direct eval/with owner observes the virtual parameter spelling. Keep
    // its analyzer-selected spelling instead of applying the late rename map.
    scopes[1].subtree_has_direct_eval = true;
    var eval_names = try buildStandaloneLateOutputNameOverrides(allocator, &transformer);
    defer eval_names.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), eval_names.count());
    try std.testing.expectEqual(ScopeKind.function, scopes[1].kind);

    scopes[1].subtree_has_direct_eval = false;
    scopes[1].subtree_has_with = true;
    var with_names = try buildStandaloneLateOutputNameOverrides(allocator, &transformer);
    defer with_names.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), with_names.count());

    try transformer.late_output_name_bases.put(allocator, "_namespaceParam", "_Namespace");
    try std.testing.expectError(error.TransformError, buildStandaloneLateOutputNameOverrides(allocator, &transformer));
}

test "#4819 standalone enum IIFE final name preserves its exact source binding owner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "enum E { A = 1 } enum E { B = E.A + 1 }");
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.is_ts = true;
    try analyzer.analyze();

    var transformer = try Transformer.init(allocator, &parser.ast, .{
        .defer_runtime_helper_name_resolution = true,
    });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.semantic_edit_enabled = true;

    var parameter_ids: [2]?u32 = .{ null, null };
    var parameter_count: usize = 0;
    for (analyzer.symbols.items, 0..) |symbol, raw_id| {
        if (symbol.synthetic_kind != .enum_iife_parameter) continue;
        if (parameter_count >= parameter_ids.len) return error.TooManyEnumIifeParameters;
        parameter_ids[parameter_count] = @intCast(raw_id);
        parameter_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), parameter_count);
    const first_parameter = parameter_ids[0] orelse return error.MissingFirstEnumIifeParameter;
    const second_parameter = parameter_ids[1] orelse return error.MissingSecondEnumIifeParameter;
    var names = try buildStandaloneLateOutputNameOverrides(allocator, &transformer);
    defer names.deinit(allocator);
    try std.testing.expectEqualStrings("E", names.get(first_parameter).?);
    try std.testing.expectEqualStrings("E2", names.get(second_parameter).?);
}

test "#4819 standalone temp final name is selected for its exact SymbolId around source names" {
    const Symbol = @import("semantic/symbol.zig").Symbol;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var transformer = try Transformer.init(allocator, &ast, .{
        .defer_runtime_helper_name_resolution = true,
    });
    defer transformer.deinit();

    const user_name = try transformer.ast.addString("_temp");
    const generated_name = try transformer.ast.addString("_temp");
    var symbols = [_]Symbol{
        .{
            .name = user_name,
            .scope_id = .none,
            .kind = .variable_let,
            .declaration_span = user_name,
        },
        .{
            .name = generated_name,
            .scope_id = .none,
            .kind = .variable_var,
            .declaration_span = generated_name,
            .synthetic_kind = .standalone_temp_binding,
            .synthetic_name = "_temp",
        },
    };
    transformer.symbols = &symbols;

    var names = try buildStandaloneLateOutputNameOverrides(allocator, &transformer);
    defer names.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), names.count());
    try std.testing.expectEqualStrings("_temp2", names.get(1).?);
    try std.testing.expect(names.get(0) == null);
}

test "#4819 standalone generated import local final name is selected by SymbolId" {
    const Symbol = @import("semantic/symbol.zig").Symbol;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var transformer = try Transformer.init(allocator, &ast, .{
        .defer_runtime_helper_name_resolution = true,
    });
    defer transformer.deinit();

    const user_name = try transformer.ast.addString("_emotionCss");
    const generated_staging_name = try transformer.ast.addString("_emotionCss2");
    var symbols = [_]Symbol{
        .{
            .name = user_name,
            .scope_id = .none,
            .kind = .variable_let,
            .declaration_span = user_name,
        },
        .{
            .name = generated_staging_name,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = generated_staging_name,
            .synthetic_kind = .runtime_helper_import,
            .synthetic_name = "_emotionCss2",
        },
    };
    transformer.symbols = &symbols;
    try transformer.late_output_name_bases.put(allocator, "_emotionCss2", "_emotionCss");

    var names = try buildStandaloneLateOutputNameOverrides(allocator, &transformer);
    defer names.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), names.count());
    try std.testing.expectEqualStrings("_emotionCss2", names.get(1).?);
    try std.testing.expect(names.get(0) == null);
}

test "#4819 collision-free deferred names are still registered to exact SymbolIds" {
    const Symbol = @import("semantic/symbol.zig").Symbol;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var transformer = try Transformer.init(allocator, &ast, .{
        .defer_runtime_helper_name_resolution = true,
    });
    defer transformer.deinit();

    const staging = try es_helpers.deferSyntheticOutputName(&transformer, "_deferred");
    try std.testing.expectEqualStrings("_deferred", staging);
    try std.testing.expectEqualStrings("_deferred", transformer.late_output_name_bases.get(staging).?);
    const generated_staging = try es_helpers.deferGeneratedOutputName(&transformer, "FlowComponent");
    try std.testing.expectEqualStrings("FlowComponent", generated_staging);
    try std.testing.expectEqualStrings("FlowComponent", transformer.late_output_name_bases.get(generated_staging).?);

    const generated_name = try transformer.ast.addString(staging);
    const generated_output_name = try transformer.ast.addString(generated_staging);
    var symbols = [_]Symbol{
        .{
            .name = generated_name,
            .scope_id = .none,
            .kind = .variable_var,
            .declaration_span = generated_name,
            .synthetic_kind = .standalone_generated_binding,
            .synthetic_name = "_deferred",
        },
        .{
            .name = generated_output_name,
            .scope_id = .none,
            .kind = .function_decl,
            .declaration_span = generated_output_name,
            .synthetic_kind = .standalone_generated_binding,
            .synthetic_name = "FlowComponent",
        },
    };
    transformer.symbols = &symbols;
    var names = try buildStandaloneLateOutputNameOverrides(allocator, &transformer);
    defer names.deinit(allocator);
    try std.testing.expectEqualStrings("_deferred", names.get(0).?);
    try std.testing.expectEqualStrings("FlowComponent", names.get(1).?);
}

test "#4819 deferred output spelling without a late SymbolId fails closed" {
    const Symbol = @import("semantic/symbol.zig").Symbol;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ast = Ast.init(allocator, "");
    defer ast.deinit();
    var transformer = try Transformer.init(allocator, &ast, .{
        .defer_runtime_helper_name_resolution = true,
    });
    defer transformer.deinit();

    try transformer.late_output_name_bases.put(allocator, "_staging", "_preferred");
    const staging = try transformer.ast.addString("_staging");
    var symbols = [_]Symbol{.{
        .name = staging,
        .scope_id = .none,
        .kind = .variable_var,
        .declaration_span = staging,
        .synthetic_name = "_staging",
    }};
    transformer.symbols = &symbols;
    try std.testing.expectError(error.TransformError, buildStandaloneLateOutputNameOverrides(allocator, &transformer));

    symbols[0].synthetic_kind = .standalone_generated_binding;
    symbols[0].synthetic_name = "_different";
    try std.testing.expectError(error.TransformError, buildStandaloneLateOutputNameOverrides(allocator, &transformer));
}

test "#4819 standalone explicit-global shadows resolve the exact lexical SymbolId" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "var Global = 1; function use(Global, other) { return Global; }");
    var parser = Parser.init(allocator, &scanner);
    parser.configureFromExtension(".js");
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    analyzer.collect_unresolved_reference_nodes = true;
    try analyzer.analyze();

    var root_global: ?u32 = null;
    var parameter_global: ?u32 = null;
    var parameter_other: ?u32 = null;
    for (analyzer.symbols.items, 0..) |symbol, raw| {
        if (!Scanner.identifierNamesEqual(parser.ast.getText(symbol.name), "Global") and
            !Scanner.identifierNamesEqual(symbol.synthetic_name, "Global"))
        {
            if (symbol.kind == .parameter and Scanner.identifierNamesEqual(parser.ast.getText(symbol.name), "other"))
                parameter_other = @intCast(raw);
            continue;
        }
        if (symbol.scope_id.toIndex() == 0 and symbol.kind == .variable_var) root_global = @intCast(raw);
        if (symbol.kind == .parameter) parameter_global = @intCast(raw);
    }
    const root_global_id = root_global orelse return error.MissingRootGlobal;
    const parameter_global_id = parameter_global orelse return error.MissingParameterGlobal;
    const parameter_other_id = parameter_other orelse return error.MissingParameterOther;
    const parameter_scope = analyzer.symbols.items[parameter_global_id].scope_id;
    try std.testing.expect(parameter_scope.toIndex() < analyzer.scope_maps.items.len);
    try std.testing.expectEqual(@as(?usize, parameter_global_id), analyzer.scope_maps.items[parameter_scope.toIndex()].get("Global"));

    var global_reference: ?u32 = null;
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag == .identifier_reference and Scanner.identifierNamesEqual(parser.ast.getText(node.data.string_ref), "Global"))
            global_reference = @intCast(raw);
    }
    const reference_raw = global_reference orelse return error.MissingGlobalReference;

    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.symbol_ids.items[reference_raw] = null;
    try transformer.scope_owner_map.put(allocator, reference_raw, @backingInt(parameter_scope));

    const poison_cases = [_]enum { foreign_same_name, wrong_name_same_scope, out_of_range }{
        .foreign_same_name,
        .wrong_name_same_scope,
        .out_of_range,
    };
    for (poison_cases) |poison| {
        const map = @constCast(&transformer.scope_maps[parameter_scope.toIndex()]);
        try map.put(allocator, "Global", parameter_global_id);
        switch (poison) {
            .foreign_same_name => try map.put(allocator, "Global", root_global_id),
            .wrong_name_same_scope => try map.put(allocator, "Global", parameter_other_id),
            .out_of_range => try map.put(allocator, "Global", transformer.symbols.len),
        }

        var output_names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
        try reserveStandaloneExplicitGlobalShadows(
            allocator,
            &transformer,
            root,
            &.{reference_raw},
            &output_names,
        );
        try std.testing.expectEqualStrings("Global$1", output_names.get(parameter_global_id) orelse return error.MissingExactShadowRename);
        try std.testing.expectEqualStrings("Global$2", output_names.get(root_global_id) orelse return error.MissingRootShadowRename);
        try std.testing.expect(output_names.get(parameter_other_id) == null);
    }
}

test "#4819 standalone helper preamble resolves its emitted name through SymbolId" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "");
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    _ = try parser.parse();

    var runtime_aliases: std.StringHashMapUnmanaged([]const u8) = .empty;
    try runtime_aliases.put(allocator, "__extends", "__extends2");
    try runtime_aliases.put(allocator, "__generator", "__generator2");
    try runtime_aliases.put(allocator, "__rest", "__rest2");
    try runtime_aliases.put(allocator, "__async", "__async2");
    try runtime_aliases.put(allocator, "__asyncValues", "__asyncValues2");
    try runtime_aliases.put(allocator, "__values", "__values2");
    try runtime_aliases.put(allocator, "__read", "__read2");
    try runtime_aliases.put(allocator, "__publicField", "__publicField2");
    try runtime_aliases.put(allocator, "__tdz", "__tdz2");
    try runtime_aliases.put(allocator, "__classCallCheck", "__classCallCheck2");
    try runtime_aliases.put(allocator, "__classPrivateMethodInit", "__classPrivateMethodInit2");
    try runtime_aliases.put(allocator, "__classPrivateMethodGet", "__classPrivateMethodGet2");
    try runtime_aliases.put(allocator, "__zntcClassPrivateFieldSet", "__zntcClassPrivateFieldSet2");
    try runtime_aliases.put(allocator, "__callSuper", "__callSuper2");
    try runtime_aliases.put(allocator, "__superGet", "__superGet2");
    try runtime_aliases.put(allocator, "__superSet", "__superSet2");
    try runtime_aliases.put(allocator, "__taggedTemplateLiteral", "__taggedTemplateLiteral2");
    try runtime_aliases.put(allocator, "__name", "__name2");
    try runtime_aliases.put(allocator, "__wrapRegExp", "__wrapRegExp2");
    try runtime_aliases.put(allocator, "__await", "__await2");
    try runtime_aliases.put(allocator, "__asyncGenerator", "__asyncGenerator2");
    try runtime_aliases.put(allocator, "__yieldStar", "__yieldStar2");
    try runtime_aliases.put(allocator, "__metadata", "__metadata2");
    try runtime_aliases.put(allocator, "__using", "__using2");
    try runtime_aliases.put(allocator, "__callDispose", "__callDispose2");
    try runtime_aliases.put(allocator, "__classCheckPrivateStaticAccess", "__classCheckPrivateStaticAccess2");
    try runtime_aliases.put(allocator, "__classCheckPrivateStaticFieldDescriptor", "__classCheckPrivateStaticFieldDescriptor2");
    try runtime_aliases.put(allocator, "__classStaticPrivateFieldSpecGet", "__classStaticPrivateFieldSpecGet2");
    try runtime_aliases.put(allocator, "__classStaticPrivateFieldSpecSet", "__classStaticPrivateFieldSpecSet2");
    try runtime_aliases.put(allocator, "__arrayLikeToArray", "__arrayLikeToArray2");
    try runtime_aliases.put(allocator, "__toConsumableArray", "__toConsumableArray2");
    try runtime_aliases.put(allocator, "__assertThisInitialized", "__assertThisInitialized2");
    try runtime_aliases.put(allocator, "__assertThisUninitialized", "__assertThisUninitialized2");
    try runtime_aliases.put(allocator, "__possibleConstructorReturn", "__possibleConstructorReturn2");
    try runtime_aliases.put(allocator, "__decorateClass", "__decorateClass2");
    try runtime_aliases.put(allocator, "__decorateParam", "__decorateParam2");
    try runtime_aliases.put(allocator, "__defProp2", "__defProp22");
    try runtime_aliases.put(allocator, "__getOwnPropDesc", "__getOwnPropDesc2");
    try runtime_aliases.put(allocator, "__esDecorate", "__esDecorate2");
    try runtime_aliases.put(allocator, "__runInitializers", "__runInitializers2");
    try runtime_aliases.put(allocator, "__setFunctionName", "__setFunctionName2");
    try runtime_aliases.put(allocator, "__propKey", "__propKey2");
    var helper_scope_map: std.StringHashMapUnmanaged(usize) = .empty;
    try helper_scope_map.put(allocator, "__extends2", 0);
    try helper_scope_map.put(allocator, "__generator2", 1);
    try helper_scope_map.put(allocator, "__rest2", 2);
    try helper_scope_map.put(allocator, "__async2", 3);
    try helper_scope_map.put(allocator, "__asyncValues2", 4);
    try helper_scope_map.put(allocator, "__values2", 5);
    try helper_scope_map.put(allocator, "__read2", 6);
    try helper_scope_map.put(allocator, "__taggedTemplateLiteral2", 7);
    try helper_scope_map.put(allocator, "__publicField2", 8);
    try helper_scope_map.put(allocator, "__tdz2", 9);
    try helper_scope_map.put(allocator, "__classCallCheck2", 10);
    try helper_scope_map.put(allocator, "__classPrivateMethodInit2", 11);
    try helper_scope_map.put(allocator, "__classPrivateMethodGet2", 12);
    try helper_scope_map.put(allocator, "__callSuper2", 13);
    try helper_scope_map.put(allocator, "__superGet2", 14);
    try helper_scope_map.put(allocator, "__superSet2", 15);
    try helper_scope_map.put(allocator, "__zntcClassPrivateFieldSet2", 16);
    try helper_scope_map.put(allocator, "__name2", 17);
    try helper_scope_map.put(allocator, "__wrapRegExp2", 18);
    try helper_scope_map.put(allocator, "__await2", 19);
    try helper_scope_map.put(allocator, "__asyncGenerator2", 20);
    try helper_scope_map.put(allocator, "__yieldStar2", 21);
    try helper_scope_map.put(allocator, "__metadata2", 22);
    try helper_scope_map.put(allocator, "__using2", 23);
    try helper_scope_map.put(allocator, "__callDispose2", 24);
    try helper_scope_map.put(allocator, "__classCheckPrivateStaticAccess2", 25);
    try helper_scope_map.put(allocator, "__classCheckPrivateStaticFieldDescriptor2", 26);
    try helper_scope_map.put(allocator, "__classStaticPrivateFieldSpecGet2", 27);
    try helper_scope_map.put(allocator, "__classStaticPrivateFieldSpecSet2", 28);
    try helper_scope_map.put(allocator, "__arrayLikeToArray2", 29);
    try helper_scope_map.put(allocator, "__toConsumableArray2", 30);
    try helper_scope_map.put(allocator, "__assertThisInitialized2", 31);
    try helper_scope_map.put(allocator, "__assertThisUninitialized2", 32);
    try helper_scope_map.put(allocator, "__possibleConstructorReturn2", 33);
    try helper_scope_map.put(allocator, "__decorateClass2", 34);
    try helper_scope_map.put(allocator, "__decorateParam2", 35);
    try helper_scope_map.put(allocator, "__defProp22", 36);
    try helper_scope_map.put(allocator, "__getOwnPropDesc2", 37);
    try helper_scope_map.put(allocator, "__esDecorate2", 38);
    try helper_scope_map.put(allocator, "__runInitializers2", 39);
    try helper_scope_map.put(allocator, "__setFunctionName2", 40);
    try helper_scope_map.put(allocator, "__propKey2", 41);
    var helper_symbols = [_]@import("semantic/symbol.zig").Symbol{
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__extends2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__generator2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__rest2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__async2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__asyncValues2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__values2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__read2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__taggedTemplateLiteral2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__publicField2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__tdz2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__classCallCheck2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__classPrivateMethodInit2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__classPrivateMethodGet2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__callSuper2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__superGet2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__superSet2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__zntcClassPrivateFieldSet2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__name2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__wrapRegExp2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__await2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__asyncGenerator2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__yieldStar2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__metadata2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__using2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__callDispose2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__classCheckPrivateStaticAccess2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__classCheckPrivateStaticFieldDescriptor2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__classStaticPrivateFieldSpecGet2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__classStaticPrivateFieldSpecSet2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__arrayLikeToArray2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__toConsumableArray2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__assertThisInitialized2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__assertThisUninitialized2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__possibleConstructorReturn2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__decorateClass2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__decorateParam2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__defProp22",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__getOwnPropDesc2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__esDecorate2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__runInitializers2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__setFunctionName2",
        },
        .{
            .name = @import("lexer/token.zig").Span.EMPTY,
            .scope_id = .none,
            .kind = .import_binding,
            .declaration_span = @import("lexer/token.zig").Span.EMPTY,
            .synthetic_name = "__propKey2",
        },
    };
    for (&helper_symbols) |*symbol| {
        symbol.scope_id = @fromBackingInt(@intCast(0));
        symbol.synthetic_kind = .runtime_helper_preamble;
    }
    var helper_symbol_ids: std.StringHashMapUnmanaged(@import("semantic/symbol.zig").SymbolId) = .empty;
    var alias_entries = runtime_aliases.iterator();
    while (alias_entries.next()) |entry| {
        const raw_id = helper_scope_map.get(entry.value_ptr.*) orelse return error.MissingRuntimeHelperAliasSymbol;
        const base_name = if (std.mem.eql(u8, entry.key_ptr.*, "__zntcClassPrivateFieldSet"))
            "__classPrivateFieldSet"
        else
            entry.key_ptr.*;
        try helper_symbol_ids.put(allocator, base_name, @fromBackingInt(@intCast(raw_id)));
    }
    var transformer = try Transformer.init(allocator, &parser.ast, .{});
    defer transformer.deinit();
    transformer.runtime_helper_aliases = runtime_aliases;
    transformer.runtime_helper_symbol_ids = helper_symbol_ids;
    transformer.helper_scope_map = helper_scope_map;
    transformer.symbols = &helper_symbols;
    transformer.semantic_edit_enabled = true;

    const resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__extends", false);
    try std.testing.expectEqualStrings("__extends2", resolved);
    const generator_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__generator", false);
    try std.testing.expectEqualStrings("__generator2", generator_resolved);
    const rest_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__rest", false);
    try std.testing.expectEqualStrings("__rest2", rest_resolved);
    const async_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__async", false);
    try std.testing.expectEqualStrings("__async2", async_resolved);
    const async_values_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__asyncValues", false);
    try std.testing.expectEqualStrings("__asyncValues2", async_values_resolved);
    const values_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__values", false);
    try std.testing.expectEqualStrings("__values2", values_resolved);
    const read_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__read", false);
    try std.testing.expectEqualStrings("__read2", read_resolved);
    const public_field_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__publicField", false);
    try std.testing.expectEqualStrings("__publicField2", public_field_resolved);
    const tdz_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__tdz", false);
    try std.testing.expectEqualStrings("__tdz2", tdz_resolved);
    const class_call_check_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__classCallCheck", false);
    try std.testing.expectEqualStrings("__classCallCheck2", class_call_check_resolved);
    const private_method_init_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__classPrivateMethodInit", false);
    try std.testing.expectEqualStrings("__classPrivateMethodInit2", private_method_init_resolved);
    const private_method_get_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__classPrivateMethodGet", false);
    try std.testing.expectEqualStrings("__classPrivateMethodGet2", private_method_get_resolved);
    const call_super_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__callSuper", false);
    try std.testing.expectEqualStrings("__callSuper2", call_super_resolved);
    const super_get_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__superGet", false);
    try std.testing.expectEqualStrings("__superGet2", super_get_resolved);
    const super_set_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__superSet", false);
    try std.testing.expectEqualStrings("__superSet2", super_set_resolved);
    const private_field_set_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__classPrivateFieldSet", false);
    try std.testing.expectEqualStrings("__zntcClassPrivateFieldSet2", private_field_set_resolved);
    const tagged_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__taggedTemplateLiteral", false);
    try std.testing.expectEqualStrings("__taggedTemplateLiteral2", tagged_resolved);
    const keep_names_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__name", false);
    try std.testing.expectEqualStrings("__name2", keep_names_resolved);
    const wrap_regex_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__wrapRegExp", false);
    try std.testing.expectEqualStrings("__wrapRegExp2", wrap_regex_resolved);
    const await_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__await", false);
    try std.testing.expectEqualStrings("__await2", await_resolved);
    const async_generator_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__asyncGenerator", false);
    try std.testing.expectEqualStrings("__asyncGenerator2", async_generator_resolved);
    const yield_star_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__yieldStar", false);
    try std.testing.expectEqualStrings("__yieldStar2", yield_star_resolved);
    const metadata_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__metadata", false);
    try std.testing.expectEqualStrings("__metadata2", metadata_resolved);
    const using_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__using", false);
    try std.testing.expectEqualStrings("__using2", using_resolved);
    const call_dispose_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__callDispose", false);
    try std.testing.expectEqualStrings("__callDispose2", call_dispose_resolved);
    const static_private_access_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__classCheckPrivateStaticAccess", false);
    try std.testing.expectEqualStrings("__classCheckPrivateStaticAccess2", static_private_access_resolved);
    const static_private_descriptor_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__classCheckPrivateStaticFieldDescriptor", false);
    try std.testing.expectEqualStrings("__classCheckPrivateStaticFieldDescriptor2", static_private_descriptor_resolved);
    const static_private_get_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__classStaticPrivateFieldSpecGet", false);
    try std.testing.expectEqualStrings("__classStaticPrivateFieldSpecGet2", static_private_get_resolved);
    const static_private_set_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__classStaticPrivateFieldSpecSet", false);
    try std.testing.expectEqualStrings("__classStaticPrivateFieldSpecSet2", static_private_set_resolved);
    const array_like_to_array_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__arrayLikeToArray", false);
    try std.testing.expectEqualStrings("__arrayLikeToArray2", array_like_to_array_resolved);
    const to_consumable_array_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__toConsumableArray", false);
    try std.testing.expectEqualStrings("__toConsumableArray2", to_consumable_array_resolved);
    const assert_this_initialized_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__assertThisInitialized", false);
    try std.testing.expectEqualStrings("__assertThisInitialized2", assert_this_initialized_resolved);
    const assert_this_uninitialized_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__assertThisUninitialized", false);
    try std.testing.expectEqualStrings("__assertThisUninitialized2", assert_this_uninitialized_resolved);
    const possible_constructor_return_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__possibleConstructorReturn", false);
    try std.testing.expectEqualStrings("__possibleConstructorReturn2", possible_constructor_return_resolved);
    const decorate_class_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__decorateClass", false);
    try std.testing.expectEqualStrings("__decorateClass2", decorate_class_resolved);
    const decorate_param_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__decorateParam", false);
    try std.testing.expectEqualStrings("__decorateParam2", decorate_param_resolved);
    const def_prop_2_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__defProp2", false);
    try std.testing.expectEqualStrings("__defProp22", def_prop_2_resolved);
    const get_own_prop_desc_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__getOwnPropDesc", false);
    try std.testing.expectEqualStrings("__getOwnPropDesc2", get_own_prop_desc_resolved);
    const es_decorate_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__esDecorate", false);
    try std.testing.expectEqualStrings("__esDecorate2", es_decorate_resolved);
    const run_initializers_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__runInitializers", false);
    try std.testing.expectEqualStrings("__runInitializers2", run_initializers_resolved);
    const set_function_name_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__setFunctionName", false);
    try std.testing.expectEqualStrings("__setFunctionName2", set_function_name_resolved);
    const prop_key_resolved = try standaloneRuntimeHelperSymbolName(&transformer, "__propKey", false);
    try std.testing.expectEqualStrings("__propKey2", prop_key_resolved);

    const extends_id = transformer.runtime_helper_symbol_ids.get("__extends") orelse return error.MissingExtendsSymbolId;
    try transformer.runtime_helper_symbol_ids.put(allocator, "__extends", @fromBackingInt(@intCast(1)));
    try std.testing.expectError(
        error.TransformError,
        standaloneRuntimeHelperSymbolName(&transformer, "__extends", false),
    );
    try transformer.runtime_helper_symbol_ids.put(allocator, "__extends", extends_id);

    const original_kind = helper_symbols[0].synthetic_kind;
    helper_symbols[0].synthetic_kind = .runtime_helper_import;
    try std.testing.expectError(
        error.TransformError,
        standaloneRuntimeHelperSymbolName(&transformer, "__extends", false),
    );
    helper_symbols[0].synthetic_kind = original_kind;

    var final_renames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    try final_renames.put(allocator, @backingInt(extends_id), "mangled_extends");
    var final_output_names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    try final_output_names.put(allocator, @backingInt(extends_id), "late_extends");
    var name_resolver = StandaloneRuntimeHelperNameResolver{
        .transformer = &transformer,
        .final_renames = &final_renames,
        .final_output_names = &final_output_names,
    };
    try std.testing.expectEqualStrings("mangled_extends", try name_resolver.resolve("__extends", false));
    _ = final_renames.remove(@backingInt(extends_id));
    try std.testing.expectEqualStrings("late_extends", try name_resolver.resolve("__extends", false));

    var helper_aliases = runtime_aliases.iterator();
    while (helper_aliases.next()) |entry| {
        _ = transformer.helper_scope_map.remove(entry.value_ptr.*);
        const base_name = if (std.mem.eql(u8, entry.key_ptr.*, "__zntcClassPrivateFieldSet"))
            "__classPrivateFieldSet"
        else
            entry.key_ptr.*;
        try std.testing.expectEqualStrings(
            entry.value_ptr.*,
            try standaloneRuntimeHelperSymbolName(&transformer, base_name, false),
        );
    }

    // An alias in helper_scope_map cannot substitute for the canonical-base
    // to SymbolId producer record. This is the negative control for the old
    // name-to-ID recovery path.
    try transformer.helper_scope_map.put(allocator, "__extends2", 0);
    _ = transformer.runtime_helper_symbol_ids.remove("__extends");
    try std.testing.expectError(
        error.TransformError,
        standaloneRuntimeHelperSymbolName(&transformer, "__extends", false),
    );
}

test "#4819 standalone preamble-only helper keeps its producer SymbolId" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "");
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    try analyzer.analyze();
    var transformer = try Transformer.init(allocator, &parser.ast, .{
        .defer_runtime_helper_name_resolution = true,
    });
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;

    // No helper callsite exists. The exact SID is created with the preamble
    // declaration and indexed by its canonical runtime-helper export name.
    try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__classPrivateFieldSet", false);
    const symbol_id = transformer.runtime_helper_symbol_ids.get("__classPrivateFieldSet") orelse return error.MissingPreambleHelperSymbolId;
    const edited = (try transformer.finishSemanticEdit()) orelse return error.MissingSemanticEditResult;
    transformer.symbols = edited.symbols.items;
    transformer.scopes = edited.scopes;
    transformer.scope_maps = edited.scope_maps;
    transformer.scope_owner_map = edited.scope_owner_map;
    transformer.node_scope_provenance = edited.node_scope_provenance;
    transformer.source_owned_retirements = edited.source_owned_retirements;
    transformer.scope_history = edited.scope_history;
    transformer.helper_scope_map = edited.helper_scope_map;
    transformer.references = edited.references;

    const raw_id = @backingInt(symbol_id);
    try std.testing.expect(raw_id < transformer.symbols.len);
    const symbol = transformer.symbols[raw_id];
    try std.testing.expectEqual(@import("semantic/symbol.zig").SymbolKind.import_binding, symbol.kind);
    try std.testing.expectEqual(@as(?@import("semantic/symbol.zig").SyntheticKind, .runtime_helper_preamble), symbol.synthetic_kind);
    try std.testing.expectEqual(transformer.programScope(), symbol.scope_id);
    try std.testing.expectEqualStrings("__zntcClassPrivateFieldSet", symbol.synthetic_name);
    try std.testing.expectEqualStrings("__zntcClassPrivateFieldSet", try standaloneRuntimeHelperSymbolName(&transformer, "__classPrivateFieldSet", false));

    // The resolver must use the recorded ID even if the secondary name index
    // is absent; it must not recover identity from a matching local spelling.
    _ = transformer.helper_scope_map.remove("__zntcClassPrivateFieldSet");
    try std.testing.expectEqualStrings("__zntcClassPrivateFieldSet", try standaloneRuntimeHelperSymbolName(&transformer, "__classPrivateFieldSet", false));

    try transformer.helper_scope_map.put(allocator, "__zntcClassPrivateFieldSet", raw_id);
    _ = transformer.runtime_helper_symbol_ids.remove("__classPrivateFieldSet");
    try std.testing.expectError(
        error.TransformError,
        standaloneRuntimeHelperSymbolName(&transformer, "__classPrivateFieldSet", false),
    );
}

test "#4819 standalone extends preamble and call share the collision-free helper name" {
    const es5 = TranspileOptions{
        .es_target = .es5,
        .unsupported = @import("transformer/compat.zig").fromESTarget(.es5),
    };
    var r = try transpile(
        std.testing.allocator,
        "var __extends = 40; class Base {} class Child extends Base {} console.log(__extends, new Child() instanceof Base);",
        "input.js",
        es5,
    );
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "var __extends = 40") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "var __extends2 = function") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "__extends2(Child, _super)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "__extends(Child, _super)") == null);

    var minified_options = es5;
    minified_options.minify_whitespace = true;
    var minified = try transpile(
        std.testing.allocator,
        "var $eX = 40; class Base {} class Child extends Base {} console.log($eX, new Child() instanceof Base);",
        "input.js",
        minified_options,
    );
    defer minified.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, minified.code, "var $eX=40") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.code, "var $eX2=function") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.code, "$eX2(Child,_super)") != null);
    try std.testing.expect(std.mem.indexOf(u8, minified.code, "$eX(Child,_super)") == null);
}

test "#4760 es5 블록 스코핑은 심볼로 충돌을 판정한다 (#4758 · #4764 · 매개변수)" {
    const es5 = TranspileOptions{
        .es_target = .es5,
        .unsupported = @import("transformer/compat.zig").fromESTarget(.es5),
    };
    // #4758: 함수 본문 var 와 같은 이름의 블록 let — 합치면 바깥 x 를 덮는다.
    var r1 = try transpile(std.testing.allocator, "export function f() { var x = 0; { let x = 1; g(x); } return x; }", "/src/a.js", es5);
    defer r1.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r1.code, "var x$") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1.code, "var x = 0;") != null);

    // #4764: switch case 의 let 과 바깥 같은 이름.
    var r2 = try transpile(std.testing.allocator, "const value = 'outer'; export function f(k) { switch (k) { case 0: let value = 'zero'; g(value); } return value; }", "/src/b.js", es5);
    defer r2.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r2.code, "var value$") != null);

    // 매개변수와 같은 이름의 루프 변수 — var 가 되면 매개변수를 덮는다.
    var r3 = try transpile(std.testing.allocator, "export function f(key, items) { for (const key of items) g(key); return key; }", "/src/c.js", es5);
    defer r3.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r3.code, "key$") != null);

    // 형제 루프의 같은 이름은 클로저에 안 잡히면 합친다 — 불필요하게 바꾸지 않는다.
    var r4 = try transpile(std.testing.allocator, "export function f(n) { for (let i = 0; i < n; i++) g(i); for (let i = 0; i < n; i++) g(i); }", "/src/d.js", es5);
    defer r4.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r4.code, "i$") == null);
}

test "#4493 `undefined` 바인딩에 void 0 peephole 이 새지 않는다" {
    // 이 노드는 대입 대상인데도 tag 가 identifier_reference 라, value 위치를 무조건
    // emitNode 로 태우면 `undefined` → `void 0` peephole 이 발동한다.
    // `{undefined:void 0=1}` 은 대입 대상이 될 수 없어 **번들 전체가 SyntaxError** 다.
    // (`({undefined = 1} = o)` 는 문법상 합법 — 런타임에 read-only 전역 대입으로 실패할 뿐.)
    const src =
        \\function f(o) {
        \\  ({ undefined = 1 } = o);
        \\}
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "void 0=") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "undefined:undefined=1") != null);
}

test "#4493 rename 이 없으면 shorthand+기본값 출력은 그대로 (회귀 0)" {
    // mangler 를 끄면 value 위치도 원본 이름이므로 emit 이 바뀌지 않아야 한다.
    const src =
        \\function f(o) {
        \\  let stackWeight;
        \\  ({ stackWeight = 1 } = o);
        \\  return stackWeight;
        \\}
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "stackWeight:stackWeight=1") != null);
}

// ================================================================
// #4515 — #4493 잔여 4건 (전부 별개 루트커즈)
// ================================================================

test "#4515 `{ undefined }` 객체 리터럴 shorthand 가 `{void 0}` 로 새지 않는다" {
    // shorthand 는 노드 **하나**가 프로퍼티 이름(키)이자 값이다. 값 쪽 peephole
    // (`undefined` → `void 0`)이 발동하면 키 자리에 `void 0` 이 앉아 `{void 0}` →
    // 번들 전체가 SyntaxError. 치환이 걸리면 longhand 로 펼쳐 키를 원본으로 고정해야 한다.
    const src =
        \\export const o = { undefined };
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer r.deinit(std.testing.allocator);
    // 버그 시: `{void 0}` (SyntaxError)
    try std.testing.expect(std.mem.indexOf(u8, r.code, "{void 0}") == null);
    // 키는 원본 이름으로 보존 + 값만 치환 → `{undefined:void 0}`
    try std.testing.expect(std.mem.indexOf(u8, r.code, "undefined:void 0") != null);
}

test "#4515 정상 객체 리터럴 shorthand 는 확장되지 않는다 (회귀 0)" {
    // 치환이 없으면 shorthand 유지 — 무조건 펼치면 size 회귀다.
    const src =
        \\export function f(alpha, beta) { return { alpha, beta }; }
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "{alpha,beta}") != null);
}

test "#4515 `({undefined = 1} = o)` 대입 대상에는 peephole 이 발동하지 않는다" {
    // 대입 대상 자리인데 태그는 `identifier_reference` 라, 값 전용 치환을 그대로 태우면
    // `{undefined:void 0=1}` — 대입 대상이 될 수 없어 SyntaxError.
    // (`({undefined = 1} = o)` 는 문법상 합법 — 런타임 TypeError 일 뿐이다.)
    const src =
        \\export function f(o) { ({ undefined = 1 } = o); }
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "void 0=") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "undefined:undefined=1") != null);
}

test "#4515 패턴의 computed key 가 semantic 참조로 잡힌다 (DCE 방지)" {
    // analyzer 가 패턴 프로퍼티의 computed key(`[k]`)를 방문하지 않아 `k` 에 읽기 참조가
    // 안 잡혔다 → DCE/const-inline 이 선언을 지우는데 codegen 은 key 를 원본 이름으로
    // 내보낸다 → ReferenceError. 여기서는 `k` 가 **사용된 것으로** 집계돼 rename 이
    // 키 안쪽까지 따라오는지로 관측한다.
    const src =
        \\export function f(o) {
        \\  const someKeyName = "kk";
        \\  let target;
        \\  ({ [someKeyName]: target = 1 } = o);
        \\  return target;
        \\}
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer r.deinit(std.testing.allocator);
    // computed key 안의 식별자가 rename 을 따라가야 한다 — 원본 이름이 남아 있으면
    // 참조가 안 잡혀 선언만 지워지는(또는 리네임 불일치) 상태다.
    try std.testing.expect(std.mem.indexOf(u8, r.code, "[someKeyName]") == null);
}

test "#4515 선언형 패턴의 computed key 도 동일 (let/const predeclare 경로)" {
    // let/const 는 predeclare 경로라 registerBinding 을 안 타고
    // visitBindingPatternExpressions 로 빠진다 — 거기에도 computed key 방문이 필요하다.
    const src =
        \\export function f(o) {
        \\  const someKeyName = "kk";
        \\  const { [someKeyName]: target } = o;
        \\  return target;
        \\}
    ;
    var r = try transpile(std.testing.allocator, src, "/src/a.js", .{
        .minify_identifiers = true,
        .minify_whitespace = true,
        .minify_syntax = true,
    });
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "[someKeyName]") == null);
}

test "#4392 refresh hook-sig: long signature (>1024B) not truncated/aborted" {
    // hook 이 많은 컴포넌트는 signature 문자열이 1024바이트를 넘는다. 과거
    // buildRefreshSigCall 의 고정 [1024]u8 버퍼는 초과 시 가짜 OOM 으로 transpile
    // 전체를 중단시켰다.
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(std.testing.allocator);
    try src.appendSlice(std.testing.allocator, "function App() {\n");
    var i: usize = 0;
    while (i < 120) : (i += 1) {
        var line: [40]u8 = undefined;
        const s = try std.fmt.bufPrint(&line, "  useHookNumber{d}();\n", .{i});
        try src.appendSlice(std.testing.allocator, s);
    }
    try src.appendSlice(std.testing.allocator, "  return null;\n}\n");

    var r = try transpile(std.testing.allocator, src.items, "/src/App.tsx", .{
        .react_refresh = true,
        .react_refresh_hook_signatures = true,
    });
    defer r.deinit(std.testing.allocator);
    // 가짜 OOM abort 없이 signature 전체(마지막 hook 포함)가 emit 되어야 한다.
    try std.testing.expect(std.mem.indexOf(u8, r.code, "$RefreshSig$") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.code, "useHookNumber119") != null);
}

// ============================================================
// #4481 — `return`/`throw` 직후 *괄호 안* 주석의 line terminator (ASI)
// ============================================================
//
// paren 이 투명해진(#4042) 뒤 `return ( /*c*/ g() )` 의 첫 출력 토큰은 `g` 다. 그런데
// 주석 flush 기준을 래퍼 span(`(` 위치)으로 잡으면 괄호 *안* 주석이 안 걸리고, 나중에
// emitComments 가 newline + indent 와 함께 출력한다 → `return` 은 ASI 로 끝나 undefined 를
// 반환하고(빌드 green, 값만 틀림) `throw` 는 `Illegal newline after throw` 로 죽는다.
// minify 없이도 재현되며, codegen 유닛 하네스는 주석을 배선하지 않아 여기서 가드한다.

test "#4481 return/throw 직후 괄호 안 주석은 inline (ASI 방지)" {
    var result = try transpileWithCallbackInternal(
        std.testing.allocator,
        "function f(g) { return ( /* inner */ g() ); }\nfunction h(g) { throw ( /* inner */ new Error(g) ); }\n",
        "input.js",
        .{},
        null,
        true,
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "return /* inner */ g()") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "throw /* inner */ new Error") != null);
    // 줄바꿈이 keyword 와 operand 사이에 끼면 안 된다.
    try std.testing.expect(std.mem.indexOf(u8, result.code, "return /* inner */\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.code, "throw /* inner */\n") == null);
}

// ============================================================
// #4482 — AST 미니파이어가 노드 태그를 바꾼 뒤의 load-bearing 괄호
// ============================================================
//
// `minify_syntax` 는 상수를 인라인하고 `-a` 를 **numeric_literal("-2")** 로 접는다.
// 그 순간 codegen 의 `exprNeedsParens` 가 보던 `.unary_expression` 태그가 사라져
// `.prefix` 이상 슬롯의 필수 괄호가 유실됐다 (`-2**2` = SyntaxError,
// `-2 .toString()` = 값이 문자열이 아닌 숫자 — silent). 폴딩은 transpile 레이어에서
// 일어나 codegen 유닛 하네스로는 재현되지 않으므로 여기서 가드한다.
// (`!0`/`void 0` peephole 은 codegen 레벨이라 load_bearing_paren.zig 가 커버.)

fn expectMinifiedCodeContains(source: []const u8, needle: []const u8) !void {
    var result = try transpileWithCallbackInternal(
        std.testing.allocator,
        source,
        "input.js",
        .{ .minify_syntax = true, .minify_whitespace = true },
        null,
        true,
    );
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    if (std.mem.indexOf(u8, result.code, needle) == null) {
        std.debug.print("\n#4482: \"{s}\" 가 출력에 없음:\n{s}\n", .{ needle, result.code });
        return error.LoadBearingParenLost;
    }
}

test "#4482 minify: 폴딩된 음수 리터럴이 ** 좌측이면 괄호" {
    // `-2**2` 는 SyntaxError — `**` 좌변에 단항이 직접 올 수 없다.
    try expectMinifiedCodeContains("const a = 2; g((-a) ** 2);", "(-2)**2");
}

test "#4482 minify: 폴딩된 음수 리터럴이 member object 면 괄호" {
    // `-2 .toString()` 은 `-(2 .toString())` 로 파싱된다 — 문자열 "-2" 가 아니라 숫자 -2.
    // 빌드는 통과하고 런타임 값만 틀리는 silent miscompile.
    try expectMinifiedCodeContains("const a = 2; g((-a).toString());", "(-2).toString");
}

test "#4482 minify: 음수 리터럴이 call callee / new callee 면 괄호" {
    try expectMinifiedCodeContains("const a = 2; g((-a)());", "(-2)()");
}

test "standalone keepNames exact helper handoff preserves ten native name environments" {
    const sources = [_][]const u8{
        "function read(){return 42}console.log(JSON.stringify([read.name,read()]));",
        "function read(){return this}console.log(read.name);",
        "const read=function(){};console.log(read.name);",
        "const read=()=>42;console.log(JSON.stringify([read.name,read()]));",
        "const __name=7;function read(){return __name}console.log(JSON.stringify([read.name,read()]));",
        "const $nm=8;function read(){return $nm}console.log(JSON.stringify([read.name,read()]));",
        "function run(__name,$nm){const read=function(){};return[read.name,__name,$nm]}console.log(JSON.stringify(run(7,8)));",
        "function r\\u0065ad(){return 42}console.log(JSON.stringify([r\\u0065ad.name,r\\u0065ad()]));",
        "function __proto__(){return 42}console.log(JSON.stringify([__proto__.name,__proto__()]));",
        "const Box=class Inner{};console.log(Box.name);",
    };
    for (sources, 0..) |source, index| for ([_]bool{ false, true }) |minify| {
        var result = try transpile(std.testing.allocator, source, "input.cjs", .{ .keep_names = true, .minify_identifiers = minify, .minify_whitespace = minify, .minify_syntax = minify, .module_format = .cjs });
        defer result.deinit(std.testing.allocator);
        const native = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", source }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(native.stdout);
        defer std.testing.allocator.free(native.stderr);
        const generated = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", result.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(generated.stdout);
        defer std.testing.allocator.free(generated.stderr);
        if (generated.stderr.len != 0 or !std.mem.eql(u8, native.stdout, generated.stdout)) std.debug.print("standalone keepNames case {d} min={any}: expected={s} actual={s} error={s} code={s}\n", .{ index, minify, native.stdout, generated.stdout, generated.stderr, result.code });
        try std.testing.expectEqualStrings("", native.stderr);
        try std.testing.expectEqualStrings("", generated.stderr);
        try std.testing.expectEqualStrings(native.stdout, generated.stdout);
    };
}

test "standalone keepNames no-rename files do not publish or initialize a candidate helper" {
    const sources = [_][]const u8{
        "function read(){return 42}console.log(read.name);",
        "let value=42;console.log(value);",
        "console.log(eval('typeof __name'));",
        "const define=Object.defineProperty;let reads=0;define(Object,'defineProperty',{configurable:true,get(){reads++;return define}});function read(){}console.log(JSON.stringify([read.name,reads]));",
        "'use strict';function read(){return this}console.log(read()===undefined);",
    };
    for (sources) |source| {
        var result = try transpile(std.testing.allocator, source, "input.cjs", .{ .keep_names = true, .module_format = .cjs });
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.has_helpers);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "var __name") == null);
        const native = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", source }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(native.stdout);
        defer std.testing.allocator.free(native.stderr);
        const generated = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", result.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(generated.stdout);
        defer std.testing.allocator.free(generated.stderr);
        try std.testing.expectEqualStrings("", generated.stderr);
        try std.testing.expectEqualStrings(native.stdout, generated.stdout);
    }
}

test "standalone keepNames shares a helper used by AST fields without parameter capture" {
    const source = "const key='field';class Box{[key]=function(){}}function run(value){const read=function(){};return[read.name,value,new Box().field.name]}console.log(JSON.stringify(run(7)));";
    var result = try transpile(std.testing.allocator, source, "input.cjs", .{ .keep_names = true, .minify_identifiers = true, .minify_whitespace = true, .minify_syntax = true, .module_format = .cjs, .unsupported = TransformOptions.compat.fromESTarget(.es5) });
    defer result.deinit(std.testing.allocator);
    const native = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", source }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
    defer std.testing.allocator.free(native.stdout);
    defer std.testing.allocator.free(native.stderr);
    const generated = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", result.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
    defer std.testing.allocator.free(generated.stdout);
    defer std.testing.allocator.free(generated.stderr);
    if (generated.stderr.len != 0) std.debug.print("keepNames AST/raw caller code={s}\nerror={s}\n", .{ result.code, generated.stderr });
    try std.testing.expectEqualStrings("", generated.stderr);
    try std.testing.expectEqualStrings(native.stdout, generated.stdout);
}

test "#4482 minify: 폴딩된 음수 리터럴 앞 단항 부호는 공백으로 끊는다" {
    // `--2` 는 prefix 감소 연산으로 오파싱 → SyntaxError (리터럴은 lvalue 가 아님).
    try expectMinifiedCodeContains("const a = 2; g(-(-a));", "- -2");
}

test "#4482 minify: 과잉 괄호 방지 — 양수 리터럴은 그대로" {
    // needle 이 `4`/`8` 이면 `(4)`/`(8)` 에도 매치해 과잉 괄호를 못 잡는다 → 호출 형태로 고정.
    try expectMinifiedCodeContains("const a = 2; g(a ** 2);", "g(4)");
    try expectMinifiedCodeContains("g(2 ** 3);", "g(8)");
    try expectMinifiedCodeContains("g(-(+t));", "g(-+t)");
    try expectMinifiedCodeContains("g(a ** -b);", "g(a**-b)");
    // 괄호로 감싸이는 피연산자 앞에는 공백을 넣지 않는다 (`- (-a-b)` 가 아니라 `-(-a-b)`).
    try expectMinifiedCodeContains("g(-(-a - b));", "g(-(-a-b))");
    try expectMinifiedCodeContains("g(a - (-b - a));", "g(a-(-b-a))");
    // `<<` 는 maximal-munch 로 먼저 떨어져 `<!--` 가 생기지 않는다 → 공백 불필요.
    try expectMinifiedCodeContains("g(x << !--b);", "g(x<<!--b)");
}

test "standalone keepNames candidate helper keeps its exact producer slot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var scanner = try Scanner.init(allocator, "");
    defer scanner.deinit();
    var parser = Parser.init(allocator, &scanner);
    _ = try parser.parse();

    var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
    try analyzer.analyze();
    var transformer = try Transformer.init(allocator, &parser.ast, .{
        .defer_runtime_helper_name_resolution = true,
    });
    defer transformer.deinit();
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.semantic_edit_enabled = true;

    // No helper callsite exists. The exact SID is created with the preamble
    // declaration and indexed by its canonical runtime-helper export name.
    try transformer.ensureStandaloneRuntimeHelperPreambleSymbol("__name", false);
    const symbol_id = transformer.runtime_helper_symbol_ids.get("__name") orelse return error.MissingPreambleHelperSymbolId;
    const edited = (try transformer.finishSemanticEdit()) orelse return error.MissingSemanticEditResult;
    transformer.symbols = edited.symbols.items;
    transformer.scopes = edited.scopes;
    transformer.scope_maps = edited.scope_maps;
    transformer.scope_owner_map = edited.scope_owner_map;
    transformer.node_scope_provenance = edited.node_scope_provenance;
    transformer.source_owned_retirements = edited.source_owned_retirements;
    transformer.scope_history = edited.scope_history;
    transformer.helper_scope_map = edited.helper_scope_map;
    transformer.references = edited.references;

    const raw_id = @backingInt(symbol_id);
    try std.testing.expect(raw_id < transformer.symbols.len);
    const symbol = transformer.symbols[raw_id];
    try std.testing.expectEqual(@import("semantic/symbol.zig").SymbolKind.import_binding, symbol.kind);
    try std.testing.expectEqual(@as(?@import("semantic/symbol.zig").SyntheticKind, .runtime_helper_preamble), symbol.synthetic_kind);
    try std.testing.expectEqual(transformer.programScope(), symbol.scope_id);
    try std.testing.expectEqualStrings("__name", symbol.synthetic_name);
    try std.testing.expectEqualStrings("__name", try standaloneRuntimeHelperSymbolName(&transformer, "__name", false));

    // The resolver must use the recorded ID even if the secondary name index
    // is absent; it must not recover identity from a matching local spelling.
    _ = transformer.helper_scope_map.remove("__name");
    try std.testing.expectEqualStrings("__name", try standaloneRuntimeHelperSymbolName(&transformer, "__name", false));

    try transformer.helper_scope_map.put(allocator, "__name", raw_id);
    _ = transformer.runtime_helper_symbol_ids.remove("__name");
    try std.testing.expectError(
        error.TransformError,
        standaloneRuntimeHelperSymbolName(&transformer, "__name", false),
    );
}

test "define ordinary callbacks preserve own arguments under outer parameter shadow" {
    const source = "function outer(arguments){return TOKEN(23)}console.log(outer([42]));";
    const cases = [_]struct { replacement: []const u8, expected: []const u8 }{
        .{ .replacement = "function(){return arguments[0];}", .expected = "23\n" },
        .{ .replacement = "()=>arguments[0]", .expected = "42\n" },
    };
    for (cases) |case| {
        for ([_]@import("transformer/compat.zig").ESTarget{ .es5, .es2017, .esnext }) |target| {
            for ([_]bool{ false, true }) |minify| {
                var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena.deinit();
                const a = arena.allocator();
                const result = try transpile(a, source, "input.cjs", .{
                    .define = &.{.{ .key = "TOKEN", .value = case.replacement }},
                    .unsupported = TransformOptions.compat.fromESTarget(target),
                    .minify_identifiers = minify,
                    .minify_syntax = minify,
                    .minify_whitespace = minify,
                });
                const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code } });
                if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, case.expected, actual.stdout))
                    std.debug.print("define arguments target={s} minify={} replacement={s} stdout={s} stderr={s} code={s}\n", .{ @tagName(target), minify, case.replacement, actual.stdout, actual.stderr, result.code });
                try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
                try std.testing.expectEqualStrings(case.expected, actual.stdout);
            }
        }
    }
}

test "define callback environments preserve ten native and lexical contexts" {
    const source = "function outer(arguments){const captured=13;return[TOKEN(23),arguments[0]]}console.log(JSON.stringify(outer([42])));";
    const replacements = [_][]const u8{
        "function(){return arguments[0];}",
        "()=>arguments[0]",
        "function(){return (()=>arguments[0])();}",
        "()=>(function(){return arguments[0];})(31)",
        "function(){return (arguments=[9])[0];}",
        "function(){return arguments+=1;}",
        "function(){return {arguments}.arguments[0];}",
        "function(){return arg\\u0075ments[0];}",
        "function(){return captured+arguments[0];}",
        "[function(){return arguments[0];},()=>arguments[0]][1]",
    };
    for (replacements, 0..) |replacement, index| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const expression = try std.fmt.allocPrint(a, "({s})", .{replacement});
        const oracle_source = try std.mem.replaceOwned(u8, a, source, "TOKEN", expression);
        const oracle = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", oracle_source } });
        try std.testing.expect(oracle.term == .exited and oracle.term.exited == 0);
        for ([_]@import("transformer/compat.zig").ESTarget{ .es5, .es2017, .esnext }) |target| {
            for ([_]bool{ false, true }) |minify| {
                const result = try transpile(a, source, "input.cjs", .{
                    .define = &.{.{ .key = "TOKEN", .value = replacement }},
                    .unsupported = TransformOptions.compat.fromESTarget(target),
                    .minify_identifiers = minify,
                    .minify_syntax = minify,
                    .minify_whitespace = minify,
                });
                const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code } });
                if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, oracle.stdout, actual.stdout))
                    std.debug.print("define callback case={d} target={s} minify={} oracle={s} actual={s} stderr={s} code={s}\n", .{ index, @tagName(target), minify, oracle.stdout, actual.stdout, actual.stderr, result.code });
                try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
                try std.testing.expectEqualStrings(oracle.stdout, actual.stdout);
            }
            try checkDefineCallbackBirth(a, source, replacement, target, if (index == 1) 0 else 1);
        }
    }
}

fn checkDefineCallbackBirth(a: std.mem.Allocator, source: []const u8, replacement: []const u8, target: TransformOptions.compat.ESTarget, expected_native_reads: usize) !void {
    const utils = @import("transformer/output_scope_test_utils.zig");
    const symbol_mod = @import("semantic/symbol.zig");
    var scanner = try Scanner.init(a, source);
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".cjs");
    _ = try parser.parse();
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.enable_stmt_info = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    const source_symbol_count = analyzer.symbols.items.len;
    var t = try Transformer.init(a, &parser.ast, .{ .define = &.{.{ .key = "TOKEN", .value = replacement }}, .unsupported = TransformOptions.compat.fromESTarget(target), .emit_runtime_helper_imports = false });
    try t.initSymbolIds(analyzer.symbol_ids.items);
    t.symbols = analyzer.symbols.items;
    t.references = analyzer.references.items;
    t.scopes = analyzer.scopes.items;
    t.scope_maps = analyzer.scope_maps.items;
    t.scope_owner_map = analyzer.scope_owner_map;
    t.node_scope_provenance = analyzer.node_scope_provenance;
    t.source_owned_retirements = analyzer.source_owned_retirements;
    t.scope_history = analyzer.scope_history;
    t.unresolved_references = &analyzer.unresolved_references;
    t.semantic_edit_enabled = true;
    const output = try t.transform();
    try std.testing.expect(t.define_native_arguments_owner == null);
    var parents = try utils.buildParentMap(a, t.ast, output);
    var owners: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var live = parents.keyIterator();
    while (live.next()) |raw| if (t.outputOwnedScope(@fromBackingInt(raw.*))) |scope| {
        try owners.put(a, raw.*, @backingInt(scope));
    };
    const editor = &t.semantic_editor.?;
    var origins = t.native_arguments_reference_origins.iterator();
    var count: usize = 0;
    while (origins.next()) |entry| {
        const raw = entry.key_ptr.*;
        const origin = entry.value_ptr.*;
        try std.testing.expect(parents.contains(raw));
        const id = @backingInt(origin.symbol_id);
        try std.testing.expect(id >= source_symbol_count);
        var ancestor = parents.get(raw).?;
        while (t.ast.nodes.items[ancestor].tag != .function_expression) ancestor = parents.get(ancestor).?;
        try std.testing.expect(ancestor >= t.parser_node_count);
        try std.testing.expectEqual(@as(?ScopeId, origin.owner_scope), t.outputOwnedScope(@fromBackingInt(ancestor)));
        const enclosing_scope = utils.expectedScope(t.ast, output, &parents, &owners, parents.get(ancestor).?).?;
        try std.testing.expectEqual(enclosing_scope, editor.scopes.items[origin.owner_scope.toIndex()].parent);
        const actual_scope = utils.expectedScope(t.ast, output, &parents, &owners, raw).?;
        try std.testing.expectEqual(actual_scope, origin.scope);
        const row = (try editor.referenceForNode(@fromBackingInt(raw))).?;
        const coordinate = utils.expectedStatementCoordinates(t.ast, &parents, raw).?;
        try std.testing.expectEqual(coordinate.stmt_idx, row.stmt_idx);
        try std.testing.expectEqual(coordinate.scope_stmt_idx, row.scope_stmt_idx);
        const node = t.ast.nodes.items[raw];
        const expected_flags: symbol_mod.ReferenceFlags = if (node.tag == .assignment_target_identifier) blk: {
            const assignment = t.ast.nodes.items[parents.get(raw).?];
            try std.testing.expectEqual(ast_mod.Node.Tag.assignment_expression, assignment.tag);
            break :blk .{ .read = assignment.data.binary.flags != @backingInt(@import("lexer/token.zig").Kind.eq), .write = true };
        } else .{ .read = true };
        try std.testing.expectEqualDeep(expected_flags, row.flags);
        try std.testing.expectEqualDeep(expected_flags, origin.flags);
        try std.testing.expectEqual(origin.symbol_id, row.symbol_id);
        try std.testing.expectEqual(actual_scope, row.scope_id);
        try std.testing.expectEqual(@as(?u32, id), t.getSymbolIdAt(@fromBackingInt(raw)));
        try std.testing.expectEqual(symbol_mod.SymbolKind.parameter, editor.symbols.items[id].kind);
        try std.testing.expectEqual(@as(?symbol_mod.SyntheticKind, .implicit_arguments), editor.symbols.items[id].synthetic_kind);
        try std.testing.expectEqual(origin.owner_scope, editor.symbols.items[id].scope_id);
        try std.testing.expectEqual(@as(?usize, id), editor.scope_maps.items[origin.owner_scope.toIndex()].get("arguments"));
        try std.testing.expectEqual(@as(u32, 1), editor.symbols.items[id].reference_count);
        try std.testing.expectEqual(@as(u32, @intFromBool(expected_flags.write)), editor.symbols.items[id].write_count);
        try std.testing.expect(!t.explicit_global_reference_nodes.contains(raw));
        const declaration_coordinate = utils.expectedStatementCoordinates(t.ast, &parents, ancestor).?;
        var declarations: usize = 0;
        for (editor.references.items) |declaration| {
            if (declaration.symbol_id != origin.symbol_id or !declaration.flags.declare) continue;
            try std.testing.expect(declaration.node_index.isNone() and declaration.declaration_node_index.isNone());
            try std.testing.expectEqualDeep(@as(symbol_mod.ReferenceFlags, .{ .declare = true }), declaration.flags);
            try std.testing.expectEqual(origin.owner_scope, declaration.scope_id);
            try std.testing.expectEqual(declaration_coordinate.stmt_idx, declaration.stmt_idx);
            try std.testing.expectEqual(declaration_coordinate.scope_stmt_idx, declaration.scope_stmt_idx);
            declarations += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), declarations);
        count += 1;
    }
    try std.testing.expectEqual(expected_native_reads, count);
}

test "define callback arguments preserve private initializer branch instances" {
    const source = "class P{}class C extends P{#read=TOKEN;constructor(flag){if(flag)super();else super()}read(){return this.#read(23)}}console.log(new C(true).read(),new C(false).read());";
    for ([_][]const u8{ "function(){return arguments[0];}", "function(){return arguments[0]=31;}" }) |replacement| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const expression = try std.fmt.allocPrint(a, "({s})", .{replacement});
        const oracle_source = try std.mem.replaceOwned(u8, a, source, "TOKEN", expression);
        const oracle = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", oracle_source } });
        try std.testing.expect(oracle.term == .exited and oracle.term.exited == 0);
        for ([_]@import("transformer/compat.zig").ESTarget{ .es5, .es2017, .esnext }) |target| {
            for ([_]bool{ false, true }) |minify| {
                const result = try transpile(a, source, "input.cjs", .{
                    .define = &.{.{ .key = "TOKEN", .value = replacement }},
                    .unsupported = TransformOptions.compat.fromESTarget(target),
                    .keep_names = true,
                    .minify_identifiers = minify,
                    .minify_syntax = minify,
                    .minify_whitespace = minify,
                });
                const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code } });
                if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, oracle.stdout, actual.stdout))
                    std.debug.print("private define target={s} minify={} oracle={s} actual={s} stderr={s} code={s}\n", .{ @tagName(target), minify, oracle.stdout, actual.stdout, actual.stderr, result.code });
                try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
                try std.testing.expectEqualStrings(oracle.stdout, actual.stdout);
            }
        }
    }
}

test "#6193 nested erased enum proof preserves distinct source shadow identities before output walk" {
    const sources = [_][]const u8{
        "function outer() {\n  const enum Status { Ready = 42 }\n  return function read(Status) { return Status; };\n}\nconsole.log(typeof outer());",
        "function read() {\n  const enum Status { Ready = 42 }\n  { const Status = { Ready: 43 }; return Status.Ready; }\n}\nconsole.log(read());",
        "function read() {\n  const enum Status { Ready = 42 }\n  { const Status = {}; }\n  return 42;\n}\nconsole.log(read());",
        "function read() {\n  const enum Status { Ready = 42 }\n  try { throw { Ready: 43 }; }\n  catch (Status) { return Status.Ready; }\n}\nconsole.log(read());",
        "function make() {\n  const enum Status { Ready = 42 }\n  return class { read(Status) { return Status.Ready; } };\n}\nconsole.log(typeof make());",
    };
    for (sources) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const minify: TranspileOptions = .{ .minify_identifiers = true };
        var scanner = try Scanner.init(allocator, source);
        var parser = Parser.init(allocator, &scanner);
        parser.configureFromExtension(".unknown");
        const source_root = try parser.parse();
        try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
        try std.testing.expect(parser.source_mode == .js_lenient);

        var analyzer = SemanticAnalyzer.init(allocator, &parser.ast);
        analyzer.is_module = parser.is_module;
        analyzer.is_strict_mode = parser.is_strict_mode;
        try analyzer.analyze();

        var transformer = try Transformer.init(allocator, &parser.ast, .{});
        try transformer.initSymbolIds(analyzer.symbol_ids.items);
        transformer.symbols = analyzer.symbols.items;
        transformer.references = analyzer.references.items;
        transformer.scopes = analyzer.scopes.items;
        transformer.scope_maps = analyzer.scope_maps.items;
        transformer.scope_owner_map = analyzer.scope_owner_map;
        transformer.node_scope_provenance = analyzer.node_scope_provenance;
        transformer.source_owned_retirements = analyzer.source_owned_retirements;
        transformer.scope_history = analyzer.scope_history;
        transformer.helper_scope_map = analyzer.helper_scope_map;
        transformer.namespace_member_owners = &analyzer.namespace_member_owners;
        transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
        transformer.semantic_edit_enabled = true;
        transformer.unresolved_references = &analyzer.unresolved_references;

        var enum_binding: ast_mod.NodeIndex = .none;
        for (parser.ast.nodes.items) |node| {
            if (node.tag == .ts_enum_declaration) enum_binding = parser.ast.readExtraNode(node.data.extra, ast_mod.EnumExtra.name);
        }
        try std.testing.expect(!enum_binding.isNone());
        const enum_id = transformer.symbol_ids.items[@backingInt(enum_binding)] orelse return error.MissingSourceEnumIdentity;
        var shadow_binding: ast_mod.NodeIndex = .none;
        for (parser.ast.nodes.items, 0..) |node, raw| {
            if (node.tag == .binding_identifier and raw != @backingInt(enum_binding) and std.mem.eql(u8, parser.ast.getText(node.span), "Status")) shadow_binding = @fromBackingInt(@as(u32, @intCast(raw)));
        }
        try std.testing.expect(!shadow_binding.isNone());
        const shadow_id = transformer.symbol_ids.items[@backingInt(shadow_binding)] orelse return error.MissingSourceShadowIdentity;
        const shadow_scope = analyzer.symbols.items[shadow_id].scope_id;
        try std.testing.expect(enum_id != shadow_id);
        try std.testing.expect(analyzer.symbols.items[enum_id].scope_id != shadow_scope);
        const output_root = try transformer.visitNode(source_root);
        const reachable = try ast_walk.collectReachableNodeIndicesFrom(allocator, transformer.ast, output_root);
        var surviving_shadows: usize = 0;
        for (reachable) |raw| {
            const node = transformer.ast.getNode(@fromBackingInt(raw));
            if (node.tag != .binding_identifier and node.tag != .identifier_reference) continue;
            if (!std.mem.eql(u8, transformer.ast.getText(node.span), "Status")) continue;
            try std.testing.expectEqual(@as(?u32, shadow_id), transformer.symbol_ids.items[raw]);
            surviving_shadows += 1;
        }
        try std.testing.expect(surviving_shadows > 0);
        const output_symbols = if (transformer.semantic_editor) |editor| editor.symbols.items else transformer.symbols;
        try std.testing.expectEqual(shadow_scope, output_symbols[shadow_id].scope_id);
        try std.testing.expect(constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
        try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
        transformer.symbol_ids.items[@backingInt(enum_binding)] = null;
        try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
        try std.testing.expect(!canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
        transformer.symbol_ids.items[@backingInt(enum_binding)] = shadow_id;
        try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
        transformer.symbol_ids.items[@backingInt(enum_binding)] = enum_id;
        transformer.symbol_ids.items[@backingInt(shadow_binding)] = enum_id;
        try std.testing.expect(!constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
        transformer.symbol_ids.items[@backingInt(shadow_binding)] = shadow_id;
        try std.testing.expect(constEnumIdentitiesAreAbsentOrExternalInOutput(&transformer, output_root));
        try std.testing.expect(canMangleWithTransformSemanticAfterEdit(minify, &parser, &transformer, output_root));
    }
}

test "R1 standalone production mangling consumes the edited source graph" {
    const a = std.testing.allocator;
    const profile = @import("profile.zig");
    profile.resetForTest();
    profile.setIoForTest(std.testing.io);
    profile.addFromCsv("semantic");
    defer profile.resetForTest();
    const cases = [_]struct {
        name: []const u8,
        filename: []const u8,
        source: []const u8,
        options: TranspileOptions = .{},
        expected: []const u8 = "42\n",
        parse_error: bool = false,
        external_name: ?[]const u8 = null,
        final_binding_count: usize = 0,
    }{
        .{ .name = "strict-js", .filename = "input.cjs", .source = "function read(value){return value+1}console.log(read(41));" },
        .{ .name = "typed-js", .filename = "input.ts", .source = "type Value=number;const value:Value=42;console.log(value);" },
        .{ .name = "lenient-type-erasure", .filename = "input.unknown", .source = "type Value=number;const value:Value=42;console.log(value);" },
        .{ .name = "lenient-namespace", .filename = "input.unknown", .source = "namespace N{export const value=42}console.log(N.value);" },
        .{ .name = "lenient-const-enum", .filename = "input.unknown", .source = "const enum E{A=42}console.log(E.A);" },
        .{ .name = "lenient-ambient-namespace", .filename = "input.unknown", .source = "declare namespace Types{const value:number}console.log(42);" },
        .{ .name = "namespace-export-import-equals", .filename = "input.unknown", .source = "namespace Source{export const value=42}namespace N{export import Alias=Source}console.log(N.Alias.value);" },
        .{ .name = "namespace-require-import-equals", .filename = "input.unknown", .source = "namespace N{import Alias=require('./alias.cjs');export const value=Alias.value}console.log(N.value);" },
        .{ .name = "ts-mixed-runtime-import", .filename = "input.ts", .source = "import type{Value}from'./types';import{value}from'./alias.cjs';const answer:Value=value;console.log(answer);", .options = .{ .module_format = .cjs } },
        .{ .name = "stage3-metadata-ts", .filename = "input.ts", .source = "function dec(value:any){return value}@dec class C{static read(){return 42}}console.log(C.read());", .options = .{ .emit_decorator_metadata = true } },
        .{ .name = "stage3-metadata-js", .filename = "input.js", .source = "function dec(value){return value}@dec class C{static read(){return 42}}console.log(C.read());", .options = .{ .emit_decorator_metadata = true } },
        .{ .name = "stage3-metadata-flow", .filename = "input.js", .source = "function dec(value:any){return value}@dec class C{static read(){return 42}}console.log(C.read());", .options = .{ .flow = true, .emit_decorator_metadata = true } },
        .{ .name = "dynamic-eval", .filename = "input.cjs", .source = "function read(value){eval('value');return value}console.log(read(42));" },
        .{ .name = "refresh", .filename = "input.tsx", .source = "globalThis.$RefreshReg$=()=>{};globalThis.$RefreshSig$=()=>type=>type;function App(){return 42}console.log(App());", .options = .{ .react_refresh = true, .react_refresh_hook_signatures = true } },
        .{ .name = "type-import-value-global", .filename = "input.ts", .source = "globalThis.Thing=7;import type{Thing}from'ignored';console.log(Thing);", .expected = "7\n" },
        .{ .name = "type-import-short-a", .filename = "input.ts", .source = "globalThis.a=7;import type{a}from'ignored';const veryLongLocal=3;console.log(a+veryLongLocal);", .expected = "10\n" },
        .{ .name = "type-import-short-b", .filename = "input.ts", .source = "globalThis.b=7;import type{b}from'ignored';const firstLongLocal=1,secondLongLocal=2;console.log(b+firstLongLocal+secondLongLocal);", .expected = "10\n" },
        .{ .name = "type-import-short-a-six-slots", .filename = "input.ts", .source = "globalThis.a=7;import type{a}from'ignored';const longValue0=1,longValue1=2,longValue2=3,longValue3=4,longValue4=5,longValue5=6;console.log(a+longValue0+longValue1+longValue2+longValue3+longValue4+longValue5);", .expected = "28\n", .external_name = "a", .final_binding_count = 6 },
        .{ .name = "type-import-short-b-twenty-slots", .filename = "input.ts", .source = "globalThis.b=7;import type{b}from'ignored';const longValue0=1,longValue1=2,longValue2=3,longValue3=4,longValue4=5,longValue5=6,longValue6=7,longValue7=8,longValue8=9,longValue9=10,longValue10=11,longValue11=12,longValue12=13,longValue13=14,longValue14=15,longValue15=16,longValue16=17,longValue17=18,longValue18=19,longValue19=20;console.log(b+longValue0+longValue1+longValue2+longValue3+longValue4+longValue5+longValue6+longValue7+longValue8+longValue9+longValue10+longValue11+longValue12+longValue13+longValue14+longValue15+longValue16+longValue17+longValue18+longValue19);", .expected = "217\n", .external_name = "b", .final_binding_count = 20 },
        .{ .name = "type-default-value-global", .filename = "input.ts", .source = "globalThis.Thing=7;import type Thing from'ignored';console.log(Thing);", .expected = "7\n" },
        .{ .name = "type-namespace-value-global", .filename = "input.ts", .source = "globalThis.Thing=7;import type * as Thing from'ignored';console.log(Thing);", .expected = "7\n" },
        .{ .name = "type-inline-value-global", .filename = "input.ts", .source = "globalThis.Thing=7;import{type Thing}from'ignored';console.log(Thing);", .expected = "7\n" },
        .{ .name = "type-import-nested-runtime-shadow", .filename = "input.ts", .source = "import type{Model}from'./types';function read(Model:number){function nested(){return Model}const value:Model=Model+1;return nested()+value}console.log(read(4));", .expected = "9\n" },
        .{ .name = "type-import-shadow", .filename = "input.ts", .source = "globalThis.Thing=7;import type{Thing}from'ignored';function f(Thing){return Thing}console.log(Thing+f(3));", .expected = "10\n" },
        .{ .name = "type-import-write", .filename = "input.ts", .source = "globalThis.Thing=7;import type{Thing}from'ignored';Thing=11;console.log(Thing);", .expected = "11\n" },
        .{ .name = "type-import-typeof", .filename = "input.ts", .source = "globalThis.Thing=7;import type{Thing}from'ignored';console.log(typeof Thing);", .expected = "number\n" },
        .{ .name = "type-import-copy", .filename = "input.ts", .source = "globalThis.Thing=7;import type{Thing}from'ignored';console.log(true?Thing:0);", .options = .{ .minify_syntax = true }, .expected = "7\n" },
        .{ .name = "type-import-dynamic", .filename = "input.ts", .source = "globalThis.Thing=7;import type{Thing}from'ignored';console.log(eval('Thing'),Thing);", .expected = "7 7\n" },
        .{ .name = "escaped-source-identity", .filename = "input.cjs", .source = "const \\u0078=42;console.log(x);" },
        .{ .name = "ts-export-assignment", .filename = "input.ts", .source = "const value=42;console.log(value);export=value;", .options = .{ .module_format = .cjs } },
        .{ .name = "flow-namespace-parser-rejection", .filename = "input.js", .source = "namespace N{export const value=42}console.log(N.value);", .options = .{ .flow = true }, .parse_error = true },
        .{ .name = "es5-loop-owner", .filename = "input.js", .source = "let f;for(let value of [42])f=()=>value;console.log(f());", .options = .{ .es_target = .es5 } },
        .{ .name = "generator-external-use-scope", .filename = "input.ts", .source = "export function* gen(items){for(const value of items){const doubled=yield value;record(doubled)}}globalThis.record=v=>console.log(v);const it=gen([4]);it.next();it.next(42);", .options = .{ .es_target = .es5, .module_format = .cjs } },
        .{ .name = "syntax-edit-identity", .filename = "input.js", .source = "function read(value){if(true)return value+0;return 0}console.log(read(42));", .options = .{ .minify_syntax = true } },
        .{ .name = "empty-arrow-external-use-scope", .filename = "input.js", .source = "console.log((()=>Number('42'))());", .options = .{ .minify_syntax = true } },
        .{ .name = "object-rest-helpers", .filename = "input.js", .source = "const {unused,...value}={unused:0,answer:42};console.log(value.answer);", .options = .{ .es_target = .es5 } },
        .{ .name = "minify-function-owner", .filename = "input.cjs", .source = "console.log((true?function(){return 42}:()=>0)());", .options = .{ .minify_syntax = true } },
        .{ .name = "minify-class-owner", .filename = "input.cjs", .source = "const C=true?class Inner{static read(){return 42}}:class{};console.log(C.read());", .options = .{ .minify_syntax = true } },
        .{ .name = "minify-block-owner", .filename = "input.cjs", .source = "if(true){let value=42;let get=()=>value;console.log(get())}", .options = .{ .minify_syntax = true } },
        .{ .name = "minify-chained-owner", .filename = "input.cjs", .source = "console.log((true?(false?0:function(){return 42}):0)());", .options = .{ .minify_syntax = true } },
        // These source modes are not public live-import fallback examples:
        // the standalone parser rejects root module syntax before analysis.
        .{ .name = "unknown-root-import", .filename = "input.unknown", .source = "import{value}from'./alias.cjs';console.log(value);", .parse_error = true },
        .{ .name = "unknown-root-export", .filename = "input.unknown", .source = "const value=42;export=value;", .parse_error = true },
    };
    var post_consumers: usize = 0;
    var mismatches: usize = 0;
    for (cases) |case| {
        profile.resetCounters();
        var options = case.options;
        options.minify_identifiers = true;
        var result = transpile(a, case.source, case.filename, options) catch |err| {
            std.debug.print("R1_SOURCE name={s} error={s} semanticCalls={d} parseErrorExpected={any}\n", .{ case.name, @errorName(err), profile.count(.semantic), case.parse_error });
            if (err != error.ParseError or !case.parse_error) mismatches += 1;
            continue;
        };
        defer result.deinit(a);
        const semantic_calls = profile.count(.semantic);
        if (semantic_calls > 1) post_consumers += 1;
        if (case.external_name) |external| {
            // Independent emitted-AST check: these exact sources have one
            // global assignment, then their one const declaration, then log.
            // Select binding edges by position; no name-to-SID inference.
            var output_arena = std.heap.ArenaAllocator.init(a);
            defer output_arena.deinit();
            const output_allocator = output_arena.allocator();
            var output_scanner = try Scanner.init(output_allocator, result.code);
            var output_parser = Parser.init(output_allocator, &output_scanner);
            output_parser.configureFromExtension(".cjs");
            const output_root = try output_parser.parse();
            try std.testing.expectEqual(@as(usize, 0), output_parser.errors.items.len);
            const statements = output_parser.ast.getNode(output_root).data.list;
            try std.testing.expect(statements.len >= 3);
            const declaration = output_parser.ast.getNode(@fromBackingInt(output_parser.ast.extra_data.items[statements.start + 1]));
            try std.testing.expectEqual(.variable_declaration, declaration.tag);
            const declaration_start = output_parser.ast.readExtra(declaration.data.extra, 1);
            const declaration_len = output_parser.ast.readExtra(declaration.data.extra, 2);
            try std.testing.expectEqual(case.final_binding_count, declaration_len);
            for (output_parser.ast.extra_data.items[declaration_start..][0..declaration_len]) |raw| {
                const declarator = output_parser.ast.nodes.items[raw];
                try std.testing.expectEqual(.variable_declarator, declarator.tag);
                const binding_node = output_parser.ast.getNode(output_parser.ast.readExtraNode(declarator.data.extra, 0));
                try std.testing.expectEqual(.binding_identifier, binding_node.tag);
                try std.testing.expect(!Scanner.identifierValueEquals(output_parser.ast.getText(binding_node.data.string_ref), external));
            }
        }
        if (case.parse_error) mismatches += 1;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "alias.cjs", .data = "module.exports={value:42};" });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "output.cjs", .data = result.code });
        const output = try tmp.dir.realPathFileAlloc(std.testing.io, "output.cjs", a);
        defer a.free(output);
        const runtime = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", output } });
        defer a.free(runtime.stdout);
        defer a.free(runtime.stderr);
        const matches = runtime.term == .exited and runtime.term.exited == 0 and std.mem.eql(u8, runtime.stdout, case.expected);
        if (!matches) mismatches += 1;
        std.debug.print("R1_SOURCE name={s} semanticCalls={d} diagnostics={d} runtimeMatches={any} stdout={s}\n{s}\n", .{ case.name, semantic_calls, result.diagnostics.len, matches, runtime.stdout, runtime.stderr });
    }
    std.debug.print("R1_TOTAL sources={d} postConsumerInputs={d} outcomeMismatches={d}\n", .{ cases.len, post_consumers, mismatches });
    try std.testing.expectEqual(@as(usize, 0), mismatches);
    try std.testing.expectEqual(@as(usize, 0), post_consumers);
}

test "R1 standalone dead function optimization consumes its actual source closure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "(function unused(p){const local=p;return local});console.log(42);",
        "(function unused(p){const local=arguments[0];return local});console.log(42);",
    }) |source| {
        var result = try transpile(a, source, "input.cjs", .{ .minify_syntax = true, .minify_identifiers = true });
        defer result.deinit(a);
        try std.testing.expect(std.mem.indexOf(u8, result.code, "function") == null);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "output.cjs", .data = result.code });
        const path = try tmp.dir.realPathFileAlloc(std.testing.io, "output.cjs", a);
        const runtime = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", path } });
        try std.testing.expect(runtime.term == .exited and runtime.term.exited == 0);
        try std.testing.expectEqualStrings("42\n", runtime.stdout);
    }
}

test "R1 standalone type import erasure externalizes the actual source value read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "globalThis.Thing=7;import type{Thing}from'ignored';console.log(Thing);";
    var scanner = try Scanner.init(a, source);
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".ts");
    const source_root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_ts = true;
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_exact_declaration_anchors = true;
    analyzer.enable_source_external_origins = true;
    try analyzer.analyze();
    const source_body = parser.ast.getNode(source_root).data.list;
    const imported = parser.ast.nodes.items[parser.ast.extra_data.items[source_body.start + 1]];
    try std.testing.expectEqual(.import_declaration, imported.tag);
    const spec = parser.ast.nodes.items[parser.ast.extra_data.items[parser.ast.extra_data.items[imported.data.extra]]];
    try std.testing.expectEqual(.import_specifier, spec.tag);
    const binding = spec.data.binary.right;
    const source_sid = analyzer.symbol_ids.items[@backingInt(binding)].?;
    try std.testing.expectEqual(.import_binding, analyzer.symbols.items[source_sid].kind);
    const source_statement = parser.ast.nodes.items[parser.ast.extra_data.items[source_body.start + source_body.len - 1]];
    const source_call = parser.ast.getNode(source_statement.data.unary.operand);
    try std.testing.expectEqual(.call_expression, source_call.tag);
    const read: ast_mod.NodeIndex = @fromBackingInt(parser.ast.extra_data.items[parser.ast.extra_data.items[source_call.data.extra + 1]]);
    try std.testing.expectEqual(@as(?u32, source_sid), analyzer.symbol_ids.items[@backingInt(read)]);
    var source_scope: ?@import("semantic/scope.zig").ScopeId = null;
    for (analyzer.references.items) |row| if (row.node_index == read) {
        source_scope = row.scope_id;
    };
    try std.testing.expect(source_scope != null);
    var transformer = try Transformer.initFromOwnedAst(a, &parser.ast, .{ .defer_runtime_helper_name_resolution = false });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    transformer.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
    transformer.record_explicit_global_references = true;
    transformer.semantic_edit_enabled = true;
    const pre_transform_scope_count = analyzer.scopes.items.len;
    const pre_transform_scope_history_event_count = analyzer.scope_history.events.len;
    const output_root = try transformer.transform();
    if (try transformer.finishSemanticEdit()) |result| {
        analyzer.applyEdit(result);
        transformer.symbol_ids = analyzer.symbol_ids;
    }
    const body = transformer.ast.getNode(output_root).data.list;
    const statement = transformer.ast.nodes.items[transformer.ast.extra_data.items[body.start + body.len - 1]];
    const call = transformer.ast.getNode(statement.data.unary.operand);
    try std.testing.expectEqual(.call_expression, call.tag);
    const output_read: ast_mod.NodeIndex = @fromBackingInt(transformer.ast.extra_data.items[transformer.ast.extra_data.items[call.data.extra + 1]]);
    try std.testing.expectEqual(read, output_read);
    try std.testing.expect(@backingInt(output_read) < transformer.symbol_ids.items.len);
    std.debug.print("R1_TYPE_IMPORT sourceBinding={d} sourceSID={d} sourceScope={d} read={d} physicalOutputSID={any} initialUnresolved={any} explicitGlobal={any}\n", .{ @backingInt(binding), source_sid, @backingInt(source_scope.?), @backingInt(output_read), transformer.symbol_ids.items[@backingInt(output_read)], analyzer.unresolved_reference_nodes.contains(@backingInt(output_read)), transformer.explicit_global_reference_nodes.contains(@backingInt(output_read)) });
    try std.testing.expectEqual(@as(?u32, null), transformer.symbol_ids.items[@backingInt(output_read)]);
    const retired = analyzer.source_owned_retirements.get(source_sid) orelse return error.MissingErasedImportRetirement;
    try std.testing.expectEqual(.erased_import_binding, retired.reason);
    try std.testing.expectEqual(.import_binding, retired.before.kind);
    try std.testing.expectEqual(source_scope.?, retired.before.scope_id);
    try std.testing.expectEqual(binding, retired.declaration.declaration_node_index);
    const origin = analyzer.node_scope_provenance.get(output_read) orelse return error.MissingErasedImportOrigin;
    const erased = origin.external_import orelse return error.MissingErasedImportOrigin;
    try std.testing.expectEqual(source_sid, @backingInt(erased.binding_symbol));
    try std.testing.expectEqual(read, erased.before.node_index);
    try std.testing.expectEqual(source_scope.?, origin.scope);
    try std.testing.expect(!analyzer.unresolved_reference_nodes.contains(@backingInt(output_read)));
    try std.testing.expect(!transformer.explicit_global_reference_nodes.contains(@backingInt(output_read)));
    var missing_boundary_report = try @import("transformer/symbol_coverage.zig").checkOutputNormalFormQuiet(a, transformer.ast, output_root, transformer.parser_node_count, analyzer.symbol_ids.items, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, &analyzer.scope_owner_map, analyzer.references.items, transformer.helper_ref_nodes.items, &analyzer.helper_scope_map, &analyzer.unresolved_reference_nodes, &transformer.explicit_global_reference_nodes, &transformer.reference_origin_map, .{
        .require_declaration_anchors = true,
        .namespace_member_owners = &analyzer.namespace_member_owners,
        .namespace_declaration_owners = &analyzer.namespace_declaration_owners,
    }, &analyzer.source_owned_retirements, .{
        .node_scope_provenance = &analyzer.node_scope_provenance,
        .scope_history = &analyzer.scope_history,
        .class_self_symbols = &analyzer.class_self_symbol_map,
        .namespace_member_owners = &analyzer.namespace_member_owners,
        .namespace_declaration_owners = &analyzer.namespace_declaration_owners,
    });
    defer missing_boundary_report.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), missing_boundary_report.scope_boundary_missing);
    try std.testing.expect(missing_boundary_report.exact.hasCompleteOutputIdentityBeforeNames());
    try std.testing.expect(missing_boundary_report.strict.hasCompleteSymbolIdentity());
    try std.testing.expect(!missing_boundary_report.hasCompleteOutputIdentityBeforeNames());
    var report = try @import("transformer/symbol_coverage.zig").checkOutputNormalFormQuiet(a, transformer.ast, output_root, transformer.parser_node_count, analyzer.symbol_ids.items, analyzer.symbols.items, analyzer.scopes.items, analyzer.scope_maps.items, &analyzer.scope_owner_map, analyzer.references.items, transformer.helper_ref_nodes.items, &analyzer.helper_scope_map, &analyzer.unresolved_reference_nodes, &transformer.explicit_global_reference_nodes, &transformer.reference_origin_map, .{
        .require_declaration_anchors = true,
        .pre_transform_scope_count = pre_transform_scope_count,
        .pre_transform_scope_history_event_count = pre_transform_scope_history_event_count,
        .namespace_member_owners = &analyzer.namespace_member_owners,
        .namespace_declaration_owners = &analyzer.namespace_declaration_owners,
    }, &analyzer.source_owned_retirements, .{
        .node_scope_provenance = &analyzer.node_scope_provenance,
        .scope_history = &analyzer.scope_history,
        .class_self_symbols = &analyzer.class_self_symbol_map,
        .namespace_member_owners = &analyzer.namespace_member_owners,
        .namespace_declaration_owners = &analyzer.namespace_declaration_owners,
    });
    defer report.deinit(a);
    try std.testing.expect(report.hasCompleteOutputIdentityBeforeNames());
    const Validate = struct {
        fn run(allocator: std.mem.Allocator, t: *const Transformer, sem: *const SemanticAnalyzer, root: ast_mod.NodeIndex) !bool {
            const nodes = try @import("parser/ast_walk.zig").collectReachableNodeIndicesFrom(allocator, t.ast, root);
            defer allocator.free(nodes);
            var live = try std.DynamicBitSet.initEmpty(allocator, t.ast.nodes.items.len);
            defer live.deinit();
            for (nodes) |raw| live.set(raw);
            var frame_index = try @import("semantic/scope_frame_history.zig").validateAndIndex(allocator, t.ast, sem.scopes.items, &sem.scope_owner_map, &sem.scope_history, null);
            defer frame_index.deinit(allocator);
            return frame_index.valid and try @import("semantic/source_owned_retirement.zig").validate(allocator, t.ast, &sem.source_owned_retirements, &live, sem.symbols.items, sem.symbol_ids.items, sem.scopes.items, sem.scope_maps.items, &sem.scope_owner_map, sem.references.items, &sem.helper_scope_map, .{ .node_scope_provenance = &sem.node_scope_provenance }) and
                try @import("transformer/symbol_coverage.zig").validateNodeScopeProvenance(allocator, t.ast, root, &sem.scope_owner_map, &sem.node_scope_provenance, null) and
                @import("semantic/source_external_origin.zig").validate(t.ast, t.parser_node_count, sem.symbol_ids.items, sem.scopes.items, &sem.unresolved_reference_nodes, &sem.node_scope_provenance, &frame_index);
        }
    };
    try std.testing.expect(try Validate.run(a, &transformer, &analyzer, output_root));
    for (0..9) |poison| {
        var wrong_origin = origin;
        var wrong_retired = retired;
        switch (poison) {
            0 => wrong_origin.external_import.?.binding_symbol = .none,
            1 => wrong_origin.external_import.?.before.symbol_id = .none,
            2 => wrong_origin.external_import.?.before.flags = .{ .write = true },
            3 => wrong_origin.external_import.?.before.node_index = binding,
            4 => wrong_origin.external_import.?.before_span.end += 1,
            5 => wrong_origin.external_import.?.before_name = transformer.ast.getNode(binding).data.string_ref,
            6 => wrong_retired.erased_import.?.policy = .unused,
            7 => wrong_retired.before.scope_id = .none,
            8 => analyzer.symbol_ids.items[@backingInt(output_read)] = source_sid,
            else => unreachable,
        }
        try analyzer.node_scope_provenance.put(a, output_read, wrong_origin);
        try analyzer.source_owned_retirements.put(a, source_sid, wrong_retired);
        try std.testing.expect(!try Validate.run(a, &transformer, &analyzer, output_root));
        analyzer.symbol_ids.items[@backingInt(output_read)] = null;
        try analyzer.node_scope_provenance.put(a, output_read, origin);
        try analyzer.source_owned_retirements.put(a, source_sid, retired);
        try std.testing.expect(try Validate.run(a, &transformer, &analyzer, output_root));
    }
    // The first program edge is the actual `globalThis.Thing = 7` LHS.
    // Select its receiver structurally, without finding a name or inventing IDs.
    const assignment_statement = parser.ast.getNode(@fromBackingInt(parser.ast.extra_data.items[source_body.start]));
    const assignment = parser.ast.getNode(assignment_statement.data.unary.operand);
    const lhs = parser.ast.getNode(assignment.data.binary.left);
    const global_read = parser.ast.readExtraNode(lhs.data.extra, 0);
    const source_origin = analyzer.node_scope_provenance.get(global_read) orelse return error.MissingInitialExternalOrigin;
    try std.testing.expect(source_origin.source_external != null);
    try std.testing.expect(analyzer.unresolved_reference_nodes.contains(@backingInt(global_read)));
    for (0..8) |poison| {
        var wrong = source_origin;
        switch (poison) {
            0 => wrong.source_external.?.source_scope = .none,
            1 => wrong.source_external.?.execution_scope = .none,
            2 => wrong.source_external.?.source_frame.subtree_has_direct_eval = !wrong.source_external.?.source_frame.subtree_has_direct_eval,
            3 => wrong.source_external.?.execution_frame.is_strict = !wrong.source_external.?.execution_frame.is_strict,
            4 => wrong.source_external.?.span.end += 1,
            5 => wrong.source_external.?.flags = .{ .write = true },
            6 => wrong.source_node = binding,
            7 => wrong.with_environment = !wrong.with_environment,
            else => unreachable,
        }
        try analyzer.node_scope_provenance.put(a, global_read, wrong);
        try std.testing.expect(!try Validate.run(a, &transformer, &analyzer, output_root));
        try analyzer.node_scope_provenance.put(a, global_read, source_origin);
        try std.testing.expect(try Validate.run(a, &transformer, &analyzer, output_root));
    }
    var data: @import("bundler/domain/graph/module.zig").ModuleSemanticData = .{
        .symbols = analyzer.symbols,
        .scopes = analyzer.scopes.items,
        .scope_maps = analyzer.scope_maps.items,
        .scope_owner_map = analyzer.scope_owner_map,
        .symbol_ids = analyzer.symbol_ids.items,
        .references = analyzer.references.items,
        .exported_names = analyzer.exported_names,
        .unresolved_references = analyzer.unresolved_references,
        .helper_scope_map = analyzer.helper_scope_map,
        .node_scope_provenance = analyzer.node_scope_provenance,
        .source_owned_retirements = analyzer.source_owned_retirements,
        .scope_history = analyzer.scope_history,
    };
    var wire: std.ArrayList(u8) = .empty;
    try @import("bundler/domain/cache/semantic_codec.zig").serialize(&data, &wire, a);
    var decoded = try @import("bundler/domain/cache/semantic_codec.zig").deserialize(wire.items, a);
    var repeated = try decoded.beginEdit(a, transformer.ast);
    decoded.applyEdit(try repeated.finish());
    try std.testing.expectEqual(.erased_import_binding, decoded.source_owned_retirements.get(source_sid).?.reason);
    try std.testing.expectEqual(erased.before, decoded.node_scope_provenance.get(output_read).?.external_import.?.before);
    const decoded_source_origin = decoded.node_scope_provenance.get(global_read).?;
    try std.testing.expectEqual(source_origin.scope, decoded_source_origin.scope);
    try std.testing.expectEqual(source_origin.source_node, decoded_source_origin.source_node);
    try std.testing.expectEqual(source_origin.with_environment, decoded_source_origin.with_environment);
    inline for (.{ "tag", "name", "span", "flags", "source_scope", "source_frame", "execution_scope", "execution_frame" }) |field| {
        try std.testing.expectEqualDeep(@field(source_origin.source_external.?, field), @field(decoded_source_origin.source_external.?, field));
    }
    try std.testing.expectEqual(@as(usize, 0), decoded_source_origin.source_external.?.scope_moves.len);
}

test "R1 lexical frame history replays actual temporary reparent epochs and rejects poisoned events" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "{ void globalThis; } { void console; }");
    var parser = Parser.init(a, &scanner);
    const root = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_source_external_origins = true;
    try analyzer.analyze();
    const body = parser.ast.getNode(root).data.list;
    try std.testing.expectEqual(@as(u32, 2), body.len);
    const first: ast_mod.NodeIndex = @fromBackingInt(parser.ast.extra_data.items[body.start]);
    const second: ast_mod.NodeIndex = @fromBackingInt(parser.ast.extra_data.items[body.start + 1]);
    const first_scope: @import("semantic/scope.zig").ScopeId = @fromBackingInt(analyzer.scope_owner_map.get(@backingInt(first)).?);
    const second_scope: @import("semantic/scope.zig").ScopeId = @fromBackingInt(analyzer.scope_owner_map.get(@backingInt(second)).?);
    const original_parent = analyzer.scopes.items[first_scope.toIndex()].parent;
    const History = @import("semantic/scope_frame_history.zig");
    var recorder = try History.Recorder.init(a, &parser.ast, analyzer.scopes.items, &analyzer.scope_owner_map);
    analyzer.scope_history = try recorder.finish(a);
    var editor = try analyzer.beginEdit();
    defer editor.deinit();
    try editor.reparentScope(first_scope, second_scope);
    const moved_epoch = editor.scope_history.epoch();
    try std.testing.expect(moved_epoch > 0);
    try editor.reparentScope(first_scope, original_parent);
    var history = editor.scopeHistoryView();
    var index = try History.validateAndIndex(a, &parser.ast, editor.scopes.items, &editor.scope_owner_map, &history, null);
    defer index.deinit(a);
    try std.testing.expect(index.valid);
    try std.testing.expectEqual(original_parent, index.frameAt(first_scope, 0).?.parent);
    try std.testing.expectEqual(second_scope, index.frameAt(first_scope, moved_epoch).?.parent);
    try std.testing.expectEqual(original_parent, index.frameAt(first_scope, editor.scope_history.epoch()).?.parent);
    try std.testing.expect(index.frameAt(first_scope, editor.scope_history.epoch() + 1) == null);
    const events = try a.dupe(History.Event, history.events);
    for (0..8) |poison| {
        @memcpy(events, history.events);
        var wrong = history;
        wrong.events = events;
        switch (poison) {
            0 => events[0].before.?.parent = first_scope,
            1 => events[0].after.parent = first_scope,
            2 => wrong.events = events[1..],
            3 => std.mem.swap(History.Event, &events[0], &events[events.len - 1]),
            4 => events[0].actor.module_index = 0,
            5 => events[0].scope = .none,
            6 => events[0].owner_before = null,
            7 => events[0].parent_owner = null,
            else => unreachable,
        }
        var rejected = try History.validateAndIndex(a, &parser.ast, editor.scopes.items, &editor.scope_owner_map, &wrong, null);
        defer rejected.deinit(a);
        try std.testing.expect(!rejected.valid);
    }

    // The semantic cache and repeated COW editor retain the ordered epochs.
    var data: @import("bundler/domain/graph/module.zig").ModuleSemanticData = .{
        .symbols = editor.symbols,
        .scopes = editor.scopes.items,
        .scope_maps = editor.scope_maps.items,
        .scope_owner_map = editor.scope_owner_map,
        .symbol_ids = editor.symbol_ids.items,
        .references = editor.references.items,
        .exported_names = analyzer.exported_names,
        .unresolved_references = analyzer.unresolved_references,
        .helper_scope_map = editor.helper_scope_map,
        .scope_history = history,
    };
    var wire: std.ArrayList(u8) = .empty;
    try @import("bundler/domain/cache/semantic_codec.zig").serialize(&data, &wire, a);
    var decoded = try @import("bundler/domain/cache/semantic_codec.zig").deserialize(wire.items, a);
    var repeated = try decoded.beginEdit(a, &parser.ast);
    decoded.applyEdit(try repeated.finish());
    var decoded_index = try History.validateAndIndex(a, &parser.ast, decoded.scopes, &decoded.scope_owner_map, &decoded.scope_history, null);
    defer decoded_index.deinit(a);
    try std.testing.expect(decoded_index.valid);
    try std.testing.expectEqual(history.events.len, decoded.scope_history.events.len);
    try std.testing.expectEqual(second_scope, decoded_index.frameAt(first_scope, moved_epoch).?.parent);
    const AllocationTrial = struct {
        fn run(allocator: std.mem.Allocator, tree: *const ast_mod.Ast, scopes: []const @import("semantic/scope.zig").Scope, owners: *const std.AutoHashMapUnmanaged(u32, u32)) !void {
            var attempt = try History.Recorder.init(allocator, tree, scopes, owners);
            defer attempt.deinit(allocator);
            const owned = try attempt.finish(allocator);
            defer allocator.free(owned.source_scopes);
            defer allocator.free(owned.source_owners);
            defer allocator.free(owned.source_initializers);
            defer allocator.free(owned.source_computed_awaits);
            defer allocator.free(owned.source_class_keys);
            defer allocator.free(owned.worklet_class_creators);
            defer allocator.free(owned.lowered_worklet_classes);
            defer allocator.free(owned.source_dropped_statements);
            defer allocator.free(owned.source_drop_edges);
            defer allocator.free(owned.events);
            var checked = try History.validateAndIndex(allocator, tree, scopes, owners, &owned, null);
            defer checked.deinit(allocator);
            try std.testing.expect(checked.valid);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, AllocationTrial.run, .{ &parser.ast, analyzer.scopes.items, &analyzer.scope_owner_map });
}

test "canonical standalone namespace generated scopes completes actual semantic edits" {
    const source = "namespace X {\n  export class MyPromise<T> extends Promise<T> {}\n}\n\nasync function qualifiedReturn(): X.MyPromise<void> {}\n\ndeclare class C {}\ndeclare const p: Promise<typeof C>;\n\nasync function classAfterAwait(): Promise<void> {\n  class D extends (await p) {}\n}\n\nasync function classExpressionsAfterAwait(): Promise<void> {\n  const First = class extends (await p) {};\n  const Second = class extends (await p) {};\n}\n\nnamespace M {\n  export async function f1() {}\n}\n";
    for ([_]bool{ false, true }) |minify| {
        var result = try transpile(std.testing.allocator, source, "4819-namespace-generated-scopes.ts", .{ .minify_identifiers = minify, .unsupported = TransformOptions.compat.fromESTarget(.es5) });
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.code.len != 0);
    }
}

test "canonical standalone object rest contexts preserve output normal form" {
    const source = "// 객체 rest 선언 — static 블록·형제 함수 같은 임시 이름·제너레이터·async·반복별 클로저 (#4790)\nconst out = [];\n// static 블록\nclass Holder {\n  static {\n    const { valueLong, ...otherLong } = { valueLong: 2, z: 3 };\n    Holder.v = valueLong + Object.keys(otherLong).length;\n  }\n}\nout.push(Holder.v);\n// 형제 함수가 같은 임시 변수 이름을 쓴다\nfunction one(o) {\n  const { keyLong, ...remLong } = o;\n  return keyLong + Object.keys(remLong).length;\n}\nfunction two(o) {\n  let { keyLong, ...remLong } = o;\n  keyLong += 10;\n  return keyLong + Object.keys(remLong).length;\n}\nout.push(one({ keyLong: 1, q: 1 }), two({ keyLong: 1 }));\n// 제너레이터·async 안\nfunction* gen(o) {\n  const { gLong, ...gRest } = o;\n  yield gLong;\n  yield Object.keys(gRest).join();\n}\nout.push([...gen({ gLong: 'g', m: 1, n: 2 })].join('|'));\nasync function run(o) {\n  const { aLong, ...aRest } = await o;\n  return aLong + Object.keys(aRest).length;\n}\n// 반복마다 새 바인딩 (클로저)\nconst fns = [];\nfor (const item of [\n  { idLong: 1, x: 1 },\n  { idLong: 2, x: 2 },\n]) {\n  const { idLong, ...extraLong } = item;\n  fns.push(() => idLong + extraLong.x);\n}\nout.push(fns.map((f) => f()).join());\nrun(Promise.resolve({ aLong: 5, b: 1 })).then((v) => {\n  out.push(v);\n  console.log(out.join(','));\n});\n";
    var result = try transpile(std.testing.allocator, source, "4790-object-rest-decl-contexts.mjs", .{ .minify_identifiers = true, .unsupported = TransformOptions.compat.fromESTarget(.es2015) });
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.code.len != 0);
}

test "canonical standalone static block direct eval preserves dynamic frame history" {
    const source = "const secret=7;class C{static{console.log(eval('secret'))}}";
    var result = try transpile(std.testing.allocator, source, "input.js", .{ .minify_identifiers = true, .unsupported = TransformOptions.compat.fromESTarget(.es2015) });
    defer result.deinit(std.testing.allocator);
    const native = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", source }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
    defer std.testing.allocator.free(native.stdout);
    defer std.testing.allocator.free(native.stderr);
    try std.testing.expect(native.term == .exited and native.term.exited == 0);
    try std.testing.expectEqualStrings("7\n", native.stdout);
    const actual = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", result.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
    defer std.testing.allocator.free(actual.stdout);
    defer std.testing.allocator.free(actual.stderr);
    try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
    try std.testing.expectEqualStrings("", actual.stderr);
    try std.testing.expectEqualStrings(native.stdout, actual.stdout);
}

test "canonical erased inner const enum reads preserve actual source outer binding" {
    for ([_][]const u8{ "Status", "\\u0053tatus" }) |name| for ([_][]const u8{ "", "globalThis.Status={Ready:77};", "let Status={Ready:78};" }) |prefix| for ([_]@import("transformer/compat.zig").ESTarget{ .esnext, .es5 }) |target| {
        const source = try std.fmt.allocPrint(std.testing.allocator, "{s}function read(){{const enum {s}{{Ready=42}}return typeof Status}}console.log(read());", .{ prefix, name });
        defer std.testing.allocator.free(source);
        const erased = try std.fmt.allocPrint(std.testing.allocator, "{s}function read(){{return typeof Status}}console.log(read());", .{prefix});
        defer std.testing.allocator.free(erased);
        const oracle = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", erased }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(oracle.stdout);
        defer std.testing.allocator.free(oracle.stderr);
        try std.testing.expect(oracle.term == .exited and oracle.term.exited == 0);
        try std.testing.expectEqualStrings("", oracle.stderr);
        var result = try transpile(std.testing.allocator, source, "input.unknown", .{ .minify_identifiers = true, .unsupported = TransformOptions.compat.fromESTarget(target) });
        defer result.deinit(std.testing.allocator);
        const actual = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", result.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(actual.stdout);
        defer std.testing.allocator.free(actual.stderr);
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings("", actual.stderr);
        try std.testing.expectEqualStrings(oracle.stdout, actual.stdout);
    };
}

test "canonical generator environment handoff preserves executable external heritage reads" {
    const sources = [_][]const u8{
        "class Child extends Promise{};console.log(Object.getPrototypeOf(Child)===Promise);",
        "globalThis.pendingCtor=Promise.resolve(class Base{});async function run(){const First=class extends(await pendingCtor){};const Second=class extends(await pendingCtor){};const Base=await pendingCtor;console.log(new First() instanceof Base,new Second() instanceof Base);}run();",
    };
    for (sources) |source| for ([_]bool{ false, true }) |minify| {
        const oracle = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", source }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(oracle.stdout);
        defer std.testing.allocator.free(oracle.stderr);
        try std.testing.expect(oracle.term == .exited and oracle.term.exited == 0);
        try std.testing.expectEqualStrings("", oracle.stderr);
        var result = try transpile(std.testing.allocator, source, "input.js", .{ .minify_identifiers = minify, .unsupported = TransformOptions.compat.fromESTarget(.es5) });
        defer result.deinit(std.testing.allocator);
        const actual = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "-e", result.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        defer std.testing.allocator.free(actual.stdout);
        defer std.testing.allocator.free(actual.stderr);
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings("", actual.stderr);
        try std.testing.expectEqualStrings(oracle.stdout, actual.stdout);
    };
}

test "static capture alias retirement consumes actual producer journal and preserves typed cache state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Static = @import("semantic/static_capture_retirement.zig");
    const Retirement = @import("semantic/source_owned_retirement.zig");
    const Editor = @import("semantic/editor.zig").SemanticEditor;
    const source = "class C{static{enum E{A=Number((()=>this)()===undefined)}console.log(E.A)}}";
    const unsupported = TransformOptions.compat.fromReactNativeVersion(0, 84);
    var scanner = try Scanner.init(a, source);
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_ts = true;
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.unsupported = unsupported;
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_source_external_origins = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    var t = try Transformer.initFromOwnedAst(a, &parser.ast, .{ .unsupported = unsupported });
    try t.initSymbolIds(analyzer.symbol_ids.items);
    t.symbols = analyzer.symbols.items;
    t.references = analyzer.references.items;
    t.scopes = analyzer.scopes.items;
    t.scope_maps = analyzer.scope_maps.items;
    t.scope_owner_map = analyzer.scope_owner_map;
    t.node_scope_provenance = analyzer.node_scope_provenance;
    t.source_owned_retirements = analyzer.source_owned_retirements;
    t.scope_history = analyzer.scope_history;
    t.class_self_symbol_map = analyzer.class_self_symbol_map;
    t.helper_scope_map = analyzer.helper_scope_map;
    t.namespace_member_owners = &analyzer.namespace_member_owners;
    t.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    t.unresolved_references = &analyzer.unresolved_references;
    t.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    t.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
    t.record_explicit_global_references = true;
    t.semantic_edit_enabled = true;
    try t.buildBlockRenameMap();
    const root = try t.transform();
    analyzer.class_self_symbol_map = t.class_self_symbol_map;
    if (try t.finishSemanticEdit()) |edited| analyzer.applyEdit(edited);
    var editor = try analyzer.beginEdit();
    // The transformer owns the actual output header; the analyzer's input
    // pointer is the same header because initFromOwnedAst transfers it.
    try std.testing.expect(editor.ast == t.ast);
    const captures = try editor.captureStaticCaptureAliases(root, t.completed_static_class_captures);
    try std.testing.expectEqual(@as(usize, 1), captures.len);
    const original = captures[0];
    const sid = @backingInt(original.symbol_id);
    const old_count = editor.scopes.items[original.before.scope_id.toIndex()].symbol_count;
    const minify = @import("transformer/minify.zig");
    var journal = try minify.SemanticJournal.init(a, editor.references.items, .{ .domain = t.ast, .root = root, .symbol_ids = editor.symbol_ids.items, .owners = &editor.scope_owner_map, .expressions = &editor.node_scope_provenance, .class_self = &analyzer.class_self_symbol_map, .symbols = editor.symbols.items, .scopes = editor.scopes.items, .scope_maps = editor.scope_maps.items, .source_epoch = @intCast(t.scope_history.events.len) });
    minify.minify(t.ast, .{ .symbols = editor.symbols.items, .symbol_ids = editor.symbol_ids.items, .symbol_ids_mut = editor.symbol_ids.items, .semantic_journal = &journal, .scopes = editor.scopes.items, .references = editor.references.items, .unresolved_globals = null, .allow_top_level_inline = true, .preserve_inferred_names = false }, a, root);
    var origins = t.reference_origin_map;
    var class_self = analyzer.class_self_symbol_map;
    const kept = try reference_walk.collectProgram(a, t.ast, root);
    const receipt = try journal.applyReferenceAndOwnerEdits(&editor, root, &kept, &origins, &class_self);
    const before_rows = try a.dupe(SemanticReference, editor.references.items);
    const before_ids = try a.dupe(?u32, editor.symbol_ids.items);
    for (0..8) |poison| {
        var wrong = original;
        var forged = receipt;
        const copies = try a.dupe(@import("semantic/function_retirement_receipt.zig").Copy, receipt.copies);
        var foreign = t.ast.*;
        switch (poison) {
            0 => wrong.domain = &foreign,
            1 => wrong.class_symbol = wrong.symbol_id,
            2 => wrong.witness.class_scope = .none,
            3 => wrong.before.origin_scope = .none,
            4 => forged.domain = &foreign,
            5 => forged.copies = &.{},
            6 => {
                for (copies) |*copy| if (copy.source == original.witness.initializer.node_index and copy.target == original.witness.read.node_index) {
                    copy.source_reference.?.symbol_id = wrong.symbol_id;
                };
                forged.copies = copies;
            },
            7 => wrong.witness.read.scope_id = .none,
            else => unreachable,
        }
        const rejected: ?usize = editor.retireStaticCaptureAliases(&.{wrong}, forged, .{ .node_scope_provenance = &editor.node_scope_provenance }) catch |err| blk: {
            try std.testing.expect(err != error.OutOfMemory);
            break :blk null;
        };
        try std.testing.expectEqual(@as(?usize, null), rejected);
        try std.testing.expectEqualSlices(?u32, before_ids, editor.symbol_ids.items);
        try std.testing.expectEqualDeep(before_rows, editor.references.items);
        try std.testing.expectEqual(old_count, editor.scopes.items[original.before.scope_id.toIndex()].symbol_count);
        try std.testing.expect(!editor.source_owned_retirements.contains(sid));
    }
    const AllocationCase = struct {
        fn run(heap: std.mem.Allocator, template: *const Editor, sources: []const Static.Source, actual_receipt: @import("semantic/function_retirement_receipt.zig").ApplicationReceipt) !void {
            var candidate = try Editor.init(heap, template.ast, template.symbols.items, template.scopes.items, template.scope_maps.items, template.scope_owner_map, template.references.items, template.symbol_ids.items, template.helper_scope_map);
            defer candidate.deinit();
            try candidate.importScopeHistory(template.scopeHistoryView());
            try candidate.importNodeScopeProvenance(template.node_scope_provenance);
            try candidate.importSourceOwnedRetirements(template.source_owned_retirements);
            try std.testing.expectEqual(@as(usize, 1), try candidate.retireStaticCaptureAliases(sources, actual_receipt, .{ .node_scope_provenance = &candidate.node_scope_provenance }));
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, AllocationCase.run, .{ &editor, captures, receipt });
    try std.testing.expectEqual(@as(usize, 1), try editor.retireStaticCaptureAliases(captures, receipt, .{ .node_scope_provenance = &editor.node_scope_provenance }));
    try std.testing.expectEqual(@as(usize, 0), try editor.retireStaticCaptureAliases(captures, receipt, .{ .node_scope_provenance = &editor.node_scope_provenance }));
    try std.testing.expectEqual(old_count - 1, editor.scopes.items[original.before.scope_id.toIndex()].symbol_count);
    try std.testing.expectEqual(@as(?u32, null), editor.symbol_ids.items[@backingInt(original.declaration.declaration_node_index)]);
    const retired = editor.source_owned_retirements.get(sid).?;
    try std.testing.expectEqual(.static_class_capture_alias, retired.reason);
    const live_nodes = try @import("parser/ast_walk.zig").collectReachableNodeIndicesFrom(a, t.ast, root);
    var live = try std.DynamicBitSet.initEmpty(a, t.ast.nodes.items.len);
    for (live_nodes) |raw| live.set(raw);
    try std.testing.expect(Static.validateState(retired, t.ast, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, &editor.scope_owner_map, editor.references.items));
    try std.testing.expect(try Retirement.validate(a, t.ast, &editor.source_owned_retirements, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &editor.helper_scope_map, .{ .node_scope_provenance = &editor.node_scope_provenance }));
    analyzer.applyEdit(try editor.finish());
    var data: @import("bundler/domain/graph/module.zig").ModuleSemanticData = .{ .symbols = analyzer.symbols, .scopes = analyzer.scopes.items, .scope_maps = analyzer.scope_maps.items, .scope_owner_map = analyzer.scope_owner_map, .symbol_ids = analyzer.symbol_ids.items, .references = analyzer.references.items, .exported_names = analyzer.exported_names, .unresolved_references = analyzer.unresolved_references, .helper_scope_map = analyzer.helper_scope_map, .node_scope_provenance = analyzer.node_scope_provenance, .source_owned_retirements = analyzer.source_owned_retirements, .scope_history = analyzer.scope_history };
    var wire: std.ArrayList(u8) = .empty;
    try @import("bundler/domain/cache/semantic_codec.zig").serialize(&data, &wire, a);
    var decoded = try @import("bundler/domain/cache/semantic_codec.zig").deserialize(wire.items, a);
    var cached_edit = try decoded.beginEdit(a, t.ast);
    decoded.applyEdit(try cached_edit.finish());
    try std.testing.expect(Static.validateState(decoded.source_owned_retirements.get(sid).?, t.ast, &live, decoded.symbols.items, decoded.symbol_ids, decoded.scopes, &decoded.scope_owner_map, decoded.references));
    try std.testing.expect(try Retirement.validate(a, t.ast, &decoded.source_owned_retirements, &live, decoded.symbols.items, decoded.symbol_ids, decoded.scopes, decoded.scope_maps, &decoded.scope_owner_map, decoded.references, &decoded.helper_scope_map, .{ .node_scope_provenance = &decoded.node_scope_provenance }));
    var result = try transpile(a, source, "static-capture.ts", .{ .unsupported = unsupported, .minify_identifiers = true, .minify_syntax = true, .minify_whitespace = true });
    defer result.deinit(a);
    const runtime = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code } });
    try std.testing.expect(runtime.term == .exited and runtime.term.exited == 0);
    try std.testing.expectEqualStrings("1\n", runtime.stdout);
}

test "function name elision scope boundary rejects overstatement with journal history and cache proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Names = @import("semantic/function_name_retirement.zig");
    const Retirement = @import("semantic/source_owned_retirement.zig");
    const Editor = @import("semantic/editor.zig").SemanticEditor;
    const source = "class P{}class C extends P{#read=async function*inner(value=7){yield value};constructor(flag){if(flag)super();else super()}read(){return this.#read()}}(async()=>console.log((await new C(true).read().next()).value,(await new C(false).read().next()).value))();";
    // Native classes without arrows: the field is copied to the second super(), and only the copy
    // has scopes that the transform created.
    var unsupported = TransformOptions.compat.fromESTarget(.es5);
    unsupported.class = false;
    var scanner = try Scanner.init(a, source);
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_ts = true;
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.unsupported = unsupported;
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_source_external_origins = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    var t = try Transformer.initFromOwnedAst(a, &parser.ast, .{ .unsupported = unsupported });
    try t.initSymbolIds(analyzer.symbol_ids.items);
    t.symbols = analyzer.symbols.items;
    t.references = analyzer.references.items;
    t.scopes = analyzer.scopes.items;
    t.scope_maps = analyzer.scope_maps.items;
    t.scope_owner_map = analyzer.scope_owner_map;
    t.node_scope_provenance = analyzer.node_scope_provenance;
    t.source_owned_retirements = analyzer.source_owned_retirements;
    t.scope_history = analyzer.scope_history;
    t.class_self_symbol_map = analyzer.class_self_symbol_map;
    t.helper_scope_map = analyzer.helper_scope_map;
    t.namespace_member_owners = &analyzer.namespace_member_owners;
    t.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    t.unresolved_references = &analyzer.unresolved_references;
    t.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    t.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
    t.record_explicit_global_references = true;
    t.semantic_edit_enabled = true;
    try t.buildBlockRenameMap();
    const root = try t.transform();
    analyzer.class_self_symbol_map = t.class_self_symbol_map;
    if (try t.finishSemanticEdit()) |edited| analyzer.applyEdit(edited);
    var editor = try analyzer.beginEdit();
    // The transformer owns the actual output header; the analyzer's input
    // pointer is the same header because initFromOwnedAst transfers it.
    try std.testing.expect(editor.ast == t.ast);
    const captures = try editor.captureFunctionNameEnvironments(root, &t.native_arguments_declaration_origins);
    try std.testing.expect(captures.len > 0);
    var cloned_source: ?Names.Source = null;
    for (captures) |capture| if (@backingInt(capture.witness.event.name) >= t.parser_node_count) {
        try std.testing.expect(cloned_source == null);
        cloned_source = capture;
    };
    const original = cloned_source orelse return error.MissingActualClonedFunctionName;
    try std.testing.expect(Names.hasCurrentEmptyParameterOwner(original.witness));
    try std.testing.expectEqual(@as(?u32, @backingInt(original.witness.parameter_scope)), editor.scope_owner_map.get(@backingInt(original.witness.event.parameters)));
    try std.testing.expectEqual(@as(u32, 0), t.ast.getNode(original.witness.event.parameters).data.list.len);
    try std.testing.expectEqual(original.witness.parameter_scope, editor.scopes.items[original.witness.body_scope.toIndex()].parent);
    const sid = @backingInt(original.witness.event.symbol_id);
    try std.testing.expect(!original.witness.parameter_scope.isNone());
    const old_count = editor.scopes.items[original.before.scope_id.toIndex()].symbol_count;
    const minify = @import("transformer/minify.zig");
    var journal = try minify.SemanticJournal.init(a, editor.references.items, .{ .domain = t.ast, .root = root, .symbol_ids = editor.symbol_ids.items, .owners = &editor.scope_owner_map, .expressions = &editor.node_scope_provenance, .class_self = &analyzer.class_self_symbol_map, .symbols = editor.symbols.items, .scopes = editor.scopes.items, .scope_maps = editor.scope_maps.items, .source_epoch = @intCast(t.scope_history.events.len) });
    minify.minify(t.ast, .{ .symbols = editor.symbols.items, .symbol_ids = editor.symbol_ids.items, .symbol_ids_mut = editor.symbol_ids.items, .semantic_journal = &journal, .scopes = editor.scopes.items, .references = editor.references.items, .unresolved_globals = null, .allow_top_level_inline = true, .preserve_inferred_names = false }, a, root);
    var origins = t.reference_origin_map;
    var class_self = analyzer.class_self_symbol_map;
    const kept = try reference_walk.collectProgram(a, t.ast, root);
    const receipt = try journal.applyReferenceAndOwnerEdits(&editor, root, &kept, &origins, &class_self);
    try std.testing.expectEqual(captures.len, receipt.function_name_elisions.len);
    std.debug.print("NAME_ELISION source_count={d} actual_events={d} selected_clone_owner={d} nameSID={d} N={d} P={d} G={d} outer={d}\n", .{ captures.len, receipt.function_name_elisions.len, @backingInt(original.witness.event.owner), sid, @backingInt(original.witness.name_scope), @backingInt(original.witness.parameter_scope), @backingInt(original.witness.body_scope), @backingInt(original.witness.outer_scope) });
    const before_rows = try a.dupe(SemanticReference, editor.references.items);
    const before_ids = try a.dupe(?u32, editor.symbol_ids.items);
    for (0..9) |poison| {
        var wrong = original;
        var forged = receipt;
        const events = try a.dupe(Names.Elision, receipt.function_name_elisions);
        var foreign = t.ast.*;
        switch (poison) {
            0 => wrong.domain = &foreign,
            1 => wrong.witness.name_scope = .none,
            2 => wrong.witness.body_scope = wrong.witness.name_scope,
            3 => wrong.witness.parameter_scope = .none,
            4 => forged.domain = &foreign,
            5 => forged.function_name_elisions = &.{},
            6 => {
                for (events) |*event| if (event.owner == original.witness.event.owner) {
                    event.symbol_id = .none;
                };
                forged.function_name_elisions = events;
            },
            7 => wrong.witness.outer_scope = wrong.witness.name_scope,
            8 => editor.scope_owner_map.getPtr(@backingInt(original.witness.event.parameters)).?.* = @backingInt(original.witness.body_scope),
            else => unreachable,
        }
        const rejected: ?usize = editor.retireFunctionNameEnvironments(&.{wrong}, forged, .{ .node_scope_provenance = &editor.node_scope_provenance }) catch |err| blk: {
            try std.testing.expect(err != error.OutOfMemory);
            break :blk null;
        };
        try std.testing.expectEqual(@as(?usize, null), rejected);
        if (poison == 8) {
            try std.testing.expectEqual(@as(?u32, @backingInt(original.witness.body_scope)), editor.scope_owner_map.get(@backingInt(original.witness.event.parameters)));
            editor.scope_owner_map.getPtr(@backingInt(original.witness.event.parameters)).?.* = @backingInt(original.witness.parameter_scope);
        }
        try std.testing.expectEqualSlices(?u32, before_ids, editor.symbol_ids.items);
        try std.testing.expectEqualDeep(before_rows, editor.references.items);
        try std.testing.expectEqual(old_count, editor.scopes.items[original.before.scope_id.toIndex()].symbol_count);
        try std.testing.expect(!editor.source_owned_retirements.contains(sid));
    }
    // A real existing formal moved into P makes that environment live. The
    // source receipt cannot authorize its removal or any partial publication.
    var live_parameter = try Editor.init(a, t.ast, editor.symbols.items, editor.scopes.items, editor.scope_maps.items, editor.scope_owner_map, editor.references.items, editor.symbol_ids.items, editor.helper_scope_map);
    try live_parameter.importScopeHistory(editor.scopeHistoryView());
    try live_parameter.importNodeScopeProvenance(editor.node_scope_provenance);
    try live_parameter.importSourceOwnedRetirements(editor.source_owned_retirements);
    // The zero-cutoff output has no formal. The producer's exact completed
    // old-header event identifies the real input cell now stored in G.
    try std.testing.expectEqual(@as(usize, 0), original.witness.formals.len);
    var actual_parameter: ?@import("semantic/symbol.zig").SymbolId = null;
    for (editor.scopeHistoryView().events) |event| {
        if (event.kind != .owner or event.scope != original.witness.parameter_scope or event.owner_after != null) continue;
        const old_owner = event.owner_before orelse continue;
        if (old_owner.tag != .formal_parameters) continue;
        const old_header = t.ast.getNode(old_owner.node);
        if (old_owner.node == original.witness.event.parameters) {
            try std.testing.expectEqual(@as(u32, 0), old_header.data.list.len);
            continue;
        }
        try std.testing.expectEqual(@as(u32, 1), old_header.data.list.len);
        const parameter = t.ast.getNode(t.ast.readExtraNode(old_header.data.list.start, 0));
        const binding = switch (parameter.tag) {
            .assignment_pattern => parameter.data.binary.left,
            .formal_parameter => t.ast.readExtraNode(parameter.data.extra, @import("parser/ast.zig").FormalParameterExtra.pattern),
            else => return error.MissingActualLoweredParameter,
        };
        const input_sid = editor.symbol_ids.items[@backingInt(binding)] orelse return error.MissingActualLoweredParameter;
        try std.testing.expect(actual_parameter == null);
        try std.testing.expectEqual(original.witness.body_scope, editor.symbols.items[input_sid].scope_id);
        try std.testing.expectEqual(@import("semantic/symbol.zig").SymbolKind.variable_var, editor.symbols.items[input_sid].kind);
        actual_parameter = @fromBackingInt(input_sid);
    }
    const actual_parameter_id = actual_parameter orelse return error.MissingActualLoweredParameter;
    try live_parameter.relocateSymbol(actual_parameter_id, original.witness.parameter_scope);
    try std.testing.expectEqual(original.witness.parameter_scope, live_parameter.symbols.items[@backingInt(actual_parameter_id)].scope_id);
    try std.testing.expect(live_parameter.scope_maps.items[original.witness.parameter_scope.toIndex()].count() > 0);
    const live_rejected: ?usize = live_parameter.retireFunctionNameEnvironments(captures, receipt, .{ .node_scope_provenance = &live_parameter.node_scope_provenance }) catch |err| blk: {
        try std.testing.expect(err != error.OutOfMemory);
        break :blk null;
    };
    try std.testing.expectEqual(@as(?usize, null), live_rejected);
    try std.testing.expectEqual(original.witness.parameter_scope, live_parameter.symbols.items[@backingInt(actual_parameter_id)].scope_id);
    try std.testing.expectEqual(@as(usize, 0), live_parameter.source_owned_retirements.count());
    const AllocationCase = struct {
        fn run(heap: std.mem.Allocator, template: *const Editor, sources: []const Names.Source, actual_receipt: @import("semantic/function_retirement_receipt.zig").ApplicationReceipt) !void {
            var candidate = try Editor.init(heap, template.ast, template.symbols.items, template.scopes.items, template.scope_maps.items, template.scope_owner_map, template.references.items, template.symbol_ids.items, template.helper_scope_map);
            defer candidate.deinit();
            try candidate.importScopeHistory(template.scopeHistoryView());
            try candidate.importNodeScopeProvenance(template.node_scope_provenance);
            try candidate.importSourceOwnedRetirements(template.source_owned_retirements);
            try std.testing.expectEqual(sources.len, try candidate.retireFunctionNameEnvironments(sources, actual_receipt, .{ .node_scope_provenance = &candidate.node_scope_provenance }));
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, AllocationCase.run, .{ &editor, captures, receipt });
    try std.testing.expectEqual(captures.len, try editor.retireFunctionNameEnvironments(captures, receipt, .{ .node_scope_provenance = &editor.node_scope_provenance }));
    try std.testing.expectEqual(@as(usize, 0), try editor.retireFunctionNameEnvironments(captures, receipt, .{ .node_scope_provenance = &editor.node_scope_provenance }));
    try std.testing.expectEqual(old_count - 1, editor.scopes.items[original.before.scope_id.toIndex()].symbol_count);
    try std.testing.expectEqual(original.witness.outer_scope, editor.scopes.items[original.witness.body_scope.toIndex()].parent);
    try std.testing.expectEqual(@as(?u32, null), editor.symbol_ids.items[@backingInt(original.declaration.declaration_node_index)]);
    const retired = editor.source_owned_retirements.get(sid).?;
    const actual_history = editor.scopeHistoryView();
    const frame_index = try @import("semantic/scope_frame_history.zig").validateAndIndex(a, t.ast, editor.scopes.items, &editor.scope_owner_map, &actual_history, null);
    try std.testing.expect(frame_index.valid);
    try std.testing.expectEqual(.elided_function_name, retired.reason);
    const live_nodes = try @import("parser/ast_walk.zig").collectReachableNodeIndicesFrom(a, t.ast, root);
    var live = try std.DynamicBitSet.initEmpty(a, t.ast.nodes.items.len);
    for (live_nodes) |raw| live.set(raw);
    try std.testing.expect(Names.validateState(retired, t.ast, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, &editor.scope_owner_map, editor.references.items));
    try std.testing.expect(try Retirement.validate(a, t.ast, &editor.source_owned_retirements, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &editor.helper_scope_map, .{ .node_scope_provenance = &editor.node_scope_provenance }));
    const actual_engine = original.witness.engine orelse return error.MissingActualNativeEngine;
    const engine_sid = @backingInt(actual_engine.symbol_id);
    const engine_row = editor.symbols.items[engine_sid];
    try std.testing.expectEqual(original.witness.parameter_scope, engine_row.origin_scope);
    try std.testing.expectEqual(original.witness.body_scope, engine_row.scope_id);
    try std.testing.expect(Retirement.hasHistoricalArgumentsOrigin(&editor.source_owned_retirements, engine_sid, engine_row));
    try std.testing.expect(!Retirement.hasHistoricalArgumentsOrigin(&editor.source_owned_retirements, @backingInt(actual_parameter_id), editor.symbols.items[@backingInt(actual_parameter_id)]));
    var foreign_engine = engine_row;
    foreign_engine.scope_id = original.witness.outer_scope;
    try std.testing.expect(!Retirement.hasHistoricalArgumentsOrigin(&editor.source_owned_retirements, engine_sid, foreign_engine));
    var forged_role = retired;
    forged_role.function_name_elision.?.engine.?.before.origin_scope = original.witness.body_scope;
    editor.source_owned_retirements.getPtr(sid).?.* = forged_role;
    try std.testing.expect(!try Retirement.validate(a, t.ast, &editor.source_owned_retirements, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &editor.helper_scope_map, .{ .node_scope_provenance = &editor.node_scope_provenance }));
    try std.testing.expect(!Retirement.hasHistoricalArgumentsOrigin(&editor.source_owned_retirements, engine_sid, engine_row));
    editor.source_owned_retirements.getPtr(sid).?.* = retired;
    const coverage = @import("transformer/symbol_coverage.zig");
    const source_scope_count = analyzer.scope_history.source_scopes.len;
    const default_exact = try coverage.checkExactQuiet(a, t.ast, root, t.parser_node_count, editor.symbol_ids.items, editor.symbols.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, t.helper_ref_nodes.items, &editor.helper_scope_map, &analyzer.unresolved_reference_nodes, &t.explicit_global_reference_nodes, &origins, .{ .pre_transform_scope_count = source_scope_count });
    try std.testing.expect(!default_exact.isClean());
    try std.testing.expect(default_exact.scope_owner_mismatch > 0);
    const normal = try coverage.checkOutputNormalFormQuiet(a, t.ast, root, t.parser_node_count, editor.symbol_ids.items, editor.symbols.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, t.helper_ref_nodes.items, &editor.helper_scope_map, &analyzer.unresolved_reference_nodes, &t.explicit_global_reference_nodes, &origins, .{ .pre_transform_scope_count = source_scope_count, .pre_transform_scope_history_event_count = 0, .namespace_member_owners = &analyzer.namespace_member_owners, .namespace_declaration_owners = &analyzer.namespace_declaration_owners }, &editor.source_owned_retirements, .{ .node_scope_provenance = &editor.node_scope_provenance, .scope_history = &actual_history, .class_self_symbols = &class_self, .namespace_member_owners = &analyzer.namespace_member_owners, .namespace_declaration_owners = &analyzer.namespace_declaration_owners });
    try std.testing.expect(normal.hasCompleteOutputIdentityBeforeNames());
    try std.testing.expect(source_scope_count < editor.scopes.items.len);
    var boundary_mismatch_fallback = try coverage.checkOutputNormalFormQuiet(a, t.ast, root, t.parser_node_count, editor.symbol_ids.items, editor.symbols.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, t.helper_ref_nodes.items, &editor.helper_scope_map, &analyzer.unresolved_reference_nodes, &t.explicit_global_reference_nodes, &origins, .{ .pre_transform_scope_count = editor.scopes.items.len, .pre_transform_scope_history_event_count = 0, .namespace_member_owners = &analyzer.namespace_member_owners, .namespace_declaration_owners = &analyzer.namespace_declaration_owners }, &editor.source_owned_retirements, .{ .node_scope_provenance = &editor.node_scope_provenance, .scope_history = &actual_history, .class_self_symbols = &class_self, .namespace_member_owners = &analyzer.namespace_member_owners, .namespace_declaration_owners = &analyzer.namespace_declaration_owners });
    defer boundary_mismatch_fallback.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), boundary_mismatch_fallback.scope_boundary_mismatch);
    try std.testing.expect(!boundary_mismatch_fallback.hasCompleteOutputIdentityBeforeNames());
    var missing_generated_scope: ?u32 = null;
    for (source_scope_count..editor.scopes.items.len) |scope_index| {
        if (scope_index >= editor.scope_maps.items.len) continue;
        var scope_is_live = editor.scope_maps.items[scope_index].count() > 0;
        if (!scope_is_live) for (editor.symbols.items) |symbol| {
            if (symbol.scope_id.toIndex() == scope_index or symbol.origin_scope.toIndex() == scope_index) {
                scope_is_live = true;
                break;
            }
        };
        if (!scope_is_live) for (editor.references.items) |reference| {
            if (reference.scope_id.toIndex() == scope_index) {
                scope_is_live = true;
                break;
            }
        };
        if (!scope_is_live) continue;
        var owners = editor.scope_owner_map.iterator();
        while (owners.next()) |entry| {
            if (entry.value_ptr.* == scope_index) {
                missing_generated_scope = @intCast(scope_index);
                break;
            }
        }
        if (missing_generated_scope != null) break;
    }
    const generated_scope = missing_generated_scope orelse return error.MissingLiveGeneratedScopeForBoundaryAudit;
    var generated_owner_nodes: std.ArrayListUnmanaged(u32) = .empty;
    var generated_owners = editor.scope_owner_map.iterator();
    while (generated_owners.next()) |entry| {
        if (entry.value_ptr.* == generated_scope) try generated_owner_nodes.append(a, entry.key_ptr.*);
    }
    try std.testing.expect(generated_owner_nodes.items.len > 0);
    for (generated_owner_nodes.items) |owner_node| _ = editor.scope_owner_map.remove(owner_node);
    var missing_owner_with_source_boundary = try coverage.checkOutputNormalFormQuiet(a, t.ast, root, t.parser_node_count, editor.symbol_ids.items, editor.symbols.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, t.helper_ref_nodes.items, &editor.helper_scope_map, &analyzer.unresolved_reference_nodes, &t.explicit_global_reference_nodes, &origins, .{ .pre_transform_scope_count = source_scope_count, .pre_transform_scope_history_event_count = 0, .namespace_member_owners = &analyzer.namespace_member_owners, .namespace_declaration_owners = &analyzer.namespace_declaration_owners }, &editor.source_owned_retirements, .{ .node_scope_provenance = &editor.node_scope_provenance, .scope_history = &actual_history, .class_self_symbols = &class_self, .namespace_member_owners = &analyzer.namespace_member_owners, .namespace_declaration_owners = &analyzer.namespace_declaration_owners });
    defer missing_owner_with_source_boundary.deinit(a);
    try std.testing.expect(missing_owner_with_source_boundary.exact.scope_owner_mismatch > 0);
    try std.testing.expect(!missing_owner_with_source_boundary.hasCompleteOutputIdentityBeforeNames());
    var overstated_boundary = try coverage.checkOutputNormalFormQuiet(a, t.ast, root, t.parser_node_count, editor.symbol_ids.items, editor.symbols.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, t.helper_ref_nodes.items, &editor.helper_scope_map, &analyzer.unresolved_reference_nodes, &t.explicit_global_reference_nodes, &origins, .{ .pre_transform_scope_count = editor.scopes.items.len, .pre_transform_scope_history_event_count = 0, .namespace_member_owners = &analyzer.namespace_member_owners, .namespace_declaration_owners = &analyzer.namespace_declaration_owners }, &editor.source_owned_retirements, .{ .node_scope_provenance = &editor.node_scope_provenance, .scope_history = &actual_history, .class_self_symbols = &class_self, .namespace_member_owners = &analyzer.namespace_member_owners, .namespace_declaration_owners = &analyzer.namespace_declaration_owners });
    defer overstated_boundary.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), overstated_boundary.scope_boundary_mismatch);
    try std.testing.expect(overstated_boundary.exact.generated_scope_owners_checked > normal.exact.generated_scope_owners_checked);
    try std.testing.expect(overstated_boundary.exact.scope_owner_mismatch > normal.exact.scope_owner_mismatch);
    try std.testing.expect(!overstated_boundary.hasCompleteOutputIdentityBeforeNames());
    for (generated_owner_nodes.items) |owner_node| try editor.scope_owner_map.put(a, owner_node, generated_scope);
    analyzer.applyEdit(try editor.finish());
    var data: @import("bundler/domain/graph/module.zig").ModuleSemanticData = .{ .symbols = analyzer.symbols, .scopes = analyzer.scopes.items, .scope_maps = analyzer.scope_maps.items, .scope_owner_map = analyzer.scope_owner_map, .symbol_ids = analyzer.symbol_ids.items, .references = analyzer.references.items, .exported_names = analyzer.exported_names, .unresolved_references = analyzer.unresolved_references, .helper_scope_map = analyzer.helper_scope_map, .node_scope_provenance = analyzer.node_scope_provenance, .source_owned_retirements = analyzer.source_owned_retirements, .scope_history = analyzer.scope_history };
    var wire: std.ArrayList(u8) = .empty;
    try @import("bundler/domain/cache/semantic_codec.zig").serialize(&data, &wire, a);
    var decoded = try @import("bundler/domain/cache/semantic_codec.zig").deserialize(wire.items, a);
    var cached_edit = try decoded.beginEdit(a, t.ast);
    decoded.applyEdit(try cached_edit.finish());
    try std.testing.expect(Names.validateState(decoded.source_owned_retirements.get(sid).?, t.ast, &live, decoded.symbols.items, decoded.symbol_ids, decoded.scopes, &decoded.scope_owner_map, decoded.references));
    try std.testing.expect(try Retirement.validate(a, t.ast, &decoded.source_owned_retirements, &live, decoded.symbols.items, decoded.symbol_ids, decoded.scopes, decoded.scope_maps, &decoded.scope_owner_map, decoded.references, &decoded.helper_scope_map, .{ .node_scope_provenance = &decoded.node_scope_provenance }));
    var result = try transpile(a, source, "private-name-environment.cjs", .{ .unsupported = unsupported, .minify_identifiers = true, .minify_syntax = true, .minify_whitespace = true });
    defer result.deinit(a);
    const runtime = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code } });
    try std.testing.expect(runtime.term == .exited and runtime.term.exited == 0);
    try std.testing.expectEqualStrings("7 7\n", runtime.stdout);
}

test "explicit statement drops compose with actual named function retirement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "DEV:{const dead=1;}(function unused(p){return p+1});console.log(42);";
    for ([_]bool{ false, true }) |minify| {
        const result = try transpile(a, source, "input.js", .{ .drop_labels = &.{"DEV"}, .minify_syntax = true, .minify_identifiers = minify });
        try std.testing.expect(std.mem.indexOf(u8, result.code, "function") == null);
        const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings("42\n", actual.stdout);
    }
}

test "lowered JSX component lookups preserve source globals in plain and identifiers output" {
    const cases = [_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "const React={createElement:type=>type()};globalThis.Comp=()=>42;console.log(<Comp/>);", .expected = "42\n" },
        .{ .source = "const React={createElement:type=>type()};globalThis.Comp={Inner:()=>43};console.log(<Comp.Inner/>);", .expected = "43\n" },
        .{ .source = "const React={createElement:type=>type};console.log(<span/>);", .expected = "span\n" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (cases) |case| for ([_]bool{ false, true }) |minify| {
        const result = try transpile(a, case.source, "input.tsx", .{ .jsx_runtime = .classic, .minify_identifiers = minify });
        const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, case.expected, actual.stdout)) std.debug.print("JSX source lookup runtime code={s} stderr={s}\n", .{ result.code, actual.stderr });
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings(case.expected, actual.stdout);
    };
}

test "standalone combined minify preserves original Flow match and synthetic collision oracle graphs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const flow_source =
        \\// @flow
        \\function classify(_a, input, expected) {
        \\  return match (input) {
        \\    { kind: expected, payload: const payload } if (payload > 0) => payload,
        \\    [const first, ...const rest] => first + rest.length,
        \\    const item if (item > 2) => item,
        \\    { fallback: const item } => item,
        \\    _ => _a,
        \\  };
        \\}
        \\
        \\console.log([
        \\  classify(99, { kind: 1, payload: 4 }, 1),
        \\  classify(99, [2, 3], 1),
        \\  classify(99, 5, 1),
        \\  classify(99, 1, 1),
        \\].join(','));
        \\
    ;
    const flow_reference =
        \\// Independently implement the fixture's match arms in standard JavaScript.
        \\// This reference must run directly in Node, without passing through ZNTC.
        \\function classify(_a, input, expected) {
        \\  if (
        \\    input !== null &&
        \\    typeof input === 'object' &&
        \\    'kind' in input &&
        \\    input.kind === expected &&
        \\    'payload' in input &&
        \\    input.payload > 0
        \\  ) {
        \\    return input.payload;
        \\  }
        \\  if (Array.isArray(input) && input.length > 0) {
        \\    const [first, ...rest] = input;
        \\    return first + rest.length;
        \\  }
        \\  if (input > 2) return input;
        \\  if (input !== null && typeof input === 'object' && 'fallback' in input) {
        \\    return input.fallback;
        \\  }
        \\  return _a;
        \\}
        \\
        \\console.log(
        \\  [
        \\    classify(99, { kind: 1, payload: 4 }, 1),
        \\    classify(99, [2, 3], 1),
        \\    classify(99, 5, 1),
        \\    classify(99, 1, 1),
        \\  ].join(','),
        \\);
        \\
    ;
    const collision_source =
        \\// 사용자 변수 이름이 변환의 합성 이름(_this·_arguments·_loop·_ret·_state·_step)과 같아도 서로 가리지 않는다
        \\const out = [];
        \\function outer() {
        \\  const _this = 'user-this',
        \\    _arguments = 'user-args',
        \\    _loop = 'user-loop',
        \\    _ret = 'user-ret';
        \\  const f = () => [this && this.tag, _this, arguments[0], _arguments].join('|');
        \\  const fns = [];
        \\  for (let i = 0; i < 2; i++) {
        \\    fns.push(() => i + _loop);
        \\    if (i > 5) return _ret;
        \\  }
        \\  return f() + '#' + fns.map((g) => g()).join(',');
        \\}
        \\out.push(outer.call({ tag: 'T' }, 'A0'));
        \\function* gen() {
        \\  const _state = 'user-state',
        \\    _step = 'user-step',
        \\    _iterator = 'it';
        \\  for (const x of [1]) {
        \\    yield x + _state + _step + _iterator;
        \\  }
        \\}
        \\out.push([...gen()].join());
        \\async function am() {
        \\  const _this = 'u2';
        \\  await null;
        \\  return (() => _this)();
        \\}
        \\class K {
        \\  m() {
        \\    const _this = 'u3';
        \\    return [() => this.v, () => _this].map((g) => g()).join();
        \\  }
        \\}
        \\K.prototype.v = 'kv';
        \\am().then((v) => {
        \\  out.push(v, new K().m());
        \\  console.log(out.join(' / '));
        \\});
        \\
    ;
    const cases = [_]struct { name: []const u8, source: []const u8, reference: []const u8, flow: bool, target: @import("transformer/compat.zig").ESTarget, hermes: bool = false }{
        .{ .name = "flow-match-symbols.flow.mjs", .source = flow_source, .reference = flow_reference, .flow = true, .target = .es5 },
        .{ .name = "flow-match-symbols.flow.mjs", .source = flow_source, .reference = flow_reference, .flow = true, .target = .es2015 },
        .{ .name = "flow-match-symbols.flow.mjs", .source = flow_source, .reference = flow_reference, .flow = true, .target = .es2017 },
        .{ .name = "flow-match-symbols.flow.mjs", .source = flow_source, .reference = flow_reference, .flow = true, .target = .es2022 },
        .{ .name = "flow-match-symbols.flow.mjs", .source = flow_source, .reference = flow_reference, .flow = true, .target = .esnext },
        .{ .name = "flow-match-symbols.flow.mjs", .source = flow_source, .reference = flow_reference, .flow = true, .target = .esnext, .hermes = true },
        .{ .name = "synthetic-name-collision-this-loop.mjs", .source = collision_source, .reference = collision_source, .flow = false, .target = .es2015 },
    };
    var failures: usize = 0;
    for (cases) |case| {
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", case.reference }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        const result = transpile(a, case.source, case.name, .{ .flow = case.flow, .unsupported = if (case.hermes) @import("transformer/compat.zig").fromHermesPreset() else @import("transformer/compat.zig").fromESTarget(case.target), .minify_syntax = true, .minify_identifiers = true }) catch |err| {
            std.debug.print("COMBINED_ORACLE name={s} target={s} error={s}\n", .{ case.name, @tagName(case.target), @errorName(err) });
            failures += 1;
            continue;
        };
        const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", result.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        if (actual.term != .exited or actual.term.exited != 0 or !std.mem.eql(u8, native.stdout, actual.stdout)) {
            std.debug.print("COMBINED_ORACLE name={s} expected={s} actual={s} stderr={s}\n", .{ case.name, native.stdout, actual.stdout, actual.stderr });
            failures += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "Flow match single-use binding publishes actual inline output without rollback" {
    const source = "// @flow\nfunction f(input){return match(input){[const first]=>first,_=>0};}console.log(f([42]));";
    const reference = "function f(input){if(Array.isArray(input)&&input.length>=1)return input[0];return 0;}console.log(f([42]));";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", reference }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
    try std.testing.expect(native.term == .exited and native.term.exited == 0);
    try std.testing.expectEqualStrings("42\n", native.stdout);
    for ([_]bool{ false, true }) |identifiers| {
        const result = try transpile(a, source, "input.flow.mjs", .{ .flow = true, .unsupported = @import("transformer/compat.zig").fromESTarget(.esnext), .minify_syntax = true, .minify_identifiers = identifiers });
        const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "--input-type=module", "-e", result.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
        var scanner = try Scanner.init(a, result.code);
        var parser = Parser.init(a, &scanner);
        parser.configureFromExtension(".js");
        _ = try parser.parse();
        var declarations: usize = 0;
        for (parser.ast.nodes.items) |node| if (node.tag == .variable_declarator) {
            declarations += 1;
        };
        if (declarations != 0) std.debug.print("FLOW_INLINE published declarations={d} identifiers={} code={s}\n", .{ declarations, identifiers, result.code });
        try std.testing.expectEqual(@as(usize, 0), declarations);
    }
}

test "standalone full-semantic output identity gate runs before name allocation and rejects missing SymbolIds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "class Box { value = 2; read() { return this.value; } } console.log(new Box().read());";
    const unsupported = TransformOptions.compat.fromESTarget(.es5);

    var scanner = try Scanner.init(a, source);
    var parser = Parser.init(a, &scanner);
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.unsupported = unsupported;
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_exact_declaration_anchors = true;
    analyzer.enable_source_external_origins = true;
    try analyzer.analyze();
    const pre_transform_scope_count = analyzer.scopes.items.len;
    const pre_transform_scope_history_event_count = analyzer.scope_history.events.len;

    var transformer = try Transformer.initFromOwnedAst(a, &parser.ast, .{ .unsupported = unsupported });
    try transformer.initSymbolIds(analyzer.symbol_ids.items);
    transformer.symbols = analyzer.symbols.items;
    transformer.references = analyzer.references.items;
    transformer.scopes = analyzer.scopes.items;
    transformer.scope_maps = analyzer.scope_maps.items;
    transformer.scope_owner_map = analyzer.scope_owner_map;
    transformer.node_scope_provenance = analyzer.node_scope_provenance;
    transformer.source_owned_retirements = analyzer.source_owned_retirements;
    transformer.scope_history = analyzer.scope_history;
    transformer.class_self_symbol_map = analyzer.class_self_symbol_map;
    transformer.helper_scope_map = analyzer.helper_scope_map;
    transformer.namespace_member_owners = &analyzer.namespace_member_owners;
    transformer.namespace_declaration_owners = &analyzer.namespace_declaration_owners;
    transformer.unresolved_references = &analyzer.unresolved_references;
    transformer.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    transformer.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
    transformer.record_explicit_global_references = true;
    transformer.semantic_edit_enabled = true;

    const root = try transformer.transform();
    var retained: ast_walk.NodeMap(void) = .empty;
    transformer.output_reachable = &retained;
    if (try transformer.finishSemanticEdit()) |edited| {
        analyzer.applyEdit(edited);
        transformer.symbol_ids = analyzer.symbol_ids;
        transformer.symbols = analyzer.symbols.items;
        transformer.references = analyzer.references.items;
        transformer.scopes = analyzer.scopes.items;
        transformer.scope_maps = analyzer.scope_maps.items;
        transformer.scope_owner_map = analyzer.scope_owner_map;
        transformer.node_scope_provenance = analyzer.node_scope_provenance;
        transformer.source_owned_retirements = analyzer.source_owned_retirements;
        transformer.scope_history = analyzer.scope_history;
        transformer.helper_scope_map = analyzer.helper_scope_map;
    }
    try std.testing.expect(retained.contains(@backingInt(root)));
    try requireStandaloneOutputNormalForm(
        a,
        "standalone-identity-gate.js",
        &transformer,
        &analyzer,
        root,
        pre_transform_scope_count,
        pre_transform_scope_history_event_count,
        false,
    );

    const reachable = try ast_walk.collectReachableNodeIndicesFrom(a, transformer.ast, root);
    var corrupted_node: ?u32 = null;
    for (reachable) |raw| {
        if (raw >= transformer.symbol_ids.items.len) continue;
        const node = transformer.ast.nodes.items[raw];
        if (node.tag != .binding_identifier or transformer.symbol_ids.items[raw] == null) continue;
        corrupted_node = raw;
        break;
    }
    const raw = corrupted_node orelse return error.MissingOutputBindingForHostileMutation;
    const original_symbol = transformer.symbol_ids.items[raw];
    transformer.symbol_ids.items[raw] = null;
    try std.testing.expectError(
        error.TransformError,
        requireStandaloneOutputNormalForm(
            a,
            "standalone-identity-gate.js",
            &transformer,
            &analyzer,
            root,
            pre_transform_scope_count,
            pre_transform_scope_history_event_count,
            false,
        ),
    );
    transformer.symbol_ids.items[raw] = original_symbol;
    try requireStandaloneOutputNormalForm(
        a,
        "standalone-identity-gate.js",
        &transformer,
        &analyzer,
        root,
        pre_transform_scope_count,
        pre_transform_scope_history_event_count,
        false,
    );

    const transformed = try transpile(a, source, "standalone-identity-gate.js", .{ .unsupported = unsupported });
    const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
    const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", transformed.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
    try std.testing.expect(native.term == .exited and native.term.exited == 0);
    try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
    try std.testing.expectEqualStrings(native.stdout, actual.stdout);
}

test "loop dynamic eval reports precise downlevel demand and preserves native boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const compat = @import("transformer/compat.zig");
    const bad = [_][]const u8{
        "var code='value';for(let value=0;value<3;value++){(()=>eval(code))()}",
        "for(let value=0;value<3;value++){(()=>eval('eval(\"value\")'))()}",
        "function* run(){var readers=[];for(let value=0;value<3;value++){yield value;readers.push(()=>eval('value'))}return readers}",
        "async function run(){var readers=[];for(let value=0;value<3;value++){await 0;readers.push(()=>eval('value'))}return readers}",
    };
    for (bad) |source| {
        try std.testing.expectError(error.LoopDynamicScope, transpile(a, source, "loop-eval.js", .{ .unsupported = compat.fromESTarget(.es5) }));
        _ = try transpile(a, source, "loop-eval.js", .{});
    }
    const good = [_][]const u8{
        "for(let value=0;value<3;value++){(()=>eval('40+2'))()}",
        "for(let value=0;value<3;value++){(()=>eval(42))()}",
        "for(let value=0;value<3;value++){(()=>eval())()}",
        "for(let value=0;value<3;value++){(()=>((0,eval)('40+2')))()}",
        "for(let value=0;value<3;value++){(()=>eval?.('40+2'))()}",
        "for(let value=0;value<3;value++){(function(value){return eval('value')})(9)}",
        "var other=9;for(let value=0;value<3;value++){(()=>eval('other'))()}",
        "function sibling(){return eval('value')}for(let value=0;value<3;value++){(()=>value)()}",
    };
    for (good) |source| _ = try transpile(a, source, "loop-eval.js", .{ .unsupported = compat.fromESTarget(.es5) });
}

test "loop dynamic eval bounded initialized values and synchronous reads preserve baseline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const compat = @import("transformer/compat.zig");
    const good = [_][]const u8{
        "var out=[];for(let index=0;index<2;index++){out.push((()=>eval('\\\\u0069ndex'))())}console.log(JSON.stringify(out));",
        "var events=[];for(let index=0;index<2;index++){events.push(eval(({value:index,toString(){events.push('coerce');return 'index'}})).value,Array.isArray(eval(([]))),typeof eval((function(){})),typeof eval((class Local{})),eval((`40+2`)));}console.log(JSON.stringify(events));",
        "function run(){const values=[];for(let index=0;index<2;index++){const item={value:index};values.push(eval(item)===item)}return values}console.log(JSON.stringify(run()));",
        "function run(){const values=[];for(let index=0;index<2;index++){function local(){let eval=value=>value+4;return eval(index)}values.push(local())}return values}console.log(JSON.stringify(run()));",
        "var out=[];function* run(){class Holder{static{for(let value=0;value<2;value++){out.push((()=>eval('value'))())}}}}run().next();console.log(JSON.stringify(out));",
        "var out=[];for(let value=0;value<2;value++){out.push((/* @__NO_SIDE_EFFECTS__ */()=>eval('value'))())}console.log(JSON.stringify(out));",
    };
    for (good) |source| {
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        const result = try transpile(a, source, "loop-eval.cjs", .{ .unsupported = compat.fromESTarget(.es5) });
        const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code } });
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
        try std.testing.expectEqualStrings(native.stderr, actual.stderr);
    }
    const bad = [_][]const u8{
        "for(let arguments=0;arguments<2;arguments++){(()=>eval('\\\\u0061rguments'))()}",
        "function run(){let eval=function(x){return x};var realEval=globalThis.eval,readers=[];var bridge={get eval(){delete this.eval;return realEval}};with(bridge){eval(\"eval = realEval\")};for(let index=0;index<3;index++){eval(\"readers.push(function(){return index})\")};return readers.map(function(f){return f()})}console.log(JSON.stringify(run()));",
        "for(let index=0;index<2;index++){let value=1;(()=>eval('value'))()}",
        "for(let value=0;value<2;value++){(async()=>eval('value'))()}",
        "for(let value=0;value<2;value++){const item=readCode();eval(item)}",
        "for(let arguments=0;arguments<2;arguments++){(()=>eval('arguments'))()}",
    };
    for (bad) |source| try std.testing.expectError(error.LoopDynamicScope, transpile(a, source, "loop-eval.cjs", .{ .unsupported = compat.fromESTarget(.es5) }));
    var native_blocks = compat.fromESTarget(.es2015);
    native_blocks.generator = true;
    for (good) |source| {
        if (std.mem.indexOf(u8, source, "class Holder") != null)
            _ = try transpile(a, source, "loop-eval.cjs", .{ .unsupported = native_blocks });
    }
}

test "loop dynamic eval preserves main ordinary readonly closure capture support" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_][]const u8{
        "function collect(){const readers=[];for(let index=0;index<3;index++){readers.push(function(){return eval('index')})}return readers.map(read=>read()).join(',')}console.log(collect());",
        "function collect(marker){const readers=[];for(let index=0;index<2;index++){readers.push(function(){return(0,eval)('typeof index')});readers.push(function(){return eval?.('typeof index')});readers.push(()=>arguments[0])}return readers.map(read=>read()).join(',')}console.log(collect('source-argument'));",
        "function collect(){const readers=[];for(let index=0;index<2;index++){readers.push(function(){let index=9;return eval('index')})}return readers.map(read=>read()).join(',')}console.log(collect());",
        // Preserve the former readonly guard inputs under the new main producer.
        "var readers=[];for(let value=0;value<3;value++){readers.push(()=>eval('value'))}console.log(JSON.stringify(readers.map(read=>read())));",
        "var readers=[];for(let value=0;value<2;value++){readers.push(()=>eval(`value`))}console.log(JSON.stringify(readers.map(read=>read())));",
    };
    for (sources) |source| {
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        for ([_]bool{ false, true }) |minify| {
            const result = try transpile(a, source, "loop-eval.cjs", .{
                .unsupported = @import("transformer/compat.zig").fromESTarget(.es5),
                .minify_identifiers = minify,
                .minify_syntax = minify,
            });
            const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code } });
            try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
            try std.testing.expectEqualStrings(native.stdout, actual.stdout);
            try std.testing.expectEqualStrings(native.stderr, actual.stderr);
        }
    }
    try std.testing.expectError(error.LoopDynamicScope, transpile(a, "var readers=[];for(let index=0;index<3;index++){eval('readers.push(function(){return index})')}", "loop-eval.cjs", .{ .unsupported = @import("transformer/compat.zig").fromESTarget(.es5) }));
}

test "loop dynamic eval escaped direct identifier preserves readonly closure capture" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const compat = @import("transformer/compat.zig");
    // Escapes normalize to the IdentifierName "eval"; Node 24 treats this
    // spelling as indirect eval, so use Bun for this direct-eval oracle.
    const source = "function collect(){const readers=[];for(let index=0;index<2;index++){readers.push(function(){return ev\\u0061l('index')})}return readers.map(read=>read()).join(',')}console.log(collect());";
    const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "bun", "-e", source } });
    try std.testing.expect(native.term == .exited and native.term.exited == 0);
    try std.testing.expectEqualStrings("0,1\n", native.stdout);

    for ([_]bool{ false, true }) |minify| {
        const result = try transpile(a, source, "loop-eval.cjs", .{
            .unsupported = compat.fromESTarget(.es5),
            .minify_identifiers = minify,
            .minify_syntax = minify,
        });
        const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "bun", "-e", result.code } });
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
        try std.testing.expectEqualStrings(native.stderr, actual.stderr);
    }
}

test "loop dynamic eval readonly demand excludes unrelated names and respects initialization" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = [_][]const u8{
        "function run(){const out=[];for(let index=0;index<2;index++){out.push(eval('typeof missing'),eval('index'));}return out}console.log(JSON.stringify(run()));",
        "function run(){const out=[];for(let index=0;index<2;index++){function local(){return index}out.push(eval('typeof local'),eval('local()'));}return out}console.log(JSON.stringify(run()));",
        "function run(){let index=0;const readers=[];while(index<2){const local=index;eval('local');readers.push(()=>local);index++}return readers.map(read=>read())}console.log(JSON.stringify(run()));",
    };
    for (good) |source| {
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        const result = try transpile(a, source, "loop-eval.cjs", .{ .unsupported = @import("transformer/compat.zig").fromESTarget(.es5) });
        const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code } });
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
        try std.testing.expectEqualStrings(native.stderr, actual.stderr);
    }
    try std.testing.expectError(error.LoopDynamicScope, transpile(a, "for(let index=eval('index');index<2;index++){}", "loop-eval.cjs", .{ .unsupported = @import("transformer/compat.zig").fromESTarget(.es5) }));
    try std.testing.expectError(error.LoopDynamicScope, transpile(a, "for(let index=0;index<2;index++){eval('index=9')}", "loop-eval.cjs", .{ .unsupported = @import("transformer/compat.zig").fromESTarget(.es5) }));
}

test "loop dynamic eval readonly header preserves builtin parameter and reassigned callee values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The original parameter/reassignment eval calls are retained. Invoke the
    // actual builtin and collect their values instead of expecting rejection.
    const sources = [_][]const u8{
        "function run(eval){const values=[];for(let value=0;value<2;value++){values.push(eval('value'))}return values}console.log(JSON.stringify(run(globalThis.eval)));",
        "function run(){const values=[];let eval=value=>value;eval=globalThis.eval;for(let value=0;value<2;value++){values.push(eval('value'))}return values}console.log(JSON.stringify(run()));",
    };
    for (sources) |source| {
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        try std.testing.expectEqualStrings("[0,1]\n", native.stdout);
        try std.testing.expectEqualStrings("", native.stderr);
        for ([_]bool{ false, true }) |minify| {
            const result = try transpile(a, source, "loop-eval.cjs", .{
                .unsupported = @import("transformer/compat.zig").fromESTarget(.es5),
                .minify_identifiers = minify,
                .minify_syntax = minify,
            });
            const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", result.code } });
            try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
            try std.testing.expectEqualStrings(native.stdout, actual.stdout);
            try std.testing.expectEqualStrings(native.stderr, actual.stderr);
        }
    }
}

test "native lexical state machine diagnostics reject before unsafe callback publication" {
    var unsupported = @import("transformer/compat.zig").fromESTarget(.es2015);
    unsupported.generator = true;
    for ([_]bool{ false, true }) |minify| {
        try std.testing.expectError(error.GeneratorNativeLexicalResume, transpile(std.testing.allocator, "function* run(){for(var i=0;i<2;i++){class Cell{}yield 0;use(()=>Cell)}}", "resume.mjs", .{ .unsupported = unsupported, .minify_identifiers = minify, .minify_syntax = minify }));
        try std.testing.expectError(error.GeneratorNativeLexicalNesting, transpile(std.testing.allocator, "function* run(){for(let i=0;i<2;i++){use(()=>i);for(let i=4;i<6;i++){yield 0;use(()=>i)}}}", "nested.mjs", .{ .unsupported = unsupported, .minify_identifiers = minify, .minify_syntax = minify }));
    }
}

test "native lexical state machine same-case class runtime preserves initialization and TDZ" {
    const sources = [_][]const u8{
        "function* run(){const v=[];for(var i=0;i<2;i++){class Cell{}v.push(Cell.name);yield 0}return v}const it=run();let s;do{s=it.next()}while(!s.done);console.log(JSON.stringify(s.value));",
        "async function run(){const v=[];for(var i=0;i<2;i++){await 0;class Cell{}v.push(Cell.name)}return v}run().then(v=>console.log(JSON.stringify(v)));",
        "function* run(){const v=[];try{v.push(Cell)}catch(e){v.push(e instanceof ReferenceError)}class Cell{}v.push(Cell.name);yield 0;return v}const it=run();let s;do{s=it.next()}while(!s.done);console.log(JSON.stringify(s.value));",
        "function* run(){const v=[];if(true){{class Cell{}v.push(Cell.name)}{class Cell{}v.push(Cell.name)}}yield 0;return v}const it=run();let s;do{s=it.next()}while(!s.done);console.log(JSON.stringify(s.value));",
    };
    var unsupported = @import("transformer/compat.zig").fromESTarget(.es2015);
    unsupported.generator = true;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (sources) |source| for ([_]bool{ false, true }) |minify| {
        const output = try transpile(a, source, "same-case-class.mjs", .{ .unsupported = unsupported, .minify_identifiers = minify, .minify_syntax = minify, .keep_names = true });
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", output.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
        try std.testing.expectEqualStrings(native.stderr, actual.stderr);
    };
}

test "native lexical state machine native and yielding catches keep source values" {
    const bodies = [_][]const u8{
        "function* run(){let e='outer',v=[];try{throw 41}catch(e){v.push(e)}yield 0;v.push(e);return v}",
        "function* run(){let e='outer',v=[];try{throw 41}catch(e){yield e;v.push(e)}v.push(e);return v}",
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (bodies) |body| for ([_]bool{ false, true }) |es5| for ([_]bool{ false, true }) |minify| {
        const source = try std.fmt.allocPrint(a, "{s};const it=run();let s;do{{s=it.next()}}while(!s.done);console.log(JSON.stringify(s.value));", .{body});
        var unsupported = @import("transformer/compat.zig").fromESTarget(if (es5) .es5 else .es2015);
        unsupported.generator = true;
        const output = try transpile(a, source, "catch-demand.mjs", .{ .unsupported = unsupported, .minify_identifiers = minify, .minify_syntax = minify });
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", output.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
        try std.testing.expectEqualStrings(native.stderr, actual.stderr);
    };
}

test "native lexical state machine escaped noncolliding capture remains supported" {
    const source = "function* run(){const out=[];for(let \\u0069ndex=0;index<2;index++){out.push(()=>index);yield 0}return out.map(f=>f())}const it=run();let s;do{s=it.next()}while(!s.done);console.log(JSON.stringify(s.value));";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |native_generator| for ([_]bool{ false, true }) |minify| {
        var unsupported = @import("transformer/compat.zig").fromESTarget(.es2015);
        unsupported.generator = !native_generator;
        const output = try transpile(a, source, "escaped-single.mjs", .{ .unsupported = unsupported, .minify_identifiers = minify, .minify_syntax = minify });
        const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", output.code }, .stdout_limit = .limited(16384), .stderr_limit = .limited(16384) });
        try std.testing.expect(native.term == .exited and native.term.exited == 0);
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        try std.testing.expectEqualStrings(native.stdout, actual.stdout);
    };
}

test "native lexical state machine escaped collisions keep structured diagnostic" {
    const sources = [_][]const u8{
        "function* run(){for(let \\u0069ndex=0;index<2;index++){use(()=>index);for(let index=4;index<6;index++){yield 0;use(()=>index)}}}",
        "function* run(){for(let index=0;index<2;index++){use(()=>index);for(let \\u0069ndex=4;index<6;index++){yield 0;use(()=>index)}}}",
        "function* run(){for(let \\u0069ndex=0;index<2;index++){use(()=>index);for(let \\u0069ndex=4;index<6;index++){yield 0;use(()=>index)}}}",
    };
    var unsupported = @import("transformer/compat.zig").fromESTarget(.es2015);
    unsupported.generator = true;
    for (sources) |source| for ([_]bool{ false, true }) |minify| {
        try std.testing.expectError(error.GeneratorNativeLexicalNesting, transpile(std.testing.allocator, source, "escaped-collision.mjs", .{ .unsupported = unsupported, .minify_identifiers = minify, .minify_syntax = minify }));
    };
}

test "lazy iterator generated branch receipt rejects foreign graph tuples and survives codec" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Retirement = @import("semantic/source_owned_retirement.zig");
    const History = @import("semantic/scope_frame_history.zig");
    const source = "const log=[];let a,b,last;function source(){return last={[Symbol.iterator](){return{next(){log.push('next');return{value:undefined,done:false}},return(){log.push('close');return{done:true}}}}}};false?([a=7,b]=source()):0;log.push('skip');console.log(JSON.stringify(log));";
    const unsupported = TransformOptions.compat.fromESTarget(.es5);
    var scanner = try Scanner.init(a, source);
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.unsupported = unsupported;
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_source_external_origins = true;
    analyzer.enable_exact_declaration_anchors = true;
    try analyzer.analyze();
    var t = try Transformer.initFromOwnedAst(a, &parser.ast, .{ .unsupported = unsupported });
    try t.initSymbolIds(analyzer.symbol_ids.items);
    t.symbols = analyzer.symbols.items;
    t.references = analyzer.references.items;
    t.scopes = analyzer.scopes.items;
    t.scope_maps = analyzer.scope_maps.items;
    t.scope_owner_map = analyzer.scope_owner_map;
    t.node_scope_provenance = analyzer.node_scope_provenance;
    t.source_owned_retirements = analyzer.source_owned_retirements;
    t.scope_history = analyzer.scope_history;
    t.class_self_symbol_map = analyzer.class_self_symbol_map;
    t.helper_scope_map = analyzer.helper_scope_map;
    t.unresolved_references = &analyzer.unresolved_references;
    t.unresolved_reference_nodes = &analyzer.unresolved_reference_nodes;
    t.unresolved_reference_write_nodes = &analyzer.unresolved_reference_write_nodes;
    t.record_explicit_global_references = true;
    t.semantic_edit_enabled = true;
    try t.buildBlockRenameMap();
    const root = try t.transform();
    analyzer.class_self_symbol_map = t.class_self_symbol_map;
    if (try t.finishSemanticEdit()) |edited| analyzer.applyEdit(edited);
    var editor = try analyzer.beginEdit();
    // The transformer owns the actual output header; the analyzer's input
    // pointer is the same header because initFromOwnedAst transfers it.
    try std.testing.expect(editor.ast == t.ast);

    const minify = @import("transformer/minify.zig");
    var journal = try minify.SemanticJournal.init(a, editor.references.items, .{ .domain = t.ast, .root = root, .symbol_ids = editor.symbol_ids.items, .owners = &editor.scope_owner_map, .expressions = &editor.node_scope_provenance, .class_self = &analyzer.class_self_symbol_map, .symbols = editor.symbols.items, .scopes = editor.scopes.items, .scope_maps = editor.scope_maps.items, .source_scope_count = analyzer.scope_history.source_scopes.len, .source_epoch = @intCast(analyzer.scope_history.events.len) });
    minify.minify(t.ast, .{ .symbols = editor.symbols.items, .symbol_ids = editor.symbol_ids.items, .symbol_ids_mut = editor.symbol_ids.items, .semantic_journal = &journal, .scopes = editor.scopes.items, .references = editor.references.items, .unresolved_globals = null, .allow_top_level_inline = true, .preserve_inferred_names = false }, a, root);
    var origins = t.reference_origin_map;
    var class_self = analyzer.class_self_symbol_map;
    try std.testing.expectEqual(@as(usize, 1), journal.discarded_branches.items.len);
    try journal.apply(&editor, root, &origins, &class_self);
    try std.testing.expectEqual(@as(usize, 1), editor.source_owned_retirements.count());
    var iterator = editor.source_owned_retirements.iterator();
    const entry = iterator.next().?;
    const sid = entry.key_ptr.*;
    const original = entry.value_ptr.*;
    try std.testing.expectEqual(.generated_branch, original.reason);
    const nodes = try @import("parser/ast_walk.zig").collectReachableNodeIndicesFrom(a, t.ast, root);
    var live = try std.DynamicBitSet.initEmpty(a, t.ast.nodes.items.len);
    for (nodes) |raw| live.set(raw);
    const history = editor.scopeHistoryView();
    var index = try History.validateAndIndex(a, t.ast, editor.scopes.items, &editor.scope_owner_map, &history, null);
    try std.testing.expect(index.valid);
    const roots: Retirement.Roots = .{ .node_scope_provenance = &editor.node_scope_provenance };
    try std.testing.expect(try Retirement.validateWithIndex(a, t.ast, &editor.source_owned_retirements, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &editor.helper_scope_map, roots, &index));
    for (0..10) |variant| {
        var wrong = original;
        switch (variant) {
            0 => wrong.generated_branch.?.branch.dropped.index = .none,
            1 => wrong.generated_branch.?.branch.condition.index = wrong.generated_branch.?.branch.control.index,
            2 => wrong.generated_branch.?.branch.control.index = .none,
            3 => wrong.generated_branch.?.catch_owner.index = wrong.generated_branch.?.branch.dropped.index,
            4 => wrong.generated_branch.?.catch_scope = wrong.generated_branch.?.branch.root_scope,
            5 => wrong.generated_branch.?.branch.source_epoch = 0,
            6 => wrong.source_owner = .none,
            7 => wrong.source_parent = .none,
            8 => wrong.declaration.symbol_id = .none,
            9 => wrong.before.kind = .variable_var,
            else => unreachable,
        }
        editor.source_owned_retirements.getPtr(sid).?.* = wrong;
        try std.testing.expect(!try Retirement.validateWithIndex(a, t.ast, &editor.source_owned_retirements, &live, editor.symbols.items, editor.symbol_ids.items, editor.scopes.items, editor.scope_maps.items, &editor.scope_owner_map, editor.references.items, &editor.helper_scope_map, roots, &index));
        editor.source_owned_retirements.getPtr(sid).?.* = original;
    }
    analyzer.applyEdit(try editor.finish());
    var data: @import("bundler/domain/graph/module.zig").ModuleSemanticData = .{ .symbols = analyzer.symbols, .scopes = analyzer.scopes.items, .scope_maps = analyzer.scope_maps.items, .scope_owner_map = analyzer.scope_owner_map, .symbol_ids = analyzer.symbol_ids.items, .references = analyzer.references.items, .exported_names = analyzer.exported_names, .unresolved_references = analyzer.unresolved_references, .helper_scope_map = analyzer.helper_scope_map, .node_scope_provenance = analyzer.node_scope_provenance, .source_owned_retirements = analyzer.source_owned_retirements, .scope_history = analyzer.scope_history };
    const codec = @import("bundler/domain/cache/semantic_codec.zig");
    var wire: std.ArrayList(u8) = .empty;
    try codec.serialize(&data, &wire, a);
    const decoded = try codec.deserialize(wire.items, a);
    const restored = decoded.source_owned_retirements.get(sid).?;
    try std.testing.expect(std.meta.eql(original.generated_branch, restored.generated_branch));
    try std.testing.expect(Retirement.equalSymbol(original.before, restored.before));
    try std.testing.expect(std.meta.eql(original.declaration, restored.declaration));
    var decoded_history = decoded.scope_history;
    var decoded_index = try History.validateAndIndex(a, t.ast, decoded.scopes, &decoded.scope_owner_map, &decoded_history, null);
    try std.testing.expect(decoded_index.valid);
    try std.testing.expect(try Retirement.validateWithIndex(a, t.ast, &decoded.source_owned_retirements, &live, decoded.symbols.items, decoded.symbol_ids, decoded.scopes, decoded.scope_maps, &decoded.scope_owner_map, decoded.references, &decoded.helper_scope_map, .{ .node_scope_provenance = &decoded.node_scope_provenance }, &decoded_index));
    var old = try a.dupe(u8, wire.items);
    const stale: u32 = 52;
    @memcpy(old[4..8], std.mem.asBytes(&stale));
    try std.testing.expectError(error.UnsupportedVersion, codec.deserialize(old, a));
}

test "artifact generator runtime shares its producer binding while preserving names and lexical cells" {
    const a = std.testing.allocator;
    const helpers = @import("bundler/tests/test_helpers.zig");
    const source =
        "var __generator=7;" ++
        "function* frame(){yield {read:function(){return value},snapshot:function(){return snapshot},advance:function(){value++}};let value=1;const snapshot=value}" ++
        "var iterator=frame(),ns=iterator.next().value;" ++
        "function attempt(fn){try{return fn()}catch(e){return e.name}}" ++
        "var result=[__generator,frame.name,attempt(ns.read),attempt(ns.snapshot)];" ++
        "iterator.next();result.push(ns.read(),ns.snapshot());ns.advance();result.push(ns.read(),ns.snapshot());console.log(JSON.stringify(result));";
    const native = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", source } });
    defer a.free(native.stdout);
    defer a.free(native.stderr);
    try std.testing.expect(native.term == .exited and native.term.exited == 0);
    try std.testing.expectEqualStrings("[7,\"frame\",\"ReferenceError\",\"ReferenceError\",1,1,2,1]\n", native.stdout);
    for ([_]bool{ false, true }) |minify| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const public_key = "generator\"\\\u{2028}";
        const encoded_key = try std.json.Stringify.valueAlloc(a, public_key, .{ .escape_unicode = true });
        defer a.free(encoded_key);
        const runtime = try std.fmt.allocPrint(a, "{s}\nexports[{s}]=function(){{globalThis.generatorCalls=(globalThis.generatorCalls||0)+1;return __generator.apply(this,arguments);}};", .{ rt.GENERATOR_RUNTIME, encoded_key });
        defer a.free(runtime);
        try helpers.writeFile(tmp.dir, "shared runtime.cjs", runtime);
        const options: TranspileOptions = .{
            .unsupported = TransformOptions.compat.fromESTarget(.es5),
            .module_format = .cjs,
            .platform = .node,
            .minify_whitespace = minify,
            .minify_identifiers = minify,
            .minify_syntax = minify,
            .keep_names = true,
            .sourcemap = true,
            .artifact_generator_runtime = .{ .module_specifier = "./shared runtime.cjs", .public_key = public_key },
        };
        var compiled = try transpile(a, source, "artifact-frame.cjs", options);
        defer compiled.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), compiled.diagnostics.len);
        try std.testing.expect(compiled.sourcemap != null);
        // The bug was a complete 2KB helper body per artifact. The imported
        // implementation owns this diagnostic text; consumers must not copy it.
        try std.testing.expect(std.mem.indexOf(u8, compiled.code, "Generator is already executing.") == null);
        try std.testing.expect(std.mem.indexOf(u8, compiled.code, "shared runtime.cjs") != null);
        try helpers.writeFile(tmp.dir, "compiled.cjs", compiled.code);
        const output = try helpers.absPath(&tmp, "compiled.cjs");
        defer a.free(output);
        const quoted = try std.json.Stringify.valueAlloc(a, output, .{});
        defer a.free(quoted);
        const host = try std.fmt.allocPrint(a, "require({s});console.log(globalThis.generatorCalls);", .{quoted});
        defer a.free(host);
        const actual = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", host } });
        defer a.free(actual.stdout);
        defer a.free(actual.stderr);
        if (actual.term != .exited or actual.term.exited != 0)
            std.debug.print("artifact shared generator stderr={s}\ncode={s}\n", .{ actual.stderr, compiled.code });
        try std.testing.expect(actual.term == .exited and actual.term.exited == 0);
        const expected = try std.fmt.allocPrint(a, "{s}1\n", .{native.stdout});
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, actual.stdout);
        try std.testing.expectEqualStrings("", actual.stderr);

        var inline_options = options;
        inline_options.artifact_generator_runtime = null;
        inline_options.sourcemap = false;
        var standalone = try transpile(a, source, "standalone-frame.cjs", inline_options);
        defer standalone.deinit(a);
        try std.testing.expect(std.mem.indexOf(u8, standalone.code, "Generator is already executing.") != null);
        try std.testing.expect(std.mem.indexOf(u8, standalone.code, "shared runtime.cjs") == null);
        const control = try std.process.run(a, std.testing.io, .{ .argv = &.{ "node", "-e", standalone.code } });
        defer a.free(control.stdout);
        defer a.free(control.stderr);
        try std.testing.expect(control.term == .exited and control.term.exited == 0);
        try std.testing.expectEqualStrings(native.stdout, control.stdout);
    }
}

test "artifact generator runtime rejects absent demand and invalid host capture" {
    const a = std.testing.allocator;
    const runtime: ArtifactGeneratorRuntime = .{ .module_specifier = "./shared.cjs", .public_key = "generator" };
    const legacy = TransformOptions.compat.fromESTarget(.es5);
    try std.testing.expectError(error.InvalidArtifactGeneratorRuntime, transpile(a, "console.log(42)", "artifact.ts", .{ .unsupported = legacy, .artifact_generator_runtime = runtime }));
    try std.testing.expectError(error.InvalidArtifactGeneratorRuntime, transpile(a, "function* frame(){yield 42}", "artifact.cjs", .{ .artifact_generator_runtime = runtime }));
    try std.testing.expectError(error.InvalidArtifactGeneratorRuntime, transpile(a, "var require=function(){throw Error('source capture')};function* frame(){yield 42}", "artifact.cjs", .{ .unsupported = legacy, .artifact_generator_runtime = runtime }));
    try std.testing.expectError(error.InvalidArtifactGeneratorRuntime, transpile(a, "function* frame(){yield 42}", "artifact.cjs", .{ .unsupported = legacy, .stop_after = .parse, .artifact_generator_runtime = runtime }));
    try std.testing.expectError(error.InvalidArtifactGeneratorRuntime, transpile(a, "function* frame(){yield 42}", "artifact.cjs", .{ .unsupported = legacy, .artifact_generator_runtime = .{ .module_specifier = "", .public_key = "generator" } }));
    try std.testing.expectError(error.InvalidArtifactGeneratorRuntime, transpile(a, "function* frame(){yield 42}", "artifact.cjs", .{ .unsupported = legacy, .artifact_generator_runtime = .{ .module_specifier = "./shared.cjs", .public_key = "" } }));
    try std.testing.expectError(error.InvalidArtifactGeneratorRuntime, transpile(a, "function* frame(){yield 42}", "artifact.cjs", .{ .unsupported = legacy, .artifact_generator_runtime = .{ .module_specifier = "./shared.cjs", .public_key = "\xff" } }));
}

fn expectUnchangedJavaScriptParity(source: []const u8, file_path: []const u8, options: TranspileOptions, expect_source: bool, expect_diagnostics: bool) !void {
    const Probe = struct {
        writer: std.Io.Writer,
        fn emit(ctx: ?*anyopaque, _: runtime_port.Level, message: runtime_port.Message) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.writer.print("{f}", .{message}) catch unreachable;
        }
    };
    var bytes: [2048]u8 = undefined;
    var probe: Probe = .{ .writer = .fixed(&bytes) };
    const host: runtime_port.Runtime = .{ .diagnostics = .{ .context = &probe, .emitFn = Probe.emit } };
    const a = std.testing.allocator;
    var snapshot = host.snapshotForBuild(1, &.{"transform_plan"});
    var fast = try transpileWithRuntime(a, source, file_path, options, snapshot);
    defer fast.deinit(a);
    const trace = probe.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, trace, "semantic=full") != null);
    try std.testing.expectEqual(expect_source, std.mem.indexOf(u8, trace, "output=source") != null);

    snapshot.flags.transpile_fast_path_disabled = true;
    var full = try transpileWithRuntime(a, source, file_path, options, snapshot);
    defer full.deinit(a);
    const forced_trace = probe.writer.buffered()[trace.len..];
    try std.testing.expect(std.mem.indexOf(u8, forced_trace, "reason=disabled_by_env") != null);
    try std.testing.expect(std.mem.indexOf(u8, forced_trace, "output=source") == null);
    try std.testing.expectEqualStrings(full.code, fast.code);
    try std.testing.expectEqual(full.has_helpers, fast.has_helpers);
    try std.testing.expectEqual(expect_diagnostics, fast.diagnostics.len != 0);
    try std.testing.expectEqualDeep(full.diagnostics, fast.diagnostics);
    try std.testing.expectEqualSlices(u32, full.line_offsets, fast.line_offsets);
    if (options.sourcemap) {
        try std.testing.expect(full.sourcemap != null and fast.sourcemap != null);
        try std.testing.expectEqualStrings(full.sourcemap.?, fast.sourcemap.?);
    }
}

test "unchanged JavaScript: only checked output takes the analyzer's ID storage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "var x; flag ? (x = 1) : !0; consume(x);");
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".js");
    const root = try parser.parse();
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_exact_declaration_anchors = true;
    analyzer.enable_source_external_origins = true;
    try analyzer.analyze();
    var transformer = try Transformer.initFromOwnedAst(a, &parser.ast, .{});
    const original = analyzer.symbol_ids.items;

    transformer.semantic_source_ast = null;
    try std.testing.expect(!try takeUnchangedJavaScriptIds(a, "input.js", &transformer, &analyzer, root));
    transformer.semantic_source_ast = analyzer.ast;
    analyzer.symbol_ids.items = original[0 .. original.len - 1];
    try std.testing.expect(!try takeUnchangedJavaScriptIds(a, "input.js", &transformer, &analyzer, root));
    analyzer.symbol_ids.items = original;

    // A failing output check must restore the analyzer's array on error.
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, takeUnchangedJavaScriptIds(failing.allocator(), "input.js", &transformer, &analyzer, root));
    try std.testing.expectEqual(original.ptr, analyzer.symbol_ids.items.ptr);
    try std.testing.expectEqual(0, transformer.symbol_ids.capacity);

    try std.testing.expect(try takeUnchangedJavaScriptIds(a, "input.js", &transformer, &analyzer, root));
    try std.testing.expectEqual(original.ptr, transformer.symbol_ids.items.ptr);
    try std.testing.expectEqual(original.len, transformer.symbol_ids.items.len);
    try std.testing.expectEqual(0, analyzer.symbol_ids.capacity);
}

test "unchanged JavaScript: missing source binding identity requires the editor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "var value; flag ? (value = read()) : fallback; consume(value);");
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".js");
    const root = try parser.parse();
    var analyzer = SemanticAnalyzer.init(a, &parser.ast);
    analyzer.is_module = parser.is_module;
    analyzer.is_strict_mode = parser.is_strict_mode;
    analyzer.collect_unresolved_reference_nodes = true;
    analyzer.enable_exact_declaration_anchors = true;
    analyzer.enable_source_external_origins = true;
    try analyzer.analyze();
    try std.testing.expect(isUnchangedJavaScriptCandidate(.{}, &parser, &analyzer, .{}));

    var transformer = try Transformer.initFromOwnedAst(a, &parser.ast, .{});
    try transformer.initSymbolIdsOwned(analyzer.ast, analyzer.symbol_ids.items);
    try std.testing.expect(try canEmitUnchangedJavaScript(a, "input.js", &transformer, &analyzer, root));
    try std.testing.expect(transformer.output_reachable == null);
    for (parser.ast.nodes.items, 0..) |node, raw| {
        if (node.tag != .binding_identifier) continue;
        try std.testing.expect(transformer.symbol_ids.items[raw] != null);
        transformer.symbol_ids.items[raw] = null;
        try std.testing.expect(!try canEmitUnchangedJavaScript(a, "input.js", &transformer, &analyzer, root));
        try std.testing.expect(transformer.output_reachable == null);
        return;
    }
    return error.MissingSourceBinding;
}

test "unchanged JavaScript: checked source output agrees with lowering and source maps" {
    try expectUnchangedJavaScriptParity("var value = 3; consume(value);", "input.js", .{}, true, false);
    try expectUnchangedJavaScriptParity(
        \\/* library */
        \\"use strict";
        \\if (process.env.NODE_ENV !== "production") (function () {
        \\  var names = ["one", "two"], values = {};
        \\  function store(name, index) { values[name] = index; }
        \\  for (var i = 0; i < names.length; ++i) store(names[i], i);
        \\  module.exports = values;
        \\})();
    , "input.js", .{ .sourcemap = true, .sourcemap_output_filename = "out.js" }, true, false);
}

test "unchanged JavaScript: discarded typed arrow nodes do not exclude ordinary ternaries" {
    const source = "var value; var result = flag ? (value = read()) : fallback; consume(result, value);";
    try expectUnchangedJavaScriptParity(source, "ternary.js", .{ .sourcemap = true }, true, false);

    // A real default parameter after the same ternary is reachable, even
    // though it has the same tag as the discarded parameter before it.
    try expectUnchangedJavaScriptParity(source ++ " function use(x = read()) { return x; }", "defaults.js", .{ .sourcemap = true }, false, false);
}

test "unchanged JavaScript: failed return type guesses after parenthesized assignments" {
    const source =
        \\var result;
        \\function mark(flag) { return flag ? (result = !0) : !1; }
        \\var a = mark(0) ? (result = 1) : this.value;
        \\var b = mark(0) ? (result = 2) : typeof result;
        \\var c = mark(0) ? (result = 3) : undefined;
        \\var d = mark(0) ? (result = 4) : [];
        \\var e = mark(0) ? (result = 5) : {};
    ;
    for ([_]bool{ false, true }) |maps| try expectUnchangedJavaScriptParity(source, "conditional.js", .{
        .es_target = .es2022,
        .unsupported = TransformOptions.compat.fromESTarget(.es2022),
        .sourcemap = maps,
    }, true, false);
}

// Exercise the private syntax gate directly. Parsing an actual syntax error
// already stops the public transpile pipeline before this gate runs.
test "unchanged JavaScript: a reachable invalid node still requires the editor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try Scanner.init(a, "var result = 1;");
    var parser = Parser.init(a, &scanner);
    parser.configureFromExtension(".js");
    const root = try parser.parse();
    for (parser.ast.nodes.items) |*node| {
        if (node.tag != .numeric_literal) continue;
        node.tag = .invalid;
        var reachable: ast_walk.NodeMap(void) = .empty;
        try std.testing.expect(!try unchangedJavaScriptSyntax(a, &parser.ast, &.{}, root, &reachable));
        return;
    }
    return error.MissingLiteral;
}

test "unchanged JavaScript: explicit modern targets share the checked source path" {
    const compat = TransformOptions.compat;
    const source =
        \\#!/usr/bin/env node
        \\"use strict";
        \\if (process.env.NODE_ENV !== "production") (function () {
        \\  var value, pattern = /^(?:alpha|beta)[A-Z]/;
        \\  function check(name) { return pattern.test(name) ? (value = read()) : null; }
        \\  module.exports = check;
        \\})();
    ;
    for ([_]compat.ESTarget{ .es2022, .es2023, .es2024, .es2025, .esnext }) |target| {
        try expectUnchangedJavaScriptParity(source, "input.js", .{
            .es_target = target,
            .unsupported = compat.fromESTarget(target),
            .sourcemap = true,
        }, true, false);
    }
}

test "unchanged JavaScript: ES2022 edits and explicit feature overrides keep the editor" {
    const compat = TransformOptions.compat;
    const modern: TranspileOptions = .{ .es_target = .es2022, .unsupported = compat.fromESTarget(.es2022), .sourcemap = true };
    for ([_][]const u8{
        "var pattern = /(?s:.)x/;",
        "var pattern = /(?<y>a)|(?<y>b)/;",
        "function read() { using handle = open(); return handle.value; }",
        "class Box { accessor value = 3; }",
    }) |source| try expectUnchangedJavaScriptParity(source, "input.js", modern, false, false);

    var custom = modern;
    custom.unsupported.exponentiation = true;
    try expectUnchangedJavaScriptParity("var square = input ** 2;", "input.js", custom, false, false);
    try expectUnchangedJavaScriptParity("var square = input ** 2;", "input.js", .{ .es_target = .es5 }, false, false);
}

test "unchanged JavaScript: lowering options, dynamic scope and diagnostics keep the editor" {
    try expectUnchangedJavaScriptParity("console.log(DEBUG);", "input.js", .{ .define = &.{.{ .key = "DEBUG", .value = "false" }}, .sourcemap = true }, false, false);
    try expectUnchangedJavaScriptParity("function read(x) { return eval('x'); }", "input.js", .{}, false, false);
    try expectUnchangedJavaScriptParity("class Box { value = 1; }", "input.js", .{}, false, false);
    try expectUnchangedJavaScriptParity("var o = { __proto__: null, __proto__: null };", "input.js", .{ .sourcemap = true }, false, true);
}

test "nested transpile uses only the supplied runtime for plans, AST tracing and reports" {
    const Probe = struct {
        writer: std.Io.Writer,
        source_slots: usize = 0,
        strict_reports: usize = 0,
        fn emit(ctx: ?*anyopaque, _: runtime_port.Level, message: runtime_port.Message) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.writer.print("{f}", .{message}) catch unreachable;
        }
        fn audit(ctx: ?*anyopaque, phase: runtime_port.SymbolAudit, _: []const u8, _: *const runtime_port.ExactReport) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (phase == .source_slots) self.source_slots += 1;
        }
        fn compilerAudit(ctx: ?*anyopaque, _: []const u8, report: runtime_port.CompilerAudit) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (report == .strict) self.strict_reports += 1;
        }
    };
    var bytes: [8192]u8 = undefined;
    var probe: Probe = .{ .writer = .fixed(&bytes) };
    const host: runtime_port.Runtime = .{ .diagnostics = .{ .context = &probe, .emitFn = Probe.emit, .auditFn = Probe.audit, .compilerAuditFn = Probe.compilerAudit } };
    var enabled = host.snapshotForBuild(1, &.{ "transform_plan", "ast_mutation" });
    enabled.flags = .{ .transpile_fast_path_disabled = true, .mem_profile = true, .debug_symbol_coverage = true, .debug_synthetic_coverage = true };
    const a = std.testing.allocator;
    const source = "export const first = 1; export const second = 2;";
    var active = try transpileWithRuntime(a, source, "sample.ts", .{}, enabled);
    defer active.deinit(a);
    const output = probe.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "reason=disabled_by_env") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "[ast_mutation] addNode") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "[mem]") != null);
    var quiet = try transpileWithRuntime(a, source, "sample.ts", .{}, host.snapshot(1));
    defer quiet.deinit(a);
    try std.testing.expectEqualStrings(active.code, quiet.code);
    try std.testing.expectEqual(output.len, probe.writer.buffered().len);
    try std.testing.expectEqual(@as(usize, 1), probe.source_slots);
    try std.testing.expectEqual(@as(usize, 1), probe.strict_reports);
}
