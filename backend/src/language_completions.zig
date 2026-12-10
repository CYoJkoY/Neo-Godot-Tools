const std = @import("std");
const lexer = @import("lexer.zig");
const Generation = @import("generation_diagnostics.zig").Generation;
const Allocator = std.mem.Allocator;

const Keywords = struct { plain: []const []const u8, spaced: []const []const u8 };
const Annotation = struct { name: []const u8, arguments: usize };
const Data = struct { godot3: Keywords, godot4: Keywords, annotations: []const Annotation };
pub const Item = struct { label: []const u8, insertText: []const u8, kind: u8 };
pub const Mode = enum { identifier, member, annotation, none };
pub const Context = struct { mode: Mode, prefix: []const u8 = "" };
pub const Query = struct { source: []const u16, offset: usize };

fn identifier(unit: u16) bool {
    return (unit <= 127 and std.ascii.isAlphanumeric(@intCast(unit))) or unit == '_';
}

pub fn closedString(source: []const u16, token: lexer.Token) bool {
    if (token.end > source.len) return false;
    const text = source[token.start..token.end];
    const quote = text[0];
    const delimiter: usize = if (text.len >= 3 and text[1] == quote and text[2] == quote) 3 else 1;
    if (text.len < 2 * delimiter) return false;
    for (text[text.len - delimiter ..]) |unit| if (unit != quote) return false;
    var before = text.len - delimiter;
    var escapes: usize = 0;
    while (before > 0 and text[before - 1] == '\\') : (before -= 1) escapes += 1;
    return escapes % 2 == 0;
}

fn codeAt(query: Query, tokens: []const lexer.Token) bool {
    var end: usize = 0;
    for (tokens) |token| {
        if (token.start >= query.offset) break;
        if (token.kind == .string and query.offset <= token.end) {
            return query.offset == token.end and closedString(query.source, token);
        }
        if (token.end <= query.offset) end = token.end;
    }
    return std.mem.indexOfScalar(u16, query.source[end..query.offset], '#') == null;
}

pub fn context(allocator: Allocator, query: Query) Allocator.Error!Context {
    if (query.offset > query.source.len) return .{ .mode = .none };
    const tokens = try lexer.lex(allocator, query.source);
    defer allocator.free(tokens);
    if (!codeAt(query, tokens)) return .{ .mode = .none };
    var start = query.offset;
    while (start > 0 and identifier(query.source[start - 1])) start -= 1;
    const prefix = std.unicode.utf16LeToUtf8Alloc(allocator, query.source[start..query.offset]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .mode = .none },
    };
    if (start > 0 and query.source[start - 1] == '@') return .{ .mode = .annotation, .prefix = prefix };
    var previous = start;
    while (previous > 0 and (query.source[previous - 1] == ' ' or query.source[previous - 1] == '\t')) previous -= 1;
    const mode: Mode = if (previous > 0 and query.source[previous - 1] == '.') .member else .identifier;
    return .{ .mode = mode, .prefix = prefix };
}

fn appendKeywords(allocator: Allocator, result: *std.ArrayList(Item), input: struct { names: []const []const u8, prefix: []const u8, suffix: []const u8 }) Allocator.Error!void {
    for (input.names) |name| {
        if (!std.mem.startsWith(u8, name, input.prefix)) continue;
        try result.append(allocator, .{ .label = name, .insertText = try std.mem.concat(allocator, u8, &.{ name, input.suffix }), .kind = 14 });
    }
}

fn appendAnnotations(allocator: Allocator, result: *std.ArrayList(Item), input: struct { annotations: []const Annotation, prefix: []const u8 }) Allocator.Error!void {
    for (input.annotations) |annotation| {
        if (!std.mem.startsWith(u8, annotation.name, input.prefix)) continue;
        const suffix: []const u8 = if (annotation.arguments > 0) "(" else "";
        try result.append(allocator, .{ .label = annotation.name, .insertText = try std.mem.concat(allocator, u8, &.{ annotation.name, suffix }), .kind = 1 });
    }
}

pub fn items(allocator: Allocator, input: struct { context: Context, generation: Generation }) Allocator.Error![]const Item {
    if (input.context.mode == .none or input.context.mode == .member) return &.{};
    if (input.context.mode == .annotation and input.generation == .godot3) return &.{};
    const data = std.json.parseFromSliceLeaky(Data, allocator, @embedFile("language_completions.json"), .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable,
    };
    var result: std.ArrayList(Item) = .empty;
    if (input.context.mode == .annotation) {
        try appendAnnotations(allocator, &result, .{ .annotations = data.annotations, .prefix = input.context.prefix });
        return result.toOwnedSlice(allocator);
    }
    const keywords = if (input.generation == .godot3) data.godot3 else data.godot4;
    try appendKeywords(allocator, &result, .{ .names = keywords.plain, .prefix = input.context.prefix, .suffix = "" });
    try appendKeywords(allocator, &result, .{ .names = keywords.spaced, .prefix = input.context.prefix, .suffix = " " });
    return result.toOwnedSlice(allocator);
}

test "language completion contexts exclude literals comments and member access" {
    const cases = [_]struct { source: []const u8, mode: Mode, prefix: []const u8 = "" }{
        .{ .source = "@exp", .mode = .annotation, .prefix = "exp" },
        .{ .source = "@", .mode = .annotation },
        .{ .source = "self . ret", .mode = .member, .prefix = "ret" },
        .{ .source = "aw", .mode = .identifier, .prefix = "aw" },
        .{ .source = "# @exp", .mode = .none },
        .{ .source = "var x = 1 # aw", .mode = .none },
        .{ .source = "var x = '@exp", .mode = .none },
        .{ .source = "var x = '''\n# @exp", .mode = .none },
        .{ .source = "var x = 'escaped\\'", .mode = .none },
        .{ .source = "var x = '# text'; aw", .mode = .identifier, .prefix = "aw" },
        .{ .source = "# comment\r\n@ex", .mode = .annotation, .prefix = "ex" },
        .{ .source = "var x = '''# text'''\r\nret", .mode = .identifier, .prefix = "ret" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (cases) |case| {
        const source = try std.unicode.utf8ToUtf16LeAlloc(arena.allocator(), case.source);
        const result = try context(arena.allocator(), .{ .source = source, .offset = source.len });
        try std.testing.expectEqual(case.mode, result.mode);
        try std.testing.expectEqualStrings(case.prefix, result.prefix);
    }
}

test "language candidates follow versioned keyword spacing and annotation arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const legacy = try items(allocator, .{ .context = .{ .mode = .identifier, .prefix = "export" }, .generation = .godot3 });
    try std.testing.expectEqual(@as(usize, 1), legacy.len);
    try std.testing.expectEqualStrings("export", legacy[0].insertText);
    const modern = try items(allocator, .{ .context = .{ .mode = .identifier, .prefix = "await" }, .generation = .godot4 });
    try std.testing.expectEqualStrings("await ", modern[0].insertText);
    const annotations = try items(allocator, .{ .context = .{ .mode = .annotation, .prefix = "export" }, .generation = .godot4 });
    for (annotations) |item| {
        if (std.mem.eql(u8, item.label, "export_range")) try std.testing.expectEqualStrings("export_range(", item.insertText);
        if (std.mem.eql(u8, item.label, "export")) try std.testing.expectEqualStrings("export", item.insertText);
    }
    try std.testing.expectEqual(@as(usize, 0), (try items(allocator, .{ .context = .{ .mode = .annotation }, .generation = .godot3 })).len);
    try std.testing.expectEqual(@as(usize, 0), (try items(allocator, .{ .context = .{ .mode = .identifier, .prefix = "export" }, .generation = .godot4 })).len);
    try std.testing.expectEqual(@as(usize, 0), (try items(allocator, .{ .context = .{ .mode = .member }, .generation = .godot4 })).len);
}
