const std = @import("std");
const lexer = @import("lexer.zig");

/// Nesting budget for recursive groups, operators and container contents.
/// Postfix chains use an allocator-backed stack and do not consume this budget.
/// Recursive workspace lookups share the same guard.
pub const max_nesting_depth = 64;

pub const Container = struct { kind: enum { array, dictionary }, first: ?usize = null };
pub const Entry = struct { key: ?usize = null, value: usize, next: ?usize = null, named_key: bool = false };
pub const Bounds = struct { start: usize, end: usize };

pub const Node = struct {
    start: usize,
    end: usize,
    value: union(enum) {
        name: usize,
        literal: usize,
        node_path: Bounds,
        cast: struct { operand: usize, target: usize },
        member: struct { base: usize, name: usize },
        call: usize,
        subscript: struct { base: usize, index: usize },
        container: Container,
        group: usize,
        unary: struct { operator: usize, operand: usize },
        await: struct { keyword: usize, operand: usize },
        binary: struct { operator: usize, left: usize, right: usize },
        conditional: struct { condition: usize, when_true: usize, when_false: usize },
    },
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

const Parser = struct {
    source: []const u16,
    tokens: []const lexer.Token,
    allocator: std.mem.Allocator,
    tree: Tree,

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

    fn parse(self: *Parser, lower: usize, end: usize, depth: usize) !?usize {
        if (depth >= max_nesting_depth or end <= lower or end > self.tokens.len) return null;
        const Suffix = struct { kind: enum { cast, member, call, subscript }, token: usize, end: usize };
        var suffixes: std.ArrayList(Suffix) = .empty;
        defer suffixes.deinit(self.allocator);
        var cursor = end;
        var node: ?usize = scan: while (cursor > lower) {
            const last = cursor - 1;
            if (self.tokens[last].kind == .newline) {
                cursor = last;
                continue;
            }
            if (self.trailingPath(lower, cursor)) |start| {
                const bounds: Bounds = .{ .start = self.tokens[start].start, .end = self.tokens[last].end };
                break :scan try self.tree.append(self.allocator, .{ .start = start, .end = cursor, .value = .{ .node_path = bounds } });
            }
            if (last > lower and self.is(last - 1, "%")) break :scan null;
            if (cursor == lower + 2 and self.prefixedLiteral(lower, cursor)) {
                break :scan try self.tree.append(self.allocator, .{ .start = lower, .end = cursor, .value = .{ .literal = lower + 1 } });
            }
            if (self.tokens[last].kind == .string or self.tokens[last].kind == .number or self.is(last, "true") or self.is(last, "false") or self.is(last, "null")) {
                break :scan try self.tree.append(self.allocator, .{ .start = last, .end = cursor, .value = .{ .literal = last } });
            }
            if (self.name(last)) {
                if (last > lower and (self.is(last - 1, "as") or self.is(last - 1, "."))) {
                    try suffixes.append(self.allocator, .{ .kind = if (self.is(last - 1, "as")) .cast else .member, .token = last, .end = cursor });
                    cursor = last - 1;
                    continue;
                }
                break :scan try self.tree.append(self.allocator, .{ .start = last, .end = cursor, .value = .{ .name = last } });
            }
            if (self.is(last, "]")) {
                const open = try self.opening(lower, cursor) orelse break :scan null;
                if (open == lower or self.tokens[open - 1].kind == .newline) break :scan try self.container(.{ .start = open, .end = cursor, .depth = depth + 1 });
                if (open >= lower + 2 and self.name(open - 1) and self.is(open - 2, "as")) {
                    try suffixes.append(self.allocator, .{ .kind = .cast, .token = open - 1, .end = cursor });
                    cursor = open - 2;
                    continue;
                }
                try suffixes.append(self.allocator, .{ .kind = .subscript, .token = open, .end = cursor });
                cursor = open;
                continue;
            }
            if (self.is(last, "}")) break :scan try self.container(.{ .start = try self.opening(lower, cursor) orelse break :scan null, .end = cursor, .depth = depth + 1 });
            if (!self.is(last, ")")) break :scan null;
            const open = try self.opening(lower, cursor) orelse break :scan null;
            if (open > lower and (self.name(open - 1) or self.is(open - 1, ")"))) {
                try suffixes.append(self.allocator, .{ .kind = .call, .token = open, .end = cursor });
                cursor = open;
                continue;
            }
            const value = try self.expression(open + 1, last, depth + 1) orelse break :scan null;
            const first = self.skip(open + 1, last);
            if (self.tree.nodes.items[value].start != first) break :scan null;
            break :scan try self.tree.append(self.allocator, .{ .start = open, .end = cursor, .value = .{ .group = value } });
        } else null;
        while (suffixes.pop()) |suffix| {
            const base = node orelse {
                if (suffix.kind == .subscript) node = try self.container(.{ .start = suffix.token, .end = suffix.end, .depth = depth + 1 });
                continue;
            };
            const value: @FieldType(Node, "value") = switch (suffix.kind) {
                .cast => .{ .cast = .{ .operand = base, .target = suffix.token } },
                .member => .{ .member = .{ .base = base, .name = suffix.token } },
                .call => .{ .call = base },
                .subscript => value: {
                    const index = try self.expression(suffix.token + 1, suffix.end - 1, depth + 1) orelse {
                        node = null;
                        continue;
                    };
                    break :value .{ .subscript = .{ .base = base, .index = index } };
                },
            };
            node = try self.tree.append(self.allocator, .{ .start = self.tree.nodes.items[base].start, .end = suffix.end, .value = value });
        }
        return node;
    }

    const Expression = struct { node: usize, next: usize };
    const Context = struct { start: usize, end: usize, precedence: u8 = 0, depth: usize = 0 };
    const Operator = struct { text: []const u8, precedence: u8 };
    const operators = [_]Operator{
        .{ .text = "or", .precedence = 5 },  .{ .text = "||", .precedence = 5 },
        .{ .text = "and", .precedence = 6 }, .{ .text = "&&", .precedence = 6 },
        .{ .text = "in", .precedence = 8 },  .{ .text = "==", .precedence = 9 },
        .{ .text = "!=", .precedence = 9 },  .{ .text = "<", .precedence = 9 },
        .{ .text = "<=", .precedence = 9 },  .{ .text = ">", .precedence = 9 },
        .{ .text = ">=", .precedence = 9 },  .{ .text = "|", .precedence = 10 },
        .{ .text = "^", .precedence = 11 },  .{ .text = "&", .precedence = 12 },
        .{ .text = "<<", .precedence = 13 }, .{ .text = ">>", .precedence = 13 },
        .{ .text = "+", .precedence = 14 },  .{ .text = "-", .precedence = 14 },
        .{ .text = "*", .precedence = 15 },  .{ .text = "/", .precedence = 15 },
        .{ .text = "%", .precedence = 15 },  .{ .text = "**", .precedence = 18 },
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

    const ContainerEntry = struct { value: Entry, next: usize };

    fn containerEntry(self: *Parser, context: Context, kind: @FieldType(Container, "kind")) !?ContainerEntry {
        const first = try self.operation(context) orelse return null;
        const next = self.skip(first.next, context.end);
        if (kind == .array) return .{ .value = .{ .value = first.node }, .next = next };
        if (next >= context.end or (!self.is(next, ":") and !self.is(next, "="))) return null;
        const named = self.is(next, "=");
        if (named and (self.tree.nodes.items[first.node].value != .name or first.next != context.start + 1)) return null;
        const value = try self.operation(.{ .start = next + 1, .end = context.end, .depth = context.depth + 1 }) orelse return null;
        return .{ .value = .{ .key = first.node, .value = value.node, .named_key = named }, .next = self.skip(value.next, context.end) };
    }

    fn container(self: *Parser, context: Context) !?usize {
        if (context.depth >= max_nesting_depth) return null;
        const dictionary = self.is(context.start, "{");
        var value = Container{ .kind = if (dictionary) .dictionary else .array };
        var previous: ?usize = null;
        var style: ?bool = null;
        var cursor = self.skip(context.start + 1, context.end - 1);
        while (cursor < context.end - 1) {
            const entry_value = try self.containerEntry(.{ .start = cursor, .end = context.end - 1, .depth = context.depth + 1 }, value.kind) orelse return null;
            if (dictionary and style != null and style.? != entry_value.value.named_key) return null;
            style = entry_value.value.named_key;
            const index = try self.tree.entry(self.allocator, entry_value.value);
            if (previous) |prior| self.tree.entries.items[prior].next = index else value.first = index;
            previous = index;
            cursor = entry_value.next;
            if (cursor == context.end - 1) break;
            if (!self.is(cursor, ",")) return null;
            cursor = self.skip(cursor + 1, context.end - 1);
        }
        return try self.tree.append(self.allocator, .{ .start = context.start, .end = context.end, .value = .{ .container = value } });
    }

    fn atom(self: *Parser, context: Context) !?Expression {
        var end = @max(context.start + 1, self.pathEnd(context.start, context.end));
        if (self.prefixedLiteral(context.start, context.end)) end = context.start + 2;
        if (self.is(context.start, "(") or self.is(context.start, "[") or self.is(context.start, "{")) end = (try self.closing(context.start, context.end) orelse return null) + 1;
        while (end < context.end) {
            const next = self.skip(end, context.end);
            if (next + 1 < context.end and self.is(next, ".") and self.name(next + 1)) {
                end = next + 2;
                continue;
            }
            if (next >= context.end or (!self.is(next, "(") and !self.is(next, "["))) break;
            end = (try self.closing(next, context.end) orelse return null) + 1;
        }
        const node = try self.parse(context.start, end, context.depth + 1) orelse return null;
        if (self.tree.nodes.items[node].start != context.start) return null;
        return .{ .node = node, .next = end };
    }

    fn prefix(self: *Parser, context: Context) std.mem.Allocator.Error!?Expression {
        if (self.is(context.start, "await") or self.is(context.start, "yield")) {
            const operand = try self.operation(.{ .start = context.start + 1, .end = context.end, .precedence = 17, .depth = context.depth + 1 }) orelse return null;
            const node = try self.tree.append(self.allocator, .{ .start = context.start, .end = operand.next, .value = .{ .await = .{ .keyword = context.start, .operand = operand.node } } });
            return .{ .node = node, .next = operand.next };
        }
        const logical = self.is(context.start, "not") or self.is(context.start, "!");
        const sign = self.is(context.start, "+") or self.is(context.start, "-") or self.is(context.start, "~");
        if (!logical and !sign) return self.atom(context);
        const operand = try self.operation(.{ .start = context.start + 1, .end = context.end, .precedence = if (logical) 7 else 16, .depth = context.depth + 1 }) orelse return null;
        const node = try self.tree.append(self.allocator, .{ .start = context.start, .end = operand.next, .value = .{ .unary = .{ .operator = context.start, .operand = operand.node } } });
        return .{ .node = node, .next = operand.next };
    }

    fn ternary(self: *Parser, context: Context, left: Expression) !?Expression {
        const condition = try self.operation(.{ .start = left.next + 1, .end = context.end, .precedence = 4, .depth = context.depth + 1 }) orelse return null;
        const separator = self.skip(condition.next, context.end);
        if (separator >= context.end or !self.is(separator, "else")) return null;
        const right = try self.operation(.{ .start = separator + 1, .end = context.end, .precedence = 4, .depth = context.depth + 1 }) orelse return null;
        const node = try self.tree.append(self.allocator, .{ .start = self.tree.nodes.items[left.node].start, .end = right.next, .value = .{ .conditional = .{ .condition = condition.node, .when_true = left.node, .when_false = right.node } } });
        return .{ .node = node, .next = right.next };
    }

    fn cast(self: *Parser, context: Context, left: Expression) !?Expression {
        const target = self.skip(left.next + 1, context.end);
        if (target >= context.end or !self.name(target)) return null;
        var end = target + 1;
        if (end < context.end and self.is(end, "[")) end = (try self.closing(end, context.end) orelse return null) + 1;
        const node = try self.tree.append(self.allocator, .{ .start = self.tree.nodes.items[left.node].start, .end = end, .value = .{ .cast = .{ .operand = left.node, .target = target } } });
        return .{ .node = node, .next = end };
    }

    fn operation(self: *Parser, original: Context) std.mem.Allocator.Error!?Expression {
        var context = original;
        context.start = self.skip(context.start, context.end);
        if (context.depth >= max_nesting_depth or context.start >= context.end) return null;
        var left = try self.prefix(context) orelse return null;
        while (true) {
            const index = self.skip(left.next, context.end);
            if (index >= context.end) return left;
            left.next = index;
            if (self.is(index, "if") and context.precedence <= 4) {
                left = try self.ternary(context, left) orelse return null;
                continue;
            }
            if (self.is(index, "as") and context.precedence <= 3) {
                left = try self.cast(context, left) orelse return null;
                continue;
            }
            const priority = self.precedence(index) orelse return left;
            if (priority < context.precedence) return left;
            const right = try self.operation(.{ .start = index + 1, .end = context.end, .precedence = priority + 1, .depth = context.depth + 1 }) orelse return null;
            const node = try self.tree.append(self.allocator, .{ .start = self.tree.nodes.items[left.node].start, .end = right.next, .value = .{ .binary = .{ .operator = index, .left = left.node, .right = right.node } } });
            left = .{ .node = node, .next = right.next };
        }
    }

    fn expression(self: *Parser, start: usize, end: usize, depth: usize) std.mem.Allocator.Error!?usize {
        const value = try self.operation(.{ .start = start, .end = end, .depth = depth }) orelse return null;
        return if (self.skip(value.next, end) == end) value.node else null;
    }
};

pub fn endingAt(allocator: std.mem.Allocator, source: []const u16, tokens: []const lexer.Token, end: usize) std.mem.Allocator.Error!?Tree {
    var parser = Parser{ .source = source, .tokens = tokens, .allocator = allocator, .tree = .{ .allocator = allocator } };
    errdefer parser.tree.deinit();
    parser.tree.root = try parser.parse(0, end, 0) orelse {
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
    errdefer parser.tree.deinit();
    parser.tree.root = try parser.expression(bounds.start, bounds.end, 0) orelse {
        parser.tree.deinit();
        return null;
    };
    return parser.tree;
}

pub fn initializer(allocator: std.mem.Allocator, source: []const u16, tokens: []const lexer.Token, start: usize) std.mem.Allocator.Error!?Tree {
    var end = start;
    var nesting: usize = 0;
    var parser = Parser{ .source = source, .tokens = tokens, .allocator = allocator, .tree = .{ .allocator = allocator } };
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
    parser.tree.root = try parser.expression(start, end, 0) orelse {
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
    inline for (.{ "nodes[]", "Node.new([)] )", "Node.new() +", "Node.new() if condition else" }) |input| {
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

test "receiver trees accept long postfix chains and bound recursive grouped initializers" {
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
    const rejected_text = comptime blk: {
        var value: []const u8 = "Node";
        for (0..max_nesting_depth) |_| value = "(" ++ value ++ ")";
        break :blk value;
    };
    const rejected = std.unicode.utf8ToUtf16LeStringLiteral(rejected_text);
    const rejected_tokens = try lexer.lex(allocator, rejected);
    defer allocator.free(rejected_tokens);
    try std.testing.expect(try endingAt(allocator, rejected, rejected_tokens, rejected_tokens.len - 1) == null);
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
