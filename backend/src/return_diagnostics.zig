const std = @import("std");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const control_flow = @import("control_flow.zig");
const generation_diagnostics = @import("generation_diagnostics.zig");

const Diagnostic = generation_diagnostics.Diagnostic;
const Rule = struct { code: []const u8, message: []const u8 };
const rules = std.enums.EnumArray(generation_diagnostics.Generation, Rule).init(.{
    .godot3 = .{ .code = "godot3/missing-return", .message = "A non-void function must return a value in all possible paths." },
    .godot4 = .{ .code = "godot4/missing-return", .message = "Not all code paths return a value." },
});

pub const Input = struct {
    source: []const u16,
    script: parser.Script,
    generation: generation_diagnostics.Generation,
};

const Context = struct {
    allocator: std.mem.Allocator,
    input: Input,
    tokens: []const lexer.Token,
    diagnostics: std.ArrayList(Diagnostic) = .empty,

    fn needsReturn(self: *const Context, declaration: parser.Declaration) bool {
        if (declaration.kind != .function) return false;
        const result = declaration.return_type orelse return false;
        if (result.len == 0 or std.mem.eql(u16, result, std.unicode.utf8ToUtf16LeStringLiteral("void"))) return false;
        const name = declaration.name orelse return false;
        return self.input.generation != .godot4 or !std.mem.eql(u16, name, std.unicode.utf8ToUtf16LeStringLiteral("_init"));
    }

    fn checkFunction(self: *Context, declaration: parser.Declaration) std.mem.Allocator.Error!void {
        if (!self.needsReturn(declaration)) return;
        const body = declaration.body_range orelse return;
        var flow = try control_flow.analyze(self.allocator, .{ .source = self.input.source, .tokens = self.tokens, .body = body, .generation = if (self.input.generation == .godot3) .godot3 else .godot4 });
        defer flow.deinit(self.allocator);
        if (!flow.complete or flow.always_returns) return;
        const rule = rules.get(self.input.generation);
        const offset = declaration.name_offset orelse declaration.range.start.offset;
        const position: parser.Position = .{ .offset = offset, .line = declaration.range.start.line, .character = declaration.range.start.character + offset - declaration.range.start.offset };
        const end: parser.Position = .{ .offset = offset + declaration.name.?.len, .line = position.line, .character = position.character + declaration.name.?.len };
        try self.diagnostics.append(self.allocator, .{ .code = rule.code, .message = rule.message, .range = .{ .start = position, .end = end } });
    }

    fn declarations(self: *Context, root: []const parser.Declaration) std.mem.Allocator.Error!void {
        var pending: std.ArrayList([]const parser.Declaration) = .empty;
        defer pending.deinit(self.allocator);
        try pending.append(self.allocator, root);
        while (pending.pop()) |items| {
            for (items) |declaration| {
                try self.checkFunction(declaration);
                if (declaration.kind == .class) try pending.append(self.allocator, declaration.declarations);
            }
        }
    }
};

pub fn analyze(allocator: std.mem.Allocator, input: Input) std.mem.Allocator.Error![]Diagnostic {
    const tokens = try lexer.lex(allocator, input.source);
    defer allocator.free(tokens);
    var context: Context = .{ .allocator = allocator, .input = input, .tokens = tokens };
    errdefer context.diagnostics.deinit(allocator);
    try context.declarations(input.script.declarations);
    return context.diagnostics.toOwnedSlice(allocator);
}

test "typed return diagnostics follow both generation messages and constructor exception" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral(
        "func missing(flag) -> Node:\n    if flag:\n        return Node.new()\n" ++
            "func valid(flag) -> Node:\n    if flag:\n        return Node.new()\n    else:\n        return Node.new()\n" ++
            "func untyped():\n    pass\nfunc no_result() -> void:\n    pass\n" ++
            "func _init() -> Node:\n    pass\nclass Inner:\n    func missing() -> Node:\n        pass\n",
    );
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parser.parse(arena.allocator(), source);
    for ([_]generation_diagnostics.Generation{ .godot3, .godot4 }) |generation| {
        const diagnostics = try analyze(std.testing.allocator, .{ .source = source, .script = parsed.script, .generation = generation });
        defer std.testing.allocator.free(diagnostics);
        try std.testing.expectEqual(@as(usize, if (generation == .godot3) 3 else 2), diagnostics.len);
        try std.testing.expectEqualStrings(rules.get(generation).code, diagnostics[0].code);
        try std.testing.expectEqual(@as(usize, 5), diagnostics[0].range.start.character);
        try std.testing.expectEqual(@as(usize, 12), diagnostics[0].range.end.character);
    }
}

test "unsupported suites do not produce speculative missing-return diagnostics" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral("func match_result(value) -> Node:\n    match value:\n        var capture:\n            return Node.new()\nfunc inline_result() -> Node: return Node.new()\n");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parser.parse(arena.allocator(), source);
    const diagnostics = try analyze(std.testing.allocator, .{ .source = source, .script = parsed.script, .generation = .godot4 });
    defer std.testing.allocator.free(diagnostics);
    try std.testing.expectEqual(@as(usize, 0), diagnostics.len);
}

test "match diagnostics require a wildcard and account for guard fallthrough" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral(
        "func exhaustive(value) -> Node:\n    match value:\n        1:\n            return Node.new()\n        _:\n            return Node.new()\n" ++
            "func partial(value) -> Node:\n    match value:\n        1:\n            return Node.new()\n" ++
            "func guarded(value, flag) -> Node:\n    match value:\n        _ when flag:\n            return Node.new()\n",
    );
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parser.parse(arena.allocator(), source);
    for ([_]generation_diagnostics.Generation{ .godot3, .godot4 }) |generation| {
        const diagnostics = try analyze(std.testing.allocator, .{ .source = source, .script = parsed.script, .generation = generation });
        defer std.testing.allocator.free(diagnostics);
        try std.testing.expectEqual(@as(usize, if (generation == .godot3) 1 else 2), diagnostics.len);
        try std.testing.expectEqualStrings(rules.get(generation).code, diagnostics[0].code);
    }
}

test "typed return diagnostics retain coverage beyond 128 returns" {
    const branches = comptime block: {
        @setEvalBranchQuota(100000);
        var value: []const u8 = "";
        for (0..160) |_| value = value ++ "    if flag:\n        return Node.new()\n";
        break :block value;
    };
    const source = std.unicode.utf8ToUtf16LeStringLiteral(
        "func partial(flag) -> Node:\n" ++ branches ++
            "func covered(flag) -> Node:\n" ++ branches ++ "    return Node.new()\n",
    );
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parser.parse(arena.allocator(), source);
    for ([_]generation_diagnostics.Generation{ .godot3, .godot4 }) |generation| {
        const diagnostics = try analyze(std.testing.allocator, .{ .source = source, .script = parsed.script, .generation = generation });
        defer std.testing.allocator.free(diagnostics);
        try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
        try std.testing.expectEqualStrings(rules.get(generation).code, diagnostics[0].code);
        try std.testing.expectEqual(@as(usize, 0), diagnostics[0].range.start.line);
    }
}

test "typed return diagnostics walk nested classes without native recursion" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    const depth = 1100;
    for (0..depth) |level| {
        try source.appendNTimes(std.testing.allocator, '\t', level);
        try source.appendSlice(std.testing.allocator, "class Nested:\n");
    }
    try source.appendNTimes(std.testing.allocator, '\t', depth);
    try source.appendSlice(std.testing.allocator, "func missing() -> Node:\n");
    try source.appendNTimes(std.testing.allocator, '\t', depth + 1);
    try source.appendSlice(std.testing.allocator, "pass\n");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const units = try std.unicode.utf8ToUtf16LeAlloc(arena.allocator(), source.items);
    const parsed = try parser.parse(arena.allocator(), units);
    const diagnostics = try analyze(std.testing.allocator, .{ .source = units, .script = parsed.script, .generation = .godot4 });
    defer std.testing.allocator.free(diagnostics);
    try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
    try std.testing.expectEqualStrings("godot4/missing-return", diagnostics[0].code);
}
