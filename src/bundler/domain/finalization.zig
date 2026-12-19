//! Final naming depends on the post-lowering graph snapshot. Split builds
//! with shaking defer naming to the individual chunks.
const std = @import("std");
pub const Action = enum { none, refresh, rename, mangle };
pub const Inputs = struct {
    split: bool,
    shake: bool,
    mutated: bool,
    dynamic: bool,
    mangle: bool,
};

pub fn select(state: Inputs) Action {
    if (state.shake and state.split) return .none;
    if (state.shake and state.mangle) return .mangle;
    if (state.dynamic or (!state.shake and state.mutated)) return if (state.mangle) .mangle else .rename;
    return if (state.mutated) .refresh else .none;
}

test "all finalization combinations preserve deferred naming and refreshed identities" {
    for (0..32) |bits| {
        const state = Inputs{ .split = bits & 1 != 0, .shake = bits & 2 != 0, .mutated = bits & 4 != 0, .dynamic = bits & 8 != 0, .mangle = bits & 16 != 0 };
        const action = select(state);
        const deferred = state.shake and state.split;
        const needs_names = state.dynamic or (if (state.shake) state.mangle else state.mutated);
        try std.testing.expectEqual(!deferred and needs_names and state.mangle, action == .mangle);
        try std.testing.expectEqual(!deferred and needs_names and !state.mangle, action == .rename);
        try std.testing.expectEqual(!deferred and !needs_names and state.mutated, action == .refresh);
        try std.testing.expectEqual(deferred or (!needs_names and !state.mutated), action == .none);
    }
}
