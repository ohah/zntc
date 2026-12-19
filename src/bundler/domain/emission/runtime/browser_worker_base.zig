//! A classic browser script only has document.currentScript during evaluation.
//! Capture it in the physical output, before any source function can launch a
//! worker or shadow the host globals. Module workers in ESM keep import.meta.
const std = @import("std");
const Output = @import("../compiler_output_program.zig");
const Holders = @import("../../symbol/namespace_holder_reservations.zig").NamespaceHolderReservations;
const Module = @import("../../graph/module.zig").Module;
const Options = @import("../emitter.zig").EmitOptions;

const source =
    \\var base = (function(host) {
    \\  var doc = host.document;
    \\  return (doc && ((doc.currentScript && doc.currentScript.src) || doc.baseURI)) ||
    \\         (host.location && host.location.href);
    \\})(typeof globalThis !== "undefined" ? globalThis : self);
;

pub fn needed(options: *const Options, modules: []const *const Module) bool {
    if (options.platform != .browser or options.format == .esm) return false;
    const maps = options.worker_map_per_module orelse return false;
    if (maps.count() == 0) return false;
    for (modules) |module| if (maps.getPtr(module.path)) |map| {
        if (map.count() != 0) return true;
    };
    return false;
}

/// Select the single root declaration by its binding edge. The output program
/// owns its SID. Only the final name crosses into each source printer.
pub fn emit(a: std.mem.Allocator, output: *std.ArrayList(u8), holders: *Holders, minify: bool) ![]const u8 {
    const program = try Output.Program.create(a, source);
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

    var names: @import("../../../../transformer/es_helpers.zig").PrivateNameAllocator = .{ .allocator = arena };
    var reserved = holders.names.keyIterator();
    while (reserved.next()) |name| {
        const decoded = try @import("../../../../lexer/scanner.zig").Scanner.decodeIdentifierEscapesAlloc(arena, name.*);
        try names.reserved.put(arena, decoded, {});
    }
    const selected = try names.makeUniqueName("__zntcWorkerBase");
    try holders.reserveDerived(selected);
    try program.names.put(arena, sid, selected);
    try program.validate();
    var codegen = @import("../../../../codegen/codegen.zig").Codegen.initWithOptions(arena, ast, .{
        .minify_whitespace = minify,
        .semantic_symbol_ids = program.analysis.symbol_ids.items,
        .semantic_symbols = program.analysis.symbols.items,
        .semantic_symbol_name_overrides = &program.names,
    });
    defer codegen.deinit();
    const code = try codegen.generate(program.root);
    try output.appendSlice(a, code);
    if (!std.mem.endsWith(u8, code, "\n")) try output.append(a, '\n');
    return a.dupe(u8, selected);
}
