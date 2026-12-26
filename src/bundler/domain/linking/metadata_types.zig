//! Linker metadata 타입 컨테이너.

const std = @import("std");
const BundlerDiagnostic = @import("../types.zig").BundlerDiagnostic;
const ConstValue = @import("../../../semantic/symbol.zig").ConstValue;

/// 크로스 모듈 심볼 참조. 어떤 모듈의 어떤 export를 가리키는지.
/// codegen에 전달하는 per-module 메타데이터.
/// AST를 수정하지 않고 codegen이 출력 시 참조.
pub const LinkingMetadata = struct {
    /// 스킵할 AST 노드 인덱스 (import_declaration, export 키워드 등)
    skip_nodes: std.DynamicBitSet,
    /// symbol_id → 새 이름. codegen이 식별자 출력 시 symbol_ids[node_idx]로 조회.
    renames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    compiler_module_meta_nodes: std.AutoHashMapUnmanaged(u32, void) = .empty,
    compiler_module_meta_cjs: bool = false,
    compiler_module_meta_registry: bool = false,
    /// dev 모드(`buildDevMetadata`) 가 채우는 모듈 단위 `exports.x = x;` 문자열.
    /// scope-hoisted 번들(`buildMetadataForAst`/`buildMetadata`) 은 `final_export_entries`
    /// 를 채우고 이 필드는 null.
    final_exports: ?[]const u8,
    /// scope-hoisted 엔트리의 최종 export entry. emitter 가 포맷별 (ESM/CJS/IIFE/UMD/AMD)
    /// 로 출력할 때 사용. `local`/`exported` 는 borrowed — 모듈 parse arena 또는 symbol
    /// table 소유 (deinit 은 slice 자체만 free).
    final_export_entries: ?[]const FinalExportEntry = null,
    /// 노드 인덱스 → 심볼 인덱스 매핑. 빌림 — deinit에서 해제하지 않음.
    /// module.parse_arena 또는 transformer.symbol_ids(emit_arena)가 소유.
    symbol_ids: []const ?u32,
    /// CJS 모듈을 import하는 경우: require_xxx() 호출 preamble (e.g. "var lib = require_lib();\n")
    cjs_import_preamble: ?[]const u8 = null,
    /// 그 preamble 이 import·re-export 하는 모듈을 소스 순서대로 모두 시작한다.
    starts_in_order: bool = false,
    /// export default의 합성 변수명. 이름 충돌 시 "_default$1" 등으로 변경됨.
    /// codegen이 `export default X` → `var <이름> = X;` 출력할 때 사용.
    default_export_name: []const u8 = "_default",
    /// default export 가 합성 placeholder(`export default <expr>` → `var _default = expr`)인지.
    /// codegen 분기(var 선언+할당 vs 기존 binding 할당) 선택용 — 과거엔 이름이 "_default" 로
    /// 시작하는지로 재추론했으나 mangler/linker 가 그 이름을 쓰면 오판하므로 의도를 flag 로 명시.
    default_export_is_synthetic: bool = false,
    /// PM ESM can retain the engine's anonymous default-function binding when
    /// this exact source facade has no file-local value reads. The native
    /// declaration owns both early instantiation and NamedEvaluation.
    native_default_function: ?struct {
        source: @import("../../../parser/ast.zig").NodeIndex,
        function: @import("../../../parser/ast.zig").NodeIndex,
        symbol: u32,
        needs_local_binding: bool = false,
    } = null,
    /// Output spelling of the `__toESM` helper (borrowed from the linker): a
    /// user binding of that name moves the helper to `__toESM$1` (#5664).
    to_esm_name: ?[]const u8 = null,
    /// namespace import의 member access 직접 치환 맵 (esbuild 방식).
    /// key: namespace 식별자의 symbol_id, value: export_name → canonical_local_name.
    /// codegen이 `ns.prop`를 만나면 이 맵으로 직접 치환 (namespace 객체 생성 불필요).
    ns_member_rewrites: NsMemberRewrites = .{},
    /// namespace가 값으로 사용될 때 인라인 객체 리터럴.
    /// codegen이 identifier_reference에서 ns 심볼을 만나면 이 문자열을 출력.
    ns_inline_objects: NsInlineObjects = .{},
    /// CJS 모듈 내부 require() 호출 치환 맵.
    /// require specifier 문자열 → require_xxx() 함수명.
    /// codegen이 require('path') 호출을 만나면 이 맵으로 치환.
    require_rewrites: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// __esm live binding에서 __export getter 값을 override.
    /// local_name → canonical_name. emitter가 __export getter 생성 시 사용.
    export_getter_overrides: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// symbol_id → ConstValue. 크로스-모듈 상수 인라인용.
    /// import symbol이 canonical export의 const_value를 가지면 codegen이 리터럴로 대체.
    const_values: std.AutoHashMapUnmanaged(u32, ConstValue) = .empty,
    /// Imported names that are written as members of their module (`import_pkg.name`). A call would
    /// hand the module to the function as `this`, so it is written `(0, import_pkg.name)()`.
    member_imports: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// nested mangling에서 소유권을 이전받은 문자열. deinit에서 해제.
    owned_rename_values: std.ArrayListUnmanaged([]const u8) = .empty,
    /// dev 모드 namespace import 변수명. esm_wrap에서 __esm 바깥으로 호이스팅.
    /// named import를 namespace 접근 패턴으로 전환할 때 사용.
    /// e.g., ["__ns_0", "__ns_1"] → 호이스팅: var __ns_0, __ns_1;
    dev_ns_vars: ?[]const []const u8 = null,
    /// true  = scope-hoisted 번들러 → codegen 이 export 키워드를 생략하고 declaration 만 출력.
    /// false = 단일 파일 transpile — rename map 전달 목적으로만 사용, export 선언 구조 보존.
    /// 기본값 true 는 현재 모든 생성 지점이 번들러(`buildMetadataForAst` 계열)라는 사실에
    /// 의존한다. 비-번들러 생성 지점을 추가할 때는 반드시 false 를 명시할 것.
    is_bundle_context: bool = true,
    /// #1791: build-time 에러 (e.g. IIFE 포맷 + unresolved import). `buildMetadataForAst`
    /// 가 병렬 호출되므로 직접 `linker.diagnostics` 에 append 하면 race. 대신 이 리스트에
    /// 쌓고 emitter 가 serial 경로에서 `linker.fatal_diagnostics` 로 flush.
    /// item.message 는 allocator 소유 — flush 시 소유권 이전, deinit 에서 free.
    pending_diagnostics: []const BundlerDiagnostic = &.{},
    allocator: std.mem.Allocator,

    pub const NsMemberRewrites = struct {
        /// symbol_id → (export_name → canonical_name) 매핑 배열.
        entries: []const Entry = &.{},

        pub const Entry = struct {
            symbol_id: u32,
            map: std.StringHashMapUnmanaged([]const u8),
            /// The object has more names than `map`, known only when the program runs.
            open: bool = false,
        };

        pub fn isOpen(self: *const NsMemberRewrites, sym_id: u32) bool {
            for (self.entries) |e| if (e.symbol_id == sym_id) return e.open;
            return false;
        }

        /// symbol_id로 매핑 조회.
        pub fn get(self: *const NsMemberRewrites, sym_id: u32) ?*const std.StringHashMapUnmanaged([]const u8) {
            for (self.entries) |*e| {
                if (e.symbol_id == sym_id) return &e.map;
            }
            return null;
        }
    };

    pub const FinalExportEntry = struct {
        local: []const u8,
        exported: []const u8,
        /// Producer-certified original public string-literal syntax; never a binding name.
        public_key_literal: ?[]const u8 = null,
        /// (#4120) CJS interop 멤버 entry 면 emit *전* 깔아야 할 `var <local> = <interop>;` 문(owned).
        /// null = 일반 entry. emitEsm/Cjs/WrappedEntryExports 가 export 문 앞(또는 factory 안)에 emit.
        /// 소유권: buildFinalExports 가 owned_strings 로 LinkingMetadata 수명에 귀속.
        materialize: ?[]const u8 = null,

        pub fn isDefault(self: FinalExportEntry) bool {
            return std.mem.eql(u8, self.exported, "default");
        }
    };

    pub const NsInlineObjects = struct {
        entries: []const Entry = &.{},

        pub const Entry = struct {
            /// `null` = declaration-only (preamble 에 `var X_ns = {...};` 만 emit, codegen
            /// `get(sid)` lookup 은 항상 miss). `re_export_namespace` 가 만든 hoisted ns_var
            /// 에 사용 (#1928).
            symbol_id: ?u32,
            object_literal: []const u8,
            var_name: []const u8,
            /// shared bundle preamble 경로에서 이 entry 가 참조하는 source module.
            /// null이면 기존 per-module preamble/declaration-only entry.
            shared_target_mod_idx: ?u32 = null,
            /// The use site first runs the initializers of the modules behind the object:
            /// `(init_a(), X_ns)` instead of `X_ns`.
            initialized_at_use: bool = false,

            /// Whether `rename`, the text written for the symbol, still yields this object.
            pub fn isWrittenAs(self: *const Entry, rename: []const u8) bool {
                if (!self.initialized_at_use) return std.mem.eql(u8, rename, self.var_name);
                return std.mem.startsWith(u8, rename, "(") and std.mem.endsWith(u8, rename, ")") and
                    std.mem.endsWith(u8, rename[0 .. rename.len - 1], self.var_name);
            }
        };

        pub fn get(self: *const NsInlineObjects, sym_id: u32) ?*const Entry {
            for (self.entries) |*e| {
                if (e.symbol_id) |sid| {
                    if (sid == sym_id) return e;
                }
            }
            return null;
        }
    };

    pub fn deinit(self: *LinkingMetadata) void {
        self.skip_nodes.deinit();
        // nested mangling에서 소유권을 이전받은 문자열 해제
        for (self.owned_rename_values.items) |v| self.allocator.free(v);
        self.owned_rename_values.deinit(self.allocator);
        self.renames.deinit(self.allocator);
        self.compiler_module_meta_nodes.deinit(self.allocator);
        if (self.final_exports) |fe| self.allocator.free(fe);
        if (self.final_export_entries) |entries| self.allocator.free(entries);
        if (self.cjs_import_preamble) |p| self.allocator.free(p);
        self.const_values.deinit(self.allocator);
        self.member_imports.deinit(self.allocator);
        // require_rewrites 해제 (keys는 import record 소유, values만 해제)
        {
            var vit = self.require_rewrites.valueIterator();
            while (vit.next()) |v| self.allocator.free(v.*);
            self.require_rewrites.deinit(self.allocator);
        }
        // ns_member_rewrites의 inner map backing 만 해제. inner_map 의 *값* 은 전부 borrowed —
        // owned_rename_values(위에서 먼저 free) / ns_inline_objects var_name / 전역 ns 캐시 /
        // 모듈 export local 이 소유한다. 여기서 free 하면 (a) owned_rename_values 가 먼저 free 돼
        // dangling read, (b) 진짜 소유자와 double-free → 병렬 emit 에서 flaky segfault (#4178).
        // 키도 모듈 export 이름 borrow 라 map.deinit(backing만) 으로 충분.
        if (self.ns_member_rewrites.entries.len > 0) {
            for (self.ns_member_rewrites.entries) |*e| {
                @constCast(&e.map).deinit(self.allocator);
            }
            self.allocator.free(self.ns_member_rewrites.entries);
        }
        // ns_inline_objects 해제
        if (self.ns_inline_objects.entries.len > 0) {
            for (self.ns_inline_objects.entries) |e| {
                self.allocator.free(e.object_literal);
                self.allocator.free(e.var_name);
            }
            self.allocator.free(self.ns_inline_objects.entries);
        }
        self.export_getter_overrides.deinit(self.allocator);
        // dev_ns_vars 해제
        if (self.dev_ns_vars) |vars| {
            for (vars) |v| self.allocator.free(v);
            self.allocator.free(vars);
        }
        // Ownership: 정상 경로는 emitter 가 message 소유권을 `linker.fatal_diagnostics`
        // 로 이전한 후 slice 를 비우므로 여기서 no-op. flush 전 에러 경로에서만 해제.
        if (self.pending_diagnostics.len > 0) {
            for (self.pending_diagnostics) |d| self.allocator.free(d.message);
            self.allocator.free(self.pending_diagnostics);
        }
    }
};
