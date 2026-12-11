const std = @import("std");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");

pub const Generation = enum { godot3, godot4 };

/// Budgets for one function-body walk. Suite nesting is the only recursion
/// here, so both values bound work rather than storage: return positions and
/// delimiter stacks grow with the allocator. Expression inference keeps its
/// own separate budget in `receiver_expression.zig`.
pub const max_suite_depth = 64;
pub const max_statements = 65_536;

pub const Input = struct {
    source: []const u16,
    tokens: []const lexer.Token,
    body: parser.Range,
    generation: Generation = .godot4,
};

pub const Analysis = struct {
    returns: std.ArrayList(usize) = .empty,
    complete: bool = true,
    always_returns: bool = false,

    pub fn deinit(self: *Analysis, allocator: std.mem.Allocator) void {
        self.returns.deinit(allocator);
    }
};

const Flow = struct {
    falls_through: bool = true,
    always_returns: bool = false,
    exits: bool = false,
};

const Statement = struct {
    start: usize,
    end: usize,
    colon: bool,
    nested_function: bool,
};

const Walker = struct {
    allocator: std.mem.Allocator,
    input: Input,
    index: usize = 0,
    statements: usize = 0,
    analysis: Analysis = .{},

    fn is(self: *const Walker, index: usize, expected: []const u8) bool {
        if (index >= self.input.tokens.len) return false;
        const token = self.input.tokens[index];
        if (token.end > self.input.source.len) return false;
        const value = self.input.source[token.start..token.end];
        if (value.len != expected.len) return false;
        for (value, expected) |unit, byte| if (unit != byte) return false;
        return true;
    }

    fn available(self: *const Walker) bool {
        if (self.index >= self.input.tokens.len) return false;
        const token = self.input.tokens[self.index];
        return token.kind != .eof and token.start < self.input.body.end.offset;
    }

    fn skipNewlines(self: *Walker) void {
        while (self.available() and self.input.tokens[self.index].kind == .newline) self.index += 1;
    }

    fn skipChildren(self: *Walker, indent: usize) void {
        self.skipNewlines();
        while (self.available() and self.input.tokens[self.index].indent > indent) {
            self.index += 1;
            self.skipNewlines();
        }
    }

    fn statement(self: *Walker) std.mem.Allocator.Error!?Statement {
        if (self.statements >= max_statements) return null;
        self.statements += 1;
        const start = self.index;
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(self.allocator);
        var nested_function = false;
        while (self.available()) : (self.index += 1) {
            if (expected.items.len == 0 and (self.input.tokens[self.index].kind == .newline or self.is(self.index, ";"))) break;
            const open: ?u8 = if (self.is(self.index, "(")) ')' else if (self.is(self.index, "[")) ']' else if (self.is(self.index, "{")) '}' else null;
            if (open) |close| {
                try expected.append(self.allocator, close);
                continue;
            }
            if (self.is(self.index, ")") or self.is(self.index, "]") or self.is(self.index, "}")) {
                if (expected.items.len == 0 or !self.is(self.index, &.{expected.items[expected.items.len - 1]})) return null;
                expected.items.len -= 1;
            }
            nested_function = nested_function or self.is(self.index, "func");
        }
        if (expected.items.len != 0 or self.index == start) return null;
        const end = self.index;
        if (self.available()) self.index += 1;
        self.skipNewlines();
        return .{ .start = start, .end = end, .colon = self.is(end - 1, ":"), .nested_function = nested_function };
    }

    fn childSuite(self: *Walker, parent: Context) std.mem.Allocator.Error!Flow {
        if (!self.available() or self.input.tokens[self.index].indent <= parent.indent) {
            self.analysis.complete = false;
            return .{};
        }
        var context = parent;
        context.indent = self.input.tokens[self.index].indent;
        context.depth += 1;
        return self.suite(context);
    }

    fn conditional(self: *Walker, first: Statement, context: Context) std.mem.Allocator.Error!Flow {
        var header = first;
        var all_return = true;
        var any_fallthrough = false;
        var has_else = false;
        while (true) {
            if (!header.colon) {
                self.analysis.complete = false;
                return .{};
            }
            const branch = try self.childSuite(context);
            all_return = all_return and branch.always_returns;
            any_fallthrough = any_fallthrough or branch.falls_through;
            if (has_else or !self.available() or self.input.tokens[self.index].indent != context.indent) break;
            if (!self.is(self.index, "elif") and !self.is(self.index, "else")) break;
            has_else = self.is(self.index, "else");
            header = try self.statement() orelse {
                self.analysis.complete = false;
                return .{};
            };
        }
        return .{ .falls_through = !has_else or any_fallthrough, .always_returns = has_else and all_return };
    }

    fn recordReturn(self: *Walker, header: Statement) std.mem.Allocator.Error!Flow {
        try self.analysis.returns.append(self.allocator, header.start);
        return .{ .falls_through = false, .always_returns = true };
    }

    fn patternWildcard(self: *const Walker, header: Statement) ?bool {
        if (!header.colon or header.end <= header.start + 1) return null;
        var nesting: usize = 0;
        var start = header.start;
        var wildcard = false;
        for (header.start..header.end - 1) |index| {
            if (self.is(index, "var")) return null;
            if (self.is(index, "(") or self.is(index, "[") or self.is(index, "{")) nesting += 1;
            if (self.is(index, ")") or self.is(index, "]") or self.is(index, "}")) nesting -= 1;
            if (nesting != 0) continue;
            if (self.is(index, "when")) return if (self.input.generation == .godot4 and index + 1 < header.end - 1) false else null;
            if (!self.is(index, ",")) continue;
            wildcard = wildcard or (index == start + 1 and self.is(start, "_"));
            start = index + 1;
        }
        return wildcard or (header.end == start + 2 and self.is(start, "_"));
    }

    fn matching(self: *Walker, header: Statement, context: Context) std.mem.Allocator.Error!Flow {
        if (!header.colon or !self.available() or self.input.tokens[self.index].indent <= context.indent) {
            self.analysis.complete = false;
            return .{};
        }
        const branch_indent = self.input.tokens[self.index].indent;
        var exhaustive = false;
        var all_return = true;
        var any_fallthrough = false;
        while (self.available() and self.analysis.complete and self.input.tokens[self.index].indent == branch_indent) {
            const pattern = try self.statement() orelse {
                self.analysis.complete = false;
                break;
            };
            const wildcard = self.patternWildcard(pattern) orelse {
                self.analysis.complete = false;
                break;
            };
            const branch_context: Context = .{ .indent = branch_indent, .depth = context.depth + 1, .loop_depth = context.loop_depth, .in_match = true };
            const branch = try self.childSuite(branch_context);
            all_return = all_return and branch.always_returns;
            any_fallthrough = any_fallthrough or branch.falls_through;
            exhaustive = exhaustive or wildcard;
        }
        return .{ .falls_through = !exhaustive or any_fallthrough, .always_returns = exhaustive and all_return };
    }

    fn visit(self: *Walker, header: Statement, context: Context) std.mem.Allocator.Error!Flow {
        if (self.is(header.start, "return")) return self.recordReturn(header);
        if (self.is(header.start, "if")) return self.conditional(header, context);
        if (self.is(header.start, "match")) return self.matching(header, context);
        if (self.is(header.start, "break") or self.is(header.start, "continue")) {
            if (context.in_match and self.input.generation == .godot3 and self.is(header.start, "continue")) self.analysis.complete = false;
            if (context.loop_depth == 0) self.analysis.complete = false;
            return .{ .falls_through = false, .exits = true };
        }
        if ((self.is(header.start, "for") or self.is(header.start, "while")) and header.colon) {
            _ = try self.childSuite(.{ .indent = context.indent, .depth = context.depth, .loop_depth = context.loop_depth + 1 });
            return .{};
        }
        if (header.nested_function) {
            self.skipChildren(context.indent);
            return .{};
        }
        if (header.colon or self.is(header.start, "elif") or self.is(header.start, "else")) self.analysis.complete = false;
        return .{};
    }

    const Context = struct { indent: usize, depth: usize = 0, loop_depth: usize = 0, in_match: bool = false };

    fn suite(self: *Walker, context: Context) std.mem.Allocator.Error!Flow {
        if (context.depth >= max_suite_depth) {
            self.analysis.complete = false;
            return .{};
        }
        var flow: Flow = .{};
        var exits = false;
        while (self.available() and self.analysis.complete) {
            const indent = self.input.tokens[self.index].indent;
            if (indent < context.indent) break;
            if (indent != context.indent) {
                self.analysis.complete = false;
                break;
            }
            const header = try self.statement() orelse {
                self.analysis.complete = false;
                break;
            };
            if (!flow.falls_through) {
                self.skipChildren(context.indent);
                continue;
            }
            flow = try self.visit(header, context);
            exits = exits or flow.exits;
        }
        flow.exits = exits;
        return flow;
    }
};

pub fn analyze(allocator: std.mem.Allocator, input: Input) std.mem.Allocator.Error!Analysis {
    var walker: Walker = .{ .allocator = allocator, .input = input };
    errdefer walker.analysis.deinit(allocator);
    while (walker.index < input.tokens.len and input.tokens[walker.index].start < input.body.start.offset) walker.index += 1;
    walker.skipNewlines();
    if (!walker.available()) return walker.analysis;
    const flow = try walker.suite(.{ .indent = input.tokens[walker.index].indent });
    walker.analysis.always_returns = walker.analysis.complete and flow.always_returns;
    return walker.analysis;
}

fn check(comptime source: []const u8, expected: struct { count: usize, always_returns: bool, complete: bool = true, generation: Generation = .godot4 }) !void {
    @setEvalBranchQuota(2_000_000);
    const units = std.unicode.utf8ToUtf16LeStringLiteral(source);
    const tokens = try lexer.lex(std.testing.allocator, units);
    defer std.testing.allocator.free(tokens);
    var result = try analyze(std.testing.allocator, .{ .source = units, .tokens = tokens, .body = .{ .start = .{ .offset = 0, .line = 0, .character = 0 }, .end = .{ .offset = units.len, .line = 0, .character = 0 } }, .generation = expected.generation });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(expected.complete, result.complete);
    try std.testing.expectEqual(expected.always_returns, result.always_returns);
    try std.testing.expectEqual(expected.count, result.returns.items.len);
}

test "return flow requires a complete conditional or a later unconditional return" {
    try check("if flag:\n    return Node.new()\n", .{ .count = 1, .always_returns = false });
    try check("if flag:\n    return Node.new()\nelse:\n    return Node.new()\n", .{ .count = 2, .always_returns = true });
    try check("if flag:\n    return Node.new()\nelif other:\n    return Node.new()\nelse:\n    pass\nreturn Node.new()\n", .{ .count = 3, .always_returns = true });
    try check("if flag:\n    if other:\n        return Node.new()\n    else:\n        return Node.new()\nelse:\n    return Node.new()\n", .{ .count = 3, .always_returns = true });
}

test "return flow ignores unreachable statements and lambda bodies" {
    try check("return Node.new(); return null\nreturn Resource.new()\n", .{ .count = 1, .always_returns = true });
    try check("var callback = func():\n    return Resource.new()\nreturn Node.new()\n", .{ .count = 1, .always_returns = true });
    try check("var callback = func(): return Resource.new()\nreturn Node.new()\n", .{ .count = 1, .always_returns = true });
    try check("if flag:\n    return Node.new()\nelse:\n    return Node.new()\nreturn null\n", .{ .count = 2, .always_returns = true });
}

test "return flow treats loops conservatively and respects loop exits" {
    try check("for item in items:\n    return Node.new()\n", .{ .count = 1, .always_returns = false });
    try check("while flag:\n    break\n    return null\nreturn Node.new()\n", .{ .count = 1, .always_returns = true });
    try check("for item in items:\n    if flag:\n        continue\n    else:\n        break\n    return null\nreturn Node.new()\n", .{ .count = 1, .always_returns = true });
    try check("for item in items:\n    if flag:\n        break\n    return Node.new()\nreturn Resource.new()\n", .{ .count = 2, .always_returns = true });
    try check("while flag:\n    if other:\n        continue\n    return Node.new()\n", .{ .count = 1, .always_returns = false });
    try check("if flag:\n    break\nelse:\n    return Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false });
}

test "return flow handles multiline statements comments and CRLF" {
    try check("# header\r\nif (\r\n    flag\r\n):\r\n    return (\r\n        Node.new()\r\n    )\r\n# gap\r\nelse:\r\n    return Node.new()\r\n", .{ .count = 2, .always_returns = true });
    try check("var text = \"\"\"\nreturn null\n\"\"\"\nreturn Node.new()\n", .{ .count = 1, .always_returns = true });
}

test "return flow leaves unsupported and malformed suites unresolved" {
    try check("match value:\n    var capture:\n        return Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false });
    try check("if flag:\nreturn Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false });
    try check("return (Node.new()]\n", .{ .count = 0, .always_returns = false, .complete = false });
    try check("if flag: return Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false });
    try check("break\nreturn Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false });
}

test "match return coverage requires an unguarded top-level wildcard and all branches" {
    try check("match value:\n    1, 2:\n        return Node.new()\n    _:\n        return Node.new()\n", .{ .count = 2, .always_returns = true });
    try check("match value:\n    1:\n        return Node.new()\n", .{ .count = 1, .always_returns = false });
    try check("match value:\n    [_]:\n        return Node.new()\n", .{ .count = 1, .always_returns = false });
    try check("match value:\n    _ when flag:\n        return Node.new()\n", .{ .count = 1, .always_returns = false });
    try check("match value:\n    1, _:\n        return Node.new()\n", .{ .count = 1, .always_returns = true });
    try check("match value:\n    1:\n        pass\n    _:\n        return Node.new()\n", .{ .count = 1, .always_returns = false });
    try check("match value:\n    _:\n        if flag:\n            return Node.new()\n        else:\n            return Node.new()\n", .{ .count = 2, .always_returns = true });
    try check("match value:\n    1:\n        pass\nreturn Node.new()\n", .{ .count = 1, .always_returns = true });
}

test "match flow rejects malformed branches and keeps loop continue distinct" {
    try check("match value:\n    _:\n    return Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false });
    try check("match value:\n    _: return Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false });
    try check("match value:\n    _ when:\n        return Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false });
    try check("for value in values:\n    match value:\n        1:\n            continue\n        _:\n            return Node.new()\nreturn Node.new()\n", .{ .count = 2, .always_returns = true });
    try check("match value:\n    _ when flag:\n        return Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false, .generation = .godot3 });
    try check("match value:\n    1:\n        if flag:\n            continue\n    _:\n        return Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false, .generation = .godot3 });
    try check("match value:\n    _:\n        for item in items:\n            continue\n        return Node.new()\n", .{ .count = 1, .always_returns = true, .generation = .godot3 });
}

test "return flow bounds deeply nested suites and grows return accumulation" {
    @setEvalBranchQuota(100000);
    const accepted = comptime block: {
        var value: []const u8 = "";
        var indentation: []const u8 = "";
        for (0..max_suite_depth - 1) |_| {
            value = value ++ indentation ++ "if flag:\n";
            indentation = indentation ++ " ";
        }
        break :block value ++ indentation ++ "return Node.new()\n";
    };
    try check(accepted, .{ .count = 1, .always_returns = false });
    const deep = comptime block: {
        var value: []const u8 = "";
        var indentation: []const u8 = "";
        for (0..max_suite_depth) |_| {
            value = value ++ indentation ++ "if flag:\n";
            indentation = indentation ++ " ";
        }
        break :block value ++ indentation ++ "return Node.new()\n";
    };
    try check(deep, .{ .count = 0, .always_returns = false, .complete = false });
    const many = comptime block: {
        var value: []const u8 = "";
        for (0..5000) |_| value = value ++ "if flag:\n    return Node.new()\n";
        break :block value ++ "return Node.new()\n";
    };
    try check(many, .{ .count = 5001, .always_returns = true });
}

test "return flow grows delimiter stacks and rejects deep mismatches" {
    @setEvalBranchQuota(100000);
    const grouped = comptime block: {
        var opening: []const u8 = "";
        var closing: []const u8 = "";
        for (0..96) |_| {
            opening = opening ++ "([{";
            closing = "}])" ++ closing;
        }
        break :block "return " ++ opening ++ "0" ++ closing;
    };
    try check(grouped, .{ .count = 1, .always_returns = true });
    try check(grouped ++ "]", .{ .count = 0, .always_returns = false, .complete = false });
    try check(grouped[0 .. grouped.len - 1], .{ .count = 0, .always_returns = false, .complete = false });
}

fn exerciseFlowAllocations(allocator: std.mem.Allocator, input: Input) !void {
    var result = try analyze(allocator, input);
    defer result.deinit(allocator);
    try std.testing.expect(result.complete);
    try std.testing.expect(result.always_returns);
    try std.testing.expectEqual(@as(usize, 161), result.returns.items.len);
}

test "return flow releases storage at every failed allocation" {
    const text = comptime block: {
        @setEvalBranchQuota(100000);
        var value: []const u8 = "";
        for (0..160) |_| value = value ++ "if flag:\n    return (Node.new())\n";
        break :block value ++ "return Node.new()\n";
    };
    const source = std.unicode.utf8ToUtf16LeStringLiteral(text);
    const tokens = try lexer.lex(std.testing.allocator, source);
    defer std.testing.allocator.free(tokens);
    const input: Input = .{ .source = source, .tokens = tokens, .body = .{ .start = .{ .offset = 0, .line = 0, .character = 0 }, .end = .{ .offset = source.len, .line = 0, .character = 0 } } };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseFlowAllocations, .{input});
}
