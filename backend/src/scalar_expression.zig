const std = @import("std");
const lexer = @import("lexer.zig");

pub const Context = struct {
    source: []const u16,
    tokens: []const lexer.Token,

    fn is(self: Context, index: usize, expected: []const u8) bool {
        if (index >= self.tokens.len) return false;
        const token = self.tokens[index];
        if (token.start > token.end or token.end > self.source.len) return false;
        const text = self.source[token.start..token.end];
        if (text.len != expected.len) return false;
        for (text, expected) |unit, byte| if (unit != byte) return false;
        return true;
    }
};

fn numeric(name: []const u8) bool {
    return std.mem.eql(u8, name, "int") or std.mem.eql(u8, name, "float");
}

fn packedArray(name: []const u8, godot3: bool) bool {
    const names3 = [_][]const u8{
        "PoolByteArray",    "PoolIntArray",     "PoolRealArray",  "PoolStringArray",
        "PoolVector2Array", "PoolVector3Array", "PoolColorArray",
    };
    const names4 = [_][]const u8{
        "PackedByteArray",    "PackedInt32Array",   "PackedInt64Array",   "PackedFloat32Array",
        "PackedFloat64Array", "PackedStringArray",  "PackedVector2Array", "PackedVector3Array",
        "PackedColorArray",   "PackedVector4Array",
    };
    if (godot3) {
        for (names3) |candidate| if (std.mem.eql(u8, name, candidate)) return true;
    } else {
        for (names4) |candidate| if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

const Profile = enum {
    both,
    godot3,
    godot4,

    fn accepts(self: Profile, godot3: bool) bool {
        return self == .both or self == (if (godot3) Profile.godot3 else Profile.godot4);
    }
};

const TypeRule = struct {
    name: []const u8,
    profile: Profile = .both,
    add_sub: bool = false,
    product: bool = false,
    quotient: bool = false,
    modulo: bool = false,
    positive: ?Profile = null,
    negative: bool = false,
    ordered: bool = false,
};
const type_rules = [_]TypeRule{
    .{ .name = "Vector2", .add_sub = true, .product = true, .quotient = true, .positive = .both, .negative = true, .ordered = true },
    .{ .name = "Vector3", .add_sub = true, .product = true, .quotient = true, .positive = .both, .negative = true, .ordered = true },
    .{ .name = "Vector4", .profile = .godot4, .add_sub = true, .product = true, .quotient = true, .positive = .both, .negative = true, .ordered = true },
    .{ .name = "Vector2i", .profile = .godot4, .add_sub = true, .product = true, .quotient = true, .modulo = true, .positive = .both, .negative = true, .ordered = true },
    .{ .name = "Vector3i", .profile = .godot4, .add_sub = true, .product = true, .quotient = true, .modulo = true, .positive = .both, .negative = true, .ordered = true },
    .{ .name = "Vector4i", .profile = .godot4, .add_sub = true, .product = true, .quotient = true, .modulo = true, .positive = .both, .negative = true, .ordered = true },
    .{ .name = "Quat", .profile = .godot3, .add_sub = true, .product = true, .positive = .both, .negative = true },
    .{ .name = "Quaternion", .profile = .godot4, .add_sub = true, .product = true, .positive = .both, .negative = true },
    .{ .name = "Color", .add_sub = true, .product = true, .quotient = true, .positive = .godot4, .negative = true },
    .{ .name = "Plane", .positive = .both, .negative = true },
    .{ .name = "Transform2D", .product = true },
    .{ .name = "Transform", .profile = .godot3, .product = true },
    .{ .name = "Transform3D", .profile = .godot4, .product = true },
    .{ .name = "Basis", .product = true },
    .{ .name = "Projection", .profile = .godot4, .product = true },
    .{ .name = "RID", .ordered = true },
};

const ScaleRule = struct {
    name: []const u8,
    profile: Profile = .both,
    scalar: ?[]const u8 = null,
    reversed: ?Profile = null,
    floating: ?[]const u8 = null,
};
const scale_rules = [_]ScaleRule{
    .{ .name = "Vector2", .reversed = .both },
    .{ .name = "Vector3", .reversed = .both },
    .{ .name = "Vector4", .profile = .godot4, .reversed = .both },
    .{ .name = "Vector2i", .profile = .godot4, .reversed = .both, .floating = "Vector2" },
    .{ .name = "Vector3i", .profile = .godot4, .reversed = .both, .floating = "Vector3" },
    .{ .name = "Vector4i", .profile = .godot4, .reversed = .both, .floating = "Vector4" },
    .{ .name = "Quat", .profile = .godot3, .scalar = "float" },
    .{ .name = "Quaternion", .profile = .godot4, .reversed = .godot4 },
    .{ .name = "Color", .reversed = .godot4 },
    .{ .name = "Transform2D", .profile = .godot4 },
    .{ .name = "Transform3D", .profile = .godot4 },
    .{ .name = "Basis", .profile = .godot4 },
};

const ProductRule = struct { left: []const u8, right: []const u8, profile: Profile = .both, reversed: ?Profile = null };
const product_rules = [_]ProductRule{
    .{ .left = "Transform2D", .right = "Vector2", .reversed = .godot4 },
    .{ .left = "Transform2D", .right = "Rect2", .profile = .godot4, .reversed = .godot4 },
    .{ .left = "Transform2D", .right = "PackedVector2Array", .profile = .godot4, .reversed = .godot4 },
    .{ .left = "Transform", .right = "Vector3", .profile = .godot3 },
    .{ .left = "Transform3D", .right = "Vector3", .profile = .godot4, .reversed = .godot4 },
    .{ .left = "Transform3D", .right = "AABB", .profile = .godot4, .reversed = .godot4 },
    .{ .left = "Transform3D", .right = "Plane", .profile = .godot4, .reversed = .godot4 },
    .{ .left = "Transform3D", .right = "PackedVector3Array", .profile = .godot4, .reversed = .godot4 },
    .{ .left = "Basis", .right = "Vector3", .reversed = .godot4 },
    .{ .left = "Quat", .right = "Vector3", .profile = .godot3 },
    .{ .left = "Quaternion", .right = "Vector3", .profile = .godot4, .reversed = .godot4 },
    .{ .left = "Projection", .right = "Vector4", .profile = .godot4, .reversed = .godot4 },
};

fn typeRule(name: []const u8) ?TypeRule {
    for (type_rules) |rule| if (std.mem.eql(u8, name, rule.name)) return rule;
    return null;
}

fn available(name: []const u8, godot3: bool) bool {
    const rule = typeRule(name) orelse return true;
    return rule.profile.accepts(godot3);
}

fn scaled(context: Context, operation: Binary) ?[]const u8 {
    const reversed = numeric(operation.left);
    const name = if (reversed) operation.right else operation.left;
    const scalar = if (reversed) operation.left else operation.right;
    if (!numeric(scalar)) return null;
    if (!context.is(operation.index, "*") and (!context.is(operation.index, "/") or reversed)) return null;
    for (scale_rules) |rule| {
        if (!std.mem.eql(u8, name, rule.name) or !rule.profile.accepts(operation.godot3)) continue;
        if (reversed and !(rule.reversed orelse return null).accepts(operation.godot3)) return null;
        if (rule.scalar) |required| if (!std.mem.eql(u8, scalar, required)) return null;
        return if (std.mem.eql(u8, scalar, "float")) rule.floating orelse name else name;
    }
    return null;
}

fn product(operation: Binary) ?[]const u8 {
    for (product_rules) |rule| {
        if (!rule.profile.accepts(operation.godot3)) continue;
        if (std.mem.eql(u8, operation.left, rule.left) and std.mem.eql(u8, operation.right, rule.right)) return rule.right;
        const reversed = rule.reversed orelse continue;
        if (!reversed.accepts(operation.godot3)) continue;
        if (std.mem.eql(u8, operation.left, rule.right) and std.mem.eql(u8, operation.right, rule.left)) return rule.right;
    }
    return null;
}

fn compound(context: Context, operation: Binary) ?[]const u8 {
    if (scaled(context, operation)) |name| return name;
    if (context.is(operation.index, "*")) if (product(operation)) |name| return name;
    const rule = typeRule(operation.left) orelse return null;
    const same = std.mem.eql(u8, operation.left, operation.right);
    if (same and context.is(operation.index, "+") and rule.add_sub) return operation.left;
    if (same and context.is(operation.index, "-") and rule.add_sub) return operation.left;
    if (same and context.is(operation.index, "*") and rule.product) return operation.left;
    if (same and context.is(operation.index, "/") and rule.quotient) return operation.left;
    if (context.is(operation.index, "%") and rule.modulo and (same or std.mem.eql(u8, operation.right, "int"))) return operation.left;
    return null;
}

pub const Unary = struct { index: usize, operand: []const u8, godot3: bool };

pub fn unary(context: Context, operation: Unary) ?[]const u8 {
    if (!available(operation.operand, operation.godot3)) return null;
    if (context.is(operation.index, "not") or context.is(operation.index, "!")) return "bool";
    if (context.is(operation.index, "~") and std.mem.eql(u8, operation.operand, "int")) return "int";
    const negative = context.is(operation.index, "-");
    const positive = context.is(operation.index, "+");
    if (!negative and !positive) return null;
    if (numeric(operation.operand)) return operation.operand;
    const rule = typeRule(operation.operand) orelse return null;
    if (negative and rule.negative) return operation.operand;
    if (positive and (rule.positive orelse return null).accepts(operation.godot3)) return operation.operand;
    return null;
}

pub const Binary = struct { index: usize, left: []const u8, right: []const u8, godot3: bool };
const Kind = enum { logical, xor, membership, equality, comparison, arithmetic, integer, power, addition, modulo };
const Rule = struct { text: []const u8, kind: Kind };
const rules = [_]Rule{
    .{ .text = "or", .kind = .logical },    .{ .text = "||", .kind = .logical },
    .{ .text = "and", .kind = .logical },   .{ .text = "&&", .kind = .logical },
    .{ .text = "xor", .kind = .xor },
    .{ .text = "==", .kind = .equality },   .{ .text = "!=", .kind = .equality },
    .{ .text = "<", .kind = .comparison },  .{ .text = "<=", .kind = .comparison },
    .{ .text = ">", .kind = .comparison },  .{ .text = ">=", .kind = .comparison },
    .{ .text = "+", .kind = .addition },    .{ .text = "-", .kind = .arithmetic },
    .{ .text = "*", .kind = .arithmetic },  .{ .text = "/", .kind = .arithmetic },
    .{ .text = "**", .kind = .power },      .{ .text = "%", .kind = .modulo },
    .{ .text = "&", .kind = .integer },     .{ .text = "|", .kind = .integer },
    .{ .text = "^", .kind = .integer },     .{ .text = "<<", .kind = .integer },
    .{ .text = ">>", .kind = .integer },    .{ .text = "is", .kind = .logical },
    .{ .text = "in", .kind = .membership },
};

pub fn isEquality(context: Context, index: usize) bool {
    return context.is(index, "==") or context.is(index, "!=");
}

pub fn isMembership(context: Context, index: usize) bool {
    return context.is(index, "in");
}

fn equalityType(name: []const u8, godot3: bool) bool {
    if (typeRule(name) != null or numeric(name) or packedArray(name, godot3)) return true;
    for ([_][]const u8{ "Nil", "Object", "bool", "String", "NodePath", "Rect2", "AABB", "RID", "Array", "Dictionary" }) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    if (!godot3) {
        for ([_][]const u8{ "StringName", "Rect2i", "Callable", "Signal" }) |candidate| {
            if (std.mem.eql(u8, name, candidate)) return true;
        }
    }
    return false;
}

fn equality(operation: Binary) bool {
    const left = operation.left;
    const right = operation.right;
    if (!equalityType(left, operation.godot3) or !equalityType(right, operation.godot3)) return false;
    // Godot 4's typed string operators compare String with StringName. In
    // Godot 3 DEFAULT_OP_STR_NULL is registered for both String and NodePath
    // and accepts either as the right operand (NodePath derives from String).
    const strings = if (operation.godot3)
        stringLike(left) and stringLike(right)
    else
        isStringFamily(left, false) and isStringFamily(right, false);
    if (strings or (numeric(left) and numeric(right))) return true;
    if (std.mem.eql(u8, left, right)) return true;
    if (std.mem.eql(u8, left, "Nil") or std.mem.eql(u8, right, "Nil")) return true;
    return false;
}

const Comparison = enum { less, less_equal, greater, greater_equal };

fn comparisonOperator(context: Context, index: usize) ?Comparison {
    if (context.is(index, "<")) return .less;
    if (context.is(index, "<=")) return .less_equal;
    if (context.is(index, ">")) return .greater;
    if (context.is(index, ">=")) return .greater_equal;
    return null;
}

fn isStringFamily(name: []const u8, godot3: bool) bool {
    if (std.mem.eql(u8, name, "String")) return true;
    return !godot3 and std.mem.eql(u8, name, "StringName");
}

fn stringLike(name: []const u8) bool {
    return std.mem.eql(u8, name, "String") or std.mem.eql(u8, name, "NodePath");
}

fn comparison(context: Context, operation: Binary) bool {
    const operator = comparisonOperator(context, operation.index) orelse return false;
    const left = operation.left;
    const right = operation.right;
    if (numeric(left) and numeric(right)) return true;
    // Godot 3 dispatches ordered comparison on the left operand, and only
    // DEFAULT_OP_STR for String accepts a NodePath right operand.
    if (operation.godot3 and std.mem.eql(u8, left, "String") and stringLike(right)) {
        // Godot 3.6.2 registers > and >= for String < NodePath but crashes evaluating them.
        if (std.mem.eql(u8, right, "NodePath")) {
            return operator == .less or operator == .less_equal;
        }
        return true;
    }
    const same = std.mem.eql(u8, left, right);
    if (same and std.mem.eql(u8, left, "bool")) return operator == .less or operator == .greater;
    if (same and isStringFamily(left, operation.godot3)) return true;
    if (!same) return false;
    if (std.mem.eql(u8, left, "Array")) {
        return !operation.godot3 or operator == .less or operator == .greater;
    }
    if (packedArray(left, operation.godot3)) return operation.godot3 and (operator == .less or operator == .greater);
    if (std.mem.eql(u8, left, "Object")) return operation.godot3;
    const rule = typeRule(left) orelse return false;
    return rule.ordered;
}

fn stringAddition(operation: Binary) bool {
    const left = operation.left;
    const right = operation.right;
    if (operation.godot3) {
        return std.mem.eql(u8, left, "String") and
            (std.mem.eql(u8, right, "String") or std.mem.eql(u8, right, "NodePath"));
    }
    return isStringFamily(left, false) and isStringFamily(right, false);
}

fn stringModulo(operation: Binary) bool {
    return isStringFamily(operation.left, operation.godot3);
}

fn stringContains(operation: Binary) bool {
    // Godot 4 registers String/StringName in String/StringName through
    // register_string_op. Godot 3's Variant::in only accepts String in String.
    if (operation.godot3) {
        return std.mem.eql(u8, operation.left, "String") and std.mem.eql(u8, operation.right, "String");
    }
    return isStringFamily(operation.left, false) and isStringFamily(operation.right, false);
}

fn packedArrayContains(operation: Binary) bool {
    const left = operation.left;
    const right = operation.right;
    if (operation.godot3) {
        if (std.mem.eql(u8, right, "PoolByteArray") or std.mem.eql(u8, right, "PoolIntArray") or std.mem.eql(u8, right, "PoolRealArray")) return numeric(left);
        if (std.mem.eql(u8, right, "PoolStringArray")) return std.mem.eql(u8, left, "String");
        if (std.mem.eql(u8, right, "PoolVector2Array")) return std.mem.eql(u8, left, "Vector2");
        if (std.mem.eql(u8, right, "PoolVector3Array")) return std.mem.eql(u8, left, "Vector3");
        if (std.mem.eql(u8, right, "PoolColorArray")) return std.mem.eql(u8, left, "Color");
        return false;
    }
    if (std.mem.eql(u8, right, "PackedByteArray") or std.mem.eql(u8, right, "PackedInt32Array") or std.mem.eql(u8, right, "PackedInt64Array") or std.mem.eql(u8, right, "PackedFloat32Array") or std.mem.eql(u8, right, "PackedFloat64Array")) return numeric(left);
    if (std.mem.eql(u8, right, "PackedStringArray")) return isStringFamily(left, false);
    if (std.mem.eql(u8, right, "PackedVector2Array")) return std.mem.eql(u8, left, "Vector2");
    if (std.mem.eql(u8, right, "PackedVector3Array")) return std.mem.eql(u8, left, "Vector3");
    if (std.mem.eql(u8, right, "PackedColorArray")) return std.mem.eql(u8, left, "Color");
    if (std.mem.eql(u8, right, "PackedVector4Array")) return std.mem.eql(u8, left, "Vector4");
    return false;
}

fn objectLike(name: []const u8, godot3: bool) bool {
    // Engine class names (Node, Resource, ...) are Objects; the remaining
    // names are Variant builtin types. Script classes never reach the scalar
    // rules because the caller only passes native types.
    return std.mem.eql(u8, name, "Object") or !equalityType(name, godot3);
}

fn contains(operation: Binary) bool {
    const right = operation.right;
    // Both generations register every Variant type against Dictionary and
    // Array, so those containers accept any key or element type.
    if (std.mem.eql(u8, right, "Dictionary") or std.mem.eql(u8, right, "Array")) return true;
    if (objectLike(right, operation.godot3)) {
        // Godot 3 calls Object::getvar/get with any index type; Godot 4 only
        // registers ObjectHasProperty for String and StringName.
        return operation.godot3 or isStringFamily(operation.left, false);
    }
    if (stringContains(operation)) return true;
    return packedArrayContains(operation);
}

fn xorOperand(name: []const u8, godot3: bool) bool {
    if (godot3) return true;
    return std.mem.eql(u8, name, "bool") or std.mem.eql(u8, name, "int") or
        std.mem.eql(u8, name, "float") or objectLike(name, false);
}

fn result(context: Context, kind: Kind, operation: Binary) ?[]const u8 {
    const same = std.mem.eql(u8, operation.left, operation.right);
    const numbers = numeric(operation.left) and numeric(operation.right);
    const integers = same and std.mem.eql(u8, operation.left, "int");
    switch (kind) {
        .logical => return "bool",
        .xor => {
            if (operation.godot3) return "bool";
            if (std.mem.eql(u8, operation.left, "Nil") and std.mem.eql(u8, operation.right, "Nil")) return null;
            if (std.mem.eql(u8, operation.left, "Nil") or xorOperand(operation.left, false)) {
                if (std.mem.eql(u8, operation.right, "Nil") or xorOperand(operation.right, false)) return "bool";
            }
            return null;
        },
        .membership => return if (contains(operation)) "bool" else null,
        .equality => return if (equality(operation)) "bool" else null,
        .comparison => return if (comparison(context, operation)) "bool" else null,
        .integer => return if (integers) "int" else null,
        .modulo => return if (integers) "int" else if (stringModulo(operation)) "String" else compound(context, operation),
        .power => return if (!operation.godot3 and numbers) (if (integers) "int" else "float") else null,
        .addition => {
            if (stringAddition(operation)) return "String";
            if (same and std.mem.eql(u8, operation.left, "Array")) return "Array";
            if (same and packedArray(operation.left, operation.godot3)) return operation.left;
            if (numbers) return if (integers) "int" else "float";
            return compound(context, operation);
        },
        .arithmetic => if (numbers) return if (integers) "int" else "float" else return compound(context, operation),
    }
}

pub fn binary(context: Context, operation: Binary) ?[]const u8 {
    if (!available(operation.left, operation.godot3) or !available(operation.right, operation.godot3)) return null;
    for (rules) |rule| if (context.is(operation.index, rule.text)) return result(context, rule.kind, operation);
    return null;
}

test "scalar result rules distinguish integer division mixed arithmetic and Godot 4 power" {
    const cases = .{
        .{ "/", "int", "int", false, "int" },                                              .{ "/", "int", "float", false, "float" },
        .{ "**", "int", "int", false, "int" },                                             .{ "**", "int", "int", true, null },
        .{ "+", "PoolVector2Array", "PoolVector2Array", true, "PoolVector2Array" },        .{ "+", "PoolVector2Array", "PoolVector2Array", false, null },
        .{ "+", "PackedVector2Array", "PackedVector2Array", false, "PackedVector2Array" }, .{ "+", "PackedVector2Array", "PackedVector2Array", true, null },
        .{ "+", "PackedFloat32Array", "PackedFloat32Array", false, "PackedFloat32Array" }, .{ "+", "PackedVector3Array", "PackedVector2Array", false, null },
        .{ "%", "float", "float", false, null },                                           .{ "+", "String", "String", true, "String" },
        .{ "+", "String", "int", false, null },                                            .{ "<<", "int", "int", false, "int" },
        .{ "<", "float", "int", false, "bool" },                                           .{ "<", "Node", "Node", false, null },
        .{ "+", "Vector2", "Vector2", false, "Vector2" },                                  .{ "*", "Vector3", "float", false, "Vector3" },
        .{ "*", "float", "Vector2", false, "Vector2" },                                    .{ "/", "Vector2", "int", false, "Vector2" },
        .{ "*", "Transform2D", "Vector2", false, "Vector2" },                              .{ "*", "Basis", "Vector3", true, "Vector3" },
        .{ "<", "Vector2", "Vector2", false, "bool" },                                     .{ "==", "Vector3", "Vector3", false, "bool" },
        .{ "+", "Vector2", "Vector3", false, null },                                       .{ "/", "float", "Vector2", false, null },
        .{ "is", "Node", "Node", false, "bool" },
    };
    inline for (cases) |case| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral(case[0]);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        const actual = binary(.{ .source = source, .tokens = tokens }, .{ .index = 0, .left = case[1], .right = case[2], .godot3 = case[3] });
        const expected_result: ?[]const u8 = case[4];
        if (expected_result) |expected| {
            try std.testing.expectEqualStrings(expected, actual orelse return error.TestUnexpectedResult);
        } else {
            try std.testing.expect(actual == null);
        }
    }
}

test "logical xor follows each generation's registered Variant signatures" {
    const Case = struct { left: []const u8, right: []const u8, godot3: bool, expected: ?[]const u8 };
    const cases = [_]Case{
        .{ .left = "String", .right = "Dictionary", .godot3 = true, .expected = "bool" },
        .{ .left = "NodePath", .right = "Vector3", .godot3 = true, .expected = "bool" },
        .{ .left = "Nil", .right = "Object", .godot3 = true, .expected = "bool" },
        .{ .left = "Nil", .right = "Object", .godot3 = false, .expected = "bool" },
        .{ .left = "Nil", .right = "Nil", .godot3 = false, .expected = null },
        .{ .left = "bool", .right = "float", .godot3 = false, .expected = "bool" },
        .{ .left = "int", .right = "Object", .godot3 = false, .expected = "bool" },
        .{ .left = "Node", .right = "Resource", .godot3 = false, .expected = "bool" },
        .{ .left = "String", .right = "String", .godot3 = false, .expected = null },
        .{ .left = "NodePath", .right = "Vector3", .godot3 = false, .expected = null },
    };
    const source = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, "xor");
    defer std.testing.allocator.free(source);
    const tokens = try lexer.lex(std.testing.allocator, source);
    defer std.testing.allocator.free(tokens);
    for (cases) |case| {
        const actual = binary(.{ .source = source, .tokens = tokens }, .{ .index = 0, .left = case.left, .right = case.right, .godot3 = case.godot3 });
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, actual orelse return error.TestUnexpectedResult);
        } else {
            try std.testing.expect(actual == null);
        }
    }

    const bit_xor_source = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, "^");
    defer std.testing.allocator.free(bit_xor_source);
    const bit_xor_tokens = try lexer.lex(std.testing.allocator, bit_xor_source);
    defer std.testing.allocator.free(bit_xor_tokens);
    const bit_xor = binary(.{ .source = bit_xor_source, .tokens = bit_xor_tokens }, .{ .index = 0, .left = "int", .right = "int", .godot3 = false });
    try std.testing.expectEqualStrings("int", bit_xor orelse return error.TestUnexpectedResult);
}

test "compound operators use generation specific Variant signatures" {
    const Case = struct { operator: []const u8, left: []const u8, right: []const u8, godot3: bool, expected: ?[]const u8 };
    const cases = [_]Case{
        .{ .operator = "*", .left = "Quat", .right = "float", .godot3 = true, .expected = "Quat" },
        .{ .operator = "*", .left = "Quat", .right = "int", .godot3 = true, .expected = null },
        .{ .operator = "*", .left = "float", .right = "Quat", .godot3 = true, .expected = null },
        .{ .operator = "*", .left = "Quaternion", .right = "int", .godot3 = false, .expected = "Quaternion" },
        .{ .operator = "*", .left = "int", .right = "Quaternion", .godot3 = false, .expected = "Quaternion" },
        .{ .operator = "/", .left = "Quat", .right = "float", .godot3 = true, .expected = "Quat" },
        .{ .operator = "/", .left = "Quaternion", .right = "int", .godot3 = false, .expected = "Quaternion" },
        .{ .operator = "/", .left = "Quaternion", .right = "Quaternion", .godot3 = false, .expected = null },
        .{ .operator = "*", .left = "Quaternion", .right = "Vector3", .godot3 = true, .expected = null },
        .{ .operator = "*", .left = "Quat", .right = "Vector3", .godot3 = false, .expected = null },
        .{ .operator = "*", .left = "float", .right = "Color", .godot3 = true, .expected = null },
        .{ .operator = "*", .left = "float", .right = "Color", .godot3 = false, .expected = "Color" },
        .{ .operator = "/", .left = "Color", .right = "int", .godot3 = true, .expected = "Color" },
        .{ .operator = "*", .left = "Transform2D", .right = "float", .godot3 = true, .expected = null },
        .{ .operator = "*", .left = "Transform2D", .right = "float", .godot3 = false, .expected = "Transform2D" },
        .{ .operator = "*", .left = "float", .right = "Transform2D", .godot3 = false, .expected = null },
        .{ .operator = "*", .left = "Vector2", .right = "Transform2D", .godot3 = true, .expected = null },
        .{ .operator = "*", .left = "Vector2", .right = "Transform2D", .godot3 = false, .expected = "Vector2" },
        .{ .operator = "*", .left = "Basis", .right = "Vector3", .godot3 = true, .expected = "Vector3" },
        .{ .operator = "*", .left = "Vector3", .right = "Basis", .godot3 = true, .expected = null },
        .{ .operator = "*", .left = "Vector3", .right = "Basis", .godot3 = false, .expected = "Vector3" },
        .{ .operator = "*", .left = "Transform", .right = "Vector3", .godot3 = true, .expected = "Vector3" },
        .{ .operator = "*", .left = "Transform3D", .right = "Plane", .godot3 = false, .expected = "Plane" },
        .{ .operator = "*", .left = "PackedVector2Array", .right = "Transform2D", .godot3 = false, .expected = "PackedVector2Array" },
        .{ .operator = "*", .left = "Vector4", .right = "Projection", .godot3 = false, .expected = "Vector4" },
        .{ .operator = "*", .left = "Projection", .right = "float", .godot3 = false, .expected = null },
        .{ .operator = "+", .left = "Transform2D", .right = "Transform2D", .godot3 = false, .expected = null },
        .{ .operator = "/", .left = "Basis", .right = "Basis", .godot3 = false, .expected = null },
        .{ .operator = "*", .left = "Vector2i", .right = "float", .godot3 = false, .expected = "Vector2" },
        .{ .operator = "/", .left = "Vector3i", .right = "float", .godot3 = false, .expected = "Vector3" },
        .{ .operator = "*", .left = "float", .right = "Vector4i", .godot3 = false, .expected = "Vector4" },
        .{ .operator = "*", .left = "Vector2i", .right = "int", .godot3 = false, .expected = "Vector2i" },
        .{ .operator = "%", .left = "Vector3i", .right = "int", .godot3 = false, .expected = "Vector3i" },
        .{ .operator = "%", .left = "Vector4i", .right = "Vector4i", .godot3 = false, .expected = "Vector4i" },
        .{ .operator = "%", .left = "Vector2i", .right = "float", .godot3 = false, .expected = null },
        .{ .operator = "+", .left = "Vector2i", .right = "Vector2i", .godot3 = true, .expected = null },
        .{ .operator = "<", .left = "Vector4i", .right = "Vector4i", .godot3 = false, .expected = "bool" },
        .{ .operator = "<", .left = "Color", .right = "Color", .godot3 = false, .expected = null },
        .{ .operator = "^", .left = "int", .right = "int", .godot3 = true, .expected = "int" },
        .{ .operator = "^", .left = "int", .right = "float", .godot3 = false, .expected = null },
    };
    for (cases) |case| {
        const source = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, case.operator);
        defer std.testing.allocator.free(source);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        const actual = binary(.{ .source = source, .tokens = tokens }, .{ .index = 0, .left = case.left, .right = case.right, .godot3 = case.godot3 });
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, actual orelse return error.TestUnexpectedResult);
        } else {
            try std.testing.expect(actual == null);
        }
    }
}

test "comparison rules follow each generation's registered Variant operators" {
    const Case = struct { operator: []const u8, left: []const u8, right: []const u8, godot3: bool, expected: ?[]const u8 };
    const cases = [_]Case{
        .{ .operator = "<", .left = "bool", .right = "bool", .godot3 = true, .expected = "bool" },
        .{ .operator = ">", .left = "bool", .right = "bool", .godot3 = false, .expected = "bool" },
        .{ .operator = "<=", .left = "bool", .right = "bool", .godot3 = true, .expected = null },
        .{ .operator = ">=", .left = "bool", .right = "bool", .godot3 = false, .expected = null },
        .{ .operator = "<", .left = "String", .right = "NodePath", .godot3 = true, .expected = "bool" },
        .{ .operator = "<=", .left = "String", .right = "NodePath", .godot3 = true, .expected = "bool" },
        .{ .operator = ">", .left = "String", .right = "NodePath", .godot3 = true, .expected = null },
        .{ .operator = ">=", .left = "String", .right = "NodePath", .godot3 = true, .expected = null },
        .{ .operator = "<", .left = "NodePath", .right = "String", .godot3 = true, .expected = null },
        .{ .operator = ">", .left = "NodePath", .right = "String", .godot3 = true, .expected = null },
        .{ .operator = "<", .left = "NodePath", .right = "String", .godot3 = false, .expected = null },
        .{ .operator = "<", .left = "String", .right = "NodePath", .godot3 = false, .expected = null },
        .{ .operator = "<", .left = "StringName", .right = "StringName", .godot3 = false, .expected = "bool" },
        .{ .operator = "<", .left = "StringName", .right = "StringName", .godot3 = true, .expected = null },
        .{ .operator = "<=", .left = "StringName", .right = "StringName", .godot3 = false, .expected = "bool" },
        .{ .operator = "<", .left = "Array", .right = "Array", .godot3 = true, .expected = "bool" },
        .{ .operator = "<=", .left = "Array", .right = "Array", .godot3 = true, .expected = null },
        .{ .operator = ">=", .left = "Array", .right = "Array", .godot3 = false, .expected = "bool" },
        .{ .operator = "<", .left = "PoolVector2Array", .right = "PoolVector2Array", .godot3 = true, .expected = "bool" },
        .{ .operator = "<", .left = "PackedVector2Array", .right = "PackedVector2Array", .godot3 = false, .expected = null },
        .{ .operator = "<=", .left = "PoolVector2Array", .right = "PoolVector2Array", .godot3 = true, .expected = null },
        .{ .operator = "<", .left = "RID", .right = "RID", .godot3 = true, .expected = "bool" },
        .{ .operator = ">=", .left = "RID", .right = "RID", .godot3 = false, .expected = "bool" },
        .{ .operator = "<", .left = "Object", .right = "Object", .godot3 = true, .expected = "bool" },
        .{ .operator = "<", .left = "Object", .right = "Object", .godot3 = false, .expected = null },
        .{ .operator = "<", .left = "Vector2", .right = "Vector2", .godot3 = true, .expected = "bool" },
        .{ .operator = ">=", .left = "Vector4i", .right = "Vector4i", .godot3 = false, .expected = "bool" },
        .{ .operator = ">=", .left = "Dictionary", .right = "Dictionary", .godot3 = false, .expected = null },
    };
    for (cases) |case| {
        const source = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, case.operator);
        defer std.testing.allocator.free(source);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        const actual = binary(.{ .source = source, .tokens = tokens }, .{ .index = 0, .left = case.left, .right = case.right, .godot3 = case.godot3 });
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, actual orelse return error.TestUnexpectedResult);
        } else {
            try std.testing.expect(actual == null);
        }
    }
}

test "equality rules follow each generation's registered Variant operators" {
    const Case = struct { operator: []const u8, left: []const u8, right: []const u8, godot3: bool, expected: ?[]const u8 };
    const cases = [_]Case{
        .{ .operator = "==", .left = "String", .right = "NodePath", .godot3 = true, .expected = "bool" },
        .{ .operator = "!=", .left = "NodePath", .right = "String", .godot3 = true, .expected = "bool" },
        .{ .operator = "==", .left = "NodePath", .right = "NodePath", .godot3 = true, .expected = "bool" },
        .{ .operator = "==", .left = "String", .right = "NodePath", .godot3 = false, .expected = null },
        .{ .operator = "==", .left = "NodePath", .right = "String", .godot3 = false, .expected = null },
        .{ .operator = "==", .left = "StringName", .right = "String", .godot3 = false, .expected = "bool" },
        .{ .operator = "!=", .left = "String", .right = "StringName", .godot3 = false, .expected = "bool" },
        .{ .operator = "==", .left = "StringName", .right = "String", .godot3 = true, .expected = null },
        .{ .operator = "==", .left = "Nil", .right = "bool", .godot3 = true, .expected = "bool" },
        .{ .operator = "==", .left = "bool", .right = "Nil", .godot3 = false, .expected = "bool" },
        .{ .operator = "==", .left = "PoolIntArray", .right = "PackedInt32Array", .godot3 = true, .expected = null },
        .{ .operator = "==", .left = "int", .right = "String", .godot3 = false, .expected = null },
    };
    for (cases) |case| {
        const source = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, case.operator);
        defer std.testing.allocator.free(source);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        const actual = binary(.{ .source = source, .tokens = tokens }, .{ .index = 0, .left = case.left, .right = case.right, .godot3 = case.godot3 });
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, actual orelse return error.TestUnexpectedResult);
        } else {
            try std.testing.expect(actual == null);
        }
    }
}

test "membership rules follow each generation's registered Variant operators" {
    // Godot 4.5 register_string_op(InStringFind, OP_IN) plus the
    // InDictionaryHas/InArrayFind/InArrayFind<Packed*> and
    // ObjectHasPropertyString(StringName) registrations; Godot 3.6 dispatches
    // OP_IN through Variant::in, which only accepts these combinations.
    const Case = struct { operator: []const u8, left: []const u8, right: []const u8, godot3: bool, expected: ?[]const u8 };
    const cases = [_]Case{
        .{ .operator = "in", .left = "String", .right = "String", .godot3 = true, .expected = "bool" },
        .{ .operator = "in", .left = "String", .right = "String", .godot3 = false, .expected = "bool" },
        .{ .operator = "in", .left = "StringName", .right = "String", .godot3 = false, .expected = "bool" },
        .{ .operator = "in", .left = "StringName", .right = "String", .godot3 = true, .expected = null },
        .{ .operator = "in", .left = "String", .right = "StringName", .godot3 = false, .expected = "bool" },
        .{ .operator = "in", .left = "String", .right = "NodePath", .godot3 = true, .expected = null },
        .{ .operator = "in", .left = "int", .right = "String", .godot3 = true, .expected = null },
        .{ .operator = "in", .left = "int", .right = "Dictionary", .godot3 = true, .expected = "bool" },
        .{ .operator = "in", .left = "Node", .right = "Dictionary", .godot3 = false, .expected = "bool" },
        .{ .operator = "in", .left = "Vector2", .right = "Array", .godot3 = true, .expected = "bool" },
        .{ .operator = "in", .left = "Dictionary", .right = "Array", .godot3 = false, .expected = "bool" },
        .{ .operator = "in", .left = "String", .right = "Object", .godot3 = true, .expected = "bool" },
        .{ .operator = "in", .left = "int", .right = "Object", .godot3 = true, .expected = "bool" },
        .{ .operator = "in", .left = "String", .right = "Object", .godot3 = false, .expected = "bool" },
        .{ .operator = "in", .left = "StringName", .right = "Node", .godot3 = false, .expected = "bool" },
        .{ .operator = "in", .left = "int", .right = "Object", .godot3 = false, .expected = null },
        .{ .operator = "in", .left = "int", .right = "PackedByteArray", .godot3 = false, .expected = "bool" },
        .{ .operator = "in", .left = "float", .right = "PackedFloat64Array", .godot3 = false, .expected = "bool" },
        .{ .operator = "in", .left = "String", .right = "PackedStringArray", .godot3 = false, .expected = "bool" },
        .{ .operator = "in", .left = "StringName", .right = "PackedStringArray", .godot3 = false, .expected = "bool" },
        .{ .operator = "in", .left = "Vector2", .right = "PackedVector2Array", .godot3 = false, .expected = "bool" },
        .{ .operator = "in", .left = "Vector3", .right = "PackedVector2Array", .godot3 = false, .expected = null },
        .{ .operator = "in", .left = "Vector4", .right = "PackedVector4Array", .godot3 = false, .expected = "bool" },
        .{ .operator = "in", .left = "int", .right = "PoolIntArray", .godot3 = true, .expected = "bool" },
        .{ .operator = "in", .left = "float", .right = "PoolRealArray", .godot3 = true, .expected = "bool" },
        .{ .operator = "in", .left = "String", .right = "PoolStringArray", .godot3 = true, .expected = "bool" },
        .{ .operator = "in", .left = "StringName", .right = "PoolStringArray", .godot3 = true, .expected = null },
        .{ .operator = "in", .left = "Vector2", .right = "PoolVector2Array", .godot3 = true, .expected = "bool" },
        .{ .operator = "in", .left = "Color", .right = "PoolColorArray", .godot3 = true, .expected = "bool" },
        .{ .operator = "in", .left = "int", .right = "PoolIntArray", .godot3 = false, .expected = null },
    };
    for (cases) |case| {
        const source = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, case.operator);
        defer std.testing.allocator.free(source);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        const actual = binary(.{ .source = source, .tokens = tokens }, .{ .index = 0, .left = case.left, .right = case.right, .godot3 = case.godot3 });
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, actual orelse return error.TestUnexpectedResult);
        } else {
            try std.testing.expect(actual == null);
        }
    }
}

test "string concatenation and formatting follow each generation's Variant signatures" {
    const Case = struct { operator: []const u8, left: []const u8, right: []const u8, godot3: bool, expected: ?[]const u8 };
    const cases = [_]Case{
        .{ .operator = "+", .left = "String", .right = "NodePath", .godot3 = true, .expected = "String" },
        .{ .operator = "+", .left = "String", .right = "NodePath", .godot3 = false, .expected = null },
        .{ .operator = "+", .left = "NodePath", .right = "String", .godot3 = true, .expected = null },
        .{ .operator = "+", .left = "String", .right = "StringName", .godot3 = false, .expected = "String" },
        .{ .operator = "+", .left = "StringName", .right = "String", .godot3 = false, .expected = "String" },
        .{ .operator = "+", .left = "StringName", .right = "StringName", .godot3 = false, .expected = "String" },
        .{ .operator = "+", .left = "StringName", .right = "String", .godot3 = true, .expected = null },
        .{ .operator = "%", .left = "StringName", .right = "int", .godot3 = false, .expected = "String" },
        .{ .operator = "%", .left = "StringName", .right = "int", .godot3 = true, .expected = null },
        .{ .operator = "%", .left = "String", .right = "Vector2", .godot3 = true, .expected = "String" },
        .{ .operator = "%", .left = "String", .right = "Vector2", .godot3 = false, .expected = "String" },
        .{ .operator = "%", .left = "int", .right = "String", .godot3 = false, .expected = null },
    };
    for (cases) |case| {
        const source = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, case.operator);
        defer std.testing.allocator.free(source);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        const actual = binary(.{ .source = source, .tokens = tokens }, .{ .index = 0, .left = case.left, .right = case.right, .godot3 = case.godot3 });
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, actual orelse return error.TestUnexpectedResult);
        } else {
            try std.testing.expect(actual == null);
        }
    }
}

test "unary signs and bit inversion reject unsupported compound values" {
    const Case = struct { operator: []const u8, operand: []const u8, godot3: bool, expected: ?[]const u8 };
    const cases = [_]Case{
        .{ .operator = "+", .operand = "Color", .godot3 = true, .expected = null },
        .{ .operator = "+", .operand = "Color", .godot3 = false, .expected = "Color" },
        .{ .operator = "-", .operand = "Color", .godot3 = true, .expected = "Color" },
        .{ .operator = "+", .operand = "Plane", .godot3 = true, .expected = "Plane" },
        .{ .operator = "-", .operand = "Quaternion", .godot3 = false, .expected = "Quaternion" },
        .{ .operator = "-", .operand = "Vector2i", .godot3 = true, .expected = null },
        .{ .operator = "-", .operand = "Vector2i", .godot3 = false, .expected = "Vector2i" },
        .{ .operator = "-", .operand = "Transform2D", .godot3 = false, .expected = null },
        .{ .operator = "+", .operand = "Basis", .godot3 = true, .expected = null },
        .{ .operator = "~", .operand = "int", .godot3 = true, .expected = "int" },
        .{ .operator = "~", .operand = "float", .godot3 = false, .expected = null },
        .{ .operator = "~", .operand = "Vector2i", .godot3 = false, .expected = null },
    };
    for (cases) |case| {
        const source = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, case.operator);
        defer std.testing.allocator.free(source);
        const tokens = try lexer.lex(std.testing.allocator, source);
        defer std.testing.allocator.free(tokens);
        const actual = unary(.{ .source = source, .tokens = tokens }, .{ .index = 0, .operand = case.operand, .godot3 = case.godot3 });
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, actual orelse return error.TestUnexpectedResult);
        } else {
            try std.testing.expect(actual == null);
        }
    }
}
