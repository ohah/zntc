//! Tells code of an installed package from code of the project by its path. The
//! path can be relative, so `node_modules` may be its first segment.
const std = @import("std");

const node_modules = "node_modules";

/// Whether the path has a `node_modules` segment. A name that merely contains
/// it, such as `my-node_modules-thing`, does not count.
pub fn isUnderNodeModules(path: []const u8) bool {
    var segments: Segments = .{ .path = path };
    return segments.next() != null;
}

/// Whether the file belongs to `react-native` or an `@react-native` package.
pub fn isReactNativeCore(path: []const u8) bool {
    return isBelow(path, "react-native") or isBelow(path, "@react-native");
}

/// Whether the file belongs to the installed package `name`, or to one with that scope.
pub fn isBelow(path: []const u8, name: []const u8) bool {
    var segments: Segments = .{ .path = path };
    while (segments.next()) |rest| {
        if (std.mem.startsWith(u8, rest, name) and rest.len > name.len and isSeparator(rest[name.len])) return true;
    }
    return false;
}

/// What follows each `node_modules` segment.
const Segments = struct {
    path: []const u8,
    start: usize = 0,

    fn next(self: *Segments) ?[]const u8 {
        // Search the original path. A slice after a failed match would lose the
        // character before it and take `xnode_modules` for a segment.
        while (std.mem.indexOfPos(u8, self.path, self.start, node_modules)) |at| {
            self.start = at + 1;
            const after = at + node_modules.len;
            if (at != 0 and !isSeparator(self.path[at - 1])) continue;
            if (after == self.path.len) return "";
            if (isSeparator(self.path[after])) return self.path[after + 1 ..];
        }
        return null;
    }
};

fn isSeparator(c: u8) bool {
    return c == '/' or c == std.fs.path.sep;
}

test "a path is under node_modules by segment, absolute or relative" {
    try std.testing.expect(isUnderNodeModules("/app/node_modules/react/index.js"));
    try std.testing.expect(isUnderNodeModules("node_modules/react/index.js"));
    try std.testing.expect(isUnderNodeModules("/app/node_modules"));
    try std.testing.expect(!isUnderNodeModules("/app/my-node_modules-thing/index.js"));
    try std.testing.expect(!isUnderNodeModules("vendornode_modulesnode_modules/index.js"));
    try std.testing.expect(!isUnderNodeModules("src/App.tsx"));
}

test "react-native core is told apart from packages with a similar name" {
    try std.testing.expect(isReactNativeCore("/app/node_modules/react-native/index.js"));
    try std.testing.expect(isReactNativeCore("node_modules/@react-native/polyfills/console.js"));
    try std.testing.expect(isReactNativeCore("/app/node_modules/.bun/react-native@0.83/node_modules/react-native/index.js"));
    try std.testing.expect(!isReactNativeCore("node_modules/react-native-reanimated/index.js"));
    try std.testing.expect(!isReactNativeCore("src/react-native/index.js"));
}
