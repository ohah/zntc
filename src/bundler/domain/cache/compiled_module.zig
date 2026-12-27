//! ZNTC Bundler — Compiled module output
//!
//! 모듈 컴파일 결과 (Transformer → Codegen 산출물) 를 표현한다.
//! emit 병렬 결과 수집 (emitter.zig) 및 HMR/watch compiled output cache 의
//! 공용 값 타입.

const std = @import("std");
const RuntimeHelpers = @import("../../../transformer/runtime_helper_bits.zig").RuntimeHelpers;
const SourceMap = @import("../../../codegen/sourcemap.zig");

/// 모듈 단위 컴파일 결과. 동일 입력 해시로 재사용 시 cache hit 로 활용된다.
pub const CompiledModule = struct {
    /// 생성 코드. null = emit 실패/skip.
    code: ?[]const u8 = null,
    /// 이 모듈이 요구하는 런타임 헬퍼 집합.
    helpers: RuntimeHelpers = .{},
    /// `code` 의 매핑 (bundle SourceMap 빌더에 병합).
    mappings: ?[]const SourceMap.Mapping = null,
    /// codegen builder 의 names 배열 (mangler rename 발생 시 원본 식별자 이름).
    /// `mappings[i].name_index` 가 가리키는 module-local 인덱스. bundle 머지 시
    /// chunk builder 로 옮길 때 chunk-global 인덱스로 재매핑.
    names: []const []const u8 = &.{},
    /// per-source function map JSON. null = 비활성/함수 없음.
    fn_map_json: ?[]const u8 = null,
    /// entry 모듈의 추가 top-level chain. runBeforeMain은 Metro와 같은 순서를 위해
    /// parent emitter가 첫 user module 실행 전에 직접 emit하므로 ESM-wrap 본문에는
    /// 포함하지 않는다 (#3345).
    entry_chain: ?[]const u8 = null,
    /// `code` 안에서 exports 객체를 만드는 자리. 래핑된 ES 모듈에만 있다.
    exports_object: ?@import("../emission/unused_exports.zig").ExportsObject = null,
    /// 이 module code 가 참조하는 shared namespace object 선언 목록.
    /// compiled output cache hit 시 linker 의 bundle preamble registry 를 복원하는 데 사용.
    shared_ns_decls: []const SharedNsDecl = &.{},
    /// `Linker.ownNameHashes` when the code was written.
    own_names: u64 = 0,
    /// `PassedExports.seenBy` when the code was written.
    passed_exports: u64 = 0,

    pub const SharedNsDecl = struct {
        target_path: []const u8,
        var_name: []const u8,
    };

    /// Once the body is in the bundle, only the function map and the
    /// bootstrap chain still have readers. A cached copy is independent.
    pub fn releaseBody(self: *CompiledModule, allocator: std.mem.Allocator) void {
        if (self.code) |c| allocator.free(c);
        if (self.mappings) |m| allocator.free(m);
        for (self.names) |n| allocator.free(n);
        if (self.names.len > 0) allocator.free(self.names);
        self.code = null;
        self.mappings = null;
        self.names = &.{};
        self.exports_object = null;
    }

    /// 모듈 소유 자원 해제 (code/mappings/fn_map_json/entry_chain).
    pub fn deinit(self: CompiledModule, allocator: std.mem.Allocator) void {
        var owned = self;
        owned.releaseBody(allocator);
        if (self.fn_map_json) |j| allocator.free(j);
        if (self.entry_chain) |c| allocator.free(c);
        for (self.shared_ns_decls) |d| {
            allocator.free(d.target_path);
            allocator.free(d.var_name);
        }
        if (self.shared_ns_decls.len > 0) allocator.free(self.shared_ns_decls);
    }

    /// 모든 slice 자원을 `allocator` 로 복사한 새 CompiledModule 반환.
    /// cache hit 결과를 호출자 소유로 옮길 때 사용 (ownership 전이를 단순화).
    pub fn dupe(self: CompiledModule, allocator: std.mem.Allocator) !CompiledModule {
        const code = if (self.code) |c| try allocator.dupe(u8, c) else null;
        errdefer if (code) |c| allocator.free(c);
        const mappings = if (self.mappings) |m| try allocator.dupe(SourceMap.Mapping, m) else null;
        errdefer if (mappings) |m| allocator.free(m);
        const names = try allocator.alloc([]const u8, self.names.len);
        errdefer allocator.free(names);
        var names_filled: usize = 0;
        errdefer for (names[0..names_filled]) |n| allocator.free(n);
        for (self.names, 0..) |n, i| {
            names[i] = try allocator.dupe(u8, n);
            names_filled = i + 1;
        }
        const fn_map = if (self.fn_map_json) |j| try allocator.dupe(u8, j) else null;
        errdefer if (fn_map) |j| allocator.free(j);
        const ec = if (self.entry_chain) |c| try allocator.dupe(u8, c) else null;
        errdefer if (ec) |c| allocator.free(c);
        const shared = try allocator.alloc(SharedNsDecl, self.shared_ns_decls.len);
        errdefer allocator.free(shared);
        // (#3983) names 루프와 동일한 부분-채움 누수 가드. 완료된 iteration 의
        // per-iteration errdefer 는 discharge 되므로, 이후 iteration 의 dupe 가 OOM
        // 으로 실패하면 shared[0..shared_filled] 에 이미 저장된 문자열이 누수된다.
        var shared_filled: usize = 0;
        errdefer for (shared[0..shared_filled]) |d| {
            allocator.free(d.target_path);
            allocator.free(d.var_name);
        };
        for (self.shared_ns_decls, 0..) |decl, i| {
            const target_path = try allocator.dupe(u8, decl.target_path);
            errdefer allocator.free(target_path);
            const var_name = try allocator.dupe(u8, decl.var_name);
            errdefer allocator.free(var_name);
            shared[i] = .{
                .target_path = target_path,
                .var_name = var_name,
            };
            shared_filled = i + 1;
        }
        return .{
            .code = code,
            .helpers = self.helpers,
            .mappings = mappings,
            .names = names,
            .fn_map_json = fn_map,
            .entry_chain = ec,
            .exports_object = self.exports_object,
            .shared_ns_decls = shared,
            .own_names = self.own_names,
            .passed_exports = self.passed_exports,
        };
    }
};

test "CompiledModule.dupe: 모든 할당 지점 OOM 에서 누수 없음 (#3983)" {
    // shared_ns_decls 가 여러 개일 때, iteration 사이 OOM 시 이미 dupe 된
    // 문자열이 누수되던 버그(shared_filled 가드 부재) 회귀. checkAllAllocationFailures
    // 가 각 할당 인덱스에서 실패시켜 leak 을 검출한다 — names/shared 루프 둘 다 커버.
    const src = CompiledModule{
        .code = "out",
        .mappings = null,
        .names = &.{ "alpha", "beta" },
        .fn_map_json = "fm",
        .entry_chain = "ec",
        .shared_ns_decls = &.{
            .{ .target_path = "p0", .var_name = "v0" },
            .{ .target_path = "p1", .var_name = "v1" },
            .{ .target_path = "p2", .var_name = "v2" },
        },
    };
    const Runner = struct {
        fn run(alloc: std.mem.Allocator, s: CompiledModule) !void {
            var d = try s.dupe(alloc);
            d.deinit(alloc);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Runner.run, .{src});
}

test "CompiledModule.releaseBody leaves the entry chain, function map and cached copy intact" {
    const allocator = std.testing.allocator;
    const source: CompiledModule = .{
        .code = "console.log(value);",
        .mappings = &.{.{ .generated_line = 0, .generated_column = 0, .original_line = 1, .original_column = 2 }},
        .names = &.{"value"},
        .fn_map_json = "functions",
        .entry_chain = "start();",
    };
    var result = try source.dupe(allocator);
    defer result.deinit(allocator);
    const cached = try result.dupe(allocator);
    defer cached.deinit(allocator);
    result.releaseBody(allocator);
    try std.testing.expect(result.code == null and result.mappings == null and result.names.len == 0);
    try std.testing.expectEqualStrings("functions", result.fn_map_json.?);
    try std.testing.expectEqualStrings("start();", result.entry_chain.?);
    try std.testing.expectEqualStrings(source.code.?, cached.code.?);
    try std.testing.expectEqualStrings("value", cached.names[0]);
    try std.testing.expectEqualDeep(source.mappings.?, cached.mappings.?);
}
