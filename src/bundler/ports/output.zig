//! A sink implements write(Artifact). Bytes remain valid for the synchronous visit.
const OutputFile = @import("../domain/emission/output_file.zig").OutputFile;

pub const Artifact = struct {
    kind: enum { bundle, chunk, asset, sourcemap },
    path: []const u8,
    contents: []const u8,
    /// An eager source map lives as long as the bundle result. A lazy
    /// builder can reuse its JSON buffer on the next visit.
    map_from_result: bool = false,
    /// Chunk metadata is valid for the same lifetime as the bytes.
    chunk: ?*const OutputFile = null,
};

pub const Options = struct {
    /// null for a host with no single-file destination.
    single_path: ?[]const u8 = "bundle.js",
    maps: enum { none, eager, materialize } = .materialize,
    assets: bool = true,
};

pub const Stats = struct {
    files: usize = 0,
    code_bytes: usize = 0,
    asset_bytes: usize = 0,
};
