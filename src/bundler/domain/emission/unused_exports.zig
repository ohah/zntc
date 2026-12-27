//! Exports objects that nothing reads.
//!
//! A wrapped module offers its exports as an object with a getter for each name. An import of
//! one name uses the variable itself, so only `require()`, `import()` and namespaces that are
//! used as a value need the object. The finished code of all modules tells who does.
//!
//! `export { a } from './a'` gives a getter that reads another object. It takes over what the
//! getter over there returns; both stand at the top of the bundle and see the same variables.
const std = @import("std");
const Module = @import("../graph/module.zig").Module;
const CompiledModule = @import("../cache/compiled_module.zig").CompiledModule;
const Mapping = @import("../../../codegen/sourcemap.zig").Mapping;
const TextEdits = @import("../../../codegen/text_moves.zig").TextEdits;
const module_workers = @import("../graph/module_workers.zig");

/// Where the code of a module creates its exports object.
pub const ExportsObject = struct {
    /// `var exports_a = {};`
    declaration: Range = .{},
    /// `__export(exports_a, { … });`
    definition: Range = .{},
    name: Range = .{},

    pub const Range = struct {
        start: u32 = 0,
        end: u32 = 0,

        pub fn since(start: usize, text: *const std.ArrayList(u8)) Range {
            return .{ .start = @intCast(start), .end = @intCast(text.items.len) };
        }

        fn of(self: Range, text: []const u8) []const u8 {
            return text[self.start..self.end];
        }
    };

    /// The code got `length` more bytes at its start.
    pub fn moved(self: ExportsObject, length: usize) ExportsObject {
        var result = self;
        inline for (.{ &result.declaration, &result.definition, &result.name }) |range| {
            range.start += @intCast(length);
            range.end += @intCast(length);
        }
        return result;
    }
};

/// Finds the names of exports objects in code.
const Search = struct {
    /// The modules whose object is only kept if something reads it, by the name of the object.
    modules: std.StringHashMapUnmanaged(u32) = .empty,
    /// A bit for each name, by a few of its bytes. In a minified bundle many words are as short
    /// as these names, and this tells nearly all of them apart without a look-up in the map.
    marks: [1 << 12]u64 = @splat(0),
    shortest: usize = std.math.maxInt(usize),
    longest: usize = 0,

    fn add(self: *Search, allocator: std.mem.Allocator, name: []const u8, module: u32) !void {
        try self.modules.put(allocator, name, module);
        const mark = markOf(name);
        self.marks[mark >> 6] |= @as(u64, 1) << @truncate(mark);
        self.shortest = @min(self.shortest, name.len);
        self.longest = @max(self.longest, name.len);
    }

    /// Of all bytes, for a name of four or fewer.
    fn markOf(name: []const u8) u18 {
        const last = name.len - 1;
        const bytes: u32 = @bitCast([4]u8{ name[0], name[last], name[name.len / 2], name[last / 2] });
        return @truncate((bytes *% 0x9E3779B1) >> 14);
    }

    /// The bit sets of the standard library take themselves by value. Asking one of this size
    /// copies it, and that for every word of the bundle.
    fn isMarked(self: *const Search, name: []const u8) bool {
        const mark = markOf(name);
        return self.marks[mark >> 6] >> @truncate(mark) & 1 != 0;
    }

    fn in(self: *const Search, text: []const u8) Finds {
        return .{ .search = self, .text = text };
    }

    /// The modules whose object `text` names, as often as it does.
    const Finds = struct {
        search: *const Search,
        text: []const u8,
        at: usize = 0,

        fn next(self: *Finds) ?u32 {
            const search = self.search;
            const text = self.text;
            var i = self.at;
            while (i < text.len) {
                if (!isNamePart(text[i])) {
                    i += 1;
                    continue;
                }
                const start = i;
                while (i < text.len and isNamePart(text[i])) i += 1;
                const word = text[start..i];
                if (word.len < search.shortest or word.len > search.longest or !search.isMarked(word)) continue;
                const module = search.modules.get(word) orelse continue;
                if (!isRead(text, start, i)) continue;
                self.at = i;
                return module;
            }
            self.at = i;
            return null;
        }
    };

    /// A short name can also be the name of a member, or a word of a text: 'An entity cannot ...'.
    /// Two words follow each other in code only when one of them is a keyword.
    fn isRead(text: []const u8, start: usize, end: usize) bool {
        const before = text[0..start];
        if (std.mem.endsWith(u8, before, ".") and !std.mem.endsWith(u8, before, "...")) return false;
        if (end + 1 >= text.len or text[end] != ' ' or !isNamePart(text[end + 1])) return true;
        for ([_][]const u8{ "in", "instanceof", "of", "as" }) |keyword| {
            const after = text[end + 1 ..];
            if (std.mem.startsWith(u8, after, keyword) and (after.len == keyword.len or !isNamePart(after[keyword.len]))) return true;
        }
        return false;
    }

    const name_parts = parts: {
        var set: [256]bool = undefined;
        for (&set, 0..) |*part, byte| part.* = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$' or byte >= 0x80;
        break :parts set;
    };

    fn isNamePart(byte: u8) bool {
        return name_parts[byte];
    }
};

/// The objects that something reads, by module. Several threads look through the code of the
/// modules, and all they write is that they have found a name.
const Readers = struct {
    search: *const Search,
    results: []const CompiledModule,
    read: []std.atomic.Value(bool),

    fn visit(self: *const Readers, text: []const u8) void {
        var finds = self.search.in(text);
        while (finds.next()) |module| self.read[module].store(true, .monotonic);
    }

    /// The code of one module apart from the definition of its own object, which only counts
    /// if the object is read.
    fn visitModule(self: *const Readers, index: usize) void {
        const result = self.results[index];
        const code = result.code orelse return;
        if (result.entry_chain) |chain| self.visit(chain);
        const object = result.exports_object orelse return self.visit(code);
        self.visit(code[0..object.declaration.start]);
        self.visit(code[object.declaration.end..object.definition.start]);
        self.visit(code[object.definition.end..]);
    }
};

/// The getters in the text of a definition, as `appendExportGetter` in esm_wrap.zig writes them.
const Getters = struct {
    text: []const u8,
    at: usize,

    const Getter = struct { name: []const u8, value: ExportsObject.Range };

    fn init(definition: []const u8) Getters {
        const start = std.mem.indexOfScalar(u8, definition, '{') orelse definition.len;
        return .{ .text = definition, .at = @min(start + 1, definition.len) };
    }

    fn next(self: *Getters) ?Getter {
        while (self.at < self.text.len and (self.text[self.at] == '\t' or self.text[self.at] == '\n')) self.at += 1;
        const key = self.at;
        if (key >= self.text.len or self.text[key] == '}') return null;
        const name = if (self.text[key] == '"' or self.text[key] == '[') name: {
            const quote = std.mem.indexOfScalarPos(u8, self.text, key, '"') orelse return null;
            self.at = stringEnd(self.text, quote);
            break :name self.text[quote + 1 .. self.at - 1];
        } else name: {
            while (self.at < self.text.len and Search.isNamePart(self.text[self.at])) self.at += 1;
            break :name self.text[key..self.at];
        };
        if (self.text[key] == '[') self.at += 1;
        const rest = self.text[self.at..];
        const opening: usize = for ([_][]const u8{ ": () => ", ":()=>", ": function() { return ", ":function(){return " }) |form| {
            if (std.mem.startsWith(u8, rest, form)) break form.len;
        } else return null;
        const start = self.at + opening;
        self.at = start;
        var depth: usize = 0;
        while (self.at < self.text.len) switch (self.text[self.at]) {
            '"', '\'', '`' => self.at = stringEnd(self.text, self.at),
            '(', '[', '{' => {
                depth += 1;
                self.at += 1;
            },
            ')', ']', '}' => {
                if (depth == 0) break;
                depth -= 1;
                self.at += 1;
            },
            ',', ';' => {
                if (depth == 0) break;
                self.at += 1;
            },
            else => self.at += 1,
        };
        const end = self.at;
        // A minified definition has no comma after the last getter.
        self.at = if (std.mem.indexOfScalarPos(u8, self.text, end, ',')) |comma| comma + 1 else self.text.len;
        return .{ .name = name, .value = .{ .start = @intCast(start), .end = @intCast(end) } };
    }

    fn stringEnd(text: []const u8, start: usize) usize {
        var i = start + 1;
        while (i < text.len and text[i] != text[start]) i += if (text[i] == '\\') 2 else 1;
        return @min(i + 1, text.len);
    }
};

/// What the getters of all objects return in the end.
const Values = struct {
    allocator: std.mem.Allocator,
    objects: std.StringHashMapUnmanaged(*Object) = .empty,

    const Value = struct { text: []const u8, state: enum { written, busy, final } = .written };
    const Object = struct {
        definition: []const u8,
        getters: std.StringHashMapUnmanaged(Value) = .empty,
    };

    fn add(self: *Values, name: []const u8, definition: []const u8) !void {
        const object = try self.allocator.create(Object);
        object.* = .{ .definition = definition };
        var getters: Getters = .init(definition);
        while (getters.next()) |getter|
            try object.getters.put(self.allocator, getter.name, .{ .text = getter.value.of(definition) });
        try self.objects.put(self.allocator, name, object);
    }

    fn final(self: *Values, value: *Value) std.mem.Allocator.Error![]const u8 {
        if (value.state != .written) return value.text;
        value.state = .busy;
        value.text = try self.withoutObjects(value.text);
        value.state = .final;
        return value.text;
    }

    /// `text` with the values of the getters in place of `exports_a.name`.
    fn withoutObjects(self: *Values, text: []const u8) ![]const u8 {
        var result: std.ArrayList(u8) = .empty;
        var copied: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == '"' or text[i] == '\'' or text[i] == '`') {
                i = Getters.stringEnd(text, i);
                continue;
            }
            if (!Search.isNamePart(text[i])) {
                i += 1;
                continue;
            }
            const start = i;
            while (i < text.len and Search.isNamePart(text[i])) i += 1;
            if (start > 0 and text[start - 1] == '.') continue;
            const object = self.objects.get(text[start..i]) orelse continue;
            const member = memberAt(text, i) orelse continue;
            const value = object.getters.getPtr(member.name) orelse continue;
            // Two modules that only pass on each other's name have no value.
            if (value.state == .busy) continue;
            const replacement = try self.final(value);
            const closed = start == 0 and member.end == text.len or for (replacement) |byte| {
                if (!Search.isNamePart(byte) and byte != '.') break false;
            } else true;
            try result.appendSlice(self.allocator, text[copied..start]);
            if (!closed) try result.append(self.allocator, '(');
            try result.appendSlice(self.allocator, replacement);
            if (!closed) try result.append(self.allocator, ')');
            copied = member.end;
            i = member.end;
        }
        if (copied == 0) return text;
        try result.appendSlice(self.allocator, text[copied..]);
        return result.items;
    }

    fn memberAt(text: []const u8, at: usize) ?struct { name: []const u8, end: usize } {
        if (at + 1 >= text.len) return null;
        if (text[at] == '.') {
            var end = at + 1;
            while (end < text.len and Search.isNamePart(text[end])) end += 1;
            return .{ .name = text[at + 1 .. end], .end = end };
        }
        if (!std.mem.startsWith(u8, text[at..], "[\"")) return null;
        const end = Getters.stringEnd(text, at + 1);
        if (end >= text.len or text[end] != ']') return null;
        return .{ .name = text[at + 2 .. end - 1], .end = end + 1 };
    }

    fn definitionOf(self: *Values, name: []const u8) ![]const u8 {
        const object = self.objects.get(name).?;
        const old = object.definition;
        var result: std.ArrayList(u8) = .empty;
        var copied: usize = 0;
        var getters: Getters = .init(old);
        while (getters.next()) |getter| {
            const text = try self.final(object.getters.getPtr(getter.name).?);
            if (text.ptr == getter.value.of(old).ptr) continue;
            try result.appendSlice(self.allocator, old[copied..getter.value.start]);
            try result.appendSlice(self.allocator, text);
            copied = getter.value.end;
        }
        if (copied == 0) return old;
        try result.appendSlice(self.allocator, old[copied..]);
        return result.items;
    }
};

/// `rest` is the other code of the bundle that can read an exports object.
pub fn remove(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    parallelism: usize,
    modules: []const *const Module,
    results: []CompiledModule,
    rest: []const u8,
    report: ?*const @import("metafile.zig").Report,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var search: Search = .{};
    var values: Values = .{ .allocator = a };
    const read = try a.alloc(std.atomic.Value(bool), results.len);
    @memset(read, .init(false));
    for (modules, results, 0..) |module, result, index| {
        const object = result.exports_object orelse continue;
        const code = result.code orelse continue;
        try values.add(object.name.of(code), object.definition.of(code));
        // The code for their readers is written later.
        if (module.is_entry_point or module.dynamic_importers.items.len != 0) {
            read[index] = .init(true);
        } else try search.add(a, object.name.of(code), @intCast(index));
    }
    if (values.objects.count() == 0) return;

    const readers: Readers = .{ .search = &search, .results = results, .read = read };
    readers.visit(rest);
    module_workers.forEach(io, parallelism, results.len, &readers, Readers.visitModule);

    // The getters of an object that is read may read others.
    var open: std.ArrayList(u32) = .empty;
    for (results, read, 0..) |result, *is_read, index|
        if (result.exports_object != null and result.code != null and is_read.raw) try open.append(a, @intCast(index));
    while (open.pop()) |index| {
        const result = results[index];
        var finds = search.in(try values.definitionOf(result.exports_object.?.name.of(result.code.?)));
        while (finds.next()) |module| {
            if (read[module].raw) continue;
            read[module].raw = true;
            try open.append(a, module);
        }
    }

    // The names in the maps above are parts of this code. The modules that follow are compared with them.
    var replaced: std.ArrayList([]const u8) = try .initCapacity(a, results.len);
    defer for (replaced.items) |code| allocator.free(code);
    var edits: TextEdits = .{};
    defer edits.deinit(allocator);
    for (results, read, modules) |*result, is_read, module| {
        const object = result.exports_object orelse continue;
        const code = result.code orelse continue;
        const unread = !is_read.raw;
        const definition = if (unread) "" else try values.definitionOf(object.name.of(code));
        if (unread or definition.ptr != object.definition.of(code).ptr) {
            const body = if (report) |r| r.body(module.index) else null;
            try rewriteObject(allocator, result, &edits, if (body) |b| b.marks() else &.{}, if (unread) "" else object.declaration.of(code), definition);
            replaced.appendAssumeCapacity(code);
        }
    }
}

/// The old code of the module belongs to the caller afterwards.
fn rewriteObject(allocator: std.mem.Allocator, result: *CompiledModule, edits: *TextEdits, boundaries: []Mapping, declaration: []const u8, definition: []const u8) !void {
    const code = result.code.?;
    const object = result.exports_object.?;
    const rewritten = try std.mem.concat(allocator, u8, &.{
        code[0..object.declaration.start],
        declaration,
        code[object.declaration.end..object.definition.start],
        definition,
        code[object.definition.end..],
    });
    errdefer allocator.free(rewritten);
    if (result.mappings != null or boundaries.len != 0) {
        edits.clear();
        for ([_]ExportsObject.Range{ object.declaration, object.definition }, [_][]const u8{ declaration, definition }) |range, text|
            try edits.replace(allocator, code, range.start, range.end - range.start, text);
        for (boundaries) |*point| point.* = edits.moveBoundary(point.*);
    }
    if (result.mappings) |mappings| {
        const kept = try allocator.alloc(Mapping, mappings.len);
        errdefer allocator.free(kept);
        var count: usize = 0;
        for (mappings) |mapping| {
            kept[count] = edits.move(mapping) orelse continue;
            count += 1;
        }
        result.mappings = try allocator.realloc(kept, count);
        allocator.free(mappings);
    }
    result.code = rewritten;
    result.exports_object = null;
}

fn expectDefinition(comptime definitions: []const [2][]const u8, name: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var values: Values = .{ .allocator = arena.allocator() };
    for (definitions) |definition| try values.add(definition[0], definition[1]);
    try std.testing.expectEqualStrings(expected, try values.definitionOf(name));
}

test "a getter takes over the value of the getter that it reads" {
    try expectDefinition(&.{
        .{ "exports_a", "__export(exports_a, {\n\tone: () => one$1,\n\t\"default\": () => (init_a(), _default),\n\t\"b-c\": () => dashed,\n});\n" },
        .{ "exports_b", "__export(exports_b, {\n\tone: () => exports_a.one,\n\ttwo: () => exports_a.default,\n});\n" },
        .{ "exports_c", "__export(exports_c, {\n\tdashed: () => exports_a[\"b-c\"],\n\tlost: () => exports_a.lost,\n\tone: () => (init_b(), exports_b.one),\n\ttwo: () => exports_b.two,\n});\n" },
    }, "exports_c", "__export(exports_c, {\n\tdashed: () => dashed,\n\tlost: () => exports_a.lost,\n\tone: () => (init_b(), one$1),\n\ttwo: () => (init_a(), _default),\n});\n");
}

test "getters of minified and ES5 code" {
    try expectDefinition(&.{
        .{ "a", "$x(a,{x:()=>(f)===true?(v):void 0,y:()=>r().y});" },
        .{ "b", "$x(b,{x:()=>a.x,y:()=>a.y,z:()=>q.a.x});" },
    }, "b", "$x(b,{x:()=>(f)===true?(v):void 0,y:()=>r().y,z:()=>q.a.x});");
    try expectDefinition(&.{
        .{ "a", "$x(a,{x:function(){return ({get k(){return 1;}})},s:function(){return r()[\",}\"]}});" },
        .{ "b", "$x(b,{s:function(){return a.s},x:function(){return a.x}});" },
    }, "b", "$x(b,{s:function(){return r()[\",}\"]},x:function(){return ({get k(){return 1;}})}});");
}

test "members and words of a text are no reads" {
    const allocator = std.testing.allocator;
    var search: Search = .{};
    defer search.modules.deinit(allocator);
    try search.add(allocator, "An", 7);
    for ([_][]const u8{ "f(An)", "return An", "[...An]", "k in An", "An in k", "An instanceof f", "x=An", "An.y", "for(k of An)" }) |code| {
        var finds = search.in(code);
        try std.testing.expectEqual(7, finds.next());
        try std.testing.expectEqual(null, finds.next());
    }
    for ([_][]const u8{ "x.An", "x?.An()", "'An entity'", "'An inner one'", "Any", "$An" }) |code| {
        var finds = search.in(code);
        try std.testing.expectEqual(null, finds.next());
    }
}

test "two modules that only pass on each other's name" {
    try expectDefinition(&.{
        .{ "a", "$x(a,{x:()=>b.x});" },
        .{ "b", "$x(b,{x:()=>a.x});" },
    }, "a", "$x(a,{x:()=>a.x});");
}

test "names of modules that have new code already are still compared" {
    const allocator = std.testing.allocator;
    // Enough names of one length for the map to compare some of them. The allocator unmaps a block of
    // this size when it is freed, so that reading it again is a crash.
    const count = 400;
    const padding: [128 * 1024]u8 = @splat(' ');
    var modules: [count]Module = undefined;
    var list: [count]*const Module = undefined;
    var results: [count]CompiledModule = @splat(.{});
    defer for (results) |result| result.deinit(allocator);
    var readers: std.ArrayList(u8) = .empty;
    defer readers.deinit(allocator);
    for (&modules, &list, &results, 0..) |*module, *item, *result, index| {
        module.* = .init(@fromBackingInt(@intCast(index)), "module.js");
        item.* = module;
        // Every other module passes on the value of the one before it, whose own object nobody reads.
        const passes_on = index % 2 == 1;
        if (passes_on) try readers.print(allocator, "use(exports_{d:0>3});", .{index});
        const start = "var exports_000={};".len;
        const definition = if (passes_on)
            try std.fmt.allocPrint(allocator, "$x(exports_{d:0>3},{{x:()=>exports_{d:0>3}.x}});", .{ index, index - 1 })
        else
            try std.fmt.allocPrint(allocator, "$x(exports_{d:0>3},{{x:()=>value{d}}});", .{ index, index });
        defer allocator.free(definition);
        result.code = try std.fmt.allocPrint(allocator, "var exports_{d:0>3}={{}};{s}{s}", .{ index, definition, padding });
        result.exports_object = .{
            .declaration = .{ .end = start },
            .definition = .{ .start = start, .end = @intCast(start + definition.len) },
            .name = .{ .start = 4, .end = 15 },
        };
    }
    try remove(allocator, std.testing.io, 4, &list, &results, readers.items, null);
    for (results, 0..) |result, index| {
        const expected = if (index % 2 == 0)
            try allocator.dupe(u8, "")
        else
            try std.fmt.allocPrint(allocator, "var exports_{d:0>3}={{}};$x(exports_{d:0>3},{{x:()=>value{d}}});", .{ index, index, index - 1 });
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, result.code.?, " "));
    }
}
