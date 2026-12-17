const std = @import("std");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");

pub const Generation = enum { godot3, godot4 };

/// Floor for one function-body walk's statement budget. The budget itself
/// grows with the token count of the analyzed body, so a long but real
/// function is never truncated at a fixed ceiling; it only keeps a
/// pathological input from spinning forever. Return positions, delimiter
/// stacks and suite frames grow with the allocator too. Expression inference
/// keeps its own separate budget in `receiver_expression.zig`.
pub const min_statement_budget = 65_536;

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
    has_match_binding: bool = false,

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

    fn lineEnd(self: *const Walker, start: usize) usize {
        var cursor = start;
        while (cursor < self.input.tokens.len and self.input.tokens[cursor].kind != .newline and self.input.tokens[cursor].kind != .eof) : (cursor += 1) {}
        return cursor;
    }

    /// Index of the suite colon of a compound header. A block suite ends the
    /// line with it; an inline suite (`if flag: return Node.new()`) continues
    /// after it. For `for` headers the optional type annotation
    /// (`for name: Type in ...`) also has a top-level colon, so only a colon
    /// after the loop's `in` separator counts.
    fn suiteColon(self: *const Walker, header: Statement) ?usize {
        var nesting: usize = 0;
        var separator = !self.is(header.start, "for");
        for (header.start..header.end) |index| {
            if (self.is(index, "(") or self.is(index, "[") or self.is(index, "{")) {
                nesting += 1;
                continue;
            }
            if (self.is(index, ")") or self.is(index, "]") or self.is(index, "}")) {
                if (nesting > 0) nesting -= 1;
                continue;
            }
            if (nesting != 0) continue;
            if (!separator) {
                separator = self.is(index, "in");
                continue;
            }
            if (self.is(index, ":")) return index;
        }
        return null;
    }

    fn statement(self: *Walker) std.mem.Allocator.Error!?Statement {
        if (self.statements >= self.statementBudget()) return null;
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

    /// Every visited statement consumes at least one token, so the token count
    /// is a non-truncating bound for this walk; the floor keeps small sources
    /// on the historical allowance.
    fn statementBudget(self: *const Walker) usize {
        return @max(self.input.tokens.len + 1, min_statement_budget);
    }

    fn recordReturn(self: *Walker, header: Statement) std.mem.Allocator.Error!Flow {
        try self.analysis.returns.append(self.allocator, header.start);
        return .{ .falls_through = false, .always_returns = true };
    }

    /// End of the pattern part of a match branch header, excluding the colon.
    /// A block suite ends the line with its colon; an inline suite
    /// (`_: return Node.new()`) has the colon at the first top-level separator,
    /// so dictionary and slice colons inside brackets are not mistaken for it.
    fn patternLimit(self: *const Walker, header: Statement) ?usize {
        if (header.colon) return header.end - 1;
        var nesting: usize = 0;
        for (header.start..header.end) |index| {
            if (self.is(index, "(") or self.is(index, "[") or self.is(index, "{")) nesting += 1;
            if (self.is(index, ")") or self.is(index, "]") or self.is(index, "}")) nesting -= 1;
            if (nesting == 0 and self.is(index, ":") and index + 1 < header.end) return index;
        }
        return null;
    }

    fn patternWildcard(self: *const Walker, header: Statement, limit: usize) ?bool {
        if (limit <= header.start) return null;
        if (self.is(header.start, "var")) {
            if (self.input.generation != .godot4 or header.start + 1 >= limit or self.input.tokens[header.start + 1].kind != .identifier) return null;
            if (header.start + 2 == limit) return true;
            if (self.is(header.start + 2, "when") and header.start + 3 < limit) return false;
            return null;
        }
        var nesting: usize = 0;
        var start = header.start;
        var wildcard = false;
        for (header.start..limit) |index| {
            if (self.is(index, "var")) return null;
            if (self.is(index, "(") or self.is(index, "[") or self.is(index, "{")) nesting += 1;
            if (self.is(index, ")") or self.is(index, "]") or self.is(index, "}")) nesting -= 1;
            if (nesting != 0) continue;
            if (self.is(index, "when")) return if (self.input.generation == .godot4 and index + 1 < limit) false else null;
            if (!self.is(index, ",")) continue;
            wildcard = wildcard or (index == start + 1 and self.is(start, "_"));
            start = index + 1;
        }
        return wildcard or (limit == start + 1 and self.is(start, "_"));
    }

    const Context = struct { indent: usize, loop_depth: usize = 0, in_match: bool = false };

    const Chain = enum { none, conditional, matching };

    /// One suite suspended while one of its statements is analyzed. Frames
    /// live on an allocator-backed stack, so nesting is bounded by the source
    /// and available memory instead of the native call stack.
    const Frame = struct {
        context: Context,
        /// Indent the first statement of a freshly opened suite must exceed;
        /// cleared once that statement fixes the suite's own indent.
        awaiting: ?usize = null,
        flow: Flow = .{},
        exits: bool = false,
        /// Branch chain currently suspended under this frame.
        chain: Chain = .none,
        all_return: bool = true,
        any_fallthrough: bool = false,
        has_else: bool = false,
        exhaustive: bool = false,
        branch_indent: usize = 0,
        /// Inline suite: statements after a header's colon on the same logical
        /// line. The frame closes when the walk reaches `inline_end`.
        inline_end: ?usize = null,
        /// Token index to resume at once an inline suite closes.
        resume_index: ?usize = null,
    };

    /// Opens the suite of a compound header. An inline suite starts right
    /// after its colon and ends at the end of the logical line; a block suite
    /// waits for a more indented statement.
    fn openSuite(self: *Walker, header: Statement, colon: usize, context: Context, frames: *std.ArrayList(Frame)) std.mem.Allocator.Error!void {
        if (colon + 1 < header.end) {
            const resume_index = self.index;
            self.index = colon + 1;
            try frames.append(self.allocator, .{ .context = context, .inline_end = self.lineEnd(header.end), .resume_index = resume_index });
            return;
        }
        try frames.append(self.allocator, .{ .context = context, .awaiting = context.indent });
    }

    /// Completes the top frame and folds its flow into the suspended parent,
    /// resuming an `elif`/`else` or match chain when one is still open.
    /// Returns the root flow once the outermost suite finishes.
    fn pop(self: *Walker, frames: *std.ArrayList(Frame)) std.mem.Allocator.Error!?Flow {
        const done = frames.pop().?;
        // An inline suite consumed the rest of its line through `statement`,
        // which advances past the newline. Resume where the header's line
        // ended unless a nested block already moved further.
        if (done.resume_index) |resume_index| {
            if (self.index < resume_index) self.index = resume_index;
        }
        var flow = done.flow;
        flow.exits = done.exits;
        if (frames.items.len == 0) return flow;
        const parent = &frames.items[frames.items.len - 1];
        if (!self.analysis.complete) {
            parent.flow = .{};
            parent.chain = .none;
            return null;
        }
        switch (parent.chain) {
            .none => {},
            .conditional => {
                parent.all_return = parent.all_return and flow.always_returns;
                parent.any_fallthrough = parent.any_fallthrough or flow.falls_through;
                if (!parent.has_else and self.available() and self.input.tokens[self.index].indent == parent.context.indent and (self.is(self.index, "elif") or self.is(self.index, "else"))) {
                    parent.has_else = self.is(self.index, "else");
                    const header = try self.statement() orelse {
                        self.analysis.complete = false;
                        parent.flow = .{};
                        parent.chain = .none;
                        return null;
                    };
                    const colon = self.suiteColon(header) orelse {
                        self.analysis.complete = false;
                        parent.flow = .{};
                        parent.chain = .none;
                        return null;
                    };
                    try self.openSuite(header, colon, parent.context, frames);
                    return null;
                }
                parent.flow = .{ .falls_through = !parent.has_else or parent.any_fallthrough, .always_returns = parent.has_else and parent.all_return };
                parent.chain = .none;
            },
            .matching => {
                parent.all_return = parent.all_return and flow.always_returns;
                parent.any_fallthrough = parent.any_fallthrough or flow.falls_through;
                while (self.available() and self.input.tokens[self.index].indent == parent.branch_indent) {
                    const pattern = try self.statement() orelse {
                        self.analysis.complete = false;
                        break;
                    };
                    if (try self.matchBranch(pattern, parent, frames)) return null;
                    if (!self.analysis.complete) break;
                }
                parent.flow = if (self.analysis.complete)
                    .{ .falls_through = !parent.exhaustive or parent.any_fallthrough, .always_returns = parent.exhaustive and parent.all_return }
                else
                    .{};
                parent.chain = .none;
            },
        }
        return null;
    }

    /// Folds one match branch into the chain state. Both a block suite and an
    /// inline suite (`_: return Node.new()`) push a frame and suspend the
    /// walk; the chain resumes when that frame closes.
    fn matchBranch(self: *Walker, pattern: Statement, parent: *Frame, frames: *std.ArrayList(Frame)) std.mem.Allocator.Error!bool {
        const limit = self.patternLimit(pattern) orelse {
            self.analysis.complete = false;
            return false;
        };
        const wildcard = self.patternWildcard(pattern, limit) orelse {
            self.analysis.complete = false;
            return false;
        };
        if (self.input.generation == .godot4 and self.is(pattern.start, "var")) self.analysis.has_match_binding = true;
        parent.exhaustive = parent.exhaustive or wildcard;
        const context: Context = .{ .indent = parent.branch_indent, .loop_depth = parent.context.loop_depth, .in_match = true };
        if (limit + 1 == pattern.end) {
            try frames.append(self.allocator, .{ .context = context, .awaiting = context.indent });
            return true;
        }
        const resume_index = self.index;
        self.index = limit + 1;
        try frames.append(self.allocator, .{ .context = context, .inline_end = self.lineEnd(pattern.end), .resume_index = resume_index });
        return true;
    }

    fn visit(self: *Walker, header: Statement, frame: *Frame, frames: *std.ArrayList(Frame)) std.mem.Allocator.Error!Flow {
        if (self.is(header.start, "return")) return self.recordReturn(header);
        if (self.is(header.start, "if")) {
            const colon = self.suiteColon(header) orelse {
                self.analysis.complete = false;
                return .{};
            };
            frame.chain = .conditional;
            frame.all_return = true;
            frame.any_fallthrough = false;
            frame.has_else = false;
            try self.openSuite(header, colon, frame.context, frames);
            return .{};
        }
        if (self.is(header.start, "match")) {
            if (!header.colon or !self.available() or self.input.tokens[self.index].indent <= frame.context.indent) {
                self.analysis.complete = false;
                return .{};
            }
            frame.chain = .matching;
            frame.branch_indent = self.input.tokens[self.index].indent;
            frame.all_return = true;
            frame.any_fallthrough = false;
            frame.exhaustive = false;
            var pattern = try self.statement() orelse {
                self.analysis.complete = false;
                return .{};
            };
            // Inline branches do not push a frame, so the next pattern line is
            // consumed here; a block branch suspends the walk in `pop`.
            while (true) {
                if (try self.matchBranch(pattern, frame, frames)) return .{};
                if (!self.analysis.complete) return .{};
                if (!self.available() or self.input.tokens[self.index].indent != frame.branch_indent) break;
                pattern = try self.statement() orelse {
                    self.analysis.complete = false;
                    return .{};
                };
            }
            const flow: Flow = if (self.analysis.complete)
                .{ .falls_through = !frame.exhaustive or frame.any_fallthrough, .always_returns = frame.exhaustive and frame.all_return }
            else
                .{};
            frame.chain = .none;
            return flow;
        }
        if (self.is(header.start, "break") or self.is(header.start, "continue")) {
            // Godot 3 gives every match branch `can_continue`, so a match-level
            // `continue` resumes the next branch instead of an enclosing loop.
            if (frame.context.in_match and self.input.generation == .godot3 and self.is(header.start, "continue")) self.analysis.complete = false;
            if (frame.context.loop_depth == 0) self.analysis.complete = false;
            return .{ .falls_through = false, .exits = true };
        }
        if (self.is(header.start, "for") or self.is(header.start, "while")) {
            const colon = self.suiteColon(header) orelse {
                self.analysis.complete = false;
                return .{};
            };
            try self.openSuite(header, colon, .{ .indent = frame.context.indent, .loop_depth = frame.context.loop_depth + 1 }, frames);
            return .{};
        }
        if (header.nested_function) {
            self.skipChildren(frame.context.indent);
            return .{};
        }
        if (header.colon or self.is(header.start, "elif") or self.is(header.start, "else")) self.analysis.complete = false;
        return .{};
    }

    fn suite(self: *Walker, context: Context) std.mem.Allocator.Error!Flow {
        var frames: std.ArrayList(Frame) = .empty;
        defer frames.deinit(self.allocator);
        try frames.append(self.allocator, .{ .context = context });
        while (frames.items.len != 0) {
            const top = frames.items.len - 1;
            const frame = &frames.items[top];
            if (!self.available() or !self.analysis.complete) {
                if (!self.available() and frame.awaiting != null) self.analysis.complete = false;
                if (try self.pop(&frames)) |flow| return flow;
                continue;
            }
            if (frame.inline_end) |end| {
                if (self.index >= end) {
                    if (try self.pop(&frames)) |flow| return flow;
                    continue;
                }
            }
            // A semicolon separates statements of one suite, including an
            // inline one (`if flag: return x; pass`).
            if (self.is(self.index, ";")) {
                self.index += 1;
                continue;
            }
            const indent = self.input.tokens[self.index].indent;
            if (frame.awaiting) |minimum| {
                if (indent <= minimum) {
                    self.analysis.complete = false;
                    _ = try self.pop(&frames);
                    continue;
                }
                frame.context.indent = indent;
                frame.awaiting = null;
            }
            if (indent < frame.context.indent) {
                if (try self.pop(&frames)) |flow| return flow;
                continue;
            }
            if (indent != frame.context.indent) {
                self.analysis.complete = false;
                continue;
            }
            const header = try self.statement() orelse {
                self.analysis.complete = false;
                continue;
            };
            if (!frame.flow.falls_through) {
                self.skipChildren(frame.context.indent);
                continue;
            }
            const index = top;
            const flow = try self.visit(header, &frames.items[index], &frames);
            frames.items[index].flow = flow;
            frames.items[index].exits = frames.items[index].exits or flow.exits;
        }
        return .{};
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

fn check(comptime source: []const u8, expected: struct { count: usize, always_returns: bool, complete: bool = true, generation: Generation = .godot4, has_match_binding: bool = false }) !void {
    @setEvalBranchQuota(2_000_000);
    const units = std.unicode.utf8ToUtf16LeStringLiteral(source);
    const tokens = try lexer.lex(std.testing.allocator, units);
    defer std.testing.allocator.free(tokens);
    var result = try analyze(std.testing.allocator, .{ .source = units, .tokens = tokens, .body = .{ .start = .{ .offset = 0, .line = 0, .character = 0 }, .end = .{ .offset = units.len, .line = 0, .character = 0 } }, .generation = expected.generation });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(expected.complete, result.complete);
    try std.testing.expectEqual(expected.always_returns, result.always_returns);
    try std.testing.expectEqual(expected.count, result.returns.items.len);
    try std.testing.expectEqual(expected.has_match_binding, result.has_match_binding);
}

fn checkGenerated(generator: anytype, expected: struct { count: usize, always_returns: bool, complete: bool = true }) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var source: std.ArrayList(u16) = .empty;
    try generator(allocator, &source);
    const tokens = try lexer.lex(allocator, source.items);
    var result = try analyze(allocator, .{ .source = source.items, .tokens = tokens, .body = .{ .start = .{ .offset = 0, .line = 0, .character = 0 }, .end = .{ .offset = source.items.len, .line = 0, .character = 0 } } });
    defer result.deinit(allocator);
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
    try check("match value:\n    var capture:\n        return Node.new()\n", .{ .count = 1, .always_returns = true, .has_match_binding = true });
    try check("match value:\n    var capture when flag:\n        return Node.new()\n", .{ .count = 1, .always_returns = false, .has_match_binding = true });
    try check("match value:\n    var capture:\n        return Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false, .generation = .godot3 });
    try check("if flag:\nreturn Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false });
    try check("return (Node.new()]\n", .{ .count = 0, .always_returns = false, .complete = false });
    try check("if flag: return Node.new()\n", .{ .count = 1, .always_returns = false });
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
    try check("match value:\n    _: return Node.new()\n", .{ .count = 1, .always_returns = true });
    try check("match value:\n    _ when:\n        return Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false });
    try check("for value in values:\n    match value:\n        1:\n            continue\n        _:\n            return Node.new()\nreturn Node.new()\n", .{ .count = 2, .always_returns = true });
    try check("match value:\n    _ when flag:\n        return Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false, .generation = .godot3 });
    try check("match value:\n    1:\n        if flag:\n            continue\n    _:\n        return Node.new()\n", .{ .count = 0, .always_returns = false, .complete = false, .generation = .godot3 });
    try check("match value:\n    _:\n        for item in items:\n            continue\n        return Node.new()\n", .{ .count = 1, .always_returns = true, .generation = .godot3 });
}

test "inline match branches contribute their single statement" {
    // A wildcard inline branch is exhaustive, so its return always runs.
    try check("match value:\n    _: return Node.new()\n", .{ .count = 1, .always_returns = true });
    // A non-wildcard pattern may not match.
    try check("match value:\n    1: return Node.new()\n", .{ .count = 1, .always_returns = false });
    // A guarded wildcard is not exhaustive for Godot 4.
    try check("match value:\n    _ when flag: return Node.new()\n", .{ .count = 1, .always_returns = false });
    // An inline branch that falls through keeps the match incomplete.
    try check("match value:\n    1: pass\n    _: return Node.new()\n", .{ .count = 1, .always_returns = false });
    // Inline branches and block branches can be mixed.
    try check("match value:\n    1: return Node.new()\n    _:\n        return Node.new()\n", .{ .count = 2, .always_returns = true });
    // A dictionary pattern's colon is not the suite separator.
    try check("match value:\n    {_a: 1}: return Node.new()\n", .{ .count = 1, .always_returns = false });
    // An inline branch may open a further inline suite.
    try check("match value:\n    _: if flag: return Node.new()\n", .{ .count = 1, .always_returns = false });
    try check("match value:\n    _: if flag: return Node.new()\n    _:\n        pass\n", .{ .count = 1, .always_returns = false });
}

test "inline compound suites contribute their statement" {
    // The engine's grammar allows a one-line suite after any compound header.
    try check("if flag: return Node.new()\n", .{ .count = 1, .always_returns = false });
    try check("if flag: return Node.new()\nelse: return Resource.new()\n", .{ .count = 2, .always_returns = true });
    try check("if flag: pass\nelse: return Node.new()\n", .{ .count = 1, .always_returns = false });
    try check("for item in items: return Node.new()\n", .{ .count = 1, .always_returns = false });
    try check("for item: Node in items: return Node.new()\n", .{ .count = 1, .always_returns = false });
    // A loop body's `break` stays a loop exit.
    try check("while flag: break\nreturn Node.new()\n", .{ .count = 1, .always_returns = true });
    // Semicolons separate statements of the same inline suite.
    try check("if flag: return Node.new(); pass\n", .{ .count = 1, .always_returns = false });
    try check("if flag: return Node.new(); return null\n", .{ .count = 1, .always_returns = false });
    // A nested inline suite keeps the outer branch conditional.
    try check("if flag: if other: return Node.new()\n", .{ .count = 1, .always_returns = false });
    try check("if flag: if other: return Node.new()\nelse: return Resource.new()\n", .{ .count = 2, .always_returns = false });
    // The chain continues on the next line after an inline branch.
    try check("if flag: pass\nreturn Node.new()\n", .{ .count = 1, .always_returns = true });
    // A block branch may follow an inline `if`.
    try check("if flag: pass\nelse:\n    return Node.new()\n", .{ .count = 1, .always_returns = false });
}

test "return flow analyzes deeply nested suites and grows return accumulation" {
    @setEvalBranchQuota(100000);
    const nested = comptime block: {
        var value: []const u8 = "";
        var indentation: []const u8 = "";
        for (0..128) |_| {
            value = value ++ indentation ++ "if flag:\n";
            indentation = indentation ++ " ";
        }
        break :block value ++ indentation ++ "return Node.new()\n";
    };
    try check(nested, .{ .count = 1, .always_returns = false });
    const matched = comptime block: {
        var value: []const u8 = "";
        var indentation: []const u8 = "";
        for (0..128) |_| {
            value = value ++ indentation ++ "match value:\n";
            indentation = indentation ++ "    ";
            value = value ++ indentation ++ "_:\n";
            indentation = indentation ++ "    ";
        }
        break :block value ++ indentation ++ "return Node.new()\n";
    };
    try check(matched, .{ .count = 1, .always_returns = true });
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

test "return flow analyzes more statements than the former fixed budget" {
    const generator = struct {
        fn call(allocator: std.mem.Allocator, source: *std.ArrayList(u16)) !void {
            const line = std.unicode.utf8ToUtf16LeStringLiteral("if flag:\n    return Node.new()\n");
            // 66,000 sequential branches exceed the historical 65,536-statement
            // ceiling; the budget now grows with the token count.
            for (0..66_000) |_| try source.appendSlice(allocator, line);
            try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("return Node.new()\n"));
        }
    };
    try checkGenerated(generator.call, .{ .count = 66_001, .always_returns = true });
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
