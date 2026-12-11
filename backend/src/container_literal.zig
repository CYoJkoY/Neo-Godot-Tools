const std = @import("std");
const lexer = @import("lexer.zig");
const receiver = @import("receiver_expression.zig");
const language = @import("language_completions.zig");

pub const Key = union(enum) { integer: i64, string: []const u16, boolean: bool };

pub const Query = struct {
    source: []const u16,
    tokens: []const lexer.Token,
    tree: *const receiver.Tree,
    godot3: bool = false,

    fn text(self: Query, index: usize) []const u16 {
        const token = self.tokens[index];
        return self.source[token.start..@min(token.end, self.source.len)];
    }

    pub fn key(self: Query, index: usize) ?Key {
        const node = self.tree.nodes.items[index];
        return switch (node.value) {
            .group => |child| self.key(child),
            .literal => |token| self.literalKey(token),
            .unary => |operation| self.signedKey(operation),
            .binary => |operation| self.binaryKey(operation),
            else => null,
        };
    }

    fn signedKey(self: Query, operation: @FieldType(@FieldType(receiver.Node, "value"), "unary")) ?Key {
        const operand = self.key(operation.operand) orelse return null;
        if (operand != .integer) return null;
        const operator = self.text(operation.operator);
        if (std.mem.eql(u16, operator, &.{'+'})) return operand;
        if (std.mem.eql(u16, operator, &.{'~'})) return .{ .integer = ~operand.integer };
        if (!std.mem.eql(u16, operator, &.{'-'})) return null;
        return .{ .integer = std.math.sub(i64, 0, operand.integer) catch return null };
    }

    fn binaryKey(self: Query, operation: @FieldType(@FieldType(receiver.Node, "value"), "binary")) ?Key {
        const left = self.key(operation.left) orelse return null;
        const right = self.key(operation.right) orelse return null;
        if (left != .integer or right != .integer) return null;
        const operator = self.text(operation.operator);
        if (std.mem.eql(u16, operator, &.{'+'})) return .{ .integer = std.math.add(i64, left.integer, right.integer) catch return null };
        if (std.mem.eql(u16, operator, &.{'-'})) return .{ .integer = std.math.sub(i64, left.integer, right.integer) catch return null };
        if (std.mem.eql(u16, operator, &.{'*'})) return .{ .integer = std.math.mul(i64, left.integer, right.integer) catch return null };
        if (std.mem.eql(u16, operator, &.{'&'})) return .{ .integer = left.integer & right.integer };
        if (std.mem.eql(u16, operator, &.{'|'})) return .{ .integer = left.integer | right.integer };
        if (std.mem.eql(u16, operator, &.{'^'})) return .{ .integer = left.integer ^ right.integer };
        if (right.integer == 0) return null;
        if (left.integer == std.math.minInt(i64) and right.integer == -1) return null;
        if (std.mem.eql(u16, operator, &.{'/'})) return .{ .integer = @divTrunc(left.integer, right.integer) };
        if (std.mem.eql(u16, operator, &.{'%'})) return .{ .integer = @rem(left.integer, right.integer) };
        return null;
    }

    fn literalKey(self: Query, index: usize) ?Key {
        const token = self.tokens[index];
        const value = self.text(index);
        if (token.kind == .number) return .{ .integer = integer(value, self.godot3) orelse return null };
        if (std.mem.eql(u16, value, std.unicode.utf8ToUtf16LeStringLiteral("true"))) return .{ .boolean = true };
        if (std.mem.eql(u16, value, std.unicode.utf8ToUtf16LeStringLiteral("false"))) return .{ .boolean = false };
        if (token.kind != .string or !language.closedString(self.source, token)) return null;
        if (value.len < 2 or std.mem.indexOfAny(u16, value[1 .. value.len - 1], &.{ '\\', '\r', '\n', value[0] }) != null) return null;
        return .{ .string = value[1 .. value.len - 1] };
    }

    pub fn select(self: Query, index: usize, target: Key) ?usize {
        const container = switch (self.tree.nodes.items[index].value) {
            .container => |value| value,
            else => return null,
        };
        var wanted = target;
        if (container.kind == .array and target == .integer and target.integer < 0) {
            var length: i64 = 0;
            var entry = container.first;
            while (entry) |entry_index| : (length += 1) entry = self.tree.entries.items[entry_index].next;
            const normalized = length + target.integer;
            if (normalized < 0) return null;
            wanted = .{ .integer = normalized };
        }
        var cursor = container.first;
        var position: i64 = 0;
        var selected: ?usize = null;
        while (cursor) |entry_index| : (position += 1) {
            const entry = self.tree.entries.items[entry_index];
            cursor = entry.next;
            const entry_key = if (container.kind == .array) Key{ .integer = position } else self.entryKey(entry) orelse return null;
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

fn equal(left: Key, right: Key) bool {
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .integer => |value| value == right.integer,
        .boolean => |value| value == right.boolean,
        .string => |value| std.mem.eql(u16, value, right.string),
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
    const contents = Query{ .source = source, .tokens = tokens, .tree = &tree, .godot3 = godot3 };
    const selected = if (contents.key(access.index)) |target| contents.select(access.base, target) else null;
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
    }) |case| try expectSelection(case[0], case[1]);
}

test "literal selection leaves missing dynamic ambiguous and unsupported keys unresolved" {
    inline for (.{
        "[][0]",           "{}['missing']",                 "[10][-2]",                       "[10][1]",                   "[10][true]",
        "[10][index]",     "[10][1.0]",                     "[10][0 + 1]",                    "[10][9223372036854775808]", "{'name': 1, key: 2}['name']",
        "[10][1 / 0]",     "[10][9223372036854775807 + 1]", "{'name': 1, 'name': 2}['name']", "{'na\\nme': 1}['na\\nme']", "{'''name''': 1}['name']",
        "{null: 1}[null]",
    }) |input| try expectSelection(input, null);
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
