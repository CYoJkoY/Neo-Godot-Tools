const std = @import("std");
const lexer = @import("lexer.zig");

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
        binary: struct { operator: usize, left: usize, right: usize },
        conditional: struct { condition: usize, when_true: usize, when_false: usize },
    },
};

pub const Tree = struct {
    nodes: [96]Node = undefined,
    count: usize = 0,
    root: usize = 0,
    entries: [96]Entry = undefined,
    entry_count: usize = 0,

    fn append(self: *Tree, node: Node) ?usize {
        if (self.count == self.nodes.len) return null;
        const index = self.count;
        self.nodes[index] = node;
        self.count += 1;
        return index;
    }

    fn entry(self: *Tree, value: Entry) ?usize {
        if (self.entry_count == self.entries.len) return null;
        const index = self.entry_count;
        self.entries[index] = value;
        self.entry_count += 1;
        return index;
    }
};

const Parser = struct {
    source: []const u16,
    tokens: []const lexer.Token,
    tree: Tree = .{},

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

    fn opening(self: *const Parser, lower: usize, end: usize) ?usize {
        var expected: [32]u8 = undefined;
        var count: usize = 0;
        var cursor = end;
        while (cursor > lower) {
            cursor -= 1;
            const close: ?u8 = if (self.is(cursor, ")")) '(' else if (self.is(cursor, "]")) '[' else if (self.is(cursor, "}")) '{' else null;
            if (close) |unit| {
                if (count == expected.len) return null;
                expected[count] = unit;
                count += 1;
                continue;
            }
            if (!self.is(cursor, "(") and !self.is(cursor, "[") and !self.is(cursor, "{")) continue;
            if (count == 0 or !self.is(cursor, &.{expected[count - 1]})) return null;
            count -= 1;
            if (count == 0) return cursor;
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
        while (start > lower and end - start < 64) {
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

    fn parse(self: *Parser, lower: usize, end: usize, depth: usize) ?usize {
        if (depth >= 32 or end <= lower or end > self.tokens.len) return null;
        const last = end - 1;
        if (self.tokens[last].kind == .newline) return self.parse(lower, last, depth + 1);
        if (self.trailingPath(lower, end)) |start| {
            const bounds: Bounds = .{ .start = self.tokens[start].start, .end = self.tokens[last].end };
            return self.tree.append(.{ .start = start, .end = end, .value = .{ .node_path = bounds } });
        }
        if (last > lower and self.is(last - 1, "%")) return null;
        if (end == lower + 2 and self.prefixedLiteral(lower, end)) {
            return self.tree.append(.{ .start = lower, .end = end, .value = .{ .literal = lower + 1 } });
        }
        if (self.tokens[last].kind == .string or self.tokens[last].kind == .number or self.is(last, "true") or self.is(last, "false") or self.is(last, "null")) {
            return self.tree.append(.{ .start = last, .end = end, .value = .{ .literal = last } });
        }
        if (self.name(last)) {
            if (last > lower and self.is(last - 1, "as")) {
                const operand = self.parse(lower, last - 1, depth + 1) orelse return null;
                return self.tree.append(.{ .start = self.tree.nodes[operand].start, .end = end, .value = .{ .cast = .{ .operand = operand, .target = last } } });
            }
            if (last > lower and self.is(last - 1, ".")) {
                const base = self.parse(lower, last - 1, depth + 1) orelse return null;
                return self.tree.append(.{ .start = self.tree.nodes[base].start, .end = end, .value = .{ .member = .{ .base = base, .name = last } } });
            }
            return self.tree.append(.{ .start = last, .end = end, .value = .{ .name = last } });
        }
        if (self.is(last, "]")) {
            const open = self.opening(lower, end) orelse return null;
            if (open == lower or self.tokens[open - 1].kind == .newline) return self.container(.{ .start = open, .end = end, .depth = depth + 1 });
            if (open >= lower + 2 and self.name(open - 1) and self.is(open - 2, "as")) {
                const operand = self.parse(lower, open - 2, depth + 1) orelse return null;
                return self.tree.append(.{ .start = self.tree.nodes[operand].start, .end = end, .value = .{ .cast = .{ .operand = operand, .target = open - 1 } } });
            }
            const base = self.parse(lower, open, depth + 1) orelse return self.container(.{ .start = open, .end = end, .depth = depth + 1 });
            if (open + 1 >= last) return null;
            const index = self.expression(open + 1, last, depth + 1) orelse return null;
            return self.tree.append(.{ .start = self.tree.nodes[base].start, .end = end, .value = .{ .subscript = .{ .base = base, .index = index } } });
        }
        if (self.is(last, "}")) return self.container(.{ .start = self.opening(lower, end) orelse return null, .end = end, .depth = depth + 1 });
        if (!self.is(last, ")")) return null;
        const open = self.opening(lower, end) orelse return null;
        if (open > lower and (self.name(open - 1) or self.is(open - 1, ")"))) {
            const callee = self.parse(lower, open, depth + 1) orelse return null;
            return self.tree.append(.{ .start = self.tree.nodes[callee].start, .end = end, .value = .{ .call = callee } });
        }
        const value = self.expression(open + 1, last, depth + 1) orelse return null;
        var first = open + 1;
        while (first < last and self.tokens[first].kind == .newline) first += 1;
        if (self.tree.nodes[value].start != first) return null;
        return self.tree.append(.{ .start = open, .end = end, .value = .{ .group = value } });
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

    fn closing(self: *const Parser, start: usize, end: usize) ?usize {
        var expected: [32]u8 = undefined;
        var count: usize = 0;
        for (start..end) |index| {
            const open: ?u8 = if (self.is(index, "(")) ')' else if (self.is(index, "[")) ']' else if (self.is(index, "{")) '}' else null;
            if (open) |unit| {
                if (count == expected.len) return null;
                expected[count] = unit;
                count += 1;
                continue;
            }
            if (!self.is(index, ")") and !self.is(index, "]") and !self.is(index, "}")) continue;
            if (count == 0 or !self.is(index, &.{expected[count - 1]})) return null;
            count -= 1;
            if (count == 0) return index;
        }
        return null;
    }

    const ContainerEntry = struct { value: Entry, next: usize };

    fn containerEntry(self: *Parser, context: Context, kind: @FieldType(Container, "kind")) ?ContainerEntry {
        const first = self.operation(context) orelse return null;
        const next = self.skip(first.next, context.end);
        if (kind == .array) return .{ .value = .{ .value = first.node }, .next = next };
        if (next >= context.end or (!self.is(next, ":") and !self.is(next, "="))) return null;
        const named = self.is(next, "=");
        if (named and (self.tree.nodes[first.node].value != .name or first.next != context.start + 1)) return null;
        const value = self.operation(.{ .start = next + 1, .end = context.end, .depth = context.depth + 1 }) orelse return null;
        return .{ .value = .{ .key = first.node, .value = value.node, .named_key = named }, .next = self.skip(value.next, context.end) };
    }

    fn container(self: *Parser, context: Context) ?usize {
        if (context.depth >= 32) return null;
        const dictionary = self.is(context.start, "{");
        var value = Container{ .kind = if (dictionary) .dictionary else .array };
        var previous: ?usize = null;
        var style: ?bool = null;
        var cursor = self.skip(context.start + 1, context.end - 1);
        while (cursor < context.end - 1) {
            const entry_value = self.containerEntry(.{ .start = cursor, .end = context.end - 1, .depth = context.depth + 1 }, value.kind) orelse return null;
            if (dictionary and style != null and style.? != entry_value.value.named_key) return null;
            style = entry_value.value.named_key;
            const index = self.tree.entry(entry_value.value) orelse return null;
            if (previous) |prior| self.tree.entries[prior].next = index else value.first = index;
            previous = index;
            cursor = entry_value.next;
            if (cursor == context.end - 1) break;
            if (!self.is(cursor, ",")) return null;
            cursor = self.skip(cursor + 1, context.end - 1);
        }
        return self.tree.append(.{ .start = context.start, .end = context.end, .value = .{ .container = value } });
    }

    fn atom(self: *Parser, context: Context) ?Expression {
        var end = @max(context.start + 1, self.pathEnd(context.start, context.end));
        if (self.prefixedLiteral(context.start, context.end)) end = context.start + 2;
        if (self.is(context.start, "(") or self.is(context.start, "[") or self.is(context.start, "{")) end = (self.closing(context.start, context.end) orelse return null) + 1;
        while (end < context.end) {
            const next = self.skip(end, context.end);
            if (next + 1 < context.end and self.is(next, ".") and self.name(next + 1)) {
                end = next + 2;
                continue;
            }
            if (next >= context.end or (!self.is(next, "(") and !self.is(next, "["))) break;
            end = (self.closing(next, context.end) orelse return null) + 1;
        }
        const node = self.parse(context.start, end, context.depth + 1) orelse return null;
        if (self.tree.nodes[node].start != context.start) return null;
        return .{ .node = node, .next = end };
    }

    fn prefix(self: *Parser, context: Context) ?Expression {
        const logical = self.is(context.start, "not") or self.is(context.start, "!");
        const sign = self.is(context.start, "+") or self.is(context.start, "-") or self.is(context.start, "~");
        if (!logical and !sign) return self.atom(context);
        const operand = self.operation(.{ .start = context.start + 1, .end = context.end, .precedence = if (logical) 7 else 16, .depth = context.depth + 1 }) orelse return null;
        const node = self.tree.append(.{ .start = context.start, .end = operand.next, .value = .{ .unary = .{ .operator = context.start, .operand = operand.node } } }) orelse return null;
        return .{ .node = node, .next = operand.next };
    }

    fn ternary(self: *Parser, context: Context, left: Expression) ?Expression {
        const condition = self.operation(.{ .start = left.next + 1, .end = context.end, .precedence = 4, .depth = context.depth + 1 }) orelse return null;
        const separator = self.skip(condition.next, context.end);
        if (separator >= context.end or !self.is(separator, "else")) return null;
        const right = self.operation(.{ .start = separator + 1, .end = context.end, .precedence = 4, .depth = context.depth + 1 }) orelse return null;
        const node = self.tree.append(.{ .start = self.tree.nodes[left.node].start, .end = right.next, .value = .{ .conditional = .{ .condition = condition.node, .when_true = left.node, .when_false = right.node } } }) orelse return null;
        return .{ .node = node, .next = right.next };
    }

    fn cast(self: *Parser, context: Context, left: Expression) ?Expression {
        const target = self.skip(left.next + 1, context.end);
        if (target >= context.end or !self.name(target)) return null;
        var end = target + 1;
        if (end < context.end and self.is(end, "[")) end = (self.closing(end, context.end) orelse return null) + 1;
        const node = self.tree.append(.{ .start = self.tree.nodes[left.node].start, .end = end, .value = .{ .cast = .{ .operand = left.node, .target = target } } }) orelse return null;
        return .{ .node = node, .next = end };
    }

    fn operation(self: *Parser, original: Context) ?Expression {
        var context = original;
        context.start = self.skip(context.start, context.end);
        if (context.depth >= 32 or context.start >= context.end) return null;
        var left = self.prefix(context) orelse return null;
        while (true) {
            const index = self.skip(left.next, context.end);
            if (index >= context.end) return left;
            left.next = index;
            if (self.is(index, "if") and context.precedence <= 4) {
                left = self.ternary(context, left) orelse return null;
                continue;
            }
            if (self.is(index, "as") and context.precedence <= 3) {
                left = self.cast(context, left) orelse return null;
                continue;
            }
            const priority = self.precedence(index) orelse return left;
            if (priority < context.precedence) return left;
            const right = self.operation(.{ .start = index + 1, .end = context.end, .precedence = priority + 1, .depth = context.depth + 1 }) orelse return null;
            const node = self.tree.append(.{ .start = self.tree.nodes[left.node].start, .end = right.next, .value = .{ .binary = .{ .operator = index, .left = left.node, .right = right.node } } }) orelse return null;
            left = .{ .node = node, .next = right.next };
        }
    }

    fn expression(self: *Parser, start: usize, end: usize, depth: usize) ?usize {
        const value = self.operation(.{ .start = start, .end = end, .depth = depth }) orelse return null;
        return if (self.skip(value.next, end) == end) value.node else null;
    }
};

pub fn endingAt(source: []const u16, tokens: []const lexer.Token, end: usize) ?Tree {
    var parser = Parser{ .source = source, .tokens = tokens };
    parser.tree.root = parser.parse(0, end, 0) orelse return null;
    return parser.tree;
}

pub fn isNodePathSegment(source: []const u16, tokens: []const lexer.Token, index: usize) bool {
    const start = tokens[index].start;
    if (start == 0 or (source[start - 1] != '$' and source[start - 1] != '/' and source[start - 1] != '%')) return false;
    const parser = Parser{ .source = source, .tokens = tokens };
    return parser.trailingPath(0, index + 1) != null;
}

pub fn between(source: []const u16, tokens: []const lexer.Token, bounds: Bounds) ?Tree {
    if (bounds.start >= bounds.end or bounds.end > tokens.len) return null;
    var parser = Parser{ .source = source, .tokens = tokens };
    parser.tree.root = parser.expression(bounds.start, bounds.end, 0) orelse return null;
    return parser.tree;
}

pub fn initializer(source: []const u16, tokens: []const lexer.Token, start: usize) ?Tree {
    var end = start;
    var nesting: usize = 0;
    var parser = Parser{ .source = source, .tokens = tokens };
    while (end < tokens.len) : (end += 1) {
        if (nesting == 0 and (tokens[end].kind == .newline or tokens[end].kind == .eof or parser.is(end, ";"))) break;
        if (parser.is(end, "(") or parser.is(end, "[") or parser.is(end, "{")) nesting += 1;
        if (parser.is(end, ")") or parser.is(end, "]") or parser.is(end, "}")) {
            if (nesting == 0) return null;
            nesting -= 1;
        }
    }
    if (nesting != 0) return null;
    parser.tree.root = parser.expression(start, end, 0) orelse return null;
    if (parser.tree.nodes[parser.tree.root].start != start) return null;
    return parser.tree;
}

test "receiver trees preserve postfix structure and skip balanced call arguments" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral("return (self.get_node(call([1], {\"key\": \"(\"}))).get_parent().name");
    const tokens = try lexer.lex(std.testing.allocator, source);
    defer std.testing.allocator.free(tokens);
    const tree = endingAt(source, tokens, tokens.len - 1) orelse return error.TestUnexpectedResult;
    const property = tree.nodes[tree.root].value.member;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("name"), source[tokens[property.name].start..tokens[property.name].end]);
}

test "receiver trees accept subscripts and reject unsupported groups malformed calls and partial initializers" {
    inline for (.{ "nodes[0]", "nodes[index].child", "get_nodes()[0].get_parent()", "grid[key][1]", "$Node", "$Panel/Label.text", "$\"Named Node\".show()", "%Node", "%Panel/Label.text", "%\"Named Node\".show()" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        try std.testing.expect(initializer(source, tokens, 0) != null);
    }
    inline for (.{ "nodes[]", "Node.new([)] )", "Node.new() +", "Node.new() if condition else" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        try std.testing.expect(initializer(source, tokens, 0) == null);
    }
    inline for (.{"$Panel/../Label"}) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        try std.testing.expect(initializer(source, tokens, 0) != null);
    }
}

test "receiver trees bound recursion and accept multiline grouped initializers" {
    @setEvalBranchQuota(10000);
    const source = std.unicode.utf8ToUtf16LeStringLiteral("(\n Node.new()\n).get_parent()\n");
    const tokens = try lexer.lex(std.testing.allocator, source);
    defer std.testing.allocator.free(tokens);
    try std.testing.expect(initializer(source, tokens, 0) != null);
    const deep_text = comptime blk: {
        var value: []const u8 = "Node";
        for (0..40) |_| value = value ++ ".get_parent()";
        break :blk value;
    };
    const deep = std.unicode.utf8ToUtf16LeStringLiteral(deep_text);
    const deep_tokens = try lexer.lex(std.testing.allocator, deep);
    defer std.testing.allocator.free(deep_tokens);
    try std.testing.expect(endingAt(deep, deep_tokens, deep_tokens.len - 1) == null);
}

test "receiver casts preserve their operand target and postfix grouping" {
    inline for (.{ "(get_node(path) as Control).show()", "var_name as Result", "(items as Array[Node])[0].get_tree()", "(values as Dictionary[String, Node])[key].get_tree()", "Vector2(1, 2).length()", "\"text\".length()", "(true)", "0xF_F", "1.25e2" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        try std.testing.expect(initializer(source, tokens, 0) != null);
    }
    inline for (.{ "as Node", "node as", "node as Array[", "node as + other" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        try std.testing.expect(initializer(source, tokens, 0) == null);
    }
    const source = std.unicode.utf8ToUtf16LeStringLiteral("value as Array[Node]");
    const tokens = try lexer.lex(std.testing.allocator, source);
    defer std.testing.allocator.free(tokens);
    const tree = initializer(source, tokens, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), tree.nodes[tree.root].value.cast.target);
    try std.testing.expectEqual(@as(usize, 0), tree.nodes[tree.nodes[tree.root].value.cast.operand].value.name);
}

test "expression tree follows Godot precedence and left associative power" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral("1 + 2 * 3");
    const tokens = try lexer.lex(std.testing.allocator, source);
    defer std.testing.allocator.free(tokens);
    const tree = initializer(source, tokens, 0) orelse return error.TestUnexpectedResult;
    const root = tree.nodes[tree.root].value.binary;
    try std.testing.expectEqual(@as(usize, 1), root.operator);
    try std.testing.expectEqual(@as(usize, 3), tree.nodes[root.right].value.binary.operator);
    const power_source = std.unicode.utf8ToUtf16LeStringLiteral("-2 ** 3 ** 2");
    const power_tokens = try lexer.lex(std.testing.allocator, power_source);
    defer std.testing.allocator.free(power_tokens);
    const power_tree = initializer(power_source, power_tokens, 0) orelse return error.TestUnexpectedResult;
    const power = power_tree.nodes[power_tree.nodes[power_tree.root].value.unary.operand].value.binary;
    try std.testing.expectEqual(@as(usize, 4), power.operator);
    try std.testing.expectEqual(@as(usize, 2), power_tree.nodes[power.left].value.binary.operator);
    const logical_source = std.unicode.utf8ToUtf16LeStringLiteral("not value == 1 and other");
    const logical_tokens = try lexer.lex(std.testing.allocator, logical_source);
    defer std.testing.allocator.free(logical_tokens);
    const logical_tree = initializer(logical_source, logical_tokens, 0) orelse return error.TestUnexpectedResult;
    const logical = logical_tree.nodes[logical_tree.root].value.binary;
    try std.testing.expectEqual(@as(usize, 4), logical.operator);
    const negate = logical_tree.nodes[logical.left].value.unary;
    try std.testing.expectEqual(@as(usize, 2), logical_tree.nodes[negate.operand].value.binary.operator);
}

test "expression trees support conditional chains casts and grouped postfix receivers" {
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
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        try std.testing.expect(initializer(source, tokens, 0) != null);
    }
    inline for (.{ "1 +", "1 + * 2", "1 2", "node if flag", "node if else other", "node if flag else", "not", "1 = 2", "1 + (2 * 3]" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        try std.testing.expect(initializer(source, tokens, 0) == null);
    }
}

test "container trees retain ordered entries dictionary keys and subscript expressions" {
    inline for (.{ "[]", "{}", "[1, [2, 3], 4,]", "{name = Node.new(), other = []}", "{\"key\": [Node.new()], 1: {true: 2},}", "[\n1, # ignored\n2,\n]", "[Node.new()][0].get_tree()" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        try std.testing.expect(initializer(source, tokens, 0) != null);
    }
    const source = std.unicode.utf8ToUtf16LeStringLiteral("[10, [20], 30][1]");
    const tokens = try lexer.lex(std.testing.allocator, source);
    defer std.testing.allocator.free(tokens);
    const tree = initializer(source, tokens, 0) orelse return error.TestUnexpectedResult;
    const access = tree.nodes[tree.root].value.subscript;
    try std.testing.expectEqual(@as(usize, 10), tree.nodes[access.index].value.literal);
    const first = tree.nodes[access.base].value.container.first.?;
    const second = tree.entries[first].next.?;
    try std.testing.expectEqual(@as(usize, 3), tree.nodes[tree.entries[second].value].start);
    try std.testing.expectEqual(@as(usize, 7), tree.nodes[tree.entries[tree.entries[second].next.?].value].start);
}

test "container trees reject incomplete entries mixed dictionary syntax and capacity overflow" {
    inline for (.{ "[1,,2]", "[1 2]", "{key}", "{key:}", "{key = 1, 'other': 2}", "{f() = 1}", "[1][0,1]", "[1][1 +]", "[1}", "{\"key\": 1,,}" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        try std.testing.expect(initializer(source, tokens, 0) == null);
    }
    const oversized = comptime blk: {
        var value: []const u8 = "[";
        for (0..100) |_| value = value ++ "0,";
        break :blk value ++ "]";
    };
    const source = std.unicode.utf8ToUtf16LeStringLiteral(oversized);
    const tokens = try lexer.lex(std.testing.allocator, source);
    defer std.testing.allocator.free(tokens);
    try std.testing.expect(initializer(source, tokens, 0) == null);
}

test "receiver array literals do not consume the previous statement as a subscript base" {
    inline for (.{ "previous\n[]", "previous\n[Node.new()]" }) |input| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        const tree = endingAt(source, tokens, tokens.len - 1) orelse return error.TestUnexpectedResult;
        try std.testing.expect(tree.nodes[tree.root].value == .container);
    }
}
