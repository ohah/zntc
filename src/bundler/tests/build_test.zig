const std = @import("std");
const compat = @import("../../transformer/transformer.zig").TransformOptions.compat;
const linkAndLowerLegacyOwned = application.linkAndLowerLegacyOwned;
const types = @import("../domain/types.zig");
const fs = @import("../ports/filesystem.zig");
const BundlerDiagnostic = types.BundlerDiagnostic;
const ModuleGraph = @import("../domain/graph/graph.zig").ModuleGraph;
const ResolveCache = @import("../domain/dependency/resolve_cache.zig").ResolveCache;
const EmitOptions = @import("../domain/emission/emitter.zig").EmitOptions;
const Linker = @import("../domain/linking/linker.zig").Linker;
const module_store = @import("../domain/graph/module_store.zig");
const runtime_polyfills = @import("../domain/graph/polyfill_plan.zig");
const diagnosticSpanBelongsToSource = @import("../ports/diagnostic.zig").diagnosticSpanBelongsToSource;
const application = @import("../application/phases.zig");
const Bundler = @import("../composition.zig").Bundler;
const BundleOptions = @import("../composition.zig").BundleOptions;
const BundleResult = @import("../application/build.zig").BundleResult;
const ModuleCache = @import("../ports/module_cache.zig").ModuleCache;
const copyDiagnostics = @import("../application/build.zig").copyDiagnostics;

test "unsupported loop publication returns typed errors before bundle results" {
    const helpers = @import("test_helpers.zig");
    const cases = .{
        .{ "for(let index=0;index<2;index++){eval('index=9')}", error.LoopDynamicScope, true },
        .{ "class Parent{};class Child extends eval('Parent'){}", error.ClassHeritageEval, true },
        .{ "function* run(){for(var i=0;i<2;i++){class Cell{}yield 0;use(()=>Cell)}}run();", error.GeneratorNativeLexicalResume, false },
        .{ "function* run(){for(let i=0;i<2;i++){use(()=>i);for(let i=4;i<6;i++){yield 0;use(()=>i)}}}run();", error.GeneratorNativeLexicalNesting, false },
    };
    inline for (cases) |case| {
        inline for (.{ false, true }) |worker| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const entry_name = if (worker) "entry.mjs" else "entry.cjs";
            try helpers.writeFile(tmp.dir, entry_name, if (worker)
                "new Worker(new URL('./good-worker.cjs', import.meta.url));new Worker(new URL('./worker.cjs', import.meta.url));"
            else
                case[0]);
            if (worker) {
                try helpers.writeFile(tmp.dir, "good-worker.cjs", "console.log('completed worker output');");
                try helpers.writeFile(tmp.dir, "worker.cjs", case[0]);
            }
            const entry = try helpers.absPath(&tmp, entry_name);
            defer std.testing.allocator.free(entry);
            var unsupported = compat.fromESTarget(if (case[2]) .es5 else .es2015);
            unsupported.generator = true;
            const options: BundleOptions = .{
                .entry_points = &.{entry},
                .format = .cjs,
                .unsupported = unsupported,
            };
            var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
            defer cache.deinit();
            var graph = ModuleGraph.init(std.testing.allocator, &cache);
            defer graph.deinit();
            var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
            defer bundler.deinit();
            // No BundleResult (including an empty or partially emitted output) may
            // escape to a caller's write:true filesystem publication path.
            if (bundler.bundle(std.testing.io)) |result| {
                defer result.deinit(std.testing.allocator);
                std.debug.print("unexpected loop publication case={s} worker={} entry={s} output_bytes={d}\n", .{ @errorName(case[1]), worker, entry_name, result.output.len });
                if (result.diagnostics) |diagnostics| for (diagnostics) |diagnostic| {
                    std.debug.print("  code={s} message={s} file={s}\n", .{ @tagName(diagnostic.code), diagnostic.message, diagnostic.file_path });
                };
                return error.TestExpectedError;
            } else |err| {
                try std.testing.expectEqual(case[1], err);
            }
            if (worker) {
                // bundle consumes this exact ordered ledger: the first worker
                // output is already owned when the second worker aborts. The
                // testing allocator checks the abort-path output cleanup.
                const expected_paths = [_][]const u8{ "good-worker.cjs", "worker.cjs" };
                var unique_paths: std.StringHashMapUnmanaged(void) = .empty;
                defer unique_paths.deinit(std.testing.allocator);
                for (graph.worker_entries.items) |worker_entry| {
                    const source = graph.getModule(worker_entry.source_module) orelse return error.MissingWorkerSource;
                    try std.testing.expect(worker_entry.record_index < source.import_records.len);
                    const record = source.import_records[worker_entry.record_index];
                    try std.testing.expectEqual(types.ImportKind.worker, record.kind);
                    try std.testing.expectEqualStrings(std.fs.path.basename(worker_entry.resolved_path), std.fs.path.basename(record.specifier));
                    if (unique_paths.contains(worker_entry.resolved_path)) continue;
                    // Discovery/prepass may replay the same edge. The build
                    // loop deduplicates exact resolved paths in first-seen order.
                    try std.testing.expect(unique_paths.count() < expected_paths.len);
                    try std.testing.expectEqualStrings(expected_paths[unique_paths.count()], std.fs.path.basename(worker_entry.resolved_path));
                    try unique_paths.put(std.testing.allocator, worker_entry.resolved_path, {});
                }
                try std.testing.expectEqual(@as(usize, 2), unique_paths.count());
            }
        }
    }
}

test "fatal worker parser publication preserves isolated source diagnostics and skips invalid output" {
    const helpers = @import("test_helpers.zig");
    const bad_source = "// isolated worker source\nconst broken = ;\n";
    inline for (.{ false, true }) |dependency| {
        inline for (.{ false, true }) |module_worker| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const source = try std.fmt.allocPrint(std.testing.allocator, "new Worker(new URL('./good.mjs',import.meta.url));new Worker(new URL('./bad.mjs',import.meta.url){s});new Worker(new URL('./bad.mjs',import.meta.url){s});", .{ if (module_worker) ",{type:'module'}" else "", if (module_worker) ",{type:'module'}" else "" });
            defer std.testing.allocator.free(source);
            try helpers.writeFile(tmp.dir, "entry.mjs", source);
            try helpers.writeFile(tmp.dir, "good.mjs", "console.log(42);");
            try helpers.writeFile(tmp.dir, "bad.mjs", if (dependency) "import './broken.mjs';console.log(43);" else bad_source);
            if (dependency) try helpers.writeFile(tmp.dir, "broken.mjs", bad_source);
            const entry = try helpers.absPath(&tmp, "entry.mjs");
            defer std.testing.allocator.free(entry);
            var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm });
            defer bundler.deinit();
            const result = try bundler.bundle(std.testing.io);
            defer result.deinit(std.testing.allocator);
            try std.testing.expect(result.hasErrors());
            var parser_count: usize = 0;
            const diagnostics = result.diagnostics orelse return error.MissingWorkerParserDiagnostic;
            const offsets = try @import("../../lexer/scanner.zig").Scanner.computeLineOffsets(std.testing.allocator, bad_source);
            defer std.testing.allocator.free(offsets);
            const info: @import("../../rich_diagnostic.zig").SourceInfo = .{ .source = bad_source, .line_offsets = offsets };
            for (diagnostics, 0..) |diagnostic, index| {
                if (diagnostic.code != .parse_error) continue;
                parser_count += 1;
                try std.testing.expectEqualStrings(if (dependency) "broken.mjs" else "bad.mjs", std.fs.path.basename(diagnostic.file_path));
                try std.testing.expect(diagnostic.message.len > 0);
                const span = diagnostic.span orelse return error.MissingWorkerParserSpan;
                try std.testing.expect(diagnosticSpanBelongsToSource(span, bad_source.len));
                const location = info.getLineColumn(span.start);
                try std.testing.expectEqual(@as(?u32, location.line + 1), diagnostic.line);
                try std.testing.expectEqual(@as(?u32, location.column), diagnostic.column);
                for (diagnostics[0..index]) |previous| {
                    try std.testing.expect(!(previous.code == diagnostic.code and
                        std.meta.eql(previous.span, diagnostic.span) and
                        std.mem.eql(u8, previous.message, diagnostic.message) and
                        std.mem.eql(u8, previous.file_path, diagnostic.file_path)));
                }
            }
            try std.testing.expect(parser_count > 0);
            const outputs = result.asset_outputs orelse return error.MissingGoodWorkerOutput;
            try std.testing.expectEqual(@as(usize, 1), outputs.len);
            try std.testing.expect(std.mem.startsWith(u8, outputs[0].path, "good-"));
            try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "42") != null);
        }
    }
}

test "a failed build describes its errors with file, line and column" {
    const helpers = @import("test_helpers.zig");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "import './broken.mjs';\n  import './ghost.mjs';\n");
    try helpers.writeFile(tmp.dir, "broken.mjs", "const ok = 1;\n  const = 2;\n");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer a.free(entry);
    const broken = try helpers.absPath(&tmp, "broken.mjs");
    defer a.free(broken);
    var bundler = Bundler.init(a, .{ .entry_points = &.{entry}, .format = .esm });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(a);
    const text = try @import("../application/report.zig").text(a, &result);
    defer a.free(text);
    const syntax = try std.fmt.allocPrint(a, "{s}:2:9: Binding pattern expected", .{broken});
    defer a.free(syntax);
    const missing = try std.fmt.allocPrint(a, "{s}:2:10: Cannot resolve module (./ghost.mjs)", .{entry});
    defer a.free(missing);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var found: usize = 0;
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, syntax) or std.mem.eql(u8, line, missing)) found += 1;
    }
    try std.testing.expectEqual(2, found);
}

test "worker parser diagnostics match ordinary source policy" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |recoverable| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url));");
        try helpers.writeFile(tmp.dir, "worker.mjs", if (recoverable) "function run(value=1){'use strict';return value;}console.log(42);" else "console.log(42);");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        const worker_entry = try helpers.absPath(&tmp, "worker.mjs");
        defer std.testing.allocator.free(worker_entry);
        var ordinary = Bundler.init(std.testing.allocator, .{ .entry_points = &.{worker_entry}, .format = .esm });
        defer ordinary.deinit();
        const ordinary_result = try ordinary.bundle(std.testing.io);
        defer ordinary_result.deinit(std.testing.allocator);
        try std.testing.expectEqual(recoverable, ordinary_result.hasErrors());
        try std.testing.expectEqual(ordinary_result.hasErrors(), result.hasErrors());
        const parsed = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", "--check", worker_entry } });
        defer std.testing.allocator.free(parsed.stdout);
        defer std.testing.allocator.free(parsed.stderr);
        try std.testing.expect(parsed.term == .exited);
        try std.testing.expectEqual(!recoverable, parsed.term.exited == 0);
        if (recoverable) {
            try std.testing.expect(result.asset_outputs == null);
            const diagnostics = result.diagnostics orelse return error.MissingWorkerParserDiagnostic;
            try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
            try std.testing.expectEqual(BundlerDiagnostic.ErrorCode.parse_error, diagnostics[0].code);
            try std.testing.expect(std.mem.endsWith(u8, diagnostics[0].file_path, "worker.mjs"));
            continue;
        }
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "42") != null);
    }
}

test "worker parser captured locations reject mismatched spans and out of bounds metadata" {
    var cache = ResolveCache.init(std.testing.allocator, .{
        .inputs = @import("test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    const location: BundlerDiagnostic.CapturedLocation = .{ .span = .{ .start = 2, .end = 3 }, .source_length = 9, .line = 2, .column = 1 };
    for (0..4) |poison| {
        var diagnostic: BundlerDiagnostic = .{ .code = .parse_error, .severity = .@"error", .message = "bad", .file_path = "/isolated/worker.mjs", .span = location.span, .step = .parse, .captured_location = location };
        switch (poison) {
            1 => diagnostic.captured_location.?.span.start = 1,
            2 => diagnostic.captured_location.?.source_length = 1,
            3 => diagnostic.captured_location.?.line = 0,
            else => {},
        }
        var destination: [1]BundleResult.OwnedDiagnostic = undefined;
        var filled: usize = 0;
        try copyDiagnostics(std.testing.allocator, &destination, &.{diagnostic}, &filled, &graph);
        defer std.testing.allocator.free(destination[0].message);
        defer std.testing.allocator.free(destination[0].file_path);
        try std.testing.expectEqual(@as(usize, 1), filled);
        if (poison == 0) {
            try std.testing.expectEqualDeep(@as(?@import("../../lexer/token.zig").Span, location.span), destination[0].span);
            try std.testing.expectEqual(@as(?u32, 2), destination[0].line);
            try std.testing.expectEqual(@as(?u32, 1), destination[0].column);
        } else {
            try std.testing.expect(destination[0].span == null);
            try std.testing.expect(destination[0].line == null);
            try std.testing.expect(destination[0].column == null);
        }
    }
}

fn checkWorkerParserDiagnosticFinalCopy(allocator: std.mem.Allocator) !void {
    var cache = ResolveCache.init(allocator, .{
        .inputs = @import("test_helpers.zig").inputs,
    });
    defer cache.deinit();
    var graph = ModuleGraph.init(allocator, &cache);
    defer graph.deinit();
    const message = [_]u8{ 'b', 'a', 'd' };
    const file_path = [_]u8{ 'w', '.', 'j', 's' };
    const suggestion = [_]u8{ 'f', 'i', 'x' };
    const location: BundlerDiagnostic.CapturedLocation = .{ .span = .{ .start = 3, .end = 4 }, .source_length = 9, .line = 2, .column = 1 };
    const diagnostic: BundlerDiagnostic = .{
        .code = .parse_error,
        .severity = .@"error",
        .message = &message,
        .file_path = &file_path,
        .suggestion = &suggestion,
        .span = location.span,
        .step = .parse,
        .captured_location = location,
    };
    const sources = [_]BundlerDiagnostic{ diagnostic, diagnostic };
    var destination: [2]BundleResult.OwnedDiagnostic = undefined;
    var filled: usize = 0;
    // Exactly the BundleResult caller's prefix ownership on success or OOM.
    defer for (destination[0..filled]) |owned| {
        allocator.free(owned.message);
        allocator.free(owned.file_path);
        if (owned.suggestion) |text| allocator.free(text);
    };
    copyDiagnostics(allocator, &destination, &sources, &filled, &graph) catch |err| {
        try std.testing.expect(filled < sources.len);
        try std.testing.expectEqualStrings("bad", &message);
        try std.testing.expectEqualStrings("w.js", &file_path);
        try std.testing.expectEqualStrings("fix", &suggestion);
        try std.testing.expectEqualDeep(@as(?BundlerDiagnostic.CapturedLocation, location), sources[0].captured_location);
        return err;
    };
    try std.testing.expectEqual(@as(usize, 2), filled);
    for (destination) |owned| {
        try std.testing.expect(owned.message.ptr != message[0..].ptr);
        try std.testing.expect(owned.file_path.ptr != file_path[0..].ptr);
        try std.testing.expect(owned.suggestion.?.ptr != suggestion[0..].ptr);
        try std.testing.expectEqualStrings("bad", owned.message);
        try std.testing.expectEqualStrings("w.js", owned.file_path);
        try std.testing.expectEqualStrings("fix", owned.suggestion.?);
        try std.testing.expectEqualDeep(@as(?@import("../../lexer/token.zig").Span, location.span), owned.span);
        try std.testing.expectEqual(@as(?u32, location.line), owned.line);
        try std.testing.expectEqual(@as(?u32, location.column), owned.column);
    }
    try std.testing.expect(destination[0].message.ptr != destination[1].message.ptr);
    try std.testing.expectEqualStrings("bad", &message);
    try std.testing.expectEqualStrings("w.js", &file_path);
    try std.testing.expectEqualStrings("fix", &suggestion);
    try std.testing.expectEqualDeep(@as(?BundlerDiagnostic.CapturedLocation, location), sources[1].captured_location);
}

test "worker parser diagnostic final copy releases every partial allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkWorkerParserDiagnosticFinalCopy, .{});
}

test "legacy lexical TDZ module identity rejects ten crossed receipts and cleans a failed linker transfer" {
    const helpers = @import("test_helpers.zig");
    const Identity = @import("../domain/graph/legacy_module_identity.zig");
    const Capture = Identity.Capture;
    const Graph = ModuleGraph;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "import{value}from'./dep.mjs';console.log(value);");
    try helpers.writeFile(tmp.dir, "dep.mjs", "export const meta=import.meta;export let value=42;");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    const dep = try helpers.absPath(&tmp, "dep.mjs");
    defer std.testing.allocator.free(dep);
    const options: BundleOptions = .{ .entry_points = &.{entry}, .platform = .node, .format = .esm, .preserve_modules = true, .unsupported = @import("../../transformer/compat.zig").fromESTarget(.es5) };
    var cache = Bundler.initResolveCacheFromOptions(std.testing.allocator, options);
    defer cache.deinit();
    var graph = Graph.init(std.testing.allocator, &cache);
    defer graph.deinit();
    var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
    defer bundler.deinit();
    graph.preserve_modules = true;
    graph.transform_options_base = bundler.buildTransformOptionsBase(.esm);
    try graph.build(std.testing.io, &.{entry});
    var initial = try linkAndLowerLegacyOwned(Linker.initWithGlobalIdentifiers(std.testing.allocator, &graph, .esm, &.{}));
    defer initial.deinit();
    const module = graph.moduleAtMut(graph.path_to_module.get(dep).?).?;
    const foreign = graph.getModule(graph.path_to_module.get(entry).?).?;
    try Identity.validate(module);
    const original = module.legacy_module_identity.?;
    const altered = try module.parse_arena.?.allocator().dupe(Capture, original.captures.items);
    for (0..10) |attack| {
        var changed = original;
        @memcpy(altered, original.captures.items);
        changed.captures = .fromOwnedSlice(altered);
        switch (attack) {
            0 => changed.owner = .unassigned,
            1 => changed.module = foreign,
            2 => changed.symbol = .none,
            3 => changed.binding = original.declaration,
            4 => changed.declaration = original.prefix,
            5 => changed.prefix = original.declaration,
            6 => changed.scope = .none,
            7 => changed.captures.items[0].meta = .none,
            8 => changed.captures.items[0].read = .none,
            9 => changed.captures.items[0].write = original.binding,
            else => unreachable,
        }
        module.legacy_module_identity = changed;
        try std.testing.expectError(error.InvalidLexicalModuleIdentity, Identity.validate(module));
        module.legacy_module_identity = original;
        try Identity.validate(module);
    }
    // Keep the installed graph: a second Bundler build intentionally replaces
    // Source state, so it cannot serve as a receipt-poisoned abort fixture.
    // Execute the same populated Linker -> production lower transfer boundary
    // as Bundle's pre-optional ownership block, with no graph reconstruction.
    var broken = original;
    broken.owner = .unassigned;
    module.legacy_module_identity = broken;
    try std.testing.expectError(error.InvalidLexicalModuleIdentity, linkAndLowerLegacyOwned(Linker.initWithGlobalIdentifiers(std.testing.allocator, &graph, .esm, &.{})));
    module.legacy_module_identity = original;
    try Identity.validate(module);
    var restored = try linkAndLowerLegacyOwned(Linker.initWithGlobalIdentifiers(std.testing.allocator, &graph, .esm, &.{}));
    defer restored.deinit();
}

test "worker uses actual parent resolver extension priority" {
    const helpers = @import("test_helpers.zig");
    const cases = .{
        .{ @as([]const []const u8, &.{ ".js", ".ts" }), "selected-js" },
        .{ @as([]const []const u8, &.{ ".ts", ".js" }), "selected-ts" },
        .{ @as([]const []const u8, &.{}), "selected-ts" },
        .{ @as([]const []const u8, &.{".js"}), "selected-js" },
        .{ @as([]const []const u8, &.{ ".native.js", ".js" }), "selected-native" },
    };
    inline for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import {value} from './select';self.postMessage(value);");
        try helpers.writeFile(tmp.dir, "select.js", "export const value='selected-js';");
        try helpers.writeFile(tmp.dir, "select.ts", "export const value='selected-ts';");
        try helpers.writeFile(tmp.dir, "select.native.js", "export const value='selected-native';");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        // Deliberately differ from BundleOptions: the injected live cache owns
        // resolution, not a reconstructed copy of the options.
        const options: BundleOptions = .{ .entry_points = &.{entry}, .format = .esm, .resolve_extensions = &.{".ts"} };
        var cache = ResolveCache.init(std.testing.allocator, .{ .inputs = @import("test_helpers.zig").inputs, .resolve_extensions = case[0] });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, case[1]) != null);
    }
}

test "worker includes inject side effect root in its own graph" {
    const helpers = @import("test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
    try helpers.writeFile(tmp.dir, "worker.mjs", "self.postMessage(globalThis.injectToken);");
    try helpers.writeFile(tmp.dir, "inject.mjs", "globalThis.injectToken=41;globalThis.injectCount=(globalThis.injectCount||0)+1;");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    const inject = try helpers.absPath(&tmp, "inject.mjs");
    defer std.testing.allocator.free(inject);
    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .inject = &.{inject} });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "injectCount") != null);
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "injectCount") != null);
}

test "worker subbuild follows retained parent import records" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |live| {
        inline for (.{ false, true }) |shake| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try helpers.writeFile(tmp.dir, "entry.mjs", if (live) "import {keep,unused} from './dep.mjs';console.log(keep);unused();" else "import {keep} from './dep.mjs';console.log(keep);");
            try helpers.writeFile(tmp.dir, "dep.mjs", "export const keep=42;export function unused(){return new Worker(new URL('./broken-worker.mjs',import.meta.url),{type:'module'});}");
            try helpers.writeFile(tmp.dir, "broken-worker.mjs", "const broken=;\n");
            const entry = try helpers.absPath(&tmp, "entry.mjs");
            defer std.testing.allocator.free(entry);
            var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .tree_shaking = shake });
            defer bundler.deinit();
            const result = try bundler.bundle(std.testing.io);
            defer result.deinit(std.testing.allocator);
            try std.testing.expectEqual(live or !shake, result.hasErrors());
            if (!live and shake) {
                try std.testing.expect(result.asset_outputs == null or result.asset_outputs.?.len == 0);
                try std.testing.expect(std.mem.indexOf(u8, result.output, "42") != null);
            }
        }
    }
}

test "dead classic worker does not downgrade live module worker" {
    const helpers = @import("test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "import {keep} from './dep.mjs';console.log(keep);new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
    try helpers.writeFile(tmp.dir, "dep.mjs", "export const keep=42;export function unused(){return new Worker(new URL('./worker.mjs',import.meta.url));}");
    try helpers.writeFile(tmp.dir, "worker.mjs", "export const marker=42;self.postMessage(marker);");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "export") != null);
}

test "worker node paths retain actual parent block list veto" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |blocked| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import {value} from 'worker-parity-pkg';self.postMessage(value);");
        try helpers.writeFile(tmp.dir, "custom_modules/worker-parity-pkg/package.json", "{\"name\":\"worker-parity-pkg\",\"main\":\"index.js\"}");
        try helpers.writeFile(tmp.dir, "custom_modules/worker-parity-pkg/index.js", "export const value='custom-package-marker';");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const node_path = try helpers.absPath(&tmp, "custom_modules");
        defer std.testing.allocator.free(node_path);
        // The injected parent cache, not these deliberately empty options,
        // owns both fallback search and the final canonical-path veto.
        const options: BundleOptions = .{ .entry_points = &.{entry}, .format = .esm };
        var cache = ResolveCache.init(std.testing.allocator, .{ .inputs = @import("test_helpers.zig").inputs, .node_paths = &.{node_path}, .block_list = if (blocked) &.{"worker-parity-pkg"} else &.{} });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        if (blocked) {
            try std.testing.expect(result.hasErrors());
            try std.testing.expect(result.asset_outputs == null);
            const diagnostics = result.diagnostics orelse return error.MissingWorkerResolveDiagnostic;
            try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
            try std.testing.expectEqual(BundlerDiagnostic.ErrorCode.unresolved_import, diagnostics[0].code);
            try std.testing.expectEqualStrings("worker-parity-pkg", diagnostics[0].suggestion.?);
            try std.testing.expect(std.mem.endsWith(u8, diagnostics[0].file_path, "worker.mjs"));
            continue;
        }
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expectEqual(!blocked, std.mem.indexOf(u8, outputs[0].contents, "custom-package-marker") != null);
    }
}

test "worker registers explicit run before main roots" {
    const helpers = @import("test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
    try helpers.writeFile(tmp.dir, "worker.mjs", "self.postMessage(globalThis.beforeToken);");
    try helpers.writeFile(tmp.dir, "before.mjs", "globalThis.beforeToken=41;globalThis.beforeCount=(globalThis.beforeCount||0)+1;");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    const before = try helpers.absPath(&tmp, "before.mjs");
    defer std.testing.allocator.free(before);
    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .run_before_main = &.{before} });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "beforeCount") != null);
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "beforeCount") != null);
}

test "input port: a missing explicit polyfill blocks worker, assets and all JS but preserves watch inputs" {
    const helpers = @import("test_helpers.zig");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "import './style.css';new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
    try helpers.writeFile(tmp.dir, "worker.mjs", "self.postMessage(1);");
    try helpers.writeFile(tmp.dir, "style.css", ".marker { color: tomato }");
    try helpers.writeFile(tmp.dir, "first.js", "globalThis.marker = true;");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer a.free(entry);
    const first = try helpers.absPath(&tmp, "first.js");
    defer a.free(first);
    const missing = try helpers.absPath(&tmp, "missing.js");
    defer a.free(missing);
    for ([_]bool{ false, true }) |dev| {
        var bundler = Bundler.init(a, .{
            .entry_points = &.{entry},
            .polyfills = &.{ first, missing },
            .format = .esm,
            .dev_mode = dev,
            .collect_module_codes = dev,
            .reuse_renames = dev,
            .minify_whitespace = !dev,
            .metafile = true,
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(a);
        try std.testing.expect(@import("../application/publication.zig").hasBlockingError(&result));
        try std.testing.expectEqual(1, result.getDiagnostics().len);
        const diagnostic = result.getDiagnostics()[0];
        try std.testing.expectEqual(BundlerDiagnostic.ErrorCode.read_error, diagnostic.code);
        try std.testing.expect(diagnostic.blocks_output);
        try std.testing.expectEqualStrings(missing, diagnostic.file_path);
        try std.testing.expect(result.output.len == 0 and result.outputs.?.len == 0);
        try std.testing.expect(result.asset_outputs == null and result.metafile_json == null);
        try std.testing.expect(result.module_dev_codes == null and result.rename_snapshot == null);
        for ([_][]const u8{ entry, first, missing }) |expected| {
            for (result.module_paths.?) |path| {
                if (std.mem.eql(u8, expected, path)) break;
            } else return error.MissingWatchPath;
        }
    }
}

test "input port: aborted warm polyfill build cannot replay a consumed module from the store" {
    const helpers = @import("test_helpers.zig");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "const value = globalThis.token; console.log(value);");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer a.free(entry);
    const polyfill = try helpers.absPath(&tmp, "polyfill.js");
    defer a.free(polyfill);
    var store = module_store.PersistentModuleStore.init(a);
    defer store.deinit();
    // The entry's mtime never changes. Success warms the store, failure consumes
    // that entry, then recovery must reparse before normal cache hits can resume.
    for ([_]usize{ 1, 0, 1, 0 }, 0..) |expected_reparsed, step| {
        switch (step) {
            0, 2 => try helpers.writeFile(tmp.dir, "polyfill.js", "globalThis.token = 42;"),
            1 => try tmp.dir.deleteFile(std.testing.io, "polyfill.js"),
            else => {},
        }
        var bundler = Bundler.init(a, .{
            .entry_points = &.{entry},
            .polyfills = &.{polyfill},
            .format = .iife,
            .dev_mode = true,
            .module_store = &store,
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(a);
        try std.testing.expectEqual(expected_reparsed, result.reparsed_modules.?);
        try std.testing.expectEqual(step == 1, @import("../application/publication.zig").hasBlockingError(&result));
        if (step == 1) {
            try std.testing.expect(result.output.len == 0 and result.outputs.?.len == 0);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, result.output, "console.log") != null);
            try std.testing.expect(std.mem.indexOf(u8, result.output, "globalThis.token") != null);
        }
    }
}

test "worker emits explicit inline polyfill files" {
    const helpers = @import("test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
    try helpers.writeFile(tmp.dir, "worker.mjs", "self.postMessage(globalThis.inlineToken);");
    try helpers.writeFile(tmp.dir, "polyfill.js", "globalThis.inlineToken=41;globalThis.inlineCount=(globalThis.inlineCount||0)+1;");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    const polyfill = try helpers.absPath(&tmp, "polyfill.js");
    defer std.testing.allocator.free(polyfill);
    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .polyfills = &.{polyfill} });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!result.hasErrors());
    const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
    try std.testing.expectEqual(@as(usize, 1), outputs.len);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "inlineCount") != null);
    try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "inlineCount") != null);
}

test "worker runtime polyfill plan selects its own usage roots" {
    const helpers = @import("test_helpers.zig");
    const cases = .{
        .{ false, true, runtime_polyfills.Mode.usage, false, false, true },
        .{ true, false, runtime_polyfills.Mode.usage, false, false, false },
        .{ false, false, runtime_polyfills.Mode.usage, false, false, false },
        .{ false, false, runtime_polyfills.Mode.entry, false, false, true },
        .{ false, false, runtime_polyfills.Mode.usage, true, false, true },
        .{ false, true, runtime_polyfills.Mode.usage, false, true, false },
    };
    inline for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", if (case[0]) "console.log(Array.from([1]));new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});" else "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", if (case[1]) "self.postMessage(Array.from([42]));" else "self.postMessage(42);");
        try helpers.writeFile(tmp.dir, "probe.mjs", "globalThis.runtimeProbe=(globalThis.runtimeProbe||0)+1;");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const probe = try helpers.absPath(&tmp, "probe.mjs");
        defer std.testing.allocator.free(probe);
        var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .runtime_polyfills = .{
            .mode = case[2],
            .candidates = &.{.{ .feature = "array_from", .module = "probe", .path = probe }},
            .entry_modules = &.{.{ .module = "probe", .path = probe }},
            .include = if (case[3]) &.{.{ .module = "probe", .path = probe }} else &.{},
            .exclude = if (case[4]) &.{"probe"} else &.{},
        } });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expectEqual(case[5], std.mem.indexOf(u8, outputs[0].contents, "runtimeProbe") != null);
    }
}

test "worker dynamic imports use its single output layout" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |inline_parent| {
        inline for (.{ @as(u8, 0), 1, 2 }) |layout| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
            try helpers.writeFile(tmp.dir, "worker.mjs", "globalThis.workerRuns=0;Promise.all([import('./lazy.mjs'),import('./lazy.mjs')]).then(([a,b])=>self.postMessage([a.value,a===b,globalThis.workerRuns]));");
            try helpers.writeFile(tmp.dir, "lazy.mjs", "globalThis.workerRuns++;export const value=42;");
            const entry = try helpers.absPath(&tmp, "entry.mjs");
            defer std.testing.allocator.free(entry);
            var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .inline_dynamic_imports = inline_parent, .code_splitting = layout == 1, .preserve_modules = layout == 2 });
            defer bundler.deinit();
            const result = try bundler.bundle(std.testing.io);
            defer result.deinit(std.testing.allocator);
            try std.testing.expect(!result.hasErrors());
            const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
            try std.testing.expectEqual(@as(usize, 1), outputs.len);
            try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "import(") == null);
            try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "42") != null);
        }
    }
}

test "worker external policy and classic globals share parent authority" {
    const helpers = @import("test_helpers.zig");
    // Module, package-external, classic mapped, classic unsupported, Node CJS.
    inline for (.{ @as(u8, 0), 1, 2, 3, 4 }) |mode| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", if (mode == 2 or mode == 3) "new Worker(new URL('./worker.mjs',import.meta.url));" else "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import {value} from 'worker-external-pkg';self.postMessage(value);");
        try helpers.writeFile(tmp.dir, "node_modules/worker-external-pkg/package.json", "{\"name\":\"worker-external-pkg\",\"main\":\"index.js\"}");
        try helpers.writeFile(tmp.dir, "node_modules/worker-external-pkg/index.js", "export const value='bundled-package-marker';");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const options: BundleOptions = .{ .entry_points = &.{entry}, .format = if (mode == 4) .cjs else .esm, .platform = if (mode == 4) .node else .browser, .external = if (mode == 1) &.{} else &.{"worker-external-pkg"}, .external_alias = &.{.{ .from = "worker-external-pkg", .to = "unused-options-alias" }}, .globals = if (mode == 2) &.{.{ .specifier = "worker-external-pkg", .global_name = "RuntimePackage" }} else &.{} };
        // bundle republishes options.external for its MF lifetime contract;
        // package policy and alias still belong to the injected live cache.
        var cache = ResolveCache.init(std.testing.allocator, .{
            .inputs = @import("test_helpers.zig").inputs,
            .platform = options.platform,
            .external_patterns = if (mode == 1) &.{} else &.{"worker-external-pkg"},
            .packages_external = mode == 1,
            .external_alias = &.{.{ .from = "worker-external-pkg", .to = "runtime-external-pkg" }},
        });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        if (mode == 3) {
            try std.testing.expect(result.hasErrors());
            try std.testing.expect(result.asset_outputs == null);
            var errors: usize = 0;
            for (result.diagnostics orelse return error.MissingClassicWorkerDiagnostic) |diagnostic| {
                if (diagnostic.code == .unresolved_import and diagnostic.severity == .@"error") errors += 1;
            }
            try std.testing.expectEqual(@as(usize, 1), errors);
            continue;
        }
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "bundled-package-marker") == null);
        if (mode == 2) {
            try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "RuntimePackage") != null);
        } else if (mode != 3) {
            try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "runtime-external-pkg") != null);
        }
        if (mode == 4) try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "require(") != null);
        var classic_warnings: usize = 0;
        if (result.diagnostics) |diagnostics| for (diagnostics) |diagnostic| {
            if (diagnostic.code == .unresolved_import and diagnostic.severity == .warning) classic_warnings += 1;
        };
        try std.testing.expectEqual(@as(usize, 0), classic_warnings);
    }
}

test "worker resolver redirects use actual importer and preserve relative path guard" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ @as(u8, 0), 1, 2 }) |mode| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "main/entry.mjs", "new Worker(new URL('../worker/worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker/worker.mjs", "import {value} from 'virtual-pkg';import {local} from './local.mjs';self.postMessage([value,local]);");
        try helpers.writeFile(tmp.dir, "main/target.mjs", "export const value='wrong-importer';");
        try helpers.writeFile(tmp.dir, "worker/target.mjs", "export const value='worker-target';");
        try helpers.writeFile(tmp.dir, "worker/local.mjs", "export const local='actual-worker-local';");
        try helpers.writeFile(tmp.dir, "mapped/virtual-pkg.mjs", "export const value='mapped-target';");
        try helpers.writeFile(tmp.dir, "mapped/local.mjs.mjs", "export const local='wrong-relative-path-map';");
        const entry = try helpers.absPath(&tmp, "main/entry.mjs");
        defer std.testing.allocator.free(entry);
        const mapped = try helpers.absPath(&tmp, "mapped");
        defer std.testing.allocator.free(mapped);
        const prefix = try std.fmt.allocPrint(std.testing.allocator, "{s}/", .{mapped});
        defer std.testing.allocator.free(prefix);
        const options: BundleOptions = .{ .entry_points = &.{entry}, .format = .esm };
        var cache = ResolveCache.init(std.testing.allocator, .{
            .inputs = @import("test_helpers.zig").inputs,
            .alias = if (mode == 0) &.{.{ .from = "virtual-pkg", .to = "./target.mjs" }} else &.{},
            .fallback = if (mode == 1) &.{.{ .from = "virtual-pkg", .to = "./target.mjs" }} else &.{},
            .ts_paths = if (mode == 2) &.{.{ .key_prefix = "", .key_suffix = "", .has_wildcard = true, .targets = &.{.{ .prefix = prefix, .suffix = ".mjs" }} }} else &.{},
        });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, if (mode == 2) "mapped-target" else "worker-target") != null);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "actual-worker-local") != null);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "wrong-importer") == null);
        try std.testing.expect(std.mem.indexOf(u8, outputs[0].contents, "wrong-relative-path-map") == null);
    }
}

test "worker resolver injected hierarchy boundary is retained" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |disabled| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker/worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker/worker.mjs", "import {value} from 'hierarchy-pkg';self.postMessage(value);");
        try helpers.writeFile(tmp.dir, "node_modules/hierarchy-pkg/package.json", "{\"name\":\"hierarchy-pkg\",\"main\":\"index.js\"}");
        try helpers.writeFile(tmp.dir, "node_modules/hierarchy-pkg/index.js", "export const value='hierarchy-marker';");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const options: BundleOptions = .{ .entry_points = &.{entry}, .format = .esm };
        var cache = ResolveCache.init(std.testing.allocator, .{ .inputs = @import("test_helpers.zig").inputs, .disable_hierarchical_lookup = disabled });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        var bundler = Bundler.initWithGraph(std.testing.allocator, options, &cache, &graph);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        if (disabled) {
            try std.testing.expect(result.hasErrors());
            try std.testing.expect(result.asset_outputs == null);
            const diagnostics = result.diagnostics orelse return error.MissingWorkerResolveDiagnostic;
            try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
            try std.testing.expectEqual(BundlerDiagnostic.ErrorCode.unresolved_import, diagnostics[0].code);
            try std.testing.expectEqualStrings("hierarchy-pkg", diagnostics[0].suggestion.?);
            try std.testing.expect(std.mem.endsWith(u8, diagnostics[0].file_path, "worker.mjs"));
            continue;
        }
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        try std.testing.expectEqual(!disabled, std.mem.indexOf(u8, outputs[0].contents, "hierarchy-marker") != null);
    }
}

test "worker missing export shim follows explicit and RN policy" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |rn| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import {missing} from './dep.mjs';postMessage({shimmed:missing===undefined});");
        try helpers.writeFile(tmp.dir, "dep.mjs", "export const present=42;");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .shim_missing_exports = !rn, .platform = if (rn) .react_native else .browser });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        const observed = try std.fmt.allocPrint(std.testing.allocator, "globalThis.self=globalThis;globalThis.postMessage=value=>console.log(JSON.stringify(value));\n{s}", .{outputs[0].contents});
        defer std.testing.allocator.free(observed);
        try helpers.expectOutputRuntime(observed, "{\"shimmed\":true}\n");
    }
}

test "worker linker preserves explicit global identifier reservations" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |reserved| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import {RuntimeMarker as local} from './dep.mjs';globalThis.RuntimeMarker=41;postMessage({local,read:eval('RuntimeMarker')});");
        try helpers.writeFile(tmp.dir, "dep.mjs", "export const RuntimeMarker=7;");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .global_identifiers = if (reserved) &.{"RuntimeMarker"} else &.{} });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        const observed = try std.fmt.allocPrint(std.testing.allocator, "globalThis.self=globalThis;globalThis.postMessage=value=>console.log(JSON.stringify(value));\n{s}", .{outputs[0].contents});
        defer std.testing.allocator.free(observed);
        try helpers.expectOutputRuntime(observed, if (reserved) "{\"local\":7,\"read\":41}\n" else "{\"local\":7,\"read\":7}\n");
    }
}

test "worker strict execution order follows ordinary wrapped imports" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |strict| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import './driver.cjs';postMessage(globalThis.__driverResult);");
        try helpers.writeFile(tmp.dir, "driver.cjs", "globalThis.__driverResult=require('./middle.mjs').snapshot;");
        try helpers.writeFile(tmp.dir, "middle.mjs", "import './a.mjs';import {value} from './b.mjs';import './c.mjs';globalThis.__order.push('body');export const snapshot=[value,globalThis.__order];");
        try helpers.writeFile(tmp.dir, "a.mjs", "(globalThis.__order??=[]).push('a');");
        try helpers.writeFile(tmp.dir, "b.mjs", "(globalThis.__order??=[]).push('b');export const value=42;");
        try helpers.writeFile(tmp.dir, "c.mjs", "(globalThis.__order??=[]).push('c');");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .strict_execution_order = strict });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const outputs = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), outputs.len);
        const observed = try std.fmt.allocPrint(std.testing.allocator, "globalThis.self=globalThis;globalThis.postMessage=value=>console.log(JSON.stringify(value));\n{s}", .{outputs[0].contents});
        defer std.testing.allocator.free(observed);
        try helpers.expectOutputRuntime(observed, if (strict) "[42,[\"a\",\"b\",\"c\",\"body\"]]\n" else "[42,[\"b\",\"a\",\"c\",\"body\"]]\n");
    }
}

test "node worker physical format runs independently of package and browser type option" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |module_package| {
        inline for (.{ EmitOptions.Format.esm, .cjs }) |format| {
            inline for (.{ false, true }) |cjs_source| {
                inline for (.{ false, true }) |module_option| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    try helpers.writeFile(tmp.dir, "package.json", if (module_package) "{\"type\":\"module\"}" else "{\"type\":\"commonjs\"}");
                    const source_name = if (cjs_source) "worker.cjs" else "worker.mjs";
                    const source = try std.fmt.allocPrint(std.testing.allocator, "import{{Worker}}from'node:worker_threads';const worker=new Worker(new URL('./{s}',import.meta.url){s});worker.on('message',value=>console.log(value));worker.on('error',error=>{{console.error(error);process.exitCode=1;}});", .{ source_name, if (module_option) ",{type:'module'}" else "" });
                    defer std.testing.allocator.free(source);
                    try helpers.writeFile(tmp.dir, "entry.mjs", source);
                    try helpers.writeFile(tmp.dir, source_name, if (cjs_source) "const{parentPort}=require('node:worker_threads');parentPort.postMessage(42);parentPort.close();" else "import{parentPort}from'node:worker_threads';parentPort.postMessage(42);parentPort.close();");
                    const entry = try helpers.absPath(&tmp, "entry.mjs");
                    defer std.testing.allocator.free(entry);
                    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .platform = .node, .format = format });
                    defer bundler.deinit();
                    const result = try bundler.bundle(std.testing.io);
                    defer result.deinit(std.testing.allocator);
                    try std.testing.expect(!result.hasErrors());
                    const assets = result.asset_outputs orelse return error.MissingWorkerOutput;
                    try std.testing.expectEqual(@as(usize, 1), assets.len);
                    try std.testing.expect(std.mem.endsWith(u8, assets[0].path, if (format == .esm) ".mjs" else ".cjs"));
                    try std.testing.expect(std.mem.indexOf(u8, result.output, assets[0].path) != null);
                    try helpers.writeFile(tmp.dir, assets[0].path, assets[0].contents);
                    const output_name = if (format == .esm) "parent-output.mjs" else "parent-output.cjs";
                    try helpers.writeFile(tmp.dir, output_name, result.output);
                    // The original URL cannot accidentally make this test pass.
                    try tmp.dir.deleteFile(std.testing.io, source_name);
                    const path = try helpers.absPath(&tmp, output_name);
                    defer std.testing.allocator.free(path);
                    const observed = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", path } });
                    defer std.testing.allocator.free(observed.stdout);
                    defer std.testing.allocator.free(observed.stderr);
                    if (observed.term != .exited or observed.term.exited != 0) std.debug.print("NODE_WORKER package_module={} format={s} source_cjs={} module_option={} term={any} stdout={s} stderr={s}\n", .{ module_package, @tagName(format), cjs_source, module_option, observed.term, observed.stdout, observed.stderr });
                    try std.testing.expect(observed.term == .exited and observed.term.exited == 0);
                    try std.testing.expectEqualStrings("42\n", observed.stdout);
                    try std.testing.expectEqualStrings("", observed.stderr);
                }
            }
        }
    }
}

test "worker verbatim imports retain external type use side effects" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |verbatim| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./worker.ts',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.ts", "import {TypeFoo} from 'verbatim-pkg';type Shape=TypeFoo;const unused:Shape={};postMessage({hits:globalThis.__verbatimHits??0});");
        try helpers.writeFile(tmp.dir, "node_modules/verbatim-pkg/package.json", "{\"name\":\"verbatim-pkg\",\"type\":\"module\",\"main\":\"index.js\"}");
        try helpers.writeFile(tmp.dir, "node_modules/verbatim-pkg/index.js", "export class TypeFoo{}");
        try helpers.writeFile(tmp.dir, "runtime.mjs", "globalThis.__verbatimHits=(globalThis.__verbatimHits||0)+1;export class TypeFoo{}");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        const runtime = try helpers.absPath(&tmp, "runtime.mjs");
        defer std.testing.allocator.free(runtime);
        const uri = try std.fmt.allocPrint(std.testing.allocator, "file://{s}", .{runtime});
        defer std.testing.allocator.free(uri);
        var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .verbatim_module_syntax = verbatim, .external = &.{"verbatim-pkg"}, .external_alias = &.{.{ .from = "verbatim-pkg", .to = uri }} });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        const assets = result.asset_outputs orelse return error.MissingWorkerOutput;
        try std.testing.expectEqual(@as(usize, 1), assets.len);
        const source = try std.fmt.allocPrint(std.testing.allocator, "globalThis.self=globalThis;globalThis.postMessage=value=>console.log(JSON.stringify(value));\n{s}", .{assets[0].contents});
        defer std.testing.allocator.free(source);
        try helpers.writeFile(tmp.dir, "observed.mjs", source);
        const path = try helpers.absPath(&tmp, "observed.mjs");
        defer std.testing.allocator.free(path);
        const observed = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "node", path } });
        defer std.testing.allocator.free(observed.stdout);
        defer std.testing.allocator.free(observed.stderr);
        try std.testing.expect(observed.term == .exited and observed.term.exited == 0);
        try std.testing.expectEqualStrings(if (verbatim) "{\"hits\":1}\n" else "{\"hits\":0}\n", observed.stdout);
        try std.testing.expectEqualStrings("", observed.stderr);
    }
}

test "worker file assets are returned independently and deduplicated" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |parent_import| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try helpers.writeFile(tmp.dir, "entry.mjs", if (parent_import)
            "import p from './payload.txt';console.log(p);new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});"
        else
            "new Worker(new URL('./worker.mjs',import.meta.url),{type:'module'});");
        try helpers.writeFile(tmp.dir, "worker.mjs", "import p from './payload.txt';postMessage(p);");
        try helpers.writeFile(tmp.dir, "payload.txt", "worker-asset-42");
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        var bundler = Bundler.init(std.testing.allocator, .{
            .entry_points = &.{entry},
            .format = .esm,
            .asset_inline_limit = 0,
            .loader_overrides = &.{.{ .ext = ".txt", .loader = .file }},
        });
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.hasErrors());
        var payloads: usize = 0;
        var workers: usize = 0;
        for (result.asset_outputs orelse return error.MissingWorkerAssets) |file| {
            if (std.mem.eql(u8, file.contents, "worker-asset-42")) {
                payloads += 1;
                try std.testing.expect(std.mem.endsWith(u8, file.path, ".txt"));
            }
            if (std.mem.endsWith(u8, file.path, ".js")) workers += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), payloads);
        try std.testing.expectEqual(@as(usize, 1), workers);
    }
}

test "worker child diagnostics retain source ownership and deduplicate shared failures" {
    const helpers = @import("test_helpers.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try helpers.writeFile(tmp.dir, "entry.mjs", "new Worker(new URL('./a.mjs',import.meta.url),{type:'module'});new Worker(new URL('./b.mjs',import.meta.url),{type:'module'});");
    try helpers.writeFile(tmp.dir, "a.mjs", "import './shared.mjs';postMessage(42);");
    try helpers.writeFile(tmp.dir, "b.mjs", "import './shared.mjs';postMessage(43);");
    try helpers.writeFile(tmp.dir, "shared.mjs", "import {value} from './absent.mjs';console.log(value);");
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer std.testing.allocator.free(entry);
    var bundler = Bundler.init(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm });
    defer bundler.deinit();
    const result = try bundler.bundle(std.testing.io);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.hasErrors());
    try std.testing.expect(result.asset_outputs == null);
    const diagnostics = result.diagnostics orelse return error.MissingWorkerDiagnostic;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
    try std.testing.expectEqual(BundlerDiagnostic.ErrorCode.unresolved_import, diagnostics[0].code);
    try std.testing.expect(std.mem.endsWith(u8, diagnostics[0].file_path, "shared.mjs"));
    try std.testing.expectEqualStrings("./absent.mjs", diagnostics[0].suggestion.?);
    try std.testing.expectEqual(@as(?u32, 1), diagnostics[0].line);
    try std.testing.expect(@import("../application/publication.zig").hasBlockingError(&result));
}

test "worker diagnostic ownership is atomic on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var cache = ResolveCache.init(allocator, .{
                .inputs = @import("test_helpers.zig").inputs,
            });
            defer cache.deinit();
            var parent = ModuleGraph.init(allocator, &cache);
            defer parent.deinit();
            var child = ModuleGraph.init(allocator, &cache);
            defer child.deinit();
            const diagnostic: BundlerDiagnostic = .{
                .code = .unresolved_import,
                .severity = .@"error",
                .file_path = "worker.mjs",
                .span = .{ .start = 0, .end = 0 },
                .step = .resolve,
                .message = "Cannot resolve module",
                .suggestion = "./absent.mjs",
            };
            try std.testing.expect(try @import("../application/worker.zig").forwardWorkerDiagnostics(&parent, &child, &.{diagnostic}));
            try std.testing.expect(try @import("../application/worker.zig").forwardWorkerDiagnostics(&parent, &child, &.{diagnostic}));
            try std.testing.expectEqual(@as(usize, 1), parent.diagnostics.items.len);
            try std.testing.expectEqualStrings("./absent.mjs", parent.diagnostics.items[0].suggestion.?);
            try std.testing.expect(parent.diagnostics.items[0].blocks_output);
            // The same error may already have been collected as an ordinary
            // external import by the parent graph.
            parent.diagnostics.items[0].blocks_output = false;
            try std.testing.expect(try @import("../application/worker.zig").forwardWorkerDiagnostics(&parent, &child, &.{diagnostic}));
            try std.testing.expectEqual(@as(usize, 1), parent.diagnostics.items.len);
            try std.testing.expect(parent.diagnostics.items[0].blocks_output);
        }
    }.run, .{});
}

test "worker absolute failure diagnostics follow the actual injected resolver host" {
    const helpers = @import("test_helpers.zig");
    inline for (.{ false, true }) |node_resolver| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const missing = try helpers.absPath(&tmp, "missing-worker.mjs");
        defer std.testing.allocator.free(missing);
        const quoted = try std.json.Stringify.valueAlloc(std.testing.allocator, missing, .{});
        defer std.testing.allocator.free(quoted);
        const source = try std.fmt.allocPrint(std.testing.allocator, "new Worker(new URL({s},import.meta.url),{{type:'module'}});", .{quoted});
        defer std.testing.allocator.free(source);
        try helpers.writeFile(tmp.dir, "entry.mjs", source);
        const entry = try helpers.absPath(&tmp, "entry.mjs");
        defer std.testing.allocator.free(entry);
        var cache = ResolveCache.init(std.testing.allocator, .{ .inputs = @import("test_helpers.zig").inputs, .platform = if (node_resolver) .node else .browser });
        defer cache.deinit();
        var graph = ModuleGraph.init(std.testing.allocator, &cache);
        defer graph.deinit();
        // Deliberately conflicting options: the actual resolver owns lookup.
        var bundler = Bundler.initWithGraph(std.testing.allocator, .{ .entry_points = &.{entry}, .format = .esm, .platform = if (node_resolver) .browser else .node }, &cache, &graph);
        defer bundler.deinit();
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(node_resolver, result.hasErrors());
        try std.testing.expect(result.asset_outputs == null);
        if (node_resolver) {
            const diagnostics = result.diagnostics orelse return error.MissingWorkerDiagnostic;
            try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
            try std.testing.expectEqual(BundlerDiagnostic.ErrorCode.unresolved_import, diagnostics[0].code);
        } else {
            try std.testing.expect(result.diagnostics == null);
            try std.testing.expect(std.mem.indexOf(u8, result.output, missing) != null);
        }
    }
}

test "build ports tolerate cache failures and detach borrowed state across rebuilds" {
    const helpers = @import("test_helpers.zig");
    const a = std.testing.allocator;
    // #4438 deliberately bypasses cache reads for import.meta. Give both
    // worker launchers a separate, cacheable dependency and check by source
    // and key so helper modules cannot accidentally satisfy the assertion.
    const sources = [_][]const u8{
        "import './main-dep.js'; new Worker(new URL('./worker.js', import.meta.url));",
        "import './worker-dep.js'; new Worker(new URL('./leaf.js', import.meta.url));",
        "console.log(49281);",
        "self.postMessage(49282);",
        "self.postMessage(42);",
    };
    const State = struct {
        reads: std.AutoHashMapUnmanaged(u64, void) = .empty,
        written: [sources.len]?u64 = @splat(null),
        calls: usize = 0,
    };
    const Fake = struct {
        state: *State,
        pub fn load(self: *const @This(), _: std.Io, _: std.mem.Allocator, _: std.mem.Allocator, key: u64) !?@import("../domain/cache/module_codec.zig").DeserializedModule {
            self.state.calls += 1;
            try self.state.reads.put(std.testing.allocator, key, {});
            return error.CacheReadFailed;
        }
        pub fn store(self: *const @This(), _: std.Io, _: std.mem.Allocator, key: u64, ast: *const @import("../../parser/ast.zig").Ast, _: *const @import("../domain/graph/module.zig").ModuleSemanticData) !void {
            self.state.calls += 1;
            for (sources, 0..) |source, i| {
                if (std.mem.eql(u8, source, ast.source)) self.state.written[i] = key;
            }
            return error.CacheWriteFailed;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "entry.mjs", "worker.js", "main-dep.js", "worker-dep.js", "leaf.js" }, sources) |path, source|
        try helpers.writeFile(tmp.dir, path, source);
    const entry = try helpers.absPath(&tmp, "entry.mjs");
    defer a.free(entry);
    var state: State = .{};
    defer state.reads.deinit(a);
    const fake = Fake{ .state = &state };
    const options = BundleOptions{ .entry_points = &.{entry}, .format = .esm, .legal_comments = .none, .max_threads = 1 };
    var rc = Bundler.initResolveCacheFromOptions(a, options);
    defer rc.deinit();
    var graph = ModuleGraph.init(a, &rc);
    defer graph.deinit();
    graph.disk_options_hash = 123;
    graph.disk_compiler_build_id = 456;
    var first_calls: usize = 0;
    for ([_]bool{ true, false }) |use_cache| {
        var bundler = Bundler.initWithGraph(a, options, &rc, &graph);
        defer bundler.deinit();
        if (use_cache) bundler.options.module_cache = ModuleCache.init(&fake);
        const result = try bundler.bundle(std.testing.io);
        defer result.deinit(a);
        try std.testing.expect(!result.hasErrors());
        try std.testing.expect(std.mem.indexOf(u8, result.output, "49281") != null);
        try std.testing.expect(graph.emit_store == null and graph.disk_cache == null and !graph.disk_load_enabled);
        try std.testing.expectEqual(@as(u64, 123), graph.disk_options_hash);
        try std.testing.expectEqual(@as(u64, 456), graph.disk_compiler_build_id);
        if (use_cache) {
            for (state.written, 0..) |key, i| {
                const stored = key orelse return error.MissingModuleCacheWrite;
                try std.testing.expectEqual(i >= 2, state.reads.contains(stored));
            }
            first_calls = state.calls;
        } else {
            try std.testing.expectEqual(first_calls, state.calls);
        }
    }
}
