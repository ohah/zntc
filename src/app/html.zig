//! HTML reference discovery and edits. All spans borrow the original bytes.
const std = @import("std");
const app_env = @import("env/policy.zig");
const url_path = @import("../util/url_path.zig");
const eql = std.ascii.eqlIgnoreCase;

pub const Entry = struct {
    module_scripts: std.ArrayList([]const u8) = .empty,
    /// Scripts the browser runs as they are, without a module graph.
    classic_scripts: std.ArrayList([]const u8) = .empty,
    stylesheets: std.ArrayList([]const u8) = .empty,
    asset_refs: std.ArrayList([]const u8) = .empty,
    /// Every attribute value and srcset candidate, including the ones above.
    values: std.ArrayList([]const u8) = .empty,

    pub fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        self.module_scripts.deinit(allocator);
        self.classic_scripts.deinit(allocator);
        self.stylesheets.deinit(allocator);
        self.asset_refs.deinit(allocator);
        self.values.deinit(allocator);
    }
};

// Scan opening tags once. Attributes can contain '>' and strings that look
// like other attributes. Comments and raw text elements contain no tags.
pub fn parse(allocator: std.mem.Allocator, html: []const u8) !Entry {
    var entry = Entry{};
    errdefer entry.deinit(allocator);
    var i: usize = 0;
    while (std.mem.indexOfScalar(u8, html[i..], '<')) |offset| {
        i += offset + 1;
        if (std.mem.startsWith(u8, html[i..], "!--")) {
            i += (std.mem.indexOf(u8, html[i..], "-->") orelse break) + 3;
            continue;
        }
        if (i == html.len or !std.ascii.isAlphabetic(html[i])) continue;
        const start = i;
        while (i < html.len and !tagBoundary(html[i])) i += 1;
        const tag = html[start..i];
        var src: ?[]const u8 = null;
        var href: ?[]const u8 = null;
        var kind: ?[]const u8 = null;
        var rel: ?[]const u8 = null;
        while (i < html.len and html[i] != '>') {
            if (html[i] == '/' or html[i] == '=' or std.ascii.isWhitespace(html[i])) {
                i += 1;
                continue;
            }
            const key_start = i;
            while (i < html.len and !tagBoundary(html[i]) and html[i] != '=') i += 1;
            const key = html[key_start..i];
            skipSpace(html, &i);
            if (i == html.len or html[i] != '=') continue;
            i += 1;
            skipSpace(html, &i);
            if (i == html.len) break;
            const quote = html[i];
            const value = if (quote == '"' or quote == '\'') blk: {
                i += 1;
                const pos = i;
                i += std.mem.indexOfScalar(u8, html[i..], quote) orelse return entry;
                i += 1;
                break :blk html[pos .. i - 1];
            } else blk: {
                const pos = i;
                while (i < html.len and !std.ascii.isWhitespace(html[i]) and html[i] != '>') i += 1;
                break :blk html[pos..i];
            };
            if (eql(key, "srcset") or eql(key, "imagesrcset"))
                try appendCandidates(allocator, &entry.values, value)
            else if (value.len != 0)
                try entry.values.append(allocator, value);
            if (src == null and eql(key, "src")) src = value;
            if (href == null and eql(key, "href")) href = value;
            if (kind == null and eql(key, "type")) kind = value;
            if (rel == null and eql(key, "rel")) rel = value;
        }
        if (i == html.len) break;
        i += 1;
        if (eql(tag, "script")) {
            const scripts = if (eql(kind orelse "", "module")) &entry.module_scripts else &entry.classic_scripts;
            if (src) |value| try scripts.append(allocator, value);
        } else if (eql(tag, "link") and href != null) {
            if (eql(rel orelse "", "stylesheet")) try entry.stylesheets.append(allocator, href.?);
            if (eql(rel orelse "", "icon")) try entry.asset_refs.append(allocator, href.?);
        } else if (src != null and (eql(tag, "img") or eql(tag, "source"))) {
            try entry.asset_refs.append(allocator, src.?);
        }
        inline for (.{ "script", "style", "title", "textarea", "iframe", "xmp", "noembed", "noframes" }) |name| {
            if (eql(tag, name)) {
                while (std.ascii.findIgnoreCase(html[i..], "</" ++ name)) |close| {
                    i += close + 2 + name.len;
                    if (i < html.len and tagBoundary(html[i])) break;
                } else return entry;
            }
        }
    }
    return entry;
}

fn tagBoundary(c: u8) bool {
    return c == '>' or c == '/' or std.ascii.isWhitespace(c);
}

// Commas separate candidates but may also appear inside a URL, so a URL runs
// until whitespace. Only commas at its end belong to the list.
fn appendCandidates(allocator: std.mem.Allocator, out: *std.ArrayList([]const u8), srcset: []const u8) !void {
    var i: usize = 0;
    while (true) {
        while (i < srcset.len and (srcset[i] == ',' or std.ascii.isWhitespace(srcset[i]))) i += 1;
        if (i == srcset.len) return;
        const start = i;
        while (i < srcset.len and !std.ascii.isWhitespace(srcset[i])) i += 1;
        const value = std.mem.trimEnd(u8, srcset[start..i], ",");
        try out.append(allocator, value);
        if (start + value.len == i) i = std.mem.indexOfScalarPos(u8, srcset, i, ',') orelse return;
    }
}

fn skipSpace(text: []const u8, i: *usize) void {
    while (i.* < text.len and std.ascii.isWhitespace(text[i.*])) i.* += 1;
}

/// The address of a published file.
pub fn url(allocator: std.mem.Allocator, base: []const u8, name: []const u8, suffix: []const u8) ![]const u8 {
    const path = try url_path.encode(allocator, name, .markup);
    defer allocator.free(path);
    return std.mem.concat(allocator, u8, &.{ base, path, suffix });
}

// Only edit attribute ranges borrowed from the original HTML. Resolving one
// URL must not affect the next URL, text content, or inserted environment data.
pub const Edits = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    edits: std.ArrayList(Edit) = .empty,

    const Edit = struct {
        start: usize,
        end: usize,
        value: []const u8,

        fn before(_: void, lhs: Edit, rhs: Edit) bool {
            return lhs.start < rhs.start;
        }
    };

    pub fn deinit(self: *Edits) void {
        for (self.edits.items) |edit| self.allocator.free(edit.value);
        self.edits.deinit(self.allocator);
    }

    pub fn replaceUrl(self: *Edits, ref: []const u8, prefix: []const u8, name: []const u8, suffix: []const u8) !void {
        try self.append(ref, try url(self.allocator, prefix, name, suffix));
    }

    /// Keeps an address from the site root as it is written, except for the base.
    pub fn moveUrl(self: *Edits, ref: []const u8, prefix: []const u8) !void {
        try self.append(ref, try std.mem.concat(self.allocator, u8, &.{ prefix, ref[1..] }));
    }

    /// A page can name one file several times, such as a preload next to its
    /// stylesheet. Give attributes with an already resolved URL the same result.
    /// Text, comments and partial matches are never touched.
    pub fn repeat(self: *Edits, values: []const []const u8) !void {
        const resolved = self.edits.items.len;
        next: for (values) |value| {
            var match: ?[]const u8 = null;
            for (self.edits.items[0..resolved]) |edit| {
                if (edit.start == self.offset(value)) continue :next;
                if (match == null and std.mem.eql(u8, self.source[edit.start..edit.end], value)) match = edit.value;
            }
            try self.append(value, try self.allocator.dupe(u8, match orelse continue));
        }
    }

    fn offset(self: *const Edits, ref: []const u8) usize {
        return @intFromPtr(ref.ptr) - @intFromPtr(self.source.ptr);
    }

    /// Takes ownership of `value`, also on failure.
    fn append(self: *Edits, ref: []const u8, value: []const u8) !void {
        errdefer self.allocator.free(value);
        const start = self.offset(ref);
        try self.edits.append(self.allocator, .{ .start = start, .end = start + ref.len, .value = value });
    }

    pub fn render(self: *Edits, env_map: *const app_env.EnvMap, mode: []const u8, base: []const u8) ![]const u8 {
        std.mem.sort(Edit, self.edits.items, {}, Edit.before);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        var cursor: usize = 0;
        for (self.edits.items) |edit| {
            if (edit.start < cursor) continue;
            try appendEnvTokens(self.allocator, &out, self.source[cursor..edit.start], env_map, mode, base);
            try out.appendSlice(self.allocator, edit.value);
            cursor = edit.end;
        }
        try appendEnvTokens(self.allocator, &out, self.source[cursor..], env_map, mode, base);
        return out.toOwnedSlice(self.allocator);
    }
};

fn appendEnvTokens(allocator: std.mem.Allocator, out: *std.ArrayList(u8), html_in: []const u8, env_map: *const app_env.EnvMap, mode: []const u8, base: []const u8) !void {
    var i: usize = 0;
    while (i < html_in.len) {
        if (html_in[i] == '%') {
            if (std.mem.indexOfScalar(u8, html_in[i + 1 ..], '%')) |end_rel| {
                const key = html_in[i + 1 .. i + 1 + end_rel];
                if (app_env.htmlValue(env_map, mode, base, key)) |value| {
                    try out.appendSlice(allocator, value);
                    i += end_rel + 2;
                    continue;
                }
            }
        }
        try out.append(allocator, html_in[i]);
        i += 1;
    }
}
