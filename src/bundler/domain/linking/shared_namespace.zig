//! Shared namespace object generation for linker metadata.
//!
//! Namespace import/re-export metadata needs both member-access rewrites and,
//! when the namespace is used as a value, an object preamble. This module owns
//! those caches and preamble declarations while `linker.zig` keeps export
//! resolution and symbol population.

const std = @import("std");
const linker_mod = @import("linker.zig");
const Linker = linker_mod.Linker;
const LinkingMetadata = linker_mod.LinkingMetadata;
const ModuleIndex = @import("../types.zig").ModuleIndex;
const CompiledModule = @import("../cache/compiled_module.zig").CompiledModule;
const Module = @import("../graph/module.zig").Module;
const WrapperNameError = @import("../graph/module.zig").WrapperNameError;
const rt = @import("../emission/runtime/runtime_helpers.zig");
const profile = @import("../../../profile.zig");

const NamespaceMember = Linker.NamespaceMember;
const SharedNsInline = Linker.SharedNsInline;
const max_chain_depth = 100;

/// Advisory spelling membership for allocation-only tests. It grants no binding
/// identity; production identity consumers require sharedNamespaceOutputRef.
pub fn isSharedNamespaceVar(self: *const Linker, module_index: u32, local_name: []const u8) bool {
    const shared = self.ns_shared_inline_cache.get(module_index) orelse return false;
    return std.mem.eql(u8, shared.var_name, local_name);
}

/// The producer's exact output carrier, never selected by a spelling.
pub fn sharedNamespaceOutputRef(self: *const Linker, target: ModuleIndex) ?@import("../emission/codegen_output_domain.zig").Ref {
    @constCast(self).ns_cache_mutex.lock();
    defer @constCast(self).ns_cache_mutex.unlock();
    return sharedNamespaceOutputRefLocked(self, target);
}

fn sharedNamespaceOutputRefLocked(self: *const Linker, target: ModuleIndex) ?@import("../emission/codegen_output_domain.zig").Ref {
    const cached = self.ns_shared_inline_cache.get(target.toU32()) orelse return null;
    const reference = cached.output_ref orelse return null;
    if (reference.module != target or !self.codegen_output_registry.validates(reference)) return null;
    const chosen = self.codegen_output_registry.emittedName(reference) orelse return null;
    if (chosen.ptr != cached.var_name.ptr or chosen.len != cached.var_name.len) return null;
    return reference;
}

pub fn sharedNamespaceOutputSymbol(self: *const Linker, reference: @import("../emission/codegen_output_domain.zig").Ref) ?@import("../emission/codegen_output_domain.zig").Symbol {
    @constCast(self).ns_cache_mutex.lock();
    defer @constCast(self).ns_cache_mutex.unlock();
    const actual = sharedNamespaceOutputRefLocked(self, reference.module) orelse return null;
    if (!std.meta.eql(actual, reference)) return null;
    return self.codegen_output_registry.symbolFor(reference);
}

pub fn sharedNamespaceInitialName(self: *const Linker, reference: @import("../emission/codegen_output_domain.zig").Ref) ?[]const u8 {
    @constCast(self).ns_cache_mutex.lock();
    defer @constCast(self).ns_cache_mutex.unlock();
    const actual = sharedNamespaceOutputRefLocked(self, reference.module) orelse return null;
    if (!std.meta.eql(actual, reference)) return null;
    return self.codegen_output_registry.emittedName(reference);
}

/// Compare public syntax only after independently selecting its known ref.
pub fn isSharedNamespaceAssignment(self: *const Linker, module_index: u32, public_name: []const u8, alias: []const u8) bool {
    @constCast(self).ns_cache_mutex.lock();
    defer @constCast(self).ns_cache_mutex.unlock();
    _ = sharedNamespaceOutputRefLocked(self, @fromBackingInt(@intCast(module_index))) orelse return false;
    const cached = self.ns_shared_inline_cache.get(module_index) orelse return false;
    const selected = self.getCrossChunkGlobalName(module_index, cached.var_name) orelse return false;
    return std.mem.eql(u8, public_name, cached.var_name) and std.mem.eql(u8, alias, selected);
}

pub fn reserveSharedNamespaceVarNames(self: *const Linker, allocator: std.mem.Allocator, used: *std.StringHashMapUnmanaged(void)) std.mem.Allocator.Error!void {
    @constCast(self).ns_cache_mutex.lock();
    defer @constCast(self).ns_cache_mutex.unlock();
    var names = self.ns_shared_var_names.keyIterator();
    while (names.next()) |name| try used.put(allocator, name.*, {});
}

/// Final namespace aliases own their bytes and are indexed only by known ref.
pub fn assignSharedNamespaceGlobalName(self: *const Linker, reference: @import("../emission/codegen_output_domain.zig").Ref, global_name: []const u8) std.mem.Allocator.Error!bool {
    const mutable_self = @constCast(self);
    mutable_self.ns_cache_mutex.lock();
    defer mutable_self.ns_cache_mutex.unlock();
    const actual = sharedNamespaceOutputRefLocked(self, reference.module) orelse return false;
    if (!std.meta.eql(actual, reference) or !try validOutputBindingName(self.allocator, global_name)) return false;
    const initial = self.codegen_output_registry.emittedName(reference).?;
    const prior = self.ns_shared_global_names.get(reference);
    if (self.ns_shared_var_names.contains(global_name) and !std.mem.eql(u8, initial, global_name) and
        (prior == null or !std.mem.eql(u8, prior.?, global_name))) return false;
    const owned = try self.allocator.dupe(u8, global_name);
    errdefer self.allocator.free(owned);
    try mutable_self.ns_shared_global_names.ensureUnusedCapacity(self.allocator, 1);
    try mutable_self.ns_shared_var_names.ensureUnusedCapacity(self.allocator, 1);
    if (mutable_self.ns_shared_global_names.get(reference)) |old| {
        if (!std.mem.eql(u8, initial, old)) _ = mutable_self.ns_shared_var_names.remove(old);
        self.allocator.free(old);
    }
    mutable_self.ns_shared_global_names.putAssumeCapacity(reference, owned);
    mutable_self.ns_shared_var_names.putAssumeCapacity(owned, {});
    return true;
}

pub fn getSharedNamespaceGlobalName(self: *const Linker, reference: @import("../emission/codegen_output_domain.zig").Ref) ?[]const u8 {
    @constCast(self).ns_cache_mutex.lock();
    defer @constCast(self).ns_cache_mutex.unlock();
    const actual = sharedNamespaceOutputRefLocked(self, reference.module) orelse return null;
    if (!std.meta.eql(actual, reference)) return null;
    return self.ns_shared_global_names.get(reference);
}

pub fn sharedNamespaceEmittedName(self: *const Linker, reference: @import("../emission/codegen_output_domain.zig").Ref) ?[]const u8 {
    @constCast(self).ns_cache_mutex.lock();
    defer @constCast(self).ns_cache_mutex.unlock();
    return sharedNamespaceEmittedNameLocked(self, reference);
}

fn sharedNamespaceEmittedNameLocked(self: *const Linker, reference: @import("../emission/codegen_output_domain.zig").Ref) ?[]const u8 {
    const actual = sharedNamespaceOutputRefLocked(self, reference.module) orelse return null;
    if (!std.meta.eql(actual, reference)) return null;
    return self.ns_shared_global_names.get(reference) orelse self.codegen_output_registry.emittedName(reference);
}

/// ESM namespace import를 위한 namespace 객체 preamble 생성.
/// namespace import/re-export에 대해 ns_member_rewrites + ns_inline_objects를 등록.
/// buildMetadataForAst 내 3곳에서 동일 패턴을 공유. 캐시는 linker 전역
/// (`self.ns_export_cache` / `self.ns_inline_cache`) — 같은 target 을 여러
/// importer 가 namespace import 할 때 collectNamespaceMembers DFS 를 단 한 번만 수행.
///
/// `force_inline`: caller 가 isNamespaceUsedAsValue / exported_locals 등으로 결정한
/// 강제 inline 신호. shadow 충돌은 함수 안에서 자체 감지하여 ns_inline_list 를 활성화.
/// `force_target_init`: caller preamble 이 target namespace 모듈 init 을 보장하지 못하는
/// named-import-of-namespace-export 경로에서 member rewrite 값에 target init 을 붙인다.
///
/// (#4564) namespace 멤버 `ns.<exported>` 가 cross-chunk 로 노출될 때 소비자 본문/getter/inline 이
/// 참조해야 하는 **전역 공개명**을 해석한다. re-export 배럴(`source_mod`)은 멤버를 재-export만 하므로
/// 전역명은 배럴이 아니라 **정의 모듈(canonical)** 키로 등록·소비된다. 그래서:
///   1. `source_mod` 가 직접 정의·cross-chunk 면 그 키로 조회(direct namespace).
///   2. miss 면 `resolveExportChain` 으로 canonical(정의 모듈)을 해석해 **그 키**로 조회.
/// 게이트는 **각 키의 정의 모듈** 기준 `isCrossChunkConsumer` 다 — 배럴이 소비자와 같은 청크여도
/// 정의 모듈이 다른 청크로 split 되면 전역명이 필요하기 때문(code-review; import rename 경로
/// metadata.zig 와 canonical 기준으로 일치). synthetic_named_exports 는 canonical 이 컨테이너
/// export 를 가리키고 실제 멤버는 `synthetic_member` 라 `<global>.<member>` 로 접근(축약 금지).
/// 반환 null = cross-chunk 전역명 없음(caller 가 `exp.local` fallback). synthetic 표현식은
/// `owned_values` 로 소유권 이전(caller 가 metadata deinit 에서 해제).
///
/// ⚠️ named-import rename 경로 `metadata.zig` 의 `effective_target`(+`synth_member`)이 **같은
/// canonical→cross-chunk-global 매핑**을 한다(이미 resolved 된 `rb.canonical` 로 시작하는 점만 다름).
/// 게이트/전역명 키/synthetic 형식을 바꾸면 **양쪽 같이** 고쳐야 namespace-멤버와 named-import 가
/// 어긋나지 않는다(#4101/#4492/#4502 계열 드리프트). 통합 헬퍼화는 후속.
fn sortNamespaceExports(allocator: std.mem.Allocator, exports: []NamespaceMember) std.mem.Allocator.Error!CachedNamespace.Order {
    // For raw ASCII identifiers, byte order already is ModuleNamespaceCreate's UTF-16 order.
    // A quoted key can contain escapes, so even an ASCII spelling needs the decoder below.
    var plain = true;
    raw: {
        for (exports) |pair| {
            if (pair.exported.len != 0 and (pair.exported[0] == '"' or pair.exported[0] == '\'')) break :raw;
            for (pair.exported) |c| if (c >= 128) break :raw;
            if (pair.ns_target_mod != null or pair.cjs_interop != null) plain = false;
        }
        // collectNamespaceMembers admits each spelling once.
        std.mem.sortUnstable(NamespaceMember, exports, {}, struct {
            fn lessThan(_: void, a: NamespaceMember, b: NamespaceMember) bool {
                return std.mem.lessThan(u8, a.exported, b.exported);
            }
        }.lessThan);
        if (plain) return .plain;
        // Record positions *after* sorting. Namespace and CommonJS members have
        // their own inclusion rules and must still be visited on a sparse read.
        var special: CachedNamespace.Special = .{};
        for (exports, 0..) |*pair, i| {
            if (pair.ns_target_mod == null and pair.cjs_interop == null) continue;
            if (special.len == special.positions.len or i > std.math.maxInt(u16)) return .mixed;
            special.positions[special.len] = @intCast(i);
            special.len += 1;
        }
        return .{ .sparse = special };
    }
    const Entry = struct { pair: NamespaceMember, key: []u16 };
    const entries = try allocator.alloc(Entry, exports.len);
    defer allocator.free(entries);
    var initialized: usize = 0;
    defer for (entries[0..initialized]) |entry| allocator.free(entry.key);
    for (exports, entries) |pair, *entry| {
        const decoded = @import("../symbol/public_export_key.zig").fromSyntax(allocator, pair.exported) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPublicExportName => unreachable, // validated export syntax
        };
        defer decoded.deinit(allocator);
        const key = std.unicode.utf8ToUtf16LeAlloc(allocator, decoded.text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => unreachable,
        };
        entry.* = .{ .pair = pair, .key = key };
        initialized += 1;
    }
    std.mem.sort(Entry, entries, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return std.mem.lessThan(u16, a.key, b.key);
        }
    }.lessThan);
    for (exports, entries) |*pair, entry| pair.* = entry.pair;
    return .decoded;
}

fn selectedNamespaceGetter(self: *const Linker, importer: u32, source: u32, exp: NamespaceMember) std.mem.Allocator.Error!?[]const u8 {
    if (exp.owned or exp.cjs_interop != null or exp.ns_target_mod != null) return null;
    if (!self.graph.preserve_modules and self.format == .esm) return null;
    const canonical = self.resolveExportChain(@fromBackingInt(source), exp.exported, 0) orelse return null;
    if (!self.graph.preserve_modules) {
        if (canonical.synthetic_member != null) return null;
        return self.splitLexicalRead(importer, canonical.module_index.toU32(), canonical.export_name);
    }
    const provider_symbol = if (self.ordinaryCanonicalImportTarget(canonical)) |actual| actual.provider_symbol else blk: {
        const provider = self.graph.getModule(canonical.module_index) orelse return null;
        const binding = provider.findExportBinding(canonical.export_name) orelse return null;
        if (!binding.hasSyntheticDefault(provider.semanticSymbols()) or !std.mem.eql(u8, binding.exported_name, "default")) return null;
        const witness = @import("../chunk/cross_chunk_export.zig").Provider.captureLocal(self, provider, binding) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        witness.validate(self) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (witness.role != .semantic) return null;
        break :blk binding.symbol;
    };
    if (!provider_symbol.isValid() or provider_symbol.semanticIndex() == null or
        provider_symbol.moduleIndex() != canonical.module_index or
        !self.isCrossChunkConsumer(importer, canonical.module_index.toU32())) return null;
    const target = self.getConsumerImportTarget(canonical.module_index.toU32(), canonical.export_name) orelse return null;
    switch (target.role) {
        .binding => if (!try @import("identifier_name.zig").isBindingName(self.allocator, target.text, Linker.isReservedName)) return null,
        .namespace_member_expression => if (target.text.len == 0 or !std.unicode.utf8ValidateSlice(target.text)) return null,
    }
    // Borrowed only until the caller immediately copies it into its owned getter literal.
    return target.text;
}

fn crossChunkNsMemberName(
    self: *const Linker,
    consumer_mod: u32,
    source_mod: u32,
    exported: []const u8,
    owned_values: *std.ArrayListUnmanaged([]const u8),
) std.mem.Allocator.Error!?[]const u8 {
    // 청크 컨텍스트 없음(단일 번들 / preserve_modules) → cross-chunk 전역명 자체가 없다. 아래
    // resolveExportChain(대형 배럴서 export 당 chain walk)를 통째로 skip (code-review: non-splitting perf).
    if (self.module_to_chunk == null) return null;
    // 1. source 가 직접 이 export 를 정의·cross-chunk 로 노출 (direct namespace target).
    if (self.isCrossChunkConsumer(consumer_mod, source_mod)) {
        if (self.getCrossChunkGlobalName(source_mod, exported)) |g| return g;
    }
    // 2. canonical(정의 모듈) 해석 후 그 키로 — 배럴 재-export / renamed re-export(`as`) 커버.
    const canon = self.resolveExportChain(@fromBackingInt(@intCast(source_mod)), exported, 0) orelse return null;
    const canon_mod = @backingInt(canon.module_index);
    if (!self.isCrossChunkConsumer(consumer_mod, canon_mod)) return null;
    const g = self.getCrossChunkGlobalName(canon_mod, canon.export_name) orelse return null;
    if (canon.synthetic_member) |member| {
        const expr = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ g, member });
        errdefer self.allocator.free(expr);
        try owned_values.append(self.allocator, expr);
        return expr;
    }
    return g;
}

/// The default export of a CommonJS module is no variable. A namespace reads it from the module.
fn cjsDefaultMember(self: *const Linker, target: u32, exp: NamespaceMember, owned_values: *std.ArrayListUnmanaged([]const u8)) WrapperNameError!?[]const u8 {
    const ref = exp.cjs_interop orelse return null;
    if (!std.mem.eql(u8, ref.export_name, "default")) return null;
    const module = self.getModule(ref.module_index.toU32()) orelse return null;
    const require_name = try module.allocRequireName(self.allocator, &self.rename_table);
    defer self.allocator.free(require_name);
    const expr = if (module.can_skip_cjs_default_interop)
        try std.fmt.allocPrint(self.allocator, "{s}()", .{require_name})
    else
        try std.fmt.allocPrint(self.allocator, "{s}({s}(){s}).default", .{
            (try self.currentEsmInteropRuntimeNames()).get(.to_esm),
            require_name,
            if (self.interopBehindExport(self.getModule(target).?, exp.exported, module) == .node) ", 1" else "",
        });
    errdefer self.allocator.free(expr);
    try owned_values.append(self.allocator, expr);
    return expr;
}

/// Immutable after publication. Copy the header under the cache lock. The entries themselves
/// survive map growth and are released together with the canonical names that they borrow.
pub const CachedNamespace = struct {
    const Special = struct {
        const capacity = 8;
        positions: [capacity]u16 = undefined,
        len: u8 = 0,
    };
    const Order = union(enum) { decoded, mixed, plain, sparse: Special };
    entries: []const NamespaceMember,
    order: Order = .decoded,
    ambiguity_possible: bool = false,

    fn find(self: CachedNamespace, name: []const u8) ?usize {
        if (self.order == .decoded) {
            for (self.entries, 0..) |exp, i| if (std.mem.eql(u8, exp.exported, name)) return i;
            return null;
        }
        var lo: usize = 0;
        var hi = self.entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, self.entries[mid].exported, name)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return mid,
            }
        }
        return null;
    }

    /// The same entries as the linear filter, in export order, including a repeated root only
    /// once. Keep every nested and CommonJS export for its own checks below.
    fn directPositions(self: CachedNamespace, roots: []const []const u8, buffer: []usize) ?[]const usize {
        var len: usize = 0;
        switch (self.order) {
            .decoded, .mixed => return null,
            .plain => {},
            .sparse => |special| {
                if (special.len > buffer.len) return null;
                len = special.len;
                for (special.positions[0..len], buffer[0..len]) |index, *slot| slot.* = index;
            },
        }
        if (roots.len > buffer.len - len) return null;
        for (roots) |name| {
            const index = self.find(name) orelse continue;
            var i = len;
            while (i != 0 and buffer[i - 1] > index) i -= 1;
            if (i != 0 and buffer[i - 1] == index) continue;
            std.mem.copyBackwards(usize, buffer[i + 1 .. len + 1], buffer[i..len]);
            buffer[i] = index;
            len += 1;
        }
        return buffer[0..len];
    }
};

fn cachedNamespace(linker: *Linker, target: u32) ?CachedNamespace {
    linker.ns_cache_mutex.lock();
    defer linker.ns_cache_mutex.unlock();
    return linker.ns_export_cache.get(target);
}

/// The members of the namespace of `target`, in the order of their names.
fn namespaceExports(self: *const Linker, target: u32) WrapperNameError!CachedNamespace {
    const linker = @constCast(self);
    if (cachedNamespace(linker, target)) |cached| return cached;

    // The walk follows export-star edges directly, never via this cache.
    // Nested namespace lookups start only after this function has returned.
    const loader = &linker.ns_export_loaders[target % linker.ns_export_loaders.len];
    if (self.module_io) |io| loader.lockUncancelable(io);
    defer if (self.module_io) |io| loader.unlock(io);
    if (self.module_io != null) {
        if (cachedNamespace(linker, target)) |cached| return cached;
    }

    var exports: std.ArrayList(NamespaceMember) = .empty;
    defer {
        for (exports.items) |exp| if (exp.owned) self.allocator.free(exp.local);
        exports.deinit(self.allocator);
    }
    try self.collectNamespaceMembers(&exports, @fromBackingInt(target));
    // Getter order is observable through Object.keys(ns) (ModuleNamespaceCreate).
    const order = try sortNamespaceExports(self.allocator, exports.items);
    const ambiguous = self.starReExportCount(@fromBackingInt(target)) >= 2;

    linker.ns_cache_mutex.lock();
    defer linker.ns_cache_mutex.unlock();
    // Callers without a worker I/O context can also share the linker.
    if (self.module_io == null) {
        if (self.ns_export_cache.get(target)) |raced| return raced;
    }
    try linker.ns_export_cache.ensureUnusedCapacity(self.allocator, 1);
    const cached: CachedNamespace = .{
        .entries = try exports.toOwnedSlice(self.allocator),
        .order = order,
        .ambiguity_possible = ambiguous,
    };
    linker.ns_export_cache.putAssumeCapacityNoClobber(target, cached);
    return cached;
}

/// A read of the importer: the member `exp` of the file `source`, under the name `key`.
const MemberRead = struct { key: []const u8, source: u32, exp: NamespaceMember };

/// The members of inner namespaces (namespace_path.zig) that the importer reads. A read that has no
/// variable of its own needs the object, whose name goes to `objects`.
fn innerReads(
    self: *const Linker,
    target: u32,
    used: []const []const u8,
    hidden: ?*const std.StringHashMapUnmanaged(void),
    objects: *std.ArrayListUnmanaged([]const u8),
) WrapperNameError!std.ArrayListUnmanaged(MemberRead) {
    const paths = @import("../symbol/namespace_path.zig");
    var reads: std.ArrayListUnmanaged(MemberRead) = .empty;
    errdefer reads.deinit(self.allocator);
    next: for (used) |name| {
        const path = paths.split(name) orelse continue;
        if (hidden == null or !hidden.?.contains(path.member)) if (self.exportedNamespace(@fromBackingInt(target), path.object)) |object| {
            if (self.readableMember(@fromBackingInt(target), name)) {
                const nested = try namespaceExports(self, object.toU32());
                if (nested.find(path.member)) |index| {
                    try reads.append(self.allocator, .{ .key = name, .source = object.toU32(), .exp = nested.entries[index] });
                    continue :next;
                }
            }
        };
        try objects.append(self.allocator, paths.first(name));
    }
    return reads;
}

/// The complete set is needed only to look for unknown CommonJS names or
/// to allocate a namespace variable without colliding with any export.
const ExportNames = struct {
    exports: []const NamespaceMember,
    names: std.StringHashMapUnmanaged(void) = .empty,

    fn get(self: *ExportNames, allocator: std.mem.Allocator) std.mem.Allocator.Error!*std.StringHashMapUnmanaged(void) {
        if (self.names.count() == 0) {
            try self.names.ensureTotalCapacity(allocator, @intCast(self.exports.len));
            for (self.exports) |exp| self.names.putAssumeCapacity(exp.exported, {});
        }
        return &self.names;
    }
};

pub fn registerNamespaceRewrites(
    self: *const Linker,
    ns_rewrite_list: *std.ArrayList(LinkingMetadata.NsMemberRewrites.Entry),
    ns_inline_list: *std.ArrayList(LinkingMetadata.NsInlineObjects.Entry),
    owned_rewrite_values: *std.ArrayListUnmanaged([]const u8),
    /// 같은 importer 안에서 여러 namespace import 가 같은 target source 의 inline ns_var
    /// 를 공유하도록 caller 가 owned. `cjs_var_cache` 와 같은 패턴 (`metadata.zig`).
    ns_target_to_var: *std.AutoHashMapUnmanaged(u32, []const u8),
    /// PR #3742 (C7 F3 follow-up): nested bindings set 도 caller-owned cache.
    /// 같은 importer 안 N 개 ns import 가 동일한 set 재build 회피 (per-importer 1회).
    /// null 으로 시작, 첫 호출에서 lazy build. caller 가 `defer if (cache) |*c| c.deinit()`.
    /// per-thread — emit thread 마다 별도 buildMetadataForAst → 별도 cache (caller stack frame).
    nested_bindings_cache: *?std.StringHashMapUnmanaged(void),
    holder_reservations: *@import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations,
    force_inline: bool,
    force_target_init: bool,
    /// The members that the importer reads by name, when it is known that it reads nothing else.
    used_properties: ?[]const []const u8,
    importer_mod_idx: u32,
    symbol_id: u32,
    target_mod_idx: u32,
    binding: @import("../symbol/binding_scanner.zig").ImportBinding,
) WrapperNameError!?[]const u8 {
    var scope = profile.begin(.metadata_register_ns_rewrites);
    defer scope.end();

    const namespace = try namespaceExports(self, target_mod_idx);
    const cached_exports = namespace.entries;

    var seen_exports: ExportNames = .{ .exports = cached_exports };
    defer seen_exports.names.deinit(self.allocator);

    // importer 의 nested binding 과 충돌하는 export 는 inline 시 self-shadow 무한
    // 재귀 위험 → 매핑 등록을 건너뛰고 has_shadow 로 추적.
    // (예: `const setSelectedLog = (i) => LogBoxData.setSelectedLog(i);` 가
    //  `const setSelectedLog = (i) => setSelectedLog(i);` 로 inline 되는 케이스)
    //
    // 또한 ns_target_mod 가 있는 export (re_export_namespace 등) 는 target_mod 별
    // hoisted ns_var 를 만들고 inner_map 매핑은 그 변수명으로 둔다 — emitStaticMember
    // 가 access site 마다 객체 literal 을 inline emit 하는 회귀 방지 (#1928).
    var inner_map: std.StringHashMapUnmanaged([]const u8) = .empty;
    var inner_map_transferred = false;
    errdefer if (!inner_map_transferred) inner_map.deinit(self.allocator);
    var has_shadow = false;
    // A name of a CommonJS file behind `export *` is only in the object.
    const any_name: []const []const u8 = &.{""};
    const open = self.commonjs_names.contains(@fromBackingInt(@intCast(target_mod_idx))) and for (used_properties orelse any_name) |name| {
        const known = if (namespace.order == .decoded) (try seen_exports.get(self.allocator)).contains(name) else namespace.find(name) != null;
        if (!known) break true;
    } else false;
    if (open) has_shadow = true;
    // target_init 은 target_mod_idx 에만 의존하므로 export 마다 재계산할 필요가 없다.
    // dev lazy runtime 에서는 access site 가 package entry 도 깨워야 하므로 target init 을
    // 포함한다. release 는 module preamble 이 target init 을 이미 보장하므로 source init 만
    // rewrite value 에 붙인다.
    const target_init: ?[]const u8 = if (self.dev_mode or force_target_init)
        try allocEsmInitExprForModuleIndex(self, target_mod_idx)
    else
        null;
    defer if (target_init) |expr| self.allocator.free(expr);
    // barrel re-export (`export { a, b, c } from './x'`) 에서 같은 source_mod_idx 가
    // export 마다 반복 → 매번 `allocEsmInitExprForModuleIndex` 가 동일한 init 식을 새로
    // alloc. 호출자가 owned 한 캐시로 1회 alloc + 재사용. null 결과 (source.wrap_kind
    // != .esm) 도 캐시해 이중 lookup 회피. 같은 패턴: `cjs_var_cache` (metadata.zig).
    var source_init_cache: std.AutoHashMapUnmanaged(u32, ?[]const u8) = .empty;
    defer {
        var it = source_init_cache.valueIterator();
        while (it.next()) |value_ptr| {
            if (value_ptr.*) |expr| self.allocator.free(expr);
        }
        source_init_cache.deinit(self.allocator);
    }
    // RFC PR-2 (#3399): mangle-safe 경로면 shadow-skip 을 끄고 멤버를 inner_map
    // 에 등록 → `emitStaticMember` 가 `X.member`→exp.local 직접 재작성 →
    // ns-object 불요 (effect −20.6%). 안전성 근거·스코핑은
    // `Linker.nsMemberRewriteSafe` docstring. `ZNTC_NO_NS_REWRITE` 는 회귀 시
    // 강제 비활성(kill-switch) — 안전 경로에서도 끌 수만 있고 켤 수는 없다.
    const ns_rewrite = !self.graph.runtime.flags.ns_rewrite_disabled and self.nsMemberRewriteSafe();

    // A name inside of a function that would hide a member has another name by now
    // (`resolveNestedShadowConflicts`), but not where `eval` or `with` can see the names. There the
    // member is read from the object. The caller keeps the names for the other namespaces of the file.
    if (!ns_rewrite and nested_bindings_cache.* == null) {
        if (self.getModule(importer_mod_idx)) |importer_mod| {
            if (importer_mod.semantic) |sem| if (sem.scopes.len > 0 and sem.scopes[0].blocksMangling()) {
                var nb: std.StringHashMapUnmanaged(void) = .empty;
                errdefer nb.deinit(self.allocator);
                // F2: capacity hint — non-module-scope 의 entry 합 추정.
                var est: usize = 0;
                for (sem.scope_maps, 0..) |scope_map, scope_idx| {
                    if (scope_idx == 0) continue;
                    est += scope_map.count();
                }
                try nb.ensureTotalCapacity(self.allocator, @intCast(est));
                for (sem.scope_maps, 0..) |scope_map, scope_idx| {
                    if (scope_idx == 0) continue;
                    var it = scope_map.iterator();
                    while (it.next()) |entry| {
                        try nb.put(self.allocator, entry.key_ptr.*, {});
                    }
                }
                nested_bindings_cache.* = nb;
            };
        }
    }

    // What the members of a namespace that is an exports object are read from, where no variable has them.
    const exports_object: ?[]const u8 = if (self.exportsAreNamespace(target_mod_idx))
        try ownExportsNamespace(self, target_mod_idx, owned_rewrite_values)
    else
        null;
    // 다른 청크에 있는 객체를 통째로 쓰면 멤버도 그 객체에서 읽는다. 이름은 따로 가져오지 않는다 (`linkReadMembers`).
    const from_object = exports_object == null and used_properties == null and self.readsObjectOfOtherChunk(importer_mod_idx, target_mod_idx);
    if (from_object) has_shadow = true;

    // (#3982) 2+ `export *` 소스가 있는 barrel 만 ambiguity 검사(흔한 0~1 star 는 비용 0).
    const ambiguity_possible = namespace.ambiguity_possible;

    var needed: std.ArrayListUnmanaged([]const u8) = .empty;
    defer needed.deinit(self.allocator);
    var inner_reads: std.ArrayListUnmanaged(MemberRead) = .empty;
    defer inner_reads.deinit(self.allocator);
    if (!from_object) if (used_properties) |used| {
        inner_reads = try innerReads(self, target_mod_idx, used, if (ns_rewrite) null else if (nested_bindings_cache.*) |*names| names else null, &needed);
    };

    // A small, closed set of reads should not pay for resolving every
    // re-export in a large package. Keep the roots of *all* scanner reads,
    // even in dropped statements, so nested paths retain their fallback.
    // Unknown reads and calls which expose the receiver have no usedNames.
    var roots: [16][]const u8 = undefined;
    const direct: ?[]const []const u8 = select: {
        if (!ns_rewrite or self.format != .esm or force_inline or open or exports_object != null) break :select null;
        if (used_properties == null or used_properties.?.len == 0 or cached_exports.len <= roots.len) break :select null;
        const names = binding.usedNames() orelse break :select null;
        if (names.len > roots.len) break :select null;
        for (names, 0..) |name, i| roots[i] = @import("../symbol/namespace_path.zig").first(name);
        break :select roots[0..names.len];
    };
    var positions: [roots.len + CachedNamespace.Special.capacity]usize = undefined;
    const direct_indices = if (direct) |names| namespace.directPositions(names, &positions) else null;
    const outer_count = if (direct_indices) |indices| indices.len else cached_exports.len;
    const count = if (direct) |names| names.len else cached_exports.len;
    if (!from_object) try inner_map.ensureTotalCapacity(self.allocator, @intCast(count + inner_reads.items.len));
    if (!from_object) for (0..outer_count + inner_reads.items.len) |position| {
        const read: MemberRead = if (position < outer_count) blk: {
            const pair = cached_exports[if (direct_indices) |indices| indices[position] else position];
            break :blk .{ .key = pair.exported, .source = target_mod_idx, .exp = pair };
        } else inner_reads.items[position - outer_count];
        const exp = read.exp;
        // Nested and interop exports have their own object and identity rules below.
        if (direct) |names| if (direct_indices == null and position < outer_count and exp.ns_target_mod == null and exp.cjs_interop == null) {
            for (names) |name| {
                if (std.mem.eql(u8, name, read.key)) break;
            } else continue;
        };
        const is_shadow = blk: {
            if (binding.needsReceiver(read.key)) break :blk true;
            if (ns_rewrite) break :blk false;
            const nb = nested_bindings_cache.* orelse break :blk false;
            break :blk nb.contains(exp.exported);
        };
        if (is_shadow) {
            has_shadow = true;
            if (exports_object) |object| try mapToExportsMember(self, &inner_map, exp.exported, object, exp.exported, owned_rewrite_values);
            continue;
        }
        // (#3982) 같은 이름이 2+ distinct star 소스에서 도달하면 ESM spec 상 ambiguous —
        // namespace 멤버는 undefined. `void 0` 으로 매핑하면 emitStaticMember 가 access
        // 를 `void 0` 으로 재작성(materialize 안 된 inline ns 의 dangling 참조 방지).
        if (ambiguity_possible and read.source == target_mod_idx and self.isAmbiguousStarExport(@fromBackingInt(@intCast(target_mod_idx)), exp.exported)) {
            try inner_map.put(self.allocator, read.key, "void 0");
            continue;
        }
        if (!self.dev_mode and exports_object == null) if (exp.cjs_interop) |ref| if (std.mem.eql(u8, ref.export_name, @import("linker.zig").CJS_NS_EXPORT_NAME)) {
            if (used_properties) |used| {
                for (used) |name| {
                    if (std.mem.eql(u8, name, exp.exported)) break;
                } else continue;
            }
            // Each `__toESM` makes a new object, so the reads of a file share one.
            const provider = ref.module_index.toU32();
            const variable = try crossChunkNsMemberName(self, importer_mod_idx, target_mod_idx, exp.exported, owned_rewrite_values) orelse
                ns_target_to_var.get(provider) orelse declared: {
                const fresh = try holder_reservations.allocate(self.allocator, self.getModule(importer_mod_idx).?.path, self.getModule(provider).?.path);
                errdefer self.allocator.free(fresh);
                const value = try self.allocator.dupe(u8, exp.local);
                errdefer self.allocator.free(value);
                try ns_inline_list.ensureUnusedCapacity(self.allocator, 1);
                try ns_target_to_var.put(self.allocator, provider, fresh);
                ns_inline_list.appendAssumeCapacity(.{ .symbol_id = null, .object_literal = value, .var_name = fresh });
                break :declared fresh;
            };
            try inner_map.put(self.allocator, exp.exported, variable);
            continue;
        };
        if (exp.ns_target_mod) |target| {
            // Nobody reads it here, and an object for it would only be dead code.
            if (used_properties) |used| {
                for (used) |name| {
                    if (std.mem.eql(u8, name, read.key)) break;
                } else for (needed.items) |name| {
                    if (std.mem.eql(u8, name, read.key)) break;
                } else continue;
            }
            // (#3975) target 이 CJS 면 정적 ns-object(buildInlineObjectStr=빈 {})로는
            // 동적 멤버를 못 담는다. 멤버를 `__toESM(require_cjs())` 표현식으로 재작성 →
            // `ns.inner` → `__toESM(require_cjs())`, 접근 시점 평가(CJS wrapper 정의 후)라
            // ordering 안전(var cjs_ns={} 빈객체 + shared-preamble ordering 버그 회피).
            // require_cjs 는 dev/production 양쪽에서 정의됨. production 의 inner 는
            // metadata.zig namespaceHasCjsStar 분기가 먼저 처리하므로 이 경로는 주로 dev.
            if (self.getModule(target)) |tm| {
                if (tm.wrap_kind == .cjs) {
                    const req = try tm.allocRequireName(self.allocator, &self.rename_table);
                    defer self.allocator.free(req);
                    const toesm = (try self.currentEsmInteropRuntimeNames()).get(.to_esm);
                    const expr = try std.fmt.allocPrint(self.allocator, "{s}({s}())", .{ toesm, req });
                    errdefer self.allocator.free(expr);
                    try owned_rewrite_values.append(self.allocator, expr);
                    try inner_map.put(self.allocator, read.key, expr);
                    continue;
                }
            }
            const ns_var = if (self.exportsAreNamespace(target) and self.readsNamespaceObject(importer_mod_idx, target))
                try ownExportsNamespace(self, target, owned_rewrite_values)
            else if (ns_target_to_var.get(target)) |cached|
                cached
            else blk: {
                if (self.readsNamespaceObject(importer_mod_idx, target)) {
                    const ns_var_name = try appendSharedNsInlineEntry(self, ns_inline_list, null, target, &seen_exports, holder_reservations);
                    try ns_target_to_var.put(self.allocator, target, ns_var_name);
                    break :blk ns_var_name;
                }
                // The importer uses the outer namespace as a whole, so it has that object to read from.
                if (self.ns_preamble_chunked and !self.dev_mode) {
                    has_shadow = true;
                    if (exports_object) |object| try mapToExportsMember(self, &inner_map, exp.exported, object, exp.exported, owned_rewrite_values);
                    continue;
                }
                const fresh = try holder_reservations.allocate(self.allocator, self.getModule(importer_mod_idx).?.path, self.getModule(target).?.path);
                var transferred = false;
                errdefer if (!transferred) self.allocator.free(fresh);
                // 비-shared 경로 — 리터럴은 importer 의 self-preamble(= importer 청크) 로 들어간다.
                const obj_str = try buildInlineObjectStr(self, importer_mod_idx, target, 0);
                errdefer if (!transferred) self.allocator.free(obj_str);
                try ns_inline_list.append(self.allocator, .{
                    .symbol_id = null,
                    .object_literal = obj_str,
                    .var_name = fresh,
                });
                transferred = true;
                try ns_target_to_var.put(self.allocator, target, fresh);
                break :blk fresh;
            };
            // inner_map 은 ns_inline_list.entry.var_name pointer 를 borrow — ns_inline
            // 이 owner. inner_map.deinit 은 backing 만 해제, value pointer 는 안 건드림 →
            // 같은 메모리 double-free 없음.
            try inner_map.put(self.allocator, read.key, ns_var);
            continue;
        }
        // #4101 ns collision: target inner const 가 다른 ns 의 동명 const 와 deconflict(`k`/`k$1`)
        // 되면 이 멤버 재작성(`ns.k`→local)이 잘못된 const 를 가리킨다. cross-chunk 전역명(emit 前
        // 글로벌 패스로 확정)을 써 provider·consumer 양쪽 일치. 배럴 재-export·renamed re-export·
        // synthetic 는 crossChunkNsMemberName 이 canonical 해석으로 커버. 없으면 exp.local (#4564).
        const getter = try selectedNamespaceGetter(self, importer_mod_idx, read.source, exp);
        if (getter == null) if (try wrappedMemberOfOtherChunk(self, importer_mod_idx, read.source, exp.exported)) |member| {
            owned_rewrite_values.append(self.allocator, member) catch |err| {
                self.allocator.free(member);
                return err;
            };
            try inner_map.put(self.allocator, read.key, member);
            continue;
        };
        const member_name = if (getter) |selected| owned_getter: {
            // Metadata outlives the current consumer ledger's emission window.
            const owned = try self.allocator.dupe(u8, selected);
            owned_rewrite_values.append(self.allocator, owned) catch |err| {
                self.allocator.free(owned);
                return err;
            };
            break :owned_getter owned;
        } else (try crossChunkNsMemberName(self, importer_mod_idx, read.source, exp.exported, owned_rewrite_values)) orelse
            (try cjsDefaultMember(self, read.source, exp, owned_rewrite_values)) orelse exp.local;
        // init 식이 필요한 경로(dev/force_target_init/ESM source)는 그 식에 member_name 을 embed.
        if (try allocNamespaceMemberRewriteValue(self, target_init, target_mod_idx, exp, member_name, &source_init_cache)) |rewrite_value| {
            var owned_by_list = false;
            errdefer if (!owned_by_list) self.allocator.free(rewrite_value);
            // ns_member_rewrites map 은 포인터만 빌리고, 실제 소유권은
            // LinkingMetadata.owned_rename_values 로 이전해 metadata deinit 에서 해제한다.
            try owned_rewrite_values.append(self.allocator, rewrite_value);
            owned_by_list = true;
            try inner_map.put(self.allocator, read.key, rewrite_value);
            continue;
        }
        try inner_map.put(self.allocator, read.key, member_name);
    };
    if (used_properties) |used| for (used) |name| {
        if (inner_map.contains(name)) continue;
        const value = try @import("external_reexport.zig").readAssumed(self, @fromBackingInt(@intCast(target_mod_idx)), name) orelse continue;
        owned_rewrite_values.append(self.allocator, value) catch |err| {
            self.allocator.free(value);
            return err;
        };
        try inner_map.put(self.allocator, name, value);
    };
    try ns_rewrite_list.append(self.allocator, .{
        .symbol_id = symbol_id,
        .map = inner_map,
        .open = open,
    });
    inner_map_transferred = true;

    // ns_inline_list 활성화 조건: caller 가 명시 (force_inline) 또는 shadow 충돌 발생.
    // 후자의 경우 codegen fallback 이 namespace 객체 access 로 emit 할 수 있도록 객체가 필요.
    var inline_name: ?[]const u8 = null;
    if (force_inline or has_shadow) {
        if (exports_object) |object| {
            inline_name = object;
        } else if (self.readsNamespaceObject(importer_mod_idx, target_mod_idx)) {
            inline_name = try appendSharedNsInlineEntry(self, ns_inline_list, symbol_id, target_mod_idx, &seen_exports, holder_reservations);
        } else {
            // 비-shared 경로 — importer self-preamble(= importer 청크) 이 emitter.
            const cached = ns_target_to_var.get(target_mod_idx);
            const ns_var_name = if (cached) |name|
                try self.allocator.dupe(u8, name)
            else
                try holder_reservations.allocate(self.allocator, self.getModule(importer_mod_idx).?.path, self.getModule(target_mod_idx).?.path);
            const obj_str = (if (cached != null)
                self.allocator.dupe(u8, "")
            else
                buildInlineObjectStr(self, importer_mod_idx, target_mod_idx, 0)) catch |err| {
                self.allocator.free(ns_var_name);
                return err;
            };
            ns_inline_list.append(self.allocator, .{
                .symbol_id = symbol_id,
                .object_literal = obj_str,
                .var_name = ns_var_name,
            }) catch |err| {
                self.allocator.free(obj_str);
                self.allocator.free(ns_var_name);
                return err;
            };
            // The list owns both strings after append. The cache only borrows.
            if (cached == null) try ns_target_to_var.put(self.allocator, target_mod_idx, ns_var_name);
            inline_name = ns_var_name;
        }
    }
    return inline_name;
}

/// cross-chunk namespace re-export 배선용: target 의 shared ns 객체 변수를
/// **선제 materialize**하고 이름을 반환. computeCrossChunkLinks 가 namespace
/// 메타데이터(registerNamespaceRewrites)보다 먼저 도므로, 그 시점엔 shared
/// 캐시가 비어 ns-var 이름을 알 수 없다(#3321 후속 timing seam). 여기서
/// 캐시·ns_shared_inline_order 를 채우면 (1) appendSharedNamespacePreambleFiltered
/// 가 정의자 청크에 `var <ns_var>={...}` 를 emit 하고 (2) 이후 metadata 의
/// getOrCreateSharedNamespaceVar 가 cache-hit 으로 같은 이름을 재사용한다.
/// idempotent — 같은 target 재호출은 캐시 반환.
pub fn ensureSharedNsVar(
    self: *const Linker,
    target: ModuleIndex,
) WrapperNameError![]const u8 {
    const target_mod_idx = target.toU32();
    // 캐시 fast-path: computeCrossChunkLinks/emit 의 청크×모듈 루프에서
    // 같은 target 이 반복 호출된다. 히트 시 DFS·seen_exports 빌드를 통째로
    // 생략 (getOrCreateSharedNamespaceVar 는 seen_exports 를 신규 이름
    // 발급에만 쓰므로 캐시 히트면 불필요).
    {
        const mutable_self = @constCast(self);
        mutable_self.ns_cache_mutex.lock();
        const cached = self.ns_shared_inline_cache.get(target_mod_idx);
        mutable_self.ns_cache_mutex.unlock();
        if (cached) |entry| return self.sharedNamespaceEmittedName(entry.output_ref orelse return error.MissingWrapperSymbol) orelse return error.MissingWrapperSymbol;
    }
    var exports: std.ArrayList(NamespaceMember) = .empty;
    defer {
        for (exports.items) |e| if (e.owned) self.allocator.free(e.local);
        exports.deinit(self.allocator);
    }
    try self.collectNamespaceMembers(&exports, target);
    var seen_exports: ExportNames = .{ .exports = exports.items };
    defer seen_exports.names.deinit(self.allocator);
    return getOrCreateSharedNamespaceVar(self, target_mod_idx, &seen_exports, null);
}

/// shared namespace cache 에 declaration-only entry 추가. `getOrCreateSharedNamespaceVar`
/// 로 청크-glob 한 var name 발급 + ns_inline_list 에 빈 object_literal 로 등록 (실 literal
/// 은 정의자 청크의 preamble 을 쓸 때 만든다).
/// 반환값은 var name — caller 가 inner_map 등에 사용.
fn appendSharedNsInlineEntry(
    self: *const Linker,
    ns_inline_list: *std.ArrayList(LinkingMetadata.NsInlineObjects.Entry),
    symbol_id: ?u32,
    target_mod_idx: u32,
    seen_exports: *ExportNames,
    reservations: *@import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations,
) WrapperNameError![]const u8 {
    const ns_var_name = try getOrCreateSharedNamespaceVar(self, target_mod_idx, seen_exports, reservations);
    const owned_name = try self.allocator.dupe(u8, ns_var_name);
    errdefer self.allocator.free(owned_name);
    const owned_empty = try self.allocator.dupe(u8, "");
    errdefer self.allocator.free(owned_empty);
    try ns_inline_list.append(self.allocator, .{
        .symbol_id = symbol_id,
        .object_literal = owned_empty,
        .var_name = owned_name,
        .shared_target_mod_idx = target_mod_idx,
    });
    return ns_var_name;
}

fn getOrCreateSharedNamespaceVar(
    self: *const Linker,
    target_mod_idx: u32,
    seen_exports: *ExportNames,
    reservations: ?*@import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations,
) WrapperNameError![]const u8 {
    const mutable_self = @constCast(self);

    mutable_self.ns_cache_mutex.lock();
    if (self.ns_shared_inline_cache.get(target_mod_idx)) |cached| {
        mutable_self.ns_cache_mutex.unlock();
        _ = self.sharedNamespaceOutputRef(@fromBackingInt(@intCast(target_mod_idx))) orelse return error.MissingWrapperSymbol;
        return self.sharedNamespaceEmittedName(cached.output_ref.?) orelse return error.MissingWrapperSymbol;
    }
    mutable_self.ns_cache_mutex.unlock();
    if (self.is_fork) return error.MissingWrapperSymbol;

    var local_reservations = @import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations.init(self.allocator);
    defer local_reservations.deinit();
    const holder_reservations = reservations orelse self.ns_occupied_names orelse &local_reservations;
    if (reservations == null and !holder_reservations.is_seeded) {
        // The first object can be requested while linking the chunks, before emission has
        // populated the module caches. Only that serial pass owns ns_occupied_names.
        const workers = if (self.ns_occupied_names != null and self.graph.native_async_module_members.count() == 0)
            self.moduleWorkerIo()
        else
            null;
        if (workers) |io| {
            const ProgramNames = @import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations.ProgramNames;
            var program = try ProgramNames.init(self.allocator, io, self);
            defer program.deinit();
            try holder_reservations.seedChunk(self, &program);
        } else try holder_reservations.seedCollisions(self);
    }

    // Only the name is needed here. The object is written with the preamble, when the names of its
    // members are final, and it can hold other namespaces, which can hold this one again.
    const owner = self.getModule(target_mod_idx) orelse return error.MissingWrapperSymbol;
    const base_name = try makeSharedNamespaceBaseName(self, target_mod_idx);
    defer self.allocator.free(base_name);
    // Most importers share an already published holder. Only a new one needs to reserve names.
    const names = try seen_exports.get(self.allocator);

    mutable_self.ns_cache_mutex.lock();
    defer mutable_self.ns_cache_mutex.unlock();

    if (self.ns_shared_inline_cache.get(target_mod_idx)) |raced|
        return sharedNamespaceEmittedNameLocked(self, raced.output_ref orelse return error.MissingWrapperSymbol) orelse return error.MissingWrapperSymbol;

    try ensureNsBaseRank(mutable_self);
    const rank = mutable_self.ns_base_rank.get(target_mod_idx) orelse 0;
    const fresh = try makeUniqueSharedNsVarNameLocked(mutable_self, base_name, rank, names, holder_reservations, owner.path);
    errdefer self.allocator.free(fresh);
    try publishSharedNamespace(mutable_self, target_mod_idx, fresh);
    return fresh;
}

/// The namespaces that are members of the namespace of `target`, as far as they are objects of the
/// same file. Their variables have to be declared next to it.
fn declareNestedNamespaces(self: *const Linker, target: u32) WrapperNameError!void {
    var exports: std.ArrayList(NamespaceMember) = .empty;
    defer {
        for (exports.items) |pair| if (pair.owned) self.allocator.free(pair.local);
        exports.deinit(self.allocator);
    }
    try self.collectNamespaceMembers(&exports, @fromBackingInt(target));
    for (exports.items) |pair| if (nestedNamespace(self, target, pair)) |nested| {
        if (!self.exportsAreNamespace(nested)) _ = try ensureSharedNsVar(self, @fromBackingInt(@intCast(nested)));
    };
}

/// The text that reads the namespace of `target`. `owned` keeps it when it is not a variable.
pub fn namespaceRead(self: *const Linker, target: u32, owned: *std.ArrayListUnmanaged([]const u8)) WrapperNameError![]const u8 {
    if (self.exportsAreNamespace(target)) return ownExportsNamespace(self, target, owned);
    return ensureSharedNsVar(self, @fromBackingInt(@intCast(target)));
}

fn mapToExportsMember(
    self: *const Linker,
    map: *std.StringHashMapUnmanaged([]const u8),
    name: []const u8,
    object: []const u8,
    member: []const u8,
    owned: *std.ArrayListUnmanaged([]const u8),
) WrapperNameError!void {
    const key = try std.json.Stringify.valueAlloc(self.allocator, member, .{});
    defer self.allocator.free(key);
    const text = try std.fmt.allocPrint(self.allocator, "{s}[{s}]", .{ object, key });
    errdefer self.allocator.free(text);
    try owned.append(self.allocator, text);
    try map.put(self.allocator, name, text);
}

/// How the chunk of `reader` reads the export `name` of `target` when a wrapped module of another chunk
/// has it. There is no variable for it here, or one that nobody has set, but the exports of that module.
/// The caller owns the text.
pub fn wrappedMemberOfOtherChunk(self: *const Linker, reader: u32, target: u32, name: []const u8) WrapperNameError!?[]const u8 {
    if (self.format == .esm or self.useDevModuleRegistry()) return null;
    const canonical = self.resolveExportChain(@fromBackingInt(@intCast(target)), name, 0) orelse return null;
    const owner = canonical.module_index.toU32();
    const provider = self.getModule(owner) orelse return null;
    if (provider.wrap_kind != .esm or !self.isCrossChunkConsumer(reader, owner)) return null;
    const object = try self.allocExportsNamespace(owner);
    defer self.allocator.free(object);
    const key = try std.json.Stringify.valueAlloc(self.allocator, canonical.export_name, .{});
    defer self.allocator.free(key);
    return try std.fmt.allocPrint(self.allocator, "{s}[{s}]", .{ object, key });
}

fn ownExportsNamespace(self: *const Linker, target: u32, owned: *std.ArrayListUnmanaged([]const u8)) WrapperNameError![]const u8 {
    const text = try self.allocExportsNamespace(target);
    errdefer self.allocator.free(text);
    try owned.append(self.allocator, text);
    return text;
}

/// The module whose shared object the member `pair` is, for an object that is written in the file
/// of `emitter`. A file that cannot read the shared one gets a copy.
fn nestedNamespace(self: *const Linker, emitter: u32, pair: NamespaceMember) ?u32 {
    const target = pair.ns_target_mod orelse return null;
    const module = self.getModule(target) orelse return null;
    if (module.wrap_kind == .cjs or !self.readsNamespaceObject(emitter, target)) return null;
    return target;
}

/// The name under which the preserved file of `importer` imports the namespace that `source`
/// exports under this name. The importer has no other variable for it.
pub fn importedNamespace(self: *const Linker, importer: u32, source: u32, name: []const u8, namespace_target: ?u32) ?[]const u8 {
    if (!self.graph.preserve_modules or namespace_target == null) return null;
    const canonical = self.resolveExportChain(@fromBackingInt(source), name, 0) orelse return null;
    if (canonical.module_index.toU32() == importer) return null;
    const target = self.getConsumerImportTarget(canonical.module_index.toU32(), canonical.export_name) orelse return null;
    return target.text;
}

/// Caller holds ns_cache_mutex and has checked the exact target cache miss.
/// Ownership moves only on success; the caller retains the name on error.
fn publishSharedNamespace(self: *Linker, target: u32, name: []const u8) WrapperNameError!void {
    // All threads see these objects. They are published while the chunks are linked.
    if (self.is_fork) return error.MissingWrapperSymbol;
    const output = @import("../emission/codegen_output_domain.zig");
    const actual = self.getModule(target) orelse return error.MissingWrapperSymbol;
    if (!try validOutputBindingName(self.allocator, name)) return error.MissingWrapperSymbol;
    const owner = @constCast(actual);
    self.codegen_output_registry.ensure(self.allocator, self.graph) catch |err| return outputError(err);
    var candidate: ?*output.Domain = null;
    defer if (candidate) |domain| domain.destroy();
    var registration: ?output.Prepared = null;
    defer if (registration) |*prepared| prepared.deinit(self.allocator);
    const reference = if (owner.codegen_output_domain) |domain| existing: {
        const known = domain.namespaceRef(owner.index) orelse return error.MissingWrapperSymbol;
        if (!self.codegen_output_registry.validates(known)) return error.MissingWrapperSymbol;
        break :existing known;
    } else fresh: {
        candidate = output.Domain.createNamespace(self.graph.allocator, owner.codegen_output_owner, name) catch |err| return outputError(err);
        break :fresh candidate.?.namespaceRef(owner.index) orelse return error.MissingWrapperSymbol;
    };
    registration = self.codegen_output_registry.prepareNamespace(self.allocator, self.graph, owner, candidate orelse owner.codegen_output_domain.?, name) catch |err| return outputError(err);
    try self.ns_shared_var_names.ensureUnusedCapacity(self.allocator, 1);
    try self.ns_shared_inline_order.ensureUnusedCapacity(self.allocator, 1);
    try self.ns_shared_inline_cache.ensureUnusedCapacity(self.allocator, 1);
    if (registration) |*prepared| {
        if (!prepared.isCurrent()) return error.MissingWrapperSymbol;
        if (candidate) |domain| owner.codegen_output_domain = domain;
        prepared.publish();
        candidate = null;
    }
    // Namespace identity, cache ownership and emitted declaration are published
    // together only after every fallible allocation has completed.
    self.ns_shared_var_names.putAssumeCapacity(name, {});
    self.ns_shared_inline_order.appendAssumeCapacity(target);
    self.ns_shared_inline_cache.putAssumeCapacity(target, .{ .var_name = name, .output_ref = reference });
}

fn validOutputBindingName(a: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error!bool {
    const value = try @import("../../../lexer/scanner.zig").Scanner.decodeIdentifierEscapesAlloc(a, raw);
    defer if (value.ptr != raw.ptr) a.free(value);
    return @import("identifier_name.zig").isIdentifierName(value) and !Linker.isReservedName(value);
}

fn sharedNamespaceEntrySnapshot(self: *const Linker, target: u32) ?SharedNsInline {
    @constCast(self).ns_cache_mutex.lock();
    defer @constCast(self).ns_cache_mutex.unlock();
    _ = sharedNamespaceOutputRefLocked(self, @fromBackingInt(@intCast(target))) orelse return null;
    return self.ns_shared_inline_cache.get(target);
}

fn outputError(err: anyerror) WrapperNameError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.MissingWrapperSymbol;
}

pub fn appendSharedNamespacePreamble(self: *const Linker, out: *std.ArrayList(u8)) WrapperNameError!void {
    try appendSharedNamespacePreambleFiltered(self, out, null);
}

/// The objects of these modules. They have to stand where the variables of the modules can be read.
pub fn appendSharedNamespacesOf(self: *const Linker, out: *std.ArrayList(u8), modules: []const *const Module) WrapperNameError!void {
    var targets: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer targets.deinit(self.allocator);
    for (modules) |module| try targets.put(self.allocator, module.index.toU32(), module.index.toU32());
    try appendSharedNamespacePreambleFiltered(self, out, &targets);
}

/// 특정 청크의 정의자 모듈에 속한 namespace 만 emit. `target_filter` 가 non-null 이면
/// 그 set 에 속한 target_mod_idx 만 inline — splitting / manualChunks 시 referrer
/// 청크가 아닌 정의자 청크의 preamble 에 namespace 가 위치하도록 한다.
/// null 이면 전 namespace inline (single-file bundle 호환).
pub fn appendSharedNamespacePreambleFiltered(
    self: *const Linker,
    out: *std.ArrayList(u8),
    /// The namespaces to declare, each with a module of the file that the text goes to.
    target_filter: ?*const std.AutoHashMapUnmanaged(u32, u32),
) WrapperNameError!void {
    var declared: usize = 0;
    while (true) : (declared += 1) {
        @constCast(self).ns_cache_mutex.lock();
        const target = if (declared < self.ns_shared_inline_order.items.len) self.ns_shared_inline_order.items[declared] else null;
        @constCast(self).ns_cache_mutex.unlock();
        const outer = target orelse break;
        if (target_filter) |filter| if (!filter.contains(outer)) continue;
        try declareNestedNamespaces(self, outer);
    }
    var targets: std.ArrayList(u32) = .empty;
    defer targets.deinit(self.allocator);
    {
        @constCast(self).ns_cache_mutex.lock();
        defer @constCast(self).ns_cache_mutex.unlock();
        for (self.ns_shared_inline_order.items) |target| {
            // Sorting all of them for each of many chunks takes longer than writing the chunk.
            if (target_filter) |filter| if (!filter.contains(target)) continue;
            // The file that exports the namespace of a CommonJS module declares the variable itself.
            if (self.getModule(target)) |module| if (module.wrap_kind == .cjs) continue;
            try targets.append(self.allocator, target);
        }
    }
    const sorted_targets = targets.items;
    const SortCtx = struct {
        linker: *const Linker,
        fn lessThan(ctx: @This(), a: u32, b: u32) bool {
            const ap = if (ctx.linker.getModule(a)) |m| m.path else "";
            const bp = if (ctx.linker.getModule(b)) |m| m.path else "";
            const order = std.mem.order(u8, ap, bp);
            if (order != .eq) return order == .lt;
            return a < b;
        }
    };
    std.mem.sort(u32, sorted_targets, SortCtx{ .linker = self }, SortCtx.lessThan);

    // G1-step2: 첫 arrow 변환 entry 직전에 helper 를 같은 buffer (preamble) 맨 앞쪽에
    // lazy emit — `$x(V,{...})` 사용처보다 물리적으로 먼저 정의되어 emit-order 무관.
    // helper 본문은 canonical `rt.EXPORT_RUNTIME_*_MIN` 재사용 (3rd copy drift 방지) +
    // configurable variant 로 RN/Hermes 의 `configurable:true` 보존. `$x`/`$dp` 는
    // NAMES 등록 이름이라 mangler-safe; esm-wrap 가 같은 variant 를 정의해도 `var`
    // 재선언 + 동일 본문이라 무해.
    var helper_emitted = false;
    for (sorted_targets) |target_mod_idx| {
        const entry = sharedNamespaceEntrySnapshot(self, target_mod_idx) orelse return error.MissingWrapperSymbol;
        const shared_var_name = self.sharedNamespaceEmittedName(entry.output_ref orelse return error.MissingWrapperSymbol) orelse return error.MissingWrapperSymbol;
        // (#4101 / #4502) splitting 에서 이 리터럴은 **정의자 청크**(target 의 청크) preamble 로 들어가고,
        // 호출 시점은 그 청크의 `computeRenamesForModules` *이후* 다(emit 루프가 그렇게 배치, chunks.zig 의
        // ns preamble insert 참조). 따라서 emitter=target 으로 만들면 getter 가 (같은 청크 선언 → 확정된
        // chunk-local 이름 / 다른 청크 선언 → cross-chunk 전역 공개명) 을 정확히 고른다. 결과는
        // `(청크, target)` 키로 캐시되므로 청크당 1회.
        const emitter = if (target_filter) |filter| filter.get(target_mod_idx).? else target_mod_idx;
        const obj_literal = try buildInlineObjectStr(self, emitter, target_mod_idx, 0);
        defer self.allocator.free(obj_literal);
        if (self.minify_whitespace) {
            if (try tryRewriteGetterObjToArrowExport(self.allocator, obj_literal)) |arrow_map| {
                defer self.allocator.free(arrow_map);
                if (!helper_emitted) {
                    try out.appendSlice(self.allocator, "var " ++ rt.NAMES.DEF_PROP_MIN ++ "=Object.defineProperty;");
                    try out.appendSlice(self.allocator, if (self.configurable_exports)
                        rt.EXPORT_RUNTIME_CONFIGURABLE_MIN
                    else
                        rt.EXPORT_RUNTIME_MIN);
                    try out.appendSlice(self.allocator, "\n");
                    helper_emitted = true;
                }
                try out.appendSlice(self.allocator, "var ");
                try out.appendSlice(self.allocator, shared_var_name);
                try out.appendSlice(self.allocator, "={};");
                try out.appendSlice(self.allocator, rt.NAMES.EXPORT_MIN);
                try out.appendSlice(self.allocator, "(");
                try out.appendSlice(self.allocator, shared_var_name);
                try out.appendSlice(self.allocator, ",");
                try out.appendSlice(self.allocator, arrow_map);
                try out.appendSlice(self.allocator, ");\n");
                continue;
            }
        }
        try out.appendSlice(self.allocator, "var ");
        try out.appendSlice(self.allocator, shared_var_name);
        try out.appendSlice(self.allocator, " = ");
        try out.appendSlice(self.allocator, obj_literal);
        try out.appendSlice(self.allocator, ";\n");
        // 큰 namespace inline 의 size 영향 측정. `get NAME(){return VAL}` 패턴은
        // esbuild/rolldown 의 `NAME:()=>VAL` arrow `__export` 보다 per-export ~9 byte 큼
        // (~9 exports 부터 helper 패턴이 더 짧음). 어느 라이브러리에서 격차가 큰지
        // 식별용 — export count 는 `get ` prefix 개수로 근사.
        if (self.graph.runtime.trace.enabled(.ns_inline_audit)) {
            const export_count = std.mem.count(u8, obj_literal, "get ");
            self.graph.runtime.trace.print(.ns_inline_audit, "  - {s}: exports={d} bytes={d}\n", .{
                shared_var_name,
                export_count,
                obj_literal.len,
            });
        }
    }
}

/// G1-step2: export 개수 임계 — 미만이면 helper 고정비용(~84B)이 절감을 못 넘는다.
const ARROW_EXPORT_MIN = 9;

fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or c == '_' or c == '$';
}

/// minify_whitespace getter object `{get a(){return x},get "b"(){return f(y)}}`
/// → arrow export map `{a:()=>x,"b":()=>f(y)}` (caller 가 `var V={};$x(V,<map>)`).
/// 순수 getter object (모든 멤버 `get NAME(){return VAL}`) + export ≥ ARROW_EXPORT_MIN
/// 일 때만 성공. nested re-export (`NAME:{...}`) 등 다른 형태 1개라도 섞이면 null
/// (getter object 유지). 우리 codegen 이 생성한 deterministic 형식 전제 — VAL 안의
/// string/template 만 상태 추적, 그 외는 depth-balance (zod 검증).
fn tryRewriteGetterObjToArrowExport(
    allocator: std.mem.Allocator,
    obj: []const u8,
) std.mem.Allocator.Error!?[]const u8 {
    if (obj.len < 2 or obj[0] != '{' or obj[obj.len - 1] != '}') return null;
    var result: std.ArrayList(u8) = .empty;
    // `return null` 과 error(`try`) 양쪽 모두 ok=false 상태 → 단일 defer 로 정리.
    // 성공 시에만 ok=true 로 소유권 이전 (toOwnedSlice).
    var ok = false;
    defer if (!ok) result.deinit(allocator);
    try result.append(allocator, '{');
    var i: usize = 1;
    var count: usize = 0;
    const end = obj.len - 1; // 마지막 `}` 제외
    while (i < end) {
        if (!std.mem.startsWith(u8, obj[i..], "get ")) return null;
        i += 4;
        const name_start = i;
        if (i < end and obj[i] == '"') {
            i += 1;
            while (i < end and obj[i] != '"') : (i += 1) {
                if (obj[i] == '\\') i += 1;
            }
            if (i >= end) return null;
            i += 1; // closing "
        } else {
            while (i < end and isIdentChar(obj[i])) : (i += 1) {}
        }
        if (i == name_start) return null;
        const name = obj[name_start..i];
        if (!std.mem.startsWith(u8, obj[i..], "(){return ")) return null;
        i += 10;
        const val_start = i;
        var depth: usize = 0;
        var in_str: u8 = 0;
        while (i < obj.len) : (i += 1) {
            const c = obj[i];
            if (in_str != 0) {
                if (c == '\\') {
                    i += 1;
                } else if (c == in_str) {
                    in_str = 0;
                }
                continue;
            }
            switch (c) {
                '"', '\'', '`' => in_str = c,
                '(', '[', '{' => depth += 1,
                ')', ']' => {
                    if (depth == 0) return null;
                    depth -= 1;
                },
                '}' => {
                    if (depth == 0) break;
                    depth -= 1;
                },
                else => {},
            }
        }
        if (i >= obj.len or obj[i] != '}') return null;
        const val = obj[val_start..i];
        if (val.len == 0) return null;
        i += 1; // skip getter close `}`
        if (count > 0) try result.append(allocator, ',');
        try result.appendSlice(allocator, name);
        try result.appendSlice(allocator, ":()=>");
        // VAL 이 `{` 로 시작하면 arrow body 가 block 으로 오파싱 (`()=>{k:1}` 은
        // label statement). object literal 반환은 paren 필수 — `()=>({k:1})`.
        const wrap_obj = val[0] == '{';
        if (wrap_obj) try result.append(allocator, '(');
        try result.appendSlice(allocator, val);
        if (wrap_obj) try result.append(allocator, ')');
        count += 1;
        if (i < end) {
            if (obj[i] != ',') return null;
            i += 1;
        }
    }
    if (count < ARROW_EXPORT_MIN) return null;
    try result.append(allocator, '}');
    ok = true;
    return try result.toOwnedSlice(allocator);
}

pub fn restoreSharedNamespaceDecls(self: *const Linker, decls: []const CompiledModule.SharedNsDecl) WrapperNameError!void {
    const mutable_self = @constCast(self);
    for (decls) |decl| {
        const target_idx = self.graph.path_to_module.get(decl.target_path) orelse continue;
        const target_mod_idx = @backingInt(target_idx);

        mutable_self.ns_cache_mutex.lock();
        if (self.ns_shared_inline_cache.get(target_mod_idx) != null) {
            mutable_self.ns_cache_mutex.unlock();
            continue;
        }
        mutable_self.ns_cache_mutex.unlock();

        const owned_var = try self.allocator.dupe(u8, decl.var_name);
        errdefer self.allocator.free(owned_var);

        mutable_self.ns_cache_mutex.lock();
        defer mutable_self.ns_cache_mutex.unlock();
        if (self.ns_shared_inline_cache.get(target_mod_idx) != null) {
            self.allocator.free(owned_var);
            continue;
        }
        if (self.ns_shared_var_names.contains(owned_var)) {
            self.allocator.free(owned_var);
            continue;
        }
        // The winning cached declaration is an output-template input. Its
        // actual target gets a registered output ref; no source SID is healed.
        try publishSharedNamespace(mutable_self, target_mod_idx, owned_var);
    }
}

pub fn collectSharedNamespaceDecls(
    self: *const Linker,
    allocator: std.mem.Allocator,
    md: *const LinkingMetadata,
) WrapperNameError![]const CompiledModule.SharedNsDecl {
    var decls: std.ArrayList(CompiledModule.SharedNsDecl) = .empty;
    errdefer {
        for (decls.items) |d| {
            allocator.free(d.target_path);
            allocator.free(d.var_name);
        }
        decls.deinit(allocator);
    }

    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(allocator);

    for (md.ns_inline_objects.entries) |entry| {
        const target_mod_idx = entry.shared_target_mod_idx orelse continue;
        if (seen.contains(target_mod_idx)) continue;
        try seen.put(allocator, target_mod_idx, {});

        const target = self.getModule(target_mod_idx) orelse continue;
        @constCast(self).ns_cache_mutex.lock();
        const shared_copy = if (self.ns_shared_inline_cache.get(target_mod_idx)) |shared| SharedNsInline{
            .var_name = shared.var_name,
            .output_ref = shared.output_ref,
        } else null;
        @constCast(self).ns_cache_mutex.unlock();
        const shared = shared_copy orelse continue;

        const target_path = try allocator.dupe(u8, target.path);
        errdefer allocator.free(target_path);
        const emitted_name = self.sharedNamespaceEmittedName(shared.output_ref orelse return error.MissingWrapperSymbol) orelse return error.MissingWrapperSymbol;
        const var_name = try allocator.dupe(u8, emitted_name);
        errdefer allocator.free(var_name);

        try decls.append(allocator, .{
            .target_path = target_path,
            .var_name = var_name,
        });
    }

    return decls.toOwnedSlice(allocator);
}

fn makeSharedNamespaceBaseName(self: *const Linker, target_mod_idx: u32) std.mem.Allocator.Error![]u8 {
    const target = self.getModule(target_mod_idx) orelse return self.allocator.dupe(u8, "ns");
    const basename = std.fs.path.basename(target.path);
    const stem = if (std.mem.lastIndexOf(u8, basename, ".")) |dot| basename[0..dot] else basename;
    const prefix: usize = @intFromBool(stem.len == 0 or !(std.ascii.isAlphabetic(stem[0]) or stem[0] == '_' or stem[0] == '$'));
    const base = try self.allocator.alloc(u8, stem.len + prefix);
    if (prefix != 0) base[0] = '_';
    for (stem, base[prefix..]) |c, *out| {
        out.* = if (std.ascii.isAlphanumeric(c) or c == '_' or c == '$') c else '_';
    }
    return base;
}

/// (#3966) sanitized base 가 같은 모듈들의 결정적 rank 를 1회 계산해 캐싱.
/// renumber(#3564) 후 module_index 는 path-sorted 라 0..moduleCount 순회가
/// 결정적. rank>0 (충돌) 인 모듈만 map 에 저장 — 부재 시 rank 0.
/// 호출처(getOrCreateSharedNamespaceVar)가 `ns_cache_mutex` 를 보유한 상태에서
/// 부르므로 별도 락 불필요.
/// ⚠️ (#4545 code-review [2]) `ns_base_rank_built=true` 는 **loop 성공 완료 후에만** set 한다.
/// loop 중간 OOM 이면 built 를 false 로 남겨 잘린 map(partial rank)이 latch 되지 않게 한다 —
/// 안 그러면 다음 `ensureNsBaseRank` 호출이 built=true 로 즉시 반환해 corrupt rank 를 재사용
/// (collision 오해소 → ReferenceError). false 로 남기면 다음 호출이 재시도(멱등: put 이 같은 idx
/// 를 같은 rank 로 덮어씀)하거나, 재-OOM 시 error 를 전파해 abort(fail-safe)한다.
/// pub: linker_test.zig 가 OOM-latch 회귀를 직접 계측(FailingAllocator).
pub fn ensureNsBaseRank(self: *Linker) std.mem.Allocator.Error!void {
    if (self.ns_base_rank_built) return;

    var counts: std.StringHashMapUnmanaged(u32) = .empty;
    defer {
        var it = counts.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        counts.deinit(self.allocator);
    }

    const n: u32 = @intCast(self.graph.moduleCount());
    var idx: u32 = 0;
    while (idx < n) : (idx += 1) {
        const base = try makeSharedNamespaceBaseName(self, idx);
        // The rank table takes ownership of the first spelling in each group.
        // JSX preserve folds foo/Foo to the same component-safe base.
        if (self.graph.jsx_runtime == .preserve) base[0] = std.ascii.toUpper(base[0]);
        const gop = counts.getOrPut(self.allocator, base) catch |err| {
            self.allocator.free(base);
            return err;
        };
        if (gop.found_existing) {
            self.allocator.free(base);
        } else {
            gop.value_ptr.* = 0;
        }
        const rank = gop.value_ptr.*;
        gop.value_ptr.* = rank + 1;
        if (rank > 0) {
            try self.ns_base_rank.put(self.allocator, idx, rank);
        }
    }
    self.ns_base_rank_built = true; // 성공 완료 후에만 latch (partial-map 재사용 방지).
}

/// (#4545 hole 3, code-review [4]) `import * as ns` 로 실제 namespace-import 되는 target
/// 모듈 집합을 1회 계산해 캐싱. 소비자 body 가 `{base}_ns` var 을 참조하는 건 오직 이 집합의
/// 모듈뿐이라, `sharedNsRankHash` 의 rank 접기를 이 집합으로 게이트해 동명-base 지만 ns-target
/// 아닌 모듈(흔한 `index.ts` 무리)의 spurious 재emit 을 없앤다. built-flag 는 [2] 와 동일하게
/// **성공 완료 후에만** set(중간 OOM → false 유지 → 재시도/전파).
fn ensureNsTargetSet(self: *Linker) std.mem.Allocator.Error!void {
    if (self.ns_target_set_built) return;
    const n: u32 = @intCast(self.graph.moduleCount());
    var idx: u32 = 0;
    while (idx < n) : (idx += 1) {
        const m = self.getModule(idx) orelse continue;
        for (m.import_bindings) |ib| {
            if (ib.kind != .namespace) continue;
            if (ib.import_record_index >= m.import_records.len) continue;
            const rec = m.import_records[ib.import_record_index];
            if (rec.resolved.isNone()) continue;
            try self.ns_target_set.put(self.allocator, @backingInt(rec.resolved), {});
        }
    }
    self.ns_target_set_built = true;
}

/// The fallible complete-table producer must not turn metadata-index OOM
/// into a valid fingerprint with missing namespace collision facts.
pub fn prepareFingerprintInputs(self: *Linker) std.mem.Allocator.Error!void {
    try ensureNsTargetSet(self);
    if (self.ns_target_set.count() != 0) try ensureNsBaseRank(self);
}

/// (#4545 hole 3) `import * as ns` target 모듈의 합성 shared-ns var 이름을 결정하는 **build-variable
/// 입력** = 전-모듈 동명-base 충돌 rank 를 해시한다. 이름(`t_ns`→`t_ns_2`)이 collision 구성 변화
/// (동명 base 모듈 추가/삭제)로 바뀌면 이 값이 바뀌어 target 의 `emitFingerprint`→completed SCC dependency fold 로
/// `ns.member` 참조 소비자를 invalidation 한다(증분 emit stale 방지).
///
/// - **rank 만** 접는다(code-review [5]): 이름은 `{base}_{rank}` 인데 base 는 모듈 path(identity)
///   에서 파생돼 build 간 불변 — base 변화는 곧 다른 모듈(다른 cache 키)이고 소비자의 import-record
///   resolved-path 접기(computeInputHash)가 이미 잡는다. rank 만 module-set 에 따라 변한다.
/// - **ns-target 게이트**(code-review [4]): target 아닌 동명-base 모듈은 소비자가 그 ns var 을
///   참조하지 않으므로 rank 를 접을 필요가 없다(접으면 흔한 `index.ts` 무리가 spurious 재emit).
///   ⚠️ 게이트가 target 을 **누락하면 under-invalidation** 이라, 집합 build OOM 시엔 보수적으로
///   게이트를 끄고 무조건 접는다(fail → 더 많이 감지, 단조 안전 유지).
/// - rank build(ensureNsBaseRank) OOM 시엔 rank 를 못 구하므로 접지 않고(=이 build 에선 미반영),
///   실제 이름을 정하는 emit 경로가 같은 OOM 이면 abort(fail-safe, [2]). 단조 안전.
///
/// fp 는 병렬 emit 진입 *전* 단일 스레드(emitter.zig 의 computeEmitFingerprints 호출)에서만 계산되므로
/// (`use_shared_ns_preamble`=false 라 emit 경로 미개시) 별도 락 없이 lazy build 안전 — emit 경로의
/// `ensureNsBaseRank`(락 하) 는 built=true 를 보고 즉시 반환(무변이 read)한다.
pub fn sharedNsRankHash(self: *const Linker, target_mod_idx: u32) u64 {
    const mutable_self = @constCast(self);
    // ns-target 게이트: build 성공 시 non-target 은 접지 않음. OOM 시 보수적(게이트 off → 접음).
    ensureNsTargetSet(mutable_self) catch {
        return rankFold(self, target_mod_idx);
    };
    if (!self.ns_target_set.contains(target_mod_idx)) return 0;
    return rankFold(self, target_mod_idx);
}

fn rankFold(self: *const Linker, target_mod_idx: u32) u64 {
    const mutable_self = @constCast(self);
    ensureNsBaseRank(mutable_self) catch return 0; // OOM: 미반영(emit 경로가 같은 OOM 이면 abort).
    const rank = self.ns_base_rank.get(target_mod_idx) orelse 0;
    if (rank == 0) return 0;
    return @as(u64, rank) *% 0x9e3779b1;
}

/// (#4599) `jsx: preserve` 에서 namespace 변수가 **JSX 태그 자리**에 그대로 남을 때,
/// 소문자로 시작하면 downstream 툴(babel/tsc/vite)이 **intrinsic 태그**(문자열)로 바꿔 버린다:
/// `<ns_ns>` → `_jsx("ns_ns", …)`. 컴포넌트가 실행되지 않고 알 수 없는 DOM 엘리먼트가 마운트되며
/// 에러도 나지 않는다. 판별 규칙은 `/^[a-z]/` 이므로 **첫 글자만 대문자면** 충분하다.
///
/// preserve 가 아닐 때는 이름이 항상 식별자 표현식으로만 쓰여 대소문자가 무의미하므로 건드리지
/// 않는다 — 전역으로 바꾸면 기존 출력의 변수명이 통째로 흔들린다.
///
/// 멤버 태그(`<ns_ns.Root/>`)는 대소문자와 무관하게 컴포넌트로 해석되므로 원래 문제가 없다.
fn jsxSafeNsBase(self: *const Linker, base: []const u8) std.mem.Allocator.Error![]const u8 {
    if (self.graph.jsx_runtime != .preserve) return base;
    if (base.len == 0 or !std.ascii.isLower(base[0])) return base;
    const owned = try self.allocator.alloc(u8, base.len);
    @memcpy(owned, base);
    owned[0] = std.ascii.toUpper(owned[0]);
    return owned;
}

/// rank 0 → `{base}_ns`, rank N>0 → `{base}_ns_{N+1}` (예: `core_ns`, `core_ns_2`).
/// rank 가 target 의 module_index 로 결정되므로 병렬 materialize 순서와 무관 (#3966).
/// Primary 충돌은 exact target path 전용 family로 분리하여 다른 rank를 침범하지 않는다.
fn makeUniqueSharedNsVarNameLocked(
    self: *Linker,
    base: []const u8,
    rank: u32,
    seen_exports: *std.StringHashMapUnmanaged(void),
    reservations: ?*@import("../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations,
    owner_path: []const u8,
) std.mem.Allocator.Error![]const u8 {
    // JSX preserve 에서 태그 자리에 남을 수 있으므로 컴포넌트로 해석되는 형태로 정규화.
    const jsx_base = try jsxSafeNsBase(self, base);
    defer if (jsx_base.ptr != base.ptr) self.allocator.free(jsx_base);

    var candidate = if (rank == 0)
        try std.fmt.allocPrint(self.allocator, "{s}_ns", .{jsx_base})
    else
        try std.fmt.allocPrint(self.allocator, "{s}_ns_{d}", .{ jsx_base, rank + 1 });
    if (!seen_exports.contains(candidate) and !self.ns_shared_var_names.contains(candidate) and
        !(if (reservations) |r| r.contains(candidate) else false)) return candidate;

    self.allocator.free(candidate);
    const owner_name = try @import("../symbol/namespace_holder_reservations.zig").sharedOwnerBase(self.allocator, self.graph.entry_dir, owner_path);
    defer self.allocator.free(owner_name);
    var suffix: usize = 1;
    while (true) : (suffix += 1) {
        candidate = if (suffix == 1) try self.allocator.dupe(u8, owner_name) else try std.fmt.allocPrint(self.allocator, "{s}__{d}", .{ owner_name, suffix });
        if (!seen_exports.contains(candidate) and !self.ns_shared_var_names.contains(candidate) and
            !(if (reservations) |r| r.contains(candidate) else false)) return candidate;
        self.allocator.free(candidate);
    }
}

/// namespace preamble 변수명을 export 이름과 충돌하지 않도록 생성.
/// "z" → "z_ns", 충돌 시 "z_ns2", "z_ns3", ...
fn makeUniqueNsVarName(self: *const Linker, base: []const u8, exports: *const std.StringHashMapUnmanaged(void)) std.mem.Allocator.Error![]const u8 {
    // JSX preserve 에서 태그 자리에 남을 수 있으므로 컴포넌트로 해석되는 형태로 정규화.
    const jsx_base = try jsxSafeNsBase(self, base);
    defer if (jsx_base.ptr != base.ptr) self.allocator.free(jsx_base);

    // 첫 시도: base_ns
    const first = try std.mem.concat(self.allocator, u8, &.{ jsx_base, "_ns" });
    if (!exports.contains(first)) return first;
    self.allocator.free(first);

    // 충돌 시 progressive suffix: base_ns2, base_ns3, ...
    // export 수가 유한하므로 반드시 종료
    var suffix: u32 = 2;
    while (true) : (suffix += 1) {
        var buf: [16]u8 = undefined;
        const num_str = std.fmt.bufPrint(&buf, "{d}", .{suffix}) catch unreachable;
        const candidate = try std.mem.concat(self.allocator, u8, &.{ jsx_base, "_ns", num_str });
        if (!exports.contains(candidate)) return candidate;
        self.allocator.free(candidate);
    }
}

/// (#4502) `ns_inline_cache` 키 = `(emitter 청크 << 32) | target`.
/// 같은 target 이라도 리터럴을 **담는 청크(emitter)** 가 다르면 getter 본문 이름이 달라진다
/// (선언이 그 청크 안 → chunk-local rename / 밖 → cross-chunk 전역 공개명). target 단독 키면
/// 먼저 만든 청크의 문자열이 다른 청크로 새어 나간다. 청크 컨텍스트 부재(단일 번들 /
/// preserve_modules / emit 前)면 `.none`(=maxInt(u32)) 이 sentinel 슬롯이 된다.
fn nsInlineCacheKey(self: *const Linker, emitter_mod_idx: u32, target_mod_idx: u32) u64 {
    const chunk_bits: u64 = @backingInt(self.chunkOfModule(emitter_mod_idx));
    return (chunk_bits << 32) | @as(u64, target_mod_idx);
}

/// 모듈의 모든 export를 인라인 객체 문자열로 생성 (재귀적).
/// `export * as ns` export는 소스 모듈의 인라인 객체로 중첩.
/// 결과는 `self.ns_inline_cache` 에 `(emitter 청크, target)` 별로 캐싱 — linker 전역 공유.
///
/// `emitter_mod_idx`: 이 리터럴이 **어느 청크의 텍스트로 들어가는가**를 대표하는 모듈.
/// - shared 경로(정의자 청크 preamble) → target 자신
/// - 비-shared 경로(importer self-preamble) → importer 모듈
/// getter 본문 이름 해석이 이 청크 기준으로 갈린다 (#4502).
pub fn buildInlineObjectStr(
    self: *const Linker,
    emitter_mod_idx: u32,
    target_mod_idx: u32,
    depth: u32,
) WrapperNameError![]const u8 {
    if (depth > max_chain_depth) return try self.allocator.dupe(u8, "{}");
    const target_any = self.getModule(target_mod_idx) orelse
        return try self.allocator.dupe(u8, "{}");

    const mutable_self = @constCast(self);
    const cache_key = nsInlineCacheKey(self, emitter_mod_idx, target_mod_idx);

    // 캐시 히트: 복사본 반환 (호출자가 소유권을 가짐)
    mutable_self.ns_cache_mutex.lock();
    const cache_hit = self.ns_inline_cache.get(cache_key);
    mutable_self.ns_cache_mutex.unlock();
    if (cache_hit) |cached_str| {
        return try self.allocator.dupe(u8, cached_str);
    }

    var exports: std.ArrayList(NamespaceMember) = .empty;
    defer {
        for (exports.items) |exp| {
            if (exp.owned) self.allocator.free(exp.local);
        }
        exports.deinit(self.allocator);
    }
    try self.collectNamespaceMembers(&exports, @fromBackingInt(target_mod_idx));
    // Module namespace keys are sorted by code unit (ModuleNamespaceCreate);
    // the getter object's key order is what `Object.keys(ns)` returns (#5633).
    _ = try sortNamespaceExports(self.allocator, exports.items);

    // export * as ns 패턴 수집 (별도 처리 — 재귀 인라인 필요)
    const target = target_any;
    var ns_re_exports: std.StringHashMapUnmanaged(u32) = .empty; // exported_name → source_mod
    defer ns_re_exports.deinit(self.allocator);
    for (target.export_bindings) |eb| {
        if (eb.kind == .re_export_namespace) {
            if (eb.import_record_index) |rec_idx| {
                if (rec_idx < target.import_records.len) {
                    const src = target.import_records[rec_idx].resolved;
                    // The namespace of a CommonJS module is read by a getter: its `require_x` can be
                    // declared after this object.
                    const provider = self.getModule(src.toU32());
                    if (provider != null and provider.?.wrap_kind != .cjs) {
                        try ns_re_exports.put(self.allocator, eb.exported_name, @backingInt(src));
                    }
                }
            }
        }
    }

    // getter 객체 생성 (Rolldown 호환): { get prop() { return local; } }
    // 값 복사 대신 getter를 사용하여 live binding을 보존한다.
    // circular dep에서 init 시점에 아직 undefined인 변수도 사용 시점에 올바르게 참조.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(self.allocator);
    // (#4564) crossChunkNsMemberName 이 synthetic member 접근식(`<global>.<member>`)을 owned 로 낼
    // 수 있다. getter 본문은 buf 로 복사되므로 이 함수 종료 시 일괄 해제(borrow-then-copy).
    var owned_member_exprs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (owned_member_exprs.items) |e| self.allocator.free(e);
        owned_member_exprs.deinit(self.allocator);
    }
    // minify_whitespace 모드 토큰 — getter 패턴의 ` ` 와 `; ` 를 제거.
    // `get foo() { return bar; }` (30c) → `get foo(){return bar}` (24c).
    // 1699 getter 가 있는 effect 번들에서 ~10KB 절감.
    const min_ws = self.minify_whitespace;
    const list_sep: []const u8 = if (min_ws) "," else ", ";
    const colon_sep: []const u8 = if (min_ws) ":" else ": ";
    const get_open: []const u8 = if (min_ws) "(){return " else "() { return ";
    const get_close: []const u8 = if (min_ws) "}" else "; }";
    // (#3982) 2+ `export *` 소스 barrel 만 ambiguity 검사.
    const ambiguity_possible = self.starReExportCount(@fromBackingInt(@intCast(target_mod_idx))) >= 2;
    try buf.appendSlice(self.allocator, "{");
    var first = true;
    for (exports.items) |exp| {
        // (#3982) 같은 이름이 2+ distinct star 소스에서 도달하면 ESM spec 상 ambiguous —
        // namespace 객체에서 제외 → `ns.x`===undefined, `"x" in ns`===false (Node 동형).
        if (ambiguity_possible and self.isAmbiguousStarExport(@fromBackingInt(@intCast(target_mod_idx)), exp.exported)) continue;
        // declaration 이 tree-shaken 되어 emit 안 되면 namespace getter 도 skip —
        // dangling reference 방지. exact SID가 있으면 그 owner module에서 검사하고,
        // SID가 없는 의도된 fallback은 init_mod/target module의 전체 DCE만 반영한다.
        const decl_mod_idx = if (exp.binding_symbol.semanticIndex() != null)
            @backingInt(exp.binding_symbol.moduleIndex())
        else
            exp.init_mod orelse target_mod_idx;
        if (self.graph.getModule(@fromBackingInt(@intCast(decl_mod_idx)))) |decl_mod| {
            if (!decl_mod.isBindingAliveBySymbol(exp.binding_symbol)) continue;
        }
        if (!first) try buf.appendSlice(self.allocator, list_sep);
        first = false;
        const needs_quote = needsPropertyQuoteForExport(exp.exported);
        const variable = if (importedNamespace(self, emitter_mod_idx, target_mod_idx, exp.exported, exp.ns_target_mod)) |name|
            name
        else if (nestedNamespace(self, emitter_mod_idx, exp)) |nested|
            try namespaceRead(self, nested, &owned_member_exprs)
        else
            null;
        if (variable) |name| {
            try buf.appendSlice(self.allocator, "get ");
            try appendNamespaceKey(self.allocator, &buf, exp.exported, needs_quote, false);
            try buf.appendSlice(self.allocator, get_open);
            try buf.appendSlice(self.allocator, name);
            try buf.appendSlice(self.allocator, get_close);
            continue;
        }
        // `import * as ns; export { ns }` of a CommonJS file has a variable of its own.
        const imported: ?u32 = if (exp.ns_target_mod) |inner|
            if (self.getModule(inner)) |module| (if (module.wrap_kind == .cjs) null else inner) else null
        else
            null;
        // export * as ns 패턴이면 재귀 인라인 (값으로 참조)
        if (ns_re_exports.get(exp.exported) orelse imported) |src_mod| {
            try appendNamespaceKey(self.allocator, &buf, exp.exported, needs_quote, true);
            try buf.appendSlice(self.allocator, colon_sep);
            // 중첩 객체도 같은 emitter 청크의 텍스트 — emitter 를 그대로 물려준다.
            const nested = try buildInlineObjectStr(self, emitter_mod_idx, src_mod, depth + 1);
            defer self.allocator.free(nested);
            try buf.appendSlice(self.allocator, nested);
        } else {
            // getter: get prop() { return local; }
            try buf.appendSlice(self.allocator, "get ");
            try appendNamespaceKey(self.allocator, &buf, exp.exported, needs_quote, false);
            try buf.appendSlice(self.allocator, get_open);
            // getter 본문 이름은 **이 리터럴을 담는 청크(emitter)** 기준으로 해석한다.
            //  - 선언이 다른 청크(#4101): 그 청크가 import 해 오는 cross-chunk 전역 공개명(provider
            //    public == consumer import 명이라 양쪽 일치). 배럴 재-export·renamed re-export·synthetic
            //    은 crossChunkNsMemberName 이 canonical 해석으로 커버 (#4564).
            //  - 선언이 같은 청크(#4502): 그 청크의 **확정된 chunk-local 이름**(=exp.local). 전역 공개명을
            //    쓰면 이 청크엔 그 이름의 선언이 없어 자유 변수 → ReferenceError. exp.local 이 확정 이름
            //    이려면 이 호출이 **per-chunk rename 이후**여야 한다(공유 ns preamble 을 emit 루프
            //    computeRenamesForModules 뒤로 옮긴 이유).
            // source 는 **namespace 소스(target_mod_idx = 배럴)** — decl_mod_idx(=exp.init_mod, 정의
            // 모듈)로 뿌리내리면 renamed re-export(`max as maximum`)에서 canonical 이 outer 명(`maximum`)
            // 을 못 따라간다(code-review). main 평탄화 경로와 동일하게 target 에서 chain 해석.
            // The variable that holds the namespace of a CommonJS module is in the file of `target`.
            const commonjs: ?[]const u8 = if (emitter_mod_idx < self.ns_chunks.len and target_mod_idx < self.ns_chunks.len and
                self.ns_chunks[emitter_mod_idx] != self.ns_chunks[target_mod_idx])
                try self.cjsNamespaceValue(target_mod_idx, exp.exported)
            else
                null;
            if (commonjs) |expression| owned_member_exprs.append(self.allocator, expression) catch |err| {
                self.allocator.free(expression);
                return err;
            };
            const selected = commonjs orelse try selectedNamespaceGetter(self, emitter_mod_idx, target_mod_idx, exp);
            const wrapped = if (selected == null) try wrappedMemberOfOtherChunk(self, emitter_mod_idx, target_mod_idx, exp.exported) else null;
            defer if (wrapped) |text| self.allocator.free(text);
            const gmember = selected orelse wrapped orelse
                (try crossChunkNsMemberName(self, emitter_mod_idx, target_mod_idx, exp.exported, &owned_member_exprs)) orelse
                (try cjsDefaultMember(self, target_mod_idx, exp, &owned_member_exprs)) orelse exp.local;
            // The exports of a wrapped module come with the call that runs it.
            if (if (wrapped == null) try allocNamespaceGetterValue(self, exp, gmember) else null) |value| {
                defer self.allocator.free(value);
                try buf.appendSlice(self.allocator, value);
            } else {
                try buf.appendSlice(self.allocator, gmember);
            }
            try buf.appendSlice(self.allocator, get_close);
        }
    }
    try buf.appendSlice(self.allocator, "}");
    const result = try self.allocator.dupe(u8, buf.items);

    // double-check 후 put. race 로 다른 스레드가 이미 put 했으면 내 result 폐기.
    mutable_self.ns_cache_mutex.lock();
    defer mutable_self.ns_cache_mutex.unlock();
    if (self.ns_inline_cache.get(cache_key)) |raced| {
        self.allocator.free(result);
        return try self.allocator.dupe(u8, raced);
    }
    // put 실패 시에만 result 해제 (성공하면 맵이 소유 — errdefer 로 걸면 뒤의 dupe OOM 에서
    // 맵이 소유한 메모리를 또 해제해 double-free).
    mutable_self.ns_inline_cache.put(self.allocator, cache_key, result) catch |e| {
        self.allocator.free(result);
        return e;
    };
    return try self.allocator.dupe(u8, result);
}

fn allocNamespaceGetterValue(self: *const Linker, exp: NamespaceMember, member_name: []const u8) WrapperNameError!?[]const u8 {
    const init_mod_idx = exp.init_mod orelse return null;
    const init_mod = self.graph.getModule(@fromBackingInt(@intCast(init_mod_idx))) orelse return null;
    if (init_mod.wrap_kind != .esm) return null;

    const init_expr = try allocEsmInitExpr(self, init_mod);
    defer self.allocator.free(init_expr);
    const sep = if (self.minify_whitespace) "," else ", ";
    // (#4564) member_name = caller 가 crossChunkNsMemberName 으로 해석한 cross-chunk 전역명(또는 exp.local).
    return try std.fmt.allocPrint(self.allocator, "({s}{s}{s})", .{ init_expr, sep, member_name });
}

/// `target_init` 은 호출자가 미리 1회 계산한 target 모듈의 init 식 (예: `init_X()` 또는
/// `__zntc_modules["..."].fn()`). dev_mode 의 lazy 런타임에서만 호출되며, 비-dev 호출 경로는
/// caller 에서 차단된다 (top-level `init_X()` preamble 이 init 을 이미 보장).
///
/// `source_init_cache` 는 호출자가 owned. 같은 `source_mod_idx` 가 같은
/// `registerNamespaceRewrites` 호출 안에서 반복되는 barrel re-export 케이스 대비.
fn allocNamespaceMemberRewriteValue(
    self: *const Linker,
    target_init: ?[]const u8,
    target_mod_idx: u32,
    exp: NamespaceMember,
    // (#4564) 참조할 멤버명 — caller 가 crossChunkNsMemberName 으로 해석한 cross-chunk 전역명
    // (또는 exp.local). init 식 뒤 comma-expr 의 값 자리에 embed 된다.
    member_name: []const u8,
    source_init_cache: *std.AutoHashMapUnmanaged(u32, ?[]const u8),
) WrapperNameError!?[]const u8 {
    const source_init: ?[]const u8 = if (exp.init_mod) |source_mod_idx| blk: {
        if (source_mod_idx == target_mod_idx) break :blk null;
        const gop = try source_init_cache.getOrPut(self.allocator, source_mod_idx);
        if (!gop.found_existing) {
            // alloc 실패 시 entry 의 value_ptr.* 가 undefined 로 남아 defer 가
            // 잘못 dereference. 미초기화 entry 제거 후 에러 전파.
            errdefer _ = source_init_cache.remove(source_mod_idx);
            gop.value_ptr.* = try allocEsmInitExprForModuleIndex(self, source_mod_idx);
        }
        break :blk gop.value_ptr.*;
    } else null;

    const sep = if (self.minify_whitespace) "," else ", ";
    if (target_init) |target_expr| {
        if (source_init) |source_expr| {
            return try std.fmt.allocPrint(self.allocator, "({s}{s}{s}{s}{s})", .{ target_expr, sep, source_expr, sep, member_name });
        }
        return try std.fmt.allocPrint(self.allocator, "({s}{s}{s})", .{ target_expr, sep, member_name });
    }
    if (source_init) |source_expr| {
        return try std.fmt.allocPrint(self.allocator, "({s}{s}{s})", .{ source_expr, sep, member_name });
    }
    return null;
}

fn allocEsmInitExprForModuleIndex(self: *const Linker, mod_idx: u32) WrapperNameError!?[]const u8 {
    const mod = self.graph.getModule(@fromBackingInt(@intCast(mod_idx))) orelse return null;
    if (mod.wrap_kind != .esm) return null;
    return try allocEsmInitExpr(self, mod);
}

pub fn allocEsmInitExpr(self: *const Linker, target_mod: *const Module) WrapperNameError![]const u8 {
    const guard = self.writesGuard(target_mod);
    // 일반 init 식 길이가 30~90B (`__zntc_modules["..."].fn()` + guard wrap).
    // 96B 로 1회 alloc 하면 grow realloc 없이 toOwnedSlice 시 trim 만 발생.
    var buf = try std.ArrayList(u8).initCapacity(self.allocator, 96);
    errdefer buf.deinit(self.allocator);
    var adapter = ArrayListWriter{ .buf = &buf, .allocator = self.allocator };
    try writeEsmInitExpr(self, &adapter, target_mod, guard);
    return try buf.toOwnedSlice(self.allocator);
}

/// `appendEsmInitCall` (statement) / `allocEsmInitExpr` (expression) 의 공통 init 식.
/// await prefix 와 문장 끝은 caller 가 붙인다. guard 는 함수를 받으므로 init 함수를 그대로
/// 넘긴다 — 호출마다 클로저를 만들면 의존성 수만큼 함수가 늘어난다.
pub fn writeEsmInitExpr(
    self: *const Linker,
    writer: anytype,
    target_mod: *const Module,
    guard: bool,
) !void {
    const guard_name: ?[]const u8 = if (!guard) null else (self.classicEntryGuardRuntimeName() catch |err| return outputError(err)) orelse
        rt.guardFunctionName(self.minify_whitespace, self.code_splitting);
    if (self.dev_mode) {
        const start = try target_mod.allocDevStart(self.allocator, self.currentHmrRuntimeInternalNames(), guard_name);
        defer self.allocator.free(start);
        return writer.write(start);
    }
    const init_name = try target_mod.allocInitName(self.allocator, &self.rename_table);
    defer self.allocator.free(init_name);
    if (guard_name) |name| {
        try writer.write(name);
        try writer.write("(");
    }
    try writer.write(init_name);
    try writer.write(if (guard) ")" else "()");
}

/// anytype 슬롯 어댑터 — PreambleWriter 와 동일한 `.write([]const u8) !void` 인터페이스로
/// ArrayList 에 모은다. PreambleWriter 직접 사용 시 `toOwned` 가 dupe + deinit 라 alloc 1회
/// 추가 → toOwnedSlice 이전을 쓰기 위해 별도 어댑터.
const ArrayListWriter = struct {
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    pub inline fn write(self: *ArrayListWriter, s: []const u8) std.mem.Allocator.Error!void {
        try self.buf.appendSlice(self.allocator, s);
    }
};

/// JS 예약어인 export 이름은 프로퍼티 키에 따옴표 필요.
/// An export name as an object-literal key. A string literal name is already
/// quoted (#4510). `__proto__: v` sets the prototype instead of defining a
/// property, so the colon form computes that key (#5664); an accessor named
/// `__proto__` is an ordinary property.
fn appendNamespaceKey(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), name: []const u8, needs_quote: bool, colon: bool) !void {
    if (colon and std.mem.eql(u8, name, "__proto__")) {
        try buf.appendSlice(allocator, "[\"__proto__\"]");
    } else if (@import("preamble_writer.zig").isQuotedName(name) or !needs_quote) {
        try buf.appendSlice(allocator, name);
    } else {
        try buf.append(allocator, '"');
        try buf.appendSlice(allocator, name);
        try buf.append(allocator, '"');
    }
}

fn needsPropertyQuoteForExport(name: []const u8) bool {
    if (name.len == 0) return true;
    const reserved = [_][]const u8{
        "default", "class",      "function", "var",    "let",    "const",
        "if",      "else",       "for",      "while",  "do",     "switch",
        "case",    "break",      "continue", "return", "throw",  "try",
        "catch",   "finally",    "new",      "delete", "typeof", "void",
        "in",      "instanceof", "this",     "with",   "yield",  "await",
        "import",  "export",     "extends",  "super",  "enum",
    };
    for (reserved) |kw| {
        if (std.mem.eql(u8, name, kw)) return true;
    }
    if (name[0] >= '0' and name[0] <= '9') return true;
    if (name[0] != '_' and name[0] != '$' and !(name[0] >= 'a' and name[0] <= 'z') and !(name[0] >= 'A' and name[0] <= 'Z')) return true;
    return false;
}

// ================================================================
// G1-step2: tryRewriteGetterObjToArrowExport 회귀 가드
// ================================================================

test "concurrent namespace readers retry a failed collection and share ordered entries" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const helpers = @import("../../tests/test_helpers.zig");
    try helpers.writeFile(tmp.dir, "source.mjs", "export const z = 1, b = 2; export default 3;");
    try helpers.writeFile(tmp.dir, "barrel.mjs", "export {z as a} from './source.mjs'; export * from './source.mjs';");
    const path = try helpers.absPath(&tmp, "barrel.mjs");
    defer a.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{ .inputs = helpers.inputs });
    defer cache.deinit();
    var graph = @import("../graph/graph.zig").ModuleGraph.init(a, &cache);
    defer graph.deinit();
    try graph.build(io, &.{path});
    var linker = Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    linker.module_io = io;
    const target = blk: {
        var iter = graph.modulesIterator();
        while (iter.next()) |module| {
            if (std.mem.eql(u8, path, module.path)) break :blk module.index.toU32();
        }
        return error.MissingBarrel;
    };
    {
        var no_space = std.heap.FixedBufferAllocator.init(&.{});
        linker.allocator = no_space.allocator();
        defer linker.allocator = a;
        try std.testing.expectError(error.OutOfMemory, namespaceExports(&linker, target));
        try std.testing.expect(cachedNamespace(&linker, target) == null);
    }

    const Reader = struct {
        result: ?CachedNamespace = null,
        fn run(reader: *@This(), shared: *const Linker, index: u32) void {
            reader.result = namespaceExports(shared, index) catch null;
        }
    };
    var readers: [16]Reader = @splat(.{});
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    for (&readers) |*reader| group.async(io, Reader.run, .{ reader, &linker, target });
    try group.await(io);

    const cached = cachedNamespace(&linker, target) orelse return error.MissingNamespace;
    try std.testing.expectEqual(3, cached.entries.len);
    for (readers) |reader| {
        const result = reader.result orelse return error.MissingNamespace;
        try std.testing.expectEqual(cached.entries.ptr, result.entries.ptr);
        for (result.entries, [_][]const u8{ "a", "b", "z" }) |entry, key| {
            try std.testing.expectEqualStrings(key, entry.exported);
        }
    }
    linker.clearCanonicalNames();
    try std.testing.expect(cachedNamespace(&linker, target) == null);
    try std.testing.expectEqual(3, (try namespaceExports(&linker, target)).entries.len);
}

test "namespace rewrite index preserves export order and deduplicates sparse reads without allocating" {
    var entries: [26]NamespaceMember = undefined;
    const reversed = "zyxwvutsrqponmlkjihgfedcba";
    for (&entries, 0..) |*exp, i| exp.* = .{ .exported = reversed[i .. i + 1], .local = reversed[i..] };
    var no_space = std.heap.FixedBufferAllocator.init(&.{});
    const namespace: CachedNamespace = .{
        .entries = &entries,
        .order = try sortNamespaceExports(no_space.allocator(), &entries),
    };
    var buffer: [16]usize = undefined;
    const indices = namespace.directPositions(&.{ "z", "missing", "c", "a", "c", "z" }, &buffer).?;
    try std.testing.expectEqualSlices(usize, &.{ 0, 2, 25 }, indices);
    try std.testing.expectEqualStrings("cba", entries[indices[1]].local);
    try std.testing.expectEqual(@as(usize, 0), namespace.directPositions(&.{"zz"}, &buffer).?.len);

    entries[7].ns_target_mod = 42;
    entries[1].cjs_interop = .{ .module_index = ModuleIndex.fromUsize(8), .export_name = "default" };
    std.mem.reverse(NamespaceMember, &entries);
    const sparse: CachedNamespace = .{ .entries = &entries, .order = try sortNamespaceExports(no_space.allocator(), &entries) };
    try std.testing.expectEqual(@as(?usize, 7), sparse.find("h"));
    // CJS b and namespace h keep their own handling even when only h was
    // requested. Keep the sorted order, without visiting h twice.
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 7, 25 }, sparse.directPositions(&.{ "z", "h", "a", "missing", "h" }, &buffer).?);
    try std.testing.expectEqualSlices(usize, &.{ 1, 7 }, sparse.directPositions(&.{}, &buffer).?);
    try std.testing.expect(sparse.directPositions(&.{"z"}, buffer[0..2]) == null);

    for (entries[10..][0..CachedNamespace.Special.capacity]) |*entry| entry.ns_target_mod = 42;
    const mixed: CachedNamespace = .{ .entries = &entries, .order = try sortNamespaceExports(no_space.allocator(), &entries) };
    try std.testing.expect(mixed.directPositions(&.{"a"}, &buffer) == null);
}

test "namespace rewrite index preserves decoded UTF-16 order and exact syntax lookups" {
    var entries = [_]NamespaceMember{
        .{ .exported = "\u{e000}", .local = "bmp" },
        .{ .exported = "'\\u007a'", .local = "z" },
        .{ .exported = "\u{10000}", .local = "supplementary" },
        .{ .exported = "b", .local = "b" },
    };
    const namespace: CachedNamespace = .{ .entries = &entries, .order = try sortNamespaceExports(std.testing.allocator, &entries) };
    var buffer: [16]usize = undefined;
    try std.testing.expect(namespace.directPositions(&.{"b"}, &buffer) == null);
    try std.testing.expectEqual(@as(?usize, 1), namespace.find("'\\u007a'"));
    try std.testing.expect(namespace.find("z") == null);
    try std.testing.expectEqualStrings("supplementary", entries[2].local);
    try std.testing.expectEqualStrings("bmp", entries[3].local);
}

test "G1-step2: 순수 getter object ≥9 → arrow map 변환" {
    const a = std.testing.allocator;
    // 9 getter (= ARROW_EXPORT_MIN), 모두 단순 identifier value
    const obj = "{get a(){return x},get b(){return y},get c(){return z}," ++
        "get d(){return p},get e(){return q},get f(){return r}," ++
        "get g(){return s},get h(){return t},get i(){return u}}";
    const got = (try tryRewriteGetterObjToArrowExport(a, obj)).?;
    defer a.free(got);
    try std.testing.expectEqualStrings(
        "{a:()=>x,b:()=>y,c:()=>z,d:()=>p,e:()=>q,f:()=>r,g:()=>s,h:()=>t,i:()=>u}",
        got,
    );
}

test "G1-step2: export < 9 → null (helper 고정비용 미회수)" {
    const a = std.testing.allocator;
    const obj = "{get a(){return x},get b(){return y}}";
    try std.testing.expect((try tryRewriteGetterObjToArrowExport(a, obj)) == null);
}

test "G1-step2: nested re-export (non-getter prop) 섞이면 null" {
    const a = std.testing.allocator;
    // 8 getter + 1 nested `ns:{...}` → 순수 getter object 아님 → null
    const obj = "{get a(){return x},get b(){return y},get c(){return z}," ++
        "get d(){return p},get e(){return q},get f(){return r}," ++
        "get g(){return s},get h(){return t},ns:{get k(){return w}}}";
    try std.testing.expect((try tryRewriteGetterObjToArrowExport(a, obj)) == null);
}

test "G1-step2: 복잡 VAL (call/string/depth) depth-track 보존" {
    const a = std.testing.allocator;
    // VAL 안에 (), {}, string literal 의 `}` `,` 가 있어도 정확히 분리
    const obj = "{get a(){return f(p,q)},get b(){return {k:1}}," ++
        "get c(){return \"a,b}c\"},get d(){return r},get e(){return s}," ++
        "get f(){return t},get g(){return u},get h(){return v}," ++
        "get \"q-x\"(){return w}}";
    const got = (try tryRewriteGetterObjToArrowExport(a, obj)).?;
    defer a.free(got);
    try std.testing.expectEqualStrings(
        "{a:()=>f(p,q),b:()=>({k:1}),c:()=>\"a,b}c\",d:()=>r,e:()=>s," ++
            "f:()=>t,g:()=>u,h:()=>v,\"q-x\":()=>w}",
        got,
    );
}

// ================================================================
// #3966: shared namespace var 이름의 rank 기반 결정성 회귀 가드.
// rank 는 target 의 module_index(path-sorted) 로 결정되므로 병렬 emit
// materialize 순서와 무관하게 같은 base 의 충돌이 항상 같은 suffix 로 풀린다.
// ================================================================

fn testEmptyLinker(a: std.mem.Allocator, cache: *@import("../dependency/resolve_cache.zig").ResolveCache, graph: *@import("../graph/graph.zig").ModuleGraph) Linker {
    cache.* = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    graph.* = @import("../graph/graph.zig").ModuleGraph.init(a, cache);
    return Linker.init(a, graph, .esm);
}

test "lazy shared namespace global names follow the exact generated owner" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const helpers = @import("../../tests/test_helpers.zig");
    try helpers.writeFile(tmp.dir, "one.mjs", "export const a=3;");
    try helpers.writeFile(tmp.dir, "two.mjs", "export const b=7;");
    const one_path = try helpers.absPath(&tmp, "one.mjs");
    defer a.free(one_path);
    const two_path = try helpers.absPath(&tmp, "two.mjs");
    defer a.free(two_path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = @import("../graph/graph.zig").ModuleGraph.init(a, &cache);
    defer graph.deinit();
    try graph.build(std.testing.io, &.{ one_path, two_path });
    var linker = Linker.init(a, &graph, .esm);
    defer linker.deinit();
    try linker.link();
    var one: ?ModuleIndex = null;
    var two: ?ModuleIndex = null;
    var modules = graph.modulesIterator();
    while (modules.next()) |module| {
        if (std.mem.eql(u8, module.path, one_path)) one = module.index;
        if (std.mem.eql(u8, module.path, two_path)) two = module.index;
    }
    const first = try linker.ensureSharedNsVar(one.?);
    const second = try linker.ensureSharedNsVar(two.?);
    const first_ref = linker.sharedNamespaceOutputRef(one.?).?;
    const second_ref = linker.sharedNamespaceOutputRef(two.?).?;
    var used: std.StringHashMapUnmanaged(void) = .empty;
    defer used.deinit(a);
    try linker.reserveSharedNamespaceVarNames(a, &used);
    try std.testing.expect(used.contains(first) and used.contains(second));
    try std.testing.expect(try linker.assignSharedNamespaceGlobalName(first_ref, "shared_ns$2"));
    try std.testing.expect(try linker.assignSharedNamespaceGlobalName(second_ref, "shared_ns$3"));
    try std.testing.expectEqualStrings("shared_ns$2", linker.getSharedNamespaceGlobalName(first_ref).?);
    try std.testing.expectEqualStrings("shared_ns$3", linker.getSharedNamespaceGlobalName(second_ref).?);
    var foreign = first_ref;
    foreign.module = two.?;
    try std.testing.expect(linker.getSharedNamespaceGlobalName(foreign) == null);
    try std.testing.expect(!try linker.assignSharedNamespaceGlobalName(foreign, "wrong"));
    try std.testing.expectEqualStrings("shared_ns$2", try linker.ensureSharedNsVar(one.?));
    try std.testing.expectEqualStrings("shared_ns$3", try linker.ensureSharedNsVar(two.?));
    linker.clearCrossChunkGlobalNames();
    try std.testing.expect(!linker.ns_shared_var_names.contains("shared_ns$2"));
    try std.testing.expect(!linker.ns_shared_var_names.contains("shared_ns$3"));
    try std.testing.expect(linker.getSharedNamespaceGlobalName(first_ref) == null);
    try std.testing.expectEqualStrings(first, try linker.ensureSharedNsVar(one.?));
}

test "#3966: rank → 결정적 ns var 이름 (rank 0 base_ns, rank N base_ns_{N+1})" {
    const a = std.testing.allocator;
    var cache: @import("../dependency/resolve_cache.zig").ResolveCache = undefined;
    var graph: @import("../graph/graph.zig").ModuleGraph = undefined;
    var linker = testEmptyLinker(a, &cache, &graph);
    defer linker.deinit();
    defer graph.deinit();
    defer cache.deinit();

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);

    // 같은 base("core") 의 rank 0/1/2 → core_ns / core_ns_2 / core_ns_3.
    // 발급 순서를 일부러 rank 역순(2→0→1)으로 호출해도 rank 만으로 이름이
    // 결정됨을 검증 (materialize 순서 무관성 = #3966 핵심).
    const n2 = try makeUniqueSharedNsVarNameLocked(&linker, "core", 2, &seen, null, "/c/core.mjs");
    defer a.free(n2);
    try std.testing.expectEqualStrings("core_ns_3", n2);
    try linker.ns_shared_var_names.put(a, n2, {});

    const n0 = try makeUniqueSharedNsVarNameLocked(&linker, "core", 0, &seen, null, "/a/core.mjs");
    defer a.free(n0);
    try std.testing.expectEqualStrings("core_ns", n0);
    try linker.ns_shared_var_names.put(a, n0, {});

    const n1 = try makeUniqueSharedNsVarNameLocked(&linker, "core", 1, &seen, null, "/b/core.mjs");
    defer a.free(n1);
    try std.testing.expectEqualStrings("core_ns_2", n1);
}

test "#3966: target 자체 export 와 동명 충돌 시 결정적 증가" {
    const a = std.testing.allocator;
    var cache: @import("../dependency/resolve_cache.zig").ResolveCache = undefined;
    var graph: @import("../graph/graph.zig").ModuleGraph = undefined;
    var linker = testEmptyLinker(a, &cache, &graph);
    defer linker.deinit();
    defer graph.deinit();
    defer cache.deinit();

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    // 모듈이 `x_ns`를 직접 export하면 rank 0 후보 대신 exact owner family를 쓴다.
    try seen.put(a, "x_ns", {});

    const got = try makeUniqueSharedNsVarNameLocked(&linker, "x", 0, &seen, null, "/x.mjs");
    defer a.free(got);
    const owner = try @import("../symbol/namespace_holder_reservations.zig").sharedOwnerBase(a, graph.entry_dir, "/x.mjs");
    defer a.free(owner);
    try std.testing.expectEqualStrings(owner, got);
}

test "namespace holder hygiene shared publication rolls back every allocation failure" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try @import("../../tests/test_helpers.zig").writeFile(tmp.dir, "one.mjs", "export const value=1;");
    try @import("../../tests/test_helpers.zig").writeFile(tmp.dir, "two.mjs", "export const value=2;");
    const first_path = try @import("../../tests/test_helpers.zig").absPath(&tmp, "one.mjs");
    defer a.free(first_path);
    const second_path = try @import("../../tests/test_helpers.zig").absPath(&tmp, "two.mjs");
    defer a.free(second_path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = @import("../graph/graph.zig").ModuleGraph.init(a, &cache);
    defer graph.deinit();
    const first = try graph.addModule(std.testing.io, first_path);
    const second = try graph.addModule(std.testing.io, second_path);
    try std.testing.checkAllAllocationFailures(a, struct {
        fn run(alloc: std.mem.Allocator, g: *@import("../graph/graph.zig").ModuleGraph, one: u32, two: u32) !void {
            const first_module = @constCast(g.getModule(@fromBackingInt(@intCast(one))).?);
            const second_module = @constCast(g.getModule(@fromBackingInt(@intCast(two))).?);
            const first_before = first_module.codegen_output_domain;
            const second_before = second_module.codegen_output_domain;
            defer {
                if (first_module.codegen_output_domain != first_before) if (first_module.codegen_output_domain) |domain| domain.destroy();
                if (second_module.codegen_output_domain != second_before) if (second_module.codegen_output_domain) |domain| domain.destroy();
                first_module.codegen_output_domain = first_before;
                second_module.codegen_output_domain = second_before;
            }
            var linker = Linker.init(alloc, g, .esm);
            defer linker.deinit();
            const name = try alloc.dupe(u8, "first_namespace");
            var first_owned = false;
            defer if (!first_owned) alloc.free(name);
            publishSharedNamespace(&linker, one, name) catch |err| {
                try std.testing.expectEqual(@as(usize, 0), linker.ns_shared_var_names.count());
                try std.testing.expectEqual(@as(usize, 0), linker.ns_shared_inline_order.items.len);
                try std.testing.expectEqual(@as(usize, 0), linker.ns_shared_inline_cache.count());
                return err;
            };
            first_owned = true;
            const next_name = try alloc.dupe(u8, "second_namespace");
            var second_owned = false;
            defer if (!second_owned) alloc.free(next_name);
            publishSharedNamespace(&linker, two, next_name) catch |err| {
                try std.testing.expectEqual(@as(usize, 1), linker.ns_shared_var_names.count());
                try std.testing.expectEqual(@as(usize, 1), linker.ns_shared_inline_order.items.len);
                try std.testing.expectEqual(@as(usize, 1), linker.ns_shared_inline_cache.count());
                const prior = linker.ns_shared_inline_cache.get(one).?;
                try std.testing.expect(prior.var_name.ptr == name.ptr);
                return err;
            };
            second_owned = true;
            try std.testing.expectEqual(@as(usize, 2), linker.ns_shared_inline_cache.count());
        }
    }.run, .{ &graph, first.toU32(), second.toU32() });
}

test "shared namespace output graphless publication keeps both source domains absent" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const helpers = @import("../../tests/test_helpers.zig");
    try helpers.writeFile(tmp.dir, "raw.mjs", "export const value=3;");
    const path = try helpers.absPath(&tmp, "raw.mjs");
    defer a.free(path);
    var cache = @import("../dependency/resolve_cache.zig").ResolveCache.init(a, .{
        .inputs = @import("../../tests/test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = @import("../graph/graph.zig").ModuleGraph.init(a, &cache);
    defer graph.deinit();
    const index = try graph.addModule(std.testing.io, path);
    const module = graph.getModule(index).?;
    try std.testing.expect(module.ast == null and module.semantic == null);
    var linker = Linker.init(a, &graph, .esm);
    defer linker.deinit();
    var published = false;
    const name = try a.dupe(u8, "raw_namespace");
    defer if (!published) a.free(name);
    try publishSharedNamespace(&linker, index.toU32(), name);
    published = true;
    const reference = linker.sharedNamespaceOutputRef(index).?;
    try std.testing.expectEqual(module.codegen_output_owner, reference.owner);
    try std.testing.expect(module.ast == null and module.semantic == null);
    try std.testing.expectEqualStrings(name, linker.sharedNamespaceEmittedName(reference).?);
    var preamble: std.ArrayList(u8) = .empty;
    defer preamble.deinit(a);
    try linker.appendSharedNamespacePreamble(&preamble);
    try std.testing.expect(std.mem.indexOf(u8, preamble.items, "var raw_namespace") != null);
    try std.testing.expect(module.ast == null and module.semantic == null);
}
