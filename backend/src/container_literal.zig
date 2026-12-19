const std = @import("std");
const lexer = @import("lexer.zig");
const receiver = @import("receiver_expression.zig");
const language = @import("language_completions.zig");

/// A container key. `string` is already-decoded text (an identifier used as a
/// dictionary key); `string_token` and `string_expression` name string source
/// that `select` decodes on demand, so escape handling never leaks allocations
/// into a `Key`.
pub const Key = union(enum) { nil, integer: i64, float: f64, string: []const u16, boolean: bool, string_token: usize, string_expression: usize };

pub const Query = struct {
    source: []const u16,
    tokens: []const lexer.Token,
    tree: *const receiver.Tree,
    godot3: bool = false,
    allocator: std.mem.Allocator = std.heap.page_allocator,

    fn text(self: Query, index: usize) []const u16 {
        const token = self.tokens[index];
        return self.source[token.start..@min(token.end, self.source.len)];
    }

    pub fn key(self: Query, index: usize) ?Key {
        const Frame = union(enum) {
            unary: usize,
            left: usize,
            right: struct { node: usize, left: Key },
        };
        var frames: std.ArrayList(Frame) = .empty;
        defer frames.deinit(self.allocator);
        var current = index;
        var result: ?Key = null;
        evaluate: while (true) {
            switch (self.tree.nodes.items[current].value) {
                .group => |child| {
                    current = child;
                    continue;
                },
                .unary => |operation| {
                    frames.append(self.allocator, .{ .unary = operation.operator }) catch return null;
                    current = operation.operand;
                    continue;
                },
                .binary => |operation| {
                    frames.append(self.allocator, .{ .left = current }) catch return null;
                    current = operation.left;
                    continue;
                },
                .literal => |token| result = self.literalKey(token),
                else => result = null,
            }
            while (frames.pop()) |frame| {
                switch (frame) {
                    .unary => |operator| result = if (result) |value| self.signedKey(operator, value) else null,
                    .left => |node| {
                        const operation = self.tree.nodes.items[node].value.binary;
                        if (result != null and (result.? == .integer or result.? == .float)) {
                            const left = result.?;
                            frames.append(self.allocator, .{ .right = .{ .node = node, .left = left } }) catch return null;
                            current = operation.right;
                            continue :evaluate;
                        }
                        result = self.stringKeyFallback(node, operation.operator);
                    },
                    .right => |pending| {
                        const operator = self.tree.nodes.items[pending.node].value.binary.operator;
                        result = if (result) |right| self.numericKey(operator, pending.left, right) else null;
                        if (result == null) result = self.stringKeyFallback(pending.node, operator);
                    },
                }
            }
            return result;
        }
    }

    fn stringKeyFallback(self: Query, index: usize, operator: usize) ?Key {
        return if (self.is(operator, "+")) .{ .string_expression = index } else null;
    }

    fn signedKey(self: Query, operator_index: usize, key_value: Key) ?Key {
        if (key_value == .float) {
            if (self.is(operator_index, "+")) return key_value;
            if (self.is(operator_index, "-")) return .{ .float = -key_value.float };
            return null;
        }
        if (key_value != .integer) return null;
        const operand = key_value.integer;
        const operator = self.text(operator_index);
        if (std.mem.eql(u16, operator, &.{'+'})) return .{ .integer = operand };
        if (std.mem.eql(u16, operator, &.{'~'})) return .{ .integer = ~operand };
        if (!std.mem.eql(u16, operator, &.{'-'})) return null;
        return .{ .integer = std.math.sub(i64, 0, operand) catch return null };
    }

    fn numericKey(self: Query, operator: usize, left: Key, right: Key) ?Key {
        if (left == .integer and right == .integer) return self.binaryKey(operator, left.integer, right.integer);
        const left_number: f64 = switch (left) {
            .integer => |value| @floatFromInt(value),
            .float => |value| value,
            else => return null,
        };
        const right_number: f64 = switch (right) {
            .integer => |value| @floatFromInt(value),
            .float => |value| value,
            else => return null,
        };
        const value = if (self.is(operator, "+")) left_number + right_number else if (self.is(operator, "-")) left_number - right_number else if (self.is(operator, "*")) left_number * right_number else if (self.is(operator, "/") and right_number != 0) left_number / right_number else return null;
        return if (std.math.isFinite(value)) .{ .float = value } else null;
    }

    fn binaryKey(self: Query, operator_index: usize, left: i64, right: i64) ?Key {
        const operator = self.text(operator_index);
        if (std.mem.eql(u16, operator, &.{'+'})) return .{ .integer = std.math.add(i64, left, right) catch return null };
        if (std.mem.eql(u16, operator, &.{'-'})) return .{ .integer = std.math.sub(i64, left, right) catch return null };
        if (std.mem.eql(u16, operator, &.{'*'})) return .{ .integer = std.math.mul(i64, left, right) catch return null };
        if (std.mem.eql(u16, operator, &.{'&'})) return .{ .integer = left & right };
        if (std.mem.eql(u16, operator, &.{'|'})) return .{ .integer = left | right };
        if (std.mem.eql(u16, operator, &.{'^'})) return .{ .integer = left ^ right };
        // Variant integer shifts are only defined for a non-negative value and
        // a shift count below the i64 width. Godot 4 additionally rejects a
        // negative left operand in debug builds (release is undefined), so a
        // negative value stays unproven instead of being folded.
        if (std.mem.eql(u16, operator, &.{ '<', '<' }) or std.mem.eql(u16, operator, &.{ '>', '>' })) {
            if (left < 0 or right < 0 or right >= 64) return null;
            const shift: u6 = @intCast(right);
            // Shift the unsigned bit pattern: Zig checks signed shifts for
            // overflow, while Godot's Variant shift truncates.
            const bits: u64 = @bitCast(left);
            return .{ .integer = @bitCast(if (std.mem.eql(u16, operator, &.{ '<', '<' })) bits << shift else bits >> shift) };
        }
        if (right == 0) return null;
        if (left == std.math.minInt(i64) and right == -1) return null;
        if (std.mem.eql(u16, operator, &.{'/'})) return .{ .integer = @divTrunc(left, right) };
        if (std.mem.eql(u16, operator, &.{'%'})) return .{ .integer = @rem(left, right) };
        return null;
    }

    fn literalKey(self: Query, index: usize) ?Key {
        const token = self.tokens[index];
        const value = self.text(index);
        if (token.kind == .number) {
            if (integer(value, self.godot3)) |number| return .{ .integer = number };
            return .{ .float = floatLiteral(self.allocator, value, self.godot3) orelse return null };
        }
        if (std.mem.eql(u16, value, std.unicode.utf8ToUtf16LeStringLiteral("null"))) return .nil;
        if (std.mem.eql(u16, value, std.unicode.utf8ToUtf16LeStringLiteral("true"))) return .{ .boolean = true };
        if (std.mem.eql(u16, value, std.unicode.utf8ToUtf16LeStringLiteral("false"))) return .{ .boolean = false };
        if (token.kind != .string) return null;
        return .{ .string_token = index };
    }

    /// Decodes a string-literal key into `scratch`; the caller frees it.
    fn plainKey(self: Query, literal_key: Key, scratch: *?Decoded) std.mem.Allocator.Error!?Key {
        const token = switch (literal_key) {
            .string_token => |index| index,
            .string_expression => |index| {
                const decoded = try self.decodeStringExpression(index) orelse return null;
                scratch.* = decoded;
                return .{ .string = decoded.slice() };
            },
            else => return literal_key,
        };
        const decoded = try decodeString(self.allocator, self.source, self.tokens[token], self.godot3) orelse return null;
        scratch.* = decoded;
        return .{ .string = decoded.slice() };
    }

    pub fn decodeStringKey(self: Query, literal_key: Key) std.mem.Allocator.Error!?Decoded {
        return switch (literal_key) {
            .string_token => |index| try decodeString(self.allocator, self.source, self.tokens[index], self.godot3),
            .string_expression => |index| try self.decodeStringExpression(index),
            else => null,
        };
    }

    fn decodeStringExpression(self: Query, index: usize) std.mem.Allocator.Error!?Decoded {
        var pending: std.ArrayList(usize) = .empty;
        defer pending.deinit(self.allocator);
        var output: std.ArrayList(u16) = .empty;
        var keep_output = false;
        defer if (!keep_output) output.deinit(self.allocator);
        try pending.append(self.allocator, index);
        while (pending.pop()) |current| {
            switch (self.tree.nodes.items[current].value) {
                .group => |child| try pending.append(self.allocator, child),
                .binary => |operation| {
                    if (!self.is(operation.operator, "+")) return null;
                    try pending.append(self.allocator, operation.right);
                    try pending.append(self.allocator, operation.left);
                },
                .literal => |token| {
                    if (self.tokens[token].kind != .string) return null;
                    const decoded = try decodeString(self.allocator, self.source, self.tokens[token], self.godot3) orelse return null;
                    defer self.allocator.free(decoded.text);
                    try output.appendSlice(self.allocator, decoded.slice());
                },
                else => return null,
            }
        }
        const combined = try output.toOwnedSlice(self.allocator);
        keep_output = true;
        return .{ .text = combined, .length = combined.len };
    }

    fn is(self: Query, index: usize, expected: []const u8) bool {
        if (index >= self.tokens.len) return false;
        const token = self.tokens[index];
        if (token.start > token.end or token.end > self.source.len) return false;
        const spelling = self.source[token.start..token.end];
        if (spelling.len != expected.len) return false;
        for (spelling, expected) |unit, byte| if (unit != byte) return false;
        return true;
    }

    pub fn select(self: Query, index: usize, target: Key) std.mem.Allocator.Error!?usize {
        const container = switch (self.tree.nodes.items[index].value) {
            .container => |value| value,
            else => return null,
        };
        var target_scratch: ?Decoded = null;
        defer if (target_scratch) |decoded| self.allocator.free(decoded.text);
        var wanted = try self.plainKey(target, &target_scratch) orelse return null;
        if (container.kind == .array and wanted == .integer and wanted.integer < 0) {
            var length: i64 = 0;
            var entry = container.first;
            while (entry) |entry_index| : (length += 1) entry = self.tree.entries.items[entry_index].next;
            const normalized = length + wanted.integer;
            if (normalized < 0) return null;
            wanted = .{ .integer = normalized };
        }
        var cursor = container.first;
        var position: i64 = 0;
        var selected: ?usize = null;
        while (cursor) |entry_index| : (position += 1) {
            const entry = self.tree.entries.items[entry_index];
            cursor = entry.next;
            var entry_scratch: ?Decoded = null;
            defer if (entry_scratch) |decoded| self.allocator.free(decoded.text);
            const entry_key = if (container.kind == .array) Key{ .integer = position } else try self.plainKey(self.entryKey(entry) orelse return null, &entry_scratch) orelse return null;
            if (!equal(entry_key, wanted)) continue;
            if (selected != null) return null;
            selected = entry.value;
        }
        return selected;
    }

    fn entryKey(self: Query, entry: receiver.Entry) ?Key {
        const index = entry.key orelse return null;
        if (!entry.named_key) return self.key(index);
        return .{ .string = self.text(self.tree.nodes.items[index].value.name) };
    }
};

pub const NumberKind = enum { integer, float };

/// A decoded string literal: `text` is the full allocation (its capacity is
/// the literal's content length) and `length` is how many UTF-16 units it uses.
pub const Decoded = struct {
    text: []u16,
    length: usize,

    pub fn slice(self: Decoded) []const u16 {
        return self.text[0..self.length];
    }
};

/// Decodes the contents of one closed GDScript string token into UTF-16 units.
///
/// A literal dictionary key is the decoded string value, so `{"a\nb": 1}` and
/// `{'a\u000ab': 1}` name the same entry. Escape handling mirrors the engine
/// tokenizer: the common single-character escapes, `\u`/`\U` scalars (4.x only
/// for `\U`), a Godot 4 escaped line break (which contributes no character) and
/// Godot 3's `\/`. A raw `r"..."` prefix keeps backslashes literal, except that a
/// backslash still escapes the quote and itself, as in the engine. Triple-quoted
/// strings use their own delimiter and keep real line breaks. In Godot 4 a
/// surrogate pair may be written as two escapes (`\ud83d\ude00`); a lone
/// surrogate (or any surrogate in Godot 3's UTF-32 strings), `StringName`,
/// `NodePath` and unknown escapes are rejected instead of being guessed.
pub fn decodeString(allocator: std.mem.Allocator, source: []const u16, token: lexer.Token, godot3: bool) std.mem.Allocator.Error!?Decoded {
    if (token.kind != .string or token.end > source.len or token.end < token.start + 2) return null;
    if (!language.closedString(source, token)) return null;
    const literal = source[token.start..token.end];
    const quote = literal[0];
    const delimiter: usize = if (literal.len >= 3 and literal[1] == quote and literal[2] == quote) 3 else 1;
    if (literal.len < delimiter * 2) return null;
    const raw = token.start > 0 and source[token.start - 1] == 'r';
    // `&"..."` (StringName), `^"..."` (NodePath) and `@"..."` are not plain String keys.
    if (token.start > 0) {
        const prefix = if (raw) token.start -| 2 else token.start - 1;
        if (prefix < source.len and (source[prefix] == '&' or source[prefix] == '^' or source[prefix] == '@')) return null;
    }
    const decoded = try allocator.alloc(u16, literal.len - delimiter * 2);
    var keep = false;
    defer if (!keep) allocator.free(decoded);
    var cursor = delimiter;
    var length: usize = 0;
    // Godot 3 tokenizes triple-quoted strings with a real line break inside
    // them; Godot 4 keeps every line break of a multiline literal.
    const multiline = delimiter == 3;
    while (cursor < literal.len - delimiter) {
        const unit = literal[cursor];
        if (unit == 0) return null;
        if ((unit == '\r' or unit == '\n') and !multiline) return null;
        cursor += 1;
        if (unit != '\\' or raw) {
            decoded[length] = unit;
            length += 1;
            if (unit == '\\' and cursor < literal.len - delimiter and (literal[cursor] == quote or literal[cursor] == '\\')) {
                decoded[length] = literal[cursor];
                length += 1;
                cursor += 1;
            }
            continue;
        }
        if (cursor >= literal.len - delimiter) return null;
        const escape = literal[cursor];
        cursor += 1;
        if (!godot3 and (escape == '\n' or escape == '\r')) {
            if (escape == '\r') {
                // A lone escaped carriage return is a degenerate engine case;
                // only a CR LF pair is a well-defined line continuation.
                if (cursor >= literal.len - delimiter or literal[cursor] != '\n') return null;
                cursor += 1;
            }
            continue;
        }
        switch (escape) {
            'a' => decoded[length] = 7,
            'b' => decoded[length] = 8,
            't' => decoded[length] = 9,
            'n' => decoded[length] = 10,
            'v' => decoded[length] = 11,
            'f' => decoded[length] = 12,
            'r' => decoded[length] = 13,
            '\'', '"', '\\' => decoded[length] = escape,
            '/' => decoded[length] = if (godot3) '/' else return null,
            'u', 'U' => {
                if (escape == 'U' and godot3) return null;
                const width: usize = if (escape == 'U') 6 else 4;
                if (width > literal.len - delimiter - cursor) return null;
                var scalar: u32 = 0;
                for (literal[cursor..][0..width]) |digit| {
                    if (digit > 127) return null;
                    scalar = scalar * 16 + (std.fmt.charToDigit(@intCast(digit), 16) catch return null);
                }
                cursor += width;
                if (scalar > 0x10ffff) return null;
                if (scalar >= 0xd800 and scalar <= 0xdfff) {
                    // Godot 3 strings are UTF-32, so a surrogate escape stays a
                    // lone code point that UTF-16 cannot represent faithfully.
                    // Godot 4 only keeps a surrogate pair written as two escapes.
                    if (godot3 or scalar > 0xdbff) return null;
                    const pair = literal[cursor..];
                    if (pair.len < 6 or pair[0] != '\\' or (pair[1] != 'u' and pair[1] != 'U')) return null;
                    var trail: u32 = 0;
                    for (pair[2..6]) |digit| {
                        if (digit > 127) return null;
                        trail = trail * 16 + (std.fmt.charToDigit(@intCast(digit), 16) catch return null);
                    }
                    if (trail < 0xdc00 or trail > 0xdfff) return null;
                    cursor += 6;
                    decoded[length] = @intCast(scalar);
                    decoded[length + 1] = @intCast(trail);
                    length += 2;
                    continue;
                }
                if (scalar > 0xffff) {
                    const supplementary = scalar - 0x10000;
                    decoded[length] = @intCast(0xd800 + (supplementary >> 10));
                    decoded[length + 1] = @intCast(0xdc00 + (supplementary & 0x3ff));
                    length += 2;
                } else {
                    decoded[length] = @intCast(scalar);
                    length += 1;
                }
                continue;
            },
            else => return null,
        }
        length += 1;
    }
    keep = true;
    return .{ .text = decoded, .length = length };
}

/// Mirrors the numeric literal rules of the Godot 3.x and 4.x tokenizers.
///
/// Godot 3 skips `_` anywhere, only recognizes lowercase `x`/`b` prefixes and
/// requires the last character to be a decimal (or hexadecimal) digit.
/// Godot 4 rejects adjacent underscores, underscores directly after a prefix or
/// decimal point, and exponents without a value, while allowing a trailing
/// underscore and uppercase `X`/`B` prefixes.
pub fn numberKind(value: []const u16, godot3: bool) ?NumberKind {
    if (value.len == 0 or value[0] == '_') return null;
    return if (godot3) numberKind3(value) else numberKind4(value);
}

fn digitValue(unit: u16, base: u8) ?u16 {
    const digit: u16 = if (unit >= '0' and unit <= '9')
        unit - '0'
    else if (unit >= 'a' and unit <= 'f')
        unit - 'a' + 10
    else if (unit >= 'A' and unit <= 'F')
        unit - 'A' + 10
    else
        return null;
    return if (digit < base) digit else null;
}

fn numberKind3(value: []const u16) ?NumberKind {
    var logical: usize = 0;
    var first: u16 = 0;
    var last: u16 = 0;
    var period = false;
    var exponent = false;
    var sign = false;
    var hexa = false;
    var binary = false;
    for (value) |unit| {
        if (unit == '_') continue;
        if (unit == '.') {
            if (period or exponent or hexa or binary) return null;
            period = true;
        } else if (unit == 'x') {
            if (hexa or binary or logical != 1 or first != '0') return null;
            hexa = true;
        } else if (hexa and digitValue(unit, 16) != null) {
            // Hexadecimal digit.
        } else if (unit == 'b') {
            if (hexa or binary or logical != 1 or first != '0') return null;
            binary = true;
        } else if (unit == 'e' or unit == 'E') {
            if (hexa or binary or exponent) return null;
            exponent = true;
        } else if (unit >= '0' and unit <= '9') {
            // Decimal digit, also allowed after the binary prefix.
        } else if ((unit == '+' or unit == '-') and exponent) {
            if (sign) return null;
            sign = true;
        } else {
            return null;
        }
        if (logical == 0) first = unit;
        last = unit;
        logical += 1;
    }
    if (logical == 0) return null;
    const valid_last = (last >= '0' and last <= '9') or (hexa and digitValue(last, 16) != null);
    if (!valid_last) return null;
    return if (period or exponent) .float else .integer;
}

fn numberKind4(value: []const u16) ?NumberKind {
    var cursor: usize = 0;
    var base: u8 = 10;
    if (value.len >= 2 and value[0] == '0' and (value[1] == 'x' or value[1] == 'X' or value[1] == 'b' or value[1] == 'B')) {
        base = if (value[1] == 'x' or value[1] == 'X') 16 else 2;
        cursor = 2;
        if (cursor < value.len and value[cursor] == '_') return null;
    }
    var need_digits = base != 10;
    var previous_underscore = false;
    while (cursor < value.len) : (cursor += 1) {
        const unit = value[cursor];
        if (digitValue(unit, base) != null) {
            need_digits = false;
            previous_underscore = false;
            continue;
        }
        if (unit != '_') break;
        if (previous_underscore) return null;
        previous_underscore = true;
    }
    if (need_digits) return null;
    var decimal = false;
    if (cursor < value.len and value[cursor] == '.' and (cursor + 1 >= value.len or value[cursor + 1] != '.')) {
        if (base != 10) return null;
        decimal = true;
        cursor += 1;
        if (cursor < value.len and value[cursor] == '_') return null;
        previous_underscore = false;
        while (cursor < value.len) : (cursor += 1) {
            const unit = value[cursor];
            if (unit >= '0' and unit <= '9') {
                previous_underscore = false;
                continue;
            }
            if (unit != '_') break;
            if (previous_underscore) return null;
            previous_underscore = true;
        }
    }
    if (base == 10 and cursor < value.len and (value[cursor] == 'e' or value[cursor] == 'E')) {
        decimal = true;
        cursor += 1;
        if (cursor < value.len and (value[cursor] == '+' or value[cursor] == '-')) cursor += 1;
        if (cursor >= value.len or value[cursor] < '0' or value[cursor] > '9') return null;
        previous_underscore = false;
        while (cursor < value.len) : (cursor += 1) {
            const unit = value[cursor];
            if (unit >= '0' and unit <= '9') {
                previous_underscore = false;
                continue;
            }
            if (unit != '_') break;
            if (previous_underscore) return null;
            previous_underscore = true;
        }
    }
    if (cursor != value.len) return null;
    return if (decimal) .float else .integer;
}

fn integer(value: []const u16, godot3: bool) ?i64 {
    if (numberKind(value, godot3) != .integer) return null;
    var base: i64 = 10;
    var start: usize = 0;
    if (value.len >= 2 and value[0] == '0' and (value[1] == 'x' or value[1] == 'X' or value[1] == 'b' or value[1] == 'B')) {
        base = if (value[1] == 'x' or value[1] == 'X') 16 else 2;
        start = 2;
    }
    var result: i64 = 0;
    for (value[start..]) |unit| {
        if (unit == '_') continue;
        const digit = std.fmt.charToDigit(std.math.cast(u8, unit) orelse return null, @intCast(base)) catch return null;
        result = std.math.mul(i64, result, base) catch return null;
        result = std.math.add(i64, result, digit) catch return null;
    }
    return result;
}

/// Integer value of a decimal, hexadecimal or binary literal, or null for a
/// float, a malformed token or a value that overflows i64.
pub fn integerLiteral(value: []const u16, godot3: bool) ?i64 {
    return integer(value, godot3);
}

/// Value of a float literal, or null for an integer, a malformed token or a
/// value that is not finite. The engine parses the spelling with `strtod`
/// (Godot 3 skips `_` first), so the token is validated here and then handed
/// to the standard library's parser. The cleaned spelling is built in a small
/// stack buffer and grows through `allocator` when a valid token is longer.
pub fn floatLiteral(allocator: std.mem.Allocator, value: []const u16, godot3: bool) ?f64 {
    if (numberKind(value, godot3) != .float) return null;
    var buffer: [128]u8 = undefined;
    var buffer_first = std.heap.BufferFirstAllocator.init(&buffer, allocator);
    const cleaned = buffer_first.allocator();
    const digits = cleaned.alloc(u8, value.len) catch return null;
    defer cleaned.free(digits);
    var length: usize = 0;
    for (value) |unit| {
        if (unit == '_') continue;
        // A validated number literal is ASCII.
        if (unit > 0x7f) return null;
        digits[length] = @intCast(unit);
        length += 1;
    }
    const parsed = std.fmt.parseFloat(f64, digits[0..length]) catch return null;
    return if (std.math.isFinite(parsed)) parsed else null;
}

test "float literals parse long valid spellings and reject non finite values" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(?f64, 1.5), floatLiteral(allocator, std.unicode.utf8ToUtf16LeStringLiteral("1.5"), false));
    try std.testing.expectEqual(@as(?f64, 150.0), floatLiteral(allocator, std.unicode.utf8ToUtf16LeStringLiteral("1_5_0.0"), false));
    try std.testing.expectEqual(@as(?f64, 0.5), floatLiteral(allocator, std.unicode.utf8ToUtf16LeStringLiteral(".5"), true));
    // Longer than the stack buffer, so the allocator fallback is exercised.
    const long = try std.fmt.allocPrint(allocator, "0.{0:0>200}1", .{@as(u8, 0)});
    defer allocator.free(long);
    const expected = try std.fmt.parseFloat(f64, long);
    const wide = try std.unicode.utf8ToUtf16LeAlloc(allocator, long);
    defer allocator.free(wide);
    try std.testing.expectEqual(@as(?f64, expected), floatLiteral(allocator, wide, false));
    try std.testing.expect(floatLiteral(allocator, std.unicode.utf8ToUtf16LeStringLiteral("1e999"), false) == null);
    try std.testing.expect(floatLiteral(allocator, std.unicode.utf8ToUtf16LeStringLiteral("1"), false) == null);
}

fn equal(left: Key, right: Key) bool {
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .nil => true,
        .integer => |value| value == right.integer,
        .float => |value| value == right.float,
        .boolean => |value| value == right.boolean,
        .string => |value| std.mem.eql(u16, value, right.string),
        .string_token => unreachable,
        .string_expression => unreachable,
    };
}

test "container keys accept bounded integers and reject malformed separators overflow and fractional indices" {
    inline for (.{ .{ "0", 0 }, .{ "0xFF", 255 }, .{ "0XfF", 255 }, .{ "0b1_0", 2 }, .{ "0B1_0", 2 }, .{ "123_456", 123456 }, .{ "1_", 1 } }) |case| {
        try std.testing.expectEqual(@as(?i64, case[1]), integer(std.unicode.utf8ToUtf16LeStringLiteral(case[0]), false));
    }
    inline for (.{ "", "0x", "_1", "1__", "1__2", "0x_1", "1.0", "1e2", "0b12", "9223372036854775808" }) |value| {
        try std.testing.expect(integer(std.unicode.utf8ToUtf16LeStringLiteral(value), false) == null);
    }
    inline for (.{ "0XFF", "0B10", "1._2" }) |value| {
        try std.testing.expect(integer(std.unicode.utf8ToUtf16LeStringLiteral(value), true) == null);
    }
    inline for (.{ .{ "1_", 1 }, .{ "1__2", 12 }, .{ "0x_1", 1 }, .{ "0b_1", 1 } }) |case| {
        try std.testing.expectEqual(@as(?i64, case[1]), integer(std.unicode.utf8ToUtf16LeStringLiteral(case[0]), true));
    }
}

const number_cases_3 = [_]struct { []const u8, ?NumberKind }{
    .{ "1", .integer },    .{ "1.", null },       .{ ".5", .float },      .{ "1.5", .float },
    .{ "1.e2", .float },   .{ "1.E2", .float },   .{ "1e2", .float },     .{ "1E2", .float },
    .{ "1e+2", .float },   .{ "1E+2", .float },   .{ "1e-2", .float },    .{ "1E-2", .float },
    .{ "1e", null },       .{ "1.5e2", .float },  .{ ".5e2", .float },    .{ "1._2", .float },
    .{ "1.2.3", null },    .{ "0xE1", .integer }, .{ "0x1e2", .integer }, .{ "0X1", null },
    .{ "0B10", null },     .{ "0b10", .integer }, .{ "0b1_0", .integer }, .{ "1_0", .integer },
    .{ "1_e2", .float },   .{ "1._", null },      .{ "1._2e3", .float },  .{ "1_.2", .float },
    .{ "1_e", null },      .{ "1e2_", .float },   .{ "1e_2", .float },    .{ "1e2_3", .float },
    .{ "1.e_2", .float },  .{ "0x_1", .integer }, .{ "0x1_", .integer },  .{ "0b_1", .integer },
    .{ "0b1_", .integer }, .{ "1__2", .integer }, .{ "1._2_", .float },   .{ "1_._2", .float },
    .{ "1_", .integer },   .{ "1__", .integer },  .{ "0x", null },        .{ "0b", null },
    .{ "0x_", null },      .{ "0b_", null },      .{ "0b12", .integer },  .{ "1e2__", .float },
    .{ ".5_", .float },    .{ "1_.", null },      .{ "1e+_2", .float },   .{ "0x1__2", .integer },
};

const number_cases_4 = [_]struct { []const u8, ?NumberKind }{
    .{ "1", .integer },   .{ "1.", .float },     .{ ".5", .float },     .{ "1.5", .float },
    .{ "1.e2", .float },  .{ "1.E2", .float },   .{ "1e2", .float },    .{ "1e+2", .float },
    .{ "1e-2", .float },  .{ "1e", null },       .{ "1.5e2", .float },  .{ ".5e2", .float },
    .{ "1._2", null },    .{ "1.2.3", null },    .{ "0xE1", .integer }, .{ "0x1e2", .integer },
    .{ "0X1", .integer }, .{ "0B10", .integer }, .{ "0b10", .integer }, .{ "0b1_0", .integer },
    .{ "1_0", .integer }, .{ "1_e2", .float },   .{ "1._", null },      .{ "1._2e3", null },
    .{ "1_.2", .float },  .{ "1_e", null },      .{ "1e2_", .float },   .{ "1e_2", null },
    .{ "1e2_3", .float }, .{ "1.e_2", null },    .{ "0x_1", null },     .{ "0x1_", .integer },
    .{ "0b_1", null },    .{ "0b1_", .integer }, .{ "1__2", null },     .{ "1._2_", null },
    .{ "1_._2", null },   .{ "1_", .integer },   .{ "1__", null },      .{ "0x", null },
    .{ "0b", null },      .{ "0x_", null },      .{ "0b_", null },      .{ "0b12", null },
    .{ "0x1g", null },    .{ "1e2__", null },    .{ ".5_", .float },    .{ "1_.", .float },
    .{ "1e+_2", null },   .{ "0x1__2", null },
};

test "number literals follow the Godot 3 tokenizer" {
    inline for (number_cases_3) |case| {
        try std.testing.expectEqual(case[1], numberKind(std.unicode.utf8ToUtf16LeStringLiteral(case[0]), true));
    }
}

test "number literals follow the Godot 4 tokenizer" {
    inline for (number_cases_4) |case| {
        try std.testing.expectEqual(case[1], numberKind(std.unicode.utf8ToUtf16LeStringLiteral(case[0]), false));
    }
}

fn expectSelection(comptime input: []const u8, comptime expected: ?[]const u8) !void {
    return expectSelectionFor(input, expected, false);
}

fn expectSelectionFor(comptime input: []const u8, comptime expected: ?[]const u8, comptime godot3: bool) !void {
    const allocator = std.testing.allocator;
    const source = std.unicode.utf8ToUtf16LeStringLiteral(input);
    const tokens = try lexer.lex(allocator, source);
    defer allocator.free(tokens);
    var tree = try receiver.initializer(allocator, source, tokens, 0) orelse return error.TestUnexpectedResult;
    defer tree.deinit();
    const access = tree.nodes.items[tree.root].value.subscript;
    const contents = Query{ .source = source, .tokens = tokens, .tree = &tree, .godot3 = godot3, .allocator = allocator };
    const selected = if (contents.key(access.index)) |target| try contents.select(access.base, target) else null;
    if (expected == null) return std.testing.expect(selected == null);
    const node = tree.nodes.items[selected orelse return error.TestUnexpectedResult];
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral(expected.?), source[tokens[node.start].start..tokens[node.end - 1].end]);
}

test "literal selection preserves heterogeneous array positions and bounded constant keys" {
    inline for (.{
        .{ "[Control.new(), Vector2()][0]", "Control.new()" },
        .{ "[Control.new(), Vector2()][(+0x1)]", "Vector2()" },
        .{ "[10, [20], 30][0b10]", "30" },
        .{ "[10, 20][0 + 1]", "20" },
        .{ "[10, 20, 30][1 + 1]", "30" },
        .{ "[10, 20, 30][2 * 2 - 2]", "30" },
        .{ "[10, 20, 30][4 / 2]", "30" },
        .{ "[10, 20, 30][7 % 5]", "30" },
        .{ "[10, 20][-1]", "20" },
        .{ "[10, 20][-2]", "10" },
        .{ "{1 + 1: Control.new()}[2]", "Control.new()" },
        .{ "{'name': Control.new()}['name']", "Control.new()" },
        .{ "{name = Control.new()}['name']", "Control.new()" },
        .{ "{'😀': [1, 2]}['😀']", "[1, 2]" },
        .{ "{-2: 10, true: 20, false: 30}[-2]", "10" },
        .{ "{1: 10, true: 20}[true]", "20" },
        .{ "{false: 30}[false]", "30" },
        .{ "{'na\\nme': 10}['na\\nme']", "10" },
        .{ "{'na\\nme': 10}['na\\u000ame']", "10" },
        .{ "{'''na\nme''': 10}['na\\nme']", "10" },
        .{ "{'\\u0001': 10}['\\u0001']", "10" },
        .{ "{'\\ud83d\\ude00': 10}['😀']", "10" },
        .{ "{r'na\\nme': 10}[r'na\\nme']", "10" },
    }) |case| try expectSelection(case[0], case[1]);
}

test "literal selection leaves missing dynamic ambiguous and unsupported keys unresolved" {
    inline for (.{
        "[][0]",                 "{}['missing']",                 "[10][-2]",                       "[10][1]",                                 "[10][true]",
        "[10][index]",           "[10][1.0]",                     "[10][0 + 1]",                    "[10][9223372036854775808]",               "{'name': 1, key: 2}['name']",
        "[10][1 / 0]",           "[10][9223372036854775807 + 1]", "{'name': 1, 'name': 2}['name']", "{r'na\\nme': 1}['na\\nme']",
        "{'a\\qb': 1}['a\\qb']", "{'a\\u00': 1}['a\\u00']",       "{'\\ud83d': 1}['\\ud83d']",      "{'\\ud83d\\ud83d': 1}['\\ud83d\\ud83d']",
    }) |input| try expectSelection(input, null);
}

test "null is a stable dictionary key in both Godot generations" {
    inline for (.{ true, false }) |godot3| {
        try expectSelectionFor("{null: 10, true: 20}[null]", "10", godot3);
        try expectSelectionFor("{null: 10}[true]", null, godot3);
    }
}

test "finite floating point literals are stable dictionary keys" {
    inline for (.{ true, false }) |godot3| {
        try expectSelectionFor("{1.5: 10, 2e1: 20}[1.5]", "10", godot3);
        try expectSelectionFor("{2e1: 20}[20.0]", "20", godot3);
        try expectSelectionFor("{1e999: 10}[1e999]", null, godot3);
    }
}

test "finite numeric expressions select floating point dictionary keys" {
    inline for (.{ true, false }) |godot3| {
        try expectSelectionFor("{-1.5: 10}[-1.5]", "10", godot3);
        try expectSelectionFor("{1.5: 10}[+1.5]", "10", godot3);
        try expectSelectionFor("{-1.5: 10}[-(+1.5)]", "10", godot3);
        try expectSelectionFor("{0.0: 10}[-0.0]", "10", godot3);
        try expectSelectionFor("{1.5: 10}[1.0 + 0.5]", "10", godot3);
        try expectSelectionFor("{1.5 + 0.5: 10}[2.0]", "10", godot3);
        try expectSelectionFor("{1.5: 10}[2 - 0.5]", "10", godot3);
        try expectSelectionFor("{-3.0: 10}[-1.5 * 2]", "10", godot3);
        try expectSelectionFor("{1.5: 10}[3 / 2.0]", "10", godot3);
        try expectSelectionFor("{1.5: 10}[3.0 / 2]", "10", godot3);
        try expectSelectionFor("{3.5: 10}[(1 + 2) + 0.5]", "10", godot3);
        try expectSelectionFor("{1.5: 10}[3.0 * (1.5 - 1)]", "10", godot3);
    }
}

test "numeric key folding rejects unsafe operations and preserves key types" {
    inline for (.{ true, false }) |godot3| {
        try expectSelectionFor("{1.0: 10}[1.0 / 0.0]", null, godot3);
        try expectSelectionFor("{1.0: 10}[1.0 / -0.0]", null, godot3);
        try expectSelectionFor("{1.0: 10}[1e308 * 2.0]", null, godot3);
        try expectSelectionFor("{1.0: 10}[1e308 + 1e308]", null, godot3);
        try expectSelectionFor("{1.0: 10}[1.0 % 2]", null, godot3);
        try expectSelectionFor("{1.0: 10}[~1.0]", null, godot3);
        try expectSelectionFor("{1.0: 10}[true + 0.0]", null, godot3);
        try expectSelectionFor("{1.0: 10}['1' + 0.0]", null, godot3);
        try expectSelectionFor("{1: 10}[0.5 + 0.5]", null, godot3);
        try expectSelectionFor("{1.0: 10}[3 / 2]", null, godot3);
        try expectSelectionFor("[10, 20][0.5 + 0.5]", null, godot3);
        try expectSelectionFor("{-1.5: 10, -1.5: 20}[-1.5]", null, godot3);
    }
}

test "string keys follow each Godot generation's escape rules" {
    try expectSelectionFor("{'a\\/b': 1}['a/b']", "1", true);
    try expectSelectionFor("{'a\\/b': 1}['a/b']", null, false);
    try expectSelectionFor("{'a\\U0001F600': 1}['a\\U0001F600']", null, true);
    try expectSelectionFor("{'a\\U0001F600': 1}['a\\U0001F600']", "1", false);
    try expectSelectionFor("{'\\ud83d\\ude00': 1}['😀']", null, true);
    try expectSelectionFor("{'line\\\ncontinued': 1}['linecontinued']", "1", false);
    try expectSelectionFor("{'line\\\ncontinued': 1}['linecontinued']", null, true);
    try expectSelectionFor("{'''line\ncontinued''': 1}['line\\ncontinued']", "1", true);
}

test "string decoder accepts source-start literals without prefix underflow" {
    const allocator = std.testing.allocator;
    inline for (.{ false, true }) |godot3| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral("\"Panel\"");
        const tokens = try lexer.lex(allocator, source);
        defer allocator.free(tokens);
        const decoded = (try decodeString(allocator, source, tokens[0], godot3)) orelse return error.TestUnexpectedResult;
        defer allocator.free(decoded.text);
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Panel"), decoded.slice());
    }
}

test "container keys follow each Godot generation's integer prefix casing" {
    try expectSelection("[10, 20][0X1]", "20");
    try expectSelection("[10, 20][0B1]", "20");
    try expectSelectionFor("[10, 20][0X1]", null, true);
    try expectSelectionFor("[10, 20][0B1]", null, true);
}

test "constant keys reject signed division overflow without crashing" {
    inline for (.{ true, false }) |godot3| {
        try expectSelectionFor("[10][(-9223372036854775807 - 1) / -1]", null, godot3);
        try expectSelectionFor("[10][(-9223372036854775807 - 1) % -1]", null, godot3);
        try expectSelectionFor("{(-9223372036854775807 - 1) / -1: 10}[0]", null, godot3);
        try expectSelectionFor("[10][-1 / 2]", "10", godot3);
        try expectSelectionFor("[10][-2 % 2]", "10", godot3);
    }
}

test "constant bitwise keys select exact array and dictionary elements" {
    inline for (.{ true, false }) |godot3| {
        try expectSelectionFor("[10, 20][3 & 1]", "20", godot3);
        try expectSelectionFor("[10, 20][0 | 1]", "20", godot3);
        try expectSelectionFor("[10, 20][3 ^ 2]", "20", godot3);
        try expectSelectionFor("[10, 20][~(-2)]", "20", godot3);
        try expectSelectionFor("{~0: 10}[-1]", "10", godot3);
        try expectSelectionFor("{3 & 1: 10, 2: 20}[0 | 1]", "10", godot3);
        try expectSelectionFor("[10, 20][(0 | 1) & 3 ^ 0]", "20", godot3);
        try expectSelectionFor("{1: 10, 3 & 1: 20}[1]", null, godot3);
        try expectSelectionFor("[10][true & 1]", null, godot3);
        try expectSelectionFor("[10][~false]", null, godot3);
    }
}

test "constant shift keys fold only in the Variant range" {
    inline for (.{ true, false }) |godot3| {
        try expectSelectionFor("[10, 20][1 << 0]", "20", godot3);
        try expectSelectionFor("[10, 20][2 >> 1]", "20", godot3);
        try expectSelectionFor("[10, 20][(1 << 1) >> 1]", "20", godot3);
        try expectSelectionFor("{3 << 2: 10}[12]", "10", godot3);
        // Variant shifts reject a negative operand, a negative count and a
        // count of 64 or more, so those keys stay unproven.
        try expectSelectionFor("[10, 20][-1 << 1]", null, godot3);
        try expectSelectionFor("[10, 20][1 << -1]", null, godot3);
        try expectSelectionFor("[10, 20][1 << 64]", null, godot3);
        try expectSelectionFor("[10, 20][1 >> 64]", null, godot3);
        try expectSelectionFor("[10, 20][1 << 0x40]", null, godot3);
    }
}
