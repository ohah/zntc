//! All nested builds and the resolver share the same input providers.
pub const Inputs = struct {
    filesystem: @import("filesystem.zig").FileSystem,
    builtins: @import("plugin.zig").Builtins,
};
