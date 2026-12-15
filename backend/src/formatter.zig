const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    max_empty_lines: usize = 2,
    spaces_before_end_of_line_comment: usize = 2,
    insert_final_newline: bool = false,
    trim_final_newlines: bool = false,
    trim_trailing_whitespace: bool = false,
    /// LSP `tabSize`: width of one indentation level. Zero disables reindentation.
    tab_size: usize = 0,
    /// LSP `insertSpaces`: indent with spaces instead of one tab per level.
    insert_spaces: bool = false,
    max_line_length: usize = 100,
    continuation_indent_level: usize = 1,
};

const Token = struct { text: []const u8, kind: enum { identifier, number, string, symbol, comment } };

const LiteralState = struct {
    quote: u8 = 0,
    delimiter: usize = 0,

    fn begin(state: *LiteralState, line: []const u8, index: usize) usize {
        state.quote = line[index];
        state.delimiter = if (index + 2 < line.len and line[index + 1] == state.quote and line[index + 2] == state.quote) 3 else 1;
        return state.advance(line, index + state.delimiter);
    }

    fn advance(state: *LiteralState, line: []const u8, start: usize) usize {
        var index = start;
        while (index < line.len) {
            if (line[index] == '\\') {
                index = @min(index + 2, line.len);
                continue;
            }
            const closes = line[index] == state.quote and (state.delimiter == 1 or (index + 2 < line.len and line[index + 1] == state.quote and line[index + 2] == state.quote));
            if (closes) {
                index += state.delimiter;
                state.* = .{};
                return index;
            }
            index += 1;
        }
        return index;
    }
};

fn isIdentifierStart(byte: u8) bool {
    return byte == '_' or std.ascii.isAlphabetic(byte) or byte >= 0x80;
}

fn isIdentifierPart(byte: u8) bool {
    return isIdentifierStart(byte) or std.ascii.isDigit(byte);
}

fn isWord(token: Token) bool {
    return token.kind == .identifier or token.kind == .number or token.kind == .string;
}

fn stringOffset(line: []const u8, index: usize) ?usize {
    if (line[index] == '\'' or line[index] == '"') return index;
    if (std.mem.indexOfScalar(u8, "r&^@", line[index]) == null or index + 1 >= line.len) return null;
    if (line[index + 1] == '\'' or line[index + 1] == '"') return index + 1;
    return null;
}

fn numberEnd(line: []const u8, start: usize) usize {
    var index = start + 1;
    const based = line[start] == '0' and index < line.len and std.mem.indexOfScalar(u8, "xXbB", line[index]) != null;
    if (based) {
        while (index < line.len and isIdentifierPart(line[index])) : (index += 1) {}
        return index;
    }
    while (index < line.len and (std.ascii.isDigit(line[index]) or line[index] == '_' or line[index] == '.')) : (index += 1) {}
    if (index == line.len or (line[index] != 'e' and line[index] != 'E')) return index;
    index += 1;
    if (index < line.len and (line[index] == '+' or line[index] == '-')) index += 1;
    while (index < line.len and (std.ascii.isDigit(line[index]) or line[index] == '_')) : (index += 1) {}
    return index;
}

fn operandPosition(tokens: []const Token) bool {
    if (tokens.len == 0) return true;
    const previous = tokens[tokens.len - 1];
    if (previous.kind == .symbol) return !is(previous.text, ")") and !is(previous.text, "]") and !is(previous.text, "}") and !is(previous.text, ".");
    return isKeyword(previous.text);
}

fn nodePathEnd(line: []const u8, start: usize) usize {
    var index = start + 1;
    while (index < line.len and (isIdentifierPart(line[index]) or line[index] == '/' or line[index] == '%')) : (index += 1) {}
    return index;
}

fn lexLine(allocator: Allocator, line: []const u8, state: *LiteralState) !std.ArrayList(Token) {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(allocator);
    var index: usize = if (state.quote != 0) state.advance(line, 0) else 0;
    if (index > 0) try tokens.append(allocator, .{ .text = line[0..index], .kind = .string });
    while (index < line.len) {
        const byte = line[index];
        if (byte == ' ' or byte == '\t') {
            index += 1;
            continue;
        }
        const start = index;
        if (byte == '#') {
            try tokens.append(allocator, .{ .text = line[index..], .kind = .comment });
            break;
        }
        if (stringOffset(line, index)) |quote_offset| {
            index = state.begin(line, quote_offset);
            try tokens.append(allocator, .{ .text = line[start..index], .kind = .string });
            continue;
        }
        if (byte == '$' or (byte == '%' and operandPosition(tokens.items))) {
            index = nodePathEnd(line, index);
            try tokens.append(allocator, .{ .text = line[start..index], .kind = .identifier });
            continue;
        }
        if (isIdentifierStart(byte)) {
            index += 1;
            while (index < line.len and isIdentifierPart(line[index])) : (index += 1) {}
            try tokens.append(allocator, .{ .text = line[start..index], .kind = .identifier });
            continue;
        }
        if (std.ascii.isDigit(byte) or (byte == '.' and index + 1 < line.len and std.ascii.isDigit(line[index + 1]))) {
            index = numberEnd(line, index);
            try tokens.append(allocator, .{ .text = line[start..index], .kind = .number });
            continue;
        }
        const three = if (index + 3 <= line.len) line[index .. index + 3] else "";
        const two = if (index + 2 <= line.len) line[index .. index + 2] else "";
        if (std.mem.eql(u8, three, "...")) {
            index += 3;
        } else if (isOperator(two)) {
            index += 2;
            if (index < line.len and (std.mem.eql(u8, two, "**") or std.mem.eql(u8, two, "<<") or std.mem.eql(u8, two, ">>")) and line[index] == '=') index += 1;
        } else {
            index += 1;
        }
        try tokens.append(allocator, .{ .text = line[start..index], .kind = .symbol });
    }
    return tokens;
}

fn isOperator(value: []const u8) bool {
    const operators = [_][]const u8{ ":=", "==", "!=", "<=", ">=", "&&", "||", "**", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<", ">>", "->" };
    for (operators) |operator| if (is(value, operator)) return true;
    return false;
}

fn is(value: []const u8, expected: []const u8) bool {
    return std.mem.eql(u8, value, expected);
}

fn isKeyword(value: []const u8) bool {
    const keywords = [_][]const u8{ "and", "as", "await", "break", "breakpoint", "class_name", "class", "const", "continue", "elif", "else", "enum", "export", "extends", "for", "func", "if", "in", "is", "match", "not", "onready", "or", "pass", "preload", "puppet", "puppetsync", "remote", "remotesync", "return", "setget", "signal", "static", "tool", "var", "while", "yield", "master", "mastersync", "when" };
    for (keywords) |keyword| if (is(value, keyword)) return true;
    return false;
}

fn isCallLikeKeyword(value: []const u8) bool {
    const keywords = [_][]const u8{ "preload", "yield" };
    for (keywords) |keyword| if (is(value, keyword)) return true;
    return false;
}

fn needsSpace(tokens: []const Token, index: usize, comment_spaces: usize) bool {
    if (index == 0) return false;
    const previous = tokens[index - 1];
    const current = tokens[index];
    const prev = previous.text;
    const next = current.text;
    if (current.kind == .comment) return comment_spaces > 0;
    if (is(prev, "(") or is(prev, ".") or is(next, ".") or is(next, ")") or is(next, "]") or is(next, ",") or is(next, ";")) return false;
    if (is(prev, ",") or is(prev, ";") or is(prev, ":")) return true;
    if (is(next, "(")) return (isKeyword(prev) and !isCallLikeKeyword(prev)) or is(prev, ",") or is(prev, "{") or isOperator(prev) or std.mem.endsWith(u8, prev, "=");
    if (is(next, ":")) return false;
    if (is(prev, "@")) return false;
    if (is(prev, "$")) return false;
    if (is(prev, "[")) return false;
    if (is(prev, "]") and current.kind == .identifier) return true;
    if (isOperator(prev) or isOperator(next) or std.mem.endsWith(u8, prev, "=") or std.mem.endsWith(u8, next, "=")) return true;
    if (is(prev, "-") or is(prev, "+")) {
        if (index >= 2 and (is(tokens[index - 2].text, "=") or is(tokens[index - 2].text, ":=") or is(tokens[index - 2].text, ",") or is(tokens[index - 2].text, "(") or is(tokens[index - 2].text, "["))) return false;
        if (index == 1) return false;
        return true;
    }
    if (is(next, "+") or is(next, "-")) {
        if (index == 0 or is(prev, "=") or is(prev, ":=") or is(prev, ",") or is(prev, "(") or is(prev, "[")) return false;
        return true;
    }
    if (is(next, "=") or is(prev, "=") or is(next, ":=") or is(prev, ":=")) return true;
    if (is(prev, "{")) return !is(next, "}");
    if (is(next, "}") or is(next, "{")) return true;
    if (is(prev, "-")) return current.kind == .identifier;
    if (is(prev, "+")) return current.kind == .identifier;
    if (is(prev, "!") or is(prev, "~")) return false;
    if (is(prev, "**") or is(prev, "*") or is(prev, "/") or is(prev, "%") or is(prev, "&&") or is(prev, "||") or is(prev, "==") or is(prev, "!=") or is(prev, "<") or is(prev, ">") or is(prev, "<=") or is(prev, ">=") or is(prev, "&") or is(prev, "|") or is(prev, "^")) return true;
    if (is(next, "**") or is(next, "*") or is(next, "/") or is(next, "%") or is(next, "&&") or is(next, "||") or is(next, "==") or is(next, "!=") or is(next, "<") or is(next, ">") or is(next, "<=") or is(next, ">=") or is(next, "&") or is(next, "|") or is(next, "^")) return true;
    if (isKeyword(prev) or isKeyword(next)) return true;
    return isWord(previous) and isWord(current);
}

fn sameTokens(expected: []const Token, actual: []const Token) bool {
    if (expected.len != actual.len) return false;
    for (expected, actual) |before, after| {
        if (before.kind != after.kind or !is(before.text, after.text)) return false;
    }
    return true;
}

fn indentWidth(whitespace: []const u8, tab_size: usize) usize {
    var width: usize = 0;
    for (whitespace) |byte| width += if (byte == '\t') tab_size else 1;
    return width;
}

fn appendIndent(output: *std.ArrayList(u8), allocator: Allocator, levels: usize, options: Options) !void {
    if (options.insert_spaces) {
        try output.appendNTimes(allocator, ' ', levels * options.tab_size);
    } else {
        try output.appendNTimes(allocator, '\t', levels);
    }
}

fn formatLine(allocator: Allocator, line: []const u8, tokens: []const Token, options: Options, depth: usize) ![]u8 {
    const source_line = if (options.trim_trailing_whitespace) std.mem.trimEnd(u8, line, " \t") else line;
    const whitespace = source_line[0..(source_line.len - std.mem.trimStart(u8, source_line, " \t").len)];
    const content = source_line[whitespace.len..];
    if (content.len == 0 or isConflictMarker(content)) return allocator.dupe(u8, source_line);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    if (options.tab_size == 0) {
        try output.appendSlice(allocator, whitespace);
    } else {
        try appendIndent(&output, allocator, depth, options);
    }
    if (tokens.len == 0) return output.toOwnedSlice(allocator);
    for (tokens, 0..) |token, index| {
        if (index > 0 and token.kind == .comment) {
            var spaces = options.spaces_before_end_of_line_comment;
            if (spaces == 0) spaces = 1;
            var space_index: usize = 0;
            while (space_index < spaces) : (space_index += 1) try output.append(allocator, ' ');
        } else if (needsSpace(tokens, index, options.spaces_before_end_of_line_comment)) {
            try output.append(allocator, ' ');
        }
        try output.appendSlice(allocator, token.text);
    }
    var check_state: LiteralState = .{};
    var checked = try lexLine(allocator, output.items, &check_state);
    defer checked.deinit(allocator);
    if (!sameTokens(tokens, checked.items)) {
        output.deinit(allocator);
        return allocator.dupe(u8, line);
    }
    return output.toOwnedSlice(allocator);
}

fn isConflictMarker(content: []const u8) bool {
    return std.mem.startsWith(u8, content, "<<<<<<<") or std.mem.startsWith(u8, content, "=======") or std.mem.startsWith(u8, content, ">>>>>>>");
}

fn lineWidth(line: []const u8, tab_size: usize) usize {
    var width: usize = 0;
    var cursor: usize = 0;
    while (cursor < line.len) {
        const byte = line[cursor];
        if (byte == '\t') {
            width += tab_size - width % tab_size;
            cursor += 1;
        } else {
            const length = std.unicode.utf8ByteSequenceLength(byte) catch 1;
            width += if (length == 4) @as(usize, 2) else 1;
            cursor += @min(length, line.len - cursor);
        }
    }
    return width;
}

fn tokenOffset(line: []const u8, token: Token) usize {
    return @intFromPtr(token.text.ptr) - @intFromPtr(line.ptr);
}

fn wrapCall(allocator: Allocator, line: []const u8, options: Options, eol: []const u8) !?[]u8 {
    if (options.tab_size == 0) return null;
    const limit = std.math.clamp(options.max_line_length, 40, 240);
    if (lineWidth(line, options.tab_size) <= limit) return null;
    var state: LiteralState = .{};
    var scanned = try lexLine(allocator, line, &state);
    defer scanned.deinit(allocator);
    const tokens = scanned.items;
    if (state.quote != 0 or tokens.len == 0) return null;
    const excluded = [_][]const u8{ "@", "if", "elif", "while", "for", "match", "signal", "enum", "class", "class_name", "extends" };
    for (excluded) |keyword| if (is(tokens[0].text, keyword)) return null;
    var stack: std.ArrayList(usize) = .empty;
    defer stack.deinit(allocator);
    const closers = try allocator.alloc(?usize, tokens.len);
    defer allocator.free(closers);
    @memset(closers, null);
    for (tokens, 0..) |token, index| {
        if (token.kind == .comment) return null;
        if (token.kind != .symbol and token.kind != .identifier) continue;
        if (is(token.text, "func") or is(token.text, ";") or is(token.text, "\\")) return null;
        if (is(token.text, "(") or is(token.text, "[") or is(token.text, "{")) {
            try stack.append(allocator, index);
        } else if (is(token.text, ")") or is(token.text, "]") or is(token.text, "}")) {
            const opening = stack.pop() orelse return null;
            const expected: []const u8 = if (is(token.text, ")")) "(" else if (is(token.text, "]")) "[" else "{";
            if (!is(tokens[opening].text, expected)) return null;
            closers[opening] = index;
        }
    }
    if (stack.items.len != 0) return null;
    const leading = line[0 .. line.len - std.mem.trimStart(u8, line, " \t").len];
    var continuation: std.ArrayList(u8) = .empty;
    defer continuation.deinit(allocator);
    try continuation.appendSlice(allocator, leading);
    try appendIndent(&continuation, allocator, std.math.clamp(options.continuation_indent_level, 1, 4), options);
    var arguments: std.ArrayList(struct { start: usize, end: usize }) = .empty;
    defer arguments.deinit(allocator);
    for (tokens, 0..) |token, open| {
        if (token.kind != .symbol or !is(token.text, "(") or open == 0) continue;
        const callee = tokens[open - 1];
        const callable = (callee.kind == .identifier and (!isKeyword(callee.text) or isCallLikeKeyword(callee.text))) or
            (callee.kind == .symbol and (is(callee.text, ")") or is(callee.text, "]")));
        if (!callable) continue;
        const close = closers[open] orelse continue;
        arguments.clearRetainingCapacity();
        var start = open + 1;
        var cursor = start;
        while (cursor < close) : (cursor += 1) {
            if (closers[cursor]) |nested| {
                cursor = nested;
            } else if (tokens[cursor].kind == .symbol and is(tokens[cursor].text, ",")) {
                try arguments.append(allocator, .{ .start = start, .end = cursor });
                start = cursor + 1;
            }
        }
        if (start < close) try arguments.append(allocator, .{ .start = start, .end = close });
        if (arguments.items.len < 2) continue;
        const prefix = line[0 .. tokenOffset(line, token) + 1];
        const suffix = line[tokenOffset(line, tokens[close])..];
        if (lineWidth(prefix, options.tab_size) > limit or lineWidth(leading, options.tab_size) + lineWidth(suffix, options.tab_size) > limit) continue;
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(allocator);
        try output.appendSlice(allocator, prefix);
        try output.appendSlice(allocator, eol);
        var valid = true;
        for (arguments.items) |argument| {
            if (argument.start == argument.end) {
                valid = false;
                break;
            }
            const first = tokenOffset(line, tokens[argument.start]);
            const last = tokenOffset(line, tokens[argument.end - 1]) + tokens[argument.end - 1].text.len;
            const comma = argument.end < close;
            const line_start = output.items.len;
            try output.appendSlice(allocator, continuation.items);
            try output.appendSlice(allocator, line[first..last]);
            if (comma) try output.append(allocator, ',');
            if (lineWidth(output.items[line_start..], options.tab_size) > limit) {
                valid = false;
                break;
            }
            try output.appendSlice(allocator, eol);
        }
        if (valid) {
            try output.appendSlice(allocator, leading);
            try output.appendSlice(allocator, suffix);
            return try output.toOwnedSlice(allocator);
        }
        output.deinit(allocator);
    }
    return null;
}

pub fn format(allocator: Allocator, source: []const u8, options: Options) ![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var cursor: usize = 0;
    var empty_lines: usize = 0;
    var emitted = false;
    var previous_line_had_colon = false;
    var state: LiteralState = .{};
    var last_content_end: usize = 0;
    var indents: std.ArrayList(usize) = .empty;
    defer indents.deinit(allocator);
    try indents.append(allocator, 0);
    var open_brackets: usize = 0;
    while (cursor < source.len) {
        const end = cursor + (std.mem.indexOfAny(u8, source[cursor..], "\r\n") orelse source.len - cursor);
        const line = source[cursor..end];
        const eol_end = if (end == source.len) end else if (source[end] == '\r' and end + 1 < source.len and source[end + 1] == '\n') end + 2 else end + 1;
        const eol = source[end..eol_end];
        cursor = eol_end;
        const in_literal = state.quote != 0;
        var tokens = try lexLine(allocator, line, &state);
        defer tokens.deinit(allocator);
        const blank = !in_literal and std.mem.trim(u8, line, " \t").len == 0;
        if (blank) {
            empty_lines += 1;
            const allowed = if (previous_line_had_colon) 0 else options.max_empty_lines;
            if (emitted and empty_lines <= allowed) {
                if (!options.trim_trailing_whitespace) try output.appendSlice(allocator, line);
                try output.appendSlice(allocator, eol);
            }
            continue;
        }
        empty_lines = 0;
        var line_options = options;
        if (state.quote != 0) line_options.trim_trailing_whitespace = false;
        const leading = line[0..(line.len - std.mem.trimStart(u8, line, " \t").len)];
        // Lines inside a multiline literal or an open bracket keep their own alignment;
        // only statement lines take part in the indentation stack.
        const verbatim = in_literal or open_brackets > 0;
        const marker = isConflictMarker(line[leading.len..]);
        const comment_only = tokens.items.len == 1 and tokens.items[0].kind == .comment;
        if (!verbatim and !marker and options.tab_size != 0) {
            const width = indentWidth(leading, options.tab_size);
            while (indents.items.len > 1 and width < indents.items[indents.items.len - 1]) _ = indents.pop();
            if (!comment_only and width > indents.items[indents.items.len - 1]) try indents.append(allocator, width);
        }
        const level = indents.items.len - 1;
        const formatted = if (verbatim or marker) try allocator.dupe(u8, line) else try formatLine(allocator, line, tokens.items, line_options, level);
        defer allocator.free(formatted);
        const wrapped = if (!verbatim and !marker and state.quote == 0)
            try wrapCall(allocator, formatted, line_options, if (eol.len > 0) eol else if (std.mem.indexOf(u8, source, "\r\n") != null) "\r\n" else "\n")
        else
            null;
        defer if (wrapped) |value| allocator.free(value);
        try output.appendSlice(allocator, wrapped orelse formatted);
        try output.appendSlice(allocator, eol);
        last_content_end = output.items.len;
        emitted = true;
        previous_line_had_colon = tokens.items.len > 0 and is(tokens.items[tokens.items.len - 1].text, ":");
        if (!in_literal) {
            for (tokens.items) |token| {
                if (token.kind != .symbol) continue;
                if (is(token.text, "(") or is(token.text, "[") or is(token.text, "{")) {
                    open_brackets += 1;
                } else if (is(token.text, ")") or is(token.text, "]") or is(token.text, "}")) {
                    open_brackets -|= 1;
                }
            }
        }
    }
    if (options.trim_final_newlines and state.quote == 0) output.shrinkRetainingCapacity(last_content_end);
    if (options.insert_final_newline and state.quote == 0 and output.items.len > 0 and !std.mem.endsWith(u8, output.items, "\n") and !std.mem.endsWith(u8, output.items, "\r")) {
        const eol = if (std.mem.indexOf(u8, source, "\r\n") != null) "\r\n" else "\n";
        try output.appendSlice(allocator, eol);
    }
    return output.toOwnedSlice(allocator);
}

test "spacing formatter normalizes operators while preserving literals and comments" {
    const source = "var x=1+2 # keep  text\nfunc f():\n\tprint(\"a+b\")\n";
    const actual = try format(std.testing.allocator, source, .{});
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings("var x = 1 + 2  # keep  text\nfunc f():\n\tprint(\"a+b\")\n", actual);
}

test "call wrapping honors width continuation indentation and idempotence" {
    const source = "func f():\n\tvar result = combine(first_argument, second_argument)\n";
    const options: Options = .{ .tab_size = 2, .insert_spaces = true, .max_line_length = 40, .continuation_indent_level = 2 };
    const actual = try format(std.testing.allocator, source, options);
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings("func f():\n  var result = combine(\n      first_argument,\n      second_argument\n  )\n", actual);
    const repeated = try format(std.testing.allocator, actual, options);
    defer std.testing.allocator.free(repeated);
    try std.testing.expectEqualStrings(actual, repeated);
    const wider = try format(std.testing.allocator, source, .{ .tab_size = 4, .max_line_length = 240 });
    defer std.testing.allocator.free(wider);
    try std.testing.expectEqualStrings(source, wider);
}

test "call wrapping preserves nested arguments trailing commas suffixes and CRLF" {
    const source = "\tvar result = combine(nested(1, 2), [3, 4], {\"x\": 5},).value";
    const options: Options = .{ .tab_size = 4, .max_line_length = 40 };
    const actual = try format(std.testing.allocator, "func f():\r\n" ++ source, options);
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings("func f():\r\n\tvar result = combine(\r\n\t\tnested(1, 2),\r\n\t\t[3, 4],\r\n\t\t{ \"x\": 5 },\r\n\t).value", actual);
    const repeated = try format(std.testing.allocator, actual, options);
    defer std.testing.allocator.free(repeated);
    try std.testing.expectEqualStrings(actual, repeated);
}

test "call wrapping measures UTF16 columns and tab stops" {
    try std.testing.expectEqual(@as(usize, 6), lineWidth("a\t😀", 4));
    try std.testing.expectEqual(@as(usize, 2), lineWidth("你好", 4));
    const source = "combine(\"😀😀😀😀😀😀😀😀😀😀\", second_argument)";
    const actual = try format(std.testing.allocator, source, .{ .tab_size = 4, .max_line_length = 40 });
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings("combine(\n\t\"😀😀😀😀😀😀😀😀😀😀\",\n\tsecond_argument\n)", actual);
}

test "call wrapping leaves unsafe and unsplittable forms on one line" {
    const sources = [_][]const u8{
        "combine(first_argument, second_argument)  # keep this comment",
        "combine(a_very_long_argument_that_cannot_fit_on_a_line, second_argument)",
        "combine(first_argument, second_argument); next()",
        "combine(first_argument, second_argument, \\",
        "if true: combine(first_argument, second_argument)",
        "func combine(first_argument, second_argument):",
        "combine(first_argument, , second_argument)",
        "combine([first_argument, second_argument), third_argument)",
        "combine(single_argument_that_cannot_fit_on_a_line)",
    };
    for (sources) |source| {
        const actual = try format(std.testing.allocator, source, .{ .tab_size = 4, .max_line_length = 40 });
        defer std.testing.allocator.free(actual);
        try std.testing.expect(std.mem.indexOfScalar(u8, actual, '\n') == null);
    }
}

test "spacing formatter limits blank lines and trims final blank lines on request" {
    const source = "\nvar a=1\n\n\n\nvar b=2\n\n";
    const actual = try format(std.testing.allocator, source, .{ .max_empty_lines = 1, .trim_final_newlines = true });
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings("var a = 1\n\nvar b = 2\n", actual);
}

test "formatting trims line endings without changing multiline literal contents" {
    const source = "var value=1  \nvar text=\"\"\"  \n  literal  \n  \"\"\"  \n  \n";
    const expected = "var value = 1\nvar text = \"\"\"  \n  literal  \n  \"\"\"  \n\n";
    const actual = try format(std.testing.allocator, source, .{ .trim_trailing_whitespace = true });
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "formatting preserves multiline literal bytes including CRLF blanks comments and conflict markers" {
    const source = "var text=\"\"\"😀\r\n  a+b # literal  \r\n\r\n<<<<<<< unchanged\r\n\"\"\"; var tail=1+2\r\nvar other=3\r\n";
    const expected = "var text = \"\"\"😀\r\n  a+b # literal  \r\n\r\n<<<<<<< unchanged\r\n\"\"\"; var tail=1+2\r\nvar other = 3\r\n";
    const actual = try format(std.testing.allocator, source, .{ .max_empty_lines = 0 });
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    const repeated = try format(std.testing.allocator, actual, .{ .max_empty_lines = 0 });
    defer std.testing.allocator.free(repeated);
    try std.testing.expectEqualStrings(actual, repeated);
}

test "formatting preserves generation specific literal prefixes node paths and exponents" {
    const source = "var legacy=@\"a/b\"\nvar modern=&\"Name\"\nvar path=^'a/b'\nvar raw=r\"a\\\"b\"\nvar child=$Root/Child\nvar unique=%Child\nvar fraction=1e-3+.5E+2\nvar bits=0xff\nbits<<=2\nbits&=3\nfunc value()->int:\n\treturn (bits)\n";
    const expected = "var legacy = @\"a/b\"\nvar modern = &\"Name\"\nvar path = ^'a/b'\nvar raw = r\"a\\\"b\"\nvar child = $Root/Child\nvar unique = %Child\nvar fraction = 1e-3 + .5E+2\nvar bits = 0xff\nbits <<= 2\nbits &= 3\nfunc value() -> int:\n\treturn (bits)\n";
    const actual = try format(std.testing.allocator, source, .{});
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "formatting preserves uppercase radix literals" {
    const actual = try format(std.testing.allocator, "var hex=0XFF+0B10\n", .{});
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings("var hex = 0XFF + 0B10\n", actual);
}

test "formatting keeps call like keywords and empty dictionaries tight" {
    const source = "var scene=preload(\"res://a.tscn\")\nyield(timer,\"timeout\")\nvar empty={}\nvar filled={\"a\":1}\nif true:\n\treturn\n";
    const expected = "var scene = preload(\"res://a.tscn\")\nyield(timer, \"timeout\")\nvar empty = {}\nvar filled = { \"a\": 1 }\nif true:\n\treturn\n";
    const actual = try format(std.testing.allocator, source, .{});
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    const repeated = try format(std.testing.allocator, actual, .{});
    defer std.testing.allocator.free(repeated);
    try std.testing.expectEqualStrings(actual, repeated);
}

test "formatting never merges separate operators or string prefixes" {
    const cases = [_][]const u8{ "var name = & \"text\"", "var path = ^ 'text'", "var value = a < < b", "var value = r \"text\"", "var value = x . 5", "var value = - -1", "var path = $ 'text'" };
    for (cases) |source| {
        const actual = try format(std.testing.allocator, source, .{});
        defer std.testing.allocator.free(actual);
        var before_state: LiteralState = .{};
        var after_state: LiteralState = .{};
        var before = try lexLine(std.testing.allocator, source, &before_state);
        defer before.deinit(std.testing.allocator);
        var after = try lexLine(std.testing.allocator, actual, &after_state);
        defer after.deinit(std.testing.allocator);
        try std.testing.expect(sameTokens(before.items, after.items));
    }
}

test "reindentation rewrites mixed leading whitespace from suite nesting" {
    const source = "func f():\n   if true:\n      var a=1\n  var b=2\n";
    const spaces = try format(std.testing.allocator, source, .{ .tab_size = 4, .insert_spaces = true });
    defer std.testing.allocator.free(spaces);
    try std.testing.expectEqualStrings("func f():\n    if true:\n        var a = 1\n    var b = 2\n", spaces);
    const tabs = try format(std.testing.allocator, source, .{ .tab_size = 4, .insert_spaces = false });
    defer std.testing.allocator.free(tabs);
    try std.testing.expectEqualStrings("func f():\n\tif true:\n\t\tvar a = 1\n\tvar b = 2\n", tabs);
}

test "reindentation keeps continuation lines and multiline literals verbatim" {
    const source = "func f():\n\tvar value = call(\n\t      1,\n\t\t2)\n\tvar text = \"\"\"\n  raw\n\tliteral\n\"\"\"\n\treturn\n";
    const actual = try format(std.testing.allocator, source, .{ .tab_size = 2, .insert_spaces = true });
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings("func f():\n  var value = call(\n\t      1,\n\t\t2)\n  var text = \"\"\"\n  raw\n\tliteral\n\"\"\"\n  return\n", actual);
}

test "reindentation lets standalone comments pop but never establish a level" {
    const source = "func f():\n # loose comment\n   <<<<<<< ours\n  return\n";
    const actual = try format(std.testing.allocator, source, .{ .tab_size = 4, .insert_spaces = true });
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings("func f():\n# loose comment\n   <<<<<<< ours\n    return\n", actual);
}

test "reindentation without tab size keeps the original leading whitespace" {
    const source = "func f():\n   var a=1\n";
    const actual = try format(std.testing.allocator, source, .{});
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings("func f():\n   var a = 1\n", actual);
}

test "formatting leaves unterminated and escaped newline literal payloads intact" {
    const modulo = [_]struct { []const u8, []const u8 }{
        .{ "var value=a%b\n", "var value = a % b\n" },
        .{ "var value=%Child\n", "var value = %Child\n" },
        .{ "var value=child.position%2\n", "var value = child.position % 2\n" },
        .{ "var value=(a)%b\n", "var value = (a) % b\n" },
        .{ "var value=a% child\n", "var value = a % child\n" },
        .{ "var value=$Child.position%2\n", "var value = $Child.position % 2\n" },
        .{ "var value=$Root/Child%2\n", "var value = $Root/Child%2\n" },
        .{ "var value=%Child.position\n", "var value = %Child.position\n" },
    };
    for (modulo) |case| {
        const actual = try format(std.testing.allocator, case[0], .{});
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(case[1], actual);
    }
    const cases = [_][]const u8{ "var text=\"\"\"\n  a+b  \n\n", "var text='a\\\n   b'\n", "var text=r'''\n\n#literal\n  +  '''\n" };
    for (cases) |source| {
        const actual = try format(std.testing.allocator, source, .{ .max_empty_lines = 0, .trim_final_newlines = true, .insert_final_newline = true });
        defer std.testing.allocator.free(actual);
        const expected = try std.mem.replaceOwned(u8, std.testing.allocator, source, "text=", "text = ");
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, actual);
    }
}
