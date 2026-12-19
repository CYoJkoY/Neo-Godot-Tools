const std = @import("std");
const parser = @import("parser.zig");
const engine_api = @import("engine_api.zig");

const Allocator = std.mem.Allocator;

pub const Diagnostic = struct {
    code: []const u8,
    message: []const u8,
    range: parser.Range,
};

pub const Input = struct {
    source: []const u16,
    script: parser.Script,
    api: engine_api.Api,
};

const Context = struct {
    allocator: Allocator,
    input: Input,
    diagnostics: std.ArrayList(Diagnostic) = .empty,

    fn asciiEquals(value: []const u16, text: []const u8) bool {
        if (value.len != text.len) return false;
        for (value, text) |unit, character| if (unit != character) return false;
        return true;
    }

    fn trim(value: []const u16) []const u16 {
        var start: usize = 0;
        var end = value.len;
        while (start < end and (value[start] == ' ' or value[start] == '\t')) : (start += 1) {}
        while (end > start and (value[end - 1] == ' ' or value[end - 1] == '\t')) : (end -= 1) {}
        return value[start..end];
    }

    const GenericType = struct {
        base: []const u16,
        first: []const u16,
        second: ?[]const u16 = null,
    };

    const CheckTask = struct { expected: []const u16, expression: []const u16 };

    fn genericType(expected: []const u16) ?GenericType {
        const value = trim(expected);
        const open = for (value, 0..) |unit, index| {
            if (unit == '[') break index;
        } else return null;
        const base = trim(value[0..open]);
        if (!asciiEquals(base, "Array") and !asciiEquals(base, "Dictionary")) return null;
        var nesting: usize = 0;
        var start = open + 1;
        var first: ?[]const u16 = null;
        var index = start;
        while (index < value.len) : (index += 1) {
            const unit = value[index];
            if (unit == '[' or unit == '<') {
                nesting += 1;
            } else if (unit == ']' or unit == '>') {
                if (nesting != 0) {
                    nesting -= 1;
                    continue;
                }
                const argument = trim(value[start..index]);
                if (argument.len == 0) return null;
                if (first) |first_argument| {
                    if (!asciiEquals(base, "Dictionary")) return null;
                    return .{ .base = base, .first = first_argument, .second = argument };
                }
                if (asciiEquals(base, "Dictionary")) return null;
                return .{ .base = base, .first = argument };
            } else if (unit == ',' and nesting == 0) {
                if (first != null) return null;
                first = trim(value[start..index]);
                if (first.?.len == 0) return null;
                start = index + 1;
            }
        }
        return null;
    }

    fn typeName(expected: []const u16) []const u16 {
        if (genericType(expected)) |generic| return generic.base;
        const value = trim(expected);
        for (value, 0..) |unit, index| if (unit == '[' or unit == '<') return value[0..index];
        return value;
    }

    fn literalContainer(expression: []const u16, open: u16, close: u16) ?[]const u16 {
        const value = trim(expression);
        if (value.len < 2 or value[0] != open or value[value.len - 1] != close) return null;
        return value[1 .. value.len - 1];
    }

    fn nextSegment(value: []const u16, cursor: *usize, delimiter: u16) ?[]const u16 {
        if (cursor.* >= value.len) return null;
        const start = cursor.*;
        var nesting: usize = 0;
        var quote: u16 = 0;
        var escaped = false;
        var index = start;
        while (index < value.len) : (index += 1) {
            const unit = value[index];
            if (quote != 0) {
                if (escaped) {
                    escaped = false;
                } else if (unit == '\\') {
                    escaped = true;
                } else if (unit == quote) {
                    quote = 0;
                }
                continue;
            }
            if (unit == '"' or unit == '\'') {
                quote = unit;
            } else if (unit == '[' or unit == '(' or unit == '{') {
                nesting += 1;
            } else if (unit == ']' or unit == ')' or unit == '}') {
                if (nesting == 0) return null;
                nesting -= 1;
            } else if (unit == delimiter and nesting == 0) {
                cursor.* = index + 1;
                return trim(value[start..index]);
            }
        }
        if (quote != 0 or nesting != 0) return null;
        cursor.* = value.len;
        return trim(value[start..]);
    }

    fn splitDictionaryEntry(entry: []const u16) ?struct { key: []const u16, value: []const u16 } {
        var cursor: usize = 0;
        const key = nextSegment(entry, &cursor, ':') orelse return null;
        const value = trim(entry[cursor..]);
        if (key.len == 0 or value.len == 0) return null;
        return .{ .key = key, .value = value };
    }

    fn isInteger(value: []const u16) bool {
        if (value.len == 0) return false;
        const start: usize = if (value[0] == '-' or value[0] == '+') 1 else 0;
        if (start == value.len) return false;
        for (value[start..]) |unit| if (unit < '0' or unit > '9') return false;
        return true;
    }

    fn isFloat(value: []const u16) bool {
        if (value.len == 0) return false;
        const start: usize = if (value[0] == '-' or value[0] == '+') 1 else 0;
        if (start == value.len) return false;
        var index = start;
        var mantissa_digits: usize = 0;
        while (index < value.len and value[index] >= '0' and value[index] <= '9') : (index += 1) {
            mantissa_digits += 1;
        }
        var has_decimal = false;
        if (index < value.len and value[index] == '.') {
            has_decimal = true;
            index += 1;
            while (index < value.len and value[index] >= '0' and value[index] <= '9') : (index += 1) {
                mantissa_digits += 1;
            }
        }
        if (mantissa_digits == 0) return false;
        var has_exponent = false;
        if (index < value.len and (value[index] == 'e' or value[index] == 'E')) {
            has_exponent = true;
            index += 1;
            if (index < value.len and (value[index] == '+' or value[index] == '-')) index += 1;
            const exponent_start = index;
            while (index < value.len and value[index] >= '0' and value[index] <= '9') : (index += 1) {}
            if (index == exponent_start) return false;
        }
        return index == value.len and (has_decimal or has_exponent);
    }

    /// True when the script (or one of its inner classes) declares `name`
    /// itself, so a global engine function of the same name may be shadowed.
    fn declaresName(self: *const Context, name: []const u8) bool {
        var pending: std.ArrayList([]const parser.Declaration) = .empty;
        defer pending.deinit(self.allocator);
        pending.append(self.allocator, self.input.script.declarations) catch return true;
        while (pending.pop()) |items| {
            for (items) |declaration| {
                if (declaration.kind == .class) {
                    pending.append(self.allocator, declaration.declarations) catch return true;
                    continue;
                }
                if (declaration.kind == .enum_decl) {
                    for (declaration.members) |member| if (asciiEquals(member.name, name)) return true;
                    continue;
                }
                if (declaration.kind == .signal) continue;
                const declared = declaration.name orelse continue;
                if (asciiEquals(declared, name)) return true;
            }
        }
        return false;
    }

    fn actualType(self: *const Context, value: []const u16, ascii_name: *[128]u8) ?[]const u8 {
        const expression = trim(value);
        if (asciiEquals(expression, "null")) return "__null";
        if (asciiEquals(expression, "true") or asciiEquals(expression, "false")) return "bool";
        if (expression.len >= 2 and expression[0] == '"' and expression[expression.len - 1] == '"') return "String";
        if (expression.len >= 2 and (expression[0] == '&' or expression[0] == '^') and expression[1] == '"') return "StringName";
        if (isInteger(expression)) return "int";
        if (isFloat(expression)) return "float";
        const open = for (expression, 0..) |unit, index| {
            if (unit == '(') break index;
        } else return null;
        if (open == 0) return null;
        const name = trim(expression[0..open]);
        if (name.len > ascii_name.len) return null;
        for (name, 0..) |unit, index| {
            if (unit > 127) return null;
            ascii_name[index] = @intCast(unit);
        }
        var class_name = ascii_name[0..name.len];
        if (std.mem.endsWith(u8, class_name, ".new")) class_name = class_name[0 .. class_name.len - 4];
        if (engine_api.findClass(self.input.api, class_name) != null) return class_name;
        if (self.declaresName(class_name)) return null;
        const function = engine_api.global(self.input.api, class_name) orelse return null;
        if (!std.mem.eql(u8, function.kind, "function")) return null;
        const return_type = function.returnType orelse return null;
        if (std.mem.eql(u8, return_type, "Variant") or std.mem.eql(u8, return_type, "void")) return null;
        return return_type;
    }

    fn compatible(self: *const Context, expected_units: []const u16, actual: []const u8) bool {
        const expected = typeName(expected_units);
        if (asciiEquals(expected, "Variant")) return true;
        if (std.mem.eql(u8, actual, "__null")) {
            var name: [128]u8 = undefined;
            if (expected.len > name.len) return true;
            for (expected, 0..) |unit, index| {
                if (unit > 127) return true;
                name[index] = @intCast(unit);
            }
            return engine_api.isSubclass(self.input.api, name[0..expected.len], "Object");
        }
        if (std.mem.eql(u8, actual, "int") and asciiEquals(expected, "float")) return true;
        if (asciiEquals(expected, actual)) return true;
        var name: [128]u8 = undefined;
        if (expected.len > name.len) return true;
        for (expected, 0..) |unit, index| {
            if (unit > 127) return true;
            name[index] = @intCast(unit);
        }
        return engine_api.isSubclass(self.input.api, actual, name[0..expected.len]);
    }

    fn check(self: *Context, declaration: parser.Declaration) Allocator.Error!void {
        if (declaration.kind == .function) {
            for (declaration.parameters) |parameter| try self.checkValue(parameter.type_name, parameter.default_value, parameter.range);
            return;
        }
        if (declaration.kind != .variable and declaration.kind != .constant) return;
        try self.checkValue(declaration.type_name, declaration.value, declaration.range);
    }

    fn checkValue(self: *Context, annotation: ?[]const u16, initializer: ?[]const u16, range: parser.Range) Allocator.Error!void {
        const expected = annotation orelse return;
        const value = initializer orelse return;
        var pending: std.ArrayList(CheckTask) = .empty;
        defer pending.deinit(self.allocator);
        try pending.append(self.allocator, .{ .expected = expected, .expression = value });
        while (pending.pop()) |task| {
            if (genericType(task.expected)) |generic| {
                const expected_array = asciiEquals(generic.base, "Array");
                if (expected_array) {
                    if (literalContainer(task.expression, '[', ']')) |items| {
                        var cursor: usize = 0;
                        while (cursor < items.len) {
                            const item = nextSegment(items, &cursor, ',') orelse break;
                            if (item.len != 0) try pending.append(self.allocator, .{ .expected = generic.first, .expression = item });
                        }
                        continue;
                    }
                } else if (generic.second) |value_type| {
                    if (literalContainer(task.expression, '{', '}')) |items| {
                        var cursor: usize = 0;
                        while (cursor < items.len) {
                            const item = nextSegment(items, &cursor, ',') orelse break;
                            if (item.len == 0) continue;
                            const entry = splitDictionaryEntry(item) orelse continue;
                            try pending.append(self.allocator, .{ .expected = generic.first, .expression = entry.key });
                            try pending.append(self.allocator, .{ .expected = value_type, .expression = entry.value });
                        }
                        continue;
                    }
                }
            }
            var actual_name: [128]u8 = undefined;
            const actual = self.actualType(task.expression, &actual_name) orelse continue;
            if (self.compatible(task.expected, actual)) continue;
            try self.diagnostics.append(self.allocator, .{
            .code = "godot/type-incompatible-assignment",
            .message = "The assigned value does not match the declared engine type.",
            .range = range,
            });
        }
    }

    fn declarations(self: *Context, root: []const parser.Declaration) Allocator.Error!void {
        var pending: std.ArrayList([]const parser.Declaration) = .empty;
        defer pending.deinit(self.allocator);
        try pending.append(self.allocator, root);
        while (pending.pop()) |items| {
            for (items) |declaration| {
                try self.check(declaration);
                if (declaration.kind == .class) try pending.append(self.allocator, declaration.declarations);
            }
        }
    }
};

pub fn analyze(allocator: Allocator, input: Input) Allocator.Error![]Diagnostic {
    var context: Context = .{ .allocator = allocator, .input = input };
    errdefer context.diagnostics.deinit(allocator);
    try context.declarations(input.script.declarations);
    return context.diagnostics.toOwnedSlice(allocator);
}

test "reports high confidence builtin assignment mismatches and accepts numeric promotion" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral(
        "var count: int = 1.5\nvar ratio: float = 1\nvar node: Node = null\nvar child: Node = Node2D.new()\nvar text: String = 4\n",
    );
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parser.parse(arena.allocator(), source);
    const catalog = try engine_api.load(arena.allocator(), false);
    const diagnostics = try analyze(std.testing.allocator, .{ .source = source, .script = parsed.script, .api = catalog.value });
    defer std.testing.allocator.free(diagnostics);
    try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
}

test "leaves unsupported expressions unresolved instead of guessing" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral("var value: Node = make_node()\nvar other: int = values[index]\n");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parser.parse(arena.allocator(), source);
    const catalog = try engine_api.load(arena.allocator(), false);
    const diagnostics = try analyze(std.testing.allocator, .{ .source = source, .script = parsed.script, .api = catalog.value });
    defer std.testing.allocator.free(diagnostics);
    try std.testing.expectEqual(@as(usize, 0), diagnostics.len);
}

test "checks known global engine function return types" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral(
        "var count: int = len(\"text\")\n" ++
            "var label: String = char(65)\n" ++
            "var invalid: String = len(\"text\")\n" ++
            "var dynamic: int = abs(-1)\n",
    );
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parser.parse(arena.allocator(), source);
    const catalog = try engine_api.load(arena.allocator(), false);
    const diagnostics = try analyze(std.testing.allocator, .{ .source = source, .script = parsed.script, .api = catalog.value });
    defer std.testing.allocator.free(diagnostics);
    try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
    try std.testing.expectEqual(@as(usize, 2), diagnostics[0].range.start.line);
}

test "recognizes exponent and edge-decimal float literals" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral(
        "var invalid: int = 1e3\n" ++
            "var fraction: float = .5\n" ++
            "var trailing: float = 1.\n" ++
            "var signed: float = -2.5E+4\n",
    );
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parser.parse(arena.allocator(), source);
    const catalog = try engine_api.load(arena.allocator(), false);
    const diagnostics = try analyze(std.testing.allocator, .{ .source = source, .script = parsed.script, .api = catalog.value });
    defer std.testing.allocator.free(diagnostics);
    try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
    try std.testing.expectEqual(@as(usize, 0), diagnostics[0].range.start.line);
}

test "leaves a script function that shadows a global engine function unresolved" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral(
        "func len(value):\n    return Node.new()\nvar shadowed: int = len(\"text\")\n",
    );
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parser.parse(arena.allocator(), source);
    const catalog = try engine_api.load(arena.allocator(), false);
    const diagnostics = try analyze(std.testing.allocator, .{ .source = source, .script = parsed.script, .api = catalog.value });
    defer std.testing.allocator.free(diagnostics);
    try std.testing.expectEqual(@as(usize, 0), diagnostics.len);
}

test "checks function parameter defaults against their annotations" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral(
        "func run(count: int = 1.5, node: Node = Node2D.new(), ratio: float = 2, label: String = 5, unknown = make()):\n    pass\n",
    );
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parser.parse(arena.allocator(), source);
    const catalog = try engine_api.load(arena.allocator(), false);
    const diagnostics = try analyze(std.testing.allocator, .{ .source = source, .script = parsed.script, .api = catalog.value });
    defer std.testing.allocator.free(diagnostics);
    try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
    try std.testing.expectEqual(@as(usize, 0), diagnostics[0].range.start.line);
}

test "checks literal elements in typed arrays and dictionaries" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral(
        "var nodes: Array[Node] = [Node2D.new(), \"wrong\", Node.new()]\n" ++
            "var nested: Array[Array[Node]] = [[Node2D.new()], [3]]\n" ++
            "var mapping: Dictionary[String, Node] = {\"ok\": Node2D.new(), 4: Node.new()}\n" ++
            "var unknown: Array[int] = [make_value(), 1.5]\n" ++
            "var dynamic: Array[Node] = make_nodes()\n",
    );
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parser.parse(arena.allocator(), source);
    const catalog = try engine_api.load(arena.allocator(), false);
    const diagnostics = try analyze(std.testing.allocator, .{ .source = source, .script = parsed.script, .api = catalog.value });
    defer std.testing.allocator.free(diagnostics);
    try std.testing.expectEqual(@as(usize, 4), diagnostics.len);
    try std.testing.expectEqual(@as(usize, 0), diagnostics[0].range.start.line);
    try std.testing.expectEqual(@as(usize, 1), diagnostics[1].range.start.line);
    try std.testing.expectEqual(@as(usize, 2), diagnostics[2].range.start.line);
    try std.testing.expectEqual(@as(usize, 3), diagnostics[3].range.start.line);
}
