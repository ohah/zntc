//! A member of a namespace inside of a namespace. `z.inner.used` counts as one name of `z`, so that
//! only `used` is needed, and no object for `inner`.

const std = @import("std");

/// Names of exports are UTF-8, which never has this byte.
const separator = 0xff;

/// The reader of the source and the writer of the output have to agree on what is too long.
pub const max_length = 512;

pub const Path = struct { object: []const u8, member: []const u8 };

/// The last member and the namespace in front of it. Null for the name of an ordinary export.
pub fn split(name: []const u8) ?Path {
    const at = std.mem.lastIndexOfScalar(u8, name, separator) orelse return null;
    return .{ .object = name[0..at], .member = name[at + 1 ..] };
}

/// The export of the outer namespace.
pub fn first(name: []const u8) []const u8 {
    return name[0 .. std.mem.indexOfScalar(u8, name, separator) orelse name.len];
}

/// What follows the first name.
pub fn rest(name: []const u8) ?[]const u8 {
    const at = first(name).len;
    return if (at == name.len) null else name[at + 1 ..];
}

pub fn join(buffer: *[max_length]u8, object: []const u8, member: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buffer, "{s}\xff{s}", .{ object, member }) catch null;
}

test "a path has the names of its members" {
    var buffer: [max_length]u8 = undefined;
    var longer: [max_length]u8 = undefined;
    const two = join(&buffer, "inner", "used").?;
    const three = join(&longer, two, "deep").?;
    try std.testing.expect(split("inner") == null and rest("inner") == null);
    try std.testing.expectEqualStrings("inner", first(three));
    try std.testing.expectEqualStrings(two, split(three).?.object);
    try std.testing.expectEqualStrings("deep", split(three).?.member);
    try std.testing.expectEqualStrings("deep", split(rest(three).?).?.member);
    const long: [max_length]u8 = @splat('x');
    try std.testing.expect(join(&longer, &long, "y") == null);
}
