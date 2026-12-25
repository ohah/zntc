//! Host composition for the public bundler API. No build policy lives here.
const build = @import("application/build.zig");
pub const DiskOutput = @import("adapters/output/disk.zig");
const Host = struct {
    pub const builtins = @import("adapters/plugin/native.zig").builtins;
    pub const filesystem = @import("adapters/filesystem/filesystem.zig").system;
    pub const runtime = @import("adapters/runtime.zig").system;
    pub const cache = @import("adapters/cache/module_cache.zig");
};
pub const default_runtime = Host.runtime;
pub const default_inputs = @import("ports/inputs.zig").Inputs{
    .filesystem = Host.filesystem,
    .builtins = Host.builtins,
};
const app = build.Build(Host);
pub const Bundler = app.Bundler;
pub const BundleOptions = app.BundleOptions;
pub const incremental = struct {
    pub const IncrementalBundler = @import("application/incremental.zig").Incremental(Bundler, BundleOptions);
};
pub const RnAssetMetadata = build.RnAssetMetadata;
pub const ReactNativeBoolPreset = build.ReactNativeBoolPreset;
pub const RN_BOOL_PRESET = build.RN_BOOL_PRESET;
pub const defaultFormat = build.defaultFormat;
pub const splittingConflict = build.splittingConflict;
pub const RN_DEFAULT_ASSET_REGISTRY = build.RN_DEFAULT_ASSET_REGISTRY;
pub const RN_DEFAULT_BLOCK_LIST = build.RN_DEFAULT_BLOCK_LIST;
pub const OutputExports = build.OutputExports;
pub const ModuleCache = build.ModuleCache;
pub const MfBundleConfig = build.MfBundleConfig;
pub fn asyncLimitForJobs(max_threads: u32) ?@import("std").Io.Limit {
    return build.asyncLimitForJobs(max_threads, if (max_threads == 0) Host.runtime.cpuCount() else null);
}
pub const BundleResult = build.BundleResult;

test {
    _ = @import("tests/build_test.zig");
}
