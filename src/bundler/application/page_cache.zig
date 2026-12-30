//! A page is bound to the ordered graph. An optional input record can
//! validate the observations that produced it before building another graph.
const std = @import("std");
const Graph = @import("../domain/graph/graph.zig").ModuleGraph;
pub const View = @import("../domain/cache/page_outputs.zig").View;
const Files = @import("../domain/cache/page_outputs.zig").Files;

const Hash = std.crypto.hash.sha2.Sha256;
const Signature = struct {
    h: Hash = Hash.init(.{}),
    buf: [1024]u8 = undefined,
    used: usize = 0,

    /// Most fields on an import edge are one byte or one word. Batch
    /// these tiny updates, but hash module bodies directly from the graph.
    fn feed(self: *Signature, data: []const u8) void {
        if (data.len > self.buf.len - self.used) {
            self.flush();
            if (data.len >= self.buf.len / 2) return self.h.update(data);
        }
        @memcpy(self.buf[self.used..][0..data.len], data);
        self.used += data.len;
    }

    fn flush(self: *Signature) void {
        if (self.used != 0) self.h.update(self.buf[0..self.used]);
        self.used = 0;
    }

    fn finish(self: *Signature) [32]u8 {
        self.flush();
        return self.h.finalResult();
    }

    fn bytes(self: *Signature, s: []const u8) void {
        self.number(s.len);
        self.feed(s);
    }

    fn number(self: *Signature, n: u64) void {
        self.feed(std.mem.asBytes(&n));
    }

    /// Hash the option values in declaration order. Slice boundaries and
    /// optional presence matter. Neither addresses nor struct padding do.
    /// Any new non-data option disables the shortcut when supplied.
    fn add(self: *Signature, value: anytype) error{Unsupported}!void {
        switch (@typeInfo(@TypeOf(value))) {
            .bool => self.feed(&.{@intFromBool(value)}),
            .int => self.number(value),
            .@"enum" => self.number(@backingInt(value)),
            .optional => {
                try self.add(value != null);
                if (value) |v| try self.add(v);
            },
            .@"struct" => |s| inline for (s.field_names) |name| try self.add(@field(value, name)),
            .pointer => |p| {
                if (p.size != .slice) return error.Unsupported;
                if (p.child == u8) return self.bytes(value);
                self.number(value.len);
                for (value) |item| try self.add(item);
            },
            else => return error.Unsupported,
        }
    }

    fn options(self: *Signature, opts: anytype) !void {
        @setEvalBranchQuota(30000);
        inline for (@typeInfo(@TypeOf(opts.*)).@"struct".field_names) |name| {
            // Only native page builds with the default host are eligible.
            // The destination is used by publication and the disabled metafile.
            // The prepared stylesheet directory is temporary. Its logical file
            // names and the actual bytes it supplied are in the graph below.
            if (comptime omit(name)) continue;
            try self.add(@field(opts, name));
        }
    }

    fn omit(comptime name: []const u8) bool {
        for (.{ "filesystem", "runtime", "disk_cache_dir", "outdir", "prepared_styles" }) |skip|
            if (std.mem.eql(u8, skip, name)) return true;
        return false;
    }
};

fn eligible(graph: *Graph, opts: anytype) bool {
    if (!opts.code_splitting or opts.format != .esm or opts.platform != .browser or
        opts.dev_mode or opts.preserve_modules or opts.lazy_compilation or opts.sourcemap.lazy or
        opts.sourcemap.debug_ids or opts.mf != null or opts.output.len != 0 or
        opts.plugins.len != 0 or opts.manual_chunks_resolver != null or opts.module_cache != null or
        opts.disk_module_cache != null or opts.disk_cache_dir == null or opts.inject.len != 0 or
        opts.metafile or opts.analyze or opts.mangle_report or opts.mangle_report_path != null or
        opts.polyfills.len != 0 or opts.runtime_polyfills != null or opts.run_before_main.len != 0 or
        opts.collect_module_codes or opts.skip_bundle_output or opts.skip_initial_output or
        graph.incremental_mode or
        graph.runtime.trace.categories != 0 or graph.runtime.flags.mem_profile or
        graph.runtime.flags.debug_synthetic_coverage or graph.runtime.flags.debug_symbol_coverage or
        @import("../domain/diagnostic_policy.zig").firstError(graph.diagnostics.items, .all) != null) return false;
    return true;
}

pub fn requestKey(graph: *Graph, opts: anytype, io: std.Io) ?[32]u8 {
    if (!eligible(graph, opts)) return null;
    var sig: Signature = .{};
    sig.bytes("zntc-page-inputs-v1");
    sig.number(graph.disk_compiler_build_id);
    sig.options(opts) catch return null;
    sig.add(graph.runtime.flags) catch return null;
    var styles = opts.prepared_styles;
    if (styles.base.len != 0) styles.base = "*";
    sig.add(styles) catch return null;
    const cwd = graph.filesystem.realpath(io, graph.allocator, ".") catch return null;
    defer graph.allocator.free(cwd);
    sig.bytes(cwd);
    return sig.finish();
}

pub fn key(graph: *Graph, opts: anytype) ?[32]u8 {
    if (!eligible(graph, opts)) return null;
    var sig: Signature = .{};
    sig.bytes("zntc-page-v1");
    sig.number(graph.disk_compiler_build_id);
    sig.options(opts) catch return null;
    sig.add(graph.runtime.flags) catch return null;
    sig.bytes(graph.entry_dir);
    sig.bytes(graph.project_root);
    sig.number(graph.moduleCount());
    // Discovery has renumbered all destinations. Include the ordered import
    // edges as well as the modules: two edges can swap targets while the set
    // of reachable paths and all their source bytes stay unchanged.
    var it = graph.modulesIterator();
    while (it.next()) |m| {
        if (m.source_from_plugin or m.glob_dirs.len != 0 or m.plugin_source_maps.len != 0) return null;
        sig.bytes(m.path);
        sig.bytes(m.source);
        sig.add(.{ m.index, m.module_type, m.loader, m.loader_explicit, m.def_format, m.exports_kind, m.wrap_kind, m.is_entry_point, m.is_external, m.is_disabled, m.disabled_throw_on_require, m.side_effects, m.side_effects_user_defined, m.is_module_field, m.prepared_path != null, m.asset_no_inline, m.asset_data != null }) catch return null;
        if (m.asset_data) |asset| {
            sig.bytes(asset.raw_content);
            sig.bytes(asset.output_name);
        }
        sig.number(m.import_records.len);
        for (m.import_records) |*record| {
            if (record.kind == .require_context) return null;
            // An unresolved worker has no entry. Its liveness and possible
            // diagnostic are decided only after shaking.
            if (record.kind == .worker and graph.worker_entries.items.len == 0) return null;
            sig.add(.{ record.specifier, record.kind, record.resolved, record.is_external, record.external_specifier, record.resolve_failed, record.mapped_target_missing, record.ts_elided, record.asset_path }) catch return null;
        }
    }
    return sig.finish();
}

/// Worker reachability and format depend on the shaken parent. Rebuild
/// these subgraphs so they contribute fresh watch inputs, then bind each
/// live reference and every emitted worker file to the parent cache entry.
pub fn withWorkers(parent: [32]u8, graph: *Graph, urls: *const @import("worker.zig").WorkerMap, files: []const @import("../domain/emission/output_file.zig").OutputFile) ?[32]u8 {
    var sig: Signature = .{};
    sig.bytes("zntc-page-workers-v1");
    sig.bytes(&parent);
    sig.number(graph.worker_entries.items.len);
    for (graph.worker_entries.items) |entry| {
        const m = graph.getModule(entry.source_module) orelse return null;
        if (entry.record_index >= m.import_records.len) return null;
        const spec = m.import_records[entry.record_index].specifier;
        const url: ?[]const u8 = if (urls.getPtr(m.path)) |names| names.get(spec) else null;
        sig.add(.{ entry.source_module, entry.record_index, entry.resolved_path, url }) catch return null;
    }
    sig.number(files.len);
    for (files) |*file| {
        sig.bytes(file.path);
        sig.bytes(file.contents);
    }
    return sig.finish();
}

pub fn restore(binding: anytype, io: std.Io, a: std.mem.Allocator, id: [32]u8) ?View {
    const data = binding.loadBundle(io, a, id) orelse return null;
    return View.decode(data, a) catch {
        a.free(data);
        return null;
    };
}

pub fn remember(binding: anytype, io: std.Io, id: [32]u8, discovered: usize, result: anytype) bool {
    // Discovery diagnostics are rebuilt and snapshotted even on a hit. Later
    // stages append diagnostics, which the cached files alone cannot reproduce.
    if (result.getDiagnostics().len != discovered or result.hasErrors() or
        result.output.len != 0 or result.sourcemap != null or
        result.sourcemap_builder != null or result.outputs_by_format != null or
        result.rename_snapshot != null or result.module_dev_codes != null or result.module_delta) return false;
    const files: Files = .{ .chunks = result.outputs orelse return false, .assets = result.asset_outputs };
    binding.storeBundle(io, id, files);
    return true;
}

// Exercise the private signature encoder, including the boundary between two fields.
test "page signature distinguishes edge order, string boundaries and absent options" {
    const Row = struct { specifier: []const u8, target: []const u8, alias: ?[]const u8 = null };
    const first: Row = .{ .specifier = "a", .target = "bc" };
    const second: Row = .{ .specifier = "ab", .target = "c" };
    const empty: Row = .{ .specifier = "a", .target = "bc", .alias = "" };
    var a: Signature = .{};
    var b: Signature = .{};
    var c: Signature = .{};
    try a.add(.{ first, second });
    try b.add(.{ second, first });
    try c.add(.{ empty, second });
    const digest = a.finish();
    try std.testing.expect(!std.mem.eql(u8, &digest, &b.finish()));
    try std.testing.expect(!std.mem.eql(u8, &digest, &c.finish()));
}

// Exercise the private buffered encoder across exact and oversized writes.
test "page signature batches metadata without changing the hashed bytes" {
    var sig: Signature = .{};
    var direct = Hash.init(.{});
    var source: [4096]u8 = undefined;
    @memset(&source, 0xa3);
    for ([_]usize{ 0, 1, 8, 1015, 8, 1023, 4096, 31, 1 }) |len| {
        sig.feed(source[0..len]);
        direct.update(source[0..len]);
    }
    try std.testing.expectEqual(direct.finalResult(), sig.finish());
}
