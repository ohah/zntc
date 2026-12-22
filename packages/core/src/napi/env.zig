//! Synchronous JS host adapter. No JS handles survive a call. Read each candidate
//! through the caller so it can register the path before observing its contents.
const std = @import("std");
const app_env = @import("zntc_lib").app.env;
const common = @import("common.zig");
const c = common.c;
const Value = c.napi_value;
const Env = c.napi_env;
const Allocator = std.mem.Allocator;

fn jsString(env: Env, bytes: []const u8) !Value {
    var result: Value = undefined;
    if (c.napi_create_string_utf8(env, bytes.ptr, bytes.len, &result) != c.napi_ok) return error.StringCreationFailed;
    return result;
}

fn set(env: Env, obj: Value, key: []const u8, value: []const u8) !void {
    if (c.napi_set_property(env, obj, try jsString(env, key), try jsString(env, value)) != c.napi_ok)
        return error.PropertyWriteFailed;
}

fn string(env: Env, value: Value, alloc: Allocator) ![]const u8 {
    return common.getStringArgAllowEmpty(env, value, alloc) orelse error.ExpectedString;
}

fn optionalString(env: Env, value: Value, alloc: Allocator) !?[]const u8 {
    var kind: c.napi_valuetype = undefined;
    if (c.napi_typeof(env, value, &kind) != c.napi_ok) return error.InvalidValue;
    if (kind == c.napi_null or kind == c.napi_undefined) return null;
    return try string(env, value, alloc);
}

fn element(env: Env, array: Value, i: u32) !Value {
    var item: Value = undefined;
    if (c.napi_get_element(env, array, i, &item) != c.napi_ok) return error.InvalidElement;
    return item;
}

fn length(env: Env, array: Value) !u32 {
    var len: u32 = 0;
    if (c.napi_get_array_length(env, array, &len) != c.napi_ok) return error.ExpectedArray;
    return len;
}

// Keep [] (no keys), [""] (all keys) and undefined (defaults) distinct.
fn prefixes(env: Env, opts: Value, alloc: Allocator) ![]const []const u8 {
    const list = common.getNamedProperty(env, opts, "envPrefixes") orelse return app_env.default_prefixes;
    const result = try alloc.alloc([]const u8, try length(env, list));
    for (result, 0..) |*item, i| item.* = try string(env, try element(env, list, @intCast(i)), alloc);
    return result;
}

/// JS passes Object.entries so inherited properties and object getters are
/// resolved on the JS side. Both keys and values are owned by the call arena.
fn entries(env: Env, pairs: Value, alloc: Allocator) !app_env.EnvMap {
    var map: app_env.EnvMap = .empty;
    const count = try length(env, pairs);
    for (0..count) |i| {
        const pair = try element(env, pairs, @intCast(i));
        const key = try string(env, try element(env, pair, 0), alloc);
        const value = try string(env, try element(env, pair, 1), alloc);
        try map.put(alloc, key, value);
    }
    return map;
}

const Reader = struct {
    env: Env,
    callback: Value,

    pub fn read(self: Reader, alloc: Allocator, name: []const u8) !?[]const u8 {
        var receiver: Value = undefined;
        if (c.napi_get_undefined(self.env, &receiver) != c.napi_ok) return error.InvalidReceiver;
        const args = [_]Value{try jsString(self.env, name)};
        var result: Value = undefined;
        if (c.napi_call_function(self.env, receiver, self.callback, 1, &args, &result) != c.napi_ok)
            return error.ReadFailed;
        return optionalString(self.env, result, alloc);
    }
};

pub const Host = struct {
    env: Env,
    shell: ?Value,
    prefixes: []const []const u8,
    values: ?app_env.EnvMap,

    pub fn init(env: Env, opts: Value, alloc: Allocator) !Host {
        const pairs = common.getNamedProperty(env, opts, "_envValues");
        return .{
            .env = env,
            .shell = common.getNamedProperty(env, opts, "_shell"),
            .prefixes = try prefixes(env, opts, alloc),
            .values = if (pairs) |list| try entries(env, list, alloc) else null,
        };
    }

    pub fn shellPort(self: *const Host) ?app_env.Shell {
        if (self.shell == null) return null;
        return .{ .context = self, .lookup = lookup };
    }

    fn lookup(context: *const anyopaque, alloc: Allocator, key: []const u8) !?[]const u8 {
        const self: *const Host = @ptrCast(@alignCast(context));
        const name = try jsString(self.env, key);
        var own = false;
        if (c.napi_has_own_property(self.env, self.shell.?, name, &own) != c.napi_ok) return error.ShellLookupFailed;
        if (!own) return null;
        var value: Value = undefined;
        if (c.napi_get_property(self.env, self.shell.?, name, &value) != c.napi_ok) return error.ShellLookupFailed;
        return optionalString(self.env, value, alloc);
    }
};

fn invoke(env: Env, info: c.napi_callback_info, comptime operation: enum { load, define, base }) !Value {
    var argc: usize = 3;
    var args: [3]Value = undefined;
    if (c.napi_get_cb_info(env, info, &argc, &args, null, null) != c.napi_ok or argc < (if (operation == .base) @as(usize, 1) else args.len))
        return error.MissingArguments;
    // Keep small calls off the heap. An onInput callback may reenter loadEnv,
    // so each invocation owns its buffer.
    var scratch: [4096]u8 = undefined;
    var first = std.heap.BufferFirstAllocator.init(&scratch, common.nativeAlloc());
    var arena = std.heap.ArenaAllocator.init(first.allocator());
    defer arena.deinit();
    const alloc = arena.allocator();
    if (operation == .base) {
        const raw = try string(env, args[0], alloc);
        return jsString(env, try app_env.normalizeBase(alloc, raw));
    }
    const mode = try string(env, args[0], alloc);
    var result: Value = undefined;
    if (c.napi_create_object(env, &result) != c.napi_ok) return error.ObjectCreationFailed;
    switch (operation) {
        .base => unreachable,
        .load => {
            const host = try Host.init(env, args[2], alloc);
            const tokens = common.getNamedProperty(env, args[2], "html");
            var html: app_env.EnvMap = .empty;
            const map = try app_env.loadFrom(alloc, .{
                .mode = mode,
                .prefixes = host.prefixes,
                .shell = host.shellPort(),
                .html = if (tokens != null) &html else null,
            }, Reader{ .env = env, .callback = args[1] });
            if (tokens) |obj| {
                for (html.keys(), html.values()) |key, value| try set(env, obj, key, value);
            }
            for (map.keys(), map.values()) |key, value| try set(env, result, key, value);
        },
        .define => {
            const base = try string(env, args[1], alloc);
            const map = try entries(env, args[2], alloc);
            const defines = try app_env.envToDefine(alloc, &map, mode, base);
            // Preserve the public API's enumeration order (whole object first).
            const object = defines[defines.len - 1];
            try set(env, result, object.key, object.value);
            for (defines[0 .. defines.len - 1]) |entry| try set(env, result, entry.key, entry.value);
        },
    }
    return result;
}

fn fail(env: Env, err: anyerror) Value {
    // Preserve fs errors and exceptions from onInput, including their JS stack.
    var pending = false;
    if (c.napi_is_exception_pending(env, &pending) == c.napi_ok and pending) return null;
    return common.throwError(env, @errorName(err));
}

pub fn load(env: Env, info: c.napi_callback_info) callconv(.c) Value {
    return invoke(env, info, .load) catch |err| fail(env, err);
}

pub fn define(env: Env, info: c.napi_callback_info) callconv(.c) Value {
    return invoke(env, info, .define) catch |err| fail(env, err);
}

pub fn normalizeAppBase(env: Env, info: c.napi_callback_info) callconv(.c) Value {
    return invoke(env, info, .base) catch |err| fail(env, err);
}
