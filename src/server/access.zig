//! Who may read what from the development server.
//!
//! The browser of the developer can reach the server, and so can every website shown
//! in it. `packages/core/bin/serve-access.mjs` holds the same rules for the server
//! written in JavaScript.

const std = @import("std");

/// The names the server answers to, besides local ones and IP addresses.
pub const Names = struct {
    /// The host it was started with.
    own: []const u8,
    /// `a.example` is that name alone, `.a.example` also every name below it.
    extra: []const []const u8 = &.{},

    /// A website that points its own name at this machine still sends that name.
    /// Nobody can do that with an address.
    fn allowsHost(self: Names, host: []const u8) bool {
        const name = hostName(host) orelse return false;
        return isLocal(name) or isAddress(name) or self.contains(name);
    }

    /// Stricter than `allowsHost`, because a website can also live at a bare address.
    /// Any port of the host that was asked is fine.
    fn allowsPage(self: Names, url: []const u8, host: []const u8) bool {
        const name = siteName(url) orelse return false;
        if (isLocal(name) or self.contains(name)) return true;
        return self.allowsHost(host) and std.ascii.eqlIgnoreCase(name, hostName(host).?);
    }

    fn contains(self: Names, name: []const u8) bool {
        if (std.ascii.eqlIgnoreCase(name, self.own)) return true;
        for (self.extra) |entry| {
            if (std.ascii.eqlIgnoreCase(name, std.mem.trimStart(u8, entry, "."))) return true;
            if (std.mem.startsWith(u8, entry, ".") and std.ascii.endsWithIgnoreCase(name, entry)) return true;
        }
        return false;
    }
};

/// The headers that tell where a request comes from.
pub const Source = struct {
    host: []const u8 = "",
    origin: ?[]const u8 = null,
    referer: ?[]const u8 = null,
    is_cross_site: bool = false,
    is_script: bool = false,

    pub const Refusal = union(enum) {
        /// The request is for this host. Null when it names none.
        host: ?[]const u8,
        /// A page of this site sent it. Null when the browser does not say which.
        site: ?[]const u8,
    };

    pub fn read(headers: std.http.HeaderIterator) Source {
        var source: Source = .{};
        var it = headers;
        while (it.next()) |header| {
            const eql = std.ascii.eqlIgnoreCase;
            if (eql(header.name, "host")) {
                source.host = header.value;
            } else if (eql(header.name, "origin")) {
                source.origin = header.value;
            } else if (eql(header.name, "referer")) {
                source.referer = header.value;
            } else if (eql(header.name, "sec-fetch-site")) {
                source.is_cross_site = eql(header.value, "cross-site");
            } else if (eql(header.name, "sec-fetch-dest")) {
                source.is_script = eql(header.value, "script");
            }
        }
        return source;
    }

    /// Any page may send a request, but its scripts cannot read the response without
    /// CORS headers. That does not hold for sockets, which have no such check, nor for
    /// classic scripts: the page runs them and can then read the modules they register.
    pub fn refusal(self: Source, names: Names, is_control: bool) ?Refusal {
        if (!names.allowsHost(self.host)) return .{ .host = hostName(self.host) };
        if (!is_control and !self.is_script) return null;
        // Only requests for other origins always carry Origin.
        const page = self.origin orelse if (self.is_cross_site) self.referer orelse "" else return null;
        if (names.allowsPage(page, self.host)) return null;
        return .{ .site = siteName(page) };
    }

    /// The origin whose pages may read the response.
    pub fn reader(self: Source, names: Names) ?[]const u8 {
        const origin = self.origin orelse return null;
        return if (names.allowsPage(origin, self.host)) origin else null;
    }
};

/// The host of an address such as `http://a.example:80/x`.
fn siteName(url: []const u8) ?[]const u8 {
    // The caller sends an origin back in a header.
    for (url) |c| if (c <= ' ' or c > '~') return null;
    const start = (std.mem.indexOf(u8, url, "://") orelse return null) + "://".len;
    const end = std.mem.indexOfAnyPos(u8, url, start, "/?#") orelse url.len;
    return hostName(url[start..end]);
}

/// `a.example:80` and `[::1]:80` without the port and the brackets.
fn hostName(authority: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, authority, "[")) {
        const end = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        for (authority[1..end]) |c| if (!std.ascii.isHex(c) and c != ':' and c != '.') return null;
        return if (end > 1 and isPort(authority[end + 1 ..])) authority[1..end] else null;
    }
    const end = std.mem.indexOfScalar(u8, authority, ':') orelse authority.len;
    const name = if (std.mem.endsWith(u8, authority[0..end], ".")) authority[0 .. end - 1] else authority[0..end];
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return null;
    return if (name.len > 0 and isPort(authority[end..])) name else null;
}

fn isPort(rest: []const u8) bool {
    if (rest.len == 0) return true;
    for (rest[1..]) |c| if (!std.ascii.isDigit(c)) return false;
    return rest[0] == ':';
}

fn isLocal(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "localhost") or
        std.ascii.endsWithIgnoreCase(name, ".localhost") or
        std.mem.eql(u8, name, "::1") or
        (std.mem.startsWith(u8, name, "127.") and isAddress(name));
}

fn isAddress(name: []const u8) bool {
    // Only an address in brackets keeps its colons.
    if (std.mem.indexOfScalar(u8, name, ':') != null) return true;
    _ = std.Io.net.Ip4Address.parse(name, 0) catch return false;
    return true;
}

/// Whether a path leads to something that must stay on this machine: environment files,
/// keys and certificates, the settings of package managers, which can hold access tokens,
/// the repository and the configuration of zntc. The servers written in JavaScript take the
/// list of `packages/core/src/private-path.ts`.
pub fn isPrivate(path: []const u8) bool {
    // Windows also opens a file as `name:stream`.
    var segments = std.mem.tokenizeAny(u8, path, "/\\:");
    while (segments.next()) |segment| {
        // Windows ignores dots and spaces at the end of a name.
        const name = std.mem.trimEnd(u8, segment, ". ");
        for ([_][]const u8{ ".env", ".envrc", ".git", ".npmrc", ".yarnrc.yml" }) |private| if (std.ascii.eqlIgnoreCase(name, private)) return true;
        for ([_][]const u8{ ".env.", "zntc.config.", "zntc.workspace." }) |start| if (std.ascii.startsWithIgnoreCase(name, start)) return true;
        for ([_][]const u8{ ".pem", ".key", ".crt" }) |end| if (std.ascii.endsWithIgnoreCase(name, end)) return true;
    }
    return false;
}

/// Whether a server for `root` may give out `file`, which was requested as `path`. The
/// first two are absolute and free of links, so a link cannot hide what it leads to.
pub fn isShared(root: []const u8, file: []const u8, path: []const u8) bool {
    const base = std.mem.trimEnd(u8, root, std.fs.path.sep_str);
    if (std.mem.startsWith(u8, file, base) and file.len > base.len and std.fs.path.isSep(file[base.len])) {
        return !isPrivate(file[base.len..]);
    }
    // Package managers link packages from elsewhere.
    var segments = std.mem.tokenizeScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, "node_modules")) return !isPrivate(file);
    }
    return false;
}

test "Names: a host and a page have to be local, listed or the server itself" {
    const t = std.testing;
    const names: Names = .{ .own = "Dev.local", .extra = &.{ "a.example", ".b.example" } };
    for ([_][]const u8{ "localhost", "x.LOCALHOST:1", "localhost.:1", "10.0.0.1", "[fe80::1]:1", "dev.local:1", "a.example", "b.example", "x.y.b.example" }) |host| {
        try t.expect(names.allowsHost(host));
    }
    for ([_][]const u8{ "", ":1", "[", "[]", "[::1", "[::1]x", "localhost:1x", "localhost evil", "a@localhost", "1.2.3", "1.2.3.4.5", "1.2.3.4.example", "xlocalhost", "x.a.example", "xb.example" }) |host| {
        try t.expect(!names.allowsHost(host));
    }
    for ([_][]const u8{ "http://localhost:1", "capacitor://localhost", "http://127.1.2.3", "http://[::1]:1", "https://x.b.example/page?x", "http://10.0.0.1:2" }) |url| {
        try t.expect(names.allowsPage(url, "10.0.0.1:1"));
    }
    for ([_][]const u8{ "", "null", "localhost", "http://", "http://10.0.0.2", "http://localhost@evil.example", "http://evil.example#localhost", "http://localhost/\n" }) |url| {
        try t.expect(!names.allowsPage(url, "10.0.0.1:1"));
    }
    // A name that points here does not make its own pages welcome.
    try t.expect(!names.allowsPage("http://evil.example", "evil.example"));
}

test "Source: read by header name, refused by what the request is for" {
    const t = std.testing;
    const names: Names = .{ .own = "localhost" };
    const script = Source.read(.init("GET / HTTP/1.1\r\nHOST: localhost:1\r\nsec-fetch-site: cross-site\r\nSec-Fetch-Dest: script\r\nReferer: http://evil.example/x\r\n\r\n"));
    try t.expectEqualStrings("evil.example", script.refusal(names, false).?.site.?);
    const image = Source.read(.init("GET / HTTP/1.1\r\nHost: localhost\r\nSec-Fetch-Site: cross-site\r\nSec-Fetch-Dest: image\r\n\r\n"));
    try t.expectEqual(null, image.refusal(names, false));
    try t.expectEqual(null, image.refusal(names, true).?.site);
    const foreign = Source.read(.init("GET / HTTP/1.1\r\nHost: evil.example:1\r\nOrigin: http://evil.example:1\r\n\r\n"));
    try t.expectEqualStrings("evil.example", foreign.refusal(names, false).?.host.?);
    try t.expectEqual(null, foreign.reader(names));
}

test "isPrivate and isShared: every part of the path counts, and what a link leads to" {
    const t = std.testing;
    for ([_][]const u8{ ".env", "a/.ENV.local", ".env/", ".env. .", ".env::$DATA", "a\\.env", ".envrc", "x/.NPMRC", ".yarnrc.yml", ".git", ".git/config", "x/Server.Key", "ca.crt", "a.pem.", "zntc.config.ts", "ZNTC.workspace.json" }) |path| {
        try t.expect(isPrivate(path));
    }
    for ([_][]const u8{ "", "env", ".environment", "npmrc", ".yarnrc.yml.md", ".gitignore", ".github/x", ".well-known/x", "keys", "a.pemx", "zntc.configuration.js" }) |path| {
        try t.expect(!isPrivate(path));
    }
    const root = try std.fs.path.join(t.allocator, &.{ "x.key", "app" });
    defer t.allocator.free(root);
    const inside = try std.fs.path.join(t.allocator, &.{ root, "a.js" });
    defer t.allocator.free(inside);
    const secret = try std.fs.path.join(t.allocator, &.{ root, ".env" });
    defer t.allocator.free(secret);
    try t.expect(isShared(root, inside, "a.js"));
    try t.expect(!isShared(root, secret, "a.js"));
    try t.expect(!isShared(root, "x.key/application", "a.js"));
    try t.expect(!isShared(root, "elsewhere/a.js", "a.js"));
    try t.expect(isShared(root, "elsewhere/a.js", "node_modules/p/a.js"));
    try t.expect(!isShared(root, "elsewhere/.env", "node_modules/p/a.js"));
}
