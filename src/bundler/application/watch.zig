//! The course of a watched build, the same for the native CLI, the Node API and the dev server.
//! A host only brings adapters: where changes come from, where output goes, who is told.
const std = @import("std");
const BundleResult = @import("build.zig").BundleResult;

/// Runs until the host has no more changes, starting with a first result that it takes over.
///
/// A host has a type `Changes` and
///   next() !?Changes                     wait for edits, null ends the session. The changes are
///                                        still needed after track() dropped their paths
///   build(Changes) !BundleResult
///   failed(anyerror) !void               a build ended without a result
///   publish(*BundleResult, full: bool)   write the output or hold it back, returns a value with
///                                        ok() that tells whether all of it is in place
///   track(*BundleResult) !void           watch the inputs of this build, see `reconcile`
///   policy() ?Session.Policy             null for a consumer that never takes single modules
///   notify(Round) !bool                  false when the consumer was not reached
pub fn run(session: anytype, host: anytype, io: std.Io, first: *BundleResult) !void {
    const Host = @typeInfo(@TypeOf(host)).pointer.child;
    {
        // Often the largest result of all. Do not hold on to it for the whole session.
        defer {
            first.deinit(session.allocator);
            first.* = .{ .output = "", .diagnostics = null };
        }
        try conclude(session, host, io, first, @as(?Host.Changes, null));
    }
    while (try host.next()) |changes| {
        var result = host.build(changes) catch |err| {
            session.settle(null, false);
            try host.failed(err);
            continue;
        };
        defer result.deinit(session.allocator);
        try conclude(session, host, io, &result, @as(?Host.Changes, changes));
    }
}

fn Round(comptime Session: type, comptime Host: type, comptime Published: type) type {
    return struct {
        result: *BundleResult,
        published: Published,
        /// The host may keep the updates by setting them to null.
        delivery: *Session.Delivery,
        /// Null for the first output.
        changes: ?Host.Changes,
        /// The output is in place, but what changed in it could not be determined.
        failure: ?anyerror,
        deliver_ns: u64,
    };
}

fn conclude(session: anytype, host: anytype, io: std.Io, result: *BundleResult, changes: anytype) !void {
    const Session = @typeInfo(@TypeOf(session)).pointer.child;
    const Host = @typeInfo(@TypeOf(host)).pointer.child;
    const published = try host.publish(result, session.full_reload);
    // Also after a failure: a new dependency can be what repairs it.
    try host.track(result);

    const start = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    const policy = host.policy();
    var delivery: Session.Delivery = .{ .full = session.full_reload };
    defer delivery.deinit(session.allocator);
    var failure: ?anyerror = null;
    if (policy) |p| {
        if (published.ok()) {
            if (session.deliver(result, p)) |next| delivery = next else |err| failure = err;
        }
    }
    const reached = try host.notify(Round(Session, Host, @TypeOf(published)){
        .result = result,
        .published = published,
        .delivery = &delivery,
        .changes = changes,
        .failure = failure,
        .deliver_ns = @intCast(@max(0, std.Io.Timestamp.now(io, .awake).toNanoseconds() - start)),
    });
    session.settle(if (policy != null) result else null, published.ok() and failure == null and reached);
}

/// Points a set of watched paths at the inputs of the last build.
///
/// A set has contains, remove and keyIterator, and
///   add(path, since, existed) an input. Written at `since` or later it is a change already: the
///                            build may have read it before, and no event will tell. So is one that
///                            `existed` and is gone
///   addMissing(path)         a name an import did not find, its appearance is a change
///   notifyOnRecovery(path)   an input whose return matters although its bytes are the same
///   ownedByFolder(path)      it stays although the graph dropped it
pub fn reconcile(allocator: std.mem.Allocator, set: anytype, entries: []const []const u8, result: *const BundleResult) !void {
    var desired: std.StringHashMapUnmanaged(void) = .empty;
    defer desired.deinit(allocator);
    for (entries) |path| try desired.put(allocator, path, {});
    for (result.module_paths orelse &.{}) |path| try desired.put(allocator, path, {});
    for (result.followed_folders) |path| try desired.put(allocator, path, {});

    var stale: std.ArrayList([]const u8) = .empty;
    defer stale.deinit(allocator);
    var watched = set.keyIterator();
    while (watched.next()) |path| {
        if (result.inputs_unknown) break;
        if (!desired.contains(path.*) and !set.ownedByFolder(path.*)) try stale.append(allocator, path.*);
    }
    for (stale.items) |path| set.remove(path);

    // Paths that stay are left alone. An edit while the build ran must remain observable.
    for (result.missing_inputs) |path| {
        if (!set.contains(path)) set.addMissing(path);
    }
    // A build also asks for files that need not be there, like a package.json in every folder.
    for (result.full_reload_inputs) |path| {
        if (desired.contains(path) and !set.contains(path)) set.add(path, result.started, false);
    }
    var inputs = desired.keyIterator();
    while (inputs.next()) |path| {
        if (!set.contains(path.*)) set.add(path.*, result.started, true);
    }
    for (result.full_reload_inputs) |path| set.notifyOnRecovery(path);
}

const t = std.testing;

/// Records the calls of one session. Each entry of `rounds` is one batch of changes.
const FakeHost = struct {
    pub const Changes = Step;
    const Step = enum { good, build_fails, output_fails, not_reached, compare_fails };
    const Published = struct {
        complete: bool,

        pub fn ok(self: Published) bool {
            return self.complete;
        }
    };

    session: *FakeSession,
    rounds: []const Step,
    step: Step = .good,
    complete_builds: usize = 0,
    log: std.ArrayList(u8) = .empty,

    fn note(self: *FakeHost, comptime name: []const u8) !void {
        try self.log.appendSlice(t.allocator, name ++ " ");
    }

    pub fn policy(_: *FakeHost) ?FakeSession.Policy {
        return .{};
    }

    pub fn next(self: *FakeHost) !?Changes {
        if (self.rounds.len == 0) return null;
        self.step = self.rounds[0];
        self.rounds = self.rounds[1..];
        try self.log.append(t.allocator, '|');
        return self.step;
    }

    pub fn build(self: *FakeHost, _: Changes) !BundleResult {
        try self.note("build");
        self.session.full_reload = self.session.undelivered;
        if (self.step == .build_fails) return error.OutOfMemory;
        return .{ .output = "", .diagnostics = null };
    }

    pub fn failed(self: *FakeHost, _: anyerror) !void {
        try self.note("failed");
    }

    pub fn publish(self: *FakeHost, _: *BundleResult, full: bool) !Published {
        try self.note("publish");
        if (full) self.complete_builds += 1;
        return .{ .complete = self.step != .output_fails };
    }

    pub fn track(self: *FakeHost, _: *BundleResult) !void {
        try self.note("track");
    }

    pub fn notify(self: *FakeHost, round: anytype) !bool {
        try self.note("notify");
        try t.expectEqual(self.step == .compare_fails, round.failure != null);
        if (self.step == .good) try t.expectEqual(self.session.full_reload, round.delivery.full);
        return self.step != .not_reached;
    }
};

const FakeSession = struct {
    allocator: std.mem.Allocator = t.allocator,
    full_reload: bool = true,
    undelivered: bool = false,
    host: ?*FakeHost = null,

    const Policy = struct {};
    const Delivery = struct {
        full: bool = true,

        fn deinit(_: Delivery, _: std.mem.Allocator) void {}
    };

    fn deliver(self: *FakeSession, _: *const BundleResult, _: Policy) !Delivery {
        if (self.host.?.step == .compare_fails) return error.OutOfMemory;
        return .{ .full = self.full_reload };
    }

    fn settle(self: *FakeSession, _: ?*const BundleResult, delivered: bool) void {
        self.undelivered = !delivered;
    }
};

test "a watched build publishes, tracks, then notifies, and repeats complete output until it arrives" {
    for ([_]FakeHost.Step{ .build_fails, .output_fails, .not_reached, .compare_fails }) |trouble| {
        var session: FakeSession = .{};
        var host: FakeHost = .{ .session = &session, .rounds = &.{ .good, trouble, .good, .good } };
        defer host.log.deinit(t.allocator);
        session.host = &host;
        var first: BundleResult = .{ .output = "", .diagnostics = null };
        try run(&session, &host, t.io, &first);
        try t.expect(!session.undelivered);
        // The first output, and the one after the trouble. Not the one after that.
        try t.expectEqual(2, host.complete_builds);
        const round = "|build publish track notify ";
        try t.expectEqualStrings(if (trouble == .build_fails)
            "publish track notify " ++ round ++ "|build failed " ++ round ++ round
        else
            "publish track notify " ++ round ++ round ++ round ++ round, host.log.items);
    }
}

test "watched inputs follow the graph, folders keep their files, and edits are not forgotten" {
    const Set = struct {
        paths: std.StringArrayHashMapUnmanaged(enum { kept, added, optional, missing }) = .empty,
        since: ?i96 = null,
        recovery: usize = 0,

        const Self = @This();

        fn keyIterator(self: *Self) Keys {
            return .{ .keys = self.paths.keys() };
        }
        const Keys = struct {
            keys: [][]const u8,
            fn next(self: *Keys) ?*[]const u8 {
                if (self.keys.len == 0) return null;
                defer self.keys = self.keys[1..];
                return &self.keys[0];
            }
        };
        fn contains(self: *Self, path: []const u8) bool {
            return self.paths.contains(path);
        }
        fn add(self: *Self, path: []const u8, since: i96, existed: bool) void {
            self.since = since;
            self.paths.putNoClobber(t.allocator, path, if (existed) .added else .optional) catch unreachable;
        }
        fn addMissing(self: *Self, path: []const u8) void {
            self.paths.putNoClobber(t.allocator, path, .missing) catch unreachable;
        }
        fn remove(self: *Self, path: []const u8) void {
            _ = self.paths.swapRemove(path);
        }
        fn notifyOnRecovery(self: *Self, _: []const u8) void {
            self.recovery += 1;
        }
        fn ownedByFolder(_: *Self, path: []const u8) bool {
            return std.mem.startsWith(u8, path, "/folder/");
        }
    };
    var set: Set = .{};
    defer set.paths.deinit(t.allocator);
    for ([_][]const u8{ "/entry.js", "/dropped.js", "/folder/data.json" }) |path| try set.paths.put(t.allocator, path, .kept);
    // As in a real build, each list is the end of the one before it.
    const modules = [_][]const u8{ "/entry.js", "/new.js", "/package.json", "/ghost.js" };
    const result: BundleResult = .{
        .output = "",
        .diagnostics = null,
        .module_paths = &modules,
        .full_reload_inputs = modules[2..],
        .missing_inputs = modules[3..],
        .started = 7,
    };
    for (0..2) |_| {
        try reconcile(t.allocator, &set, &.{ "/entry.js", "/config.json" }, &result);
        try t.expectEqual(6, set.paths.count());
        try t.expectEqual(.kept, set.paths.get("/entry.js").?);
        try t.expectEqual(.kept, set.paths.get("/folder/data.json").?);
        try t.expectEqual(.added, set.paths.get("/new.js").?);
        try t.expectEqual(.added, set.paths.get("/config.json").?);
        try t.expectEqual(.optional, set.paths.get("/package.json").?);
        try t.expectEqual(.missing, set.paths.get("/ghost.js").?);
    }
    try t.expectEqual(4, set.recovery);
    try t.expectEqual(7, set.since);
}
