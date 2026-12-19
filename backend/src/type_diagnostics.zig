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

    fn typeName(expected: []const u16) []const u16 {
        const value = trim(expected);
        for (value, 0..) |unit, index| if (unit == '[' or unit == '<') return value[0..index];
        return value;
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
        var dot = false;
        var digit = false;
        for (value[start..]) |unit| {
            if (unit == '.') {
                if (dot) return false;
                dot = true;
            } else if (unit >= '0' and unit <= '9') {
                digit = true;
            } else return false;
        }
        return dot and digit;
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
        const name = expression[0..open];
        if (name.len > ascii_name.len) return null;
        for (name, 0..) |unit, index| {
            if (unit > 127) return null;
            ascii_name[index] = @intCast(unit);
        }
        var class_name = ascii_name[0..name.len];
        if (std.mem.endsWith(u8, class_name, ".new")) class_name = class_name[0 .. class_name.len - 4];
        if (engine_api.findClass(self.input.api, class_name) != null) return class_name;
        return null;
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
        var actual_name: [128]u8 = undefined;
        const actual = self.actualType(value, &actual_name) orelse return;
        if (self.compatible(expected, actual)) return;
        try self.diagnostics.append(self.allocator, .{
            .code = "godot/type-incompatible-assignment",
            .message = "The assigned value does not match the declared engine type.",
            .range = range,
        });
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
