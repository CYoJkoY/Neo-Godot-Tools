const std = @import("std");
const lexer = @import("lexer.zig");
const receiver = @import("receiver_expression.zig");
const container_literal = @import("container_literal.zig");
const format_expression = @import("format_expression.zig");

/// A token position in one indexed file. Helper bodies may live in another
/// script than the queried one, so token indexes alone are not unique.
pub const Origin = struct { file: u32 = 0, index: usize = 0 };

pub const FileData = struct { source: []const u16, tokens: []const lexer.Token };

pub const FileSet = struct {
    context: *const anyopaque,
    get: *const fn (*const anyopaque, u32) ?FileData,
    /// Upper bound on the tokens reachable from the queried workspace. Helper
    /// recursion is bounded by it instead of by a fixed nesting limit.
    budget: usize = std.math.maxInt(usize),
    /// Godot 3 has no bare `%Name` shorthand; a percent segment is only
    /// meaningful inside a path string such as `get_node("%Name")`.
    godot3: bool = false,
    /// Godot 4 spells the rest parameter `...`; Godot 3 has no rest parameter
    /// in user functions.
    rest_parameter: bool = true,
};

fn tokenText(data: FileData, index: usize) []const u16 {
    if (index >= data.tokens.len) return &.{};
    const token = data.tokens[index];
    return data.source[@min(token.start, data.source.len)..@min(token.end, data.source.len)];
}

/// Index of the token that begins exactly at `start`. Tokens are sorted by
/// position, so a path recorded by source bounds can be mapped back to its
/// tokens without a linear scan.
fn tokenAt(tokens: []const lexer.Token, start: usize) ?usize {
    var low: usize = 0;
    var high: usize = tokens.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (tokens[middle].start < start) low = middle + 1 else high = middle;
    }
    if (low >= tokens.len or tokens[low].start != start) return null;
    return low;
}

/// Collapses `.` and `..` segments of a `/`-separated node path. A leading
/// `..` above the script's own node is not validated here; the caller compares
/// normalized text, and the scene graph decides whether the target exists. An
/// owned result is always returned, so callers can treat it uniformly.
fn normalizePath(allocator: std.mem.Allocator, path: []const u16) std.mem.Allocator.Error![]const u16 {
    var output: std.ArrayList(u16) = .empty;
    defer output.deinit(allocator);
    var index: usize = 0;
    const dot = [_]u16{'.'};
    const dot_dot = [_]u16{ '.', '.' };
    while (index <= path.len) {
        const slash = std.mem.indexOfScalarPos(u16, path, index, '/') orelse path.len;
        const segment = path[index..slash];
        if (segment.len == 0 or std.mem.eql(u16, segment, &dot)) {
            // Empty segments and `.` keep the current node.
        } else if (std.mem.eql(u16, segment, &dot_dot)) {
            const keep = std.mem.lastIndexOfScalar(u16, output.items, '/') orelse 0;
            output.items.len = keep;
        } else {
            if (output.items.len != 0) try output.append(allocator, '/');
            try output.appendSlice(allocator, segment);
        }
        if (slash == path.len) break;
        index = slash + 1;
    }
    return if (output.items.len == 0) try allocator.alloc(u16, 0) else output.toOwnedSlice(allocator);
}

fn parentPath(path: []const u16) []const u16 {
    return if (std.mem.lastIndexOfScalar(u16, path, '/')) |slash| path[0..slash] else path[0..0];
}

/// A token range together with the file that owns it. Bounds recorded while
/// walking an inherited helper body point into that helper's script, not the
/// queried one.
pub const Expression = struct {
    file: u32 = 0,
    bounds: receiver.Bounds,
};

pub const Node = struct {
    variable: Origin,
    initializer: ?Expression = null,
    annotation: ?Expression = null,
    depth: usize,
    alias_of: ?usize = null,
    name: ?[]const u16 = null,
    calls_set_name: bool = false,
    /// `child.name = "..."` is a plain node rename only while the script does
    /// not intercept the property. A script member `name` (or its setter) or a
    /// `_set` override handles the assignment itself, so the name is recorded
    /// but the attachment stays unproven.
    name_intercepted: bool = false,
    /// `add_child(child, true)` asks the engine for a human-readable unique
    /// name. The final suffix depends on the merged scene graph, so the
    /// workspace index resolves it; here the attachment only records intent.
    readable_name: bool = false,
    internal: bool = false,
    path: ?[]const u16 = null,
    path_alias: bool = false,
    parent: ?usize = null,
    /// `free()` destroys the node; every later use of the binding stays
    /// unproven. `remove_child` only leaves the tree, so the binding can be
    /// attached again.
    destroyed: bool = false,

    /// Value equality for the loop stability check. Slices are compared by
    /// content, so a path rebuilt with the same text still counts as
    /// unchanged.
    fn same(left: Node, right: Node) bool {
        return std.meta.eql(left.variable, right.variable) and
            std.meta.eql(left.initializer, right.initializer) and
            std.meta.eql(left.annotation, right.annotation) and
            left.depth == right.depth and
            left.alias_of == right.alias_of and
            left.calls_set_name == right.calls_set_name and
            left.name_intercepted == right.name_intercepted and
            left.readable_name == right.readable_name and
            left.internal == right.internal and
            left.path_alias == right.path_alias and
            left.parent == right.parent and
            left.destroyed == right.destroyed and
            std.mem.eql(u16, left.name orelse &.{}, right.name orelse &.{}) and
            std.mem.eql(u16, left.path orelse &.{}, right.path orelse &.{});
    }
};

pub const Analysis = struct {
    nodes: std.ArrayList(Node),
    members: std.ArrayList(usize),
    touched: bool = false,
    complete: bool = true,
    calls: std.ArrayList(Origin),
};

const Input = struct {
    file: u32 = 0,
    source: []const u16,
    tokens: []const lexer.Token,
    files: FileSet,
    /// Arguments bound to the helper parameters of the function currently
    /// being walked. They behave like locals of that body and disappear when
    /// the walk returns to the caller.
    bindings: []const Binding = &.{},

    fn bareUniqueAllowed(self: Input) bool {
        return !self.files.godot3;
    }

    /// True when the token spells this generation's NodePath literal prefix:
    /// Godot 3 writes `@"Path"` and Godot 4 writes `^"Path"`. The other
    /// generation's prefix is a different value (or a bitwise operator), so it
    /// never marks a path.
    fn pathPrefix(self: Input, index: usize) bool {
        return self.files.godot3 and self.is(index, "@") or !self.files.godot3 and self.is(index, "^");
    }

    /// A NodePath literal is the prefix token glued to the string token. A
    /// space between them or the other generation's prefix is not a path.
    fn prefixedPathLiteral(self: Input, index: usize) bool {
        return index + 1 < self.tokens.len and self.tokens[index + 1].kind == .string and
            self.tokens[index].end == self.tokens[index + 1].start and self.pathPrefix(index);
    }

    fn text(self: Input, index: usize) []const u16 {
        if (index >= self.tokens.len) return &.{};
        const token = self.tokens[index];
        return self.source[token.start..@min(token.end, self.source.len)];
    }

    /// Text of a token that may belong to another file, such as a node declared
    /// in an inherited helper body.
    fn originText(self: Input, origin: Origin) []const u16 {
        if (origin.file == self.file) return self.text(origin.index);
        const data = self.files.get(self.files.context, origin.file) orelse return &.{};
        return tokenText(data, origin.index);
    }

    fn is(self: Input, index: usize, comptime name: []const u8) bool {
        return std.mem.eql(u16, self.text(index), std.unicode.utf8ToUtf16LeStringLiteral(name));
    }

    fn localOnly(self: Input, result: *const Analysis, first: usize, depth: usize, index: usize) ?usize {
        for (self.bindings) |binding| {
            if (binding.depth != depth or !std.mem.eql(u16, self.text(binding.name), self.text(index))) continue;
            const node = binding.node orelse return null;
            return if (result.nodes.items[node].destroyed) null else node;
        }
        for (result.nodes.items[first..], first..) |node, node_index| {
            if (node.depth != depth) continue;
            if (!std.mem.eql(u16, self.originText(node.variable), self.text(index))) continue;
            // A freed binding still shadows the name, but it can never be
            // attached again, so it resolves to nothing instead.
            return if (node.destroyed) null else node_index;
        }
        return null;
    }

    fn local(self: Input, result: *const Analysis, first: usize, depth: usize, index: usize) ?usize {
        if (self.localOnly(result, first, depth, index)) |found| return found;
        // A helper parameter bound to a node path is a local too: it shadows a
        // same-named member even though it has no node entry of its own.
        for (self.bindings) |binding| {
            if (binding.depth == depth and std.mem.eql(u16, self.text(binding.name), self.text(index))) return null;
        }
        for (result.nodes.items[first..]) |node| {
            if (std.mem.eql(u16, self.originText(node.variable), self.text(index))) return null;
        }
        for (result.members.items) |node_index| {
            if (std.mem.eql(u16, self.originText(result.nodes.items[node_index].variable), self.text(index))) return node_index;
        }
        return null;
    }

    /// Returns the node path bound to a helper parameter, if the argument at
    /// the call site was a literal path such as `$Panel`.
    fn bindingPath(self: Input, depth: usize, index: usize) ?[]const u16 {
        for (self.bindings) |binding| {
            if (binding.depth != depth or !std.mem.eql(u16, self.text(binding.name), self.text(index))) continue;
            return binding.path;
        }
        return null;
    }

    /// String value bound to a helper parameter, if the argument at the call
    /// site folded to a provable string. Parameters shadow class constants of
    /// the same name, so the innermost binding wins.
    fn bindingString(self: Input, index: usize) ?[]const u16 {
        var cursor = self.bindings.len;
        while (cursor > 0) {
            cursor -= 1;
            const binding = self.bindings[cursor];
            if (!std.mem.eql(u16, self.text(binding.name), self.text(index))) continue;
            return switch (binding.value orelse return null) {
                .string => |value| value,
                .integer, .float, .boolean => null,
            };
        }
        return null;
    }

    /// Integer value bound to a helper parameter, if the argument at the call
    /// site folded to a provable integer.
    fn bindingInteger(self: Input, index: usize) ?i64 {
        var cursor = self.bindings.len;
        while (cursor > 0) {
            cursor -= 1;
            const binding = self.bindings[cursor];
            if (!std.mem.eql(u16, self.text(binding.name), self.text(index))) continue;
            return switch (binding.value orelse return null) {
                .integer => |value| value,
                .string, .float, .boolean => null,
            };
        }
        return null;
    }

    /// Godot 4's third `add_child` argument: `INTERNAL_MODE_DISABLED` (0),
    /// `INTERNAL_MODE_FRONT` (1) or `INTERNAL_MODE_BACK` (2), as a literal
    /// number or the enum name, optionally qualified as `Node.INTERNAL_MODE_*`.
    /// Godot 3 has no such parameter.
    fn internalMode(self: Input, start: usize, end: usize) ?bool {
        if (self.files.godot3) return null;
        if (end == start + 1 and self.tokens[start].kind == .identifier) {
            if (self.bindingInteger(start)) |value| return switch (value) {
                0 => false,
                1, 2 => true,
                else => null,
            };
        }
        if (end == start + 1 and self.tokens[start].kind == .number) {
            if (self.is(start, "0")) return false;
            if (self.is(start, "1") or self.is(start, "2")) return true;
            return null;
        }
        const name = if (end == start + 1)
            start
        else if (end == start + 3 and self.is(start, "Node") and self.is(start + 1, ".")) start + 2 else return null;
        if (self.is(name, "INTERNAL_MODE_DISABLED")) return false;
        if (self.is(name, "INTERNAL_MODE_FRONT") or self.is(name, "INTERNAL_MODE_BACK")) return true;
        return null;
    }

};

const Binding = struct {
    name: usize,
    depth: usize,
    node: ?usize = null,
    path: ?[]const u16 = null,
    /// A scalar argument folded at the call site. The helper body can use it
    /// as a string segment or a `%` argument, but it never stands for a node.
    value: ?Value = null,
};

const Value = union(enum) {
    string: []const u16,
    integer: i64,
    float: f64,
    boolean: bool,
};

pub const ResolveHelper = struct {
    context: *const anyopaque,
    files: FileSet,
    find: *const fn (*const anyopaque, call: Origin) ?Origin,
};

pub fn analyze(allocator: std.mem.Allocator, file: u32, source: []const u16, tokens: []const lexer.Token, offset: usize, resolver: ResolveHelper) std.mem.Allocator.Error!Analysis {
    const input = Input{ .file = file, .source = source, .tokens = tokens, .files = resolver.files };
    var result = Analysis{ .nodes = .empty, .members = .empty, .calls = .empty };
    var function: ?usize = null;
    for (tokens, 0..) |token, index| {
        if (token.start >= offset) break;
        if (input.is(index, "func")) function = index;
    }
    const start = function orelse return result;
    if (offset <= tokens[start].end) return result;
    var walk = Walk{ .allocator = allocator, .input = input, .resolver = resolver, .result = &result, .parameters = .empty, .token_budget = @max(resolver.files.budget, 1) };
    try walk.members(start);
    result.complete = try walk.body(start, offset);
    // Queries only care whether the graph could change before the offset. When
    // the function never attaches a node up to that point, an unrelated
    // statement that cannot be modeled must not turn the result into an
    // uncertain Node fallback.
    if (!result.touched) result.complete = true;
    return result;
}

const Walk = struct {
    allocator: std.mem.Allocator,
    input: Input,
    resolver: ResolveHelper,
    result: *Analysis,
    /// Active helper and factory ancestors, indexed by lookup depth.
    active: std.ArrayList(Origin) = .empty,
    /// Set by an unconditional `return` in a helper; the body loop consumes
    /// it at the level where it occurred.
    halted: bool = false,
    member_mode: bool = false,
    parameters: std.ArrayList(Parameter),
    /// Workspace-wide bound on nested lookups, independent of cycle detection.
    token_budget: usize = 1,

    const Parameter = struct {
        name: []const u16,
        value: ?Expression,
        /// A provable literal (or constant) value bound to the name. It is
        /// kept apart from `value` because it never stands for a node; chains
        /// use it to decide conditions such as `if flag:`.
        scalar: ?Value = null,
    };

    const Segments = struct {
        input: Input,
        begin: usize,
        end: usize,

        fn opening(self: Segments, index: usize) bool {
            return self.input.is(index, "(") or self.input.is(index, "[") or self.input.is(index, "{");
        }

        fn closing(self: Segments, index: usize) bool {
            return self.input.is(index, ")") or self.input.is(index, "]") or self.input.is(index, "}");
        }

        fn next(self: Segments, start: usize) ?receiver.Bounds {
            if (start >= self.end) return null;
            var index = start;
            var depth: usize = 0;
            while (index < self.end) : (index += 1) {
                if (self.opening(index)) {
                    depth += 1;
                } else if (self.closing(index)) {
                    if (depth == 0) return null;
                    depth -= 1;
                } else if (depth == 0 and self.input.is(index, ",")) {
                    break;
                }
            }
            if (depth != 0 or index == start) return null;
            return .{ .start = start, .end = index };
        }

        fn count(self: Segments) ?usize {
            var total: usize = 0;
            var cursor = self.begin;
            while (cursor < self.end) : (total += 1) {
                const bounds = self.next(cursor) orelse return null;
                cursor = bounds.end;
                if (cursor < self.end) cursor += 1;
            }
            return total;
        }

        fn get(self: Segments, wanted: usize) ?receiver.Bounds {
            var cursor = self.begin;
            var index: usize = 0;
            while (cursor < self.end) : (index += 1) {
                const bounds = self.next(cursor) orelse return null;
                if (index == wanted) return bounds;
                cursor = bounds.end;
                if (cursor < self.end) cursor += 1;
            }
            return null;
        }
    };

    /// A parsed factory header parameter list. `rest` is the token index of a
    /// trailing `...name` rest parameter, if any.
    const Parameters = struct {
        bounds: receiver.Bounds,
        rest: ?usize = null,
    };

    /// Members live outside every function scope; a depth no function body can
    /// reach keeps same-named locals shadowing them.
    const member_depth = std.math.maxInt(usize) - 1;

    /// Members live outside every function body, so a member initialized with
    /// `$Path`, `%Unique` or a provable construction is visible to every method.
    /// A member that cannot be modeled is rolled back, including any call or
    /// attachment recorded while walking its initializer.
    fn members(self: *Walk, function: usize) std.mem.Allocator.Error!void {
        const input = self.input;
        const tokens = input.tokens;
        const indent = tokens[function].indent;
        for (tokens, 0..) |_, index| {
            if (!input.is(index, "var")) continue;
            if (tokens[index].indent != indent) continue;
            if (index + 1 >= tokens.len or tokens[index + 1].kind != .identifier) continue;
            const end = self.lineEnd(index);
            const before = self.result.nodes.items.len;
            const before_members = self.result.members.items.len;
            const before_calls = self.result.calls.items.len;
            const before_touched = self.result.touched;
            self.member_mode = true;
            const accepted = try self.statement(index, end, before, member_depth, null);
            self.member_mode = false;
            if (accepted) continue;
            self.result.nodes.shrinkRetainingCapacity(before);
            self.result.members.shrinkRetainingCapacity(before_members);
            self.result.calls.shrinkRetainingCapacity(before_calls);
            self.result.touched = before_touched;
        }
    }

    /// Decodes a single-line quoted literal into an owned path. GDScript's
    /// common escapes are decoded; an unknown escape, a raw quote or a line
    /// break stays unproven because the engine's exact value is uncertain.
    fn quotedPath(self: *Walk, literal: []const u16) std.mem.Allocator.Error!?[]const u16 {
        if (literal.len < 2 or (literal[0] != '"' and literal[0] != '\'') or literal[literal.len - 1] != literal[0]) return null;
        const content = literal[1 .. literal.len - 1];
        var decoded: std.ArrayList(u16) = .empty;
        // Deinit is a no-op after `toOwnedSlice`, and releases every failure.
        defer decoded.deinit(self.allocator);
        var index: usize = 0;
        while (index < content.len) : (index += 1) {
            const code = content[index];
            if (code == '\n' or code == '\r' or code == literal[0]) return null;
            if (code != '\\') {
                try decoded.append(self.allocator, code);
                continue;
            }
            index += 1;
            if (index >= content.len) return null;
            const escaped = content[index];
            const replacement: u16 = switch (escaped) {
                '\n' => continue,
                '\r' => {
                    if (index + 1 < content.len and content[index + 1] == '\n') index += 1;
                    continue;
                },
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '\\' => '\\',
                '"' => '"',
                '\'' => '\'',
                else => return null,
            };
            try decoded.append(self.allocator, replacement);
        }
        return try decoded.toOwnedSlice(self.allocator);
    }

    /// One `const` or `var` declaration of a name, found by scanning backwards
    /// from a use. The nearest declaration wins, so a local shadows a member.
    const Declaration = struct {
        index: usize,
        constant: bool,
    };

    fn nearestDeclaration(self: *const Walk, name: []const u16, index: usize) ?Declaration {
        const input = self.input;
        const tokens = input.tokens;
        var cursor = index;
        while (cursor > 0) {
            cursor -= 1;
            if (!input.is(cursor, "const") and !input.is(cursor, "var")) continue;
            if (cursor + 1 >= tokens.len or !std.mem.eql(u16, input.text(cursor + 1), name)) continue;
            return .{ .index = cursor, .constant = input.is(cursor, "const") };
        }
        return null;
    }

    fn pathValueBounds(self: *Walk, index: usize) ?struct { start: usize, end: usize } {
        const input = self.input;
        const tokens = input.tokens;
        if (index >= tokens.len or tokens[index].kind != .identifier) return null;
        const name = input.text(index);
        const found = self.nearestDeclaration(name, index) orelse return null;
        const declaration = found.index;
        if (!found.constant and self.classLevel(declaration)) return null;
        if (!self.visibleConstant(declaration, index)) return null;
        const end = self.lineEnd(declaration);
        var value_start = declaration + 2;
        if (value_start < end and input.is(value_start, ":")) {
            value_start = self.typeEnd(value_start + 1, end) orelse return null;
        }
        if (value_start + 1 >= end or !(input.is(value_start, "=") or input.is(value_start, ":="))) return null;
        if (self.reassigned(name, value_start + 1)) return null;
        return .{ .start = value_start + 1, .end = end };
    }

    /// True when a `const` declaration is visible at `index`: either a class
    /// constant, or a local constant declared before the use whose enclosing
    /// suite is still open. A constant declared inside a branch or loop body
    /// is visible only inside that suite, because the suite may not run for a
    /// use after it; locals of another function do not carry across either.
    fn visibleConstant(self: *const Walk, declaration: usize, index: usize) bool {
        if (self.classLevel(declaration)) return true;
        const tokens = self.input.tokens;
        var function: ?usize = null;
        for (tokens, 0..) |_, cursor| {
            if (cursor >= index) break;
            if (!self.input.is(cursor, "func")) continue;
            if (tokens[cursor].indent < tokens[index].indent) function = cursor;
        }
        const header = function orelse return false;
        if (declaration <= header) return false;
        // The function body indent is the first line deeper than the header,
        // which may be the declaration itself when it opens the body.
        var body_indent: ?usize = null;
        for (tokens[header + 1 .. declaration + 1]) |token| {
            if (token.kind == .newline or token.kind == .eof) continue;
            if (token.indent <= tokens[header].indent) continue;
            body_indent = token.indent;
            break;
        }
        const first_indent = body_indent orelse return false;
        const indent = tokens[declaration].indent;
        if (indent < first_indent) return false;
        // A dedent below the declaration's indent closes its suite, so the
        // constant no longer carries to the use.
        for (tokens[declaration + 1 .. index]) |token| {
            if (token.kind == .newline or token.kind == .eof) continue;
            if (token.indent < indent) return false;
        }
        return tokens[index].indent >= indent;
    }

    /// True when `name` is assigned again after `from`, which makes a folded
    /// constant value dynamic. A read is not a reassignment: only an operator
    /// directly after the name changes it, and a dot after it is a member
    /// access.
    fn reassigned(self: *const Walk, name: []const u16, from: usize) bool {
        const input = self.input;
        const tokens = input.tokens;
        for (tokens[from..], from..) |_, assignment| {
            if (!std.mem.eql(u16, input.text(assignment), name)) continue;
            if (assignment + 1 < tokens.len and input.is(assignment + 1, ".")) continue;
            if (assignment + 1 >= tokens.len) continue;
            if (lexer.assignmentAt(input.source, tokens, assignment + 1)) return true;
        }
        return false;
    }

    /// True when the token sits at the class body rather than inside a
    /// function, suite or nested class. The outermost `func` has the smallest
    /// indent, so any token indented at most that far is class level.
    fn classLevel(self: *const Walk, index: usize) bool {
        const tokens = self.input.tokens;
        var function_indent: ?usize = null;
        for (tokens, 0..) |token, cursor| {
            if (cursor >= index) break;
            if (!self.input.is(cursor, "func")) continue;
            if (function_indent == null or token.indent < function_indent.?) function_indent = token.indent;
        }
        return if (function_indent) |indent| tokens[index].indent <= indent else true;
    }

    /// Index of the rightmost operator at bracket depth zero in the range.
    /// Splitting there respects GDScript's left associativity and precedence
    /// as long as callers search the loosest operator first.
    fn topLevel(self: *const Walk, begin: usize, end: usize, comptime operator: []const u8) ?usize {
        const input = self.input;
        var found: ?usize = null;
        var nesting: usize = 0;
        var index = begin;
        while (index < end) : (index += 1) {
            if (input.is(index, "(") or input.is(index, "[") or input.is(index, "{")) {
                nesting += 1;
                continue;
            }
            if (input.is(index, ")") or input.is(index, "]") or input.is(index, "}")) {
                if (nesting == 0) return null;
                nesting -= 1;
                continue;
            }
            if (nesting == 0 and input.is(index, operator)) found = index;
        }
        return found;
    }

    /// Folds a path argument made of plain string literals and class
    /// constants joined by `+`, and `%` formatting whose arguments are
    /// likewise provable strings (or an array literal of them). Returns an
    /// owned string.
    fn staticPathExpression(self: *Walk, begin: usize, end: usize, depth: usize) std.mem.Allocator.Error!?[]const u16 {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const work_allocator = arena.allocator();
        const EvalFrame = struct { start: usize, end: usize, depth: usize };
        const FormatFrame = struct {
            base: []const u16,
            arguments: std.ArrayList(format_expression.Argument),
            cursor: usize,
            end: usize,
            depth: usize,
        };
        const Task = union(enum) {
            eval: EvalFrame,
            atom: EvalFrame,
            concat: void,
            format_start: EvalFrame,
            format: FormatFrame,
            format_append: struct { frame: FormatFrame, next_cursor: usize },
        };
        var tasks: std.ArrayList(Task) = .empty;
        defer tasks.deinit(work_allocator);
        var values: std.ArrayList([]const u16) = .empty;
        defer values.deinit(work_allocator);
        try tasks.append(work_allocator, .{ .eval = .{ .start = begin, .end = end, .depth = depth } });
        while (tasks.pop()) |task| {
            switch (task) {
                .eval => |frame| {
                    if (frame.depth >= self.token_budget) return null;
                    var start = frame.start;
                    var stop = frame.end;
                    while (start < stop) {
                        if (self.input.is(start, "(") and self.input.is(stop - 1, ")") and self.wrapped(start, stop)) {
                            start += 1;
                            stop -= 1;
                            continue;
                        }
                        if (self.input.is(start, "NodePath") and start + 1 < stop and self.input.is(start + 1, "(") and
                            self.matching(start + 1, stop) == stop - 1)
                        {
                            start += 2;
                            stop -= 1;
                            continue;
                        }
                        break;
                    }
                    if (start >= stop) return null;
                    if (self.topLevel(start, stop, "+")) |operator| {
                        if (operator == start or operator + 1 >= stop) return null;
                        try tasks.append(work_allocator, .concat);
                        try tasks.append(work_allocator, .{ .eval = .{ .start = operator + 1, .end = stop, .depth = frame.depth } });
                        try tasks.append(work_allocator, .{ .eval = .{ .start = start, .end = operator, .depth = frame.depth } });
                        continue;
                    }
                    if (self.topLevel(start, stop, "%")) |operator| {
                        if (operator == start or operator + 1 >= stop) return null;
                        try tasks.append(work_allocator, .{ .format_start = .{ .start = operator + 1, .end = stop, .depth = frame.depth } });
                        try tasks.append(work_allocator, .{ .eval = .{ .start = start, .end = operator, .depth = frame.depth } });
                        continue;
                    }
                    if (stop == start + 1 and self.input.tokens[start].kind == .identifier) {
                        if (self.input.bindingString(start)) |bound| {
                            try values.append(work_allocator, try work_allocator.dupe(u16, bound));
                            continue;
                        }
                        if (self.pathValueBounds(start)) |bounds| {
                            try tasks.append(work_allocator, .{ .eval = .{ .start = bounds.start, .end = bounds.end, .depth = frame.depth + 1 } });
                            continue;
                        }
                    }
                    try tasks.append(work_allocator, .{ .atom = .{ .start = start, .end = stop, .depth = frame.depth } });
                },
                .atom => |frame| {
                    const input = self.input;
                    var value: ?[]const u16 = null;
                    if (frame.start + 2 == frame.end and input.prefixedPathLiteral(frame.start)) {
                        value = try self.quotedPath(input.text(frame.start + 1));
                    } else if (frame.start + 1 == frame.end and input.tokens[frame.start].kind == .string) {
                        value = try self.quotedPath(input.text(frame.start));
                    }
                    const folded = value orelse return null;
                    defer self.allocator.free(folded);
                    try values.append(work_allocator, try work_allocator.dupe(u16, folded));
                },
                .concat => {
                    const right = values.pop() orelse return null;
                    const left = values.pop() orelse return null;
                    const joined = try work_allocator.alloc(u16, left.len + right.len);
                    @memcpy(joined[0..left.len], left);
                    @memcpy(joined[left.len..], right);
                    try values.append(work_allocator, joined);
                },
                .format_start => |frame| {
                    const base = values.pop() orelse return null;
                    const array = frame.end > frame.start + 1 and self.input.is(frame.start, "[") and self.input.is(frame.end - 1, "]");
                    try tasks.append(work_allocator, .{ .format = .{
                        .base = base,
                        .arguments = .empty,
                        .cursor = if (array) frame.start + 1 else frame.start,
                        .end = if (array) frame.end - 1 else frame.end,
                        .depth = frame.depth,
                    } });
                },
                .format => |frame| {
                    var current = frame;
                    if (current.cursor >= current.end) {
                        const formatted = (try format_expression.format(work_allocator, current.base, current.arguments.items, self.input.files.godot3)) orelse return null;
                        try values.append(work_allocator, formatted);
                        continue;
                    }
                    const segments = Segments{ .input = self.input, .begin = current.cursor, .end = current.end };
                    const bounds = segments.next(current.cursor) orelse return null;
                    const next_cursor = if (bounds.end < current.end) bounds.end + 1 else bounds.end;
                    if (self.scalarExpression(bounds.start, bounds.end)) |scalar| {
                        switch (scalar) {
                            .string => |text| try current.arguments.append(work_allocator, .{ .string = try work_allocator.dupe(u16, text) }),
                            .integer => |number| try current.arguments.append(work_allocator, .{ .integer = number }),
                            .float => |number| try current.arguments.append(work_allocator, .{ .float = number }),
                            .boolean => |boolean| try current.arguments.append(work_allocator, .{ .boolean = boolean }),
                        }
                        current.cursor = next_cursor;
                        try tasks.append(work_allocator, .{ .format = current });
                        continue;
                    }
                    try tasks.append(work_allocator, .{ .format_append = .{ .frame = current, .next_cursor = next_cursor } });
                    try tasks.append(work_allocator, .{ .eval = .{ .start = bounds.start, .end = bounds.end, .depth = current.depth + 1 } });
                },
                .format_append => |frame| {
                    var current = frame.frame;
                    const value = values.pop() orelse return null;
                    try current.arguments.append(work_allocator, .{ .string = value });
                    current.cursor = frame.next_cursor;
                    try tasks.append(work_allocator, .{ .format = current });
                },
            }
        }
        if (values.items.len != 1) return null;
        return try self.allocator.dupe(u16, values.items[0]);
    }

    /// True when the `(` at `begin` closes exactly at `end - 1`.
    fn wrapped(self: *const Walk, begin: usize, end: usize) bool {
        var nesting: usize = 0;
        var index = begin;
        while (index < end) : (index += 1) {
            if (self.input.is(index, "(") or self.input.is(index, "[") or self.input.is(index, "{")) {
                nesting += 1;
                continue;
            }
            if (self.input.is(index, ")") or self.input.is(index, "]") or self.input.is(index, "}")) {
                if (nesting == 0) return false;
                nesting -= 1;
                if (nesting == 0) return index == end - 1;
            }
        }
        return false;
    }

    fn constantIntegerValue(self: *Walk, index: usize) std.mem.Allocator.Error!?i64 {
        const input = self.input;
        if (index >= input.tokens.len or input.tokens[index].kind != .identifier) return null;
        if (input.bindingInteger(index)) |bound| return bound;
        const name = input.text(index);
        const found = self.nearestDeclaration(name, index) orelse return null;
        if (!found.constant or !self.visibleConstant(found.index, index)) return null;
        const declaration = found.index;
        const end = self.lineEnd(declaration);
        var value_start = declaration + 2;
        if (value_start < end and input.is(value_start, ":")) {
            value_start = self.typeEnd(value_start + 1, end) orelse return null;
        }
        if (value_start + 1 >= end or !input.is(value_start, "=")) return null;
        if (self.reassigned(name, value_start + 1)) return null;
        var expression_start = value_start + 1;
        var negative = false;
        if (input.is(expression_start, "-") or input.is(expression_start, "+")) {
            negative = input.is(expression_start, "-");
            expression_start += 1;
        }
        if (expression_start + 1 != end or input.tokens[expression_start].kind != .number) return null;
        const value = container_literal.integerLiteral(input.text(expression_start), input.files.godot3) orelse return null;
        if (!negative or value == 0) return value;
        if (value == std.math.minInt(i64)) return null;
        return -value;
    }

    /// Returns the node path of a `$Path` / `%Unique` / `get_node("Path")`
    /// initializer, relative to the script's own node.
    fn nodePath(self: *Walk, begin: usize, end: usize) std.mem.Allocator.Error!?[]const u16 {
        const input = self.input;
        const tokens = input.tokens;
        if (begin >= end) return null;
        var tree = (try receiver.between(self.allocator, input.source, tokens, .{ .start = begin, .end = end })) orelse return null;
        defer tree.deinit();
        if (try receiver.SceneChain.collect(self.allocator, input.source, tokens, &tree, tree.root)) |collected| {
            var chain = collected;
            defer chain.deinit(self.allocator);
            var path: std.ArrayList(u16) = .empty;
            defer path.deinit(self.allocator);
            if (chain.atom) |bounds| {
                const atom = (try self.nodePathAtom(bounds)) orelse return null;
                if (chain.calls.items.len == 0) return atom;
                if (!try receiver.SceneChain.append(self.allocator, &path, atom)) return null;
            }
            while (chain.calls.pop()) |index| {
                const node = tree.nodes.items[index];
                const target = tree.nodes.items[node.value.call];
                const argument = (try self.staticPathExpression(target.end + 1, node.end - 1, 0)) orelse return null;
                defer self.allocator.free(argument);
                if (!try receiver.SceneChain.append(self.allocator, &path, argument)) return null;
            }
            return try path.toOwnedSlice(self.allocator);
        }
        if (self.topLevel(begin, end, "%") != null) return self.staticPathExpression(begin, end, 0);
        return null;
    }

    fn nodePathAtom(self: *Walk, bounds: receiver.Bounds) std.mem.Allocator.Error!?[]const u16 {
        const input = self.input;
        const tokens = input.tokens;
        if (bounds.end > input.source.len or bounds.start >= bounds.end) return null;
        const raw = input.source[bounds.start..bounds.end];
        if (raw[0] == '%') {
            if (raw.len > 1 and (raw[1] == '"' or raw[1] == '\'')) return null;
            if (!input.bareUniqueAllowed()) return null;
            return raw;
        }
        // `$^"Panel"` and `$@"Panel"` are prefixed NodePath literals; the
        // prefix is the token directly before the recorded string.
        if (raw.len > 2 and (raw[0] == '^' or raw[0] == '@')) {
            const index = tokenAt(tokens, bounds.start) orelse return null;
            if (!input.prefixedPathLiteral(index) or tokens[index + 1].start != bounds.start + 1) return null;
            return self.quotedPath(raw[1..]);
        }
        if (raw[0] == '"' or raw[0] == '\'') return try self.quotedPath(raw);
        return raw;
    }

    fn enter(self: *Walk, start: Origin, depth: usize) std.mem.Allocator.Error!bool {
        if (depth >= self.token_budget) return false;
        for (self.active.items[0..@min(depth, self.active.items.len)]) |ancestor| {
            if (ancestor.file == start.file and ancestor.index == start.index) return false;
        }
        try self.recordAncestor(start, depth);
        return true;
    }

    fn recordAncestor(self: *Walk, start: Origin, depth: usize) std.mem.Allocator.Error!void {
        try self.active.ensureTotalCapacity(self.allocator, depth + 1);
        while (self.active.items.len <= depth) self.active.appendAssumeCapacity(.{});
        self.active.items[depth] = start;
    }

    fn lineEnd(self: *const Walk, start: usize) usize {
        var cursor = start;
        const tokens = self.input.tokens;
        while (cursor < tokens.len and tokens[cursor].kind != .newline and tokens[cursor].kind != .eof) : (cursor += 1) {}
        return cursor;
    }

    /// Bounds of a parameter's `= value` default, after an optional
    /// `: Type` annotation. A malformed annotation or a missing value returns
    /// null.
    fn defaultExpression(self: *const Walk, input: Input, bounds: receiver.Bounds) ?receiver.Bounds {
        if (bounds.start >= bounds.end or input.tokens[bounds.start].kind != .identifier) return null;
        var after = bounds.start + 1;
        if (after < bounds.end and input.is(after, ":")) {
            after = self.typeEnd(after + 1, bounds.end) orelse return null;
        }
        if (after >= bounds.end or !input.is(after, "=") or after + 1 >= bounds.end) return null;
        return .{ .start = after + 1, .end = bounds.end };
    }

    /// End of a type annotation starting at `start`: a (possibly qualified)
    /// type name with optional container arguments, such as `Node`,
    /// `Base.Inner`, `Array[Node]` or `Dictionary[String, Node]`. Godot 3 has
    /// no typed containers, so brackets are only read in Godot 4.
    fn typeEnd(self: *const Walk, start: usize, end: usize) ?usize {
        const input = self.input;
        if (start >= end or input.tokens[start].kind != .identifier) return null;
        const TypeFrame = struct { has_second_argument: bool = false };
        var frames: std.ArrayList(TypeFrame) = .empty;
        defer frames.deinit(self.allocator);
        var cursor = start;
        while (true) {
            if (cursor >= end or input.tokens[cursor].kind != .identifier) return null;
            cursor += 1;
            while (cursor < end and input.is(cursor, ".")) : (cursor += 2) {
                if (cursor + 1 >= end or input.tokens[cursor + 1].kind != .identifier) return null;
            }
            if (!input.files.godot3 and cursor < end and input.is(cursor, "[")) {
                frames.append(self.allocator, .{}) catch return null;
                cursor += 1;
                continue;
            }
            while (frames.items.len != 0) {
                const frame = &frames.items[frames.items.len - 1];
                if (cursor < end and input.is(cursor, ",") and !frame.has_second_argument) {
                    frame.has_second_argument = true;
                    cursor += 1;
                    break;
                }
                if (cursor >= end or !input.is(cursor, "]")) return null;
                cursor += 1;
                _ = frames.pop();
            } else {
                return cursor;
            }
        }
    }

    const Outcome = enum { proven_true, proven_false };

    /// Classifies an `if` or `elif` header. Only a literal condition is
    /// decided; anything else returns null and the suite is walked
    /// conservatively without being trusted afterwards.
    fn condition(self: *const Walk, begin: usize, end: usize) ?Outcome {
        const input = self.input;
        if (!input.is(begin, "if") and !input.is(begin, "elif")) return null;
        if (!input.is(end - 1, ":")) return null;
        const truth = self.conditionTruth(begin + 1, end - 1) orelse return null;
        return if (truth) .proven_true else .proven_false;
    }

    /// One open suite. The base frame stands for the function body; every
    /// `if`/`elif`/`else` chain shares another frame. `suite_indent` is zero
    /// until the suite's first line is seen, so a header is never mistaken for
    /// its own suite. Frames are ordered by increasing header indent.
    const Frame = struct {
        /// Indent of the header that opened the suite.
        header_indent: usize,
        /// Indent of the current branch's first line.
        suite_indent: usize = 0,
        /// Whether this frame belongs to an if/elif/else chain.
        conditional: bool = false,
        /// Whether this frame is a `match` header. Its patterns are branch
        /// headers of the same chain, and the frame keeps the chain state.
        matching: bool = false,
        /// Whether this frame belongs to a `for` or `while` suite. A loop is
        /// not a chain: `elif`/`else` never attach to it, and it is settled
        /// once its first pass leaves the tracked graph unchanged.
        loop: bool = false,
        /// `for name in range(1)` executes the body exactly once, so graph
        /// changes in that body cannot repeat on another iteration.
        single_pass: bool = false,
        /// Node state at loop entry, compared when the loop closes.
        snapshot: []const Node = &.{},
        parameter_base: usize = 0,
        /// The current branch cannot run: an earlier branch is provably taken
        /// or this condition is provably false. Its lines are walked for
        /// structure only.
        dead: bool = false,
        /// Every branch before the current one is provably false, so the
        /// current branch is the first one that may run.
        exhausted: bool = true,
        /// Some branch is provably taken when reached, so later branches are
        /// unreachable.
        taken: bool = false,
        /// The chain has exactly one possible outcome: a branch is provably
        /// taken or every branch is provably false. Anything after the chain
        /// can then trust the graph.
        settled: bool = false,
        /// A query inside the current branch can trust the graph because every
        /// earlier branch is provably false.
        trusted: bool = true,
    };

    /// The provable truth value of a literal condition, or null when it is not
    /// decidable statically. Only literals are evaluated: `true`, `false`,
    /// `null`, the truthiness of a string or number literal, `not <literal
    /// condition>` and comparisons of two string or number literals. Strings
    /// are compared after escape decoding, so `"a"` equals `"\u0061"`, and
    /// numbers are compared by value, so `1` equals `1.0` and `0x10` equals
    /// `16`.
    fn conditionTruth(self: *const Walk, begin: usize, end: usize) ?bool {
        const input = self.input;
        if (begin >= end) return null;
        // `and` / `or` split at the rightmost operator, which gives `and`
        // higher precedence than `or` (both are left associative). Short
        // circuiting still decides one side: a false `and` operand, or a true
        // `or` operand, fixes the result even when the other side is unknown.
        // The split is walked with an explicit frame stack so a long chain is
        // bounded by its source tokens rather than the native call stack.
        const ConditionFrame = struct {
            begin: usize,
            end: usize,
            operator: enum { atom, or_, and_, not_, group } = .atom,
            split: usize = 0,
            left: ?bool = null,
            stage: enum { start, after_left, after_right, after_unary } = .start,
        };
        var frames: std.ArrayList(ConditionFrame) = .empty;
        defer frames.deinit(self.allocator);
        frames.append(self.allocator, .{ .begin = begin, .end = end }) catch return null;
        var value: ?bool = null;
        while (frames.items.len > 0) {
            const frame = &frames.items[frames.items.len - 1];
            if (frame.stage == .start) {
                if (self.topLevel(frame.begin, frame.end, "or")) |op| {
                    if (op == frame.begin or op + 1 >= frame.end) return null;
                    frame.operator = .or_;
                    frame.split = op;
                    frame.stage = .after_left;
                    frames.append(self.allocator, .{ .begin = frame.begin, .end = op }) catch return null;
                    continue;
                }
                if (self.topLevel(frame.begin, frame.end, "and")) |op| {
                    if (op == frame.begin or op + 1 >= frame.end) return null;
                    frame.operator = .and_;
                    frame.split = op;
                    frame.stage = .after_left;
                    frames.append(self.allocator, .{ .begin = frame.begin, .end = op }) catch return null;
                    continue;
                }
                if (self.membershipCondition(frame.begin, frame.end)) |membership| {
                    value = membership;
                    _ = frames.pop();
                    continue;
                }
                if (input.is(frame.begin, "not") or input.is(frame.begin, "!")) {
                    if (input.is(frame.begin, "!") and input.files.godot3) return null;
                    if (frame.end == frame.begin + 1) return null;
                    frame.operator = .not_;
                    frame.stage = .after_unary;
                    frames.append(self.allocator, .{ .begin = frame.begin + 1, .end = frame.end }) catch return null;
                    continue;
                }
                if (input.is(frame.begin, "(") and input.is(frame.end - 1, ")") and self.wrapped(frame.begin, frame.end)) {
                    frame.operator = .group;
                    frame.stage = .after_unary;
                    frames.append(self.allocator, .{ .begin = frame.begin + 1, .end = frame.end - 1 }) catch return null;
                    continue;
                }
                value = self.conditionAtom(frame.begin, frame.end);
                _ = frames.pop();
                continue;
            }
            switch (frame.stage) {
                .after_left => {
                    frame.left = value;
                    if (frame.operator == .or_ and value != null and value.?) {
                        _ = frames.pop();
                        continue;
                    }
                    if (frame.operator == .and_ and value != null and !value.?) {
                        _ = frames.pop();
                        continue;
                    }
                    frame.stage = .after_right;
                    frames.append(self.allocator, .{ .begin = frame.split + 1, .end = frame.end }) catch return null;
                    continue;
                },
                .after_right => {
                    const right = value orelse return null;
                    if (frame.operator == .and_ and !right) {
                        value = false;
                        _ = frames.pop();
                        continue;
                    }
                    if (frame.operator == .or_ and right) {
                        value = true;
                        _ = frames.pop();
                        continue;
                    }
                    const left = frame.left orelse return null;
                    value = if (frame.operator == .or_) left or right else left and right;
                    _ = frames.pop();
                },
                .after_unary => {
                    const child = value orelse return null;
                    value = if (frame.operator == .not_) !child else child;
                    _ = frames.pop();
                },
                .start => unreachable,
            }
        }
        return value;
    }

    fn conditionAtom(self: *const Walk, begin: usize, end: usize) ?bool {
        const input = self.input;
        if (input.is(begin, "true")) return if (end == begin + 1) true else null;
        if (input.is(begin, "false")) return if (end == begin + 1) false else null;
        // A lone name resolves through the provable scalar bindings of the
        // current walk: factory and chain locals, helper parameters, and
        // same-file constants or locals with a literal initializer.
        if (end == begin + 1 and input.tokens[begin].kind == .identifier) {
            if (self.scalarBinding(input.text(begin), begin)) |value| return switch (value) {
                .boolean => |flag| flag,
                .integer => |number| number != 0,
                .float => |number| number != 0,
                .string => |text| text.len != 0,
            };
        }
        if (self.literalTruth(begin, end)) |truth| return truth;
        return self.literalComparison(begin, end);
    }

    fn membershipCondition(self: *const Walk, begin: usize, end: usize) ?bool {
        const input = self.input;
        const operator = self.topLevel(begin, end, "in") orelse return null;
        if (operator == begin or operator + 1 >= end) return null;
        const negated = operator > begin and input.is(operator - 1, "not");
        const left_end = if (negated) operator - 1 else operator;
        const member = self.literalMember(begin, left_end, operator + 1, end) orelse return null;
        return if (negated) !member else member;
    }

    fn literalMember(self: *const Walk, left_begin: usize, left_end: usize, right_begin: usize, right_end: usize) ?bool {
        const input = self.input;
        if (input.is(right_begin, "{")) return self.literalDictionaryMember(left_begin, left_end, right_begin, right_end);
        if (right_end == right_begin + 1 and input.tokens[right_begin].kind == .string) {
            const right = (self.decodedString(right_begin) catch return null) orelse return null;
            defer self.allocator.free(right.text);
            if (self.stringOperand(left_begin, left_end)) |token| {
                const left = (self.decodedString(token) catch return null) orelse return null;
                defer self.allocator.free(left.text);
                return std.mem.indexOf(u16, right.slice(), left.slice()) != null;
            }
            return null;
        }
        if (right_end <= right_begin + 1 or !input.is(right_begin, "[") or !input.is(right_end - 1, "]")) return null;
        const segments = Segments{ .input = input, .begin = right_begin + 1, .end = right_end - 1 };
        var cursor = right_begin + 1;
        while (cursor < right_end - 1) {
            const bounds = segments.next(cursor) orelse return null;
            if (self.literalValuesEqual(left_begin, left_end, bounds.start, bounds.end)) |equal| {
                if (equal) return true;
            } else return null;
            cursor = bounds.end;
            if (cursor < right_end - 1) cursor += 1;
        }
        return false;
    }

    fn literalDictionaryMember(self: *const Walk, left_begin: usize, left_end: usize, right_begin: usize, right_end: usize) ?bool {
        const input = self.input;
        if (right_end <= right_begin + 1 or !input.is(right_begin, "{") or !input.is(right_end - 1, "}")) return null;
        const entries = Segments{ .input = input, .begin = right_begin + 1, .end = right_end - 1 };
        var cursor = right_begin + 1;
        while (cursor < right_end - 1) {
            const bounds = entries.next(cursor) orelse return null;
            const separator = self.topLevel(bounds.start, bounds.end, ":") orelse self.topLevel(bounds.start, bounds.end, "=") orelse return null;
            if (separator == bounds.start or separator + 1 >= bounds.end) return null;
            const key_matches = self.literalDictionaryKeyEqual(left_begin, left_end, bounds.start, separator);
            if (key_matches) |matches| {
                if (matches) return true;
            } else return null;
            cursor = bounds.end;
            if (cursor < right_end - 1) cursor += 1;
        }
        return false;
    }

    fn literalDictionaryKeyEqual(self: *const Walk, left_begin: usize, left_end: usize, key_begin: usize, key_end: usize) ?bool {
        const named_key = key_end == key_begin + 1 and
            self.input.tokens[key_begin].kind == .identifier and
            !self.input.is(key_begin, "true") and
            !self.input.is(key_begin, "false") and
            !self.input.is(key_begin, "null");
        if (named_key) {
            const token = self.stringOperand(left_begin, left_end) orelse return null;
            const left = (self.decodedString(token) catch return null) orelse return null;
            defer self.allocator.free(left.text);
            return std.mem.eql(u16, left.slice(), self.input.text(key_begin));
        }
        return self.literalValuesEqual(left_begin, left_end, key_begin, key_end);
    }

    fn literalValuesEqual(self: *const Walk, left_begin: usize, left_end: usize, right_begin: usize, right_end: usize) ?bool {
        if (self.stringOperand(left_begin, left_end)) |left_token| {
            const right_token = self.stringOperand(right_begin, right_end) orelse return null;
            const left = (self.decodedString(left_token) catch return null) orelse return null;
            defer self.allocator.free(left.text);
            const right = (self.decodedString(right_token) catch return null) orelse return null;
            defer self.allocator.free(right.text);
            return std.mem.eql(u16, left.slice(), right.slice());
        }
        const left = self.scalarExpression(left_begin, left_end) orelse return null;
        const right = self.scalarExpression(right_begin, right_end) orelse return null;
        return sameScalar(left, right);
    }

    /// Equality of two optional scalar values, used when several bindings of
    /// one name must agree before a condition is decided. Unlike a GDScript
    /// `==`, an integer and a float are distinct variants here, so an
    /// agreeing binding keeps its declared type.
    fn sameScalar(left: ?Value, right: ?Value) bool {
        const l = left orelse return right == null;
        const r = right orelse return false;
        return switch (l) {
            .boolean => |a| std.meta.activeTag(r) == .boolean and r.boolean == a,
            .integer => |a| std.meta.activeTag(r) == .integer and r.integer == a,
            .float => |a| std.meta.activeTag(r) == .float and r.float == a,
            .string => |a| std.meta.activeTag(r) == .string and std.mem.eql(u16, a, r.string),
        };
    }

    /// The provable scalar value of `name` at `index`. Factory and chain
    /// parameters and helper-call bindings are consulted first, innermost
    /// last; when both sources bind the name they must agree, otherwise the
    /// value is unknown. A bound name shadows a same-named constant, so the
    /// declaration is only read when no binding exists. A name without a
    /// binding falls back to the nearest same-file `const`/`var` declaration
    /// with a single literal initializer that is still in scope and never
    /// reassigned.
    fn scalarBinding(self: *const Walk, name: []const u16, index: usize) ?Value {
        var found: ?Value = null;
        var seen = false;
        var cursor = self.parameters.items.len;
        while (cursor > 0) {
            cursor -= 1;
            const parameter = self.parameters.items[cursor];
            if (!std.mem.eql(u16, parameter.name, name)) continue;
            found = parameter.scalar;
            seen = true;
            break;
        }
        cursor = self.input.bindings.len;
        while (cursor > 0) {
            cursor -= 1;
            const binding = self.input.bindings[cursor];
            if (!std.mem.eql(u16, self.input.text(binding.name), name)) continue;
            if (seen and !sameScalar(found, binding.value)) return null;
            found = binding.value;
            seen = true;
            break;
        }
        if (seen) return found;
        return self.declaredScalar(index);
    }

    /// The scalar value of the nearest visible `const`/`var` declaration of
    /// the identifier at `index`, when its initializer is one literal.
    fn declaredScalar(self: *const Walk, index: usize) ?Value {
        const input = self.input;
        if (index >= input.tokens.len or input.tokens[index].kind != .identifier) return null;
        const name = input.text(index);
        const found = self.nearestDeclaration(name, index) orelse return null;
        if (!self.visibleConstant(found.index, index)) return null;
        const declaration = found.index;
        const end = self.lineEnd(declaration);
        var value_start = declaration + 2;
        if (value_start < end and input.is(value_start, ":")) {
            value_start = self.typeEnd(value_start + 1, end) orelse return null;
        }
        if (value_start + 1 >= end or !(input.is(value_start, "=") or input.is(value_start, ":="))) return null;
        if (self.reassigned(name, value_start + 1)) return null;
        return literalValue(input, value_start + 1, end, self.allocator);
    }

    /// A single literal that is a provable scalar: a boolean, an unsigned or
    /// signed integer or float. Strings fold through `staticPathExpression`
    /// instead.
    fn literalValue(input: Input, begin: usize, end: usize, allocator: std.mem.Allocator) ?Value {
        if (end == begin + 1) {
            if (input.is(begin, "true")) return .{ .boolean = true };
            if (input.is(begin, "false")) return .{ .boolean = false };
            if (input.tokens[begin].kind != .number) return null;
            const spelling = input.text(begin);
            if (container_literal.integerLiteral(spelling, input.files.godot3)) |value| return .{ .integer = value };
            const value = container_literal.floatLiteral(allocator, spelling, input.files.godot3) orelse return null;
            return .{ .float = value };
        }
        if (end == begin + 2 and (input.is(begin, "-") or input.is(begin, "+")) and input.tokens[begin + 1].kind == .number) {
            const spelling = input.text(begin + 1);
            if (container_literal.integerLiteral(spelling, input.files.godot3)) |value| {
                if (!input.is(begin, "-")) return .{ .integer = value };
                if (value == std.math.minInt(i64)) return null;
                return .{ .integer = -value };
            }
            const value = container_literal.floatLiteral(allocator, spelling, input.files.godot3) orelse return null;
            return .{ .float = if (input.is(begin, "-")) -value else value };
        }
        return null;
    }

    /// A single literal or a name with a provable scalar binding, used to
    /// decide conditions and to carry values through a factory body.
    fn scalarExpression(self: *const Walk, begin: usize, end: usize) ?Value {
        const Task = union(enum) {
            eval: struct { start: usize, end: usize },
            apply: usize,
            unary: enum { bit_not, plus, minus },
        };
        var tasks: std.ArrayList(Task) = .empty;
        defer tasks.deinit(self.allocator);
        var values: std.ArrayList(Value) = .empty;
        defer values.deinit(self.allocator);
        tasks.append(self.allocator, .{ .eval = .{ .start = begin, .end = end } }) catch return null;
        while (tasks.pop()) |task| {
            switch (task) {
                .eval => |frame| {
                    if (frame.start >= frame.end) return null;
                    if (literalValue(self.input, frame.start, frame.end, self.allocator)) |value| {
                        values.append(self.allocator, value) catch return null;
                        continue;
                    }
                    if (self.stringLiteralValue(frame.start, frame.end)) |value| {
                        values.append(self.allocator, .{ .string = value }) catch return null;
                        continue;
                    }
                    if (frame.end == frame.start + 1 and self.input.tokens[frame.start].kind == .identifier) {
                        values.append(self.allocator, self.scalarBinding(self.input.text(frame.start), frame.start) orelse return null) catch return null;
                        continue;
                    }
                    var start = frame.start;
                    var stop = frame.end;
                    while (stop > start + 2 and self.input.is(start, "(") and self.input.is(stop - 1, ")") and self.wrapped(start, stop)) {
                        start += 1;
                        stop -= 1;
                    }
                    if (start >= stop) return null;
                    const has_unary_prefix = self.input.is(start, "~") or self.input.is(start, "+") or self.input.is(start, "-");
                    const operator_start = if (has_unary_prefix) start + 1 else start;
                    const addition = self.topLevel(operator_start, stop, "+");
                    const subtraction = self.topLevel(operator_start, stop, "-");
                    const additive = if (addition != null and subtraction != null)
                        @max(addition.?, subtraction.?)
                    else
                        addition orelse subtraction;
                    const bitwise_or = self.topLevel(operator_start, stop, "|");
                    const bitwise_xor = self.topLevel(operator_start, stop, "^");
                    const bitwise_and = self.topLevel(operator_start, stop, "&");
                    const left_shift = self.topLevel(operator_start, stop, "<<");
                    const right_shift = self.topLevel(operator_start, stop, ">>");
                    const multiplication = self.topLevel(operator_start, stop, "*");
                    const division = self.topLevel(operator_start, stop, "/");
                    const remainder = self.topLevel(operator_start, stop, "%");
                    const operator = bitwise_or orelse
                        bitwise_xor orelse
                        bitwise_and orelse
                        additive orelse
                        rightmostTwo(left_shift, right_shift) orelse
                        rightmost(multiplication, division, remainder);
                    if (operator) |index| {
                        if (index + 1 >= stop) return null;
                        tasks.append(self.allocator, .{ .apply = index }) catch return null;
                        tasks.append(self.allocator, .{ .eval = .{ .start = index + 1, .end = stop } }) catch return null;
                        tasks.append(self.allocator, .{ .eval = .{ .start = start, .end = index } }) catch return null;
                        continue;
                    }
                    if (self.input.is(start, "~") or self.input.is(start, "+") or self.input.is(start, "-")) {
                        if (start + 1 >= stop) return null;
                        const unary: Task = .{ .unary = if (self.input.is(start, "~")) .bit_not else if (self.input.is(start, "-")) .minus else .plus };
                        tasks.append(self.allocator, unary) catch return null;
                        tasks.append(self.allocator, .{ .eval = .{ .start = start + 1, .end = stop } }) catch return null;
                        continue;
                    }
                    return null;
                },
                .apply => |operator| {
                    const right = values.pop() orelse return null;
                    const left = values.pop() orelse return null;
                    const value = self.binaryScalar(left, right, operator) orelse return null;
                    values.append(self.allocator, value) catch return null;
                },
                .unary => |operator| {
                    const value = values.pop() orelse return null;
                    switch (value) {
                        .integer => |integer| switch (operator) {
                            .bit_not => values.append(self.allocator, .{ .integer = ~integer }) catch return null,
                            .plus => values.append(self.allocator, .{ .integer = integer }) catch return null,
                            .minus => values.append(self.allocator, .{ .integer = std.math.sub(i64, 0, integer) catch return null }) catch return null,
                        },
                        .float => |float| switch (operator) {
                            .bit_not => return null,
                            .plus => values.append(self.allocator, .{ .float = float }) catch return null,
                            .minus => values.append(self.allocator, .{ .float = -float }) catch return null,
                        },
                        .boolean, .string => return null,
                    }
                },
            }
        }
        return if (values.items.len == 1) values.items[0] else null;
    }

    fn binaryScalar(self: *const Walk, left: Value, right: Value, operator: usize) ?Value {
        const is_add = self.input.is(operator, "+");
        const is_subtract = self.input.is(operator, "-");
        const is_multiply = self.input.is(operator, "*");
        const is_divide = self.input.is(operator, "/");
        const is_remainder = self.input.is(operator, "%");
        const is_bitwise_or = self.input.is(operator, "|");
        const is_bitwise_xor = self.input.is(operator, "^");
        const is_bitwise_and = self.input.is(operator, "&");
        const is_left_shift = self.input.is(operator, "<<");
        const is_right_shift = self.input.is(operator, ">>");
        if (left == .integer and right == .integer) {
            const left_integer = left.integer;
            const right_integer = right.integer;
            if (is_add) return .{ .integer = std.math.add(i64, left_integer, right_integer) catch return null };
            if (is_subtract) return .{ .integer = std.math.sub(i64, left_integer, right_integer) catch return null };
            if (is_multiply) return .{ .integer = std.math.mul(i64, left_integer, right_integer) catch return null };
            if (is_divide) {
                if (right_integer == 0 or (left_integer == std.math.minInt(i64) and right_integer == -1)) return null;
                return .{ .integer = @divTrunc(left_integer, right_integer) };
            }
            if (is_remainder) {
                if (right_integer == 0 or (left_integer == std.math.minInt(i64) and right_integer == -1)) return null;
                return .{ .integer = @rem(left_integer, right_integer) };
            }
            if (is_bitwise_or) return .{ .integer = left_integer | right_integer };
            if (is_bitwise_xor) return .{ .integer = left_integer ^ right_integer };
            if (is_bitwise_and) return .{ .integer = left_integer & right_integer };
            if (is_left_shift or is_right_shift) {
                if (left_integer < 0 or right_integer < 0 or right_integer >= 64) return null;
                const shift: u6 = @intCast(right_integer);
                return .{ .integer = if (is_left_shift) left_integer << shift else left_integer >> shift };
            }
            return null;
        }
        const left_float: f64 = switch (left) {
            .integer => |value| @floatFromInt(value),
            .float => |value| value,
            else => return null,
        };
        const right_float: f64 = switch (right) {
            .integer => |value| @floatFromInt(value),
            .float => |value| value,
            else => return null,
        };
        if ((is_divide or is_remainder) and right_float == 0) return null;
        const result = if (is_add)
            left_float + right_float
        else if (is_subtract)
            left_float - right_float
        else if (is_multiply)
            left_float * right_float
        else if (is_divide)
            left_float / right_float
        else if (is_remainder)
            @rem(left_float, right_float)
        else
            return null;
        if (!std.math.isFinite(result)) return null;
        return .{ .float = result };
    }

    fn rightmostTwo(first: ?usize, second: ?usize) ?usize {
        return if (first) |left| if (second) |right| @max(left, right) else left else second;
    }

    fn rightmost(first: ?usize, second: ?usize, third: ?usize) ?usize {
        var result = first;
        if (second) |index| result = if (result) |current| @max(current, index) else index;
        if (third) |index| result = if (result) |current| @max(current, index) else index;
        return result;
    }

    const Numeric = union(enum) {
        integer: i64,
        float: f64,
    };

    const Comparison = enum {
        equal,
        unequal,
        less,
        less_equal,
        greater,
        greater_equal,

        fn holds(self: Comparison, left: anytype, right: @TypeOf(left)) bool {
            return switch (self) {
                .equal => left == right,
                .unequal => left != right,
                .less => left < right,
                .less_equal => left <= right,
                .greater => left > right,
                .greater_equal => left >= right,
            };
        }
    };

    fn comparisonOperator(self: *const Walk, index: usize) ?Comparison {
        const input = self.input;
        if (input.is(index, "==")) return .equal;
        if (input.is(index, "!=")) return .unequal;
        if (input.is(index, "<=")) return .less_equal;
        if (input.is(index, ">=")) return .greater_equal;
        if (input.is(index, "<")) return .less;
        if (input.is(index, ">")) return .greater;
        return null;
    }

    /// A signed integer or float literal, after stripping fully enclosing
    /// parentheses.
    const NumericLiteral = union(enum) { integer: i64, float: f64 };

    /// Parses one numeric literal once for both the truthiness and the
    /// comparison paths. The sign is folded into the value, so `-0` still
    /// counts as zero and `0x10` carries the value 16.
    fn numberOperand(self: *const Walk, begin: usize, end: usize) ?NumericLiteral {
        const input = self.input;
        var start = begin;
        var stop = end;
        while (stop > start + 2 and input.is(start, "(") and input.is(stop - 1, ")") and self.wrapped(start, stop)) {
            start += 1;
            stop -= 1;
        }
        var signed = false;
        var negative = false;
        if (stop > start + 1 and (input.is(start, "-") or input.is(start, "+"))) {
            signed = true;
            negative = input.is(start, "-");
            start += 1;
        }
        if (stop == start + 1 and input.tokens[start].kind == .identifier) {
            const value = self.scalarBinding(input.text(start), start) orelse return null;
            return switch (value) {
                .integer => |integer| blk: {
                    if (!negative) break :blk .{ .integer = integer };
                    break :blk .{ .integer = std.math.sub(i64, 0, integer) catch return null };
                },
                .float, .boolean, .string => null,
            };
        }
        if (stop != start + 1 or input.tokens[start].kind != .number) return null;
        const spelling = input.text(start);
        if (container_literal.integerLiteral(spelling, input.files.godot3)) |value| {
            if (!signed or !negative) return .{ .integer = value };
            if (value == std.math.minInt(i64)) return null;
            return .{ .integer = -value };
        }
        const value = container_literal.floatLiteral(self.allocator, spelling, input.files.godot3) orelse return null;
        return .{ .float = if (negative) -value else value };
    }

    /// A numeric operand of a comparison: a literal, or a lone name with a
    /// provable integer or float scalar binding.
    fn numericScalar(self: *const Walk, begin: usize, end: usize) ?Numeric {
        if (self.numberOperand(begin, end)) |number| return switch (number) {
            .integer => |value| .{ .integer = value },
            .float => |value| .{ .float = value },
        };
        if (self.scalarExpression(begin, end)) |value| return switch (value) {
            .integer => |number| .{ .integer = number },
            .float => |number| .{ .float = number },
            .boolean, .string => null,
        };
        if (end != begin + 1 or self.input.tokens[begin].kind != .identifier) return null;
        const value = self.scalarBinding(self.input.text(begin), begin) orelse return null;
        return switch (value) {
            .integer => |number| .{ .integer = number },
            .float => |number| .{ .float = number },
            .boolean, .string => null,
        };
    }

    /// Token index of a plain string literal, after stripping fully enclosing
    /// parentheses. Prefixed literals (`r`, `&`, `^`, `@`) span several tokens
    /// and stay undecided here.
    fn stringOperand(self: *const Walk, begin: usize, end: usize) ?usize {
        const input = self.input;
        var start = begin;
        var stop = end;
        while (stop > start + 2 and input.is(start, "(") and input.is(stop - 1, ")") and self.wrapped(start, stop)) {
            start += 1;
            stop -= 1;
        }
        if (stop != start + 1 or input.tokens[start].kind != .string) return null;
        return start;
    }

    fn stringLiteralValue(self: *const Walk, begin: usize, end: usize) ?[]const u16 {
        const index = self.stringOperand(begin, end) orelse return null;
        const token = self.input.tokens[index];
        const text = self.input.source[token.start..token.end];
        if (std.mem.indexOfScalar(u16, text, '\\') != null) return null;
        return text[1 .. text.len - 1];
    }

    fn decodedString(self: *const Walk, index: usize) std.mem.Allocator.Error!?container_literal.Decoded {
        return container_literal.decodeString(self.allocator, self.input.source, self.input.tokens[index], self.input.files.godot3);
    }

    /// Truthiness of a lone literal, matching the engine's `booleanize`:
    /// `null` and an empty string are false, a zero integer or float is false,
    /// and every other literal is true. Containers are not decided here, since
    /// the engine treats even empty ones as true.
    fn literalTruth(self: *const Walk, begin: usize, end: usize) ?bool {
        const input = self.input;
        if (end == begin + 1 and input.is(begin, "null")) return false;
        if (self.numberOperand(begin, end)) |value| return switch (value) {
            .integer => |number| number != 0,
            .float => |number| number != 0,
        };
        if (self.scalarExpression(begin, end)) |value| return switch (value) {
            .integer => |number| number != 0,
            .float => |number| number != 0,
            .boolean => |flag| flag,
            .string => |text| text.len != 0,
        };
        const token = self.stringOperand(begin, end) orelse return null;
        const decoded = (self.decodedString(token) catch return null) orelse return null;
        defer self.allocator.free(decoded.text);
        return decoded.length != 0;
    }

    /// Exact comparison of two numeric literals. Int/float pairs convert the
    /// integer to `f64` for the difference, which is always provable; equality
    /// is only claimed when the integer is exactly representable, since a
    /// rounded conversion could hide a difference. Strings compare after
    /// escape decoding and only for equality.
    fn literalComparison(self: *const Walk, begin: usize, end: usize) ?bool {
        const input = self.input;
        var operator: ?usize = null;
        var nesting: usize = 0;
        var index = begin;
        while (index < end) : (index += 1) {
            if (input.is(index, "(") or input.is(index, "[") or input.is(index, "{")) {
                nesting += 1;
                continue;
            }
            if (input.is(index, ")") or input.is(index, "]") or input.is(index, "}")) {
                if (nesting == 0) return null;
                nesting -= 1;
                continue;
            }
            if (nesting != 0 or self.comparisonOperator(index) == null) continue;
            if (operator != null) return null;
            operator = index;
        }
        const at = operator orelse return null;
        if (at == begin or at + 1 >= end) return null;
        const kind = self.comparisonOperator(at).?;
        if (kind == .equal or kind == .unequal) {
            // `null` only compares equal to another `null` literal here; a
            // comparison with another type stays undecided.
            const left_null = at == begin + 1 and input.is(begin, "null");
            const right_null = at + 2 == end and input.is(at + 1, "null");
            if (left_null and right_null) return kind == .equal;
        }
        if (self.numericScalar(begin, at)) |left| {
            const right = self.numericScalar(at + 1, end) orelse return null;
            return compareNumbers(left, right, kind);
        }
        if (kind != .equal and kind != .unequal) return null;
        if (self.stringOperand(begin, at)) |left_token| {
            if (self.stringOperand(at + 1, end)) |right_token| {
                const left = (self.decodedString(left_token) catch return null) orelse return null;
                defer self.allocator.free(left.text);
                const right = (self.decodedString(right_token) catch return null) orelse return null;
                defer self.allocator.free(right.text);
                const same = std.mem.eql(u16, left.slice(), right.slice());
                return if (kind == .equal) same else !same;
            }
        }
        const left = self.scalarExpression(begin, at) orelse return null;
        const right = self.scalarExpression(at + 1, end) orelse return null;
        const same = sameScalar(left, right);
        return if (kind == .equal) same else !same;
    }

    fn compareNumbers(left: Numeric, right: Numeric, operator: Comparison) ?bool {
        // 2^53 is the largest magnitude an integer keeps exactly as an f64.
        const exact: i64 = 1 << 53;
        return switch (left) {
            .integer => |l| switch (right) {
                .integer => |r| operator.holds(l, r),
                .float => |r| {
                    const converted: f64 = @floatFromInt(l);
                    if (converted != r or (l >= -exact and l <= exact)) return operator.holds(converted, r);
                    return null;
                },
            },
            .float => |l| switch (right) {
                .integer => |r| {
                    const converted: f64 = @floatFromInt(r);
                    if (l != converted or (r >= -exact and r <= exact)) return operator.holds(l, converted);
                    return null;
                },
                .float => |r| operator.holds(l, r),
            },
        };
    }

    /// A plain function header `func name(<params>):` or
    /// `func name(<params>) -> void:`. Parameters are validated separately by
    /// `factoryParameters`; this only checks the shape around them.
    fn plainHeader(self: *const Walk, start: usize, end: usize) bool {
        const input = self.input;
        if (start + 2 >= end or input.tokens[start + 1].kind != .identifier or !input.is(start + 2, "(")) return false;
        const close = self.matching(start + 2, end) orelse return false;
        if (close + 2 == end) return input.is(close + 1, ":");
        return close + 4 == end and input.is(close + 1, "->") and input.is(close + 2, "void") and input.is(close + 3, ":");
    }

    fn matching(self: *const Walk, open: usize, end: usize) ?usize {
        const input = self.input;
        if (!input.is(open, "(")) return null;
        var depth: usize = 0;
        var index = open;
        while (index < end) : (index += 1) {
            if (input.is(index, "(")) {
                depth += 1;
            } else if (input.is(index, ")")) {
                depth -= 1;
                if (depth == 0) return index;
            }
        }
        return null;
    }

    /// A factory header is `func name(<params>)` with an optional return
    /// annotation. Parameters accept a type annotation and trailing defaults.
    /// Other defaults stay unproven. A trailing rest parameter
    /// (`...name`) is legal when the language supports it; the returned
    /// bounds mark it so callers can bind the remaining arguments.
    fn factoryParameters(self: *const Walk, start: usize) ?Parameters {
        const input = self.input;
        const header_end = self.lineEnd(start);
        if (start + 2 >= header_end or input.tokens[start + 1].kind != .identifier) return null;
        const open = start + 2;
        const close = self.matching(open, header_end) orelse return null;
        if (input.is(close + 1, ":")) {
            if (close + 2 != header_end) return null;
        } else if (!input.is(close + 1, "->") or !input.is(header_end - 1, ":")) {
            return null;
        }
        const params = Segments{ .input = input, .begin = open + 1, .end = close };
        var cursor = open + 1;
        var optional = false;
        var rest: ?usize = null;
        while (cursor < close) {
            const bounds = params.next(cursor) orelse return null;
            if (input.is(bounds.start, "...")) {
                if (!input.files.rest_parameter or rest != null or bounds.start + 1 >= bounds.end) return null;
                if (input.tokens[bounds.start + 1].kind != .identifier) return null;
                // The rest parameter may be annotated but cannot have a
                // default; anything after the annotation stays unproven.
                if (bounds.start + 2 < bounds.end and
                    (!input.is(bounds.start + 2, ":") or self.typeEnd(bounds.start + 3, bounds.end) != bounds.end)) return null;
                rest = bounds.start;
                cursor = bounds.end;
                if (cursor < close) cursor += 1;
                continue;
            }
            if (rest != null) return null;
            if (input.tokens[bounds.start].kind != .identifier) return null;
            var after = bounds.start + 1;
            if (after < bounds.end and input.is(after, ":")) {
                after = self.typeEnd(after + 1, bounds.end) orelse return null;
            }
            const has_default = after < bounds.end;
            if (has_default and (!input.is(after, "=") or after + 1 >= bounds.end)) return null;
            if (optional and !has_default) return null;
            optional = optional or has_default;
            cursor = bounds.end;
            if (cursor < close) cursor += 1;
        }
        return .{ .bounds = .{ .start = open + 1, .end = close }, .rest = rest };
    }

    /// Evaluates an omitted parameter's default in the declaring file. A
    /// literal `null` or any default that is not a provable construction binds
    /// no constructor, which keeps the result conservative.
    fn defaultValue(self: *Walk, input: Input, bounds: receiver.Bounds, depth: usize) std.mem.Allocator.Error!?Expression {
        const default = self.defaultExpression(input, bounds) orelse return null;
        if (default.end == default.start + 1 and input.is(default.start, "null")) return null;
        // A class constant default such as `const WIDGET = preload(...).new()`
        // is a constant expression too: evaluate the construction at its
        // declaration instead of the bare name.
        if (default.end == default.start + 1 and input.tokens[default.start].kind == .identifier) {
            if (try self.constantConstruction(input, default.start, depth)) |constant| {
                return self.construction(constant.start, constant.end, depth + 1);
            }
        }
        const saved = self.input;
        // A default may itself call a factory, which appends its own
        // bindings. Keep a copy of the live bindings and restore them
        // afterwards so the enclosing factory still sees its parameters.
        const saved_parameters = try self.allocator.dupe(Parameter, self.parameters.items);
        self.input = input;
        defer {
            self.parameters.clearRetainingCapacity();
            self.parameters.appendSliceAssumeCapacity(saved_parameters);
            self.allocator.free(saved_parameters);
            self.input = saved;
        }
        // GDScript requires default values to be constant expressions, so they
        // must not see the caller's parameter bindings.
        self.parameters.clearRetainingCapacity();
        return self.construction(default.start, default.end, depth + 1);
    }

    /// Folds a scalar default in its declaring file without inheriting caller
    /// bindings. Defaults are constant expressions, so factory and helper
    /// parameters from an enclosing call must not affect their value.
    fn defaultScalar(self: *Walk, input: Input, bounds: receiver.Bounds) std.mem.Allocator.Error!?Value {
        const saved_input = self.input;
        const saved_parameter_count = self.parameters.items.len;
        var isolated_input = input;
        isolated_input.bindings = &.{};
        self.input = isolated_input;
        self.parameters.clearRetainingCapacity();
        defer {
            self.parameters.items.len = saved_parameter_count;
            self.input = saved_input;
        }
        if (self.scalarExpression(bounds.start, bounds.end)) |value| return value;
        return try self.scalarArgument(bounds.start, bounds.end, 0);
    }

    /// Bounds of a class-level `const NAME = <value>` declared before `index`
    /// in the same file and never reassigned. Function-local constants and
    /// constants declared later do not carry across scopes.
    fn constantConstruction(self: *Walk, input: Input, index: usize, depth: usize) std.mem.Allocator.Error!?receiver.Bounds {
        const tokens = input.tokens;
        if (depth >= self.token_budget) return null;
        if (tokens[index].kind != .identifier) return null;
        const name = input.text(index);
        const saved = self.input;
        self.input = input;
        defer self.input = saved;
        for (tokens, 0..) |_, declaration| {
            if (declaration >= index) break;
            if (!input.is(declaration, "const")) continue;
            if (declaration + 1 >= tokens.len or !std.mem.eql(u16, input.text(declaration + 1), name)) continue;
            if (!self.classLevel(declaration)) return null;
            const end = self.lineEnd(declaration);
            var value_start = declaration + 2;
            if (value_start < end and input.is(value_start, ":")) {
                value_start = self.typeEnd(value_start + 1, end) orelse return null;
            }
            if (value_start + 1 >= end or !input.is(value_start, "=")) return null;
            if (self.reassigned(name, value_start + 1)) return null;
            return .{ .start = value_start + 1, .end = end };
        }
        return null;
    }

    /// One argument collected by a rest parameter. The rest value is an array,
    /// so it stays provable only when the argument is a literal `null` or a
    /// provable construction; anything else leaves the factory unproven.
    fn restArgument(self: *Walk, caller: Input, arguments: Segments, index: usize, depth: usize) std.mem.Allocator.Error!bool {
        const argument = arguments.get(index) orelse return false;
        if (argument.end == argument.start + 1 and caller.is(argument.start, "null")) return true;
        return (try self.construction(argument.start, argument.end, depth + 1)) != null;
    }

    /// Folds a helper argument to a scalar the body can reuse: an integer or
    /// float literal, an integer constant, or a provable string expression.
    /// The string is owned by the walk allocator and lives as long as the
    /// binding.
    fn scalarArgument(self: *Walk, begin: usize, end: usize, depth: usize) std.mem.Allocator.Error!?Value {
        const input = self.input;
        if (end == begin + 1 and input.tokens[begin].kind == .number) {
            if (container_literal.integerLiteral(input.text(begin), input.files.godot3)) |value| return .{ .integer = value };
            if (container_literal.floatLiteral(self.allocator, input.text(begin), input.files.godot3)) |value| return .{ .float = value };
        }
        if (end == begin + 1 and input.tokens[begin].kind == .identifier) {
            if (try self.constantIntegerValue(begin)) |value| return .{ .integer = value };
        }
        if (try self.staticPathExpression(begin, end, depth + 1)) |value| return .{ .string = value };
        return null;
    }

    /// Returns a provable constructor expression together with the file that
    /// owns its token bounds. A factory may live in an inherited script, so
    /// the result can point at a different file than the caller.
    fn construction(self: *Walk, initial_begin: usize, initial_end: usize, depth: usize) std.mem.Allocator.Error!?Expression {
        const input = self.input;
        // A fully parenthesized expression constructs like its content, the
        // same folding rule `staticPathExpression` applies to path arguments.
        // Each layer consumes two source tokens, so the input bounds the loop.
        var begin = initial_begin;
        var end = initial_end;
        while (end > begin + 1 and input.is(begin, "(") and input.is(end - 1, ")") and self.wrapped(begin, end)) {
            begin += 1;
            end -= 1;
        }
        if (end == begin + 1 and input.tokens[begin].kind == .identifier) {
            var index = self.parameters.items.len;
            while (index > 0) {
                index -= 1;
                if (std.mem.eql(u16, self.parameters.items[index].name, input.text(begin))) return self.parameters.items[index].value;
            }
        }
        // `Type.new(...)` constructs the receiver's type. Arguments are not
        // evaluated, so any balanced argument list is accepted; the resolver
        // validates the type and its call signature separately.
        if (end >= begin + 5 and input.is(end - 1, ")")) {
            var index = begin;
            while (index + 2 < end) : (index += 1) {
                if (!input.is(index, ".") or !input.is(index + 1, "new") or !input.is(index + 2, "(")) continue;
                if (self.matching(index + 2, end) == end - 1) return .{ .file = input.file, .bounds = .{ .start = begin, .end = end } };
            }
        }
        // `preload("res://child.tscn").instantiate()` (Godot 4) and
        // `.instance()` (Godot 3) construct a scene root. Static
        // `load("res://child.tscn")` is accepted too; computed paths stay unproven.
        if (end == begin + 8 and (input.is(begin, "preload") or input.is(begin, "load")) and input.is(begin + 1, "(") and
            input.tokens[begin + 2].kind == .string and input.is(begin + 3, ")") and input.is(begin + 4, ".") and
            (input.is(begin + 5, "instantiate") or input.is(begin + 5, "instance")) and
            input.is(begin + 6, "(") and input.is(begin + 7, ")"))
        {
            return .{ .file = input.file, .bounds = .{ .start = begin, .end = end } };
        }
        const call = if (input.is(begin, "self") and input.is(begin + 1, ".")) begin + 2 else begin;
        if (!input.is(call + 1, "(")) return null;
        const close = self.matching(call + 1, end) orelse return null;
        if (close != end - 1) return null;
        const target = self.resolver.find(self.resolver.context, .{ .file = input.file, .index = call }) orelse return null;
        return self.followFactory(target, call, close, depth);
    }

    /// Follows a factory returning a constructed node. The factory may be
    /// declared in an inherited script: its header and body are read in that
    /// file, while arguments are evaluated in the caller and bound to the
    /// parameters. The body may bind locals from provable constructions before
    /// its single `return`; any other statement keeps the result unproven.
    fn followFactory(self: *Walk, target: Origin, call: usize, close: usize, depth: usize) std.mem.Allocator.Error!?Expression {
        const caller = self.input;
        const data = caller.files.get(caller.files.context, target.file) orelse return null;
        if (!try self.enter(target, depth)) return null;
        const target_input = Input{ .file = target.file, .source = data.source, .tokens = data.tokens, .files = caller.files, .bindings = caller.bindings };
        // The header and body are read in the target file, while the arguments
        // belong to the caller.
        const saved_input = self.input;
        defer self.input = saved_input;
        self.input = target_input;
        const header_end = self.lineEnd(target.index);
        const params = self.factoryParameters(target.index) orelse return null;
        const tokens = target_input.tokens;
        var statement_start = header_end;
        while (statement_start < tokens.len and tokens[statement_start].kind == .newline) : (statement_start += 1) {}
        if (statement_start >= tokens.len) return null;
        if (tokens[statement_start].indent <= tokens[target.index].indent) return null;
        const body_indent = tokens[statement_start].indent;
        const arguments = Segments{ .input = caller, .begin = call + 2, .end = close };
        const expected = Segments{ .input = target_input, .begin = params.bounds.start, .end = params.bounds.end };
        const declared = expected.count() orelse return null;
        // A rest parameter collects every remaining argument, so it does not
        // add one fixed slot.
        const parameter_total = if (params.rest != null) declared - 1 else declared;
        const argument_total = arguments.count() orelse return null;
        if (argument_total > parameter_total and params.rest == null) return null;
        // A callee never sees the caller's locals: argument expressions are
        // evaluated in the caller, then the bindings are replaced by the
        // callee's parameters and restored when the factory returns.
        const saved = try self.allocator.dupe(Parameter, self.parameters.items);
        defer {
            self.parameters.clearRetainingCapacity();
            self.parameters.appendSliceAssumeCapacity(saved);
            self.allocator.free(saved);
        }
        try self.parameters.ensureUnusedCapacity(self.allocator, parameter_total + 1);
        const values = try self.allocator.alloc(?Expression, parameter_total);
        defer self.allocator.free(values);
        // Scalar arguments are folded in the caller as well, so a `flag = false`
        // argument can decide an `if` in the factory body.
        const scalars = try self.allocator.alloc(?Value, parameter_total);
        defer self.allocator.free(scalars);
        // Argument expressions belong to the caller's file, so they are
        // evaluated there; parameter names come from the factory's header.
        self.input = caller;
        for (0..parameter_total) |index| {
            const declaration = expected.get(index) orelse return null;
            if (index >= argument_total) {
                // GDScript rejects a call that omits a parameter without a
                // default, so such a call is not a valid construction.
                const default = self.defaultExpression(target_input, declaration) orelse return null;
                values[index] = try self.defaultValue(target_input, declaration, depth);
                scalars[index] = try self.defaultScalar(target_input, default);
                continue;
            }
            const argument = arguments.get(index) orelse return null;
            const is_null = argument.end == argument.start + 1 and caller.is(argument.start, "null");
            const built = if (is_null) null else try self.construction(argument.start, argument.end, depth + 1);
            const scalar = self.scalarExpression(argument.start, argument.end);
            // A parameter that stands for a node needs a construction, but a
            // parameter only read by a condition (e.g. a `flag = false`
            // argument) is useful with a provable scalar alone.
            if (built == null and scalar == null and !is_null) return null;
            values[index] = built;
            scalars[index] = scalar;
        }
        if (params.rest != null) {
            // The rest parameter is an array of the extra arguments: it only
            // stays provable when every collected argument is a provable
            // construction (or a literal null).
            for (parameter_total..argument_total) |index| {
                if (!try self.restArgument(caller, arguments, index, depth)) return null;
            }
        }
        self.parameters.clearRetainingCapacity();
        if (params.rest) |rest| {
            try self.parameters.append(self.allocator, .{ .name = target_input.text(rest + 1), .value = null });
        }
        for (values, 0..) |value, index| {
            const declaration = expected.get(index) orelse return null;
            self.parameters.appendAssumeCapacity(.{ .name = target_input.text(declaration.start), .value = value, .scalar = scalars[index] });
        }
        self.input = target_input;
        var cursor = statement_start;
        var agreed: ?Expression = null;
        return switch (try self.factorySuite(&cursor, body_indent, depth, &agreed)) {
            .returned => agreed,
            .fell_through, .unproven => null,
        };
    }

    /// The outcome of one factory statement: `returned` marks a `return`,
    /// whose `value` is null when the returned expression is not a provable
    /// construction. A `var` initializer or a reassignment of a known local
    /// updates the parameter bindings and continues the suite.
    const Step = struct {
        returned: bool,
        value: ?Expression = null,
    };

    fn skipNewlines(self: *const Walk, cursor: *usize) void {
        const tokens = self.input.tokens;
        while (cursor.* < tokens.len and tokens[cursor.*].kind == .newline) cursor.* += 1;
    }

    /// Skips the lines of a block suite opened by a header at
    /// `header_indent`. Used for branches that provably cannot run and for the
    /// rest of a suite after a `return`, so the chain can resume at the next
    /// header of the same indent.
    fn skipSuite(self: *const Walk, cursor: *usize, header_indent: usize) void {
        const tokens = self.input.tokens;
        while (cursor.* < tokens.len and tokens[cursor.*].kind != .eof) {
            if (tokens[cursor.*].kind == .newline) {
                cursor.* += 1;
                continue;
            }
            if (tokens[cursor.*].indent <= header_indent) return;
            cursor.* = self.lineEnd(cursor.*);
        }
    }

    /// The outcome of walking one factory suite.
    const SuiteOutcome = enum {
        /// The suite certainly returns.
        returned,
        /// The suite may reach its end without returning.
        fell_through,
        /// A reachable statement could not be modeled.
        unproven,
    };

    const FactoryChain = struct {
        indent: usize,
        depth: usize,
        base: usize,
        merged: std.ArrayList(Parameter) = .empty,
        ready: bool = false,
        exhaustive: bool = false,
        taken: bool = false,
        falls_through: bool = false,
        first: bool = true,
        settles: bool = false,
    };

    const FactoryFrame = union(enum) {
        suite: struct { indent: usize, depth: usize },
        chain: FactoryChain,
    };

    /// Records `value` as the construction every returning path agrees on. An
    /// unprovable return value or a different construction fails.
    fn agree(agreed: *?Expression, value: ?Expression) bool {
        const expression = value orelse return false;
        if (agreed.*) |previous| return std.meta.eql(previous, expression);
        agreed.* = expression;
        return true;
    }

    /// The value a name has on the current path: its latest binding, or null
    /// when the path does not bind it to a constructor.
    fn effective(self: *const Walk, name: []const u16) ?Expression {
        var index = self.parameters.items.len;
        while (index > 0) {
            index -= 1;
            if (std.mem.eql(u16, self.parameters.items[index].name, name)) return self.parameters.items[index].value;
        }
        return null;
    }

    /// Merges the bindings of one path that continues past a chain. The first
    /// path seeds one entry per name visible before the chain; every later
    /// path keeps a value only when it matches, and clears it to unknown
    /// otherwise. Names declared inside the chain are dropped: they are out of
    /// scope after it.
    fn mergePath(self: *Walk, merged: *std.ArrayList(Parameter), ready: *bool, base: usize) std.mem.Allocator.Error!void {
        if (!ready.*) {
            var index: usize = 0;
            while (index < base) : (index += 1) {
                const name = self.parameters.items[index].name;
                var shadowed = false;
                for (self.parameters.items[index + 1 .. base]) |later| {
                    if (std.mem.eql(u16, later.name, name)) {
                        shadowed = true;
                        break;
                    }
                }
                if (shadowed) continue;
                try merged.append(self.allocator, .{ .name = name, .value = self.effective(name), .scalar = self.effectiveScalar(name) });
            }
            ready.* = true;
            return;
        }
        for (merged.items) |*entry| {
            const value = self.effective(entry.name);
            if (!std.meta.eql(entry.value, value)) entry.value = null;
            const scalar = self.effectiveScalar(entry.name);
            if (!sameScalar(entry.scalar, scalar)) entry.scalar = null;
        }
    }

    /// The scalar bound to a name on the current path, like `effective` for
    /// constructions.
    fn effectiveScalar(self: *const Walk, name: []const u16) ?Value {
        var index = self.parameters.items.len;
        while (index > 0) {
            index -= 1;
            if (std.mem.eql(u16, self.parameters.items[index].name, name)) return self.parameters.items[index].scalar;
        }
        return null;
    }

    /// Walks one suite of a factory body at `indent`. Every returned value is
    /// merged into `agreed`, which is shared by the whole factory walk: a
    /// construction returned by some branch but not all of them stays valid
    /// only when the paths that continue return the same construction later.
    fn factorySuite(self: *Walk, cursor: *usize, indent: usize, depth: usize, agreed: *?Expression) std.mem.Allocator.Error!SuiteOutcome {
        const input = self.input;
        const tokens = input.tokens;
        var frames: std.ArrayList(FactoryFrame) = .empty;
        defer {
            for (frames.items) |*frame| {
                if (frame.* == .chain) frame.chain.merged.deinit(self.allocator);
            }
            frames.deinit(self.allocator);
        }
        try frames.append(self.allocator, .{ .suite = .{ .indent = indent, .depth = depth } });
        var completed: ?SuiteOutcome = null;
        while (frames.items.len > 0) {
            const frame_index = frames.items.len - 1;
            self.skipNewlines(cursor);
            const has_line = cursor.* < tokens.len and tokens[cursor.*].kind != .eof;
            switch (frames.items[frame_index]) {
                .suite => |suite| {
                    if (suite.depth >= self.token_budget) return .unproven;
                    if (!has_line or tokens[cursor.*].indent != suite.indent) {
                        _ = frames.pop();
                        completed = .fell_through;
                        continue;
                    }
                    const line = cursor.*;
                    if (input.is(line, "if")) {
                        try frames.append(self.allocator, .{ .chain = .{
                            .indent = suite.indent,
                            .depth = suite.depth + 1,
                            .base = self.parameters.items.len,
                        } });
                        continue;
                    }
                    const end = self.lineEnd(line);
                    const step = try self.factoryStep(line, end, suite.depth) orelse return .unproven;
                    cursor.* = end;
                    if (step.returned) {
                        if (!agree(agreed, step.value)) return .unproven;
                        _ = frames.pop();
                        completed = .returned;
                    }
                },
                .chain => {
                    const chain = &frames.items[frame_index].chain;
                    if (completed) |outcome| {
                        self.skipSuite(cursor, chain.indent);
                        if (outcome == .fell_through) {
                            chain.falls_through = true;
                            try self.mergePath(&chain.merged, &chain.ready, chain.base);
                        }
                        if (chain.settles) chain.taken = true;
                        self.parameters.shrinkRetainingCapacity(chain.base);
                        completed = null;
                        continue;
                    }
                    if (!has_line or tokens[cursor.*].indent != chain.indent or
                        (!chain.first and !input.is(cursor.*, "elif") and !input.is(cursor.*, "else")))
                    {
                        if (!chain.exhaustive) try self.mergePath(&chain.merged, &chain.ready, chain.base);
                        if (chain.ready) try self.parameters.appendSlice(self.allocator, chain.merged.items);
                        const terminates = chain.exhaustive and !chain.falls_through;
                        chain.merged.deinit(self.allocator);
                        _ = frames.pop();
                        if (terminates) {
                            _ = frames.pop();
                            completed = .returned;
                        }
                        continue;
                    }
                    const header = cursor.*;
                    const end = self.lineEnd(header);
                    const colon = self.topLevel(header, end, ":") orelse return .unproven;
                    const otherwise = input.is(header, "else");
                    if (otherwise and colon != header + 1) return .unproven;
                    const truth = if (otherwise) null else self.conditionTruth(header + 1, colon);
                    const dead = chain.taken or (truth != null and !truth.?);
                    chain.settles = otherwise or (truth != null and truth.?);
                    chain.exhaustive = chain.exhaustive or chain.settles;
                    chain.first = false;
                    cursor.* = end;
                    if (colon + 1 < end) {
                        if (dead) continue;
                        const step = try self.factoryStep(colon + 1, end, chain.depth) orelse return .unproven;
                        if (step.returned and !agree(agreed, step.value)) return .unproven;
                        completed = if (step.returned) .returned else .fell_through;
                        continue;
                    }
                    self.skipNewlines(cursor);
                    if (cursor.* >= tokens.len or tokens[cursor.*].kind == .eof or tokens[cursor.*].indent <= chain.indent) return .unproven;
                    const suite_indent = tokens[cursor.*].indent;
                    if (dead) {
                        self.skipSuite(cursor, chain.indent);
                    } else {
                        try frames.append(self.allocator, .{ .suite = .{ .indent = suite_indent, .depth = chain.depth + 1 } });
                    }
                },
            }
        }
        return completed orelse .unproven;
    }

    /// Reads one factory statement. See `Step` for the outcome.
    fn factoryStep(self: *Walk, begin: usize, end: usize, depth: usize) std.mem.Allocator.Error!?Step {
        const input = self.input;
        const tokens = input.tokens;
        if (begin >= end) return null;
        if (input.is(begin, "return")) {
            if (begin + 1 >= end) return null;
            return .{ .returned = true, .value = try self.construction(begin + 1, end, depth + 1) };
        }
        if (input.is(begin, "var") and begin + 1 < end and tokens[begin + 1].kind == .identifier) {
            var value_start = begin + 2;
            // An explicit type annotation does not change the value; only the
            // initializer after `=` or `:=` is followed.
            if (value_start < end and input.is(value_start, ":")) {
                value_start = self.typeEnd(value_start + 1, end) orelse return null;
            }
            if (value_start + 1 >= end or !(input.is(value_start, "=") or input.is(value_start, ":="))) return null;
            const value = try self.construction(value_start + 1, end, depth + 1);
            const scalar = self.scalarExpression(value_start + 1, end);
            // A scalar-only local is still tracked: it can decide a later
            // condition even though it never stands for a node.
            if (value == null and scalar == null) return null;
            try self.parameters.append(self.allocator, .{ .name = input.text(begin + 1), .value = value, .scalar = scalar });
            return .{ .returned = false };
        }
        if (tokens[begin].kind == .identifier and input.is(begin + 1, "=") and begin + 2 < end) {
            // Reassigning a known local keeps its new value for the return; an
            // assignment to anything else (a member, a property) is not a
            // provable construction.
            var known = false;
            for (self.parameters.items) |parameter| {
                if (std.mem.eql(u16, parameter.name, input.text(begin))) {
                    known = true;
                    break;
                }
            }
            if (!known) return null;
            const value = try self.construction(begin + 2, end, depth + 1);
            const scalar = self.scalarExpression(begin + 2, end);
            if (value == null and scalar == null) return null;
            try self.parameters.append(self.allocator, .{ .name = input.text(begin), .value = value, .scalar = scalar });
            return .{ .returned = false };
        }
        return null;
    }

    /// The provable truth value of an `if`/`elif` header condition, or null
    /// when it is not decidable statically.
    fn headerTruth(self: *const Walk, begin: usize, colon: usize) ?bool {
        const input = self.input;
        if ((!input.is(begin, "if") and !input.is(begin, "elif")) or colon <= begin + 1) return null;
        return self.conditionTruth(begin + 1, colon);
    }

    const BodyTarget = struct { input: Input, start: usize };

    const BodyFrame = struct {
        target: BodyTarget,
        limit: ?usize,
        depth: usize,
        first: usize,
        cursor: usize,
        suites: std.ArrayList(Frame) = .empty,
        snapshots: std.heap.ArenaAllocator,
        unsettled: bool = false,
        close_inline_suite: bool = false,

        fn deinit(self: *BodyFrame, allocator: std.mem.Allocator) void {
            self.suites.deinit(allocator);
            self.snapshots.deinit();
            if (self.depth != 0) allocator.free(self.target.input.bindings);
        }
    };

    const BodyStep = union(enum) { done: bool, call: BodyTarget };

    fn pushBody(self: *Walk, bodies: *std.ArrayList(BodyFrame), active_bodies: *std.AutoHashMapUnmanaged(Origin, void), target: BodyTarget, limit: ?usize) std.mem.Allocator.Error!bool {
        const depth = bodies.items.len;
        const caller = self.input;
        self.input = target.input;
        defer self.input = caller;
        const header_end = self.lineEnd(target.start);
        var frame = BodyFrame{
            .target = target,
            .limit = limit,
            .depth = depth,
            .first = self.result.nodes.items.len,
            .cursor = header_end + 1,
            .snapshots = .init(self.allocator),
        };
        var pushed = false;
        defer if (!pushed) frame.deinit(self.allocator);
        if (depth >= self.token_budget or (limit == null and !self.plainHeader(target.start, header_end))) return false;
        const origin = Origin{ .file = target.input.file, .index = target.start };
        const active = try active_bodies.getOrPut(self.allocator, origin);
        if (active.found_existing) return false;
        try self.recordAncestor(origin, depth);
        try frame.suites.append(self.allocator, .{ .header_indent = target.input.tokens[target.start].indent });
        try bodies.append(self.allocator, frame);
        pushed = true;
        return true;
    }

    fn body(self: *Walk, start: usize, limit: usize) std.mem.Allocator.Error!bool {
        var bodies: std.ArrayList(BodyFrame) = .empty;
        defer {
            for (bodies.items) |*frame| frame.deinit(self.allocator);
            bodies.deinit(self.allocator);
        }
        var active_bodies: std.AutoHashMapUnmanaged(Origin, void) = .empty;
        defer active_bodies.deinit(self.allocator);
        const input = self.input;
        defer self.input = input;
        if (!try self.pushBody(&bodies, &active_bodies, .{ .input = input, .start = start }, limit)) return false;
        while (bodies.items.len != 0) {
            const frame = &bodies.items[bodies.items.len - 1];
            self.input = frame.target.input;
            switch (try self.advanceBody(frame)) {
                .done => |accepted| {
                    if (!accepted) return false;
                    _ = active_bodies.remove(.{ .file = self.input.file, .index = frame.target.start });
                    frame.deinit(self.allocator);
                    _ = bodies.pop();
                },
                .call => |target| if (!try self.pushBody(&bodies, &active_bodies, target, null)) return false,
            }
        }
        return true;
    }

    fn advanceBody(self: *Walk, state: *BodyFrame) std.mem.Allocator.Error!BodyStep {
        const input = state.target.input;
        const tokens = input.tokens;
        const start = state.target.start;
        const limit = state.limit;
        const depth = state.depth;
        const first = state.first;
        var cursor = state.cursor;
        // One frame per open suite, innermost last. A dead branch is skipped
        // line by line: `add_child` and renames mutate existing bindings in
        // place, so a provably unreachable statement cannot be replayed later.
        // A branch whose condition is undecidable is walked for the statements
        // inside it, but the chain is remembered as uncertain: a later
        // statement, or the body result, no longer trusts the attachment.
        const frames = &state.suites;
        // Set when a chain that may or may not have run is closed.
        var unsettled = state.unsettled;
        if (state.close_inline_suite) {
            unsettled = self.popFrame(frames) or unsettled;
            state.close_inline_suite = false;
        }
        while (cursor < tokens.len and tokens[cursor].kind != .eof) {
            if (tokens[cursor].kind == .newline) {
                cursor += 1;
                continue;
            }
            const begin = cursor;
            const indent = tokens[begin].indent;
            if (limit) |offset| if (tokens[begin].start > offset) return .{ .done = stopped(frames.*, unsettled, indent) };
            if (indent <= tokens[start].indent) return .{ .done = self.finish(frames, unsettled) and (limit != null or frames.items[0].suite_indent != 0) };
            // `elif`/`else` belong to the nearest open chain at their indent;
            // frames above it close, but the chain frame itself is reused.
            var sibling = false;
            if (input.is(begin, "elif") or input.is(begin, "else")) {
                while (frames.items.len > 1 and frames.items[frames.items.len - 1].header_indent > indent) unsettled = self.popFrame(frames) or unsettled;
                sibling = frames.items[frames.items.len - 1].conditional and !frames.items[frames.items.len - 1].matching and !frames.items[frames.items.len - 1].loop and frames.items[frames.items.len - 1].header_indent == indent;
            }
            if (!sibling) {
                while (frames.items.len > 1 and indent <= frames.items[frames.items.len - 1].header_indent) unsettled = self.popFrame(frames) or unsettled;
                const frame = &frames.items[frames.items.len - 1];
                if (frame.dead and indent > frame.header_indent) {
                    while (cursor < tokens.len and tokens[cursor].kind != .newline and tokens[cursor].kind != .eof) : (cursor += 1) {}
                    if (limit) |offset| if (tokens[cursor - 1].end >= offset) return .{ .done = stopped(frames.*, unsettled, indent) };
                    continue;
                }
                if (frame.suite_indent == 0) {
                    if (indent <= frame.header_indent) return .{ .done = false };
                    frame.suite_indent = indent;
                } else if (indent != frame.suite_indent) return .{ .done = false };
            } else {
                // A branch header is a line of the enclosing suite.
                if (frames.items[frames.items.len - 2].suite_indent != indent) return .{ .done = false };
            }
            while (cursor < tokens.len and tokens[cursor].kind != .newline and tokens[cursor].kind != .eof) : (cursor += 1) {}
            if (limit) |offset| if (tokens[cursor - 1].end >= offset) return .{ .done = stopped(frames.*, unsettled, indent) };
            if (input.is(begin, "match") and input.is(cursor - 1, ":")) {
                try frames.append(self.allocator, .{ .header_indent = indent, .conditional = true, .matching = true });
                continue;
            }
            if (try self.loopHeader(begin, cursor, frames, state.snapshots.allocator())) continue;
            if (try self.pattern(begin, cursor, frames)) |colon| {
                // A Godot 4 inline suite puts one statement after the pattern's
                // colon. It runs only when the branch can run; a dead branch's
                // statement is skipped exactly like the lines of its suite.
                if (colon + 1 < cursor) {
                    if (!frames.items[frames.items.len - 1].dead) {
                        var target: ?BodyTarget = null;
                        if (!try self.statement(colon + 1, cursor, first, depth, &target)) return .{ .done = false };
                        if (target) |callee| {
                            state.cursor = cursor;
                            state.unsettled = unsettled;
                            state.close_inline_suite = true;
                            return .{ .call = callee };
                        }
                        if (self.halted) {
                            self.halted = false;
                            return .{ .done = self.finish(frames, unsettled) };
                        }
                    }
                    // The inline branch has no suite, so it closes right away
                    // and the chain state carries over to the next pattern.
                    unsettled = self.popFrame(frames) or unsettled;
                }
                continue;
            }
            if (try self.branch(begin, cursor, frames)) continue;
            var target: ?BodyTarget = null;
            if (!try self.statement(begin, cursor, first, depth, &target)) return .{ .done = false };
            if (target) |callee| {
                state.cursor = cursor;
                state.unsettled = unsettled;
                return .{ .call = callee };
            }
            if (self.halted) {
                self.halted = false;
                return .{ .done = self.finish(frames, unsettled) };
            }
        }
        const top = frames.items[frames.items.len - 1];
        const awaiting_suite = top.suite_indent == 0 and top.conditional and !top.dead;
        if (awaiting_suite) return .{ .done = false };
        return .{ .done = self.finish(frames, unsettled) and (limit != null or frames.items[0].suite_indent != 0) };
    }

    /// Closes every open suite at the end of a walk, so a loop's stability is
    /// checked even when the input ends without a dedent.
    fn finish(self: *Walk, frames: *std.ArrayList(Frame), unsettled: bool) bool {
        var uncertain = unsettled;
        while (frames.items.len > 1) uncertain = self.popFrame(frames) or uncertain;
        return !uncertain and complete(frames.*);
    }

    /// Recognizes a block `for name in <iterable>:` or `while <condition>:`
    /// header and opens a loop frame. `while false:` is skipped as dead. The
    /// body is walked once; when it closes, the frame is settled only if that
    /// pass left the tracked graph unchanged, since another pass could then
    /// attach or rename the same nodes again.
    fn loopHeader(self: *Walk, begin: usize, end: usize, frames: *std.ArrayList(Frame), snapshots: std.mem.Allocator) std.mem.Allocator.Error!bool {
        const input = self.input;
        if (end < begin + 3 or !input.is(end - 1, ":")) return false;
        var dead = false;
        var iterable: ?receiver.Bounds = null;
        if (input.is(begin, "for")) {
            if (input.tokens[begin + 1].kind != .identifier) return false;
            var separator: ?usize = null;
            var depth: usize = 0;
            for (begin + 2..end - 1) |index| {
                if (input.is(index, "(") or input.is(index, "[") or input.is(index, "{")) {
                    depth += 1;
                } else if (input.is(index, ")") or input.is(index, "]") or input.is(index, "}")) {
                    if (depth == 0) return false;
                    depth -= 1;
                } else if (depth == 0 and input.is(index, "in")) {
                    if (separator != null) return false;
                    separator = index;
                }
            }
            if (depth != 0) return false;
            const in_index = separator orelse return false;
            if (in_index + 1 >= end - 1) return false;
            iterable = .{ .start = in_index + 1, .end = end - 1 };
        } else if (input.is(begin, "while")) {
            if (end == begin + 2) return false;
            if (self.conditionTruth(begin + 1, end - 1)) |truth| dead = !truth;
        } else return false;
        var range = self.rangeIterations(begin, end);
        if (range.kind == .unknown) {
            if (iterable) |bounds| range = self.arrayIterations(bounds);
        }
        if (range.kind == .zero) dead = true;
        const parameter_base = self.parameters.items.len;
        if (!dead and range.scalar != null and input.is(begin, "for")) {
            try self.parameters.append(self.allocator, .{
                .name = input.text(begin + 1),
                .value = null,
                .scalar = range.scalar,
            });
        }
        const snapshot = try snapshots.dupe(Node, self.result.nodes.items);
        try frames.append(self.allocator, .{
            .header_indent = input.tokens[begin].indent,
            .conditional = true,
            .loop = true,
            .single_pass = range.kind == .one,
            .trusted = true,
            .dead = dead,
            .snapshot = snapshot,
            .parameter_base = parameter_base,
        });
        return true;
    }

    const RangeIterations = enum { unknown, zero, one, many };
    const Range = struct { kind: RangeIterations = .unknown, scalar: ?Value = null };

    fn rangeIterations(self: *const Walk, begin: usize, end: usize) Range {
        const input = self.input;
        if (!input.is(begin, "for") or !input.is(begin + 2, "in") or
            !input.is(begin + 3, "range") or !input.is(begin + 4, "(") or !input.is(end - 1, ":")) return .{};
        const close = self.matching(begin + 4, end) orelse return .{};
        if (close != end - 2) return .{};
        const arguments = Segments{ .input = input, .begin = begin + 5, .end = close };
        const count = arguments.count() orelse return .{};
        if (count == 0 or count > 3) return .{};
        const first = arguments.get(0) orelse return .{};
        const first_value = self.numberOperand(first.start, first.end) orelse return .{};
        const start: i64 = switch (first_value) {
            .integer => |value| if (count == 1) 0 else value,
            .float => return .{},
        };
        const stop: i64 = if (count == 1) switch (first_value) {
            .integer => |value| value,
            .float => unreachable,
        } else blk: {
            const second = arguments.get(1) orelse return .{};
            break :blk switch (self.numberOperand(second.start, second.end) orelse return .{}) {
                .integer => |value| value,
                .float => return .{},
            };
        };
        const step: i64 = if (count < 3) 1 else blk: {
            const third = arguments.get(2) orelse return .{};
            break :blk switch (self.numberOperand(third.start, third.end) orelse return .{}) {
                .integer => |value| value,
                .float => return .{},
            };
        };
        if (step == 0) return .{};
        if ((step > 0 and start >= stop) or (step < 0 and start <= stop)) return .{ .kind = .zero };
        const next = std.math.add(i64, start, step) catch return .{ .kind = .many };
        if ((step > 0 and next >= stop) or (step < 0 and next <= stop)) return .{ .kind = .one, .scalar = .{ .integer = start } };
        return .{ .kind = .many };
    }

    fn arrayIterations(self: *const Walk, bounds: receiver.Bounds) Range {
        const input = self.input;
        if (bounds.end <= bounds.start + 1 or !input.is(bounds.start, "[") or !input.is(bounds.end - 1, "]") or
            !self.wrapped(bounds.start, bounds.end)) return .{};
        const elements = Segments{ .input = input, .begin = bounds.start + 1, .end = bounds.end - 1 };
        const count = elements.count() orelse return .{};
        if (count == 0) return .{ .kind = .zero };
        if (count == 1) {
            const element = elements.get(0) orelse return .{};
            return .{ .kind = .one, .scalar = self.scalarExpression(element.start, element.end) };
        }
        var cursor = elements.begin;
        var shared: ?Value = null;
        var index: usize = 0;
        while (cursor < elements.end) : (index += 1) {
            const element = elements.next(cursor) orelse return .{ .kind = .many };
            const value = self.scalarExpression(element.start, element.end) orelse return .{ .kind = .many };
            if (index == 0) {
                shared = value;
            } else if (!sameScalar(shared, value)) {
                return .{ .kind = .many };
            }
            cursor = element.end;
            if (cursor < elements.end) cursor += 1;
        }
        return .{ .kind = .many, .scalar = shared };
    }

    /// Classifies a line of a `match` suite. Every line at the pattern indent
    /// is a pattern header; the suite below it is walked like an `if` branch.
    /// A wildcard pattern (`_`, or Godot 4's `var name`) is the only provable
    /// catch-all, and a guard is decided when it is a literal condition.
    fn pattern(self: *Walk, begin: usize, end: usize, frames: *std.ArrayList(Frame)) std.mem.Allocator.Error!?usize {
        if (frames.items.len == 0) return null;
        const chain = &frames.items[frames.items.len - 1];
        if (!chain.matching or chain.header_indent >= self.input.tokens[begin].indent) return null;
        if (self.input.tokens[begin].indent != chain.suite_indent) return null;
        // The header ends at the first colon outside brackets, so dictionary and
        // slice colons in a pattern are not mistaken for it. Tokens after it
        // form an inline suite.
        var guard: ?receiver.Bounds = null;
        var pattern_end = end;
        var separator: ?usize = null;
        var depth: usize = 0;
        for (begin..end) |index| {
            if (self.input.is(index, "(") or self.input.is(index, "[") or self.input.is(index, "{")) {
                depth += 1;
                continue;
            }
            if (self.input.is(index, ")") or self.input.is(index, "]") or self.input.is(index, "}")) {
                if (depth > 0) depth -= 1;
                continue;
            }
            if (depth != 0) continue;
            // A `when` guard is evaluated only after its pattern matched, so its
            // bounds start after the pattern at the top level of the header.
            if (guard == null and self.input.is(index, "when")) {
                guard = .{ .start = index + 1, .end = end };
                pattern_end = index;
                continue;
            }
            if (self.input.is(index, ":")) {
                separator = index;
                break;
            }
        }
        const colon = separator orelse return null;
        if (guard) |bounds| {
            guard = .{ .start = bounds.start, .end = colon };
        } else {
            pattern_end = colon;
        }
        const guard_truth = if (guard) |bounds| self.conditionTruth(bounds.start, bounds.end) else null;
        // An earlier pattern may have matched unless every one is provably
        // false, so only a first wildcard branch is trusted.
        const trusted = chain.exhausted or chain.taken;
        const dead = chain.taken or guard_truth == false;
        const catch_all = self.catchAll(begin, pattern_end);
        // A wildcard without a guard always matches; a guarded one only when
        // the guard is provably true. An undecidable guard leaves the match
        // able to select an earlier pattern instead.
        const always = catch_all and guard_truth != false and (guard == null or guard_truth == true);
        if (!dead) {
            if (always and chain.exhausted) {
                chain.taken = true;
                chain.settled = true;
            }
            chain.exhausted = false;
        }
        // Read the chain state before appending: the append may move the
        // backing storage and invalidate `chain`.
        const settled = chain.settled;
        try frames.append(self.allocator, .{ .header_indent = self.input.tokens[begin].indent, .conditional = true, .dead = dead, .trusted = trusted, .settled = dead or (always and settled), .exhausted = dead });
        return colon;
    }

    /// Whether a pattern (already stripped of its guard) matches anything.
    /// Each top-level comma-separated alternative is checked alone: a wildcard
    /// inside a compound pattern such as `[_, name]` is not a catch-all.
    fn catchAll(self: *const Walk, begin: usize, end: usize) bool {
        if (begin >= end) return false;
        var segment = begin;
        var depth: usize = 0;
        var index = begin;
        while (index < end) : (index += 1) {
            if (self.input.is(index, "(") or self.input.is(index, "[") or self.input.is(index, "{")) {
                depth += 1;
                continue;
            }
            if (self.input.is(index, ")") or self.input.is(index, "]") or self.input.is(index, "}")) {
                if (depth > 0) depth -= 1;
                continue;
            }
            if (depth == 0 and self.input.is(index, ",")) {
                if (self.catchAllSegment(segment, index)) return true;
                segment = index + 1;
            }
        }
        return self.catchAllSegment(segment, end);
    }

    fn catchAllSegment(self: *const Walk, begin: usize, end: usize) bool {
        if (begin >= end) return false;
        // Godot 4 binds `var name` to anything, like `_`.
        if (self.input.is(begin, "var")) return end == begin + 2 and self.input.tokens[begin + 1].kind == .identifier;
        return end == begin + 1 and self.input.is(begin, "_");
    }

    /// Pops the innermost frame and reports whether it leaves the graph
    /// uncertain: a chain is settled once a branch is provably taken or every
    /// branch is provably false. A loop is settled only when its first pass
    /// left the tracked graph unchanged; a node created or renamed in the body
    /// could be reached again on a later pass, so the loop stays uncertain.
    fn popFrame(self: *Walk, frames: *std.ArrayList(Frame)) bool {
        const frame = frames.pop().?;
        if (frame.loop) self.parameters.shrinkRetainingCapacity(frame.parameter_base);
        if (frame.loop and !frame.dead) {
            if (frame.single_pass) return false;
            const nodes = self.result.nodes.items;
            if (nodes.len < frame.snapshot.len) return true;
            for (nodes[0..frame.snapshot.len], frame.snapshot) |node, before| {
                if (!Node.same(node, before)) return true;
            }
            // A fresh binding past the snapshot only matters when another
            // pass could attach it; a node detached or freed in the body is
            // already gone, so the loop is stable.
            return for (nodes[frame.snapshot.len..]) |node| {
                if (!node.destroyed and node.path != null) break true;
            } else false;
        }
        // A provably false while loop never runs, so it is as settled as a
        // dead if branch.
        if (frame.loop and frame.dead) return false;
        return frame.conditional and !frame.settled and !frame.exhausted;
    }

    /// Result of a walk that stopped at the query offset. A query inside a
    /// suite runs only when that suite runs, so it can trust the branch's
    /// attachments as long as no earlier sibling branch could have run
    /// instead. A query after a chain needs the chain to be settled.
    fn stopped(frames: std.ArrayList(Frame), unsettled: bool, indent: usize) bool {
        // An earlier chain that may or may not have run can leave the graph in
        // either state, so nothing after it is provable.
        if (unsettled) return false;
        if (frames.items.len > 1 and indent > frames.items[frames.items.len - 1].header_indent) {
            for (frames.items[1..]) |frame| {
                if (frame.conditional and !frame.trusted) return false;
            }
            return true;
        }
        return complete(frames);
    }

    /// Classifies a branch header (`if`, `elif`, `else`) and updates the open
    /// suite frames. Returns false when the line is not a branch header. The
    /// frame of an `if`/`elif`/`else` chain records whether every earlier
    /// branch is provably false (`exhausted`) or some branch was provably
    /// taken (`taken`), so a later suite is followed, skipped or kept
    /// conservative.
    fn branch(self: *Walk, begin: usize, end: usize, frames: *std.ArrayList(Frame)) std.mem.Allocator.Error!bool {
        const input = self.input;
        const is_if = input.is(begin, "if");
        const is_elif = input.is(begin, "elif");
        const is_else = input.is(begin, "else");
        if (!is_if and !is_elif and !is_else) return false;
        if (!input.is(end - 1, ":")) return false;
        if (is_if) {
            try frames.append(self.allocator, .{ .header_indent = input.tokens[begin].indent, .conditional = true });
        } else if (!frames.items[frames.items.len - 1].conditional) return false;
        const frame = &frames.items[frames.items.len - 1];
        frame.suite_indent = 0;
        // A query inside this branch can trust the graph when no earlier
        // sibling branch could have run instead (all are provably false) or
        // one is provably taken, which fixes the graph state.
        frame.trusted = frame.exhausted or frame.taken;
        if (is_else) {
            // `else` runs exactly when no earlier branch did. It is provably
            // taken only when every earlier branch is provably false, and it
            // is dead once some branch is provably taken.
            if (frame.taken) {
                frame.dead = true;
            } else if (frame.exhausted) {
                frame.exhausted = false;
                frame.taken = true;
                frame.settled = true;
                frame.dead = false;
            } else {
                frame.dead = false;
            }
            return true;
        }
        if (frame.taken) {
            // An earlier branch is provably taken.
            frame.dead = true;
        } else if (!frame.exhausted) {
            // An earlier branch may have run, so this one may or may not.
            frame.dead = false;
        } else {
            if (self.condition(begin, end)) |outcome| {
                switch (outcome) {
                    .proven_true => {
                        frame.exhausted = false;
                        frame.taken = true;
                        frame.settled = true;
                        frame.dead = false;
                    },
                    .proven_false => frame.dead = true,
                }
            } else {
                // The branch is walked, but it may or may not run.
                frame.exhausted = false;
                frame.dead = false;
            }
        }
        return true;
    }

    /// Whether every open chain is settled.
    fn complete(frames: std.ArrayList(Frame)) bool {
        for (frames.items) |frame| {
            if (frame.conditional and !frame.settled and !frame.exhausted) return false;
        }
        return true;
    }

    fn statement(self: *Walk, begin: usize, end: usize, first: usize, depth: usize, target: ?*?BodyTarget) std.mem.Allocator.Error!bool {
        const input = self.input;
        const tokens = input.tokens;
        const result = self.result;
        if (end == begin + 1 and input.is(begin, "pass")) return true;
        if (!input.files.godot3 and input.is(begin, "await") and end == begin + 6 and
            input.is(begin + 1, "get_tree") and input.is(begin + 2, "(") and
            (self.matching(begin + 2, end) orelse return false) == begin + 3 and
            input.is(begin + 4, ".") and (input.is(begin + 5, "process_frame") or input.is(begin + 5, "physics_frame")))
        {
            return true;
        }
        if (input.files.godot3 and input.is(begin, "yield") and end == begin + 8 and
            input.is(begin + 1, "(") and (self.matching(begin + 1, end) orelse return false) == end - 1 and
            input.is(begin + 2, "get_tree") and input.is(begin + 3, "(") and
            (self.matching(begin + 3, end) orelse return false) == begin + 4 and
            input.is(begin + 5, ",") and tokens[begin + 6].kind == .string)
        {
            const signal = (try self.decodedString(begin + 6)) orelse return false;
            defer self.allocator.free(signal.text);
            const value = signal.slice();
            if (std.mem.eql(u16, value, std.unicode.utf8ToUtf16LeStringLiteral("idle_frame")) or
                std.mem.eql(u16, value, std.unicode.utf8ToUtf16LeStringLiteral("physics_frame"))) return true;
        }
        // A constant declaration never changes the node graph. Its value is
        // re-checked by `constantPath` when a later path uses the name, so an
        // unprovable constant simply stays unusable instead of halting the walk.
        if (input.is(begin, "const") and begin + 1 < end and tokens[begin + 1].kind == .identifier) return true;
        // An unconditional return in a helper ends its body: later statements
        // at the same level are unreachable, so the caller's graph stays as
        // established up to here.
        if (depth != 0 and !self.member_mode and input.is(begin, "return")) {
            self.halted = true;
            return true;
        }
        if (input.is(begin, "var") and begin + 1 < end and tokens[begin + 1].kind == .identifier) {
            if (input.localOnly(result, first, depth, begin + 1) != null) return false;
            // Re-declaring a helper parameter shadows the caller's binding.
            for (input.bindings) |binding| {
                if (binding.depth == depth and std.mem.eql(u16, input.text(binding.name), input.text(begin + 1))) return false;
            }
            var after_name = begin + 2;
            var annotation: ?receiver.Bounds = null;
            if (after_name < end and input.is(after_name, ":")) {
                after_name += 1;
                const type_start = after_name;
                after_name = self.typeEnd(after_name, end) orelse return false;
                annotation = .{ .start = type_start, .end = after_name };
            }
            var alias_of: ?usize = null;
            var path: ?[]const u16 = null;
            var initializer: ?Expression = null;
            if (end != after_name) {
                if (!input.is(after_name, "=") and (annotation != null or !input.is(after_name, ":="))) return false;
                if (try self.nodePath(after_name + 1, end)) |found| {
                    path = found;
                } else if (annotation == null and end == after_name + 2 and tokens[after_name + 1].kind == .identifier) {
                    const binding = input.local(result, first, depth, after_name + 1) orelse return false;
                    const original = result.nodes.items[binding].alias_of orelse binding;
                    if (result.nodes.items[original].initializer != null) {
                        alias_of = original;
                    } else if (result.nodes.items[original].path_alias) {
                        path = result.nodes.items[original].path;
                    } else return false;
                } else if (try self.staticPathExpression(after_name + 1, end, depth + 1)) |folded| {
                    // A string expression bound to a local is not a node
                    // alias, but the declaration is modeled so later path
                    // arguments can fold it through `localPathValue`.
                    self.allocator.free(folded);
                } else if (self.scalarExpression(after_name + 1, end)) |_| {
                    // A scalar local never changes the node graph. Later range
                    // and condition checks re-read the declaration through
                    // `declaredScalar`, which stops folding once it is
                    // reassigned, so no node binding is recorded here.
                    return true;
                } else {
                    initializer = (try self.construction(after_name + 1, end, depth + 1)) orelse return false;
                }
            }
            try result.nodes.append(self.allocator, .{
                .variable = .{ .file = input.file, .index = begin + 1 },
                .initializer = initializer,
                .annotation = if (annotation) |bounds| Expression{ .file = input.file, .bounds = bounds } else null,
                .depth = depth,
                .alias_of = alias_of,
                .path = path,
                .path_alias = path != null,
            });
            if (self.member_mode) {
                try result.members.append(self.allocator, result.nodes.items.len - 1);
            }
            return true;
        }
        if (input.local(result, first, depth, begin)) |node_index| {
            const binding = result.nodes.items[node_index];
            if (input.is(begin + 1, "=")) {
                if (binding.alias_of != null or binding.initializer != null) return false;
                const node = &result.nodes.items[node_index];
                if (try self.nodePath(begin + 2, end)) |path| {
                    node.path = path;
                    node.path_alias = true;
                    return true;
                }
                // The variable no longer points at the aliased scene node; keep
                // the rest of the analysis precise only for a provable
                // constructor.
                const initializer = (try self.construction(begin + 2, end, depth + 1)) orelse return false;
                node.initializer = initializer;
                node.path = null;
                node.path_alias = false;
                return true;
            }
            // `child.name = <string expression>` or `child.set_name(<string
            // expression>)`. Godot 4's `&"..."` StringName prefix is one
            // extra token before the argument; the expression itself folds
            // like a path argument, so constant concatenation and `%`
            // formatting are provable too.
            const string_name = begin + 4 < end and input.is(begin + 4, "&") and !input.files.godot3;
            const name_assignment = input.is(begin + 2, "name") and input.is(begin + 3, "=");
            const name_call = input.is(begin + 2, "set_name") and input.is(begin + 3, "(") and input.is(end - 1, ")");
            var name_begin = begin + 4;
            var name_end = end;
            if (string_name) name_begin += 1;
            if (name_call) {
                name_end -= 1;
                if (name_end <= name_begin) return false;
            }
            if ((name_assignment or name_call) and input.is(begin + 1, ".")) {
                const folded = (try self.staticPathExpression(name_begin, name_end, depth + 1)) orelse return false;
                return self.renameNode(node_index, folded, name_call, name_assignment);
            }
            const deferred_call = input.is(begin + 2, "call_deferred");
            const deferred_property = input.is(begin + 2, "set_deferred");
            if (input.is(begin + 1, ".") and (deferred_call or deferred_property) and input.is(begin + 3, "(") and input.is(end - 1, ")")) {
                const close = self.matching(begin + 3, end) orelse return false;
                if (close != end - 1) return false;
                const args = Segments{ .input = input, .begin = begin + 4, .end = close };
                const argument_count = args.count() orelse return false;
                if (argument_count != 2 and !(deferred_call and argument_count == 3)) return false;
                const method_argument = args.get(0) orelse return false;
                const value_argument = args.get(1) orelse return false;
                const method = (try self.deferredName(method_argument)) orelse return false;
                defer self.allocator.free(method);
                const valid_method = if (deferred_call)
                    std.mem.eql(u16, method, std.unicode.utf8ToUtf16LeStringLiteral("set_name")) or
                        std.mem.eql(u16, method, std.unicode.utf8ToUtf16LeStringLiteral("reparent"))
                else
                    std.mem.eql(u16, method, std.unicode.utf8ToUtf16LeStringLiteral("name"));
                if (!valid_method) return false;
                // `child.call_deferred("reparent", parent)` is a deferred graph
                // mutation, not a rename: it keeps the child's name.
                if (deferred_call and std.mem.eql(u16, method, std.unicode.utf8ToUtf16LeStringLiteral("reparent"))) {
                    return self.deferredAttach(end, begin + 2, begin, &.{}, first, depth);
                }
                if (argument_count != 2) return false;
                const deferred_string_name = value_argument.start + 1 < value_argument.end and input.is(value_argument.start, "&") and !input.files.godot3;
                const value_start = value_argument.start + @intFromBool(deferred_string_name);
                const folded = (try self.staticPathExpression(value_start, value_argument.end, depth + 1)) orelse return false;
                return self.renameNode(node_index, folded, deferred_call, deferred_property);
            }
            // `child.reparent(new_parent)` keeps the child's own name and only
            // changes its parent path.
            if (input.is(begin + 1, ".") and input.is(begin + 2, "reparent")) {
                if (input.is(begin + 3, ".") and input.is(begin + 4, "call_deferred")) {
                    return self.methodDeferredReparent(end, begin + 4, begin + 2, node_index, first, depth);
                }
                return self.reparent(end, begin + 2, node_index, first, depth);
            }
            if (input.is(begin + 1, ".") and input.is(begin + 2, "add_sibling")) {
                if (input.files.godot3) return false;
                const path = result.nodes.items[result.nodes.items[node_index].alias_of orelse node_index].path orelse return false;
                const normalized = try normalizePath(self.allocator, path);
                defer self.allocator.free(normalized);
                const parent = parentPath(normalized);
                return self.attachSibling(end, begin + 2, parent, first, depth);
            }
            // `child.free()` destroys the node and its subtree immediately.
            // `queue_free()` is deferred to the end of the frame, so the node
            // may still exist afterwards; it stays unmodeled and keeps the
            // analysis conservative.
            if (input.is(begin + 1, ".") and input.is(begin + 2, "free") and begin + 5 == end and input.is(begin + 3, "(") and input.is(begin + 4, ")")) {
                return self.destroy(node_index);
            }
        }
        var call = begin;
        var parent: []const u16 = &.{};
        if (input.is(begin + 1, ".")) {
            if (input.is(begin, "self")) {
                call += 2;
            } else if (input.bindingPath(depth, begin)) |path| {
                parent = path;
                call += 2;
            } else if (input.local(result, first, depth, begin)) |node_index| {
                const original = result.nodes.items[node_index].alias_of orelse node_index;
                parent = result.nodes.items[original].path orelse return false;
                call += 2;
            }
        }
        // A literal parent expression such as `$Panel.add_child(child)`,
        // `get_node("Panel").add_child(child)` or Godot 4's
        // `%Unique.add_child(child)` supplies the parent path directly.
        if (input.is(call, "add_child") and input.is(call + 1, ".") and input.is(call + 2, "call_deferred")) {
            return self.methodDeferredAttach(call + 2, end, parent, first, depth);
        }
        if (input.is(call, "add_sibling")) {
            if (input.files.godot3) return false;
            const normalized = try normalizePath(self.allocator, parent);
            defer self.allocator.free(normalized);
            return self.attachSibling(end, call, parentPath(normalized), first, depth);
        }
        if (!input.is(call, "add_child")) {
            var dot = call;
            while (dot + 2 < end) : (dot += 1) {
                if (!input.is(dot, ".") or !(input.is(dot + 1, "add_child") or input.is(dot + 1, "add_sibling") or input.is(dot + 1, "call_deferred") or input.is(dot + 1, "remove_child")) or !input.is(dot + 2, "(")) continue;
                // Godot 4 also writes deferred child mutations as method calls:
                // `add_child.call_deferred(child)` or
                // `$Panel.remove_child.call_deferred(child)`. The receiver
                // before the method is the parent path, never the child.
                if (input.is(dot + 1, "call_deferred") and dot != call and
                    (input.is(dot - 1, "add_child") or input.is(dot - 1, "remove_child")))
                {
                    const deferred_parent = if (dot == call + 1) parent else (try self.nodePath(call, dot - 2)) orelse return false;
                    if (input.is(dot - 1, "add_child")) {
                        return self.methodDeferredAttach(dot + 1, end, deferred_parent, first, depth);
                    }
                    return self.methodDeferredDetach(dot + 1, end, deferred_parent, first, depth);
                }
                const close = self.matching(dot + 2, end) orelse return false;
                if (close != end - 1) return false;
                const receiver_path = (try self.nodePath(begin, dot)) orelse return false;
                if (input.is(dot + 1, "add_sibling")) {
                    if (input.files.godot3) return false;
                    const normalized = try normalizePath(self.allocator, receiver_path);
                    defer self.allocator.free(normalized);
                    const sibling_parent = parentPath(normalized);
                    return self.attachSibling(end, dot + 1, sibling_parent, first, depth);
                }
                parent = receiver_path;
                call = dot + 1;
                break;
            }
        }
        if (input.is(call, "remove_child")) return self.detach(end, call, parent, first, depth);
        if (input.is(call, "call_deferred")) return self.deferredAttach(end, call, begin, parent, first, depth);
        if (!input.is(call, "add_child")) return self.prepareHelper(call, end, parent, first, depth, target orelse return false);
        return self.attach(end, call, parent, first, depth);
    }

    fn renameNode(self: *Walk, binding_index: usize, folded: []const u16, name_call: bool, name_assignment: bool) std.mem.Allocator.Error!bool {
        const result = self.result;
        const node_index = result.nodes.items[binding_index].alias_of orelse binding_index;
        const node = &result.nodes.items[node_index];
        if (node.initializer == null or folded.len == 0 or
            std.mem.indexOfAny(u16, folded, &.{ '/', '\\', ':', '%', '.', '"', '\'', '@', '\n', '\r' }) != null)
        {
            self.allocator.free(folded);
            return false;
        }
        node.name = folded;
        node.calls_set_name = node.calls_set_name or name_call;
        node.name_intercepted = node.name_intercepted or name_assignment;
        if (node.path) |previous| {
            if (node.path_alias) return false;
            const parent = if (std.mem.lastIndexOfScalar(u16, previous, '/')) |slash| previous[0..slash] else previous[0..0];
            const separator: usize = if (parent.len == 0) 0 else 1;
            const renamed = try self.allocator.alloc(u16, parent.len + separator + folded.len);
            @memcpy(renamed[0..parent.len], parent);
            if (separator == 1) renamed[parent.len] = '/';
            @memcpy(renamed[parent.len + separator ..], folded);
            for (result.nodes.items, 0..) |other, other_index| {
                if (other_index == node_index) continue;
                const path = other.path orelse continue;
                if (std.mem.eql(u16, path, renamed)) return false;
                if (std.mem.startsWith(u16, path, previous) and (path.len == previous.len or path[previous.len] == '/')) return false;
            }
            node.path = renamed;
        }
        return true;
    }

    /// Follows an attachment helper such as
    /// `func build(child): add_child(child)`, including one inherited from a
    /// base script. Every argument must be a plain local node, a provable
    /// construction or a literal node path in the caller; it is bound to the
    /// helper parameter so the helper body sees it as its own local. A path
    /// argument can only serve as an attachment parent. Other argument
    /// expressions stay unproven.
    fn prepareHelper(self: *Walk, call: usize, end: usize, parent: []const u16, first: usize, depth: usize, prepared: *?BodyTarget) std.mem.Allocator.Error!bool {
        const caller = self.input;
        const result = self.result;
        if (parent.len != 0 or !caller.is(call + 1, "(")) return false;
        const close = self.matching(call + 1, end) orelse return false;
        if (close != end - 1) return false;
        const target = self.resolver.find(self.resolver.context, .{ .file = caller.file, .index = call }) orelse return false;
        const data = caller.files.get(caller.files.context, target.file) orelse return false;
        self.input = .{ .file = target.file, .source = data.source, .tokens = data.tokens, .files = caller.files };
        defer self.input = caller;
        const target_input = self.input;
        if (!self.plainHeader(target.index, self.lineEnd(target.index))) return false;
        const parameters = self.factoryParameters(target.index) orelse return false;
        const expected = Segments{ .input = self.input, .begin = parameters.bounds.start, .end = parameters.bounds.end };
        const declared = expected.count() orelse return false;
        const total = if (parameters.rest != null) declared - 1 else declared;
        const arguments = Segments{ .input = caller, .begin = call + 2, .end = close };
        const supplied = arguments.count() orelse return false;
        if (supplied > total and parameters.rest == null) return false;
        const bindings = try self.allocator.alloc(Binding, total);
        defer if (prepared.* == null) self.allocator.free(bindings);
        for (0..total) |index| {
            const declaration = expected.get(index) orelse return false;
            // Omitted trailing parameters follow the factory rules: a
            // provable default is bound like an argument, a literal null or
            // an unprovable default binds nothing, and a parameter without a
            // default leaves the helper unproven.
            if (index >= supplied) {
                const default = self.defaultExpression(self.input, declaration) orelse return false;
                bindings[index] = .{ .name = declaration.start, .depth = depth + 1 };
                if (try self.nodePath(default.start, default.end)) |path| {
                    bindings[index].path = path;
                    continue;
                }
                if (literalValue(self.input, default.start, default.end, self.allocator)) |value| {
                    bindings[index].value = value;
                    continue;
                }
                if (try self.defaultScalar(self.input, default)) |value| {
                    bindings[index].value = value;
                    continue;
                }
                if (try self.defaultValue(self.input, declaration, depth)) |initializer| {
                    try result.nodes.append(self.allocator, .{
                        .variable = .{ .file = target.file, .index = default.start },
                        .initializer = initializer,
                        .depth = depth + 1,
                    });
                    bindings[index].node = result.nodes.items.len - 1;
                }
                continue;
            }
            const argument = arguments.get(index) orelse return false;
            // A supplied argument is an expression of the caller, so its
            // constants, locals and formatting fold in the caller's file. The
            // helper body below runs in the declaring file again.
            self.input = caller;
            defer self.input = target_input;
            if (argument.end == argument.start + 1 and caller.tokens[argument.start].kind == .identifier) {
                if (caller.local(result, first, depth, argument.start)) |binding| {
                    bindings[index] = .{ .name = declaration.start, .depth = depth + 1, .node = result.nodes.items[binding].alias_of orelse binding };
                    continue;
                }
                if (caller.bindingPath(depth, argument.start)) |path| {
                    bindings[index] = .{ .name = declaration.start, .depth = depth + 1, .path = path };
                    continue;
                }
                if (caller.is(argument.start, "null")) {
                    bindings[index] = .{ .name = declaration.start, .depth = depth + 1 };
                    continue;
                }
            }
            // An inline constructor such as
            // `attach(preload("res://widget.gd").new())` binds a fresh node
            // instead of a named local. The argument tokens belong to the
            // caller, so the construction is evaluated there.
            if (try self.construction(argument.start, argument.end, depth + 1)) |initializer| {
                try result.nodes.append(self.allocator, .{
                    .variable = .{ .file = caller.file, .index = argument.start },
                    .initializer = initializer,
                    .depth = depth + 1,
                });
                bindings[index] = .{ .name = declaration.start, .depth = depth + 1, .node = result.nodes.items.len - 1 };
                continue;
            }
            // `attach_to($Panel, child)` binds `parent` to the existing scene
            // node at that path. It is not a new node, so it never enters the
            // dynamic graph; only `parent.add_child(...)` can use it.
            if (try self.nodePath(argument.start, argument.end)) |path| {
                bindings[index] = .{ .name = declaration.start, .depth = depth + 1, .path = path };
                continue;
            }
            // A scalar argument keeps its folded value so the body can use it
            // in a name or format. Anything else stays unproven.
            if (try self.scalarArgument(argument.start, argument.end, depth + 1)) |value| {
                bindings[index] = .{ .name = declaration.start, .depth = depth + 1, .value = value };
                continue;
            }
            // A boolean argument never stands for a node or a path, but it can
            // decide an `if` in the helper body, so it is bound on its own.
            if (self.scalarExpression(argument.start, argument.end)) |value| {
                bindings[index] = .{ .name = declaration.start, .depth = depth + 1, .value = value };
                continue;
            }
            return false;
        }
        if (parameters.rest != null) {
            // The rest array never stands for a single attachable node, so the
            // helper stays provable only when the collected arguments are
            // themselves provable; the parameter itself binds nothing.
            self.input = caller;
            for (total..supplied) |index| {
                if (!try self.restArgument(caller, arguments, index, depth)) return false;
            }
            self.input = target_input;
        }
        self.input.bindings = bindings;
        prepared.* = .{ .input = self.input, .start = target.index };
        return true;
    }

    fn attach(self: *Walk, end: usize, call: usize, parent: []const u16, first: usize, depth: usize) std.mem.Allocator.Error!bool {
        const input = self.input;
        const close = self.matching(call + 1, end) orelse return false;
        if (close != end - 1) return false;
        const args = Segments{ .input = input, .begin = call + 2, .end = close };
        const total = args.count() orelse return false;
        // `add_child(child)`, `add_child(child, readable)` and
        // `add_child(child, readable, internal)`. The readable flag must be a
        // literal boolean; the internal mode only reorders the child among
        // get_child/get_children results, which this graph does not model, so
        // a literal mode keeps the path provable and anything else stays
        // unproven.
        if (total < 1 or total > 3) return false;
        var force = false;
        var internal = false;
        if (total >= 2) {
            const readable = args.get(1) orelse return false;
            force = switch (self.scalarExpression(readable.start, readable.end) orelse return false) {
                .boolean => |value| value,
                else => return false,
            };
        }
        if (total == 3) {
            const internal_arg = args.get(2) orelse return false;
            internal = input.internalMode(internal_arg.start, internal_arg.end) orelse return false;
        }
        const child = args.get(0) orelse return false;
        const binding = try self.attachArgument(child.start, child.end, depth, first) orelse return false;
        return self.attachNode(binding, call, parent, force, internal);
    }

    fn attachSibling(self: *Walk, end: usize, call: usize, parent: []const u16, first: usize, depth: usize) std.mem.Allocator.Error!bool {
        const input = self.input;
        if (!input.is(call + 1, "(")) return false;
        const close = self.matching(call + 1, end) orelse return false;
        if (close != end - 1) return false;
        const args = Segments{ .input = input, .begin = call + 2, .end = close };
        const total = args.count() orelse return false;
        if (total < 1 or total > 2) return false;
        var force = false;
        if (total == 2) {
            const readable = args.get(1) orelse return false;
            force = switch (self.scalarExpression(readable.start, readable.end) orelse return false) {
                .boolean => |value| value,
                else => return false,
            };
        }
        const child = args.get(0) orelse return false;
        const binding = try self.attachArgument(child.start, child.end, depth, first) orelse return false;
        return self.attachNode(binding, call, parent, force, false);
    }

    /// Resolves the child argument of an attachment. A plain local already has
    /// a node entry; an inline construction such as
    /// `add_child(preload("res://widget.gd").new())` is proven here and
    /// appended as a fresh dynamic node. Anything else stays unproven.
    fn attachArgument(self: *Walk, begin: usize, end: usize, depth: usize, first: usize) std.mem.Allocator.Error!?usize {
        const input = self.input;
        const result = self.result;
        if (end == begin + 1 and input.tokens[begin].kind == .identifier) {
            return input.local(result, first, depth, begin);
        }
        const initializer = (try self.construction(begin, end, depth + 1)) orelse return null;
        try result.nodes.append(self.allocator, .{
            .variable = .{ .file = input.file, .index = begin },
            .initializer = initializer,
            .depth = depth,
        });
        return result.nodes.items.len - 1;
    }

    fn deferredName(self: *Walk, bounds: receiver.Bounds) std.mem.Allocator.Error!?[]const u16 {
        const input = self.input;
        var start = bounds.start;
        if (!input.files.godot3 and bounds.end == start + 2 and input.is(start, "&")) {
            if (input.tokens[start].end != input.tokens[start + 1].start) return null;
            start += 1;
        }
        if (bounds.end != start + 1 or input.tokens[start].kind != .string) return null;
        return self.quotedPath(input.text(start));
    }

    fn deferredAttach(self: *Walk, end: usize, call: usize, dispatch: usize, parent: []const u16, first: usize, depth: usize) std.mem.Allocator.Error!bool {
        const input = self.input;
        if (!input.is(call + 1, "(")) return false;
        const close = self.matching(call + 1, end) orelse return false;
        if (close != end - 1) return false;
        const arguments = Segments{ .input = input, .begin = call + 2, .end = close };
        const method_argument = arguments.get(0) orelse return false;
        if (method_argument.end == close) return false;
        const method = (try self.deferredName(method_argument)) orelse return false;
        defer self.allocator.free(method);
        const args_start = method_argument.end + 1;
        if (std.mem.eql(u16, method, std.unicode.utf8ToUtf16LeStringLiteral("reparent"))) {
            if (input.files.godot3) return false;
            const args = Segments{ .input = input, .begin = args_start, .end = close };
            const total = args.count() orelse return false;
            if (total != 1 and total != 2) return false;
            if (!try self.validReparentFlag(args, total)) return false;
            const new_parent = args.get(0) orelse return false;
            const child = input.localOnly(self.result, first, depth, dispatch) orelse return false;
            return self.reparentTo(new_parent, call, child, first, depth);
        }
        if (std.mem.eql(u16, method, std.unicode.utf8ToUtf16LeStringLiteral("remove_child"))) {
            return self.detachArguments(close, call, parent, first, depth, args_start);
        }
        if (!std.mem.eql(u16, method, std.unicode.utf8ToUtf16LeStringLiteral("add_child"))) return false;
        return self.deferredArguments(call, close, args_start, parent, first, depth);
    }

    /// `add_child.call_deferred(child)` and its literal readable-name flag
    /// share the argument rules of `call_deferred("add_child", ...)`.
    fn methodDeferredAttach(self: *Walk, call: usize, end: usize, parent: []const u16, first: usize, depth: usize) std.mem.Allocator.Error!bool {
        const input = self.input;
        if (!input.is(call + 1, "(")) return false;
        const close = self.matching(call + 1, end) orelse return false;
        if (close != end - 1) return false;
        return self.deferredArguments(call, close, call + 2, parent, first, depth);
    }

    fn methodDeferredDetach(self: *Walk, call: usize, end: usize, parent: []const u16, first: usize, depth: usize) std.mem.Allocator.Error!bool {
        const input = self.input;
        if (!input.is(call + 1, "(")) return false;
        const close = self.matching(call + 1, end) orelse return false;
        if (close != end - 1) return false;
        return self.detachArguments(close, call, parent, first, depth, call + 2);
    }

    fn deferredArguments(self: *Walk, call: usize, close: usize, args_start: usize, parent: []const u16, first: usize, depth: usize) std.mem.Allocator.Error!bool {
        const input = self.input;
        const args = Segments{ .input = input, .begin = args_start, .end = close };
        const total = args.count() orelse return false;
        if (total < 1 or total > 3) return false;
        var force = false;
        var internal = false;
        if (total >= 2) {
            const readable = args.get(1) orelse return false;
            force = switch (self.scalarExpression(readable.start, readable.end) orelse return false) {
                .boolean => |value| value,
                else => return false,
            };
        }
        if (total == 3) {
            const internal_arg = args.get(2) orelse return false;
            internal = input.internalMode(internal_arg.start, internal_arg.end) orelse return false;
        }
        const child = args.get(0) orelse return false;
        const binding = try self.attachArgument(child.start, child.end, depth, first) orelse return false;
        return self.attachNode(binding, call, parent, force, internal);
    }

    /// Attaches a child at `parent`. With `force_readable_name` the engine's
    /// `_generate_serial_child_name` picks a deterministic `Name`, `Name2`,
    /// `Name3` … suffix on collision, so the resulting path is still provable
    /// once the workspace index knows the existing scene children. Without it
    /// a collision gets the global `@Name@N` counter, which is not statically
    /// known, so the attachment stays unproven.
    fn attachNode(self: *Walk, binding: usize, call: usize, parent: []const u16, force_readable_name: bool, internal: bool) std.mem.Allocator.Error!bool {
        const result = self.result;
        result.touched = true;
        // An inline construction has no name of its own: the attachment never
        // becomes a path unless the script named it first, so the entry is
        // dropped again and the call stays unproven.
        const disposable = binding + 1 == result.nodes.items.len and result.nodes.items[binding].path == null;
        defer if (disposable and result.nodes.items[binding].path == null) result.nodes.shrinkRetainingCapacity(binding);
        // Direct and deferred add_child calls keep the
        // explicit name when it is unique; a path collision is rejected below.
        // An internal child is still reachable by name through get_node and
        // `$`, since Node keeps every child in its name table; only
        // get_child/get_children skip it, and this graph has no child order.
        const child = result.nodes.items[binding].alias_of orelse binding;
        const name = result.nodes.items[child].name orelse return false;
        if (result.nodes.items[child].destroyed or result.nodes.items[child].path != null) return false;
        // The final readable suffix needs the merged scene graph; the
        // workspace index applies it after this analysis.
        result.nodes.items[child].readable_name = force_readable_name;
        result.nodes.items[child].internal = internal;
        result.nodes.items[child].parent = try self.parentBinding(parent);
        result.nodes.items[child].path = if (parent.len == 0)
            name
        else
            try self.joinPath(parent, name);
        try self.restoreSubtree(child);
        // The variable now names the attached node rather than the aliased
        // scene node, so it must appear in the dynamic graph.
        result.nodes.items[child].path_alias = false;
        try result.calls.append(self.allocator, .{ .file = self.input.file, .index = call });
        return true;
    }

    fn parentBinding(self: *Walk, path: []const u16) std.mem.Allocator.Error!?usize {
        if (path.len == 0) return null;
        const wanted = try normalizePath(self.allocator, path);
        defer self.allocator.free(wanted);
        for (self.result.nodes.items, 0..) |node, index| {
            const own = node.path orelse continue;
            if (node.alias_of != null or node.path_alias) continue;
            const normalized = try normalizePath(self.allocator, own);
            defer self.allocator.free(normalized);
            if (std.mem.eql(u16, normalized, wanted)) return index;
        }
        return null;
    }

    fn joinPath(self: *Walk, parent: []const u16, name: []const u16) std.mem.Allocator.Error![]const u16 {
        const path = try self.allocator.alloc(u16, parent.len + name.len + 1);
        @memcpy(path[0..parent.len], parent);
        path[parent.len] = '/';
        @memcpy(path[parent.len + 1 ..], name);
        return path;
    }

    fn restoreSubtree(self: *Walk, root: usize) std.mem.Allocator.Error!void {
        const nodes = self.result.nodes.items;
        var remaining = nodes.len;
        while (remaining > 0) : (remaining -= 1) {
            var changed = false;
            for (nodes, 0..) |node, index| {
                if (index == root or node.destroyed or node.path != null or node.path_alias or node.readable_name) continue;
                const parent_index = node.parent orelse continue;
                if (parent_index >= nodes.len) continue;
                const parent = nodes[parent_index];
                if (parent.destroyed or parent.readable_name) continue;
                const parent_path = parent.path orelse continue;
                const name = node.name orelse continue;
                self.result.nodes.items[index].path = try self.joinPath(parent_path, name);
                changed = true;
            }
            if (!changed) break;
        }
    }

    /// `remove_child(child)`, `child.remove_child(grandchild)` and the
    /// deferred `call_deferred("remove_child", child)` form detach a node from
    /// the tracked tree. The binding keeps its identity, so it can be attached
    /// again under the same name; only the path of the node and its attached
    /// descendants is cleared. A `$Path` receiver must name the current parent.
    fn detach(self: *Walk, end: usize, call: usize, parent: []const u16, first: usize, depth: usize) std.mem.Allocator.Error!bool {
        const input = self.input;
        if (!input.is(call + 1, "(")) return false;
        const close = self.matching(call + 1, end) orelse return false;
        if (close != end - 1) return false;
        return self.detachArguments(close, call, parent, first, depth, call + 2);
    }

    fn detachArguments(self: *Walk, close: usize, call: usize, parent: []const u16, first: usize, depth: usize, args_start: usize) std.mem.Allocator.Error!bool {
        const input = self.input;
        const result = self.result;
        const args = Segments{ .input = input, .begin = args_start, .end = close };
        if ((args.count() orelse return false) != 1) return false;
        const argument = args.get(0) orelse return false;
        const binding = input.localOnly(result, first, depth, argument.start) orelse {
            // An inline construction was never attached under a provable path.
            return false;
        };
        if (argument.end != argument.start + 1) return false;
        const child = result.nodes.items[binding].alias_of orelse binding;
        const path = result.nodes.items[child].path orelse return false;
        if (result.nodes.items[child].path_alias) return false;
        if (parent.len != 0) {
            const normalized = try normalizePath(self.allocator, path);
            const wanted = try normalizePath(self.allocator, parent);
            const current_parent = if (std.mem.lastIndexOfScalar(u16, normalized, '/')) |slash| normalized[0..slash] else normalized[0..0];
            // `remove_child` returns an error for a node that is not a child of
            // the receiver, so a different parent leaves the graph unchanged.
            const same_parent = std.mem.eql(u16, current_parent, wanted);
            self.allocator.free(normalized);
            self.allocator.free(wanted);
            if (!same_parent) return true;
        }
        result.nodes.items[child].parent = null;
        self.forgetSubtree(child, path);
        try result.calls.append(self.allocator, .{ .file = input.file, .index = call });
        return true;
    }

    /// Clears the proven path of `root` and of every node attached below it.
    /// The bindings stay usable for a later `add_child`.
    fn forgetSubtree(self: *Walk, root: usize, path: []const u16) void {
        for (self.result.nodes.items, 0..) |*node, index| {
            const own = node.path orelse continue;
            const inside = std.mem.startsWith(u16, own, path) and (own.len == path.len or own[path.len] == '/');
            if (index != root and !inside) continue;
            node.path = null;
            node.path_alias = false;
        }
    }

    /// `child.free()`: the node and every attached descendant are gone, so
    /// their bindings never produce a path again.
    fn destroy(self: *Walk, binding: usize) std.mem.Allocator.Error!bool {
        const result = self.result;
        const root = result.nodes.items[binding].alias_of orelse binding;
        if (result.nodes.items[root].path_alias) return false;
        const path = result.nodes.items[root].path;
        for (result.nodes.items, 0..) |*node, index| {
            var ancestor = node.parent;
            var is_descendant = false;
            var remaining = result.nodes.items.len;
            while (ancestor) |parent| : (remaining -= 1) {
                if (parent == root) {
                    is_descendant = true;
                    break;
                }
                if (remaining == 0 or parent >= result.nodes.items.len) break;
                ancestor = result.nodes.items[parent].parent;
            }
            if (index == root or is_descendant) node.destroyed = true;
        }
        if (path) |value| self.forgetSubtree(root, value);
        return true;
    }

    /// Godot 4's `child.reparent(new_parent)` / `child.reparent(new_parent,
    /// keep_global_transform)`: the attached child keeps its own name and only
    /// its parent path changes, so `$Panel/Name` stays provable after the call.
    /// The child must already be attached by this walk and the new parent must
    /// be a provable path; the node itself and its earlier attached
    /// descendants are moved together. Godot 3 has no `reparent`, so it stays
    /// unproven there.
    fn reparent(self: *Walk, end: usize, call: usize, child_index: usize, first: usize, depth: usize) std.mem.Allocator.Error!bool {
        const input = self.input;
        if (input.files.godot3) return false;
        if (!input.is(call + 1, "(")) return false;
        const close = self.matching(call + 1, end) orelse return false;
        if (close != end - 1) return false;
        const args = Segments{ .input = input, .begin = call + 2, .end = close };
        const total = args.count() orelse return false;
        if (total != 1 and total != 2) return false;
        if (!try self.validReparentFlag(args, total)) return false;
        const parent = args.get(0) orelse return false;
        return self.reparentTo(parent, call, child_index, first, depth);
    }

    fn methodDeferredReparent(self: *Walk, end: usize, call: usize, reparent_call: usize, child_index: usize, first: usize, depth: usize) std.mem.Allocator.Error!bool {
        const input = self.input;
        if (input.files.godot3 or !input.is(call + 1, "(")) return false;
        const close = self.matching(call + 1, end) orelse return false;
        if (close != end - 1) return false;
        const args = Segments{ .input = input, .begin = call + 2, .end = close };
        const total = args.count() orelse return false;
        if (total != 1 and total != 2) return false;
        if (!try self.validReparentFlag(args, total)) return false;
        const parent = args.get(0) orelse return false;
        return self.reparentTo(parent, reparent_call, child_index, first, depth);
    }

    fn validReparentFlag(self: *const Walk, args: Segments, total: usize) std.mem.Allocator.Error!bool {
        if (total == 1) return true;
        // `keep_global_transform` only moves the transform, never the path.
        const flag = args.get(1) orelse return false;
        return switch (self.scalarExpression(flag.start, flag.end) orelse return false) {
            .boolean => true,
            else => false,
        };
    }

    fn reparentTo(self: *Walk, parent: receiver.Bounds, call: usize, child_index: usize, first: usize, depth: usize) std.mem.Allocator.Error!bool {
        const input = self.input;
        const result = self.result;
        const child = result.nodes.items[child_index].alias_of orelse child_index;
        const node = &result.nodes.items[child];
        const previous_raw = node.path orelse return false;
        if (node.path_alias) return false;
        // An unnamed node keeps the engine's auto-generated name, which is not
        // statically known; only a node the script named can move provably.
        const name = node.name orelse return false;
        // A readable name gets its serial suffix from the merged scene graph,
        // so the final path is not known here.
        if (node.readable_name) return false;
        const previous = try normalizePath(self.allocator, previous_raw);
        const target_raw = try self.reparentParent(parent.start, parent.end, first, depth) orelse return false;
        const target = try normalizePath(self.allocator, target_raw);
        // `%Unique` resolves against the scene owner, so a prefix comparison
        // on the raw text would be a guess.
        if (std.mem.indexOfScalar(u16, previous, '%') != null or std.mem.indexOfScalar(u16, target, '%') != null) return false;
        // `Node::reparent` fails when the new parent is the node itself or one
        // of its descendants, and returns without moving when it is unchanged.
        if (std.mem.startsWith(u16, target, previous) and (target.len == previous.len or target[previous.len] == '/')) return false;
        if (std.mem.eql(u16, target, previous[0..if (std.mem.lastIndexOfScalar(u16, previous, '/')) |slash| slash else 0])) {
            try result.calls.append(self.allocator, .{ .file = input.file, .index = call });
            return true;
        }
        const moved = if (target.len == 0) name else try self.joinPath(target, name);
        // Descendants attached earlier follow the subtree. A relative segment
        // is normalized first; a readable name or `%Unique` hides the final
        // path until the workspace index resolves it against the scene, so
        // those entries stay unproven.
        var rebased: std.ArrayList(struct { index: usize, path: []const u16 }) = .empty;
        defer rebased.deinit(self.allocator);
        for (result.nodes.items, 0..) |other, other_index| {
            if (other_index == child) continue;
            if (other.path_alias) continue;
            const raw = other.path orelse continue;
            const path = try normalizePath(self.allocator, raw);
            if (std.mem.eql(u16, path, moved)) return false;
            if (!std.mem.startsWith(u16, path, previous) or path.len == previous.len or path[previous.len] != '/') continue;
            if (other.readable_name or std.mem.indexOfScalar(u16, path, '%') != null) return false;
            try rebased.append(self.allocator, .{ .index = other_index, .path = try self.joinPath(moved, path[previous.len + 1 ..]) });
        }
        for (rebased.items) |entry| result.nodes.items[entry.index].path = entry.path;
        node.path = moved;
        node.parent = try self.parentBinding(target_raw);
        try result.calls.append(self.allocator, .{ .file = input.file, .index = call });
        return true;
    }

    /// Resolves the new parent argument of `reparent`: a plain local attached
    /// by this walk, a helper parameter bound to a scene path, or a literal
    /// node path expression. An unattached local stays unproven.
    fn reparentParent(self: *Walk, begin: usize, end: usize, first: usize, depth: usize) std.mem.Allocator.Error!?[]const u16 {
        const input = self.input;
        const result = self.result;
        // `$Panel` is one identifier token with `$` just outside its bounds, so
        // the prefix decides whether the token is a local or a node path.
        const literal = input.tokens[begin].start > 0 and input.source[input.tokens[begin].start - 1] == '$';
        if (end == begin + 1 and input.tokens[begin].kind == .identifier and !literal) {
            if (input.bindingPath(depth, begin)) |path| return path;
            const index = input.local(result, first, depth, begin) orelse return null;
            const original = result.nodes.items[index].alias_of orelse index;
            return result.nodes.items[original].path;
        }
        return self.nodePath(begin, end);
    }
};

test "deep attachment helpers resume callers and stop at cycles" {
    const depth = 12_000;
    const root = std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\tvar made = Label.new()\n\tnext(made)\n\tmade.name = \"Renamed\"\n\t$Renamed\n");
    const forwarding = std.unicode.utf8ToUtf16LeStringLiteral("func attach(child):\n\tnext(child)\n");
    const terminal = std.unicode.utf8ToUtf16LeStringLiteral("func attach(child):\n\tchild.name = \"Attached\"\n\tadd_child(child)\n\tnext(child)\n\treturn\n\tunknown_call()\n");
    const returning = std.unicode.utf8ToUtf16LeStringLiteral("func attach(child):\n\tchild.name = \"Attached\"\n\tadd_child(child)\n\treturn\n\tunknown_call()\n");
    const Context = struct {
        forwarding: FileData,
        terminal: FileData,
        cycle: bool,

        fn get(context: *const anyopaque, file: u32) ?FileData {
            const self: *const @This() = @ptrCast(@alignCast(context));
            return if (file == depth) self.terminal else self.forwarding;
        }

        fn find(context: *const anyopaque, call: Origin) ?Origin {
            const self: *const @This() = @ptrCast(@alignCast(context));
            if (call.file == depth and !self.cycle) return null;
            return .{ .file = if (call.file == depth) depth - 1 else call.file + 1, .index = 0 };
        }
    };
    for ([_]bool{ false, true }) |cycle| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const last = if (cycle) terminal else returning;
        const context = Context{
            .forwarding = .{ .source = forwarding, .tokens = try lexer.lex(allocator, forwarding) },
            .terminal = .{ .source = last, .tokens = try lexer.lex(allocator, last) },
            .cycle = cycle,
        };
        const result = try analyze(allocator, 0, root, try lexer.lex(allocator, root), root.len - 2, .{
            .context = &context,
            .files = .{ .context = &context, .get = Context.get, .budget = depth * forwarding.len },
            .find = Context.find,
        });
        try std.testing.expect(result.touched);
        try std.testing.expectEqual(!cycle, result.complete);
        if (!cycle) {
            try std.testing.expectEqual(@as(usize, 1), result.nodes.items.len);
            try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Renamed"), result.nodes.items[0].path.?);
        }
    }
}

test "dynamic path wrappers preserve helper bindings without spending lookup depth" {
    const allocator = std.testing.allocator;
    const Unused = struct {
        fn get(_: *const anyopaque, _: u32) ?FileData {
            return null;
        }

        fn find(_: *const anyopaque, _: Origin) ?Origin {
            return null;
        }
    };
    inline for (.{ true, false }) |godot3| {
        var source: std.ArrayList(u16) = .empty;
        defer source.deinit(allocator);
        for (0..1000) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("(NodePath("));
        try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("NAME"));
        for (0..1000) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("))"));
        const tokens = try lexer.lex(allocator, source.items);
        defer allocator.free(tokens);
        const name = for (tokens, 0..) |token, index| {
            if (token.kind == .identifier and std.mem.eql(u16, tokenText(.{ .source = source.items, .tokens = tokens }, index), std.unicode.utf8ToUtf16LeStringLiteral("NAME"))) break index;
        } else return error.TestUnexpectedResult;
        const bindings = [_]Binding{.{ .name = name, .depth = 0, .value = .{ .string = std.unicode.utf8ToUtf16LeStringLiteral("Panel") } }};
        const files = FileSet{ .context = &godot3, .get = Unused.get, .godot3 = godot3 };
        var result = Analysis{ .nodes = .empty, .members = .empty, .calls = .empty };
        var walk = Walk{
            .allocator = allocator,
            .input = .{ .source = source.items, .tokens = tokens, .files = files, .bindings = &bindings },
            .resolver = .{ .context = &godot3, .files = files, .find = Unused.find },
            .result = &result,
            .parameters = .empty,
            .token_budget = 64,
        };
        const folded = (try walk.staticPathExpression(0, tokens.len - 1, 0)) orelse return error.TestUnexpectedResult;
        defer allocator.free(folded);
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Panel"), folded);
        walk.input.bindings = &.{};
        try std.testing.expectEqual(@as(?[]const u16, null), try walk.staticPathExpression(0, tokens.len - 1, 0));
        try std.testing.expectEqual(@as(?[]const u16, null), try walk.staticPathExpression(0, tokens.len - 2, 0));
    }
}

test "dynamic path concatenation folds iteratively past the lookup budget" {
    const allocator = std.testing.allocator;
    const Unused = struct {
        fn get(_: *const anyopaque, _: u32) ?FileData {
            return null;
        }

        fn find(_: *const anyopaque, _: Origin) ?Origin {
            return null;
        }
    };
    inline for (.{ true, false }) |godot3| {
        var source: std.ArrayList(u16) = .empty;
        defer source.deinit(allocator);
        for (0..100) |index| {
            if (index != 0) try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(" + "));
            try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("\"a\""));
        }
        const tokens = try lexer.lex(allocator, source.items);
        defer allocator.free(tokens);
        const files = FileSet{ .context = &godot3, .get = Unused.get, .godot3 = godot3 };
        var result = Analysis{ .nodes = .empty, .members = .empty, .calls = .empty };
        var walk = Walk{
            .allocator = allocator,
            .input = .{ .source = source.items, .tokens = tokens, .files = files },
            .resolver = .{ .context = &godot3, .files = files, .find = Unused.find },
            .result = &result,
            .parameters = .empty,
            .token_budget = 64,
        };
        const folded = (try walk.staticPathExpression(0, tokens.len - 1, 0)) orelse return error.TestUnexpectedResult;
        defer allocator.free(folded);
        try std.testing.expectEqual(100, folded.len);
        for (folded) |unit| try std.testing.expectEqual(@as(u16, 'a'), unit);

        const invalid_source = std.unicode.utf8ToUtf16LeStringLiteral("\"a\" + unknown");
        const invalid_tokens = try lexer.lex(allocator, invalid_source);
        defer allocator.free(invalid_tokens);
        walk.input = .{ .source = invalid_source, .tokens = invalid_tokens, .files = files };
        try std.testing.expectEqual(@as(?[]const u16, null), try walk.staticPathExpression(0, invalid_tokens.len - 1, 0));
    }
}

test "dynamic path aliases use one budget step without native recursion" {
    const allocator = std.testing.allocator;
    const Unused = struct {
        fn get(_: *const anyopaque, _: u32) ?FileData {
            return null;
        }

        fn find(_: *const anyopaque, _: Origin) ?Origin {
            return null;
        }
    };
    inline for (.{ true, false }) |godot3| {
        inline for (.{ true, false }) |local| {
            for ([_]usize{ 100, 1500 }) |links| {
                var source: std.ArrayList(u16) = .empty;
                defer source.deinit(allocator);
                try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("const PATH0 = \"Panel\"\n"));
                if (local) try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("func run():\n"));
                for (1..links + 1) |index| {
                    const line = try std.fmt.allocPrint(allocator, "{s}{s} PATH{d} = NodePath((PATH{d}))\n", .{ if (local) "\t" else "", if (local) "var" else "const", index, index - 1 });
                    defer allocator.free(line);
                    const units = try std.unicode.utf8ToUtf16LeAlloc(allocator, line);
                    defer allocator.free(units);
                    try source.appendSlice(allocator, units);
                }
                if (!local) try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("func run():\n"));
                const query = try std.fmt.allocPrint(allocator, "\tPATH{d}", .{links});
                defer allocator.free(query);
                const query_units = try std.unicode.utf8ToUtf16LeAlloc(allocator, query);
                defer allocator.free(query_units);
                try source.appendSlice(allocator, query_units);
                const tokens = try lexer.lex(allocator, source.items);
                defer allocator.free(tokens);
                const files = FileSet{ .context = &godot3, .get = Unused.get, .godot3 = godot3 };
                var result = Analysis{ .nodes = .empty, .members = .empty, .calls = .empty };
                var walk = Walk{
                    .allocator = allocator,
                    .input = .{ .source = source.items, .tokens = tokens, .files = files },
                    .resolver = .{ .context = &godot3, .files = files, .find = Unused.find },
                    .result = &result,
                    .parameters = .empty,
                    .token_budget = if (links == 100) 128 else tokens.len,
                };
                const folded = (try walk.staticPathExpression(tokens.len - 2, tokens.len - 1, 0)) orelse return error.TestUnexpectedResult;
                defer allocator.free(folded);
                try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Panel"), folded);
                walk.token_budget = links;
                try std.testing.expectEqual(@as(?[]const u16, null), try walk.staticPathExpression(tokens.len - 2, tokens.len - 1, 0));
            }
        }
    }
}

test "dynamic path formatting chains fold iteratively past the lookup budget" {
    const allocator = std.testing.allocator;
    const Unused = struct {
        fn get(_: *const anyopaque, _: u32) ?FileData {
            return null;
        }

        fn find(_: *const anyopaque, _: Origin) ?Origin {
            return null;
        }
    };
    inline for (.{ true, false }) |godot3| {
        var source: std.ArrayList(u16) = .empty;
        defer source.deinit(allocator);
        const substitutions = 100;
        try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("\"%s\""));
        for (0..substitutions) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(" % \"%s\""));
        try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(" % \"Panel\""));
        const tokens = try lexer.lex(allocator, source.items);
        defer allocator.free(tokens);
        const files = FileSet{ .context = &godot3, .get = Unused.get, .godot3 = godot3 };
        var result = Analysis{ .nodes = .empty, .members = .empty, .calls = .empty };
        var walk = Walk{
            .allocator = allocator,
            .input = .{ .source = source.items, .tokens = tokens, .files = files },
            .resolver = .{ .context = &godot3, .files = files, .find = Unused.find },
            .result = &result,
            .parameters = .empty,
            .token_budget = 64,
        };
        const folded = (try walk.staticPathExpression(0, tokens.len - 1, 0)) orelse return error.TestUnexpectedResult;
        defer allocator.free(folded);
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Panel"), folded);

        // Godot 3 capitalizes the Variant-to-String conversion of a boolean,
        // Godot 4 prints it lowercase.
        const boolean_source = std.unicode.utf8ToUtf16LeStringLiteral("\"Panel/%s/%s\" % [true, false]");
        const boolean_tokens = try lexer.lex(allocator, boolean_source);
        defer allocator.free(boolean_tokens);
        walk.input = .{ .source = boolean_source, .tokens = boolean_tokens, .files = files };
        const boolean_folded = (try walk.staticPathExpression(0, boolean_tokens.len - 1, 0)) orelse return error.TestUnexpectedResult;
        defer allocator.free(boolean_folded);
        try std.testing.expectEqualSlices(u16, if (godot3)
            std.unicode.utf8ToUtf16LeStringLiteral("Panel/True/False")
        else
            std.unicode.utf8ToUtf16LeStringLiteral("Panel/true/false"), boolean_folded);

        const left_associative = std.unicode.utf8ToUtf16LeStringLiteral("\"%%s%s\" % \"x%s\" % [\"A\", (\"%s\" % \"B\")]");
        const left_tokens = try lexer.lex(allocator, left_associative);
        defer allocator.free(left_tokens);
        walk.input = .{ .source = left_associative, .tokens = left_tokens, .files = files };
        const left_folded = (try walk.staticPathExpression(0, left_tokens.len - 1, 0)) orelse return error.TestUnexpectedResult;
        defer allocator.free(left_folded);
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("AxB"), left_folded);

        const invalid_source = std.unicode.utf8ToUtf16LeStringLiteral("\"%s\" % \"%s\" % unknown");
        const invalid_tokens = try lexer.lex(allocator, invalid_source);
        defer allocator.free(invalid_tokens);
        walk.input = .{ .source = invalid_source, .tokens = invalid_tokens, .files = files };
        try std.testing.expectEqual(@as(?[]const u16, null), try walk.staticPathExpression(0, invalid_tokens.len - 1, 0));
        try std.testing.expectEqual(@as(?[]const u16, null), try walk.staticPathExpression(0, invalid_tokens.len - 2, 0));
    }
}

test "nested path formatting arguments fold on an explicit stack" {
    const allocator = std.testing.allocator;
    const Unused = struct {
        fn get(_: *const anyopaque, _: u32) ?FileData {
            return null;
        }

        fn find(_: *const anyopaque, _: Origin) ?Origin {
            return null;
        }
    };
    inline for (.{ true, false }) |godot3| {
        inline for (.{ 32, 256 }) |layers| {
            var source: std.ArrayList(u16) = .empty;
            defer source.deinit(allocator);
            try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("\"Panel%s\""));
            for (0..layers) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(" % (\"Panel%s\""));
            try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(" % \"Panel\""));
            for (0..layers) |_| try source.append(allocator, ')');
            const tokens = try lexer.lex(allocator, source.items);
            defer allocator.free(tokens);
            const files = FileSet{ .context = &godot3, .get = Unused.get, .godot3 = godot3 };
            var result = Analysis{ .nodes = .empty, .members = .empty, .calls = .empty };
            var walk = Walk{
                .allocator = allocator,
                .input = .{ .source = source.items, .tokens = tokens, .files = files },
                .resolver = .{ .context = &godot3, .files = files, .find = Unused.find },
                .result = &result,
                .parameters = .empty,
                .token_budget = tokens.len,
            };
            const folded = try walk.staticPathExpression(0, tokens.len - 1, 0);
            const path = folded orelse return error.TestUnexpectedResult;
            defer allocator.free(path);
            var expected: std.ArrayList(u16) = .empty;
            defer expected.deinit(allocator);
            for (0..layers + 2) |_| try expected.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("Panel"));
            try std.testing.expectEqualSlices(u16, expected.items, path);
        }
    }
}

test "dynamic format string atoms do not consume nested lookup depth" {
    const allocator = std.testing.allocator;
    const source = std.unicode.utf8ToUtf16LeStringLiteral("\"Panel/%s\" % \"Button\"");
    const tokens = try lexer.lex(allocator, source);
    defer allocator.free(tokens);
    const Unused = struct {
        fn get(_: *const anyopaque, _: u32) ?FileData {
            return null;
        }

        fn find(_: *const anyopaque, _: Origin) ?Origin {
            return null;
        }
    };
    inline for (.{ true, false }) |godot3| {
        const files = FileSet{ .context = &godot3, .get = Unused.get, .godot3 = godot3 };
        var result = Analysis{ .nodes = .empty, .members = .empty, .calls = .empty };
        var walk = Walk{
            .allocator = allocator,
            .input = .{ .source = source, .tokens = tokens, .files = files },
            .resolver = .{ .context = &godot3, .files = files, .find = Unused.find },
            .result = &result,
            .parameters = .empty,
            .token_budget = 3,
        };
        const folded = (try walk.staticPathExpression(0, tokens.len - 1, 0)) orelse return error.TestUnexpectedResult;
        defer allocator.free(folded);
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Panel/Button"), folded);
    }
}

test "condition truth folds long logical chains without native recursion" {
    const allocator = std.testing.allocator;
    const Unused = struct {
        fn get(_: *const anyopaque, _: u32) ?FileData {
            return null;
        }

        fn find(_: *const anyopaque, _: Origin) ?Origin {
            return null;
        }
    };
    inline for (.{ true, false }) |godot3| {
        const files = FileSet{ .context = &godot3, .get = Unused.get, .godot3 = godot3 };
        var result = Analysis{ .nodes = .empty, .members = .empty, .calls = .empty };
        // Chains far longer than any native recursion budget. The frames are
        // heap-allocated, so depth is bounded by the source, not the stack.
        const operands = 2000;
        inline for (.{ .{ " and ", "true", true }, .{ " or ", "false", false }, .{ " and ", "false", false }, .{ " or ", "true", true } }) |case| {
            var source: std.ArrayList(u16) = .empty;
            defer source.deinit(allocator);
            for (0..operands) |index| {
                if (index != 0) try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(case[0]));
                try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(case[1]));
            }
            const tokens = try lexer.lex(allocator, source.items);
            defer allocator.free(tokens);
            var walk = Walk{
                .allocator = allocator,
                .input = .{ .source = source.items, .tokens = tokens, .files = files },
                .resolver = .{ .context = &godot3, .files = files, .find = Unused.find },
                .result = &result,
                .parameters = .empty,
                .token_budget = 64,
            };
            try std.testing.expectEqual(@as(?bool, case[2]), walk.conditionTruth(0, tokens.len - 1));
        }
        // Deep negation and grouping also fold without native recursion.
        for ([_]usize{ 1000, 2000 }) |layers| {
            var nested: std.ArrayList(u16) = .empty;
            defer nested.deinit(allocator);
            for (0..layers) |_| try nested.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("not ("));
            try nested.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("true"));
            for (0..layers) |_| try nested.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(")"));
            const nested_tokens = try lexer.lex(allocator, nested.items);
            defer allocator.free(nested_tokens);
            var walk = Walk{
                .allocator = allocator,
                .input = .{ .source = nested.items, .tokens = nested_tokens, .files = files },
                .resolver = .{ .context = &godot3, .files = files, .find = Unused.find },
                .result = &result,
                .parameters = .empty,
                .token_budget = 64,
            };
            // An even number of negations keeps `true` true.
            try std.testing.expectEqual(@as(?bool, true), walk.conditionTruth(0, nested_tokens.len - 1));
        }
    }
}

test "condition truth folds literal membership and signed scalar expressions" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const Unused = struct {
        fn get(_: *const anyopaque, _: u32) ?FileData {
            return null;
        }

        fn find(_: *const anyopaque, _: Origin) ?Origin {
            return null;
        }
    };
    inline for (.{ true, false }) |godot3| {
        const files = FileSet{ .context = &godot3, .get = Unused.get, .godot3 = godot3 };
        var result = Analysis{ .nodes = .empty, .members = .empty, .calls = .empty };
        inline for (.{
            .{ "\"Panel\" in [\"Panel\", \"Other\"]", true },
            .{ "\"Panel\" not in [\"Other\"]", true },
            .{ "\"Panel\" in [\"Other\"]", false },
            .{ "\"Panel\" in {\"Panel\": true, \"Other\": false}", true },
            .{ "\"Panel\" not in {Other = false}", true },
            .{ "\"Panel\" in {\"Other\": true}", false },
            .{ "1 in {1: true, 2: false}", true },
            .{ "true in {false: 1}", false },
            .{ "1 in {unknown: true}", null },
            .{ "-(1 + 2) == -3", true },
            .{ "+(2 * 3) == 6", true },
            .{ "-(1.5 + 0.5) == -2.0", true },
            .{ "\"anel\" in \"Panel\"", true },
            .{ "\"Missing\" in \"Panel\"", false },
            .{ "\"Panel\" in [unknown]", null },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral(case[0]);
            const owned_source = try allocator.dupe(u16, source);
            defer allocator.free(owned_source);
            const tokens = try lexer.lex(allocator, owned_source);
            defer allocator.free(tokens);
            var walk = Walk{
                .allocator = allocator,
                .input = .{ .source = owned_source, .tokens = tokens, .files = files },
                .resolver = .{ .context = &godot3, .files = files, .find = Unused.find },
                .result = &result,
                .parameters = .empty,
                .token_budget = tokens.len,
            };
            try std.testing.expectEqual(@as(?bool, case[1]), walk.conditionTruth(0, tokens.len - 1));
        }
    }
}
