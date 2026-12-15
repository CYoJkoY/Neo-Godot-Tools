const std = @import("std");
const lexer = @import("lexer.zig");

/// Nesting budget for recursive workspace lookups.
/// Postfix chains and expression groups, operators and containers use
/// allocator-backed stacks and do not consume this budget.
pub const max_nesting_depth = 64;

pub const Container = struct { kind: enum { array, dictionary }, first: ?usize = null };
pub const Entry = struct { key: ?usize = null, value: usize, next: ?usize = null, named_key: bool = false };
pub const Bounds = struct { start: usize, end: usize };

const Suffix = struct { kind: enum { cast, member, call, subscript }, token: usize, end: usize };

pub const Node = struct {
    start: usize,
    end: usize,
    value: NodeValue,
};

pub const Unary = struct { operator: usize, operand: usize };
pub const Await = struct { keyword: usize, operand: usize };
pub const Binary = struct { operator: usize, left: usize, right: usize };
pub const Conditional = struct { condition: usize, when_true: usize, when_false: usize };

pub const NodeValue = union(enum) {
    name: usize,
    literal: usize,
    node_path: Bounds,
    cast: struct { operand: usize, target: usize },
    member: struct { base: usize, name: usize },
    call: usize,
    subscript: struct { base: usize, index: usize },
    container: Container,
    group: usize,
    unary: Unary,
    await: Await,
    binary: Binary,
    conditional: Conditional,
};

pub const Tree = struct {
    nodes: std.ArrayList(Node) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    allocator: ?std.mem.Allocator = null,
    root: usize = 0,

    pub fn deinit(self: *Tree) void {
        const allocator = self.allocator orelse return;
        self.nodes.deinit(allocator);
        self.entries.deinit(allocator);
        self.allocator = null;
    }

    fn append(self: *Tree, allocator: std.mem.Allocator, node: Node) !usize {
        const index = self.nodes.items.len;
        try self.nodes.append(allocator, node);
        return index;
    }

    fn entry(self: *Tree, allocator: std.mem.Allocator, value: Entry) !usize {
        const index = self.entries.items.len;
        try self.entries.append(allocator, value);
        return index;
    }
};

pub const SceneChain = struct {
    atom: ?Bounds = null,
    calls: std.ArrayList(usize) = .empty,

    pub fn deinit(self: *SceneChain, allocator: std.mem.Allocator) void {
        self.calls.deinit(allocator);
    }

    pub fn collect(allocator: std.mem.Allocator, source: []const u16, tokens: []const lexer.Token, tree: *const Tree, root: usize) std.mem.Allocator.Error!?SceneChain {
        const parser = Parser{ .source = source, .tokens = tokens, .allocator = allocator, .tree = tree.* };
        var chain = SceneChain{};
        defer chain.deinit(allocator);
        var current = root;
        while (true) {
            const node = tree.nodes.items[current];
            switch (node.value) {
                .group => |inner| current = inner,
                .node_path => |bounds| {
                    chain.atom = bounds;
                    break;
                },
                .name => |index| {
                    if (!parser.is(index, "self")) return null;
                    break;
                },
                .call => |callee| {
                    const target = tree.nodes.items[callee];
                    const name = switch (target.value) {
                        .member => |access| access.name,
                        .name => |index| index,
                        else => return null,
                    };
                    if (!parser.is(name, "get_node") and !parser.is(name, "get_node_or_null")) return null;
                    if (target.end + 2 >= node.end or !parser.is(target.end, "(") or !parser.is(node.end - 1, ")")) return null;
                    try chain.calls.append(allocator, current);
                    if (target.value == .name) break;
                    current = target.value.member.base;
                },
                else => return null,
            }
        }
        if (chain.atom == null and chain.calls.items.len == 0) return null;
        const result = chain;
        chain.calls = .empty;
        return result;
    }

    pub fn append(allocator: std.mem.Allocator, path: *std.ArrayList(u16), argument: []const u16) std.mem.Allocator.Error!bool {
        if (argument.len == 0 or (path.items.len != 0 and argument[0] == '/')) return false;
        if (path.items.len != 0) try path.append(allocator, '/');
        try path.appendSlice(allocator, argument);
        return true;
    }
};

const Parser = struct {
    source: []const u16,
    tokens: []const lexer.Token,
    allocator: std.mem.Allocator,
    tree: Tree,
    suffixes: std.ArrayList(Suffix) = .empty,

    fn is(self: *const Parser, index: usize, ascii: []const u8) bool {
        const token = self.tokens[index];
        if (token.end > self.source.len) return false;
        const text = self.source[token.start..token.end];
        if (text.len != ascii.len) return false;
        for (text, ascii) |unit, byte| if (unit != byte) return false;
        return true;
    }

    fn name(self: *const Parser, index: usize) bool {
        if (self.tokens[index].kind != .identifier) return false;
        inline for (.{ "return", "if", "elif", "else", "while", "for", "in", "not", "and", "or", "as", "is", "await", "var", "const", "func", "extends" }) |keyword| {
            if (self.is(index, keyword)) return false;
        }
        const start = self.tokens[index].start;
        return start == 0 or self.source[start - 1] != '$';
    }

    fn opening(self: *Parser, lower: usize, end: usize) !?usize {
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(self.allocator);
        var cursor = end;
        while (cursor > lower) {
            cursor -= 1;
            const close: ?u8 = if (self.is(cursor, ")")) '(' else if (self.is(cursor, "]")) '[' else if (self.is(cursor, "}")) '{' else null;
            if (close) |unit| {
                try expected.append(self.allocator, unit);
                continue;
            }
            if (!self.is(cursor, "(") and !self.is(cursor, "[") and !self.is(cursor, "{")) continue;
            if (expected.items.len == 0 or !self.is(cursor, &.{expected.items[expected.items.len - 1]})) return null;
            expected.items.len -= 1;
            if (expected.items.len == 0) return cursor;
        }
        return null;
    }

    fn hasDollar(self: *const Parser, index: usize) bool {
        const start = self.tokens[index].start;
        return start > 0 and self.source[start - 1] == '$';
    }

    /// A string literal written with an engine prefix (`^`, `&`, `@` or `r`) is one
    /// value in GDScript, but the shared lexer emits the prefix and the string as
    /// two adjacent tokens. The generation-specific meaning is decided later by
    /// the literal value inference.
    fn prefixedLiteral(self: *const Parser, index: usize, end: usize) bool {
        if (index + 1 >= end or self.tokens[index + 1].kind != .string) return false;
        if (self.tokens[index].end != self.tokens[index + 1].start) return false;
        if (self.is(index, "^") or self.is(index, "&") or self.is(index, "@")) return true;
        return self.tokens[index].kind == .identifier and self.is(index, "r");
    }

    fn pathEnd(self: *const Parser, start: usize, end: usize) usize {
        const unique = self.is(start, "%") and start + 1 < end and self.tokens[start].end == self.tokens[start + 1].start;
        if (!self.hasDollar(start) and !unique) return start;
        const first = start + @as(usize, if (unique) 1 else 0);
        if (self.tokens[first].kind == .string) return first + 1;
        if (self.tokens[first].kind != .identifier) return start;
        var cursor = first + 1;
        while (cursor + 1 < end and self.is(cursor, "/") and self.tokens[cursor - 1].end == self.tokens[cursor].start) {
            const segment = cursor + 1;
            if (self.tokens[segment].kind == .identifier and self.tokens[cursor].end == self.tokens[segment].start) {
                cursor = segment + 1;
                continue;
            }
            if (segment + 1 < end and self.is(segment, ".") and self.is(segment + 1, ".") and
                self.tokens[cursor].end == self.tokens[segment].start and self.tokens[segment].end == self.tokens[segment + 1].start)
            {
                cursor = segment + 2;
                continue;
            }
            break;
        }
        return cursor;
    }

    fn trailingPath(self: *const Parser, lower: usize, end: usize) ?usize {
        var start = end;
        while (start > lower) {
            start -= 1;
            if (self.hasDollar(start)) return if (self.pathEnd(start, end) == end) start else null;
            if (self.is(start, "%") and self.pathEnd(start, end) == end) {
                if (start > lower and (self.tokens[start - 1].kind == .identifier or self.tokens[start - 1].kind == .number or self.is(start - 1, ")") or self.is(start - 1, "]"))) return null;
                return start;
            }
            if (start + 1 < end and self.tokens[start].end != self.tokens[start + 1].start) return null;
        }
        return null;
    }

    fn parse(self: *Parser, lower: usize, end: usize) std.mem.Allocator.Error!?usize {
        const mark = self.suffixes.items.len;
        defer self.suffixes.items.len = mark;
        const value = try self.run(.{ .parse = .{ .lower = lower, .end = end, .mark = self.suffixes.items.len } });
        return value.node;
    }

    fn stepParse(self: *Parser, frame: *Parse, frames: *std.ArrayList(Frame), values: *std.ArrayList(Value)) std.mem.Allocator.Error!?Value {
        switch (frame.stage) {
            .scan => {
                if (frame.end <= frame.lower or frame.end > self.tokens.len) {
                    self.suffixes.items.len = frame.mark;
                    return .{ .node = null };
                }
                frame.cursor = frame.end;
                frame.node = scan: {
                    while (frame.cursor > frame.lower) {
                        const last = frame.cursor - 1;
                        if (self.tokens[last].kind == .newline) {
                            frame.cursor = last;
                            continue;
                        }
                        if (self.trailingPath(frame.lower, frame.cursor)) |start| {
                            const bounds: Bounds = .{ .start = self.tokens[start].start, .end = self.tokens[last].end };
                            break :scan try self.tree.append(self.allocator, .{ .start = start, .end = frame.cursor, .value = .{ .node_path = bounds } });
                        }
                        if (last > frame.lower and self.is(last - 1, "%")) break :scan null;
                        if (frame.cursor == frame.lower + 2 and self.prefixedLiteral(frame.lower, frame.cursor)) {
                            break :scan try self.tree.append(self.allocator, .{ .start = frame.lower, .end = frame.cursor, .value = .{ .literal = frame.lower + 1 } });
                        }
                        if (self.tokens[last].kind == .string or self.tokens[last].kind == .number or self.is(last, "true") or self.is(last, "false") or self.is(last, "null")) {
                            break :scan try self.tree.append(self.allocator, .{ .start = last, .end = frame.cursor, .value = .{ .literal = last } });
                        }
                        if (self.name(last)) {
                            if (last > frame.lower and (self.is(last - 1, "as") or self.is(last - 1, "."))) {
                                try self.suffixes.append(self.allocator, .{ .kind = if (self.is(last - 1, "as")) .cast else .member, .token = last, .end = frame.cursor });
                                frame.cursor = last - 1;
                                continue;
                            }
                            break :scan try self.tree.append(self.allocator, .{ .start = last, .end = frame.cursor, .value = .{ .name = last } });
                        }
                        if (self.is(last, "]")) {
                            const open = try self.opening(frame.lower, frame.cursor) orelse break :scan null;
                            if (open == frame.lower or self.tokens[open - 1].kind == .newline) {
                                frame.stage = .after_container;
                                try frames.append(self.allocator, .{ .container = .{ .context = .{ .start = open, .end = frame.cursor } } });
                                return null;
                            }
                            if (open >= frame.lower + 2 and self.name(open - 1) and self.is(open - 2, "as")) {
                                try self.suffixes.append(self.allocator, .{ .kind = .cast, .token = open - 1, .end = frame.cursor });
                                frame.cursor = open - 2;
                                continue;
                            }
                            try self.suffixes.append(self.allocator, .{ .kind = .subscript, .token = open, .end = frame.cursor });
                            frame.cursor = open;
                            continue;
                        }
                        if (self.is(last, "}")) {
                            const open = try self.opening(frame.lower, frame.cursor) orelse break :scan null;
                            frame.stage = .after_container;
                            try frames.append(self.allocator, .{ .container = .{ .context = .{ .start = open, .end = frame.cursor } } });
                            return null;
                        }
                        if (!self.is(last, ")")) break :scan null;
                        const open = try self.opening(frame.lower, frame.cursor) orelse break :scan null;
                        if (open > frame.lower and (self.name(open - 1) or self.is(open - 1, ")"))) {
                            try self.suffixes.append(self.allocator, .{ .kind = .call, .token = open, .end = frame.cursor });
                            frame.cursor = open;
                            continue;
                        }
                        frame.open = open;
                        frame.group_end = last;
                        frame.stage = .after_group;
                        try frames.append(self.allocator, .{ .operation = .{ .context = .{ .start = open + 1, .end = last } } });
                        return null;
                    }
                    break :scan null;
                };
                frame.stage = .drain;
                return self.drainParse(frame, frames);
            },
            .after_group => {
                const value = values.pop().?.expression;
                const first = self.skip(frame.open + 1, frame.group_end);
                if (value != null and self.tree.nodes.items[value.?.node].start == first and self.skip(value.?.next, frame.group_end) == frame.group_end) {
                    frame.node = try self.tree.append(self.allocator, .{ .start = frame.open, .end = frame.cursor, .value = .{ .group = value.?.node } });
                } else {
                    frame.node = null;
                }
                frame.stage = .drain;
                return self.drainParse(frame, frames);
            },
            .after_container => {
                frame.node = values.pop().?.node;
                frame.stage = .drain;
                return self.drainParse(frame, frames);
            },
            .after_subscript => {
                const index = values.pop().?.expression;
                const complete = if (index) |value| self.skip(value.next, frame.suffix.end - 1) == frame.suffix.end - 1 else false;
                if (complete) {
                    const value = index.?;
                    const base = frame.open;
                    frame.node = try self.tree.append(self.allocator, .{ .start = self.tree.nodes.items[base].start, .end = frame.suffix.end, .value = .{ .subscript = .{ .base = base, .index = value.node } } });
                } else {
                    frame.node = null;
                }
                frame.stage = .drain;
                return self.drainParse(frame, frames);
            },
            .drain => return self.drainParse(frame, frames),
        }
    }

    fn drainParse(self: *Parser, frame: *Parse, frames: *std.ArrayList(Frame)) std.mem.Allocator.Error!?Value {
        while (self.suffixes.items.len > frame.mark) {
            const suffix = self.suffixes.pop().?;
            if (frame.node) |base| {
                switch (suffix.kind) {
                    .cast => frame.node = try self.tree.append(self.allocator, .{ .start = self.tree.nodes.items[base].start, .end = suffix.end, .value = .{ .cast = .{ .operand = base, .target = suffix.token } } }),
                    .member => frame.node = try self.tree.append(self.allocator, .{ .start = self.tree.nodes.items[base].start, .end = suffix.end, .value = .{ .member = .{ .base = base, .name = suffix.token } } }),
                    .call => frame.node = try self.tree.append(self.allocator, .{ .start = self.tree.nodes.items[base].start, .end = suffix.end, .value = .{ .call = base } }),
                    .subscript => {
                        frame.open = base;
                        frame.suffix = suffix;
                        frame.stage = .after_subscript;
                        try frames.append(self.allocator, .{ .operation = .{ .context = .{ .start = suffix.token + 1, .end = suffix.end - 1 } } });
                        return null;
                    },
                }
                continue;
            }
            if (suffix.kind == .subscript) {
                frame.suffix = suffix;
                frame.stage = .after_container;
                try frames.append(self.allocator, .{ .container = .{ .context = .{ .start = suffix.token, .end = suffix.end } } });
                return null;
            }
        }
        self.suffixes.items.len = frame.mark;
        return .{ .node = frame.node };
    }

    const Expression = struct { node: usize, next: usize };
    const Context = struct { start: usize, end: usize, precedence: u8 = 0 };
    const Operator = struct { text: []const u8, precedence: u8 };
    /// Precedence of `in` in the operator table below. Godot 4's content-test
    /// `not in` shares it (`PREC_CONTENT_TEST`).
    const membership_precedence = 8;
    const operators = [_]Operator{
        .{ .text = "or", .precedence = 5 },                     .{ .text = "||", .precedence = 5 },
        .{ .text = "and", .precedence = 6 },                    .{ .text = "&&", .precedence = 6 },
        .{ .text = "in", .precedence = membership_precedence }, .{ .text = "==", .precedence = 9 },
        .{ .text = "!=", .precedence = 9 },                     .{ .text = "<", .precedence = 9 },
        .{ .text = "<=", .precedence = 9 },                     .{ .text = ">", .precedence = 9 },
        .{ .text = ">=", .precedence = 9 },                     .{ .text = "|", .precedence = 10 },
        .{ .text = "^", .precedence = 11 },                     .{ .text = "&", .precedence = 12 },
        .{ .text = "<<", .precedence = 13 },                    .{ .text = ">>", .precedence = 13 },
        .{ .text = "+", .precedence = 14 },                     .{ .text = "-", .precedence = 14 },
        .{ .text = "*", .precedence = 15 },                     .{ .text = "/", .precedence = 15 },
        .{ .text = "%", .precedence = 15 },                     .{ .text = "**", .precedence = 18 },
        .{ .text = "is", .precedence = 19 },
    };

    fn precedence(self: *const Parser, index: usize) ?u8 {
        for (operators) |operator| if (self.is(index, operator.text)) return operator.precedence;
        return null;
    }

    fn skip(self: *const Parser, start: usize, end: usize) usize {
        var index = start;
        while (index < end and self.tokens[index].kind == .newline) index += 1;
        return index;
    }

    fn closing(self: *Parser, start: usize, end: usize) !?usize {
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(self.allocator);
        for (start..end) |index| {
            const open: ?u8 = if (self.is(index, "(")) ')' else if (self.is(index, "[")) ']' else if (self.is(index, "{")) '}' else null;
            if (open) |unit| {
                try expected.append(self.allocator, unit);
                continue;
            }
            if (!self.is(index, ")") and !self.is(index, "]") and !self.is(index, "}")) continue;
            if (expected.items.len == 0 or !self.is(index, &.{expected.items[expected.items.len - 1]})) return null;
            expected.items.len -= 1;
            if (expected.items.len == 0) return index;
        }
        return null;
    }

    /// Frame of the explicit expression machine. Every recursive call becomes a
    /// frame on an allocator-backed stack, so nesting is limited by memory rather
    /// than the native call stack.
    const Frame = union(enum) {
        parse: Parse,
        operation: Operation,
        container: ContainerState,
    };

    const Parse = struct {
        lower: usize,
        end: usize,
        mark: usize,
        stage: enum { scan, after_group, after_container, after_subscript, drain } = .scan,
        cursor: usize = 0,
        node: ?usize = null,
        open: usize = 0,
        group_end: usize = 0,
        suffix: Suffix = .{ .kind = .call, .token = 0, .end = 0 },
    };

    /// `stage` is the resumable position of the operator loop. `left` is the
    /// accumulated operand; `pending` remembers the operand an operator belongs
    /// to while its right side is parsed.
    const Operation = struct {
        context: Context,
        stage: enum { start, operand, after_ternary_condition, after_ternary_right, after_cast } = .start,
        left: Expression = .{ .node = 0, .next = 0 },
        operator: usize = 0,
        /// Godot 4 parses `x not in y` as `not (x in y)`. The `not` token is
        /// kept here so the membership binary can be wrapped once its right
        /// operand is complete. Godot 3 rejects the form while parsing.
        negation: ?usize = null,
        unary: bool = false,
        condition: usize = 0,
        operand_end: usize = 0,
        operand_from_parse: bool = false,
        started: bool = false,
    };

    const ContainerState = struct {
        context: Context,
        value: Container = .{ .kind = .array },
        previous: ?usize = null,
        style: ?bool = null,
        cursor: usize = 0,
        entry_start: usize = 0,
        first: ?usize = null,
        stage: enum { entries, after_entry, after_value, finish } = .entries,
        initialized: bool = false,
        key: usize = 0,
        named: bool = false,
    };

    const Value = struct { node: ?usize = null, expression: ?Expression = null };

    fn run(self: *Parser, initial: Frame) std.mem.Allocator.Error!Value {
        var frames: std.ArrayList(Frame) = .empty;
        defer frames.deinit(self.allocator);
        var values: std.ArrayList(Value) = .empty;
        defer values.deinit(self.allocator);
        try frames.append(self.allocator, initial);
        while (frames.items.len > 0) {
            const frame = &frames.items[frames.items.len - 1];
            const result: ?Value = switch (frame.*) {
                .parse => |*state| try self.stepParse(state, &frames, &values),
                .operation => |*state| try self.stepOperation(state, &frames, &values),
                .container => |*state| try self.stepContainer(state, &frames, &values),
            };
            if (result) |value| {
                _ = frames.pop();
                try values.append(self.allocator, value);
            }
        }
        return if (values.items.len == 1) values.pop().? else .{};
    }

    fn expression(self: *Parser, start: usize, end: usize) std.mem.Allocator.Error!?usize {
        const mark = self.suffixes.items.len;
        defer self.suffixes.items.len = mark;
        const value = try self.run(.{ .operation = .{ .context = .{ .start = start, .end = end } } });
        const expression_value = value.expression orelse return null;
        return if (self.skip(expression_value.next, end) == end) expression_value.node else null;
    }

    fn stepOperation(self: *Parser, frame: *Operation, frames: *std.ArrayList(Frame), values: *std.ArrayList(Value)) std.mem.Allocator.Error!?Value {
        const context = frame.context;
        switch (frame.stage) {
            .start => {
                const start = self.skip(context.start, context.end);
                if (start >= context.end) return .{};
                frame.context.start = start;
                if (self.is(start, "await") or self.is(start, "yield")) {
                    frame.operator = start;
                    frame.unary = true;
                    frame.stage = .operand;
                    try frames.append(self.allocator, .{ .operation = .{ .context = .{ .start = start + 1, .end = context.end, .precedence = 17 } } });
                    return null;
                }
                const logical = self.is(start, "not") or self.is(start, "!");
                const sign = self.is(start, "+") or self.is(start, "-") or self.is(start, "~");
                if (logical or sign) {
                    frame.operator = start;
                    frame.unary = true;
                    frame.stage = .operand;
                    try frames.append(self.allocator, .{ .operation = .{ .context = .{ .start = start + 1, .end = context.end, .precedence = if (logical) 7 else 16 } } });
                    return null;
                }
                frame.stage = .operand;
                return self.beginOperand(frame, frames);
            },
            .operand => {
                const raw = values.pop().?;
                const operand = if (frame.operand_from_parse) operand: {
                    const node = raw.node orelse return .{};
                    // The operand must start at the operand's first token.
                    if (self.tree.nodes.items[node].start != frame.context.start) return .{};
                    break :operand Expression{ .node = node, .next = frame.operand_end };
                } else raw.expression orelse return .{};
                frame.operand_from_parse = false;
                if (frame.unary and (self.is(frame.operator, "await") or self.is(frame.operator, "yield"))) {
                    const node = try self.tree.append(self.allocator, .{ .start = frame.operator, .end = operand.next, .value = .{ .await = .{ .keyword = frame.operator, .operand = operand.node } } });
                    frame.left = .{ .node = node, .next = operand.next };
                    frame.started = true;
                } else if (frame.unary) {
                    const node = try self.tree.append(self.allocator, .{ .start = frame.operator, .end = operand.next, .value = .{ .unary = .{ .operator = frame.operator, .operand = operand.node } } });
                    frame.left = .{ .node = node, .next = operand.next };
                    frame.started = true;
                } else if (frame.started) {
                    const binary = try self.tree.append(self.allocator, .{ .start = self.tree.nodes.items[frame.left.node].start, .end = operand.next, .value = .{ .binary = .{ .operator = frame.operator, .left = frame.left.node, .right = operand.node } } });
                    // `not in` spans the whole content test, starting at the left operand
                    // (Godot resets the operator's extents to the previous operand).
                    const node = if (frame.negation) |negation|
                        try self.tree.append(self.allocator, .{ .start = self.tree.nodes.items[frame.left.node].start, .end = operand.next, .value = .{ .unary = .{ .operator = negation, .operand = binary } } })
                    else
                        binary;
                    frame.left = .{ .node = node, .next = operand.next };
                } else {
                    frame.left = operand;
                    frame.started = true;
                }
                return self.advance(frame, frames);
            },
            .after_ternary_condition => {
                const condition = values.pop().?.expression orelse return .{};
                const separator = self.skip(condition.next, context.end);
                if (separator >= context.end or !self.is(separator, "else")) return .{};
                frame.operator = separator;
                frame.condition = condition.node;
                frame.stage = .after_ternary_right;
                try frames.append(self.allocator, .{ .operation = .{ .context = .{ .start = separator + 1, .end = context.end, .precedence = 4 } } });
                return null;
            },
            .after_ternary_right => {
                const right = values.pop().?.expression orelse return .{};
                const node = try self.tree.append(self.allocator, .{ .start = self.tree.nodes.items[frame.left.node].start, .end = right.next, .value = .{ .conditional = .{ .condition = frame.condition, .when_true = frame.left.node, .when_false = right.node } } });
                frame.left = .{ .node = node, .next = right.next };
                return self.advance(frame, frames);
            },
            .after_cast => {
                const target = self.skip(frame.left.next + 1, context.end);
                if (target >= context.end or !self.name(target)) return .{};
                var end = target + 1;
                if (end < context.end and self.is(end, "[")) end = (try self.closing(end, context.end) orelse return .{}) + 1;
                const node = try self.tree.append(self.allocator, .{ .start = self.tree.nodes.items[frame.left.node].start, .end = end, .value = .{ .cast = .{ .operand = frame.left.node, .target = target } } });
                frame.left = .{ .node = node, .next = end };
                return self.advance(frame, frames);
            },
        }
    }

    fn beginOperand(self: *Parser, frame: *Operation, frames: *std.ArrayList(Frame)) std.mem.Allocator.Error!?Value {
        const context = frame.context;
        const start = context.start;
        var end = @max(start + 1, self.pathEnd(start, context.end));
        if (self.prefixedLiteral(start, context.end)) end = start + 2;
        if (self.is(start, "(") or self.is(start, "[") or self.is(start, "{")) end = (try self.closing(start, context.end) orelse return .{}) + 1;
        while (end < context.end) {
            const next = self.skip(end, context.end);
            if (next + 1 < context.end and self.is(next, ".") and self.name(next + 1)) {
                end = next + 2;
                continue;
            }
            if (next >= context.end or (!self.is(next, "(") and !self.is(next, "["))) break;
            end = (try self.closing(next, context.end) orelse return .{}) + 1;
        }
        frame.operand_end = end;
        frame.operand_from_parse = true;
        try frames.append(self.allocator, .{ .parse = .{ .lower = start, .end = end, .mark = self.suffixes.items.len } });
        return null;
    }

    fn advance(self: *Parser, frame: *Operation, frames: *std.ArrayList(Frame)) std.mem.Allocator.Error!?Value {
        const context = frame.context;
        const index = self.skip(frame.left.next, context.end);
        if (index >= context.end) return .{ .expression = frame.left };
        frame.left.next = index;
        if (self.is(index, "if") and context.precedence <= 4) {
            frame.stage = .after_ternary_condition;
            try frames.append(self.allocator, .{ .operation = .{ .context = .{ .start = index + 1, .end = context.end, .precedence = 4 } } });
            return null;
        }
        if (self.is(index, "as") and context.precedence <= 3) {
            frame.stage = .after_cast;
            return null;
        }
        // Godot 4 binds binary `not in` at the same precedence as `in` and
        // builds `not (x in y)`. Its parser only reduces the `not` token as an
        // infix operator when the surrounding precedence allows `in`, so the
        // same guard applies here. Godot 3 rejects the form while parsing.
        const membership = if (self.is(index, "not")) self.skip(index + 1, context.end) else index;
        if (membership != index and context.precedence <= membership_precedence and membership < context.end and self.is(membership, "in")) {
            frame.operator = membership;
            frame.negation = index;
            frame.unary = false;
            frame.stage = .operand;
            try frames.append(self.allocator, .{ .operation = .{ .context = .{ .start = membership + 1, .end = context.end, .precedence = 9 } } });
            return null;
        }
        const priority = self.precedence(index) orelse return .{ .expression = frame.left };
        if (priority < context.precedence) return .{ .expression = frame.left };
        frame.operator = index;
        frame.negation = null;
        frame.unary = false;
        frame.stage = .operand;
        try frames.append(self.allocator, .{ .operation = .{ .context = .{ .start = index + 1, .end = context.end, .precedence = priority + 1 } } });
        return null;
    }

    fn stepContainer(self: *Parser, frame: *ContainerState, frames: *std.ArrayList(Frame), values: *std.ArrayList(Value)) std.mem.Allocator.Error!?Value {
        const context = frame.context;
        switch (frame.stage) {
            .entries => {
                if (!frame.initialized) {
                    frame.initialized = true;
                    if (self.is(context.start, "{")) frame.value = .{ .kind = .dictionary };
                    frame.cursor = self.skip(context.start + 1, context.end - 1);
                }
                if (frame.cursor >= context.end - 1) {
                    const node = try self.tree.append(self.allocator, .{ .start = context.start, .end = context.end, .value = .{ .container = frame.value } });
                    return .{ .node = node };
                }
                frame.entry_start = frame.cursor;
                frame.stage = .after_entry;
                try frames.append(self.allocator, .{ .operation = .{ .context = .{ .start = frame.cursor, .end = context.end - 1 } } });
                return null;
            },
            .after_entry => {
                const first = values.pop().?.expression orelse return .{};
                const next = self.skip(first.next, context.end - 1);
                var entry: Entry = undefined;
                if (frame.value.kind == .array) {
                    entry = .{ .value = first.node };
                    frame.cursor = next;
                } else {
                    if (next >= context.end - 1 or (!self.is(next, ":") and !self.is(next, "="))) return .{};
                    frame.named = self.is(next, "=");
                    if (frame.named and (self.tree.nodes.items[first.node].value != .name or first.next != frame.entry_start + 1)) return .{};
                    frame.key = first.node;
                    frame.stage = .after_value;
                    try frames.append(self.allocator, .{ .operation = .{ .context = .{ .start = next + 1, .end = context.end - 1 } } });
                    return null;
                }
                return self.storeEntry(frame, entry);
            },
            .after_value => {
                const value = values.pop().?.expression orelse return .{};
                frame.cursor = self.skip(value.next, context.end - 1);
                return self.storeEntry(frame, .{ .key = frame.key, .value = value.node, .named_key = frame.named });
            },
            .finish => {
                const node = try self.tree.append(self.allocator, .{ .start = context.start, .end = context.end, .value = .{ .container = frame.value } });
                return .{ .node = node };
            },
        }
    }

    fn storeEntry(self: *Parser, frame: *ContainerState, entry: Entry) std.mem.Allocator.Error!?Value {
        const context = frame.context;
        if (frame.value.kind == .dictionary and frame.style != null and frame.style.? != entry.named_key) return .{};
        frame.style = entry.named_key;
        const index = try self.tree.entry(self.allocator, entry);
        if (frame.previous) |previous| self.tree.entries.items[previous].next = index else frame.value.first = index;
        frame.previous = index;
        if (frame.cursor == context.end - 1) {
            frame.stage = .finish;
            return null;
        }
        if (!self.is(frame.cursor, ",")) return .{};
        frame.cursor = self.skip(frame.cursor + 1, context.end - 1);
        if (frame.cursor == context.end - 1) {
            frame.stage = .finish;
            return null;
        }
        frame.stage = .entries;
        return null;
    }
};

pub fn endingAt(allocator: std.mem.Allocator, source: []const u16, tokens: []const lexer.Token, end: usize) std.mem.Allocator.Error!?Tree {
    var parser = Parser{ .source = source, .tokens = tokens, .allocator = allocator, .tree = .{ .allocator = allocator } };
    defer parser.suffixes.deinit(allocator);
    errdefer parser.tree.deinit();
    parser.tree.root = try parser.parse(0, end) orelse {
        parser.tree.deinit();
        return null;
    };
    return parser.tree;
}

pub fn isNodePathSegment(source: []const u16, tokens: []const lexer.Token, index: usize) bool {
    const start = tokens[index].start;
    if (start == 0 or (source[start - 1] != '$' and source[start - 1] != '/' and source[start - 1] != '%')) return false;
    // `trailingPath` only scans tokens and never allocates.
    const parser = Parser{ .source = source, .tokens = tokens, .allocator = undefined, .tree = .{} };
    return parser.trailingPath(0, index + 1) != null;
}

pub fn between(allocator: std.mem.Allocator, source: []const u16, tokens: []const lexer.Token, bounds: Bounds) std.mem.Allocator.Error!?Tree {
    if (bounds.start >= bounds.end or bounds.end > tokens.len) return null;
    var parser = Parser{ .source = source, .tokens = tokens, .allocator = allocator, .tree = .{ .allocator = allocator } };
    defer parser.suffixes.deinit(allocator);
    errdefer parser.tree.deinit();
    parser.tree.root = try parser.expression(bounds.start, bounds.end) orelse {
        parser.tree.deinit();
        return null;
    };
    return parser.tree;
}

pub fn initializer(allocator: std.mem.Allocator, source: []const u16, tokens: []const lexer.Token, start: usize) std.mem.Allocator.Error!?Tree {
    var end = start;
    var nesting: usize = 0;
    var parser = Parser{ .source = source, .tokens = tokens, .allocator = allocator, .tree = .{ .allocator = allocator } };
    defer parser.suffixes.deinit(allocator);
    errdefer parser.tree.deinit();
    while (end < tokens.len) : (end += 1) {
        if (nesting == 0 and (tokens[end].kind == .newline or tokens[end].kind == .eof or parser.is(end, ";"))) break;
        if (parser.is(end, "(") or parser.is(end, "[") or parser.is(end, "{")) nesting += 1;
        if (parser.is(end, ")") or parser.is(end, "]") or parser.is(end, "}")) {
            if (nesting == 0) return null;
            nesting -= 1;
        }
    }
    if (nesting != 0) return null;
    parser.tree.root = try parser.expression(start, end) orelse {
        parser.tree.deinit();
        return null;
    };
    if (parser.tree.nodes.items[parser.tree.root].start != start) {
        parser.tree.deinit();
        return null;
    }
    return parser.tree;
}

test "receiver trees preserve postfix structure and skip balanced call arguments" {
    const allocator = std.testing.allocator;
    const source = std.unicode.utf8ToUtf16LeStringLiteral("return (self.get_node(call([1], {\"key\": \"(\"}))).get_parent().name");
    const tokens = try lexer.lex(allocator, source);
    defer allocator.free(tokens);
    var tree = try endingAt(allocator, source, tokens, tokens.len - 1) orelse return error.TestUnexpectedResult;
    defer tree.deinit();
    const property = tree.nodes.items[tree.root].value.member;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("name"), source[tokens[property.name].start..tokens[property.name].end]);
}

test "receiver trees accept subscripts and reject unsupported groups malformed calls and partial initializers" {
    const allocator = std.testing.allocator;
    inline for (.{ "nodes[0]", "nodes[index].child", "get_nodes()[0].get_parent()", "grid[key][1]", "$Node", "$Panel/Label.text", "$\"Named Node\".show()", "%Node", "%Panel/Label.text", "%\"Named Node\".show()" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(allocator, source);
        defer allocator.free(tokens);
        var tree = try initializer(allocator, source, tokens, 0) orelse return error.TestUnexpectedResult;
        defer tree.deinit();
        try std.testing.expect(tree.nodes.items.len > 0);
    }
    inline for (.{ "nodes[]", "Node.new([)] )", "Node.new() +", "Node.new() if condition else", "[1 2]", "[-1 2]" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(allocator, source);
        defer allocator.free(tokens);
        try std.testing.expect(try initializer(allocator, source, tokens, 0) == null);
    }
    inline for (.{"$Panel/../Label"}) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(allocator, source);
        defer allocator.free(tokens);
        var tree = try initializer(allocator, source, tokens, 0) orelse return error.TestUnexpectedResult;
        defer tree.deinit();
        try std.testing.expect(tree.nodes.items.len > 0);
    }
}

test "receiver trees accept long postfix chains and deeply nested grouped initializers" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const source = std.unicode.utf8ToUtf16LeStringLiteral("(\n Node.new()\n).get_parent()\n");
    const tokens = try lexer.lex(allocator, source);
    defer allocator.free(tokens);
    var tree = try initializer(allocator, source, tokens, 0) orelse return error.TestUnexpectedResult;
    defer tree.deinit();
    try std.testing.expect(tree.nodes.items.len > 0);
    const accepted_text = comptime blk: {
        var value: []const u8 = "Node";
        for (0..256) |_| value = value ++ ".get_parent()";
        break :blk value;
    };
    const accepted = std.unicode.utf8ToUtf16LeStringLiteral(accepted_text);
    const accepted_tokens = try lexer.lex(allocator, accepted);
    defer allocator.free(accepted_tokens);
    var accepted_tree = try endingAt(allocator, accepted, accepted_tokens, accepted_tokens.len - 1) orelse return error.TestUnexpectedResult;
    accepted_tree.deinit();
    const nested_text = comptime blk: {
        var value: []const u8 = "Node";
        for (0..1000) |_| value = "(" ++ value ++ ")";
        break :blk value;
    };
    const nested = std.unicode.utf8ToUtf16LeStringLiteral(nested_text);
    const nested_tokens = try lexer.lex(allocator, nested);
    defer allocator.free(nested_tokens);
    var nested_tree = try endingAt(allocator, nested, nested_tokens, nested_tokens.len - 1) orelse return error.TestUnexpectedResult;
    nested_tree.deinit();
}

test "receiver trees keep deep unary await and nested container chains on heap stacks" {
    @setEvalBranchQuota(100_000);
    const allocator = std.testing.allocator;
    const deep_unary = comptime blk: {
        var value: []const u8 = "value";
        for (0..600) |_| value = "-" ++ value;
        break :blk value;
    };
    const nested_containers = comptime blk: {
        var value: []const u8 = "0";
        for (0..600) |_| value = "[" ++ value ++ "]";
        break :blk value;
    };
    const awaited = comptime blk: {
        var value: []const u8 = "make()";
        for (0..600) |_| value = "(await " ++ value ++ ")";
        break :blk value;
    };
    const indexed = comptime blk: {
        var value: []const u8 = "0";
        for (0..600) |_| value = "[" ++ value ++ "]";
        break :blk value;
    };
    inline for (.{ deep_unary, nested_containers, awaited, indexed }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(allocator, source);
        defer allocator.free(tokens);
        var tree = try initializer(allocator, source, tokens, 0) orelse return error.TestUnexpectedResult;
        defer tree.deinit();
        try std.testing.expect(tree.nodes.items.len > 600);
    }
}

test "receiver trees retain long subscript and cast chains in order" {
    const allocator = std.testing.allocator;
    inline for (.{ "[0]", " as Node", " as Array[Node]" }) |suffix| {
        var source: std.ArrayList(u16) = .empty;
        defer source.deinit(allocator);
        try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("value"));
        for (0..256) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(suffix));
        const tokens = try lexer.lex(allocator, source.items);
        defer allocator.free(tokens);
        var tree = try initializer(allocator, source.items, tokens, 0) orelse return error.TestUnexpectedResult;
        defer tree.deinit();
        var node = tree.root;
        for (0..256) |_| {
            const expression = tree.nodes.items[node];
            try std.testing.expectEqual(@as(usize, 0), expression.start);
            node = switch (expression.value) {
                .subscript => |access| access.base,
                .cast => |cast| cast.operand,
                else => return error.TestUnexpectedResult,
            };
            try std.testing.expect(tree.nodes.items[node].end < expression.end);
        }
        try std.testing.expectEqual(@as(usize, 0), tree.nodes.items[node].value.name);
    }
}

test "receiver casts preserve their operand target and postfix grouping" {
    const allocator = std.testing.allocator;
    inline for (.{ "(get_node(path) as Control).show()", "var_name as Result", "(items as Array[Node])[0].get_tree()", "(values as Dictionary[String, Node])[key].get_tree()", "Vector2(1, 2).length()", "\"text\".length()", "(true)", "0xF_F", "1.25e2" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(allocator, source);
        defer allocator.free(tokens);
        var tree = try initializer(allocator, source, tokens, 0) orelse return error.TestUnexpectedResult;
        defer tree.deinit();
        try std.testing.expect(tree.nodes.items.len > 0);
    }
    inline for (.{ "as Node", "node as", "node as Array[", "node as + other" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(allocator, source);
        defer allocator.free(tokens);
        try std.testing.expect(try initializer(allocator, source, tokens, 0) == null);
    }
    const source = std.unicode.utf8ToUtf16LeStringLiteral("value as Array[Node]");
    const tokens = try lexer.lex(allocator, source);
    defer allocator.free(tokens);
    var tree = try initializer(allocator, source, tokens, 0) orelse return error.TestUnexpectedResult;
    defer tree.deinit();
    try std.testing.expectEqual(@as(usize, 2), tree.nodes.items[tree.root].value.cast.target);
    try std.testing.expectEqual(@as(usize, 0), tree.nodes.items[tree.nodes.items[tree.root].value.cast.operand].value.name);
}

test "expression tree follows Godot precedence and left associative power" {
    const allocator = std.testing.allocator;
    const source = std.unicode.utf8ToUtf16LeStringLiteral("1 + 2 * 3");
    const tokens = try lexer.lex(allocator, source);
    defer allocator.free(tokens);
    var tree = try initializer(allocator, source, tokens, 0) orelse return error.TestUnexpectedResult;
    defer tree.deinit();
    const root = tree.nodes.items[tree.root].value.binary;
    try std.testing.expectEqual(@as(usize, 1), root.operator);
    try std.testing.expectEqual(@as(usize, 3), tree.nodes.items[root.right].value.binary.operator);
    const power_source = std.unicode.utf8ToUtf16LeStringLiteral("-2 ** 3 ** 2");
    const power_tokens = try lexer.lex(allocator, power_source);
    defer allocator.free(power_tokens);
    var power_tree = try initializer(allocator, power_source, power_tokens, 0) orelse return error.TestUnexpectedResult;
    defer power_tree.deinit();
    const power = power_tree.nodes.items[power_tree.nodes.items[power_tree.root].value.unary.operand].value.binary;
    try std.testing.expectEqual(@as(usize, 4), power.operator);
    try std.testing.expectEqual(@as(usize, 2), power_tree.nodes.items[power.left].value.binary.operator);
    const logical_source = std.unicode.utf8ToUtf16LeStringLiteral("not value == 1 and other");
    const logical_tokens = try lexer.lex(allocator, logical_source);
    defer allocator.free(logical_tokens);
    var logical_tree = try initializer(allocator, logical_source, logical_tokens, 0) orelse return error.TestUnexpectedResult;
    defer logical_tree.deinit();
    const logical = logical_tree.nodes.items[logical_tree.root].value.binary;
    try std.testing.expectEqual(@as(usize, 4), logical.operator);
    const negate = logical_tree.nodes.items[logical.left].value.unary;
    try std.testing.expectEqual(@as(usize, 2), logical_tree.nodes.items[negate.operand].value.binary.operator);
}

test "expression trees support conditional chains casts and grouped postfix receivers" {
    const allocator = std.testing.allocator;
    inline for (.{
        "Control.new() if flag else Control.new()",
        "Control.new() if flag else Control.new() if other else Control.new()",
        "(Control.new() if flag else Control.new()).show()",
        "(1 + 2) * -3",
        "numerator%denominator",
        "not flag or other",
        "(node + other as Node)",
    }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(allocator, source);
        defer allocator.free(tokens);
        var tree = try initializer(allocator, source, tokens, 0) orelse return error.TestUnexpectedResult;
        defer tree.deinit();
        try std.testing.expect(tree.nodes.items.len > 0);
    }
    inline for (.{ "1 +", "1 + * 2", "1 2", "node if flag", "node if else other", "node if flag else", "not", "1 = 2", "1 + (2 * 3]" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(allocator, source);
        defer allocator.free(tokens);
        try std.testing.expect(try initializer(allocator, source, tokens, 0) == null);
    }
}

test "content test parses not in as a negated membership binary at in's precedence" {
    const allocator = std.testing.allocator;
    // `x not in y` becomes `not (x in y)`; the `not` token wraps the `in` binary.
    const source = std.unicode.utf8ToUtf16LeStringLiteral("value not in items\n");
    const tokens = try lexer.lex(allocator, source);
    defer allocator.free(tokens);
    var tree = try initializer(allocator, source, tokens, 0) orelse return error.TestUnexpectedResult;
    defer tree.deinit();
    const root = tree.nodes.items[tree.root].value;
    try std.testing.expectEqual(@as(usize, 1), root.unary.operator);
    const membership = tree.nodes.items[root.unary.operand].value.binary;
    try std.testing.expectEqual(@as(usize, 2), membership.operator);

    // `in` and `not in` share one precedence level and are left associative, so
    // `1 + 2 not in [3]` groups the sum before the content test.
    const sum_source = std.unicode.utf8ToUtf16LeStringLiteral("1 + 2 not in [3]\n");
    const sum_tokens = try lexer.lex(allocator, sum_source);
    defer allocator.free(sum_tokens);
    var sum_tree = try initializer(allocator, sum_source, sum_tokens, 0) orelse return error.TestUnexpectedResult;
    defer sum_tree.deinit();
    const negated = sum_tree.nodes.items[sum_tree.root].value.unary;
    const test_in = sum_tree.nodes.items[negated.operand].value.binary;
    try std.testing.expectEqual(@as(usize, 4), test_in.operator);
    try std.testing.expectEqual(@as(usize, 1), sum_tree.nodes.items[test_in.left].value.binary.operator);

    // Chaining a second content test keeps the left operand of the next test.
    const chain_source = std.unicode.utf8ToUtf16LeStringLiteral("value not in first not in second\n");
    const chain_tokens = try lexer.lex(allocator, chain_source);
    defer allocator.free(chain_tokens);
    var chain_tree = try initializer(allocator, chain_source, chain_tokens, 0) orelse return error.TestUnexpectedResult;
    defer chain_tree.deinit();
    const outer = chain_tree.nodes.items[chain_tree.root].value.unary;
    const outer_in = chain_tree.nodes.items[outer.operand].value.binary;
    const inner = chain_tree.nodes.items[outer_in.left].value.unary;
    const inner_in = chain_tree.nodes.items[inner.operand].value.binary;
    try std.testing.expectEqual(@as(usize, 0), inner_in.left);
}

test "container trees retain ordered entries dictionary keys and subscript expressions" {
    const allocator = std.testing.allocator;
    inline for (.{ "[]", "{}", "[1, [2, 3], 4,]", "{name = Node.new(), other = []}", "{\"key\": [Node.new()], 1: {true: 2},}", "[\n1, # ignored\n2,\n]", "[Node.new()][0].get_tree()" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(allocator, source);
        defer allocator.free(tokens);
        var tree = try initializer(allocator, source, tokens, 0) orelse return error.TestUnexpectedResult;
        defer tree.deinit();
        try std.testing.expect(tree.nodes.items.len > 0);
    }
    const source = std.unicode.utf8ToUtf16LeStringLiteral("[10, [20], 30][1]");
    const tokens = try lexer.lex(allocator, source);
    defer allocator.free(tokens);
    var tree = try initializer(allocator, source, tokens, 0) orelse return error.TestUnexpectedResult;
    defer tree.deinit();
    const access = tree.nodes.items[tree.root].value.subscript;
    try std.testing.expectEqual(@as(usize, 10), tree.nodes.items[access.index].value.literal);
    const first = tree.nodes.items[access.base].value.container.first.?;
    const second = tree.entries.items[first].next.?;
    try std.testing.expectEqual(@as(usize, 3), tree.nodes.items[tree.entries.items[second].value].start);
    try std.testing.expectEqual(@as(usize, 7), tree.nodes.items[tree.entries.items[tree.entries.items[second].next.?].value].start);
}

test "container trees reject incomplete entries and mixed dictionary syntax" {
    const allocator = std.testing.allocator;
    inline for (.{ "[1,,2]", "[1 2]", "{key}", "{key:}", "{key = 1, 'other': 2}", "{f() = 1}", "[1][0,1]", "[1][1 +]", "[1}", "{\"key\": 1,,}" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(allocator, source);
        defer allocator.free(tokens);
        try std.testing.expect(try initializer(allocator, source, tokens, 0) == null);
    }
}

test "container trees grow past the former fixed node and entry capacity" {
    const allocator = std.testing.allocator;
    const oversized = comptime blk: {
        @setEvalBranchQuota(100_000);
        var value: []const u8 = "[";
        for (0..300) |_| value = value ++ "0,";
        break :blk value ++ "]";
    };
    const source = std.unicode.utf8ToUtf16LeStringLiteral(oversized);
    const tokens = try lexer.lex(allocator, source);
    defer allocator.free(tokens);
    var tree = try initializer(allocator, source, tokens, 0) orelse return error.TestUnexpectedResult;
    defer tree.deinit();
    try std.testing.expect(tree.entries.items.len == 300);
    var entry = tree.nodes.items[tree.root].value.container.first;
    var count: usize = 0;
    while (entry) |index| : (count += 1) entry = tree.entries.items[index].next;
    try std.testing.expectEqual(@as(usize, 300), count);
}

test "receiver array literals do not consume the previous statement as a subscript base" {
    const allocator = std.testing.allocator;
    inline for (.{ "previous\n[]", "previous\n[Node.new()]" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(allocator, source);
        defer allocator.free(tokens);
        var tree = try endingAt(allocator, source, tokens, tokens.len - 1) orelse return error.TestUnexpectedResult;
        defer tree.deinit();
        try std.testing.expect(tree.nodes.items[tree.root].value == .container);
    }
}
