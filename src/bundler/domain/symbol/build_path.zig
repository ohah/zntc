//! 출력에 적히는 소스 경로. 절대 경로는 빌드한 컴퓨터의 폴더 이름을 드러내고, 폴더마다 출력을 다르게 만든다.
const std = @import("std");

/// `root` 는 모든 엔트리의 공통 폴더다. 구분자는 운영체제와 상관없이 `/` 다. 돌려준 글자는 호출자가 해제한다.
pub fn fromRoot(a: std.mem.Allocator, root: []const u8, path: []const u8) ![]u8 {
    const comparable = root.len > 0 and std.fs.path.isAbsolute(root) == std.fs.path.isAbsolute(path);
    const local = if (comparable) try std.fs.path.relative(a, "", null, root, path) else try a.dupe(u8, path);
    std.mem.replaceScalar(u8, local, '\\', '/');
    return local;
}

test "a source path in the output starts at the folder of the entries" {
    const a = std.testing.allocator;
    for ([_][3][]const u8{
        .{ "/home/me/app/src", "/home/me/app/src/deep/a.js", "deep/a.js" },
        .{ "/home/me/app/src", "/home/me/app/node_modules/p/i.js", "../node_modules/p/i.js" },
        .{ "", "/home/me/a.js", "/home/me/a.js" },
        .{ "/home/me/app", "virtual:x", "virtual:x" },
    }) |case| {
        const actual = try fromRoot(a, case[0], case[1]);
        defer a.free(actual);
        try std.testing.expectEqualStrings(case[2], actual);
    }
}
