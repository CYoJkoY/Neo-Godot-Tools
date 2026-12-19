const std = @import("std");

/// One provable argument of a `%` format expression. A `string` is owned by
/// the caller; an `integer` and a `float` are plain values.
pub const Argument = union(enum) { string: []const u16, integer: i64, float: f64, boolean: bool };

/// The state `String::sprintf` keeps between a `%` and its directive. Every
/// `%` resets it to these defaults.
const Spec = struct {
    min_chars: usize = 0,
    min_decimals: usize = 6,
    in_decimals: bool = false,
    pad_with_zeros: bool = false,
    left_justified: bool = false,
    show_sign: bool = false,
    as_unsigned: bool = false,
};

/// Substitutes the modeled directives of Godot's `String::sprintf` into an
/// already folded base string.
///
/// Flags (`-`, `+`, `0`, and Godot 4's `u`), a decimal width and a `.`
/// precision are applied exactly as the engine applies them, for the
/// directives whose output is exactly reproducible: `%%`, `%s`, `%d`, `%o`,
/// `%x`, `%X`, `%c` and `%f`. `%f` only folds when the value's exact decimal
/// expansion fits the precision `String::num` prints (capped at 16 digits in
/// Godot 3 and 32 in Godot 4, then padded back to the requested precision),
/// because the engine rounds through the platform C library's `printf`,
/// whose tie behavior is not ours to guess. `%v`, dynamic `*` width, the
/// `%i` directive and argument-count mismatches stay unproven. Folded output
/// grows through the caller's allocator; only `usize` arithmetic overflow or
/// allocation failure prevents a result.
///
/// Godot prints a negative integer as a sign followed by the magnitude in the
/// requested base, so `%x` of -7 is `-7` rather than a two's complement, and
/// `%X` only uppercases the digits. `%c` and the `%u` flag follow the selected
/// generation's rules.
///
/// Every argument must be consumed by exactly one placeholder: Godot reports
/// "not enough arguments" or "not all arguments converted" otherwise, and
/// both are errors rather than values. Returns an owned string, or null when
/// the expression is not provable.
pub fn format(allocator: std.mem.Allocator, base: []const u16, arguments: []const Argument, godot3: bool) std.mem.Allocator.Error!?[]const u16 {
    var output: std.ArrayList(u16) = .empty;
    // `toOwnedSlice` empties the list, so the deferred deinit is a no-op on
    // success and still releases the buffer on every `null` return.
    defer output.deinit(allocator);
    var used: usize = 0;
    var index: usize = 0;
    var in_format = false;
    var spec: Spec = .{};
    while (index < base.len) {
        const unit = base[index];
        index += 1;
        if (!in_format) {
            if (unit == '%') {
                in_format = true;
                spec = .{};
                continue;
            }
            try output.append(allocator, unit);
            continue;
        }
        switch (unit) {
            '%' => {
                try output.append(allocator, '%');
                in_format = false;
            },
            '-' => spec.left_justified = true,
            '+' => spec.show_sign = true,
            // Godot 4's "treat as unsigned"; Godot 3 rejects the character.
            'u' => {
                if (godot3) return null;
                spec.as_unsigned = true;
            },
            '0'...'9' => {
                const digit: usize = unit - '0';
                if (spec.in_decimals) {
                    spec.min_decimals = grow(spec.min_decimals, digit) orelse return null;
                } else if (unit == '0' and spec.min_chars == 0) {
                    // A `0` flag before any width asks for zero padding, but
                    // the engine ignores it after `-`.
                    if (!spec.left_justified) spec.pad_with_zeros = true;
                } else {
                    spec.min_chars = grow(spec.min_chars, digit) orelse return null;
                }
            },
            '.' => {
                if (spec.in_decimals) return null;
                spec.in_decimals = true;
                spec.min_decimals = 0;
            },
            's', 'd', 'o', 'x', 'X', 'f', 'c' => {
                if (used >= arguments.len) return null;
                const argument = arguments[used];
                used += 1;
                in_format = false;
                const text = switch (unit) {
                    's' => try formattedString(allocator, argument, spec, godot3),
                    'd', 'o', 'x', 'X' => try formattedInteger(allocator, argument, spec, unit),
                    'f' => try formattedFloat(allocator, argument, spec, godot3),
                    else => try formattedCharacter(allocator, argument, spec, godot3),
                } orelse return null;
                defer allocator.free(text);
                try output.appendSlice(allocator, text);
            },
            else => return null,
        }
    }
    if (in_format) return null;
    if (used != arguments.len) return null;
    return try output.toOwnedSlice(allocator);
}

/// Grows a width or precision digit by digit, refusing `usize` overflow.
fn grow(value: usize, digit: usize) ?usize {
    if (value > (std.math.maxInt(usize) - digit) / 10) return null;
    return value * 10 + digit;
}

/// Pads `text` to `width` with `character`, on the right when `left`.
fn padOwned(allocator: std.mem.Allocator, text: []const u16, width: usize, character: u16, left: bool) std.mem.Allocator.Error!?[]const u16 {
    const padding = if (width > text.len) width - text.len else 0;
    const total = std.math.add(usize, text.len, padding) catch return null;
    const result = try allocator.alloc(u16, total);
    if (left) {
        @memcpy(result[0..text.len], text);
        @memset(result[text.len..], character);
    } else {
        @memset(result[0..padding], character);
        @memcpy(result[padding..], text);
    }
    return result;
}

fn padString(allocator: std.mem.Allocator, text: []const u16, spec: Spec, godot3: bool) std.mem.Allocator.Error!?[]const u16 {
    const length = codePointCount(text);
    const padding = spec.min_chars -| length;
    if (godot3 and padding != 0 and length != text.len) return null;
    const width = std.math.add(usize, text.len, padding) catch return null;
    return padOwned(allocator, text, width, ' ', spec.left_justified);
}

/// Inserts a sign at `position`, which is before the digits for a zero-padded
/// number and right before them for a space-padded one.
fn withSign(allocator: std.mem.Allocator, text: []const u16, sign: u16, position: usize) std.mem.Allocator.Error![]const u16 {
    const result = try allocator.alloc(u16, text.len + 1);
    @memcpy(result[0..position], text[0..position]);
    result[position] = sign;
    @memcpy(result[position + 1 ..], text[position..]);
    return result;
}

fn formattedString(allocator: std.mem.Allocator, argument: Argument, spec: Spec, godot3: bool) std.mem.Allocator.Error!?[]const u16 {
    var buffer: [66]u16 = undefined;
    const owned: ?[]const u16 = switch (argument) {
        .string => |value| value,
        .integer => |value| signedText(&buffer, value, 10, false),
        .float => |value| try variantFloatString(allocator, value, godot3),
        // Godot 3's `Variant::stringify` capitalizes booleans (`True`/`False`);
        // Godot 4 prints them lowercase.
        .boolean => |value| if (godot3)
            if (value) std.unicode.utf8ToUtf16LeStringLiteral("True") else std.unicode.utf8ToUtf16LeStringLiteral("False")
        else if (value) std.unicode.utf8ToUtf16LeStringLiteral("true") else std.unicode.utf8ToUtf16LeStringLiteral("false"),
    };
    const text = owned orelse return null;
    defer switch (argument) {
        .float => allocator.free(text),
        else => {},
    };
    // `%s` pads with spaces only; the `0` flag does not apply.
    return padString(allocator, text, spec, godot3);
}

/// Folds only float-to-String conversions whose decimal representation is
/// exact at the precision selected by the engine. Godot 3 uses `%lf`'s six
/// default decimals; Godot 4 uses fourteen decimals for magnitudes through
/// ten. Larger Godot 4 values adjust precision by `log10`, so they stay
/// unproven here instead of relying on platform-specific rounding.
fn variantFloatString(allocator: std.mem.Allocator, value: f64, godot3: bool) std.mem.Allocator.Error!?[]const u16 {
    if (!std.math.isFinite(value)) return null;
    const magnitude = @abs(value);
    if (!godot3 and magnitude > 10) return null;
    const decimals: usize = if (godot3) 6 else 14;
    const limit: usize = if (godot3) 256 else 325;
    const fixed = (try exactFixed(allocator, magnitude, decimals, limit)) orelse return null;
    defer allocator.free(fixed);
    var length = fixed.len;
    if (std.mem.indexOfScalar(u16, fixed, '.')) |point| {
        while (length > point + 1 and fixed[length - 1] == '0') length -= 1;
        if (length == point + 1) length = point;
    }
    const negative = std.math.signbit(value);
    const output = try allocator.alloc(u16, length + @intFromBool(negative));
    if (negative) output[0] = '-';
    @memcpy(output[@intFromBool(negative)..], fixed[0..length]);
    return output;
}

fn formattedInteger(allocator: std.mem.Allocator, argument: Argument, spec: Spec, directive: u16) std.mem.Allocator.Error!?[]const u16 {
    const value = switch (argument) {
        .integer => |number| number,
        // A float argument is truncated by the engine; that conversion stays
        // unproven.
        else => return null,
    };
    const radix: u8 = switch (directive) {
        'd' => 10,
        'o' => 8,
        else => 16,
    };
    const uppercase = directive == 'X';
    var buffer: [66]u16 = undefined;
    var negative = false;
    const text: []const u16 = if (spec.as_unsigned) unsigned: {
        var bits: u64 = @bitCast(value);
        // In unsigned hex, a negative value that fits in 32 bits is trimmed
        // to that width, matching the engine.
        if (radix == 16 and value < 0 and value >= std.math.minInt(i32)) bits &= 0xffffffff;
        break :unsigned unsignedText(&buffer, bits, radix, uppercase);
    } else signed: {
        negative = value < 0;
        // The engine prints the magnitude and inserts the sign afterwards,
        // so the padding width can reserve room for it.
        break :signed magnitudeText(&buffer, value, radix, uppercase);
    };
    const number_length = text.len;
    const pad_width = if (negative or spec.show_sign) spec.min_chars -| 1 else spec.min_chars;
    const pad_character: u16 = if (spec.pad_with_zeros) '0' else ' ';
    const padded = (try padOwned(allocator, text, pad_width, pad_character, spec.left_justified)) orelse return null;
    if (!negative and !spec.show_sign) return padded;
    defer allocator.free(padded);
    const position = if (spec.left_justified or spec.pad_with_zeros) 0 else padded.len - number_length;
    return try withSign(allocator, padded, if (negative) '-' else '+', position);
}

fn formattedFloat(allocator: std.mem.Allocator, argument: Argument, spec: Spec, godot3: bool) std.mem.Allocator.Error!?[]const u16 {
    const value: f64 = switch (argument) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        else => return null,
    };
    if (!std.math.isFinite(value)) return null;
    // `String::num` caps the decimals it prints, but `pad_decimals` then
    // pads the trimmed result back out to the requested precision.
    const printed_decimals = @min(spec.min_decimals, if (godot3) @as(usize, 16) else 32);
    const buffer_limit: usize = if (godot3) 256 else 325;
    const text = (try exactFixed(allocator, @abs(value), printed_decimals, buffer_limit)) orelse return null;
    const extra = spec.min_decimals - printed_decimals;
    const total = std.math.add(usize, text.len, extra) catch {
        allocator.free(text);
        return null;
    };
    var full = text;
    var padded: ?[]const u16 = null;
    if (extra > 0) {
        const result = try allocator.alloc(u16, total);
        @memcpy(result[0..text.len], text);
        @memset(result[text.len..], '0');
        padded = result;
        full = result;
    }
    defer allocator.free(text);
    defer if (padded) |result| allocator.free(result);
    // Godot 3 tests `value < 0` while Godot 4 tests the sign bit, so -0.0
    // keeps its sign only in Godot 4.
    const negative = if (godot3) value < 0 else std.math.signbit(value);
    const initial_length = full.len;
    const pad_width = if (negative or spec.show_sign) spec.min_chars -| 1 else spec.min_chars;
    const pad_character: u16 = if (spec.pad_with_zeros) '0' else ' ';
    const padded_text = (try padOwned(allocator, full, pad_width, pad_character, spec.left_justified)) orelse return null;
    if (!negative and !spec.show_sign) return padded_text;
    defer allocator.free(padded_text);
    const position = if (spec.left_justified or spec.pad_with_zeros) 0 else padded_text.len - initial_length;
    return try withSign(allocator, padded_text, if (negative) '-' else '+', position);
}

fn formattedCharacter(allocator: std.mem.Allocator, argument: Argument, spec: Spec, godot3: bool) std.mem.Allocator.Error!?[]const u16 {
    var buffer: [2]u16 = undefined;
    const text: []const u16 = switch (argument) {
        .integer => |value| blk: {
            if (value < 0) return null;
            const code: u21 = if (godot3) limited: {
                // Godot 3's `%c` only accepts an unsigned byte.
                if (value > 255) return null;
                break :limited @intCast(value);
            } else unicode: {
                if (value > 0x10ffff or (value >= 0xd800 and value <= 0xdfff)) return null;
                break :unicode @intCast(value);
            };
            break :blk encodeCodePoint(code, &buffer);
        },
        .string => |value| blk: {
            // Godot 3 strings count UTF-16 code units on Windows and code
            // points elsewhere; only a one-unit string is unambiguous.
            if (godot3) {
                if (value.len != 1) return null;
            } else if (codePointCount(value) != 1) {
                return null;
            }
            break :blk value;
        },
        .float => |value| blk: {
            if (!std.math.isFinite(value)) return null;
            const truncated = @trunc(value);
            const maximum: f64 = if (godot3) 255 else 0x10ffff;
            if (truncated < 0 or truncated > maximum) return null;
            const code: u21 = @intFromFloat(truncated);
            if (!godot3 and code >= 0xd800 and code <= 0xdfff) return null;
            break :blk encodeCodePoint(code, &buffer);
        },
        .boolean => return null,
    };
    return padString(allocator, text, spec, godot3);
}

fn encodeCodePoint(code: u21, buffer: *[2]u16) []const u16 {
    if (code <= 0xffff) {
        buffer[0] = @intCast(code);
        return buffer[0..1];
    }
    const offset = code - 0x10000;
    buffer[0] = @intCast(0xd800 + (offset >> 10));
    buffer[1] = @intCast(0xdc00 + (offset & 0x3ff));
    return buffer[0..2];
}

fn codePointCount(value: []const u16) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index < value.len) : (count += 1) {
        const surrogate_pair = value[index] >= 0xd800 and value[index] <= 0xdbff and index + 1 < value.len and
            value[index + 1] >= 0xdc00 and value[index + 1] <= 0xdfff;
        index += if (surrogate_pair) 2 else 1;
    }
    return count;
}

/// The exact fixed-point expansion of a non-negative finite double with
/// `decimals` fractional digits, or null when it would need rounding or
/// overflow the engine's conversion buffer.
///
/// A double is `mantissa * 2^exponent` exactly. Trimming the mantissa's
/// trailing zero bits leaves an odd mantissa, so a negative exponent `k`
/// gives the exact decimal `mantissa * 5^k / 10^k` with exactly `k` fraction
/// digits. When `k` exceeds the requested precision the engine's `printf`
/// would round, and the platform C library owns that tie behavior, so the
/// value stays unproven instead of guessing.
fn exactFixed(allocator: std.mem.Allocator, value: f64, decimals: usize, buffer_limit: usize) std.mem.Allocator.Error!?[]const u16 {
    if (value == 0) {
        // Zero: the conversion prints "0" and the decimal padding restores
        // the requested zeros.
        const result = try allocator.alloc(u16, if (decimals > 0) decimals + 2 else 1);
        result[0] = '0';
        if (decimals > 0) {
            result[1] = '.';
            @memset(result[2..], '0');
        }
        return result;
    }
    const bits: u64 = @bitCast(value);
    const exponent: u11 = @intCast((bits >> 52) & 0x7ff);
    var mantissa: u64 = bits & ((@as(u64, 1) << 52) - 1);
    var binary_exponent: i32 = undefined;
    if (exponent == 0) {
        binary_exponent = -1074;
    } else {
        mantissa |= @as(u64, 1) << 52;
        binary_exponent = @as(i32, exponent) - 1075;
    }
    const trailing = @ctz(mantissa);
    mantissa >>= @intCast(trailing);
    binary_exponent += trailing;

    // Little-endian decimal digits of the exact numerator.
    var digits: std.ArrayList(u8) = .empty;
    defer digits.deinit(allocator);
    var remaining_mantissa = mantissa;
    while (remaining_mantissa != 0) : (remaining_mantissa /= 10) {
        try digits.append(allocator, @intCast(remaining_mantissa % 10));
    }
    var fraction: usize = 0;
    if (binary_exponent >= 0) {
        var remaining: i32 = binary_exponent;
        while (remaining > 0) : (remaining -= 1) try multiplyDigits(&digits, allocator, 2);
    } else {
        fraction = @intCast(-binary_exponent);
        if (fraction > decimals) return null;
        var remaining = fraction;
        while (remaining > 0) : (remaining -= 1) try multiplyDigits(&digits, allocator, 5);
    }
    while (digits.items.len < fraction) try digits.append(allocator, 0);

    const integer_digits = digits.items.len - fraction;
    const total = (if (integer_digits == 0) 1 else integer_digits) + (if (decimals > 0) decimals + 1 else 0);
    // `snprintf` writes at most `buffer_limit - 1` characters; a longer
    // expansion would be truncated by the engine.
    if (total > buffer_limit - 1) return null;
    const result = try allocator.alloc(u16, total);
    var position: usize = 0;
    if (integer_digits == 0) {
        result[0] = '0';
        position = 1;
    } else {
        var index = digits.items.len;
        while (index > fraction) : (index -= 1) {
            result[position] = '0' + digits.items[index - 1];
            position += 1;
        }
    }
    if (decimals > 0) {
        result[position] = '.';
        position += 1;
        var written: usize = 0;
        var index = fraction;
        while (index > 0) : (index -= 1) {
            result[position] = '0' + digits.items[index - 1];
            position += 1;
            written += 1;
        }
        while (written < decimals) : (written += 1) {
            result[position] = '0';
            position += 1;
        }
    }
    return result;
}

fn multiplyDigits(digits: *std.ArrayList(u8), allocator: std.mem.Allocator, factor: u8) std.mem.Allocator.Error!void {
    var carry: u16 = 0;
    for (digits.items) |*digit| {
        const product: u16 = @as(u16, digit.*) * factor + carry;
        digit.* = @intCast(product % 10);
        carry = product / 10;
    }
    while (carry != 0) {
        try digits.append(allocator, @intCast(carry % 10));
        carry /= 10;
    }
}

/// Godot's `String::num_int64(ABS(value), base)`: the magnitude of `value` in
/// `radix`, without a sign.
fn magnitudeText(buffer: *[66]u16, value: i64, radix: u8, uppercase: bool) []const u16 {
    // `-value` overflows for the smallest i64, so the magnitude is computed
    // in unsigned arithmetic.
    const magnitude: u64 = if (value < 0) @as(u64, @bitCast(-(value + 1))) + 1 else @intCast(value);
    return unsignedText(buffer, magnitude, radix, uppercase);
}

/// Godot's `String::num_int64(ABS(value), base)` with the sign prepended: the
/// magnitude is printed in `radix`, and a negative value keeps a leading `-`
/// in every base.
fn signedText(buffer: *[66]u16, value: i64, radix: u8, uppercase: bool) []const u16 {
    const digits = magnitudeText(buffer, value, radix, uppercase);
    if (value >= 0) return digits;
    // Make room for the sign in front of the magnitude.
    std.mem.copyBackwards(u16, buffer[1 .. digits.len + 1], digits);
    buffer[0] = '-';
    return buffer[0 .. digits.len + 1];
}

fn unsignedText(buffer: *[66]u16, value: u64, radix: u8, uppercase: bool) []const u16 {
    var digits: [64]u16 = undefined;
    var count: usize = 0;
    var remaining = value;
    while (remaining != 0) : (remaining /= radix) {
        const digit: u16 = @intCast(remaining % radix);
        digits[count] = if (digit < 10) '0' + digit else (if (uppercase) @as(u16, 'A') else @as(u16, 'a')) + digit - 10;
        count += 1;
    }
    var length: usize = 0;
    if (count == 0) {
        buffer[length] = '0';
        length += 1;
    }
    while (count > 0) {
        count -= 1;
        buffer[length] = digits[count];
        length += 1;
    }
    return buffer[0..length];
}

fn expectFormat(godot3: bool, expected: []const u8, base: []const u16, arguments: []const Argument) !void {
    const allocator = std.testing.allocator;
    const result = (try format(allocator, base, arguments, godot3)) orelse return error.TestUnexpectedResult;
    defer allocator.free(result);
    const expected16 = try std.unicode.utf8ToUtf16LeAlloc(allocator, expected);
    defer allocator.free(expected16);
    try std.testing.expectEqualSlices(u16, expected16, result);
}

fn expectUnproven(godot3: bool, base: []const u16, arguments: []const Argument) !void {
    const allocator = std.testing.allocator;
    const result = try format(allocator, base, arguments, godot3);
    if (result) |value| allocator.free(value);
    try std.testing.expect(result == null);
}

test "format expressions substitute the exactly reproducible directives" {
    const literal = std.unicode.utf8ToUtf16LeStringLiteral;
    try expectFormat(false, "Panel/Marker", literal("Panel/%s"), &.{.{ .string = literal("Marker") }});
    try expectFormat(false, "100%", literal("100%%"), &.{});
    try expectFormat(false, "%s", literal("%%s"), &.{});
    try expectFormat(false, "a/b", literal("%s/%s"), &.{ .{ .string = literal("a") }, .{ .string = literal("b") } });
    try expectFormat(false, "value 255", literal("value %d"), &.{.{ .integer = 255 }});
    try expectFormat(false, "377", literal("%o"), &.{.{ .integer = 255 }});
    try expectFormat(false, "ff", literal("%x"), &.{.{ .integer = 255 }});
    try expectFormat(false, "FF", literal("%X"), &.{.{ .integer = 255 }});
    // `%s` prints an integer in decimal, like Variant-to-String conversion.
    try expectFormat(false, "1", literal("%s"), &.{.{ .integer = 1 }});
    try expectFormat(false, "true", literal("%s"), &.{.{ .boolean = true }});
    try expectFormat(false, "false", literal("%s"), &.{.{ .boolean = false }});
    // Godot 3 capitalizes the Variant-to-String conversion of a boolean.
    try expectFormat(true, "True", literal("%s"), &.{.{ .boolean = true }});
    try expectFormat(true, "False", literal("%s"), &.{.{ .boolean = false }});
    try expectFormat(false, "1.5", literal("%s"), &.{.{ .float = 1.5 }});
    try expectFormat(true, "0.125", literal("%s"), &.{.{ .float = 0.125 }});
    try expectUnproven(false, literal("%s"), &.{.{ .float = 0.1 }});
    try expectUnproven(true, literal("%s"), &.{.{ .float = 0.1 }});
    try expectFormat(false, "-0", literal("%s"), &.{.{ .float = -0.0 }});
    try expectFormat(true, "-0", literal("%s"), &.{.{ .float = -0.0 }});
    // A negative number keeps its sign in every base.
    try expectFormat(false, "-7", literal("%x"), &.{.{ .integer = -7 }});
    try expectFormat(false, "-10", literal("%o"), &.{.{ .integer = -8 }});
    try expectFormat(false, "-9223372036854775808", literal("%d"), &.{.{ .integer = std.math.minInt(i64) }});
}

test "format expressions apply width, flags and precision like the engine" {
    const literal = std.unicode.utf8ToUtf16LeStringLiteral;
    try expectFormat(false, "   42", literal("%5d"), &.{.{ .integer = 42 }});
    try expectFormat(false, "42   ", literal("%-5d"), &.{.{ .integer = 42 }});
    try expectFormat(false, "00042", literal("%05d"), &.{.{ .integer = 42 }});
    try expectFormat(false, "  +42", literal("%+5d"), &.{.{ .integer = 42 }});
    try expectFormat(false, "+0042", literal("%+05d"), &.{.{ .integer = 42 }});
    try expectFormat(false, "+42  ", literal("%-+5d"), &.{.{ .integer = 42 }});
    try expectFormat(false, "  -42", literal("%5d"), &.{.{ .integer = -42 }});
    try expectFormat(false, "-0042", literal("%05d"), &.{.{ .integer = -42 }});
    // `-` makes the `0` flag a no-op, as in the engine.
    try expectFormat(false, "42   ", literal("%-05d"), &.{.{ .integer = 42 }});
    // Precision only affects floating-point directives.
    try expectFormat(false, "1", literal("%.3d"), &.{.{ .integer = 1 }});
    try expectFormat(false, "   ab", literal("%5s"), &.{.{ .string = literal("ab") }});
    try expectFormat(false, "ab   ", literal("%-5s"), &.{.{ .string = literal("ab") }});
    try expectFormat(false, "    A", literal("%5c"), &.{.{ .integer = 65 }});
    try expectFormat(false, "A    ", literal("%-5c"), &.{.{ .string = literal("A") }});
    // `%` ignores any width that precedes it.
    try expectFormat(false, "%", literal("%5%"), &.{});
}

test "format string and character widths count Unicode code points in Godot 4" {
    const literal = std.unicode.utf8ToUtf16LeStringLiteral;
    try expectFormat(false, " \u{1f600}", literal("%2s"), &.{.{ .string = literal("\u{1f600}") }});
    try expectFormat(false, "\u{1f600} ", literal("%-2s"), &.{.{ .string = literal("\u{1f600}") }});
    try expectFormat(false, "  A\u{1f600}", literal("%4s"), &.{.{ .string = literal("A\u{1f600}") }});
    try expectFormat(false, " \u{1f600}", literal("%2c"), &.{.{ .integer = 0x1f600 }});
    try expectFormat(false, "\u{1f600} ", literal("%-2c"), &.{.{ .string = literal("\u{1f600}") }});
    try expectFormat(false, "e\u{301}", literal("%2s"), &.{.{ .string = literal("e\u{301}") }});
    try expectFormat(true, " \u{e9}", literal("%2s"), &.{.{ .string = literal("\u{e9}") }});
    try expectFormat(true, "\u{1f600}", literal("%s"), &.{.{ .string = literal("\u{1f600}") }});
    try expectFormat(true, "\u{1f600}", literal("%1s"), &.{.{ .string = literal("\u{1f600}") }});
    try expectUnproven(true, literal("%2s"), &.{.{ .string = literal("\u{1f600}") }});
    try expectUnproven(true, literal("%-2s"), &.{.{ .string = literal("\u{1f600}") }});
    try expectUnproven(true, literal("%2c"), &.{.{ .string = literal("\u{1f600}") }});
}

test "format expressions print exactly representable floats" {
    const literal = std.unicode.utf8ToUtf16LeStringLiteral;
    try expectFormat(false, "1.500000", literal("%f"), &.{.{ .float = 1.5 }});
    try expectFormat(false, "1.000000", literal("%f"), &.{.{ .integer = 1 }});
    try expectFormat(false, "2.000000", literal("%f"), &.{.{ .integer = 2 }});
    try expectFormat(false, "0.125", literal("%.3f"), &.{.{ .float = 0.125 }});
    try expectFormat(false, "01.50", literal("%05.2f"), &.{.{ .float = 1.5 }});
    try expectFormat(false, "  1.50", literal("%6.2f"), &.{.{ .float = 1.5 }});
    try expectFormat(false, "1.50  ", literal("%-6.2f"), &.{.{ .float = 1.5 }});
    try expectFormat(false, "-1.50", literal("%.2f"), &.{.{ .float = -1.5 }});
    try expectFormat(false, "0.00", literal("%.2f"), &.{.{ .float = 0.0 }});
    try expectFormat(false, "  1.5", literal("%5.1f"), &.{.{ .float = 1.5 }});
    // 0.125 needs three fraction digits, so a two-digit precision would
    // round and the tie behavior belongs to the platform C library.
    try expectUnproven(false, literal("%.2f"), &.{.{ .float = 0.125 }});
    // 0.1 is not exactly representable at six decimals.
    try expectUnproven(false, literal("%f"), &.{.{ .float = 0.1 }});
    // Godot 3 caps `String::num` at 16 decimals but still pads the result
    // back out to the requested precision; Godot 4 caps at 32.
    try expectFormat(true, "0.125" ++ "00000000000000000", literal("%.20f"), &.{.{ .float = 0.125 }});
    // Godot 4 caps `String::num` at 32 decimals, so the last eight zeros come
    // from `pad_decimals`.
    try expectFormat(false, "0.125" ++ "0000000000000000000000000000000000000", literal("%.40f"), &.{.{ .float = 0.125 }});
    // 1.3 has more fraction digits than either cap prints, so the engine
    // rounds and the tie behavior stays unproven.
    try expectUnproven(true, literal("%.16f"), &.{.{ .float = 1.3 }});
    try expectUnproven(false, literal("%.19f"), &.{.{ .float = 1.3 }});
}

test "format expressions model %c and the unsigned flag per generation" {
    const literal = std.unicode.utf8ToUtf16LeStringLiteral;
    try expectFormat(false, "A", literal("%c"), &.{.{ .integer = 65 }});
    try expectFormat(true, "A", literal("%c"), &.{.{ .integer = 65 }});
    // The engine truncates numeric Variants before validating the character
    // value; the resulting value still follows each generation's range.
    try expectFormat(false, "A", literal("%c"), &.{.{ .float = 65.9 }});
    try expectFormat(true, "A", literal("%c"), &.{.{ .float = 65.9 }});
    try expectFormat(false, "\u{00ff}", literal("%c"), &.{.{ .float = 255.9 }});
    try expectFormat(false, "\u{00}", literal("%c"), &.{.{ .float = -0.5 }});
    try expectUnproven(true, literal("%c"), &.{.{ .float = 256 }});
    try expectUnproven(false, literal("%c"), &.{.{ .float = 0xd800 }});
    try expectUnproven(false, literal("%c"), &.{.{ .float = std.math.nan(f64) }});
    try expectFormat(false, "x", literal("%c"), &.{.{ .string = literal("x") }});
    // Godot 3 only accepts an unsigned byte; Godot 4 accepts any Unicode
    // scalar value.
    try expectUnproven(true, literal("%c"), &.{.{ .integer = 0x100 }});
    try expectFormat(false, "\u{100}", literal("%c"), &.{.{ .integer = 0x100 }});
    try expectFormat(false, "\u{1F600}", literal("%c"), &.{.{ .integer = 0x1F600 }});
    try expectUnproven(false, literal("%c"), &.{.{ .integer = 0xd800 }});
    try expectUnproven(false, literal("%c"), &.{.{ .string = literal("xy") }});
    // `%u` is a Godot 4 flag; Godot 3 rejects the character.
    try expectUnproven(true, literal("%ud"), &.{.{ .integer = -1 }});
    try expectFormat(false, "18446744073709551615", literal("%ud"), &.{.{ .integer = -1 }});
    // -1 still fits in 32 bits, so unsigned hex trims it to eight digits.
    try expectFormat(false, "ffffffff", literal("%ux"), &.{.{ .integer = -1 }});
    // A negative value that fits in 32 bits is trimmed in unsigned hex.
    try expectFormat(false, "fffffffe", literal("%ux"), &.{.{ .integer = -2 }});
    // Below INT32_MIN there is nothing to trim.
    try expectFormat(false, "ffffffff7fffffff", literal("%ux"), &.{.{ .integer = -0x80000001 }});
    try expectFormat(false, "+1", literal("%+ud"), &.{.{ .integer = 1 }});
}

test "format expressions keep unsupported directives and arity mismatches unproven" {
    const literal = std.unicode.utf8ToUtf16LeStringLiteral;
    // `%v` needs vector arguments, `*` takes a dynamic width, `%i` is
    // rejected by the engine, and a second decimal point is an error.
    for ([_][]const u16{ literal("%v"), literal("%*d"), literal("%i"), literal("%.2.3f") }) |base| {
        try expectUnproven(false, base, &.{.{ .integer = 1 }});
    }
    // A string is not a number for the integer directives.
    try expectUnproven(false, literal("%d"), &.{.{ .string = literal("1") }});
    // A float argument is truncated by the engine; that stays unproven.
    try expectUnproven(false, literal("%d"), &.{.{ .float = 1.5 }});
    // Placeholder/argument count mismatches are runtime errors.
    try expectUnproven(false, literal("%s"), &.{});
    try expectUnproven(false, literal("plain"), &.{.{ .string = literal("x") }});
    try expectUnproven(false, literal("%s %s"), &.{.{ .string = literal("x") }});
    // A trailing percent is an incomplete format.
    try expectUnproven(false, literal("%"), &.{});
    const wide = try format(std.testing.allocator, literal("%99999d"), &.{.{ .integer = 1 }}, false);
    defer std.testing.allocator.free(wide.?);
    try std.testing.expectEqual(@as(usize, 99999), wide.?.len);
    try std.testing.expectEqual(@as(u16, ' '), wide.?[0]);
    try std.testing.expectEqual(@as(u16, '1'), wide.?[wide.?.len - 1]);
}
