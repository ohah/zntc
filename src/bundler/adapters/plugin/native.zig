//! Native plugin factories wired into the build at the composition root.
const port = @import("../../ports/plugin.zig");
pub const builtins = port.Builtins{
    .helpers = @import("../../../runtime_helper_modules.zig").makePlugin,
    .codegen = @import("../../../transformer/plugins/rn_codegen_plugin.zig").plugin,
};
