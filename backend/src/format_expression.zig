const std = @import("std");

/// One provable argument of a `%` format expression. A `string` is owned by
/// the caller; an `integer` is a plain value.
pub const Argument = union(enum) { string: []const u16, integer: i64 };

/// Substitutes the supported directives of Godot's `String::sprintf` into an
/// already folded base string.
///
/// Only the directives whose output is exactly reproducible are modeled:
/// `%%` (a literal percent), `%s` (a string argument, or an integer printed in
/// decimal) and `%d`/`%o`/`%x`/`%X` (an integer printed in decimal, octal or
/// hexadecimal). A flag, a width, a precision and the remaining directives
/// (`%f`, `%v`, `%c`, and the `%i`/`%u` spellings Godot rejects) stay
/// unproven, because their padding and conversion rules are easy to get
/// wrong. Godot prints a negative number as a sign followed by the magnitude
/// in the requested base, so `%x` of -7 is `-7` rather than a two's
/// complement, and `%X` only uppercases the digits.
///
/// Every argument must be consumed by exactly one placeholder: Godot reports
/// "not enough arguments" or "not all arguments converted" otherwise, and
/// both are errors rather than values. Returns an owned string, or null when
/// the expression is not provable.
pub fn format(allocator: std.mem.Allocator, base: []const u16, arguments: []const Argument) std.mem.Allocator.Error!?[]const u16 {
    var output: std.ArrayList(u16) = .empty;
    // `toOwnedSlice` empties the list, so the deferred deinit is a no-op on
    // success and still releases the buffer on every `null` return.
    defer output.deinit(allocator);
    var used: usize = 0;
    var index: usize = 0;
    while (index < base.len) {
        if (base[index] != '%') {
            try output.append(allocator, base[index]);
            index += 1;
            continue;
        }
        if (index + 1 >= base.len) return null;
        const directive = base[index + 1];
        if (directive == '%') {
            try output.append(allocator, '%');
            index += 2;
            continue;
        }
        if (used >= arguments.len) return null;
        const argument = arguments[used];
        var buffer: [66]u16 = undefined;
        switch (directive) {
            's' => switch (argument) {
                .string => |value| try output.appendSlice(allocator, value),
                .integer => |value| try output.appendSlice(allocator, integerText(&buffer, value, 10, false)),
            },
            'd', 'o', 'x', 'X' => {
                const value = switch (argument) {
                    .integer => |number| number,
                    .string => return null,
                };
                const radix: u8 = switch (directive) {
                    'd' => 10,
                    'o' => 8,
                    else => 16,
                };
                try output.appendSlice(allocator, integerText(&buffer, value, radix, directive == 'X'));
            },
            else => return null,
        }
        used += 1;
        index += 2;
    }
    if (used != arguments.len) return null;
    return try output.toOwnedSlice(allocator);
}

/// Godot's `String::num_int64(ABS(value), base)` with the sign prepended: the
/// magnitude is printed in `radix`, and a negative value keeps a leading `-`
/// in every base.
fn integerText(buffer: *[66]u16, value: i64, radix: u8, uppercase: bool) []const u16 {
    // `-value` overflows for the smallest i64, so the magnitude is computed
    // in unsigned arithmetic.
    var magnitude: u64 = if (value < 0) @as(u64, @bitCast(-(value + 1))) + 1 else @intCast(value);
    var digits: [64]u16 = undefined;
    var count: usize = 0;
    while (magnitude != 0) : (magnitude /= radix) {
        const digit: u16 = @intCast(magnitude % radix);
        digits[count] = if (digit < 10) '0' + digit else (if (uppercase) @as(u16, 'A') else @as(u16, 'a')) + digit - 10;
        count += 1;
    }
    var length: usize = 0;
    if (value < 0) {
        buffer[length] = '-';
        length += 1;
    }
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

fn expectFormat(expected: []const u8, base: []const u16, arguments: []const Argument) !void {
    const allocator = std.testing.allocator;
    const result = (try format(allocator, base, arguments)) orelse return error.TestUnexpectedResult;
    defer allocator.free(result);
    const expected16 = try std.unicode.utf8ToUtf16LeAlloc(allocator, expected);
    defer allocator.free(expected16);
    try std.testing.expectEqualSlices(u16, expected16, result);
}

fn expectUnproven(base: []const u16, arguments: []const Argument) !void {
    const allocator = std.testing.allocator;
    const result = try format(allocator, base, arguments);
    if (result) |value| allocator.free(value);
    try std.testing.expect(result == null);
}

test "format expressions substitute the exactly reproducible directives" {
    const literal = std.unicode.utf8ToUtf16LeStringLiteral;
    try expectFormat("Panel/Marker", literal("Panel/%s"), &.{.{ .string = literal("Marker") }});
    try expectFormat("100%", literal("100%%"), &.{});
    try expectFormat("%s", literal("%%s"), &.{});
    try expectFormat("a/b", literal("%s/%s"), &.{ .{ .string = literal("a") }, .{ .string = literal("b") } });
    try expectFormat("value 255", literal("value %d"), &.{.{ .integer = 255 }});
    try expectFormat("377", literal("%o"), &.{.{ .integer = 255 }});
    try expectFormat("ff", literal("%x"), &.{.{ .integer = 255 }});
    try expectFormat("FF", literal("%X"), &.{.{ .integer = 255 }});
    // `%s` prints an integer in decimal, like Variant-to-String conversion.
    try expectFormat("1", literal("%s"), &.{.{ .integer = 1 }});
    // A negative number keeps its sign in every base.
    try expectFormat("-7", literal("%x"), &.{.{ .integer = -7 }});
    try expectFormat("-10", literal("%o"), &.{.{ .integer = -8 }});
    try expectFormat("-9223372036854775808", literal("%d"), &.{.{ .integer = std.math.minInt(i64) }});
}

test "format expressions keep unsupported directives and arity mismatches unproven" {
    const literal = std.unicode.utf8ToUtf16LeStringLiteral;
    // Godot rejects `%i` and `%u`; `%f`, `%v` and `%c` need value kinds this
    // fold does not model, and flags, width or precision change the output.
    for ([_][]const u16{ literal("%i"), literal("%u"), literal("%f"), literal("%v"), literal("%c"), literal("%05d"), literal("%.3d"), literal("%+d"), literal("% d"), literal("%-5s") }) |base| {
        try expectUnproven(base, &.{.{ .integer = 1 }});
    }
    // A string is not a number for the integer directives.
    try expectUnproven(literal("%d"), &.{.{ .string = literal("1") }});
    // Placeholder/argument count mismatches are runtime errors.
    try expectUnproven(literal("%s"), &.{});
    try expectUnproven(literal("plain"), &.{.{ .string = literal("x") }});
    try expectUnproven(literal("%s %s"), &.{.{ .string = literal("x") }});
    // A trailing percent is an incomplete format.
    try expectUnproven(literal("%"), &.{});
}
