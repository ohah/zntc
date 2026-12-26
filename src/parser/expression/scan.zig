//! Inline import/export scanning helpers used while parsing expressions.

const std = @import("std");
const ast_mod = @import("../ast.zig");
const NodeIndex = ast_mod.NodeIndex;
const NodeList = ast_mod.NodeList;
const Span = @import("../../lexer/token.zig").Span;
const Kind = @import("../../lexer/token.zig").Kind;
const string_escape = @import("../../string_escape.zig");
const Parser = @import("../parser.zig").Parser;
const scan_results_mod = @import("../scan_results.zig");
const import_scanner = @import("../../bundler/domain/dependency/import_scanner.zig");
const import_specifier_unescape = @import("../import_specifier.zig");

/// `require('./a' + '.js')` and ``import(`./a.js`)`` name a file as well as a single string does. All
/// that comes after the parser looks for a single string, so the tree gets one.
pub fn foldConstantPath(self: *Parser, path: NodeIndex) void {
    if (self.ast.getNode(path).tag == .string_literal) return;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(self.allocator);
    if (!appendConstant(self, &text, path, 0)) return;
    var quoted: std.ArrayList(u8) = .empty;
    defer quoted.deinit(self.allocator);
    string_escape.appendJsonString(&quoted, self.allocator, text.items) catch return;
    const span = self.ast.addString(quoted.items) catch return;
    self.ast.nodes.items[@backingInt(path)] = .{ .tag = .string_literal, .span = span, .data = .{ .string_ref = span } };
}

fn appendConstant(self: *Parser, text: *std.ArrayList(u8), index: NodeIndex, depth: u32) bool {
    if (index.isNone() or depth > 64) return false;
    const node = self.ast.getNode(index);
    switch (node.tag) {
        .parenthesized_expression => return appendConstant(self, text, node.data.unary.operand, depth + 1),
        .binary_expression => return node.data.binary.flags == @backingInt(Kind.plus) and
            appendConstant(self, text, node.data.binary.left, depth + 1) and appendConstant(self, text, node.data.binary.right, depth + 1),
        .template_literal => if (node.data.list.len != 0) return false,
        .string_literal => {},
        else => return false,
    }
    const part = string_escape.decodeJsStringLiteral(self.allocator, self.ast.getText(node.span)) catch return false;
    defer self.allocator.free(part);
    text.appendSlice(self.allocator, part) catch return false;
    return true;
}

/// require("specifier") 호출을 감지하여 CJS import record를 추가한다.
/// call_expression이 생성되기 직전, callee(expr)와 arg_list가 확정된 시점에서 호출.
/// import_scanner.tryExtractRequire와 동일한 패턴을 인라인으로 검사한다.
pub fn scanRequireCall(self: *Parser, callee: NodeIndex, arg_list: NodeList, call_span: Span) void {
    // callee가 identifier_reference "require"인지 확인
    if (callee.isNone()) return;
    if (@backingInt(callee) >= self.ast.nodes.items.len) return;
    const callee_node = self.ast.nodes.items[@backingInt(callee)];
    if (callee_node.tag != .identifier_reference) return;
    const callee_text = self.ast.source[callee_node.span.start..callee_node.span.end];
    if (!std.mem.eql(u8, callee_text, "require")) return;

    // 인수가 정확히 1개인지 확인
    if (arg_list.len != 1) return;

    // 인수가 string_literal인지 확인
    if (arg_list.start >= self.ast.extra_data.items.len) return;
    const arg_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[arg_list.start]));
    if (arg_idx.isNone()) return;
    if (@backingInt(arg_idx) >= self.ast.nodes.items.len) return;
    foldConstantPath(self, arg_idx);
    const arg_node = self.ast.nodes.items[@backingInt(arg_idx)];
    if (arg_node.tag != .string_literal) return;

    // The table of strings moves when somebody adds one.
    const raw = self.ast.getTextStable(self.allocator, arg_node.span) catch return;
    const specifier = import_specifier_unescape.extract(self.allocator, raw);

    self.scan_import_records.append(self.allocator, .{
        .source_node = arg_idx,
        .specifier = specifier,
        .kind = .require,
        .span = import_scanner.positionOfPath(arg_node.span, call_span),
    }) catch {};
    self.scan_result.has_cjs_require = true;
}

/// 펼칠 import.meta.glob 호출이 있는 파일인지 알린다 (`graph/glob.zig`).
pub fn scanGlobCall(self: *Parser, call: NodeIndex) void {
    if (import_scanner.isImportMetaGlob(&self.ast, self.ast.getNode(call))) self.scan_result.has_import_meta_glob = true;
}

/// require.context(...) 호출을 감지하여 require_context 레코드를 생성한다. (#1579)
/// inline scan 시점에는 call_expression 노드가 아직 안 만들어져 있어 callee+args 직접 전달.
/// import_scanner.tryExtractRequireContextFromCallee 에 위임 후 ScanImportRecord 로 변환.
pub fn scanRequireContextCall(self: *Parser, callee: NodeIndex, arg_list: NodeList, call_span: Span) void {
    const ir = import_scanner.tryExtractRequireContextFromCallee(
        &self.ast,
        callee,
        arg_list.start,
        arg_list.len,
        call_span,
        self.scan_defines,
    ) orelse return;

    const mode: scan_results_mod.RequireContextMode = @fromBackingInt(@intCast(@backingInt(ir.context_mode)));
    self.scan_import_records.append(self.allocator, .{
        .specifier = ir.specifier,
        .kind = .require_context,
        .span = ir.span,
        .context_recursive = ir.context_recursive,
        .context_filter = ir.context_filter,
        .context_filter_flags = ir.context_filter_flags,
        .context_mode = mode,
        .context_invalid_reason = ir.context_invalid_reason,
    }) catch {};
    self.scan_result.has_cjs_require = true;
}

pub fn scanObjectDefinePropertyCjs(self: *Parser, callee: NodeIndex, arg_list: NodeList) void {
    if (callee.isNone() or @backingInt(callee) >= self.ast.nodes.items.len) return;
    const callee_node = self.ast.nodes.items[@backingInt(callee)];
    if (callee_node.tag != .static_member_expression) return;
    const e = callee_node.data.extra;
    if (e + 1 >= self.ast.extra_data.items.len) return;

    const obj_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
    const prop_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + 1]));
    if (obj_idx.isNone() or prop_idx.isNone()) return;
    if (@backingInt(obj_idx) >= self.ast.nodes.items.len or @backingInt(prop_idx) >= self.ast.nodes.items.len) return;
    const obj = self.ast.nodes.items[@backingInt(obj_idx)];
    const prop = self.ast.nodes.items[@backingInt(prop_idx)];
    if (obj.tag != .identifier_reference) return;
    if (!std.mem.eql(u8, self.ast.source[obj.span.start..obj.span.end], "Object")) return;
    if (!std.mem.eql(u8, self.ast.source[prop.span.start..prop.span.end], "defineProperty")) return;

    if (arg_list.len < 1 or arg_list.start >= self.ast.extra_data.items.len) return;
    const target_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[arg_list.start]));
    if (!isCjsExportTarget(self, target_idx)) return;

    self.scan_result.has_exports_dot = true;
    if (arg_list.len >= 2 and arg_list.start + 1 < self.ast.extra_data.items.len) {
        const key_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[arg_list.start + 1]));
        if (key_idx.isNone() or @backingInt(key_idx) >= self.ast.nodes.items.len) return;
        const key_node = self.ast.nodes.items[@backingInt(key_idx)];
        if (key_node.tag != .string_literal) return;
        const raw = self.ast.source[key_node.span.start..key_node.span.end];
        const key = import_scanner.stripQuotes(raw) orelse raw;
        if (std.mem.eql(u8, key, import_scanner.ES_MODULE_MARKER)) {
            self.scan_result.has_esmodule_marker = true;
        }
    }
}

/// new Worker(new URL("./worker.ts", import.meta.url)) 패턴을 inline scan으로 수집한다.
/// graph 후처리 AST walk를 피하기 위해 new_expression 생성 시점의 callee/args를 사용한다.
pub fn scanWorkerNewExpression(self: *Parser, callee_raw: NodeIndex, arg_list: NodeList) void {
    // 이 scan 은 **타입 소거 전** AST 를 본다. `new Worker!(new URL(...))` 의 callee 는
    // `Worker!`(ts_non_null) 이지만 타입 소거 후 런타임 의미는 `new Worker(...)` 와 같으므로,
    // 괄호 없는 타입 래퍼를 벗겨내고 판별해야 worker 자산을 놓치지 않는다. #4505 로 이 래퍼가
    // callee **안**에 머물게 되면서 여기까지 도달한다(예전엔 `!` 가 new 밖으로 새어나가
    // 애초에 new_expression 이 아니었다). 괄호(`new (Worker)(...)`)는 벗기지 않는다 —
    // optionalChainArglessNewHead 와 같은 규칙(괄호는 별개 노드).
    const callee = stripParenFreeTypeWrappers(self, callee_raw);
    if (!isIdentifierText(self, callee, "Worker") and !isIdentifierText(self, callee, "SharedWorker")) return;
    if (arg_list.len < 1 or arg_list.start >= self.ast.extra_data.items.len) return;

    const url_new_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[arg_list.start]));
    if (url_new_idx.isNone() or @backingInt(url_new_idx) >= self.ast.nodes.items.len) return;
    const url_new = self.ast.nodes.items[@backingInt(url_new_idx)];
    if (url_new.tag != .new_expression) return;

    const ue = url_new.data.extra;
    if (!self.ast.hasExtra(ue, 2)) return;
    const url_callee_idx = self.ast.readExtraNode(ue, 0);
    if (!isIdentifierText(self, url_callee_idx, "URL")) return;

    const url_args_len = self.ast.readExtra(ue, 2);
    if (url_args_len < 2) return;

    const url_args_start = self.ast.readExtra(ue, 1);
    if (url_args_start + 1 >= self.ast.extra_data.items.len) return;

    const spec_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[url_args_start]));
    const specifier = getStringLiteralText(self, spec_idx) orelse return;
    const spec_node = self.ast.getNode(spec_idx);

    const meta_url_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[url_args_start + 1]));
    if (!isImportMetaUrlNode(self, meta_url_idx)) return;

    const record: scan_results_mod.ScanImportRecord = .{
        .specifier = specifier,
        .kind = .worker,
        .span = spec_node.span,
        .url_span = url_new.span,
        .worker_module = arg_list.len >= 2 and arg_list.start + 1 < self.ast.extra_data.items.len and
            import_scanner.isModuleWorkerOptions(&self.ast, @fromBackingInt(@intCast(self.ast.extra_data.items[arg_list.start + 1]))),
    };
    // `scanAssetUrl` has seen the URL on its own already.
    for (self.scan_import_records.items) |*asset| {
        if (asset.kind != .asset_url or !std.meta.eql(asset.span, record.span)) continue;
        asset.* = record;
        return;
    }
    self.scan_import_records.append(self.allocator, record) catch {};
}

/// `new URL("./logo.png", import.meta.url)` names a file that has to be emitted.
pub fn scanAssetUrl(self: *Parser, callee: NodeIndex, arg_list: NodeList) void {
    const found = import_scanner.assetUrlOf(&self.ast, stripParenFreeTypeWrappers(self, callee), arg_list.start, arg_list.len) orelse return;
    self.scan_import_records.append(self.allocator, .{
        .specifier = found.specifier,
        .url_suffix = found.css_url_suffix,
        .kind = .asset_url,
        .span = found.span,
    }) catch {};
}

/// 괄호 없는 TS/Flow 타입 래퍼(`!`/`as T`/`satisfies T`/`<T>x`)를 모두 벗겨 안쪽 표현식을
/// 돌려준다 — 타입 소거 후 남는 JS 노드가 곧 런타임 대상이기 때문. depth 가드로 무한루프 방지.
fn stripParenFreeTypeWrappers(self: *const Parser, idx: NodeIndex) NodeIndex {
    var cur = idx;
    var guard: u32 = 0;
    while (guard < 100_000) : (guard += 1) {
        if (cur.isNone() or @backingInt(cur) >= self.ast.nodes.items.len) return cur;
        const node = self.ast.nodes.items[@backingInt(cur)];
        if (!ast_mod.Node.Tag.isParenFreeTypeWrapper(node.tag)) return cur;
        cur = node.data.unary.operand;
    }
    return cur;
}

fn isIdentifierText(self: *Parser, idx: NodeIndex, expected: []const u8) bool {
    if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return false;
    const node = self.ast.nodes.items[@backingInt(idx)];
    if (node.tag != .identifier_reference) return false;
    return std.mem.eql(u8, self.ast.source[node.span.start..node.span.end], expected);
}

fn getStringLiteralText(self: *Parser, idx: NodeIndex) ?[]const u8 {
    if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return null;
    const node = self.ast.nodes.items[@backingInt(idx)];
    if (node.tag != .string_literal) return null;
    const raw = self.ast.source[node.span.start..node.span.end];
    return import_scanner.stripQuotes(raw) orelse raw;
}

fn isImportMetaUrlNode(self: *Parser, idx: NodeIndex) bool {
    if (idx.isNone() or @backingInt(idx) >= self.ast.nodes.items.len) return false;
    const node = self.ast.nodes.items[@backingInt(idx)];
    if (node.tag != .static_member_expression) return false;

    const me = node.data.extra;
    if (!self.ast.hasExtra(me, 1)) return false;

    const obj_idx = self.ast.readExtraNode(me, 0);
    if (obj_idx.isNone() or @backingInt(obj_idx) >= self.ast.nodes.items.len) return false;
    const obj = self.ast.nodes.items[@backingInt(obj_idx)];
    if (obj.tag != .meta_property or obj.data.none != 0) return false;

    const prop_idx = self.ast.readExtraNode(me, 1);
    if (prop_idx.isNone() or @backingInt(prop_idx) >= self.ast.nodes.items.len) return false;
    const prop = self.ast.nodes.items[@backingInt(prop_idx)];
    return std.mem.eql(u8, self.ast.source[prop.span.start..prop.span.end], "url");
}

/// assignment_expression의 left에서 module.exports = ... / exports.x = ... 패턴을 감지한다.
/// import_scanner.isModuleExportsAssign / isExportsDotAssign / isEsModuleMarkerAssign 과
/// 같은 신호를 set 한다 (parser/import_scanner 두 경로 모두 ScanResult 채움).
pub fn scanAssignmentCjs(self: *Parser, left: NodeIndex) void {
    if (left.isNone()) return;
    if (@backingInt(left) >= self.ast.nodes.items.len) return;
    const left_node = self.ast.nodes.items[@backingInt(left)];
    if (left_node.tag != .static_member_expression) return;

    const me = left_node.data.extra;
    if (me + 1 >= self.ast.extra_data.items.len) return;

    // object: extra[0], property: extra[1]
    const obj_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[me]));
    if (obj_idx.isNone()) return;
    if (@backingInt(obj_idx) >= self.ast.nodes.items.len) return;
    const obj = self.ast.nodes.items[@backingInt(obj_idx)];

    const obj_text = if (obj.tag == .identifier_reference) self.ast.source[obj.span.start..obj.span.end] else "";

    if (std.mem.eql(u8, obj_text, "module")) {
        // module.exports = ...
        const prop_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[me + 1]));
        if (prop_idx.isNone()) return;
        if (@backingInt(prop_idx) >= self.ast.nodes.items.len) return;
        const prop = self.ast.nodes.items[@backingInt(prop_idx)];
        const prop_text = self.ast.source[prop.span.start..prop.span.end];
        if (std.mem.eql(u8, prop_text, "exports")) {
            self.scan_result.has_module_exports = true;
        }
    } else if (std.mem.eql(u8, obj_text, "exports")) {
        // exports.x = ...
        if (memberPropertyEqualsEsModule(self, me)) {
            self.scan_result.has_esmodule_marker = true;
        }
        self.scan_result.has_exports_dot = true;
    } else if (obj.tag == .static_member_expression) {
        const inner_me = obj.data.extra;
        if (inner_me + 1 >= self.ast.extra_data.items.len) return;
        const inner_obj_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[inner_me]));
        const inner_prop_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[inner_me + 1]));
        if (inner_obj_idx.isNone() or inner_prop_idx.isNone()) return;
        if (@backingInt(inner_obj_idx) >= self.ast.nodes.items.len or
            @backingInt(inner_prop_idx) >= self.ast.nodes.items.len) return;
        const inner_obj = self.ast.nodes.items[@backingInt(inner_obj_idx)];
        const inner_prop = self.ast.nodes.items[@backingInt(inner_prop_idx)];
        if (inner_obj.tag != .identifier_reference) return;
        const inner_obj_text = self.ast.source[inner_obj.span.start..inner_obj.span.end];
        const inner_prop_text = self.ast.source[inner_prop.span.start..inner_prop.span.end];
        if (std.mem.eql(u8, inner_obj_text, "module") and std.mem.eql(u8, inner_prop_text, "exports")) {
            // module.exports.x = ...
            if (memberPropertyEqualsEsModule(self, me)) {
                self.scan_result.has_esmodule_marker = true;
            }
            self.scan_result.has_exports_dot = true;
        }
    }
}

/// static_member_expression `obj.prop` 의 `me` extra index 에서 prop identifier 텍스트가
/// `__esModule` 인지. 호출자가 obj 식별을 끝낸 뒤 prop 부분만 확인할 때 사용.
fn memberPropertyEqualsEsModule(self: *Parser, me: u32) bool {
    if (me + 1 >= self.ast.extra_data.items.len) return false;
    const prop_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[me + 1]));
    if (prop_idx.isNone() or @backingInt(prop_idx) >= self.ast.nodes.items.len) return false;
    const prop = self.ast.nodes.items[@backingInt(prop_idx)];
    return std.mem.eql(u8, self.ast.source[prop.span.start..prop.span.end], import_scanner.ES_MODULE_MARKER);
}

fn isCjsExportTarget(self: *Parser, target_idx: NodeIndex) bool {
    if (target_idx.isNone() or @backingInt(target_idx) >= self.ast.nodes.items.len) return false;
    const target = self.ast.nodes.items[@backingInt(target_idx)];
    if (target.tag == .identifier_reference and std.mem.eql(u8, self.ast.source[target.span.start..target.span.end], "exports")) {
        return true;
    }
    if (target.tag != .static_member_expression) return false;
    const e = target.data.extra;
    if (e + 1 >= self.ast.extra_data.items.len) return false;
    const obj_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e]));
    const prop_idx: NodeIndex = @fromBackingInt(@intCast(self.ast.extra_data.items[e + 1]));
    if (obj_idx.isNone() or prop_idx.isNone()) return false;
    if (@backingInt(obj_idx) >= self.ast.nodes.items.len or @backingInt(prop_idx) >= self.ast.nodes.items.len) return false;
    const obj = self.ast.nodes.items[@backingInt(obj_idx)];
    const prop = self.ast.nodes.items[@backingInt(prop_idx)];
    return obj.tag == .identifier_reference and
        std.mem.eql(u8, self.ast.source[obj.span.start..obj.span.end], "module") and
        std.mem.eql(u8, self.ast.source[prop.span.start..prop.span.end], "exports");
}
