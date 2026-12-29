//! Event-queue discovery scan workers for ModuleGraph.

const std = @import("std");
const types = @import("../types.zig");
const ModuleIndex = types.ModuleIndex;
const plugin_mod = @import("../../ports/plugin.zig");
const MpscChannel = @import("mpsc_channel.zig").MpscChannel;
const profile = @import("../../../profile.zig");
const Span = @import("../../../lexer/token.zig").Span;
const graph_mod = @import("graph.zig");
const parse = @import("parse_module.zig");
const ModuleGraph = graph_mod.ModuleGraph;
const graph_require_context = @import("require_context.zig");
const expandRequireContextRecords = graph_require_context.expandRecords;

/// resolve 결과를 저장하는 구조체. scanWorker가 기록, 메인 스레드가 적용.
pub const ResolveOutput = struct {
    resolved: ?plugin_mod.ResolvedModule = null,
    is_error: bool = false,
    /// 실패가 `--alias`/`--fallback` 대상 해석 실패였다 (#4606).
    mapped_target_missing: bool = false,
    skipped: bool = false,
};

/// 이벤트 큐 기반 스캔 결과. 워커가 채널로 전송, 메인이 수신.
pub const ScanResult = struct {
    module_idx: ModuleIndex,
    resolve_outputs: []ResolveOutput,
};

/// Event-queue scan worker: parse and resolve, then send the result to the channel.
/// It does not mutate graph topology, so the main thread remains the sole writer.
pub fn scanWorker(self: *ModuleGraph, io: std.Io, idx: ModuleIndex, channel: *MpscChannel(ScanResult)) void {
    channel.send(io, self.scanModule(io, idx));
}

/// 한 워커가 연속 인덱스 구간 [lo, hi) 를 순차 scan 해 모듈당 ScanResult 를 send 한다.
/// 0.16 std.Io.Group 의 per-task dispatch 비용(태스크당 힙alloc + 전역 mutex + condSignal)
/// 을 amortize 하기 위해 build_flow 가 모듈당 group.async 대신 청크 단위로 호출한다(#4007).
/// **불변식**: [lo, hi) 는 호출자(메인 스레드)가 단일스레드로 .state!=.ready 임을 검증한
/// 연속 구간이다 — 워커는 .state 를 읽지 않으므로 applyScanResult(메인) 와 race 없음.
/// 모듈당 결과를 개별 send 하므로 recv/applyScanResult/inflight 회계는 per-module 그대로.
pub fn scanRangeWorker(self: *ModuleGraph, io: std.Io, lo: usize, hi: usize, channel: *MpscChannel(ScanResult)) void {
    var scratch: parse.Scratch = .{};
    defer scratch.deinit(self.allocator);
    scanRange(self, io, channel, &scratch, lo, hi);
}

fn scanRange(self: *ModuleGraph, io: std.Io, channel: *MpscChannel(ScanResult), scratch: *parse.Scratch, lo: usize, hi: usize) void {
    for (lo..hi) |i| channel.send(io, scanWithScratch(self, io, .fromUsize(i), scratch));
}

/// Workers can take more modules as soon as they finish parsing a group.
/// The graph owner publishes only contiguous runs of unscanned modules.
/// A single interval is enough for consecutive appends and never retains
/// pointers into the graph. No thread waits for a future submission.
pub const PendingScans = struct {
    const Range = struct { lo: usize, hi: usize };
    const batch_size = 4;

    mutex: @import("../../../util/spin_lock.zig").SpinLock = .{},
    next: usize = 0,
    end: usize = 0,
    active: usize = 0,

    /// Reserve workers while holding the lock. The caller must start them
    /// after unlocking since Group.async may execute the entire task inline.
    /// A gap can contain ready modules. Dispatch that run independently.
    pub fn submit(self: *PendingScans, lo: usize, hi: usize, limit: usize) ?usize {
        std.debug.assert(lo < hi and limit > 0);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.next == self.end) {
            self.next = lo;
        } else if (lo != self.end) return null;
        self.end = hi;
        const count = @min(limit - self.active, hi - lo);
        self.active += count;
        return count;
    }

    fn take(self: *PendingScans) ?Range {
        self.mutex.lock();
        defer self.mutex.unlock();
        // Retire under the same lock as submit. New work either has a
        // worker here to take it or reserves a replacement in submit.
        if (self.next == self.end) {
            self.active -= 1;
            return null;
        }
        const lo = self.next;
        self.next += @min(batch_size, self.end - lo);
        return .{ .lo = lo, .hi = self.next };
    }

    pub fn run(self: *PendingScans, graph: *ModuleGraph, io: std.Io, channel: *MpscChannel(ScanResult)) void {
        var scratch: parse.Scratch = .{};
        defer scratch.deinit(graph.allocator);
        while (self.take()) |range| scanRange(graph, io, channel, &scratch, range.lo, range.hi);
    }
};

test "pending scans extend a busy range, skip holes and restart after retirement" {
    const expect = std.testing.expect;
    var pending: PendingScans = .{};
    try expect(pending.submit(3, 10, 2).? == 2);
    try expect(pending.submit(10, 12, 2).? == 0);
    try expect(pending.submit(14, 20, 2) == null);
    var expected: usize = 3;
    // One worker can drain every range before the second worker starts.
    while (pending.take()) |part| {
        try expect(part.lo == expected and part.hi > part.lo and part.hi <= 12);
        expected = part.hi;
    }
    try expect(expected == 12 and pending.active == 1);
    try expect(pending.submit(20, 21, 2).? == 1);
    const last = pending.take().?;
    try expect(last.lo == 20 and last.hi == 21);
    try expect(pending.take() == null);
    try expect(pending.take() == null);
    try expect(pending.active == 0);
    try expect(pending.submit(30, 33, 2).? == 2);
    try expect(pending.take().?.lo == 30);
    try expect(pending.take() == null);
    try expect(pending.take() == null);
}

pub fn scanModuleRangeSequential(self: *ModuleGraph, io: std.Io, start: usize, end: usize) !usize {
    var scratch: parse.Scratch = .{};
    defer scratch.deinit(self.allocator);
    var i = start;
    while (i < end) : (i += 1) {
        const m = self.modules.at(i);
        if (m.state == .ready) continue;
        const result = scanWithScratch(self, io, .fromUsize(i), &scratch);
        try self.applyScanResult(io, result);
    }
    return end;
}

pub fn applyScanResult(self: *ModuleGraph, io: std.Io, result: ScanResult) !void {
    var apply_scope = profile.begin(.graph_discover_apply);
    defer apply_scope.end();
    defer if (result.resolve_outputs.len > 0) self.allocator.free(result.resolve_outputs);

    const mod_idx = @backingInt(result.module_idx);
    const mod_ptr = self.modules.at(mod_idx);
    // scanWithScratch에서 resolve 전에 package.json을 반영했다. 여기서는 그래프만 갱신한다.
    mod_ptr.state = .ready;
    mod_ptr.is_scanned = true;

    const records = mod_ptr.import_records;
    const resolves = result.resolve_outputs;

    // SegmentedList (#1779 PR #3) appends do not invalidate existing pointers,
    // so *Module pointers held by inflight workers remain valid. The old
    // ArrayList-era drain/realloc path is no longer needed.
    for (records, 0..) |record, rec_i| {
        if (rec_i < resolves.len) {
            // Workers resolve paths independently of demand, including
            // missing imports which must still be diagnosed. Decide whether
            // to link here, with the latest requests and a single owner.
            if (!resolves[rec_i].is_error and
                (resolves[rec_i].skipped or !self.shouldLinkResolvedRecordForModule(mod_idx, rec_i, record)))
            {
                self.markRecordLazyResolved(mod_idx, rec_i);
                if (resolves[rec_i].resolved) |resolved| self.discardResolvedModule(resolved);
                continue;
            }
            self.modules.at(mod_idx).import_records[rec_i].mapped_target_missing = resolves[rec_i].mapped_target_missing;
            try self.applyResolveResult(io, mod_idx, rec_i, record, resolves[rec_i].resolved, resolves[rec_i].is_error);
        }
    }
    if (self.hasDeferredRequestedImports(mod_idx)) {
        try self.resolveModuleImports(io, result.module_idx);
    }
    // Register require.context matches as graph dependencies (#1579 Phase 4).
    try self.applyContextDepResults(io, mod_idx);
}

pub fn scanModule(self: *ModuleGraph, io: std.Io, idx: ModuleIndex) ScanResult {
    return scanWithScratch(self, io, idx, null);
}

fn scanWithScratch(self: *ModuleGraph, io: std.Io, idx: ModuleIndex, scratch: ?*parse.Scratch) ScanResult {
    var scope = profile.begin(.graph_discover_scan_worker);
    defer scope.end();

    {
        var parse_scope = profile.begin(.graph_discover_scan_worker_parse);
        defer parse_scope.end();
        parse.parseModuleWithScratch(self, io, idx, scratch);
    }

    const mod_idx = @backingInt(idx);
    if (mod_idx >= self.modules.count()) {
        return .{ .module_idx = idx, .resolve_outputs = &.{} };
    }

    const mod_ptr = self.modules.at(mod_idx);
    self.applySideEffectsFromPackageJson(io, mod_ptr);
    if (mod_ptr.import_records.len == 0) {
        return .{ .module_idx = idx, .resolve_outputs = &.{} };
    }

    const module_path = mod_ptr.path;
    const source_dir = mod_ptr.sourceDir();

    const plugin_runner: ?plugin_mod.PluginRunner = self.pluginRunnerWithBuiltins();

    // require.context: plugin 으로 matches 주입 + context_expansion_deps 로 수집 (#1579 Phase 4).
    // import_records 는 건드리지 않으므로 len 변화 없음.
    expandRequireContextRecords(self, io, mod_idx);

    const records = mod_ptr.import_records;
    var results = self.allocator.alloc(ResolveOutput, records.len) catch {
        self.addDiag(.resolve_error, .@"error", module_path, Span.EMPTY, .resolve, "Out of memory allocating resolve results", null);
        return .{ .module_idx = idx, .resolve_outputs = &.{} };
    };
    for (results) |*r| r.* = .{};

    {
        var resolve_scope = profile.begin(.graph_discover_scan_worker_resolve);
        defer resolve_scope.end();

        for (records, 0..) |record, rec_i| {
            if (record.kind == .require_context) {
                results[rec_i].skipped = true;
                continue;
            }
            if (record.resolved != .none or record.is_external) {
                results[rec_i].skipped = true;
                continue;
            }

            if (plugin_runner) |runner| {
                if (self.shouldRunResolveId(record.specifier)) {
                    // this.resolve (PR4): resolveId hook 에 ResolveCache 전달.
                    // this.emitFile (PR5): resolveId hook 에 EmitStore 전달.
                    var hook_ctx: plugin_mod.HookContext = .{ .resolve_cache = @ptrCast(self.resolve_cache), .emit_store = self.emit_store };
                    const resolve_result = runner.runResolveId(record.specifier, module_path, self.allocator, &hook_ctx) catch |err| switch (err) {
                        error.PluginFailed, error.LoweringFailed => {
                            self.addPluginFailureDiag(hook_ctx.failure, module_path, record.span, .resolve);
                            results[rec_i] = .{ .is_error = true };
                            continue;
                        },
                        error.OutOfMemory => {
                            self.addDiag(.resolve_error, .@"error", module_path, record.span, .resolve, "Out of memory during resolve", record.specifier);
                            continue;
                        },
                    };
                    if (resolve_result) |plugin_result| {
                        // PR resolve interning: plugin path → cache.path_pool 로 옮김 (caller borrow 일관).
                        const interned = self.resolve_cache.internPluginResult(io, plugin_result) catch |err| {
                            self.addDiag(.resolve_error, .@"error", module_path, record.span, .resolve, @errorName(err), record.specifier);
                            continue;
                        };
                        results[rec_i] = .{ .resolved = interned, .is_error = false };
                        continue;
                    }
                }
            }

            const resolved = self.resolve_cache.resolveThreadSafe(
                io,
                source_dir,
                record.specifier,
                record.kind,
            ) catch |err| switch (err) {
                error.ModuleNotFound, error.MappedTargetNotFound => {
                    results[rec_i] = .{
                        .is_error = true,
                        .mapped_target_missing = err == error.MappedTargetNotFound,
                    };
                    continue;
                },
                error.OutOfMemory => {
                    self.addDiag(.resolve_error, .@"error", module_path, record.span, .resolve, "Out of memory during resolve", record.specifier);
                    continue;
                },
            };
            results[rec_i] = .{ .resolved = resolved };
        }
    }

    return .{ .module_idx = idx, .resolve_outputs = results };
}
