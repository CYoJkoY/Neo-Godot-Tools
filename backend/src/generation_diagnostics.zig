const std = @import("std");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const Allocator = std.mem.Allocator;

pub const Generation = enum { godot3, godot4 };

pub const Diagnostic = struct {
    code: []const u8,
    message: []const u8,
    range: parser.Range,
};

const Rule = struct { keyword: []const u8, message: []const u8 };
const removed_modifiers = [_]Rule{
    .{ .keyword = "export", .message = "The export keyword was removed in Godot 4. Use an @export annotation." },
    .{ .keyword = "onready", .message = "The onready keyword was removed in Godot 4. Use @onready." },
    .{ .keyword = "remote", .message = "The remote keyword was removed in Godot 4. Use @rpc(\"any_peer\")." },
    .{ .keyword = "remotesync", .message = "The remotesync keyword was removed in Godot 4. Use @rpc(\"any_peer\", \"call_local\")." },
    .{ .keyword = "puppet", .message = "The puppet keyword was removed in Godot 4. Use @rpc(\"authority\")." },
    .{ .keyword = "puppetsync", .message = "The puppetsync keyword was removed in Godot 4. Use @rpc(\"authority\", \"call_local\")." },
    .{ .keyword = "master", .message = "The master keyword was removed in Godot 4. Use @rpc(\"any_peer\") and check authority inside the function." },
    .{ .keyword = "mastersync", .message = "The mastersync keyword was removed in Godot 4. Use @rpc(\"any_peer\", \"call_local\") and check authority inside the function." },
    .{ .keyword = "sync", .message = "The sync keyword was removed in Godot 4. Use an @rpc annotation." },
    .{ .keyword = "slave", .message = "The slave keyword was removed in Godot 4. Use @rpc(\"authority\")." },
};

const Cursor = struct {
    source: []const u16,
    offset: usize = 0,
    line: usize = 0,
    line_start: usize = 0,

    fn position(cursor: *Cursor, offset: usize) parser.Position {
        const end = @min(offset, cursor.source.len);
        while (cursor.offset < end) : (cursor.offset += 1) {
            const unit = cursor.source[cursor.offset];
            if (unit != '\r' and unit != '\n') continue;
            if (unit == '\r' and cursor.offset + 1 < end and cursor.source[cursor.offset + 1] == '\n') cursor.offset += 1;
            cursor.line += 1;
            cursor.line_start = cursor.offset + 1;
        }
        return .{ .offset = end, .line = cursor.line, .character = end - cursor.line_start };
    }
};

const Match = struct { code: []const u8, message: []const u8 };

const Context = struct {
    source: []const u16,
    tokens: []const lexer.Token,

    fn value(context: Context, index: usize) []const u16 {
        const token = context.tokens[index];
        return context.source[@min(token.start, context.source.len)..@min(token.end, context.source.len)];
    }

    fn is(context: Context, index: usize, expected: []const u8) bool {
        const text = context.value(index);
        if (text.len != expected.len) return false;
        for (text, expected) |unit, byte| if (unit != byte) return false;
        return true;
    }

    fn modifier(context: Context, index: usize) ?Rule {
        for (removed_modifiers) |rule| if (context.is(index, rule.keyword)) return rule;
        return null;
    }

    fn startsStatement(context: Context, index: usize) bool {
        return index == 0 or context.tokens[index - 1].kind == .newline or context.is(index - 1, ";");
    }

    fn hasDeclaration(context: Context, start: usize) bool {
        var depth: usize = 0;
        for (start..context.tokens.len) |index| {
            if (depth > 0) {
                if (context.is(index, "(")) depth += 1;
                if (context.is(index, ")")) depth -= 1;
                continue;
            }
            if (context.is(index, "var") or context.is(index, "func")) return true;
            if (context.modifier(index) != null) continue;
            if (!context.is(index, "(")) return false;
            depth = 1;
        }
        return false;
    }

    fn modern(context: Context, index: usize) ?Match {
        if (context.is(index, "yield") and (index == 0 or !context.is(index - 1, "."))) {
            return .{ .code = "godot4/removed-yield", .message = "yield was removed in Godot 4. Use await." };
        }
        const next = context.tokens[index + 1];
        if (context.is(index, "@") and next.kind == .string and context.tokens[index].end == next.start) {
            return .{ .code = "godot4/legacy-node-path", .message = "Godot 3 @-prefixed NodePath literals are not supported in Godot 4. Use a ^-prefixed string." };
        }
        if (!context.startsStatement(index)) return null;
        if (context.is(index, "tool") and context.tokens[index].indent == 0 and (next.kind == .newline or next.kind == .eof)) {
            return .{ .code = "godot4/legacy-declaration", .message = "The tool keyword was removed in Godot 4. Use @tool." };
        }
        const rule = context.modifier(index) orelse return null;
        if (!context.hasDeclaration(index + 1)) return null;
        return .{ .code = "godot4/legacy-declaration", .message = rule.message };
    }

    fn legacy(context: Context, index: usize) ?Match {
        const next = context.tokens[index + 1];
        if (context.is(index, "@") and next.kind == .identifier and context.startsStatement(index)) {
            return .{ .code = "godot3/annotation", .message = "GDScript annotations require Godot 4. Use Godot 3 declaration keywords." };
        }
        if (context.is(index, "static") and context.startsStatement(index) and context.is(index + 1, "var")) {
            return .{ .code = "godot3/static-var", .message = "Static variables require Godot 4. Use a regular member variable in Godot 3." };
        }
        if (context.is(index, "r") and next.kind == .string and context.tokens[index].end == next.start) {
            return .{ .code = "godot3/raw-string", .message = "Raw string literals require Godot 4. Use an escaped string in Godot 3." };
        }
        if (!context.is(index, "await") or next.kind != .identifier) return null;
        if (index > 0 and context.is(index - 1, ".")) return null;
        const gap = context.source[@min(context.tokens[index].end, context.source.len)..next.start];
        if (std.mem.indexOfAny(u16, gap, &.{ '\r', '\n' }) != null) return null;
        return .{ .code = "godot3/await", .message = "The await expression requires Godot 4. Use yield in Godot 3." };
    }
};

pub fn analyze(allocator: Allocator, source: []const u16, generation: Generation) Allocator.Error![]Diagnostic {
    const tokens = try lexer.lex(allocator, source);
    defer allocator.free(tokens);
    const context: Context = .{ .source = source, .tokens = tokens };
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    errdefer diagnostics.deinit(allocator);
    var cursor: Cursor = .{ .source = source };
    for (0..tokens.len - 1) |index| {
        const match = (switch (generation) {
            .godot3 => context.legacy(index),
            .godot4 => context.modern(index),
        }) orelse continue;
        const start = cursor.position(tokens[index].start);
        const end = cursor.position(tokens[index].end);
        try diagnostics.append(allocator, .{ .code = match.code, .message = match.message, .range = .{ .start = start, .end = end } });
    }
    return diagnostics.toOwnedSlice(allocator);
}

test "generation diagnostics reject legacy declarations only in declaration positions" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral("tool\nexport(int) onready var health = 1\nremote func run():\n\tyield(self, 'ready')\nfunc export():\n\tvar tool = 1\n\texport()\n\tself.yield()\n");
    const modern = try analyze(std.testing.allocator, source, .godot4);
    defer std.testing.allocator.free(modern);
    try std.testing.expectEqual(@as(usize, 4), modern.len);
    try std.testing.expectEqualStrings("godot4/removed-yield", modern[3].code);
    const legacy = try analyze(std.testing.allocator, source, .godot3);
    defer std.testing.allocator.free(legacy);
    try std.testing.expectEqual(@as(usize, 0), legacy.len);
}

test "generation diagnostics preserve legal await identifiers strings and member names" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral("@tool\n@export var value = r'raw'\nfunc run():\n\tawait ready\n\tvar await = 1\n\tself.await(ready)\n\tawait(ready)\n\tvar raw = 'await ready @export'\n# @export await ready\n");
    const legacy = try analyze(std.testing.allocator, source, .godot3);
    defer std.testing.allocator.free(legacy);
    try std.testing.expectEqual(@as(usize, 4), legacy.len);
    try std.testing.expectEqualStrings("godot3/raw-string", legacy[2].code);
    const modern = try analyze(std.testing.allocator, source, .godot4);
    defer std.testing.allocator.free(modern);
    try std.testing.expectEqual(@as(usize, 0), modern.len);
}

test "generation diagnostics use source UTF-16 positions after escaped newlines and CRLF" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral("var text = 'a\\\n b'\r\nvar emoji = '😀'; yield()\r\nvar path = @'a/b'\n");
    const diagnostics = try analyze(std.testing.allocator, source, .godot4);
    defer std.testing.allocator.free(diagnostics);
    try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
    try std.testing.expectEqual(@as(usize, 2), diagnostics[0].range.start.line);
    try std.testing.expectEqual(@as(usize, 18), diagnostics[0].range.start.character);
    try std.testing.expectEqual(@as(usize, 23), diagnostics[0].range.end.character);
    try std.testing.expectEqualStrings("godot4/legacy-node-path", diagnostics[1].code);
    try std.testing.expectEqual(@as(usize, 3), diagnostics[1].range.start.line);
}

test "generation diagnostics ignore multiline strings and comment contents" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral("var text = \"\"\"\nyield()\nexport var x\n@export\nawait ready\n\"\"\"\n# yield()\nfunc run():\n\tvar onready = 1\n\tonready()\n");
    for ([_]Generation{ .godot3, .godot4 }) |generation| {
        const diagnostics = try analyze(std.testing.allocator, source, generation);
        defer std.testing.allocator.free(diagnostics);
        try std.testing.expectEqual(@as(usize, 0), diagnostics.len);
    }
}

test "generation diagnostics reject static variables only in Godot 3" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral("static var registry: Array = []\nstatic func make():\n\tpass\nfunc run():\n\tvar static = 1\n\tstatic = 2\n");
    const legacy = try analyze(std.testing.allocator, source, .godot3);
    defer std.testing.allocator.free(legacy);
    try std.testing.expectEqual(@as(usize, 1), legacy.len);
    try std.testing.expectEqualStrings("godot3/static-var", legacy[0].code);
    try std.testing.expectEqual(@as(usize, 0), legacy[0].range.start.line);
    const modern = try analyze(std.testing.allocator, source, .godot4);
    defer std.testing.allocator.free(modern);
    try std.testing.expectEqual(@as(usize, 0), modern.len);
}
