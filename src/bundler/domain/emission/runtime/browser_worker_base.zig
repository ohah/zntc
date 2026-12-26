//! The address of an output that is not an ES module, for workers, assets and `import.meta.url`.
//! A classic browser script only has document.currentScript during evaluation.
//! Capture it in the physical output, before any source function can launch a
//! worker or shadow the host globals. Module workers in ESM keep import.meta.
const std = @import("std");
const Output = @import("../compiler_output_program.zig");
const Holders = @import("../../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations;
const Module = @import("../../graph/module.zig").Module;
const Options = @import("../emitter.zig").EmitOptions;
const calls = @import("../../../../codegen/calls.zig");

const address =
    \\var base = (function(host) {
    \\  var doc = host.document;
    \\  return (doc && ((doc.currentScript && doc.currentScript.src) || doc.baseURI)) ||
    \\         (host.location && host.location.href)
;
const end =
    \\;
    \\})(typeof globalThis !== "undefined" ? globalThis : self);
;
const script_source = address ++ end;
/// Node loads this one, too. Without `require("url")`, which a bundler for browsers cannot resolve.
const commonjs_source = address ++
    \\ ||
    \\         "file://" + encodeURI(__filename.replace(/\\/g, "/").replace(/^(?!\/)/, "/")).replace(/[?#]/g, encodeURIComponent)
++ end;

pub fn needed(options: *const Options, modules: []const *const Module) bool {
    // An update cannot see a variable of the bundle. It asks the runtime for the address.
    if (options.format == .esm or @import("../emitter.zig").hasDevUrl(options)) return false;
    switch (options.platform) {
        .browser, .neutral => {},
        .node, .react_native => return false,
    }
    const workers = options.worker_map_per_module;
    for (modules) |module| {
        if (workers) |maps| if (maps.getPtr(module.path)) |map| {
            if (map.count() != 0) return true;
        };
        if (module.ast) |*ast| if (calls.readsImportMetaUrl(ast)) return true;
    }
    return false;
}

/// Select the single root declaration by its binding edge. The output program
/// owns its SID. Only the final name crosses into each source printer.
pub fn emit(a: std.mem.Allocator, output: *std.ArrayList(u8), holders: *Holders, options: *const Options) ![]const u8 {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var names: @import("../../../../transformer/es_helpers.zig").PrivateNameAllocator = .{ .allocator = arena };
    var reserved = holders.names.keyIterator();
    while (reserved.next()) |name| {
        const decoded = try @import("../../../../lexer/scanner.zig").Scanner.decodeIdentifierEscapesAlloc(arena, name.*);
        try names.reserved.put(arena, decoded, {});
    }
    const selected = try names.makeUniqueName(@import("../../symbol/namespace_holder_reservations.zig").worker_base_name);
    try holders.reserveDerived(selected);
    const loaded_by_node = options.format == .cjs or options.format == .umd;
    try output.appendSlice(a, try declare(arena, selected, loaded_by_node, options.minify_whitespace));
    return a.dupe(u8, selected);
}

/// The declaration of `name` with a line break behind it. The caller owns it.
pub fn declare(a: std.mem.Allocator, name: []const u8, loaded_by_node: bool, minify: bool) ![]const u8 {
    const program = try Output.Program.create(a, if (loaded_by_node) commonjs_source else script_source);
    defer program.destroy();
    const arena = program.arena.allocator();
    const ast = &program.ast;
    const root = ast.getNode(program.root);
    if (root.data.list.len != 1) return error.InvalidWorkerBase;
    const declaration = ast.nodes.items[ast.extra_data.items[root.data.list.start]];
    if (declaration.tag != .variable_declaration or ast.variableDeclarationKind(declaration) != .@"var" or
        ast.readExtra(declaration.data.extra, 2) != 1) return error.InvalidWorkerBase;
    const declarator = ast.nodes.items[ast.extra_data.items[ast.readExtra(declaration.data.extra, 1)]];
    if (declarator.tag != .variable_declarator) return error.InvalidWorkerBase;
    const binding = ast.readExtraNode(declarator.data.extra, 0);
    if (ast.getNode(binding).tag != .binding_identifier) return error.InvalidWorkerBase;
    const sid = program.analysis.symbol_ids.items[@backingInt(binding)] orelse return error.InvalidWorkerBase;
    const symbol = program.analysis.symbols.items[sid];
    const scope = program.analysis.scope_owner_map.get(@backingInt(program.root)) orelse return error.InvalidWorkerBase;
    if (symbol.kind != .variable_var or @backingInt(symbol.scope_id) != scope) return error.InvalidWorkerBase;

    try program.names.put(arena, sid, name);
    try program.validate();
    var codegen = @import("../../../../codegen/codegen.zig").Codegen.initWithOptions(arena, ast, .{
        .minify_whitespace = minify,
        .semantic_symbol_ids = program.analysis.symbol_ids.items,
        .semantic_symbols = program.analysis.symbols.items,
        .semantic_symbol_name_overrides = &program.names,
    });
    defer codegen.deinit();
    const code = std.mem.trimEnd(u8, try codegen.generate(program.root), "\n");
    return std.mem.concat(a, u8, &.{ code, "\n" });
}
