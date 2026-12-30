//! ZNTC AST 공통 순회 유틸 — 자식 노드 iterator.
//!
//! `Node.Tag` 의 `dataKind` / `extraChildOffsets` / `extraListOffsets` 메타데이터를
//! 기반으로 **모든 레이아웃 (leaf / unary / binary / ternary / list / extra)** 의 자식
//! NodeIndex 를 순회한다. 이전에는 동일 5-arm switch 가 minify / transformer 하위 5 곳에
//! copy 되어 있었다 (#1646).
//!
//! 설계:
//!   - **iterator 패턴** — callback/return type 에 대해 중립. caller 가 `void` / `!void` /
//!     predicate short-circuit 모두 원하는 방식으로 제어.
//!   - **직계 자식만** — 재귀는 caller 가 처리 (호출자마다 재귀 조건 다름).
//!   - **bounds-safe** — out-of-range extra 참조는 skip (조용히 넘어감, caller 에서 별도
//!     추가 guard 가능, e.g. `parser_node_count` 필터).

const std = @import("std");
const ast_mod = @import("ast.zig");
const Ast = ast_mod.Ast;
const Node = ast_mod.Node;
const NodeIndex = ast_mod.NodeIndex;

/// node 의 직계 자식 NodeIndex 를 순회하는 iterator.
///
/// 사용 예:
/// ```zig
/// var it = ast_walk.children(ast, node);
/// while (it.next()) |child_idx| {
///     // 재귀나 predicate 는 caller 가 결정
/// }
/// ```
pub const ChildIterator = struct {
    ast: *const Ast,
    tag: Node.Tag,
    data: Node.Data,
    /// kind 별 의미 다름:
    ///   - binary/ternary: 0,1,2 번째 자식
    ///   - list: list 항목 인덱스 (0..list.len)
    ///   - extra: 0..child_offsets.len 은 child_offsets 인덱스,
    ///            그 이후는 child_offsets.len + list_offsets 인덱스
    cursor: u32 = 0,
    /// extra 의 list_offsets 처리 중인 리스트 상태.
    list_pos: u32 = 0,
    list_end: u32 = 0,
    in_list: bool = false,

    pub fn next(self: *ChildIterator) ?NodeIndex {
        switch (Node.Tag.dataKind(self.tag)) {
            .leaf => return null,
            .unary => {
                if (self.cursor != 0) return null;
                self.cursor = 1;
                return self.data.unary.operand;
            },
            .binary => switch (self.cursor) {
                0 => {
                    self.cursor = 1;
                    return self.data.binary.left;
                },
                1 => {
                    self.cursor = 2;
                    return self.data.binary.right;
                },
                else => return null,
            },
            .ternary => switch (self.cursor) {
                0 => {
                    self.cursor = 1;
                    return self.data.ternary.a;
                },
                1 => {
                    self.cursor = 2;
                    return self.data.ternary.b;
                },
                2 => {
                    self.cursor = 3;
                    return self.data.ternary.c;
                },
                else => return null,
            },
            .list => {
                const list = self.data.list;
                if (self.cursor >= list.len) return null;
                const extras = self.ast.extra_data.items;
                const pos = list.start + self.cursor;
                self.cursor += 1;
                if (pos >= extras.len) return null;
                return @fromBackingInt(@intCast(extras[pos]));
            },
            .extra => return self.nextExtraChild(),
        }
    }

    fn nextExtraChild(self: *ChildIterator) ?NodeIndex {
        const extras = self.ast.extra_data.items;
        const base = self.data.extra;
        const child_offs = Node.Tag.extraChildOffsets(self.tag);
        const list_offs = Node.Tag.extraListOffsets(self.tag);

        // 1단계: child_offsets (직접 NodeIndex 필드)
        while (self.cursor < child_offs.len) {
            const off = child_offs[self.cursor];
            self.cursor += 1;
            const idx = base + off;
            if (idx >= extras.len) continue;
            return @fromBackingInt(@intCast(extras[idx]));
        }

        // 2단계: list_offsets (간접 NodeIndex 리스트)
        while (true) {
            if (self.in_list) {
                if (self.list_pos < self.list_end) {
                    const raw = extras[self.list_pos];
                    self.list_pos += 1;
                    return @fromBackingInt(@intCast(raw));
                }
                self.in_list = false;
            }

            const list_idx = self.cursor - child_offs.len;
            if (list_idx >= list_offs.len) return null;
            const lo = list_offs[list_idx];
            self.cursor += 1;

            const start_idx = base + lo[0];
            const len_idx = base + lo[1];
            // start_idx/len_idx 둘 다 명시적 체크. 모든 현재 layout 에서 lo[0] < lo[1] 이라
            // 사실상 len_idx 체크만으로 충분하지만, 미래 layout 변경에 대한 방어.
            if (start_idx >= extras.len or len_idx >= extras.len) continue;
            const start = extras[start_idx];
            const len = extras[len_idx];
            const end = start + len;
            if (end > extras.len) continue;
            self.list_pos = start;
            self.list_end = end;
            self.in_list = true;
        }
    }
};

/// A value for nodes of one tree, with the calls of a hash map. A step that asks about most of the
/// nodes is several times faster with this one. `ensureNodes` first: it grows only when it has to.
pub fn NodeMap(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const empty: Self = .{};
        pub const Entry = struct { key_ptr: *const u32, value_ptr: *T };
        pub const GetOrPut = struct { value_ptr: *T, found_existing: bool };
        pub const Iterator = struct {
            map: *const Self,
            nodes: std.DynamicBitSetUnmanaged.Iterator(.{}),
            key: u32 = 0,

            pub fn next(self: *Iterator) ?Entry {
                self.key = @intCast(self.nodes.next() orelse return null);
                return .{ .key_ptr = &self.key, .value_ptr = &self.map.values[self.key] };
            }
        };

        pub const KeyIterator = struct {
            entries: Iterator,

            pub fn next(self: *KeyIterator) ?*const u32 {
                return if (self.entries.next()) |entry| entry.key_ptr else null;
            }
        };

        present: std.DynamicBitSetUnmanaged = .{},
        values: []T = &.{},
        len: usize = 0,

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.present.deinit(allocator);
            if (@sizeOf(T) != 0) allocator.free(self.values);
            self.* = .empty;
        }

        pub fn ensureNodes(self: *Self, allocator: std.mem.Allocator, nodes: usize) std.mem.Allocator.Error!void {
            if (nodes <= self.values.len) return;
            try self.present.resize(allocator, nodes, false);
            if (@sizeOf(T) == 0) self.values.len = nodes else self.values = try allocator.realloc(self.values, nodes);
        }

        pub fn count(self: *const Self) usize {
            return self.len;
        }

        pub fn contains(self: *const Self, node: u32) bool {
            return node < self.values.len and self.present.isSet(node);
        }

        pub fn get(self: *const Self, node: u32) ?T {
            return if (self.contains(node)) self.values[node] else null;
        }

        pub fn getPtr(self: *const Self, node: u32) ?*T {
            return if (self.contains(node)) &self.values[node] else null;
        }

        pub fn getOrPut(self: *Self, allocator: std.mem.Allocator, node: u32) std.mem.Allocator.Error!GetOrPut {
            if (node >= self.values.len) try self.ensureNodes(allocator, @max(@as(usize, node) + 1, self.values.len * 2));
            const found = self.present.isSet(node);
            if (!found) {
                self.present.set(node);
                self.len += 1;
            }
            return .{ .value_ptr = &self.values[node], .found_existing = found };
        }

        pub fn put(self: *Self, allocator: std.mem.Allocator, node: u32, value: T) std.mem.Allocator.Error!void {
            (try self.getOrPut(allocator, node)).value_ptr.* = value;
        }

        pub fn remove(self: *Self, node: u32) bool {
            if (!self.contains(node)) return false;
            self.present.unset(node);
            self.len -= 1;
            return true;
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            self.present.unsetAll();
            self.len = 0;
        }

        /// In the order of the node numbers.
        pub fn iterator(self: *const Self) Iterator {
            return .{ .map = self, .nodes = self.present.iterator(.{}) };
        }

        pub fn keyIterator(self: *const Self) KeyIterator {
            return .{ .entries = self.iterator() };
        }
    };
}

/// Puts the children of `node` on a stack so that the first one comes off first. These are the
/// children of `children` in its order, without a step per child and without empty slots.
pub fn pushChildren(allocator: std.mem.Allocator, ast: *const Ast, node: Node, stack: *std.ArrayList(NodeIndex)) std.mem.Allocator.Error!void {
    try appendOrdered(.reversed, allocator, ast, node, stack);
}

/// Appends the same children in source order. A caller can inspect the new
/// edges in that order and then pop the last child first, without a copy.
pub fn appendChildren(allocator: std.mem.Allocator, ast: *const Ast, node: Node, stack: *std.ArrayList(NodeIndex)) std.mem.Allocator.Error!void {
    try appendOrdered(.source, allocator, ast, node, stack);
}

const Order = enum { source, reversed };

// Specialize the child layout switch inside walkReachable so it can reuse
// the kind already read for its leaf check. Other walkers use the two
// out-of-line entry points above.
inline fn appendOrdered(comptime order: Order, allocator: std.mem.Allocator, ast: *const Ast, node: Node, stack: *std.ArrayList(NodeIndex)) std.mem.Allocator.Error!void {
    const extras = ast.extra_data.items;
    switch (node.tag.dataKind()) {
        .leaf => {},
        .unary => try pushChild(allocator, node.data.unary.operand, stack),
        .binary => {
            const pair = node.data.binary;
            try pushChild(allocator, if (order == .source) pair.left else pair.right, stack);
            try pushChild(allocator, if (order == .source) pair.right else pair.left, stack);
        },
        .ternary => {
            const triple = node.data.ternary;
            try pushChild(allocator, if (order == .source) triple.a else triple.c, stack);
            try pushChild(allocator, triple.b, stack);
            try pushChild(allocator, if (order == .source) triple.c else triple.a, stack);
        },
        .list => {
            try pushList(order, allocator, listItems(extras, node.data.list), stack);
        },
        .extra => {
            if (node.data.extra >= extras.len) return;
            const fields = extras[node.data.extra..];
            if (order == .source) try appendFields(order, allocator, node.tag, fields, stack);
            const lists = Node.Tag.extraListOffsets(node.tag);
            for (0..lists.len) |i| {
                const pair = lists[if (order == .source) i else lists.len - 1 - i];
                if (pair[0] >= fields.len or pair[1] >= fields.len) continue;
                const start = fields[pair[0]];
                const len = fields[pair[1]];
                if (start <= extras.len and len <= extras.len - start) try pushList(order, allocator, extras[start..][0..len], stack);
            }
            if (order == .reversed) try appendFields(order, allocator, node.tag, fields, stack);
        },
    }
}

fn appendFields(comptime order: Order, allocator: std.mem.Allocator, tag: Node.Tag, fields: []const u32, stack: *std.ArrayList(NodeIndex)) std.mem.Allocator.Error!void {
    const offsets = tag.extraChildOffsets();
    for (0..offsets.len) |i| {
        const offset = offsets[if (order == .source) i else offsets.len - 1 - i];
        if (offset < fields.len) try pushChild(allocator, @fromBackingInt(fields[offset]), stack);
    }
}

fn pushChild(allocator: std.mem.Allocator, child: NodeIndex, stack: *std.ArrayList(NodeIndex)) std.mem.Allocator.Error!void {
    if (!child.isNone()) try stack.append(allocator, child);
}

fn listItems(extras: []const u32, list: ast_mod.NodeList) []const u32 {
    const start = @min(list.start, extras.len);
    return extras[start..][0..@min(list.len, extras.len - start)];
}

fn pushList(comptime order: Order, allocator: std.mem.Allocator, list: []const u32, stack: *std.ArrayList(NodeIndex)) std.mem.Allocator.Error!void {
    if (list.len == 0) return;
    const slots = try stack.addManyAsSlice(allocator, list.len);
    for (list, 0..) |raw, i| slots[if (order == .source) i else list.len - 1 - i] = @fromBackingInt(raw);
}

/// node 의 직계 자식 NodeIndex 를 순회하는 iterator 를 만든다.
pub fn children(ast: *const Ast, node: Node) ChildIterator {
    return .{
        .ast = ast,
        .tag = node.tag,
        .data = node.data,
    };
}

/// Point the slot of `parent` that holds `old` at `new`.
pub fn replaceChild(ast: *Ast, parent: NodeIndex, old: NodeIndex, new: NodeIndex) bool {
    const node = &ast.nodes.items[@backingInt(parent)];
    const extras = ast.extra_data.items;
    switch (Node.Tag.dataKind(node.tag)) {
        .leaf => {},
        .unary => if (node.data.unary.operand == old) {
            node.data.unary.operand = new;
            return true;
        },
        .binary => inline for (.{ "left", "right" }) |field| if (@field(node.data.binary, field) == old) {
            @field(node.data.binary, field) = new;
            return true;
        },
        .ternary => inline for (.{ "a", "b", "c" }) |field| if (@field(node.data.ternary, field) == old) {
            @field(node.data.ternary, field) = new;
            return true;
        },
        .list => return replaceInList(extras, node.data.list.start, node.data.list.len, old, new),
        .extra => {
            const base = node.data.extra;
            for (Node.Tag.extraChildOffsets(node.tag)) |offset| if (extras[base + offset] == @backingInt(old)) {
                extras[base + offset] = @backingInt(new);
                return true;
            };
            for (Node.Tag.extraListOffsets(node.tag)) |offsets| {
                if (replaceInList(extras, extras[base + offsets[0]], extras[base + offsets[1]], old, new)) return true;
            }
        },
    }
    return false;
}

fn replaceInList(extras: []u32, start: u32, len: u32, old: NodeIndex, new: NodeIndex) bool {
    for (extras[start .. start + len]) |*slot| if (slot.* == @backingInt(old)) {
        slot.* = @backingInt(new);
        return true;
    };
    return false;
}

/// 바인딩 패턴 트리에서 leaf identifier 노드를 순회하는 iterator.
///
/// 방문 대상 (caller 가 tag 로 필터링):
///   - `binding_identifier` (정통 binding context)
///   - `identifier_reference`, `assignment_target_identifier` (cover-grammar 후 변환)
///
/// 자동 descend tags:
///   - 패턴 wrapper: `formal_parameter`, `formal_parameters`, `assignment_pattern`,
///     `assignment_target_with_default`, `binding_property`,
///     `assignment_target_property_identifier`, `assignment_target_property_property`
///   - 컨테이너: `array_pattern`, `object_pattern`, `array_assignment_target`, `object_assignment_target`
///   - rest: `rest_element`, `binding_rest_element`, `assignment_target_rest`, `spread_element`
///   - opt-in: `assignment_expression` (cover-grammar arrow param `(Foo = Bar()) =>`)
///
/// 이전에는 동일 패턴 walker 가 transformer / semantic / transpile 6 곳에 copy 되어
/// 있었다. 호출 측의 출력 타입이 다 달라서 (Span list / 이름 list / StringHashMap /
/// fixed buf) iterator 패턴으로 두고 wrapping 만 caller 가 결정.
pub const BindingIdentifierWalker = struct {
    pub const Options = struct {
        /// `(Foo = Bar()) =>` 같이 cover-grammar 로 패턴 자리에 남은 assignment_expression
        /// 의 LHS 를 binding 으로 본다. 일반 expression 컨텍스트의 `Foo = expr` 와 충돌하지
        /// 않게 caller 가 binding context 진입점에서만 켠다.
        cover_grammar_assignment: bool = false,
    };

    ast: *const Ast,
    allocator: std.mem.Allocator,
    options: Options,
    /// caller 가 만들어 주입한 stack. 첫 append 까지 alloc 안 함. 한도 없이 dynamic.
    /// caller 는 walker 사용 후 `stack.deinit(allocator)` 호출 책임.
    stack: std.ArrayList(NodeIndex),

    pub fn deinit(self: *BindingIdentifierWalker) void {
        self.stack.deinit(self.allocator);
    }

    pub fn next(self: *BindingIdentifierWalker) error{OutOfMemory}!?NodeIndex {
        while (self.stack.items.len > 0) {
            const idx = self.stack.pop().?;
            if (idx.isNone()) continue;
            const raw: u32 = @backingInt(idx);
            if (raw >= self.ast.nodes.items.len) continue;
            const node = self.ast.nodes.items[raw];
            switch (node.tag) {
                .binding_identifier,
                .identifier_reference,
                .assignment_target_identifier,
                => return idx,
                .formal_parameter => {
                    if (node.data.extra >= self.ast.extra_data.items.len) continue;
                    try self.push(@fromBackingInt(@intCast(self.ast.extra_data.items[node.data.extra])));
                },
                .formal_parameters,
                .array_pattern,
                .object_pattern,
                .array_assignment_target,
                .object_assignment_target,
                => try self.pushList(node.data.list),
                .assignment_pattern,
                .assignment_target_with_default,
                => try self.push(node.data.binary.left),
                .assignment_expression => {
                    if (self.options.cover_grammar_assignment) try self.push(node.data.binary.left);
                },
                .rest_element,
                .binding_rest_element,
                .assignment_target_rest,
                .spread_element,
                => try self.push(node.data.unary.operand),
                .assignment_target_property_identifier => try self.push(node.data.binary.left),
                .binding_property,
                .assignment_target_property_property,
                => {
                    const value = node.data.binary.right;
                    try self.push(if (value.isNone()) node.data.binary.left else value);
                },
                else => {},
            }
        }
        return null;
    }

    fn push(self: *BindingIdentifierWalker, idx: NodeIndex) error{OutOfMemory}!void {
        if (idx.isNone()) return;
        try self.stack.append(self.allocator, idx);
    }

    fn pushList(self: *BindingIdentifierWalker, list: ast_mod.NodeList) error{OutOfMemory}!void {
        if (list.start + list.len > self.ast.extra_data.items.len) return;
        // 역순으로 push 해서 다음 next() 호출이 list[0] 부터 보도록 한다.
        var i: u32 = list.len;
        while (i > 0) {
            i -= 1;
            const raw = self.ast.extra_data.items[list.start + i];
            try self.push(@fromBackingInt(@intCast(raw)));
        }
    }
};

/// ECMAScript ContainsExpression for parameter binding positions. Ordinary
/// default expressions and computed binding keys split the parameter/body env;
/// destructuring or rest syntax alone only makes arguments unmapped.
pub fn parameterListHasExpressions(allocator: std.mem.Allocator, tree: *const Ast, params: ast_mod.NodeList) error{OutOfMemory}!bool {
    const split = tree.nodeListSplitRest(params);
    for (split.elements) |raw| {
        if (try parameterHasExpressions(allocator, tree, @fromBackingInt(@intCast(raw)))) return true;
    }
    if (split.rest_operand) |rest| return parameterHasExpressions(allocator, tree, rest);
    return false;
}

pub fn parameterHasExpressions(allocator: std.mem.Allocator, tree: *const Ast, root: NodeIndex) error{OutOfMemory}!bool {
    if (root.isNone() or @backingInt(root) >= tree.nodes.items.len) return false;
    var pending: std.ArrayList(NodeIndex) = .empty;
    defer pending.deinit(allocator);
    try pending.append(allocator, root);
    while (pending.pop()) |idx| {
        if (idx.isNone() or @backingInt(idx) >= tree.nodes.items.len) continue;
        const node = tree.getNode(idx);
        switch (node.tag) {
            .formal_parameter => {
                const extra = node.data.extra;
                if (!tree.hasExtra(extra, ast_mod.FormalParameterExtra.default)) continue;
                const default_value: NodeIndex = @fromBackingInt(@intCast(tree.extra_data.items[extra + ast_mod.FormalParameterExtra.default]));
                if (!default_value.isNone()) return true;
                try pending.append(allocator, @fromBackingInt(@intCast(tree.extra_data.items[extra + ast_mod.FormalParameterExtra.pattern])));
            },
            .formal_parameters, .sequence_expression => {
                const list = node.data.list;
                if (list.start > tree.extra_data.items.len or list.len > tree.extra_data.items.len - list.start) continue;
                for (tree.extra_data.items[list.start .. list.start + list.len]) |raw| {
                    try pending.append(allocator, @fromBackingInt(@intCast(raw)));
                }
            },
            .parenthesized_expression => try pending.append(allocator, node.data.unary.operand),
            .assignment_pattern, .assignment_expression, .assignment_target_with_default => return true,
            .array_pattern, .array_assignment_target => {
                const split = tree.nodeListSplitRest(node.data.list);
                for (split.elements) |raw| try pending.append(allocator, @fromBackingInt(@intCast(raw)));
                if (split.rest_operand) |rest| try pending.append(allocator, rest);
            },
            .object_pattern, .object_assignment_target => {
                const split = tree.nodeListSplitRest(node.data.list);
                for (split.elements) |raw| {
                    const child_idx: NodeIndex = @fromBackingInt(@intCast(raw));
                    if (child_idx.isNone() or @backingInt(child_idx) >= tree.nodes.items.len) continue;
                    const child = tree.getNode(child_idx);
                    if (child.tag == .binding_property or child.tag == .assignment_target_property_property) {
                        const key = child.data.binary.left;
                        if (!key.isNone() and @backingInt(key) < tree.nodes.items.len and
                            tree.getNode(key).tag == .computed_property_key) return true;
                        try pending.append(allocator, child.data.binary.right);
                    } else if (child.tag == .assignment_target_property_identifier) {
                        if (!child.data.binary.right.isNone()) return true;
                    } else {
                        try pending.append(allocator, child_idx);
                    }
                }
                if (split.rest_operand) |rest| try pending.append(allocator, rest);
            },
            .rest_element, .spread_element, .binding_rest_element, .assignment_target_rest => try pending.append(allocator, node.data.unary.operand),
            .binding_property, .assignment_target_property_property => {
                const key = node.data.binary.left;
                if (!key.isNone() and @backingInt(key) < tree.nodes.items.len and
                    tree.getNode(key).tag == .computed_property_key) return true;
                try pending.append(allocator, node.data.binary.right);
            },
            .assignment_target_property_identifier => {
                if (!node.data.binary.right.isNone()) return true;
            },
            else => {},
        }
    }
    return false;
}

/// 바인딩 패턴 (포함 cover-grammar 결과) 의 leaf identifier 를 순회하는 iterator.
/// caller 는 반환된 walker 를 `defer w.deinit()` 해야 함.
pub fn bindingIdentifiers(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    idx: NodeIndex,
    options: BindingIdentifierWalker.Options,
) error{OutOfMemory}!BindingIdentifierWalker {
    var w: BindingIdentifierWalker = .{
        .ast = ast,
        .allocator = allocator,
        .options = options,
        .stack = .empty,
    };
    errdefer w.stack.deinit(allocator);
    if (!idx.isNone() and @backingInt(idx) < ast.nodes.items.len) {
        try w.stack.append(allocator, idx);
    }
    return w;
}

/// Names a statement declares in its enclosing function rather than in its own block.
pub const HoistedNames = struct {
    allocator: std.mem.Allocator,
    ast: *const Ast,
    /// Bindings of `var` declarations.
    variables: std.ArrayList(NodeIndex) = .empty,
    /// The `var` declarations themselves, one per entry of `variables`.
    declarations: std.ArrayList(NodeIndex) = .empty,
    /// Names of function declarations, which outside strict code also declare a `var`.
    functions: std.ArrayList(NodeIndex) = .empty,
    failed: bool = false,

    pub fn deinit(self: *HoistedNames) void {
        self.variables.deinit(self.allocator);
        self.declarations.deinit(self.allocator);
        self.functions.deinit(self.allocator);
    }

    fn visit(self: *HoistedNames, idx: NodeIndex, node: Node) WalkAction {
        self.collect(idx, node) catch {
            self.failed = true;
            return .stop;
        };
        return switch (node.tag) {
            .function_declaration,
            .function_expression,
            .arrow_function_expression,
            .class_declaration,
            .class_expression,
            .object_expression,
            => .skip_children,
            else => .descend,
        };
    }

    fn collect(self: *HoistedNames, idx: NodeIndex, node: Node) error{OutOfMemory}!void {
        switch (node.tag) {
            .variable_declaration => {
                if (self.ast.variableDeclarationKind(node) != .@"var") return;
                const start = self.ast.readExtra(node.data.extra, 1);
                const len = self.ast.readExtra(node.data.extra, 2);
                for (self.ast.extra_data.items[start..][0..len]) |raw| {
                    const declarator = self.ast.nodes.items[raw];
                    if (declarator.tag != .variable_declarator) continue;
                    var names = try bindingIdentifiers(self.allocator, self.ast, self.ast.readExtraNode(declarator.data.extra, 0), .{});
                    defer names.deinit();
                    while (try names.next()) |name| {
                        try self.variables.append(self.allocator, name);
                        try self.declarations.append(self.allocator, idx);
                    }
                }
            },
            .function_declaration => {
                const name = self.ast.readExtraNode(node.data.extra, ast_mod.FunctionExtra.name);
                if (!name.isNone()) try self.functions.append(self.allocator, name);
            },
            else => {},
        }
    }
};

/// The nodes a file evaluates with its own `this`, `arguments` and `return`.
/// Arrow functions are entered. Other functions and class bodies are not,
/// except for their computed keys.
pub const FileBodyWalker = struct {
    ast: *const Ast,
    allocator: std.mem.Allocator,
    pending: std.ArrayList(Item) = .empty,

    pub const Item = struct { index: NodeIndex, in_arrow: bool = false };

    pub fn init(allocator: std.mem.Allocator, ast: *const Ast, statements: []const NodeIndex) error{OutOfMemory}!FileBodyWalker {
        var self: FileBodyWalker = .{ .ast = ast, .allocator = allocator };
        errdefer self.deinit();
        for (statements) |statement| try self.pending.append(allocator, .{ .index = statement });
        return self;
    }

    pub fn deinit(self: *FileBodyWalker) void {
        self.pending.deinit(self.allocator);
    }

    pub fn next(self: *FileBodyWalker) error{OutOfMemory}!?Item {
        while (self.pending.pop()) |item| {
            if (item.index.isNone() or @backingInt(item.index) >= self.ast.nodes.items.len) continue;
            const node = self.ast.getNode(item.index);
            switch (node.tag) {
                .function_declaration, .function_expression, .function, .static_block, .ts_module_declaration => {},
                .method_definition, .property_definition, .accessor_property => {
                    // Only a computed key runs outside the member.
                    const key = self.ast.readExtraNode(node.data.extra, 0);
                    if (!key.isNone() and @backingInt(key) < self.ast.nodes.items.len and
                        self.ast.getNode(key).tag == .computed_property_key)
                        try self.pending.append(self.allocator, .{ .index = key, .in_arrow = item.in_arrow });
                },
                else => {
                    const in_arrow = item.in_arrow or node.tag == .arrow_function_expression;
                    var it = children(self.ast, node);
                    while (it.next()) |child| try self.pending.append(self.allocator, .{ .index = child, .in_arrow = in_arrow });
                },
            }
            return item;
        }
        return null;
    }
};

/// What a file reads from the function a CommonJS host runs it in.
pub const HostFunctionUses = struct {
    this_value: bool = false,
    arguments: bool = false,
    returns: bool = false,

    pub fn any(self: HostFunctionUses) bool {
        return self.this_value or self.arguments or self.returns;
    }
};

pub fn hostFunctionUses(allocator: std.mem.Allocator, ast: *const Ast) error{OutOfMemory}!HostFunctionUses {
    var uses: HostFunctionUses = .{};
    var walker: FileBodyWalker = .{ .ast = ast, .allocator = allocator };
    defer walker.deinit();
    for (topLevelStatementIndices(ast) orelse return uses) |raw| try walker.pending.append(allocator, .{ .index = @fromBackingInt(raw) });
    while (try walker.next()) |item| {
        const node = ast.getNode(item.index);
        switch (node.tag) {
            .this_expression => uses.this_value = true,
            .identifier_reference, .assignment_target_identifier => {
                if (std.mem.eql(u8, ast.getText(node.data.string_ref), "arguments")) uses.arguments = true;
            },
            .return_statement => if (!item.in_arrow) {
                uses.returns = true;
            },
            // Direct `eval` code reads the same `this`.
            .call_expression => {
                const callee = ast.readExtraNode(node.data.extra, 0);
                if (callee.isNone() or @backingInt(callee) >= ast.nodes.items.len) continue;
                const target = ast.getNode(callee);
                if (target.tag == .identifier_reference and std.mem.eql(u8, ast.getText(target.data.string_ref), "eval")) uses.this_value = true;
            },
            else => {},
        }
    }
    return uses;
}

pub fn hoistedNames(allocator: std.mem.Allocator, ast: *const Ast, statement: NodeIndex) error{OutOfMemory}!HoistedNames {
    var result: HoistedNames = .{ .allocator = allocator, .ast = ast };
    errdefer result.deinit();
    if (statement.isNone()) return result;
    try walkPreorderIterative(allocator, ast, statement, &result, HoistedNames.visit);
    if (result.failed) return error.OutOfMemory;
    return result;
}

/// `root` 서브트리에 raw `#x` private syntax (`private_field_expression` /
/// `private_identifier`) 가 남아 있는지 검사. transformer 가 lowering 했어야 할 노드가
/// codegen 까지 도달했는지 검증하는 debug invariant 용도 — 정상 코드 경로에서는 항상 false.
const RawPrivateCtx = struct { found: bool };

fn rawPrivateVisit(ctx: *RawPrivateCtx, idx: NodeIndex, node: Node) WalkAction {
    _ = idx;
    switch (node.tag) {
        .private_field_expression, .private_identifier => {
            ctx.found = true;
            return .stop;
        },
        else => return .descend,
    }
}

pub fn hasRawPrivateSyntax(ast: *const Ast, root: NodeIndex) bool {
    // 반복 순회(#4123): 깊은 좌결합 체인에서 재귀 시 스택 오버플로우. 이건 debug/safe
    // 전용 invariant(`assert(!hasRawPrivateSyntax(...))`) — OOM 시 false 반환(검사 skip, false
    // panic 회피; fast 에선 assert 자체가 compiled out).
    var c = RawPrivateCtx{ .found = false };
    walkPreorderIterative(ast.allocator, ast, root, &c, rawPrivateVisit) catch return false;
    return c.found;
}

/// AST 루트(마지막 program 노드)에서 도달 가능한 노드 인덱스를 pre-order로 수집한다.
/// transformer는 새 노드를 append하면서 이전 노드를 orphan으로 남길 수 있으므로,
/// post-transform 분석은 `ast.nodes.items` 전체 순회 대신 이 결과를 사용해야 한다.
pub fn collectReachableNodeIndices(allocator: std.mem.Allocator, ast: *const Ast) ![]u32 {
    const root_idx = ast.transformed_root orelse if (ast.nodes.items.len == 0)
        @as(NodeIndex, .none)
    else
        @as(NodeIndex, @fromBackingInt(@intCast(@as(u32, @intCast(ast.nodes.items.len - 1)))));
    return collectReachableNodeIndicesFrom(allocator, ast, root_idx);
}

/// Collect reachable nodes from an explicit root. Transform passes use this
/// before `transformed_root` is committed, when the root is already known but
/// the AST's last allocated node is only an arbitrary child or replacement.
pub fn collectReachableNodeIndicesFrom(allocator: std.mem.Allocator, ast: *const Ast, root_idx: NodeIndex) ![]u32 {
    return collectReachable(allocator, ast, root_idx, .structural);
}

/// Like `collectReachableNodeIndicesFrom`, plus the decorator lists that the
/// structural edges leave out. Use it on parser output, where a decorator can
/// hold classes and functions of its own.
pub fn collectReachableSourceNodeIndicesFrom(allocator: std.mem.Allocator, ast: *const Ast, root_idx: NodeIndex) ![]u32 {
    return collectReachable(allocator, ast, root_idx, .with_decorators);
}

/// The nodes that are reachable from `root_idx`, as a set for steps that follow each other
/// without changing the tree.
pub fn reachableSet(allocator: std.mem.Allocator, ast: *const Ast, root_idx: NodeIndex) std.mem.Allocator.Error!NodeMap(void) {
    var visited: NodeMap(void) = .empty;
    errdefer visited.deinit(allocator);
    try visited.ensureNodes(allocator, ast.nodes.items.len);
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(allocator);
    try markReachable(allocator, ast, root_idx, &visited.present, &stack);
    visited.len = visited.present.count();
    return visited;
}

/// Fill a cleared set using a reusable work stack. Only membership matters
/// here, so a list of children can be copied in its original order.
pub fn markReachable(allocator: std.mem.Allocator, ast: *const Ast, root: NodeIndex, live: *std.DynamicBitSetUnmanaged, stack: *std.ArrayList(NodeIndex)) std.mem.Allocator.Error!void {
    try walkReachable(.membership, allocator, ast, root, live, stack, null);
}

/// Appends what is reachable from `root_idx` and not in `visited` yet, in the same order as
/// `collectReachableNodeIndicesFrom`. Several roots cost one walk, also when they are nested.
pub fn appendReachable(allocator: std.mem.Allocator, ast: *const Ast, root_idx: NodeIndex, visited: *std.DynamicBitSet, result: *std.ArrayList(u32)) !void {
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(allocator);
    try walkReachable(.structural, allocator, ast, root_idx, &visited.unmanaged, &stack, result);
}

const Reachability = enum { membership, structural, with_decorators };

fn walkReachable(
    comptime mode: Reachability,
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    visited: *std.DynamicBitSetUnmanaged,
    stack: *std.ArrayList(NodeIndex),
    result: ?*std.ArrayList(u32),
) std.mem.Allocator.Error!void {
    std.debug.assert(visited.capacity() >= ast.nodes.items.len);
    stack.clearRetainingCapacity();
    const first = @backingInt(root);
    if (first >= ast.nodes.items.len or visited.isSet(first)) return;

    // A program can have many more statements than the depth of any of
    // them. Visit a list root's children in place rather than stacking them
    // all. Mark the root first so a back edge cannot start another pass.
    const single = [_]u32{first};
    const start = ast.nodes.items[first];
    const roots: []const u32 = if (start.tag.dataKind() == .list) blk: {
        if (mode != .membership) try result.?.append(allocator, first);
        visited.set(first);
        break :blk listItems(ast.extra_data.items, start.data.list);
    } else &single;
    for (roots) |entry| {
        try stack.append(allocator, @fromBackingInt(entry));
        while (stack.pop()) |idx| {
            const raw = @backingInt(idx);
            if (raw >= ast.nodes.items.len or visited.isSet(raw)) continue;
            // A reusable walker resets precisely the entries in result,
            // including after a partial failure. Append before marking.
            if (mode != .membership) try result.?.append(allocator, raw);
            visited.set(raw);
            const node = ast.nodes.items[raw];
            if (node.tag.dataKind() == .leaf) continue;
            if (mode == .membership) {
                try appendOrdered(.source, allocator, ast, node, stack);
            } else {
                // Decorators follow the structural children in preorder.
                if (mode == .with_decorators) try pushList(.reversed, allocator, decoratorList(ast, node), stack);
                try appendOrdered(.reversed, allocator, ast, node, stack);
            }
        }
    }
}

/// Independent walks of one immutable tree. Reset only nodes encountered on
/// the last walk, including after an allocation failure partway through it.
pub const SubtreeWalker = struct {
    ast: *const Ast,
    visited: std.DynamicBitSet,
    nodes: std.ArrayList(u32) = .empty,
    stack: std.ArrayList(NodeIndex) = .empty,

    pub fn init(allocator: std.mem.Allocator, ast: *const Ast) !SubtreeWalker {
        return .{ .ast = ast, .visited = try std.DynamicBitSet.initEmpty(allocator, ast.nodes.items.len) };
    }

    pub fn deinit(self: *SubtreeWalker) void {
        self.stack.deinit(self.visited.allocator);
        self.nodes.deinit(self.visited.allocator);
        self.visited.deinit();
    }

    /// Borrowed until the next call to walk.
    pub fn walk(self: *SubtreeWalker, root: NodeIndex) ![]const u32 {
        for (self.nodes.items) |raw| self.visited.unset(raw);
        self.nodes.clearRetainingCapacity();
        try walkReachable(.structural, self.visited.allocator, self.ast, root, &self.visited.unmanaged, &self.stack, &self.nodes);
        return self.nodes.items;
    }

    pub fn contains(self: *const SubtreeWalker, node: NodeIndex) bool {
        const raw = @backingInt(node);
        return raw < self.ast.nodes.items.len and self.visited.isSet(raw);
    }
};

/// The decorator list of a class, member or parameter; empty for other nodes.
fn decoratorList(ast: *const Ast, node: Node) []const u32 {
    const start_offset: u32, const len_offset: u32 = switch (node.tag) {
        .class_declaration, .class_expression => .{ ast_mod.ClassExtra.deco_start, ast_mod.ClassExtra.deco_len },
        .method_definition => .{ ast_mod.MethodExtra.deco_start, ast_mod.MethodExtra.deco_len },
        .property_definition, .accessor_property => .{ ast_mod.PropertyExtra.deco_start, ast_mod.PropertyExtra.deco_len },
        .formal_parameter => .{ ast_mod.FormalParameterExtra.deco_start, ast_mod.FormalParameterExtra.deco_len },
        else => return &.{},
    };
    const extras = ast.extra_data.items;
    if (!ast.hasExtra(node.data.extra, len_offset)) return &.{};
    const start: usize = ast.readExtra(node.data.extra, start_offset);
    const len: usize = ast.readExtra(node.data.extra, len_offset);
    if (start > extras.len or len > extras.len - start) return &.{};
    return extras[start..][0..len];
}

fn collectReachable(allocator: std.mem.Allocator, ast: *const Ast, root_idx: NodeIndex, comptime edges: Reachability) ![]u32 {
    if (ast.nodes.items.len == 0 or root_idx.isNone()) return &.{};

    var visited = try std.DynamicBitSet.initEmpty(allocator, ast.nodes.items.len);
    defer visited.deinit();

    var result: std.ArrayList(u32) = .empty;
    errdefer result.deinit(allocator);

    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(allocator);
    try walkReachable(edges, allocator, ast, root_idx, &visited.unmanaged, &stack, &result);
    return result.toOwnedSlice(allocator);
}

/// Direct statements of the program root. Namespace `export` nodes are
/// reachable descendants but are properties of the namespace IIFE, not ESM
/// exports of the containing file.
pub fn topLevelStatementIndices(ast: *const Ast) ?[]const u32 {
    if (ast.nodes.items.len == 0) return &.{};

    const root_idx = ast.transformed_root orelse @as(
        NodeIndex,
        @fromBackingInt(@intCast(@as(u32, @intCast(ast.nodes.items.len - 1)))),
    );
    if (root_idx.isNone() or @backingInt(root_idx) >= ast.nodes.items.len) return null;
    const root = ast.getNode(root_idx);
    if (root.tag != .program) return null;

    const list = root.data.list;
    const extras = ast.extra_data.items;
    if (list.start > extras.len or list.len > extras.len - list.start) return null;
    return extras[list.start .. list.start + list.len];
}

pub fn topLevelStatementMask(ast: *const Ast) !std.DynamicBitSet {
    // The scanners receive a module arena. This transient mask has its own
    // allocator so callers can release it before the module arena is retired.
    var mask = try std.DynamicBitSet.initEmpty(@import("../util/mod.zig").scratch_allocator, ast.nodes.items.len);
    const statements = topLevelStatementIndices(ast) orelse return mask;
    for (statements) |raw| {
        if (raw < ast.nodes.items.len) mask.set(raw);
    }
    return mask;
}

/// `walkPreorderIterative` 의 노드별 콜백 반환값.
pub const WalkAction = enum {
    /// 이 노드의 자식들을 마저 방문(일반 pre-order 하강).
    descend,
    /// 이 노드의 서브트리를 건너뜀(prune — 자식 push 안 함). 재귀판의 early `return` 대응.
    skip_children,
    /// 순회 전체를 즉시 종료. predicate short-circuit(첫 매치에서 멈춤) 대응.
    stop,
};

/// `root` 서브트리를 pre-order(자식 좌→우)로 **반복** 순회한다. 재귀 대신 명시 스택을 써서
/// 깊은 좌결합 체인(`a+b+c+…` 수천 항, #4123)에서도 스택 오버플로우가 없다.
/// `visit(ctx, idx, node)` 가 각 노드에서 호출돼 `WalkAction` 을 반환:
///   - `.descend` → 자식 방문, `.skip_children` → 서브트리 prune, `.stop` → 전체 종료.
/// 방문 순서와 prune 의미는 `var it = children(...); while(it.next())|c| recurse(c)` 재귀판과
/// 동일하다(스택에 자식을 역순 push → 좌→우 pop). `allocator` 는 스택 전용(보통
/// `ast.allocator`=parse_arena; 함수 종료 시 deinit). OOM 시 `error.OutOfMemory` 전파 —
/// 무한루프/부분상태 없음(호출자가 catch 로 보수적 처리 가능).
pub fn walkPreorderIterative(
    allocator: std.mem.Allocator,
    ast: *const Ast,
    root: NodeIndex,
    ctx: anytype,
    comptime visit: fn (@TypeOf(ctx), NodeIndex, Node) WalkAction,
) std.mem.Allocator.Error!void {
    var stack: std.ArrayList(NodeIndex) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, root);

    while (stack.pop()) |idx| {
        if (idx.isNone() or @backingInt(idx) >= ast.nodes.items.len) continue;
        const node = ast.nodes.items[@backingInt(idx)];
        switch (visit(ctx, idx, node)) {
            .stop => return,
            .skip_children => continue,
            .descend => {},
        }
        try pushChildren(allocator, ast, node, &stack);
    }
}

/// `node` 의 직계 자식을 `children` iterator 순서(좌→우) 그대로 `out` 에 수집한다(`out` 은 먼저
/// 비워짐). 반복 순회(#4123) 변환의 **sanctioned 공용 진입점** — 직접 `children()` 재귀가
/// 재유입되지 않도록 트리 순회 호출을 한 곳에 모은다(durability audit 의 iterative_safe 단일
/// 호출처). worklist(LIFO 스택)에 넣을 땐 호출자가 역순으로 push 해 소스 순서를 보존한다
/// (NodeIndex 스택이든 {idx,post} 같은 frame 스택이든 호출자가 wrapping 을 결정). `out` 은
/// none NodeIndex 도 그대로 담으므로(필터링 안 함), 호출자가 pop 시 `isNone` 가드를 둔다 —
/// `walkPreorderIterative`/`children` 의 의미와 일치.
pub fn collectChildrenInto(
    ast: *const Ast,
    node: Node,
    out: *std.ArrayList(NodeIndex),
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!void {
    out.clearRetainingCapacity();
    var it = children(ast, node);
    while (it.next()) |c| try out.append(allocator, c);
}

test "import and named export specifiers are reachable AST children" {
    var ast = Ast.init(std.testing.allocator, "");
    defer ast.deinit();

    const imported_span = try ast.addString("imported");
    const imported = try ast.addNode(.{
        .tag = .identifier_reference,
        .span = imported_span,
        .data = .{ .string_ref = imported_span },
    });
    const import_local_span = try ast.addString("localImport");
    const import_local = try ast.addNode(.{
        .tag = .identifier_reference,
        .span = import_local_span,
        .data = .{ .string_ref = import_local_span },
    });
    const import_specifier = try ast.addNode(.{
        .tag = .import_specifier,
        .span = import_local_span,
        .data = .{ .binary = .{ .left = imported, .right = import_local, .flags = 0 } },
    });
    const import_specifiers = try ast.addNodeList(&.{import_specifier});
    const import_source_span = try ast.addString("\"./dep\"");
    const import_source = try ast.addNode(.{
        .tag = .string_literal,
        .span = import_source_span,
        .data = .{ .string_ref = import_source_span },
    });
    const none = @backingInt(NodeIndex.none);
    const import_extra = try ast.addExtras(&.{ import_specifiers.start, import_specifiers.len, @backingInt(import_source), 0, 0, 0 });
    const import_node = try ast.addExtraNode(.import_declaration, import_source_span, import_extra);

    const local_span = try ast.addString("local");
    const local = try ast.addNode(.{
        .tag = .identifier_reference,
        .span = local_span,
        .data = .{ .string_ref = local_span },
    });
    const exported = try ast.addNode(.{
        .tag = .identifier_reference,
        .span = local_span,
        .data = .{ .string_ref = local_span },
    });
    const specifier = try ast.addNode(.{
        .tag = .export_specifier,
        .span = local_span,
        .data = .{ .binary = .{ .left = local, .right = exported, .flags = 0 } },
    });
    const specifiers = try ast.addNodeList(&.{specifier});
    const extra = try ast.addExtras(&.{ none, specifiers.start, specifiers.len, none, 0, 0 });
    const export_node = try ast.addExtraNode(.export_named_declaration, local_span, extra);
    const statements = try ast.addNodeList(&.{ import_node, export_node });
    const root = try ast.addListNode(.program, local_span, statements);
    ast.transformed_root = root;

    const reachable = try collectReachableNodeIndices(std.testing.allocator, &ast);
    defer std.testing.allocator.free(reachable);
    try std.testing.expect(std.mem.indexOfScalar(u32, reachable, @backingInt(imported)) != null);
    try std.testing.expect(std.mem.indexOfScalar(u32, reachable, @backingInt(import_local)) != null);
    try std.testing.expect(std.mem.indexOfScalar(u32, reachable, @backingInt(local)) != null);
    try std.testing.expect(std.mem.indexOfScalar(u32, reachable, @backingInt(exported)) != null);
}

test "top-level statement indices omit nested AST nodes and retain later imports" {
    const Parser = @import("parser.zig").Parser;
    const Scanner = @import("../lexer/scanner.zig").Scanner;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var scanner = try Scanner.init(
        arena.allocator(),
        "function Component() { const nested = () => 1; }\nimport styled from 'styled-components';\nexport const value = 1;",
    );
    var parser = Parser.init(arena.allocator(), &scanner);
    parser.configureFromExtension(".js");
    _ = try parser.parse();

    const statements = topLevelStatementIndices(&parser.ast) orelse return error.InvalidProgramRoot;
    try std.testing.expectEqual(@as(usize, 3), statements.len);
    try std.testing.expect(statements.len < parser.ast.nodes.items.len);
    try std.testing.expectEqual(.function_declaration, parser.ast.nodes.items[statements[0]].tag);
    try std.testing.expectEqual(.import_declaration, parser.ast.nodes.items[statements[1]].tag);
    try std.testing.expectEqual(.export_named_declaration, parser.ast.nodes.items[statements[2]].tag);
}

test "pushChildren gives the children of the iterator in its order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try @import("../lexer/scanner.zig").Scanner.init(a,
        \\import def, { a as b, c } from "x"; export * from "y"; export { b as d };
        \\@dec class K extends def { static #p = 1; get [c]() { return this.#p; } static { b(); } @dec m(x = 1, ...rest) {} }
        \\label: for (const [i, { j = i, ...k }] of [, 1, ...c]) { switch (i) { case 0: break label; default: continue; } }
        \\try { if (a?.b(...c)) throw new K(`q${b}w`); else do { a ||= async (z) => await z; } while (0); } catch ({ message }) {} finally { ; }
        \\enum E { A = 1, B } namespace N { export const v = <T,>(t: T) => t; } function* g() { yield* [function f() {}, /x/g, 1n, null]; }
    );
    var parser = @import("parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(".ts");
    _ = try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var kinds: [@typeInfo(Node.Tag.DataKind).@"enum".field_names.len]usize = @splat(0);
    var stack: std.ArrayList(NodeIndex) = .empty;
    for (parser.ast.nodes.items) |node| {
        kinds[@backingInt(node.tag.dataKind())] += 1;
        const marker: NodeIndex = @fromBackingInt(0);
        try stack.append(a, marker);
        try pushChildren(a, &parser.ast, node, &stack);
        var expected = children(&parser.ast, node);
        while (expected.next()) |child| if (!child.isNone()) try std.testing.expectEqual(child, stack.pop().?);
        try std.testing.expectEqual(marker, stack.pop().?);
        try std.testing.expectEqual(@as(usize, 0), stack.items.len);

        try stack.append(a, marker);
        try appendChildren(a, &parser.ast, node, &stack);
        try std.testing.expectEqual(marker, stack.items[0]);
        expected = children(&parser.ast, node);
        var position: usize = 1;
        while (expected.next()) |child| {
            if (child.isNone()) continue;
            try std.testing.expectEqual(child, stack.items[position]);
            position += 1;
        }
        try std.testing.expectEqual(position, stack.items.len);
        stack.clearRetainingCapacity();
    }
    for (kinds) |count| try std.testing.expect(count > 0);
}

test "a node map answers like a hash map, also when it has to grow" {
    const a = std.testing.allocator;
    var expected: std.AutoHashMapUnmanaged(u32, u64) = .empty;
    defer expected.deinit(a);
    var actual: NodeMap(u64) = .empty;
    defer actual.deinit(a);
    var set: NodeMap(void) = .empty;
    defer set.deinit(a);
    try actual.ensureNodes(a, 100);
    var random = std.Random.DefaultPrng.init(1);
    for (0..500) |i| {
        const node = random.random().uintLessThan(u32, 1000);
        const slot = try actual.getOrPut(a, node);
        try std.testing.expectEqual(expected.contains(node), slot.found_existing);
        slot.value_ptr.* = i;
        try expected.put(a, node, i);
        try set.put(a, node, {});
        if (i % 3 != 0) continue;
        const gone = random.random().uintLessThan(u32, 1200);
        try std.testing.expectEqual(expected.remove(gone), actual.remove(gone));
        _ = set.remove(gone);
    }
    try std.testing.expectEqual(expected.count(), actual.count());
    try std.testing.expectEqual(expected.count(), set.count());
    for (0..1100) |node| {
        try std.testing.expectEqual(expected.get(@intCast(node)), actual.get(@intCast(node)));
        try std.testing.expectEqual(expected.contains(@intCast(node)), set.contains(@intCast(node)));
    }
    var last: ?u32 = null;
    var entries = actual.iterator();
    while (entries.next()) |entry| {
        if (last) |previous| try std.testing.expect(previous < entry.key_ptr.*);
        try std.testing.expectEqual(expected.get(entry.key_ptr.*).?, entry.value_ptr.*);
        last = entry.key_ptr.*;
    }
    actual.clearRetainingCapacity();
    try std.testing.expectEqual(0, actual.count());
    for (0..1100) |node| try std.testing.expect(!actual.contains(@intCast(node)));
}

test "appendReachable walks nested roots once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try @import("../lexer/scanner.zig").Scanner.init(a, "function outer(x) { return function inner(y) { return x + y; }; }");
    var parser = @import("parser.zig").Parser.init(a, &scanner);
    const root = try parser.parse();
    const whole = try collectReachableNodeIndicesFrom(a, &parser.ast, root);
    var inner: NodeIndex = .none;
    for (whole) |raw| if (parser.ast.nodes.items[raw].tag == .function_expression) {
        inner = @fromBackingInt(raw);
    };
    try std.testing.expect(!inner.isNone());
    var visited = try std.DynamicBitSet.initEmpty(a, parser.ast.nodes.items.len);
    var nodes: std.ArrayList(u32) = .empty;
    try appendReachable(a, &parser.ast, root, &visited, &nodes);
    try std.testing.expectEqualSlices(u32, whole, nodes.items);
    try appendReachable(a, &parser.ast, inner, &visited, &nodes);
    try std.testing.expectEqual(whole.len, nodes.items.len);
}

test "subtree walker resets rejected parents and walks overlapping roots independently" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try @import("../lexer/scanner.zig").Scanner.init(a, "function outer(x) { return function inner(y) { return x + y; }; }");
    var parser = @import("parser.zig").Parser.init(a, &scanner);
    const root = try parser.parse();
    const whole = try collectReachableNodeIndicesFrom(a, &parser.ast, root);
    var inner: NodeIndex = .none;
    for (whole) |raw| if (parser.ast.nodes.items[raw].tag == .function_expression) {
        inner = @fromBackingInt(raw);
    };
    try std.testing.expect(!inner.isNone());
    const nested = try collectReachableNodeIndicesFrom(a, &parser.ast, inner);
    var walker = try SubtreeWalker.init(std.testing.allocator, &parser.ast);
    defer walker.deinit();
    try std.testing.expectEqualSlices(u32, whole, try walker.walk(root));
    try std.testing.expect(walker.contains(inner));
    try std.testing.expectEqualSlices(u32, nested, try walker.walk(inner));
    try std.testing.expect(!walker.contains(root));
    try std.testing.expect(!walker.contains(.none));
    try std.testing.expectEqual(@as(usize, 0), (try walker.walk(.none)).len);
    try std.testing.expect(!walker.contains(inner));
    try std.testing.expectEqualSlices(u32, whole, try walker.walk(root));
}

test "reachability handles class decorators only in source preorder" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scanner = try @import("../lexer/scanner.zig").Scanner.init(a, "@logged(1) class A { m() { return 2; } }");
    var parser = @import("parser.zig").Parser.init(a, &scanner);
    parser.configureFromExtension(".ts");
    const root = try parser.parse();
    try t.expectEqual(0, parser.errors.items.len);

    const tree = &parser.ast;
    const structural = try collectReachableNodeIndicesFrom(a, tree, root);
    const source = try collectReachableSourceNodeIndicesFrom(a, tree, root);
    var members = try reachableSet(a, tree, root);
    try t.expectEqual(structural.len, members.count());
    for (structural) |raw| try t.expect(members.contains(raw));
    try t.expect(source.len > structural.len);
    try t.expectEqualSlices(u32, structural, source[0..structural.len]);
    for (source[structural.len..]) |raw| try t.expect(!members.contains(raw));
}

test "reachability streams a wide list root without losing preorder or following back edges" {
    const a = std.testing.allocator;
    var ast = Ast.init(a, "");
    defer ast.deinit();
    const span = try ast.addString("x");
    const left = try ast.addLeafNode(.empty_statement, span, .{ .none = 0 });
    const right = try ast.addLeafNode(.empty_statement, span, .{ .none = 0 });
    const branch = try ast.addBinaryNode(.binary_expression, span, left, right, 0);
    const slots = try a.alloc(NodeIndex, 8192);
    defer a.free(slots);
    @memset(slots, branch);
    slots[1] = .none;
    slots[2] = @fromBackingInt(999);
    slots[3] = right;
    const list = try ast.addNodeList(slots);
    const root = try ast.addListNode(.program, span, list);
    ast.extra_data.items[list.start + 4] = @backingInt(root);

    // A copy of the root's child slots would take 32 KiB.
    var bytes: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&bytes);
    const s = fixed.allocator();
    const order = try collectReachableNodeIndicesFrom(s, &ast, root);
    try std.testing.expectEqualSlices(u32, &.{ @backingInt(root), @backingInt(branch), @backingInt(left), @backingInt(right) }, order);
    var members = try reachableSet(s, &ast, root);
    try std.testing.expectEqual(order.len, members.count());
    for (order) |raw| try std.testing.expect(members.contains(raw));
}

test "reachability resets a partial deep walk before retrying" {
    const a = std.testing.allocator;
    var ast = Ast.init(a, "");
    defer ast.deinit();
    const span = try ast.addString("x");
    const leaf = try ast.addLeafNode(.empty_statement, span, .{ .none = 0 });
    var root = leaf;
    for (0..16384) |_| root = try ast.addBinaryNode(.binary_expression, span, root, leaf, 0);

    var fail = std.testing.FailingAllocator.init(a, .{ .fail_index = 3, .resize_fail_index = 0 });
    var walker = try SubtreeWalker.init(fail.allocator(), &ast);
    defer walker.deinit();
    try std.testing.expectError(error.OutOfMemory, walker.walk(root));
    try std.testing.expect(walker.contains(root));
    fail.fail_index = std.math.maxInt(usize);
    const order = try walker.walk(root);
    try std.testing.expectEqual(ast.nodes.items.len, order.len);
    for (order, 0..) |raw, i| try std.testing.expectEqual(order.len - 1 - i, raw);
    var members = try reachableSet(a, &ast, root);
    defer members.deinit(a);
    try std.testing.expect(members.present.eql(walker.visited.unmanaged));
}
