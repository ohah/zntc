//! A lifecycle owns exactly one pair of start and finish hook invocations.
const std = @import("std");
const plugin = @import("../ports/plugin.zig");
const types = @import("../domain/types.zig");

/// Register deinit, then finish(null), before start. A diagnostic may finish a build
/// earlier, even if a later output operation also fails.
pub const Lifecycle = struct {
    runner: plugin.PluginRunner,
    finished: bool = false,
    /// The first hook that failed at the end.
    failed: plugin.HookContext = .{},

    pub fn init(plugins: []const plugin.Plugin) Lifecycle {
        return .{ .runner = plugin.PluginRunner.init(plugins) };
    }

    pub fn deinit(self: *Lifecycle) void {
        self.failed.deinit();
    }

    pub fn start(self: *Lifecycle, ctx: *plugin.HookContext) !void {
        try self.runner.runBuildStart(ctx);
    }

    pub fn finish(self: *Lifecycle, diagnostic: ?*const types.BundlerDiagnostic) void {
        if (self.finished) return;
        self.finished = true;
        self.runner.runBuildEnd(diagnostic, &self.failed);
        self.runner.runCloseBundle(&self.failed);
    }
};

test "native hooks close exactly once on early exit and late failure" {
    const Probe = struct {
        calls: usize = 0,
        fn fail(_: ?*anyopaque, _: *plugin.HookContext) plugin.PluginError!void {
            return error.PluginFailed;
        }
        fn end(ctx: ?*anyopaque, _: ?*const types.BundlerDiagnostic, _: *plugin.HookContext) plugin.PluginError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls = self.calls * 10 + 1;
        }
        fn close(ctx: ?*anyopaque, _: *plugin.HookContext) plugin.PluginError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls = self.calls * 10 + 2;
        }
    };
    for ([_]bool{ true, false }) |early| {
        var probe: Probe = .{};
        var life = Lifecycle.init(&.{.{ .name = "probe", .context = &probe, .buildStart = if (early) Probe.fail else null, .buildEnd = Probe.end, .closeBundle = Probe.close }});
        {
            defer life.deinit();
            defer life.finish(null);
            var ctx: plugin.HookContext = .{};
            defer ctx.deinit();
            if (early) {
                try std.testing.expectError(error.PluginFailed, life.start(&ctx));
            } else {
                try life.start(&ctx);
                life.finish(null);
            }
        }
        try std.testing.expectEqual(@as(usize, 12), probe.calls);
    }
}
