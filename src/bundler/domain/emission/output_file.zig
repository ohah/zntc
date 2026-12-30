//! Owned output and its optional module, program and source map metadata.
const std = @import("std");
const types = @import("../types.zig");
const ModuleIndex = types.ModuleIndex;
const SourceMap = @import("../../../codegen/sourcemap.zig");

pub const OutputFile = struct {
    /// A public facade is not another source-body chunk. Its source identity and
    /// implementation chunk are retained separately from module_ids.
    compiler_output_program: ?*@import("compiler_output_program.zig").Program = null,
    compiler_output_snippets: []*@import("compiler_output_program.zig").Program = &.{},
    public_entry_facade: ?struct {
        module_index: ModuleIndex,
        implementation_chunk: types.ChunkIndex,
        source_path: []const u8,
    } = null,

    /// Index in the build-local metafile report, if requested.
    metafile_index: ?u32 = null,
    path: []const u8,
    contents: []const u8,
    /// code splitting 시 이 chunk 에 포함된 모듈들의 절대경로 (rolldown `chunk.moduleIds` 호환).
    /// 단일 번들 모드 및 asset output 은 빈 slice. caller 가 소유 — deinit 에서 해제.
    module_ids: []const []const u8 = &.{},
    /// Split chunks own their module paths together. Other producers can
    /// still supply individually owned paths, including single-file facades.
    module_id_storage: ?[]const u8 = null,
    /// 이 chunk 가 import 하는 다른 chunk 들의 출력 path 목록.
    imports: []const []const u8 = &.{},
    /// 진입점과 `import()` 대상 chunk: 실행하는 데 필요한 모든 시트의 출력 path. 실행 순서대로.
    stylesheets: []const []const u8 = &.{},
    /// 이 chunk 가 export 하는 심볼 이름 (cross-chunk 검증용).
    exports: []const []const u8 = &.{},
    /// "chunk" (JS/TS 번들 결과) / "asset" (binary/text/file/dataurl 로더 output).
    kind: Kind = .chunk,
    /// chunk 별 eager sourcemap JSON (V3). null 이면 sourcemap 미생성 혹은
    /// lazy 경로 혹은 asset output. allocator 소유 — deinit 에서 해제. `sourcemap_builder`
    /// 와 상호 배타.
    sourcemap: ?[]const u8 = null,
    /// chunk 별 lazy sourcemap builder. `EmitOptions.sourcemap.lazy=true` 일 때
    /// JSON 을 emit 단계에서 생성하지 않고 builder 를 이관 — caller (NAPI getter
    /// 등) 가 호출 시점에 generateJSON 수행. allocator 소유 — deinit 에서
    /// destroy. `sourcemap` 과 상호 배타.
    sourcemap_builder: ?*SourceMap.SourceMapBuilder = null,
    /// dev+split (RFC_LAZY_DEV_MODULE_HMR PR-1): 이 청크에 포함된 모듈들의
    /// per-module HMR code. `dev_mode and collect_module_codes` 일 때만 채워진다.
    /// caller(bundler.zig)가 전체 청크에서 평탄화해 BundleResult.module_dev_codes
    /// 로 노출 → onRebuild 의 updates 계산에 사용. null 이면 미수집(production/비-dev).
    /// allocator 소유 — deinit 에서 freeAll.
    module_dev_codes: ?[]const types.ModuleDevCode = null,

    /// Licence comments for the file next to this one (`<path>.LEGAL.txt`).
    legal_text: ?[]const u8 = null,

    pub const Kind = enum { chunk, asset };

    /// Replace a table of borrowed paths with slices of one owned buffer.
    /// The table stays untouched if allocating the storage fails.
    pub fn packModuleIds(allocator: std.mem.Allocator, paths: [][]const u8) ![]u8 {
        var total: usize = 0;
        for (paths) |path| total = std.math.add(usize, total, path.len) catch return error.OutOfMemory;
        const storage = try allocator.alloc(u8, total);
        var offset: usize = 0;
        for (paths) |*path| {
            const destination = storage[offset..][0..path.len];
            @memcpy(destination, path.*);
            path.* = destination;
            offset += destination.len;
        }
        return storage;
    }

    pub fn deinit(self: OutputFile, allocator: std.mem.Allocator) void {
        if (self.compiler_output_program) |program| program.destroy();
        for (self.compiler_output_snippets) |program| program.destroy();
        if (self.compiler_output_snippets.len != 0) allocator.free(self.compiler_output_snippets);
        if (self.public_entry_facade) |facade| allocator.free(facade.source_path);
        allocator.free(self.path);
        allocator.free(self.contents);
        if (self.module_id_storage) |bytes| {
            allocator.free(bytes);
        } else {
            for (self.module_ids) |id| allocator.free(id);
        }
        if (self.module_ids.len > 0) allocator.free(self.module_ids);
        for (self.imports) |im| allocator.free(im);
        if (self.imports.len > 0) allocator.free(self.imports);
        for (self.stylesheets) |path| allocator.free(path);
        if (self.stylesheets.len > 0) allocator.free(self.stylesheets);
        for (self.exports) |ex| allocator.free(ex);
        if (self.exports.len > 0) allocator.free(self.exports);
        if (self.legal_text) |text| allocator.free(text);
        if (self.sourcemap) |sm| allocator.free(sm);
        if (self.sourcemap_builder) |sm| sm.destroy(allocator);
        if (self.module_dev_codes) |codes| types.ModuleDevCode.freeAll(codes, allocator);
    }

    /// eager (`sourcemap`) / lazy (`sourcemap_builder`) 두 분기의 sourcemap JSON
    /// 을 caller 소유 slice 로 통합 반환. caller 가 free 책임. NAPI / CLI / dev
    /// server 가 OutputFile 의 두 필드 분기를 각자 처리하지 않게 캡슐화.
    pub fn getSourceMapJSON(self: OutputFile, allocator: std.mem.Allocator) !?[]const u8 {
        if (self.sourcemap) |sm| return try allocator.dupe(u8, sm);
        if (self.sourcemap_builder) |b| return try b.generateJSONOwned(self.path);
        return null;
    }
};
