const std = @import("std");
const lexer = @import("lexer.zig");
const language = @import("language_completions.zig");
const engine = @import("engine_api.zig");
const workspace_index = @import("workspace_index.zig");
const Allocator = std.mem.Allocator;

const Source = enum { values, warnings, enum_constants, node_classes };
const Rule = struct {
    annotations: []const []const u8,
    arguments: []const usize = &.{},
    source: Source,
    kind: u8,
    quoted: bool,
    values: []const []const u8 = &.{},
    enum_type: []const u8 = "",
    base: []const u8 = "",
};
const Data = struct { rules: []const Rule, warnings: []const []const u8 };
pub const Context = struct {
    annotation: []const u8,
    argument: usize,
    start: usize,
    end: usize,
    prefix: []const u8 = "",
    eligible: bool = false,
};
pub const Result = struct { context: Context, items: []const language.Item };
pub const Options = struct {
    query: language.Query,
    api: engine.Api,
    workspace: ?*workspace_index.Store = null,
    uri: []const u8 = "",
};

fn punctuation(source: []const u16, token: lexer.Token) u16 {
    if (token.kind != .punctuation or token.end != token.start + 1) return 0;
    return source[token.start];
}

fn argumentStart(query: language.Query, start: usize) ?usize {
    var offset = start;
    while (offset < query.offset) {
        const unit = query.source[offset];
        if (unit == '#') {
            while (offset < query.offset and query.source[offset] != '\r' and query.source[offset] != '\n') offset += 1;
            if (offset == query.offset) return null;
        } else if (unit == ' ' or unit == '\t' or unit == '\r' or unit == '\n') {
            offset += 1;
        } else return offset;
    }
    return offset;
}

fn valueContext(allocator: Allocator, input: struct { query: language.Query, tokens: []const lexer.Token, context: Context }) Allocator.Error!Context {
    var result = input.context;
    const start = argumentStart(input.query, result.start) orelse return result;
    result.start = start;
    result.end = input.query.offset;
    for (input.tokens) |token| {
        if (token.start != start) continue;
        if (token.kind != .identifier and token.kind != .string) break;
        return tokenContext(allocator, .{ .query = input.query, .token = token, .context = result });
    }
    result.eligible = start == input.query.offset;
    return result;
}

fn tokenContext(allocator: Allocator, input: struct { query: language.Query, token: lexer.Token, context: Context }) Allocator.Error!Context {
    var result = input.context;
    const token = input.token;
    if (token.end < input.query.offset or (token.kind != .identifier and token.kind != .string)) return result;
    var start = token.start;
    if (token.kind == .string) {
        if (token.start + 2 < input.query.source.len and input.query.source[start + 1] == input.query.source[start] and input.query.source[start + 2] == input.query.source[start]) return result;
        if (language.closedString(input.query.source, token) and input.query.offset >= token.end) return result;
        start += 1;
    }
    const prefix = input.query.source[@min(start, input.query.offset)..input.query.offset];
    if (std.mem.indexOfScalar(u16, prefix, '\\') != null) return result;
    result.prefix = std.unicode.utf16LeToUtf8Alloc(allocator, prefix) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return result,
    };
    result.end = @min(token.end, input.query.source.len);
    result.eligible = true;
    return result;
}

fn annotationContext(allocator: Allocator, input: struct { query: language.Query, tokens: []const lexer.Token, opener: usize, argument: usize, start: ?usize }) Allocator.Error!?Context {
    if (input.opener < 2) return null;
    const name = input.tokens[input.opener - 1];
    const marker = input.tokens[input.opener - 2];
    if (name.kind != .identifier or punctuation(input.query.source, marker) != '@' or marker.line != input.tokens[input.opener].line) return null;
    const annotation = std.unicode.utf16LeToUtf8Alloc(allocator, input.query.source[name.start..name.end]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return try valueContext(allocator, .{ .query = input.query, .tokens = input.tokens, .context = .{
        .annotation = annotation,
        .argument = input.argument,
        .start = input.start orelse input.tokens[input.opener].end,
        .end = input.query.offset,
    } });
}

const Scan = struct {
    /// Expected closing delimiters, innermost last. It grows with the source
    /// so nesting is bounded by available memory rather than a fixed depth.
    closers: std.ArrayList(u16) = .empty,
    argument: usize = 0,
    start: ?usize = null,
    const Step = enum { next, opener, invalid };

    fn deinit(self: *Scan, allocator: Allocator) void {
        self.closers.deinit(allocator);
    }

    fn consume(self: *Scan, allocator: Allocator, unit: u16, end: usize) Allocator.Error!Step {
        if (unit == ')' or unit == ']' or unit == '}') {
            try self.closers.append(allocator, unit);
        } else if (unit == '(' or unit == '[' or unit == '{') {
            if (self.closers.items.len == 0) return if (unit == '(') .opener else .invalid;
            const close = self.closers.pop().?;
            const expected: u16 = switch (unit) {
                '(' => ')',
                '[' => ']',
                else => '}',
            };
            if (close != expected) return .invalid;
        } else if (unit == ',' and self.closers.items.len == 0) {
            if (self.start == null) self.start = end;
            self.argument += 1;
        }
        return .next;
    }
};

pub fn context(allocator: Allocator, query: language.Query) Allocator.Error!?Context {
    if (query.offset > query.source.len) return null;
    const tokens = try lexer.lex(allocator, query.source);
    defer allocator.free(tokens);
    var scan: Scan = .{};
    defer scan.deinit(allocator);
    var index = tokens.len;
    while (index > 0) {
        index -= 1;
        const token = tokens[index];
        if (token.start >= query.offset) continue;
        switch (try scan.consume(allocator, punctuation(query.source, token), token.end)) {
            .invalid => return null,
            .opener => return try annotationContext(allocator, .{ .query = query, .tokens = tokens, .opener = index, .argument = scan.argument, .start = scan.start }),
            .next => {},
        }
    }
    return null;
}

fn matches(rule: Rule, value: Context) bool {
    var annotation = false;
    for (rule.annotations) |name| annotation = annotation or std.mem.eql(u8, name, value.annotation);
    if (!annotation) return false;
    if (rule.arguments.len == 0) return true;
    return std.mem.indexOfScalar(usize, rule.arguments, value.argument) != null;
}

const Candidates = struct {
    allocator: Allocator,
    context: Context,
    rule: Rule,
    result: std.ArrayList(language.Item) = .empty,

    fn append(self: *Candidates, name: []const u8) Allocator.Error!void {
        if (!std.mem.startsWith(u8, name, self.context.prefix)) return;
        const insertion = if (self.rule.quoted) try std.fmt.allocPrint(self.allocator, "\"{s}\"", .{name}) else name;
        try self.result.append(self.allocator, .{ .label = name, .insertText = insertion, .kind = self.rule.kind });
    }

    fn globalConstants(self: *Candidates, api: engine.Api) Allocator.Error!void {
        const global = engine.findClass(api, "@GlobalScope") orelse return;
        for (global.members) |member| {
            if (!std.mem.eql(u8, member.kind, "constant") or !std.mem.eql(u8, member.type orelse "", self.rule.enum_type)) continue;
            try self.append(member.name);
        }
    }

    fn nodeClasses(self: *Candidates, options: Options) Allocator.Error!void {
        for (options.api.classes) |class| {
            if (inherits(options.api, class.name, self.rule.base)) try self.append(class.name);
        }
        const workspace = options.workspace orelse return;
        const globals = workspace.completions(options.uri, options.query.offset) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        for (globals) |candidate| try self.scriptClass(options, candidate);
    }

    fn scriptClass(self: *Candidates, options: Options, candidate: @import("references.zig").Completion) Allocator.Error!void {
        if (!std.mem.eql(u8, candidate.kind, "class_name")) return;
        const workspace = options.workspace orelse return;
        const native = workspace.nativeContext(candidate.declaration_uri orelse return, 0, options.api) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        if (!inherits(options.api, native.owner orelse return, self.rule.base)) return;
        const name = std.unicode.utf16LeToUtf8Alloc(self.allocator, candidate.name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        if (engine.findClass(options.api, name) == null) try self.append(name);
    }
};

fn inherits(api: engine.Api, name: []const u8, base: []const u8) bool {
    var current = name;
    var depth: usize = 0;
    while (depth < 128) : (depth += 1) {
        if (std.mem.eql(u8, current, base)) return true;
        const class = engine.findClass(api, current) orelse return false;
        current = class.inherits;
    }
    return false;
}

fn ruleItems(candidates: *Candidates, data: Data, options: Options) Allocator.Error!void {
    switch (candidates.rule.source) {
        .values => for (candidates.rule.values) |value| try candidates.append(value),
        .warnings => for (data.warnings) |warning| try candidates.append(warning),
        .enum_constants => try candidates.globalConstants(options.api),
        .node_classes => try candidates.nodeClasses(options),
    }
}

pub fn complete(allocator: Allocator, options: Options) Allocator.Error!?Result {
    const value = try context(allocator, options.query) orelse return null;
    if (!value.eligible or std.mem.startsWith(u8, options.api.version, "3.")) return .{ .context = value, .items = &.{} };
    const data = std.json.parseFromSliceLeaky(Data, allocator, @embedFile("annotation_arguments.json"), .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
    for (data.rules) |rule| {
        if (!matches(rule, value)) continue;
        var candidates = Candidates{ .allocator = allocator, .context = value, .rule = rule };
        try ruleItems(&candidates, data, options);
        return .{ .context = value, .items = try candidates.result.toOwnedSlice(allocator) };
    }
    return .{ .context = value, .items = &.{} };
}

fn markedQuery(allocator: Allocator, marked: []const u8) !language.Query {
    const marker = std.mem.indexOfScalar(u8, marked, '|').?;
    const prefix = try std.unicode.utf8ToUtf16LeAlloc(allocator, marked[0..marker]);
    const suffix = try std.unicode.utf8ToUtf16LeAlloc(allocator, marked[marker + 1 ..]);
    return .{ .source = try std.mem.concat(allocator, u16, &.{ prefix, suffix }), .offset = prefix.len };
}

test "annotation argument context respects nested syntax strings comments and cursor boundaries" {
    const cases = [_]struct { source: []const u8, annotation: ?[]const u8 = "rpc", argument: usize = 0, prefix: []const u8 = "", eligible: bool = true }{
        .{ .source = "@rpc(|)" },
        .{ .source = "@rpc(au|thority)", .prefix = "au" },
        .{ .source = "@rpc(\"au|thority\")", .prefix = "au" },
        .{ .source = "@rpc('au|thority')", .prefix = "au" },
        .{ .source = "@rpc(\"|authority\")" },
        .{ .source = "@rpc(|\"authority\")" },
        .{ .source = "@rpc(0, make([1, 2], {\"x\": 3}), |)", .argument = 2 },
        .{ .source = "@rpc(\"#,])\", |)", .argument = 1 },
        .{ .source = "@rpc(\r\n# hello,\r\n  au|)", .prefix = "au" },
        .{ .source = "# @rpc(|", .annotation = null },
        .{ .source = "@rpc( # comm|ent\n)", .eligible = false },
        .{ .source = "var msg = \"@rpc(|\"", .annotation = null },
        .{ .source = "@rpc(foo(|))", .annotation = null },
        .{ .source = "@rpc([1}, |)", .annotation = null },
        .{ .source = "@rpc(\"authority\"|)", .eligible = false },
        .{ .source = "@rpc(\"\"\"au|\"\"\")", .eligible = false },
        .{ .source = "@rpc(\"a\\u|\")", .eligible = false },
        .{ .source = "@rpc()\nvar x = |", .annotation = null },
        .{ .source = "@export_range(0, 1, 1, |)", .annotation = "export_range", .argument = 3 },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (cases) |case| try expectContext(arena.allocator(), .{ .query = try markedQuery(arena.allocator(), case.source), .annotation = case.annotation, .argument = case.argument, .prefix = case.prefix, .eligible = case.eligible });
}

test "annotation argument context grows past the former 128-level delimiter stack" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(allocator, "@rpc(");
    for (0..300) |_| try source.append(allocator, '[');
    for (0..300) |_| try source.append(allocator, ']');
    try source.appendSlice(allocator, ", |)");
    try expectContext(allocator, .{ .query = try markedQuery(allocator, source.items), .annotation = "rpc", .argument = 1, .prefix = "", .eligible = true });
    // A mismatch at the same depth is still rejected rather than accepted.
    source.items[source.items.len - 5] = '}';
    try expectContext(allocator, .{ .query = try markedQuery(allocator, source.items), .annotation = null, .argument = 0, .prefix = "", .eligible = false });
}

fn expectContext(allocator: Allocator, input: struct { query: language.Query, annotation: ?[]const u8, argument: usize, prefix: []const u8, eligible: bool }) !void {
    const result = try context(allocator, input.query);
    if (input.annotation == null) return std.testing.expect(result == null);
    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings(input.annotation.?, result.?.annotation);
    try std.testing.expectEqual(input.argument, result.?.argument);
    try std.testing.expectEqualStrings(input.prefix, result.?.prefix);
    try std.testing.expectEqual(input.eligible, result.?.eligible);
}

test "annotation argument rules preserve generation and argument slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const api = try engine.load(allocator, false);
    const cases = [_]struct { source: []const u8, count: usize, first: []const u8 = "" }{
        .{ .source = "@rpc(|)", .count = 7, .first = "call_local" },
        .{ .source = "@rpc(0, 1, |)", .count = 7, .first = "call_local" },
        .{ .source = "@rpc(0, 1, 2, |)", .count = 0 },
        .{ .source = "@rpc(\"au|\")", .count = 1, .first = "authority" },
        .{ .source = "@export_range(0, 1, 1, |)", .count = 3, .first = "or_greater" },
        .{ .source = "@export_range(0, 1, 1, 2, 3, |)", .count = 3, .first = "or_greater" },
        .{ .source = "@export_range(0, 1, 1, 2, 3, 4, |)", .count = 0 },
        .{ .source = "@export_exp_easing(|)", .count = 2, .first = "attenuation" },
        .{ .source = "@export_exp_easing(0, 1, |)", .count = 0 },
        .{ .source = "@warning_ignore(|)", .count = 44, .first = "unassigned_variable" },
        .{ .source = "@warning_ignore_start(\"unused_sig|\")", .count = 1, .first = "unused_signal" },
        .{ .source = "@warning_ignore_restore(\"property_used_as_function|\")", .count = 0 },
        .{ .source = "@export_tool_button(\"Run\", |)", .count = 0 },
        .{ .source = "@unknown(|)", .count = 0 },
    };
    for (cases) |case| {
        const query = try markedQuery(allocator, case.source);
        const result = (try complete(allocator, .{ .query = query, .api = api.value })).?;
        try std.testing.expectEqual(case.count, result.items.len);
        if (case.count > 0) try std.testing.expectEqualStrings(case.first, result.items[0].label);
        var legacy = api.value;
        legacy.version = "3.6.2";
        try std.testing.expectEqual(@as(usize, 0), (try complete(allocator, .{ .query = query, .api = legacy })).?.items.len);
    }
}

test "annotation argument edits replace complete strings and constants use the catalog" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const api = try engine.load(allocator, false);
    const query = try markedQuery(allocator, "@rpc('au|thority')");
    const result = (try complete(allocator, .{ .query = query, .api = api.value })).?;
    try std.testing.expectEqualStrings("\"authority\"", result.items[0].insertText);
    try std.testing.expectEqualSlices(u16, &.{ '\'', 'a', 'u', 't', 'h', 'o', 'r', 'i', 't', 'y', '\'' }, query.source[result.context.start..result.context.end]);
    const constants = (try complete(allocator, .{ .query = try markedQuery(allocator, "@export_custom(PROPERTY_HINT_RAN|)"), .api = api.value })).?.items;
    try std.testing.expectEqual(@as(usize, 1), constants.len);
    try std.testing.expectEqualStrings("PROPERTY_HINT_RANGE", constants[0].insertText);
    try std.testing.expectEqual(@as(u8, 21), constants[0].kind);
    const nodes = (try complete(allocator, .{ .query = try markedQuery(allocator, "@export_node_path(\"Node3|\")"), .api = api.value })).?.items;
    try std.testing.expect(nodes.len > 0);
    for (nodes) |node| try std.testing.expect(std.mem.startsWith(u8, node.label, "Node3"));
    try std.testing.expectEqual(@as(usize, 0), (try complete(allocator, .{ .query = try markedQuery(allocator, "@export_node_path(\"RefCounted|\")"), .api = api.value })).?.items.len);
}
