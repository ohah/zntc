//! ZNTC Identifier Mangler
//!
//! 변수 이름을 짧은 이름으로 교체한다. 번들 크기를 ~70% 절감하는 핵심 최적화.
//!
//! 이름을 고르는 규칙은 `scope_names.zig` 에 있다. 여기에는 단일 파일용 입구와, 이름을 바꾸지 않는
//! 심볼의 판정, 이름의 순서(Base54)가 있다.
//!
//! 규칙:
//!   - export된 심볼은 mangling 하지 않음
//!   - import 바인딩은 mangling 하지 않음 (번들러가 처리)
//!   - 예약어/글로벌 이름은 건너뜀
//!   - 함수 파라미터도 mangling 대상

const std = @import("std");
const scope_names = @import("scope_names.zig");
const Scope = @import("../semantic/scope.zig").Scope;
const ScopeId = @import("../semantic/scope.zig").ScopeId;
const Symbol = @import("../semantic/symbol.zig").Symbol;
const SymbolKind = @import("../semantic/symbol.zig").SymbolKind;
const Reference = @import("../semantic/symbol.zig").Reference;
const Span = @import("../lexer/token.zig").Span;

pub const ManglerResult = struct {
    /// symbol_id -> 새 이름. codegen의 linking_metadata.renames에 주입.
    renames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    allocator: std.mem.Allocator,
    /// 이 호출의 측정값. `--mangle-report` 경로 외엔 무시됨. #1760 property harness.
    stats: ManglerStats = .{},

    pub fn deinit(self: *ManglerResult) void {
        var it = self.renames.valueIterator();
        while (it.next()) |v| self.allocator.free(v.*);
        self.renames.deinit(self.allocator);
    }

    /// renames의 소유권을 이전하고, 이 결과를 안전하게 해제 가능한 상태로 만든다.
    /// 호출 후 renames의 값 문자열은 호출자가 해제 책임을 진다.
    pub fn takeRenames(self: *ManglerResult) std.AutoHashMapUnmanaged(u32, []const u8) {
        const taken = self.renames;
        self.renames = .empty;
        return taken;
    }
};

/// Mangler 호출 1회의 측정값. Unified mangler 로 마이그레이션 전/후의
/// property 검증 (번들 크기 ± 1%, 이름 길이 총합 등) 에 사용.
pub const ManglerStats = struct {
    /// 고유한 이름의 수.
    slot_count: usize = 0,
    /// 고유한 이름 길이의 합.
    slot_name_length_sum: usize = 0,
    /// 쓴 이름 가운데 가장 뒤의 base54 번호 + 1 (예약어 스킵 포함).
    name_counter_final: u32 = 0,
    /// 파일 전체가 피한 이름의 수.
    reserved_size: usize = 0,
    /// 이름이 바뀐 심볼 수.
    renamed_symbol_count: usize = 0,
    /// reserved/global 충돌로 아무도 쓰지 못한 1글자 이름의 수.
    reserved_skips_1char: usize = 0,
    /// 참조가 쓰임을 다 보여 주지 않아 파일 안 모든 함수가 피한 이름의 수.
    unsure: usize = 0,
};

/// mangle() 입력 데이터.
pub const MangleInput = struct {
    scopes: []const Scope,
    symbols: []const Symbol,
    scope_maps: []const std.StringHashMapUnmanaged(usize),
    references: []const Reference,
    /// See `scope_names.Input`.
    references_are_final: bool = true,
    block_scopes: bool = true,
    class_names: []const scope_names.ClassName = &.{},
    source: []const u8,
    /// 번들 모드에서 mangling 제외할 symbol indices (null이면 없음)
    skip_symbols: ?std.DynamicBitSet = null,
    /// Names that no variable may get. Borrowed.
    external_reserved: ?*const std.StringHashMapUnmanaged(void) = null,
    /// Keep preserved JSX component bindings out of the lowercase intrinsic-name space.
    preserve_jsx_components: bool = false,
    /// 변환 **뒤** AST 를 다시 분석한 심볼이면 이름이 원문이 아니라 `string_table` 에 있을 수
    /// 있다(`_loop`, `x$1` …). 주어지면 이름을 `source` 대신 이 AST 에서 읽는다 (#4759).
    ast: ?*const @import("../parser/ast.zig").Ast = null,
};

/// Names the variables of one file.
pub fn mangle(allocator: std.mem.Allocator, input: MangleInput) !ManglerResult {
    if (input.scopes.len == 0 or input.symbols.len == 0) return .{ .allocator = allocator };
    var native = try @import("../semantic/native_name_affinity.zig").bindingMask(allocator, input.symbols);
    defer native.deinit();
    var skip = try std.DynamicBitSet.initEmpty(allocator, input.symbols.len);
    defer skip.deinit();
    if (input.skip_symbols) |existing| {
        var it = existing.iterator(.{});
        while (it.next()) |index| if (index < input.symbols.len) skip.set(index);
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var table: scope_names.Table = .{ .allocator = allocator, .reserved = null };
    defer table.deinit();
    var stats: ManglerStats = .{};
    const numbers = try scope_names.assign(arena.allocator(), &table, .{
        .scopes = input.scopes,
        .symbols = input.symbols,
        .scope_maps = input.scope_maps,
        .references = input.references,
        .skip = skip,
        .native = native,
        .reserved = input.external_reserved,
        .class_names = input.class_names,
        .preserve_jsx_components = input.preserve_jsx_components,
        .references_are_final = input.references_are_final,
        .block_scopes = input.block_scopes,
    }, &stats);

    var renames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    errdefer {
        var it = renames.valueIterator();
        while (it.next()) |v| allocator.free(v.*);
        renames.deinit(allocator);
    }
    const source = if (input.ast) |ast| ast.source else input.source;
    for (numbers, 0..) |number, i| {
        if (number == scope_names.NONE) continue;
        const name = table.texts.items[number];
        if (std.mem.eql(u8, input.symbols[i].preferredOutputName(source), name)) continue;
        try renames.ensureUnusedCapacity(allocator, 1);
        renames.putAssumeCapacity(@intCast(i), try allocator.dupe(u8, name));
    }
    stats.renamed_symbol_count = renames.count();
    return .{ .renames = renames, .allocator = allocator, .stats = stats };
}

// ============================================================
// Children 역산 (parent -> children adjacency list)
// ============================================================

const ChildrenList = struct {
    /// offsets[scope_id] = children_list 내 시작 인덱스. 길이 = scope_count + 1.
    offsets: []u32,
    /// flat children 배열.
    list: []u32,
};

pub fn buildChildrenList(allocator: std.mem.Allocator, scopes: []const Scope) !ChildrenList {
    const n = scopes.len;

    // Pass 1: 각 scope의 children 수 카운트
    var counts = try allocator.alloc(u32, n);
    defer allocator.free(counts);
    @memset(counts, 0);
    for (scopes[1..]) |s| {
        if (!s.parent.isNone() and s.parent.toIndex() < n) {
            counts[s.parent.toIndex()] += 1;
        }
    }

    // Pass 2: prefix sum -> offsets
    var offsets = try allocator.alloc(u32, n + 1);
    offsets[0] = 0;
    for (0..n) |i| {
        offsets[i + 1] = offsets[i] + counts[i];
    }
    const total_children = offsets[n];

    // Pass 3: 채우기
    var list = try allocator.alloc(u32, total_children);
    // counts를 write pointer로 재사용
    @memset(counts, 0);
    for (scopes[1..], 1..) |s, i| {
        if (!s.parent.isNone() and s.parent.toIndex() < n) {
            const pi = s.parent.toIndex();
            list[offsets[pi] + counts[pi]] = @intCast(i);
            counts[pi] += 1;
        }
    }

    return .{ .offsets = offsets, .list = list };
}

// ============================================================
// Base54 이름 생성 (oxc 호환 문자 순서)
// ============================================================

/// Base54 문자열. gzip 최적화를 위해 빈도 높은 문자가 앞에 배치.
/// oxc: crates/oxc_mangler/src/base54.rs
const BASE54_CHARS = "etnriaoscludfpmhg_vybxSCwTEDOkAjMNPFILRzBVHUWGKqJYXZQ$0123456789";
const BASE54_DIGIT = blk: {
    var digits: [256]u8 = @splat(BASE54_CHARS.len);
    for (BASE54_CHARS, 0..) |c, i| digits[c] = @intCast(i);
    break :blk digits;
};

/// 숫자 n을 Base54 식별자로 인코딩.
/// 첫 글자: 54개 (숫자 제외, JS IdentifierStart)
/// 후속 글자: 64개 (숫자 포함, JS IdentifierPart)
pub fn base54(n: u32, buf: *[8]u8) []const u8 {
    const FIRST_BASE: u32 = 54;
    const REST_BASE: u32 = 64;

    var num = n;
    var len: usize = 0;

    // 첫 글자
    buf[len] = BASE54_CHARS[num % FIRST_BASE];
    len += 1;
    num /= FIRST_BASE;

    // 나머지 글자
    while (num > 0) {
        num -= 1;
        buf[len] = BASE54_CHARS[num % REST_BASE];
        len += 1;
        num /= REST_BASE;
    }

    return buf[0..len];
}

// ============================================================
// 내부 타입
// ============================================================

// ============================================================
// mangling 제외 판정
// ============================================================

/// 이름이 바깥에서 관찰되어 바꾸면 안 되는 심볼 — export·import·클래스 식 이름.
/// 단일 파일 minify 는 변환 **뒤**를 다시 분석해 이름을 짓는데(#4759), 변환이 이 사실을
/// 지울 수 있어(TS `export =` → `module.exports =`) 변환 전 심볼로 이 판정을 다시 한다.
pub fn preservesName(sym: Symbol) bool {
    if (sym.isExported()) return true;
    if (sym.decl_flags.is_import and sym.synthetic_kind != .runtime_helper_preamble and
        sym.synthetic_kind != .runtime_helper_import) return true;
    // `const Foo = class Bar {}` 의 inner `Bar` (#2197). mangle 시 `.name` 프로퍼티도
    // 함께 바뀌므로 spec 준수를 위해 원본 이름 보존.
    if (sym.decl_flags.preserve_class_name) return true;
    return false;
}

/// Whether the output has this name of the source or of the compiler.
pub fn keepsName(sym: Symbol, name: []const u8, scopes: []const Scope) bool {
    if (shouldSkip(sym, name)) return true;
    // direct eval / with 스코프 바인딩(#1258): 동적 lookup 대상이다.
    if (!sym.scope_id.isNone() and sym.scope_id.toIndex() < scopes.len and scopes[sym.scope_id.toIndex()].blocksMangling()) return true;
    // codegen 은 그 밖의 합성 심볼을 만들 때 고른 이름으로 쓴다.
    const kind = sym.synthetic_kind orelse return false;
    return switch (kind) {
        .namespace_iife_parameter, .enum_iife_parameter, .runtime_helper_preamble, .runtime_helper_import, .worklet_factory_local => false,
        else => true,
    };
}

fn shouldSkip(sym: Symbol, name: []const u8) bool {
    if (hasFixedOutputName(sym)) return true;
    if (preservesName(sym)) return true;
    if (std.mem.eql(u8, name, "arguments")) return true;
    return false;
}

/// These semantic-only symbols represent bindings that codegen emits without a
/// parser binding node. Keep only symbols whose codegen paths cannot yet resolve
/// their final spelling from the SymbolId out of the mangler.
fn hasFixedOutputName(sym: Symbol) bool {
    const kind = sym.synthetic_kind orelse return false;
    return switch (kind) {
        .implicit_arguments,
        .cjs_runtime_internal_local,
        .esm_runtime_internal_local,
        .esm_interop_runtime_internal_local,
        .hmr_runtime_internal_local,
        .bundler_runtime_helper,
        .require_shim_local,
        => true,
        // These bundler wrapper symbols can receive their final name in Phase A;
        // their original spelling is not necessarily present in emitted output.
        .default_export, .cjs_exports, .cjs_require, .esm_init, .namespace_iife_parameter, .enum_iife_parameter, .runtime_helper_preamble, .runtime_helper_import, .worklet_factory_local, .enum_iife_member, .cjs_wrapper_exports_parameter, .cjs_wrapper_module_parameter, .cjs_runtime_factory, .optional_catch_binding, .stage3_metadata_binding, .stage3_class_this_binding, .stage3_class_decorator_binding, .stage3_member_decorator_binding, .generator_state_parameter, .class_super_parameter, .new_target_capture_binding, .this_capture_binding, .arguments_capture_binding, .class_self_write_binding, .class_self_alias_binding, .anonymous_class_export_binding, .anonymous_class_expression_binding, .block_scoping_loop_binding, .for_of_step_binding, .object_super_home_binding, .block_scoping_loop_ret_binding, .tagged_template_function_binding, .standalone_temp_binding, .standalone_generated_binding, .lexical_initialization_flag => false,
    };
}

/// The `n` of `base54(n)`, null for a name that it does not make.
pub fn base54Number(name: []const u8) ?u32 {
    if (name.len == 0 or name.len > 4) return null;
    const first = BASE54_DIGIT[name[0]];
    if (first >= 54) return null;
    var rest: u32 = 0;
    var i = name.len;
    while (i > 1) {
        i -= 1;
        const digit = BASE54_DIGIT[name[i]];
        if (digit >= 64) return null;
        rest = rest * 64 + digit + 1;
    }
    return rest * 54 + first;
}

// ============================================================
// 예약어/글로벌 체크
// ============================================================

pub fn isReservedOrGlobal(name: []const u8) bool {
    // JS 예약어 + 리터럴 + 글로벌 (길이 2~6만 체크 — 1글자는 충돌이 없고
    // 7글자+는 base54에서 도달 어려움)
    const reserved = [_][]const u8{
        // 2글자
        "do",     "if",     "in",     "of",
        // 3글자
        "for",    "let",    "new",    "try",
        "var",    "NaN",
        // 4글자 (`eval` 은 strict mode BindingIdentifier 금지 — #4312)
           "case",   "else",
        "enum",   "eval",   "null",   "this",
        "true",   "void",   "with",
        // 5글자
          "await",
        "break",  "catch",  "class",  "const",
        "false",  "super",  "throw",  "while",
        "yield",
        // 6글자
         "delete", "export", "import",
        "return", "switch", "typeof",
    };
    // #1618 / #1621: bundler runtime helper 축약 이름 — base54 가 사용자 심볼에
    //                동일 이름을 배정해 preamble 정의를 덮어쓰는 것을 방지.
    //                #1752: `runtime_helper_names.PAIRS` 공용 모듈 — 단일 소스 + mangler
    //                가 bundler 를 import 하지 않도록 레이어 역전 회피.
    const helpers = @import("../runtime_helper_names.zig").RESERVED_SHORT_NAMES;
    // Most short candidates have no reserved spelling with this initial and length.
    const lengths = comptime blk: {
        var masks: [256]u16 = @splat(0);
        for (reserved ++ helpers) |word| masks[word[0]] |= 1 << word.len;
        break :blk masks;
    };
    if (name.len == 0 or name.len >= 16 or lengths[name[0]] & (@as(u16, 1) << @intCast(name.len)) == 0) return false;
    for (reserved) |r| {
        if (std.mem.eql(u8, name, r)) return true;
    }
    for (helpers) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

// ============================================================
// 번들 모드 전용: Base54 이름 생성 (예약어 자동 스킵)
// ============================================================

/// Base54 이름을 하나 생성 (외부에서 카운터 관리). 예약어는 자동 스킵.
pub fn nextBase54Name(counter: *u32, buf: *[8]u8) []const u8 {
    var name = base54(counter.*, buf);
    counter.* += 1;
    while (isReservedOrGlobal(name)) {
        name = base54(counter.*, buf);
        counter.* += 1;
    }
    return name;
}

/// `nextBase54Name` + 외부 reserved set 충돌까지 함께 skip. skip 시 1글자 후보였던
/// 횟수만 `skips_1char` 에 누적 (총 skip 수는 counter 차로 derivable).
pub fn nextNonReservedBase54Name(
    counter: *u32,
    buf: *[8]u8,
    reserved: *const std.StringHashMapUnmanaged(void),
    skips_1char: *usize,
) []const u8 {
    return nextNonReservedBase54NameTwo(counter, buf, reserved, null, skips_1char);
}

/// `nextNonReservedBase54Name` 의 2-set variant — 추가 reserved set (전 모듈 공유) 도 함께
/// 검사. caller 가 global set 을 모듈마다 복제하지 않고 한 번만 build 후 share 하는 hot-path
/// 용 (#1760 K2-perf). 한쪽이 null 이면 1-set 와 동등.
pub fn nextNonReservedBase54NameTwo(
    counter: *u32,
    buf: *[8]u8,
    reserved_a: *const std.StringHashMapUnmanaged(void),
    reserved_b: ?*const std.StringHashMapUnmanaged(void),
    skips_1char: *usize,
) []const u8 {
    var name = nextBase54Name(counter, buf);
    while (reserved_a.contains(name) or (reserved_b != null and reserved_b.?.contains(name))) {
        if (name.len == 1) skips_1char.* += 1;
        name = nextBase54Name(counter, buf);
    }
    return name;
}

/// Emit a base54 name whose first character is safe for a preserved JSX component tag.
pub fn nextNonReservedBase54NameUppercase(
    counter: *u32,
    buf: *[8]u8,
    reserved_a: *const std.StringHashMapUnmanaged(void),
    reserved_b: ?*const std.StringHashMapUnmanaged(void),
    skips_1char: *usize,
) []const u8 {
    var name = nextBase54Name(counter, buf);
    buf[0] = std.ascii.toUpper(buf[0]);
    name = buf[0..name.len];
    while (reserved_a.contains(name) or (reserved_b != null and reserved_b.?.contains(name))) {
        if (name.len == 1) skips_1char.* += 1;
        name = nextBase54Name(counter, buf);
        buf[0] = std.ascii.toUpper(buf[0]);
        name = buf[0..name.len];
    }
    return name;
}

test "mangle: string_table 기반 생성 심볼도 rename 결과에 포함" {
    const allocator = std.testing.allocator;

    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false, .symbol_count = 0 },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .function, .is_strict = false, .symbol_count = 1 },
    };

    const string_table_bit: u32 = 0x80000000;
    const symbols = [_]Symbol{
        .{
            .name = .{ .start = string_table_bit, .end = string_table_bit + 5 },
            .scope_id = @fromBackingInt(@intCast(1)),
            .origin_scope = @fromBackingInt(@intCast(1)),
            .kind = .variable_var,
            .decl_flags = SymbolKind.variable_var.declFlags(),
            .declaration_span = Span{ .start = string_table_bit, .end = string_table_bit + 5 },
            .reference_count = 2,
            .synthetic_name = "_this",
        },
    };

    var empty_scope: std.StringHashMapUnmanaged(usize) = .empty;
    defer empty_scope.deinit(allocator);
    var function_scope: std.StringHashMapUnmanaged(usize) = .empty;
    defer function_scope.deinit(allocator);
    try function_scope.put(allocator, "_this", 0);

    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ empty_scope, function_scope };
    const refs = [_]Reference{
        .{
            .node_index = @fromBackingInt(@intCast(0)),
            .scope_id = @fromBackingInt(@intCast(1)),
            .symbol_id = @fromBackingInt(@intCast(0)),
            .flags = .{ .read = true },
        },
    };

    var result = try mangle(allocator, .{
        .scopes = &scopes,
        .symbols = &symbols,
        .scope_maps = &scope_maps,
        .references = &refs,
        .source = "",
    });
    defer result.deinit();

    try std.testing.expectEqualStrings("e", result.renames.get(0).?);
}

test "mangle: 형제 scope 가 같은 이름을 쓴다" {
    const allocator = std.testing.allocator;

    // scope tree: 0(root) → 1(func), 2(func) — 형제.
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false, .symbol_count = 0 },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .function, .is_strict = false, .symbol_count = 1 },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .function, .is_strict = false, .symbol_count = 1 },
    };
    const symbols = [_]Symbol{
        .{
            .name = .{ .start = 0, .end = 0 },
            .scope_id = @fromBackingInt(@intCast(1)),
            .origin_scope = @fromBackingInt(@intCast(1)),
            .kind = .variable_var,
            .decl_flags = SymbolKind.variable_var.declFlags(),
            .declaration_span = Span{ .start = 0, .end = 0 },
            .reference_count = 5,
            .synthetic_name = "alpha",
        },
        .{
            .name = .{ .start = 0, .end = 0 },
            .scope_id = @fromBackingInt(@intCast(2)),
            .origin_scope = @fromBackingInt(@intCast(2)),
            .kind = .variable_var,
            .decl_flags = SymbolKind.variable_var.declFlags(),
            .declaration_span = Span{ .start = 0, .end = 0 },
            .reference_count = 3,
            .synthetic_name = "beta",
        },
    };
    var s_root: std.StringHashMapUnmanaged(usize) = .empty;
    defer s_root.deinit(allocator);
    var s1: std.StringHashMapUnmanaged(usize) = .empty;
    defer s1.deinit(allocator);
    try s1.put(allocator, "alpha", 0);
    var s2: std.StringHashMapUnmanaged(usize) = .empty;
    defer s2.deinit(allocator);
    try s2.put(allocator, "beta", 1);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ s_root, s1, s2 };

    var result = try mangle(allocator, .{
        .scopes = &scopes,
        .symbols = &symbols,
        .scope_maps = &scope_maps,
        .references = &.{},
        .source = "",
    });
    defer result.deinit();

    // 형제 함수는 서로의 변수를 볼 수 없다.
    const a = result.renames.get(0) orelse return error.NoRename0;
    const b = result.renames.get(1) orelse return error.NoRename1;
    try std.testing.expectEqualStrings(a, b);
}

test "mangle: 블록의 변수는 함수의 var 와 이름이 다르다 (#2956)" {
    const allocator = std.testing.allocator;

    // scope tree: 0(root) → 1(func) → 2(block). outer=scope1, inner=scope2(자식).
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false, .symbol_count = 0 },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .function, .is_strict = false, .symbol_count = 1 },
        .{ .parent = @fromBackingInt(@intCast(1)), .kind = .block, .is_strict = false, .symbol_count = 1 },
    };
    const symbols = [_]Symbol{
        .{
            .name = .{ .start = 0, .end = 0 },
            .scope_id = @fromBackingInt(@intCast(1)),
            .origin_scope = @fromBackingInt(@intCast(1)),
            .kind = .variable_var,
            .decl_flags = SymbolKind.variable_var.declFlags(),
            .declaration_span = Span{ .start = 0, .end = 0 },
            .reference_count = 5,
            .synthetic_name = "outer",
        },
        .{
            .name = .{ .start = 0, .end = 0 },
            .scope_id = @fromBackingInt(@intCast(2)),
            .origin_scope = @fromBackingInt(@intCast(2)),
            .kind = .variable_let,
            .decl_flags = SymbolKind.variable_let.declFlags(),
            .declaration_span = Span{ .start = 0, .end = 0 },
            .reference_count = 3,
            .synthetic_name = "inner",
        },
    };
    var s_root: std.StringHashMapUnmanaged(usize) = .empty;
    defer s_root.deinit(allocator);
    var s1: std.StringHashMapUnmanaged(usize) = .empty;
    defer s1.deinit(allocator);
    try s1.put(allocator, "outer", 0);
    var s2: std.StringHashMapUnmanaged(usize) = .empty;
    defer s2.deinit(allocator);
    try s2.put(allocator, "inner", 1);
    const scope_maps = [_]std.StringHashMapUnmanaged(usize){ s_root, s1, s2 };

    var result = try mangle(allocator, .{
        .scopes = &scopes,
        .symbols = &symbols,
        .scope_maps = &scope_maps,
        .references = &.{},
        .source = "",
    });
    defer result.deinit();

    // 자식 scope 의 inner 가 부모 outer 와 다른 이름 (shadow 시 ReferenceError 방지).
    const o = result.renames.get(0) orelse return error.NoRenameOuter;
    const i = result.renames.get(1) orelse return error.NoRenameInner;
    try std.testing.expect(!std.mem.eql(u8, o, i));
}

test "mangle: 깊이 3 — grandchild ≠ grandparent, cousin 은 재사용" {
    const allocator = std.testing.allocator;

    // scope tree: 0(root) → 1(func) → {2(block), 3(block)} ; 2 → 4(block).
    //   gp@1, alpha@2, beta@3(=alpha 의 cousin), deepv@4(=gp 의 grandchild).
    const scopes = [_]Scope{
        .{ .parent = .none, .kind = .global, .is_strict = false, .symbol_count = 0 },
        .{ .parent = @fromBackingInt(@intCast(0)), .kind = .function, .is_strict = false, .symbol_count = 1 },
        .{ .parent = @fromBackingInt(@intCast(1)), .kind = .block, .is_strict = false, .symbol_count = 1 },
        .{ .parent = @fromBackingInt(@intCast(1)), .kind = .block, .is_strict = false, .symbol_count = 1 },
        .{ .parent = @fromBackingInt(@intCast(2)), .kind = .block, .is_strict = false, .symbol_count = 1 },
    };
    const names = [_][]const u8{ "gpvar", "alpha", "beta", "deepv" };
    const decl_scopes = [_]u32{ 1, 2, 3, 4 };
    var symbols: [4]Symbol = undefined;
    for (&symbols, 0..) |*s, idx| {
        s.* = .{
            .name = .{ .start = 0, .end = 0 },
            .scope_id = @fromBackingInt(@intCast(decl_scopes[idx])),
            .origin_scope = @fromBackingInt(@intCast(decl_scopes[idx])),
            .kind = .variable_var,
            .decl_flags = SymbolKind.variable_var.declFlags(),
            .declaration_span = Span{ .start = 0, .end = 0 },
            .reference_count = 1,
            .synthetic_name = names[idx],
        };
    }

    var references: [4]Reference = undefined;
    for (&references, 0..) |*reference, idx| reference.* = .{
        .node_index = .none,
        .scope_id = @fromBackingInt(@intCast(decl_scopes[idx])),
        .symbol_id = @fromBackingInt(@intCast(idx)),
        .flags = .{ .read = true },
    };

    var maps: [5]std.StringHashMapUnmanaged(usize) = undefined;
    for (&maps) |*m| m.* = .empty;
    defer for (&maps) |*m| m.deinit(allocator);
    try maps[1].put(allocator, "gpvar", 0);
    try maps[2].put(allocator, "alpha", 1);
    try maps[3].put(allocator, "beta", 2);
    try maps[4].put(allocator, "deepv", 3);

    var result = try mangle(allocator, .{
        .scopes = &scopes,
        .symbols = &symbols,
        .scope_maps = &maps,
        .references = &references,
        .source = "",
    });
    defer result.deinit();

    const gp = result.renames.get(0) orelse return error.NoGp;
    const alpha = result.renames.get(1) orelse return error.NoAlpha;
    const beta = result.renames.get(2) orelse return error.NoBeta;
    const deepv = result.renames.get(3) orelse return error.NoDeep;

    // cousin (alpha@2, beta@3): 아무 함수도 붙잡지 않으므로 이름을 함께 쓴다.
    try std.testing.expectEqualStrings(alpha, beta);
    // grandchild(deepv@4) ≠ grandparent(gp@1): 블록 안의 `var` 는 함수의 것이다.
    try std.testing.expect(!std.mem.eql(u8, deepv, gp));
    // grandchild ≠ 자기 부모(alpha@2).
    try std.testing.expect(!std.mem.eql(u8, deepv, alpha));
    // 부모(gp) ≠ 자식(alpha).
    try std.testing.expect(!std.mem.eql(u8, gp, alpha));
}
