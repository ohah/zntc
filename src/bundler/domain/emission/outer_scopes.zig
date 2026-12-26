//! Hermes keeps the variables of a function that closures use in one environment, and refuses a
//! function with more than 65,536 of them. A bundle in one function reaches that with about
//! 7,000 modules. Then later modules declare their variables in functions around it, where all
//! modules still see them.
const std = @import("std");

pub const OuterScopes = struct {
    allocator: std.mem.Allocator,
    /// What the innermost function declares so far.
    inner: usize = 0,
    /// The names of the functions around it, in the order in which they are filled.
    names: std.ArrayList(u8) = .empty,
    levels: usize = 0,
    level_size: usize = 0,

    /// Names that stay inside, like the one that starts a module, come on top of the first.
    const max_inner = 40_000;
    const max_level = 60_000;

    pub fn deinit(self: *OuterScopes) void {
        self.names.deinit(self.allocator);
    }

    /// `code` is the text of a module in the output, `exports` the variable of its exports object,
    /// if it has one, and `others` the number of its other names at the top level. The text keeps
    /// its length, so no position in a source map changes.
    pub fn visit(self: *OuterScopes, code: []u8, exports: ?[]const u8, others: usize) !void {
        self.inner += others;
        const object = if (exports) |name| objectOf(code, name) else null;
        const hoisted = namesOf(code[if (object) |declaration| declaration.end else 0..]);
        const count = @intFromBool(object != null) + if (hoisted.len == 0) 0 else 1 + std.mem.count(u8, hoisted, ",");
        if (count == 0) return;
        if (self.inner + count <= max_inner) {
            self.inner += count;
            return;
        }
        if (self.levels == 0 or self.level_size + count > max_level) {
            if (self.levels > 0) try self.names.appendSlice(self.allocator, ";");
            try self.names.appendSlice(self.allocator, "(function() {var ");
            self.levels += 1;
            self.level_size = 0;
        } else try self.names.append(self.allocator, ',');
        self.level_size += count;
        if (object) |declaration| {
            try self.names.appendSlice(self.allocator, exports.?);
            @memset(code[declaration.start..][0.."var ".len], ' ');
            if (hoisted.len == 0) return;
            try self.names.append(self.allocator, ',');
        }
        try self.names.appendSlice(self.allocator, hoisted);
        const start = @intFromPtr(hoisted.ptr) - @intFromPtr(code.ptr) - "var ".len;
        @memset(code[start..][0 .. "var ".len + hoisted.len + ";".len], ' ');
    }

    /// Puts the functions around the one that starts at `at` and that is closed at the end.
    pub fn wrap(self: *OuterScopes, output: *std.ArrayList(u8), at: usize) !void {
        if (self.levels == 0) return;
        try self.names.append(self.allocator, ';');
        try output.insertSlice(self.allocator, at, self.names.items);
        for (0..self.levels) |_| try output.appendSlice(self.allocator, "})();\n");
    }
};

/// A line that starts with `var <name><value>`.
fn declarationOf(code: []const u8, name: []const u8, value: []const u8) ?struct { start: usize, end: usize } {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, "var ")) |start| : (from = start + 1) {
        if (start > 0 and code[start - 1] != '\n') continue;
        const rest = code[start + "var ".len ..];
        if (!std.mem.startsWith(u8, rest, name) or !std.mem.startsWith(u8, rest[name.len..], value)) continue;
        return .{ .start = start, .end = start + "var ".len + name.len + value.len };
    }
    return null;
}

/// The declaration of an exports object, minified or not.
fn objectOf(code: []const u8, name: []const u8) @TypeOf(declarationOf(code, name, "")) {
    return declarationOf(code, name, " = {};\n") orelse declarationOf(code, name, "={};");
}

/// Replaces the declaration of an exports object by blanks.
pub fn blankObject(code: []u8, name: []const u8) void {
    blank(code, objectOf(code, name) orelse return);
}

/// Replaces `var <name> =` at the start of a line by blanks.
pub fn blankAssignment(code: []u8, name: []const u8) void {
    blank(code, declarationOf(code, name, " = ") orelse declarationOf(code, name, "=") orelse return);
}

fn blank(code: []u8, declaration: anytype) void {
    @memset(code[declaration.start .. declaration.end - @intFromBool(code[declaration.end - 1] == '\n')], ' ');
}

/// The names in a leading `var a, b;` that gives none of them a value.
fn namesOf(code: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, code, "var ")) return "";
    const end = std.mem.indexOfAny(u8, code, ";=") orelse return "";
    return if (code[end] == ';') code["var ".len..end] else "";
}

test "variables move out when there are too many, and the text keeps its length" {
    const t = std.testing;
    const module = "//#region\nvar exports_a = {};\nvar b, c$1;\n__export(exports_a, {});\nvar init_a = __esm();\n";
    var scopes: OuterScopes = .{ .allocator = t.allocator };
    defer scopes.deinit();
    var code = module.*;
    try scopes.visit(&code, "exports_a", 1);
    try t.expectEqualStrings(module, &code);
    try t.expectEqual(4, scopes.inner);

    scopes.inner = OuterScopes.max_inner;
    try scopes.visit(&code, "exports_a", 1);
    try t.expectEqualStrings("//#region\n    exports_a = {};\n           \n__export(exports_a, {});\nvar init_a = __esm();\n", &code);
    var no_names = "var x = {};\nvar init_x = __esm();\n".*;
    try scopes.visit(&no_names, "x", 1);
    try t.expectEqualStrings("    x = {};\nvar init_x = __esm();\n", &no_names);
    scopes.level_size = OuterScopes.max_level;
    var next = "var y = {};\n".*;
    try scopes.visit(&next, "y", 0);
    // Nothing to move: another name, or a value in the same statement.
    var other = "var z = {};\nvar p = 1;\n".*;
    try scopes.visit(&other, "w", 0);
    try t.expectEqualStrings("var z = {};\nvar p = 1;\n", &other);
    // Minified, and a module whose exports object nothing reads.
    var short = "var q={};var r,s;$x(q,{});var i=$e();".*;
    try scopes.visit(&short, "q", 0);
    try t.expectEqualStrings("    q={};        $x(q,{});var i=$e();", &short);
    var bare = "var u, v;\nvar init_u = __esm();\n".*;
    try scopes.visit(&bare, "exports_u", 0);
    try t.expectEqualStrings("         \nvar init_u = __esm();\n", &bare);

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(t.allocator);
    try output.appendSlice(t.allocator, "prelude;\n(function() {\nbody;\n})();\n");
    try scopes.wrap(&output, "prelude;\n".len);
    try t.expectEqualStrings(
        "prelude;\n(function() {var exports_a,b, c$1,x;(function() {var y,q,r,s,u, v;(function() {\nbody;\n})();\n})();\n})();\n",
        output.items,
    );
}

test "a declaration is taken out in both spellings" {
    const t = std.testing;
    var object = "var a = {};\nvar b={};\nvar c={};".*;
    for ([_][]const u8{ "a", "b", "none" }) |name| blankObject(&object, name);
    try t.expectEqualStrings("           \n         \nvar c={};", &object);
    var wrapper = "var d = e();\nvar f=g();\n".*;
    for ([_][]const u8{ "d", "f" }) |name| blankAssignment(&wrapper, name);
    try t.expectEqualStrings("        e();\n      g();\n", &wrapper);
}
