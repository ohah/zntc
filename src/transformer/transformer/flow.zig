//! Flow syntax lowering helpers for Transformer.

const std = @import("std");
const giveUp = @import("../failure.zig").giveUp;
const ast_mod = @import("../../parser/ast.zig");
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;
const token_mod = @import("../../lexer/token.zig");
const Span = token_mod.Span;
const es_helpers = @import("../es_helpers.zig");
const transformer_mod = @import("../transformer.zig");
const Transformer = transformer_mod.Transformer;
const Error = Transformer.Error;

/// Flow component with ref → 2개 statement로 변환:
///   function Name_withRef({...props}, ref) { ... }    ← pending_nodes
///   const Name = React.forwardRef(Name_withRef);       ← 반환값
///
/// extra = [name, params_start, params_len, body]
/// Flow component with ref: 파서가 생성한 2개 statement를 방문.
/// extra = [func_decl, const_decl]
/// func_decl은 pending_nodes에, const_decl은 반환.
fn flowComponentForwardRefArgument(self: *Transformer, const_decl: NodeIndex) NodeIndex {
    if (const_decl.isNone() or @backingInt(const_decl) >= self.ast.nodes.items.len) return .none;
    const declaration = self.ast.getNode(const_decl);
    if (declaration.tag != .variable_declaration) return .none;
    const variable_extra = declaration.data.extra;
    const extras = self.ast.extra_data.items;
    if (variable_extra + 2 >= extras.len or extras[variable_extra + 2] != 1) return .none;
    const declarators_start = extras[variable_extra + 1];
    if (declarators_start >= extras.len) return .none;
    const declarator_idx: NodeIndex = @fromBackingInt(@intCast(extras[declarators_start]));
    if (declarator_idx.isNone() or @backingInt(declarator_idx) >= self.ast.nodes.items.len) return .none;
    const declarator = self.ast.getNode(declarator_idx);
    if (declarator.tag != .variable_declarator) return .none;
    const declarator_extra = declarator.data.extra;
    if (declarator_extra + 2 >= extras.len) return .none;
    const call_idx: NodeIndex = @fromBackingInt(@intCast(extras[declarator_extra + 2]));
    if (call_idx.isNone() or @backingInt(call_idx) >= self.ast.nodes.items.len) return .none;
    const call = self.ast.getNode(call_idx);
    if (call.tag != .call_expression) return .none;
    const call_extra = call.data.extra;
    if (call_extra + 2 >= extras.len or extras[call_extra + 2] != 1) return .none;
    const args_start = extras[call_extra + 1];
    if (args_start >= extras.len) return .none;
    const argument: NodeIndex = @fromBackingInt(@intCast(extras[args_start]));
    if (argument.isNone() or @backingInt(argument) >= self.ast.nodes.items.len or
        self.ast.getNode(argument).tag != .identifier_reference) return .none;
    return argument;
}

fn updateFlowComponentName(self: *Transformer, identifier: NodeIndex, name_span: Span) void {
    if (identifier.isNone() or @backingInt(identifier) >= self.ast.nodes.items.len) return;
    const raw = @backingInt(identifier);
    const node = &self.ast.nodes.items[raw];
    if (node.tag != .binding_identifier and node.tag != .identifier_reference) return;
    node.span = name_span;
    node.data = .{ .string_ref = name_span };
}

pub fn visitFlowComponentWrapper(self: *Transformer, node: Node) Error!NodeIndex {
    const e = node.data.extra;
    const func_decl_idx = self.readNodeIdx(e, 0);
    const const_decl_idx = self.readNodeIdx(e, 1);

    // The parser-created helper name is not present in source text. Resolve it
    // against source identifiers before adding it to the semantic scope; the
    // ordinary Flow component binding remains unchanged.
    const func_decl = self.ast.getNode(func_decl_idx);
    const name_idx = self.readNodeIdx(func_decl.data.extra, ast_mod.FunctionExtra.name);
    const forward_ref_argument = flowComponentForwardRefArgument(self, const_decl_idx);
    var helper_output_name: ?es_helpers.ScopedSyntheticOutputName = null;
    if (!name_idx.isNone() and !forward_ref_argument.isNone()) {
        const old_name_span = self.ast.getNode(name_idx).data.string_ref;
        const old_name = self.ast.getText(old_name_span);
        const output_name: es_helpers.ScopedSyntheticOutputName = if (self.semantic_edit_enabled)
            try es_helpers.resolveScopedGeneratedOutputName(self, old_name, self.current_scope)
        else blk: {
            // Without semantic editing there is no trustworthy output scope,
            // so reserve names visible to direct eval anywhere in the source.
            break :blk .{
                .name = try es_helpers.resolveGeneratedNameAvoidingDynamicEval(self, old_name, .none),
                .late = false,
            };
        };
        helper_output_name = output_name;
        const resolved_name = output_name.name;
        // The parser-created argument predates this exact generated binding.
        // Consume its old reference/external provenance even when spelling
        // stays unchanged, before publishing the known helper SymbolId below.
        try self.removeSemanticReference(forward_ref_argument);
        if (!std.mem.eql(u8, old_name, resolved_name)) {
            const new_name_span = try self.ast.addString(resolved_name);
            updateFlowComponentName(self, name_idx, new_name_span);
            updateFlowComponentName(self, forward_ref_argument, new_name_span);
        }
    }

    // function Name_withRef 방문 (ES2015 lowering 등 적용)
    const new_func = try self.visitNode(func_decl_idx);
    try self.pending_nodes.append(self.allocator, new_func);

    // Publish the exact parser-created argument before visiting the const.
    // Lexical initialization lowering may wrap its initializer, so the
    // original declaration shape is no longer an output-identity authority.
    if (self.semantic_edit_enabled and !new_func.isNone()) {
        const output_func = self.ast.getNode(new_func);
        if (output_func.tag == .function_declaration) {
            const output_name = self.readNodeIdx(output_func.data.extra, ast_mod.FunctionExtra.name);
            const output_ref = forward_ref_argument;
            if (!output_name.isNone() and !output_ref.isNone()) {
                const symbol = try self.declareSyntheticInScope(output_name, node.span, .function_decl, self.current_scope);
                if (helper_output_name) |generated_name| {
                    if (generated_name.late)
                        es_helpers.markStandaloneLateSyntheticSymbol(
                            self,
                            symbol orelse return giveUp(self, "Flow component helper has no exact SymbolId", .{}),
                            .standalone_generated_binding,
                        );
                }
                try self.addSyntheticRefInScope(output_ref, symbol, self.current_scope, .{ .read = true });
            }
        }
    }
    // const Name = React.forwardRef(Name_withRef) 방문
    return try self.visitNode(const_decl_idx);
}
