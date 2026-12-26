//! Runtime helper virtual module 의 named import statement 를 transformer finalize 단계에 emit (#1961).
//!
//! Transformer 가 visit 도중 set 한 `RuntimeHelpers` 비트맵을 보고, 각 비트가 가리키는
//! helper base 들을 묶어 `import { __generator } from "\x00zntc:runtime/generator"`
//! 형태의 import_declaration 노드를 program body 앞에 추가한다. graph parse 단계가
//! 이 노드를 발견해 helper module 을 chunk 분배 대상으로 등록한다.
//!
//! ## 비트맵 → 모듈 매핑
//!
//! `runtime_helper_modules.zig::moduleShortFor` 가 helper base name → module short name
//! 매핑의 단일 소스. 이 모듈은 RuntimeHelpers 의 packed 비트가 어떤 base 들을 import
//! 해야 하는지만 정의 — 모듈 short name 자체는 lookup.
//!
//! 비트 하나가 여러 base 를 export 하는 모듈을 가리키는 경우 (decorator/es-decorator/
//! using/class-static-private-field) 한 import statement 에 named specifier 를 모두 묶는다.
//!
//! ## 활성화 조건
//!
//! `TransformOptions.emit_runtime_helper_imports = true` 일 때만 동작. graph parse
//! 단계의 transformer pre-pass 만 이 플래그를 set — emitter 의 in-place transformer
//! 호출은 false 유지 (그래프 통합 없이 helper specifier 만 출력에 들어가는 사고 방지).

const std = @import("std");
const giveUp = @import("failure.zig").giveUp;
const ast_mod = @import("../parser/ast.zig");
const NodeIndex = ast_mod.NodeIndex;
const Span = @import("../lexer/token.zig").Span;
const ImportPhase = @import("../parser/module.zig").ImportPhase;
const helper_modules = @import("../runtime_helper_modules.zig");
const helper_names = @import("../runtime_helper_names.zig");
const RuntimeHelpers = @import("runtime_helper_bits.zig").RuntimeHelpers;
const es_helpers = @import("es_helpers.zig");

/// RuntimeHelpers 비트 ↔ helper base list 매핑.
/// 비트 하나 = helper module 하나. `bases` 의 첫 항목은 module short 결정용 lookup key
/// (같은 모듈 안의 helper 라 어느 것을 골라도 동일 short 반환). 나머지는 named export.
///
/// `bit` 은 `RuntimeHelpers` 의 packed struct field 이름과 1:1 매칭되는 enum tag —
/// `@field(helpers, @tagName(bit))` 로 read. typo / 비트 rename 시 즉시 컴파일 에러
/// (string field 패턴 + comptime `@hasField` assertion 보다 강한 보장).
const HelperBit = enum {
    async_helper,
    extends,
    spread_array,
    generator,
    rest,
    values,
    to_binary,
    keep_names,
    class_private_method_init,
    class_private_method_get,
    class_call_check,
    call_super,
    super_get,
    super_set,
    derived_constructor,
    tagged_template_literal,
    using_ctx,
    class_static_private_field,
    es_decorator,
    legacy_decorator,
    metadata,
    async_values,
    class_private_field_set,
    async_generator,
    await_helper,
    tdz,
    read,
    wrap_regex,
    yield_star,
    public_field,
    to_property_key,
    native_parameter_named_property,
    pow,
    runtime_require,
};

const BitDef = struct {
    bit: HelperBit,
    bases: []const []const u8,
};

const BIT_DEFS = [_]BitDef{
    .{ .bit = .async_helper, .bases = &.{"__async"} },
    .{ .bit = .extends, .bases = &.{"__extends"} },
    .{ .bit = .spread_array, .bases = &.{"__toConsumableArray"} },
    .{ .bit = .generator, .bases = &.{"__generator"} },
    .{ .bit = .rest, .bases = &.{"__rest"} },
    .{ .bit = .values, .bases = &.{"__values"} },
    .{ .bit = .to_binary, .bases = &.{"__toBinary"} },
    .{ .bit = .keep_names, .bases = &.{"__name"} },
    .{ .bit = .class_private_method_init, .bases = &.{"__classPrivateMethodInit"} },
    .{ .bit = .class_private_method_get, .bases = &.{"__classPrivateMethodGet"} },
    .{ .bit = .class_call_check, .bases = &.{"__classCallCheck"} },
    .{ .bit = .call_super, .bases = &.{"__callSuper"} },
    .{ .bit = .super_get, .bases = &.{"__superGet"} },
    .{ .bit = .super_set, .bases = &.{"__superSet"} },
    .{ .bit = .derived_constructor, .bases = &.{
        "__assertThisInitialized",
        "__assertThisUninitialized",
        "__possibleConstructorReturn",
        "__nativeCtorThis",
    } },
    .{ .bit = .tagged_template_literal, .bases = &.{"__taggedTemplateLiteral"} },
    .{ .bit = .using_ctx, .bases = &.{ "__using", "__callDispose" } },
    .{ .bit = .class_static_private_field, .bases = &.{
        "__classCheckPrivateStaticAccess",
        "__classCheckPrivateStaticFieldDescriptor",
        "__classStaticPrivateFieldSpecGet",
        "__classStaticPrivateFieldSpecSet",
    } },
    .{ .bit = .es_decorator, .bases = &.{
        "__esDecorate",
        "__runInitializers",
        "__setFunctionName",
        "__propKey",
    } },
    .{ .bit = .legacy_decorator, .bases = &.{ "__decorateClass", "__decorateParam", "__defProp2" } },
    .{ .bit = .metadata, .bases = &.{"__metadata"} },
    .{ .bit = .async_values, .bases = &.{"__asyncValues"} },
    .{ .bit = .class_private_field_set, .bases = &.{"__classPrivateFieldSet"} },
    .{ .bit = .async_generator, .bases = &.{"__asyncGenerator"} },
    .{ .bit = .yield_star, .bases = &.{"__yieldStar"} },
    .{ .bit = .public_field, .bases = &.{"__publicField"} },
    .{ .bit = .to_property_key, .bases = &.{"__toPropertyKey"} },
    .{ .bit = .native_parameter_named_property, .bases = &.{"__namedProperty"} },
    .{ .bit = .pow, .bases = &.{"__pow"} },
    .{ .bit = .runtime_require, .bases = &.{"__runtimeRequire"} },
    .{ .bit = .await_helper, .bases = &.{"__await"} },
    .{ .bit = .tdz, .bases = &.{"__tdz"} },
    .{ .bit = .read, .bases = &.{"__read"} },
    .{ .bit = .wrap_regex, .bases = &.{"__wrapRegExp"} },
};

comptime {
    @setEvalBranchQuota(10_000);
    // HelperBit 의 모든 tag 가 RuntimeHelpers 의 실 필드와 매핑되는지 빌드 타임 검증.
    // enum rename 시 즉시 컴파일 에러로 노출.
    for (@typeInfo(HelperBit).@"enum".field_names) |name| {
        if (!@hasField(RuntimeHelpers, name)) {
            @compileError("HelperBit tag '" ++ name ++ "' not present on RuntimeHelpers");
        }
    }
    // 반대 방향도 확인한다. 사용 비트가 import 목록에서 빠지면 live helper
    // Reference가 import binding 없이 남는다.
    for (@typeInfo(RuntimeHelpers).@"struct".field_names) |name| {
        if (std.mem.eql(u8, name, "_padding")) continue;
        if (!@hasField(HelperBit, name)) {
            @compileError("RuntimeHelpers field '" ++ name ++ "' missing from HelperBit");
        }
    }
    // Enum 선언만 있고 BIT_DEFS에 빠진 경우에도 import가 조용히 누락된다.
    for (@typeInfo(HelperBit).@"enum".field_names) |name| {
        var count: usize = 0;
        for (BIT_DEFS) |def| {
            if (std.mem.eql(u8, name, @tagName(def.bit))) count += 1;
        }
        if (count != 1) {
            @compileError("HelperBit tag '" ++ name ++ "' must occur once in BIT_DEFS");
        }
    }
}

/// 비트맵에 set 된 비트마다 import_declaration 노드 1개씩 생성하여 `out` 에 append.
/// `span` 은 새 노드의 위치 정보 (prepend 대상의 span 권장).
/// `self` 는 transformer (allocator/ast/scratch/options 가짐).
pub fn appendHelperImports(
    self: anytype,
    helpers: RuntimeHelpers,
    span: Span,
    out: *std.ArrayList(NodeIndex),
) !void {
    inline for (BIT_DEFS) |def| {
        if (@field(helpers, @tagName(def.bit))) {
            try emitOne(self, def.bases, span, out);
        }
    }
    if (self.spread_props_used) try emitOne(self, &.{"__spreadProps"}, span, out);
    if (self.spread_values_used) try emitOne(self, &.{"__spreadValues"}, span, out);
    if (self.class_methods_used) try emitOne(self, &.{"__classMethods"}, span, out);
    if (self.native_setter_used) try emitOne(self, &.{"__nativeSetter"}, span, out);
    if (self.suspension_invoke_used) try emitOne(self, &.{"__suspensionInvoke"}, span, out);
    if (self.class_define_property_used) {
        try emitOne(self, &.{"__classDefineProperty"}, span, out);
    }
}

fn emitOne(
    self: anytype,
    bases: []const []const u8,
    span: Span,
    out: *std.ArrayList(NodeIndex),
) !void {
    // (#4596) 합성 노드 span 은 *위치 anchor* 로만 쓰고 길이 0 으로 접는다 — 자세한 근거는
    // `jsx_runtime_imports.zig::emitImportDeclaration` 의 동일 주석. 요약: 호출자가 넘기는
    // program root span (파일 전체) 을 노드 span 으로 쓰면 span 포함 관계 소비자
    // (`NamespaceAccessIndex.decl_ranges` → `isInDecl`) 에게 이 import 가 파일 전체를 덮는
    // 선언 범위로 보여, 그 모듈의 모든 참조가 "선언 내부" 로 skip 된다.
    const anchor: Span = .{ .start = span.start, .end = span.start };

    // bases[0] 이 module 안의 한 helper. moduleShortFor 가 module short 를 반환.
    const id = (try helper_modules.idForBase(self.allocator, bases[0])) orelse return;
    defer self.allocator.free(id);

    // source string_literal: codegen 이 raw span text 를 그대로 출력하므로 quote 포함.
    const quoted = try std.fmt.allocPrint(self.allocator, "\"{s}\"", .{id});
    defer self.allocator.free(quoted);
    const source_span = try self.ast.addString(quoted);
    const source_node = try self.ast.addNode(.{
        .tag = .string_literal,
        .span = source_span,
        .data = .{ .string_ref = source_span },
    });

    const scratch_top = self.scratch.items.len;
    defer self.scratch.shrinkRetainingCapacity(scratch_top);

    for (bases) |base| {
        const callsite_symbol_id = self.runtime_helper_symbol_ids.get(base);
        const callsite_symbol_name_span = if (callsite_symbol_id) |symbol_id| blk: {
            const editor = self.semantic_editor orelse return giveUp(self, "runtime helper import has a SymbolId without a semantic editor", .{});
            const raw_id = @backingInt(symbol_id);
            if (raw_id >= editor.symbols.items.len)
                return giveUp(self, "runtime helper import has an out-of-range callsite SymbolId", .{});
            const symbol = editor.symbols.items[raw_id];
            if (symbol.kind != .import_binding or symbol.scope_id != self.programScope())
                return giveUp(self, "runtime helper import callsite SymbolId has an invalid owner", .{});
            break :blk symbol.name;
        } else null;
        // `Ast.getText` returns a slice into its string table, which later
        // `addString` calls can relocate. Keep the producer-selected spelling
        // stable while constructing the remaining import nodes.
        const local_storage = if (callsite_symbol_name_span) |name_span|
            try self.allocator.dupe(u8, self.ast.getText(name_span))
        else
            null;
        defer if (local_storage) |name| self.allocator.free(name);
        const local: []const u8 = if (local_storage) |name|
            name
        else
            helper_names.helperName(base, self.options.minify_whitespace);

        // imported(`__generator`)는 헬퍼 모듈이 내보낸 이름, local 은 변환기가 만든 지역 이름.
        const imported_node = try es_helpers.makePropertyName(self, base);

        // local == base 면 같은 노드 재사용 (parser 패턴 — module.zig:516).
        // A callsite-backed helper already owns its exact local spelling. Do not
        // run the generic synthetic-name resolver again while materializing the
        // import binding; it can suffix the alias and disconnect it from that ID.
        const local_node = if (std.mem.eql(u8, local, base))
            imported_node
        else if (callsite_symbol_name_span) |name_span| blk: {
            break :blk try es_helpers.makeExactSyntheticRefFromSpan(self, name_span);
        } else try es_helpers.makeExactSyntheticRef(self, local);

        // #2869 import_specifier 의 local_node 를 helper marker 에 등록 → resync 의
        // visitImportDeclaration 이 user scope 가 아닌 helper_scope_map 으로 binding.
        // imported_node 는 export name 슬롯이라 일반 식별자 visitor 를 통과하지 않지만,
        // 미래 visitor 가 추가될 때를 대비해 동일하게 marker 를 set (defensive).
        try self.markRuntimeHelperRef(local_node);
        if (local_node != imported_node) try self.markRuntimeHelperRef(imported_node);

        const spec = try self.ast.addNode(.{
            .tag = .import_specifier,
            .span = anchor,
            .data = .{ .binary = .{ .left = imported_node, .right = local_node, .flags = 0 } },
        });
        if (self.semantic_edit_enabled) {
            const symbol_id = callsite_symbol_id orelse blk: {
                const import_symbol_id = try self.declareRuntimeHelperImportId(local_node, local, anchor);
                if (self.runtime_helper_symbol_ids.get(base)) |existing| {
                    if (existing != import_symbol_id)
                        return giveUp(self, "runtime helper import {s} changed SymbolId while registering its import", .{base});
                    break :blk existing;
                }

                // A grouped import can include exports with no source callsite.
                // Keep their exact declaration identity under the same canonical
                // base key used by callsite-backed helpers, so later consumers do
                // not have to rediscover it from the local spelling.
                if (self.name_arena == null) self.name_arena = std.heap.ArenaAllocator.init(self.allocator);
                const stable_base = try self.name_arena.?.allocator().dupe(u8, base);
                try self.runtime_helper_symbol_ids.put(self.allocator, stable_base, import_symbol_id);
                break :blk import_symbol_id;
            };
            if (self.runtime_helper_symbol_ids.get(base)) |registered| {
                if (registered != symbol_id)
                    return giveUp(self, "runtime helper import {s} disagrees with its registered SymbolId", .{base});
            } else {
                return giveUp(self, "runtime helper import {s} was not registered by its canonical base", .{base});
            }
            try self.bindRuntimeHelperImportById(local_node, local, symbol_id, anchor);
        } else {
            try self.bindRuntimeHelperImport(local_node, local, anchor);
        }
        try self.scratch.append(self.allocator, spec);
    }

    const specs = try self.ast.addNodeList(self.scratch.items[scratch_top..]);
    const extra_start = try self.ast.addExtras(&.{
        specs.start,
        specs.len,
        @backingInt(source_node),
        @backingInt(ImportPhase.none),
        0, // attrs.start
        0, // attrs.len
    });
    const decl = try self.ast.addNode(.{
        .tag = .import_declaration,
        .span = anchor,
        .data = .{ .extra = extra_start },
    });
    try out.append(self.allocator, decl);
}

// ============================================================
// 단위 테스트
// ============================================================

test "BIT_DEFS 의 모든 base 가 helper_modules 에 등록되어 있음" {
    // 빌드 타임 drift 가드: BIT_DEFS 추가 후 helper_modules.MODULES 매핑 누락이 즉시 노출.
    inline for (BIT_DEFS) |def| {
        for (def.bases) |base| {
            try std.testing.expect(helper_modules.moduleShortFor(base) != null);
        }
    }
}

test "BIT_DEFS 의 같은 비트 안 모든 base 가 동일 module short 로 매핑" {
    // 묶음 모듈 (decorator/es-decorator/using/class-static-private-field) 의 base 가
    // 같은 short 인지 검증. drift 시 한 비트가 두 모듈에 분산되어 import 출력 깨짐.
    inline for (BIT_DEFS) |def| {
        if (def.bases.len > 1) {
            const first_short = helper_modules.moduleShortFor(def.bases[0]).?;
            for (def.bases[1..]) |base| {
                const s = helper_modules.moduleShortFor(base).?;
                try std.testing.expectEqualStrings(first_short, s);
            }
        }
    }
}

test "generated class Object globals keep classCallCheck as a singleton runtime bit" {
    inline for (BIT_DEFS) |def| {
        if (def.bit == .class_call_check) {
            try std.testing.expectEqual(@as(usize, 1), def.bases.len);
            try std.testing.expectEqualStrings("__classCallCheck", def.bases[0]);
        }
    }
}
