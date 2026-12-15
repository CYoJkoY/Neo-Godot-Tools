const std = @import("std");
const generation_diagnostics = @import("generation_diagnostics.zig");
const parser = @import("parser.zig");
const rename = @import("rename.zig");
const Allocator = std.mem.Allocator;

pub const Generation = generation_diagnostics.Generation;

pub const Autoload = struct {
    name: []const u16,
    range: parser.Range,
    path: []const u8,
    singleton: bool,
    detail: []const u16,
};

pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    autoloads: []const Autoload = &.{},
    /// `editor/naming/node_name_num_separator` (Godot 4) or
    /// `node/name_num_separator` (Godot 3) as the separator inserted before a
    /// readable-name suffix. Both engines register `0` (none) as the default,
    /// so an unset project keeps the plain `Name2` suffix.
    name_num_separator: []const u16 = &.{},
    /// `text_editor/completion/use_single_quotes` from the `[editor]` section.
    /// Both engines use it to quote signal labels completed after a `(`
    /// trigger; the registered default is `false`, which keeps double quotes.
    use_single_quotes: bool = false,

    pub fn init(allocator: Allocator) Config {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Config) void {
        self.arena.deinit();
    }

    pub fn create(allocator: Allocator, bytes: []const u8, generation: Generation) !Config {
        var result = Config.init(allocator);
        errdefer result.deinit();
        const arena = result.arena.allocator();
        const source = try std.unicode.utf8ToUtf16LeAlloc(arena, bytes);
        var entries: std.ArrayList(Autoload) = .empty;
        var names = std.StringHashMap(usize).init(arena);
        var lines = std.mem.splitScalar(u16, source, '\n');
        var offset: usize = 0;
        var line_number: usize = 0;
        var in_autoload = false;
        var in_naming = false;
        var in_editor = false;
        while (lines.next()) |line| {
            defer offset += line.len + 1;
            defer line_number += 1;
            const content = std.mem.trim(u16, line, &.{ ' ', '\t', '\r', 0xfeff });
            if (content.len == 0 or content[0] == ';') continue;
            if (content[0] == '[') {
                const closing = std.mem.indexOfScalar(u16, content, ']') orelse {
                    in_autoload = false;
                    continue;
                };
                const tail = std.mem.trimStart(u16, content[closing + 1 ..], &.{ ' ', '\t', '\r' });
                in_autoload = std.mem.eql(u16, content[1..closing], std.unicode.utf8ToUtf16LeStringLiteral("autoload")) and (tail.len == 0 or tail[0] == ';');
                in_naming = std.mem.eql(u16, content[1..closing], std.unicode.utf8ToUtf16LeStringLiteral("editor")) or
                    std.mem.eql(u16, content[1..closing], std.unicode.utf8ToUtf16LeStringLiteral("node"));
                in_editor = std.mem.eql(u16, content[1..closing], std.unicode.utf8ToUtf16LeStringLiteral("editor")) and (tail.len == 0 or tail[0] == ';');
                continue;
            }
            if (in_editor) {
                if (try singleQuotes(arena, content)) |enabled| result.use_single_quotes = enabled;
            }
            if (in_naming) {
                if (try nameSeparator(arena, content)) |separator| result.name_num_separator = separator;
                continue;
            }
            if (!in_autoload) continue;
            const quoted_name = content[0] == '"';
            const name_end = if (quoted_name) stringEnd(content) orelse continue else std.mem.indexOfScalar(u16, content, '=') orelse continue;
            const raw_name = if (quoted_name) content[0..name_end] else std.mem.trimEnd(u16, content[0..name_end], &.{ ' ', '\t' });
            const name = if (quoted_name) (try decodeString(arena, raw_name)) orelse continue else try std.unicode.utf16LeToUtf8Alloc(arena, raw_name);
            if (!rename.isValidIdentifier(name, generation)) continue;
            const assignment = std.mem.trimStart(u16, content[name_end..], &.{ ' ', '\t' });
            if (assignment.len == 0 or assignment[0] != '=') continue;
            const value = std.mem.trimStart(u16, assignment[1..], &.{ ' ', '\t' });
            const value_end = stringEnd(value) orelse continue;
            const tail = std.mem.trimStart(u16, value[value_end..], &.{ ' ', '\t', '\r' });
            if (tail.len != 0 and tail[0] != ';') continue;
            const decoded = (try decodeString(arena, value[0..value_end])) orelse continue;
            const singleton = std.mem.startsWith(u8, decoded, "*");
            const path = if (singleton) decoded[1..] else decoded;
            const character = @intFromPtr(content.ptr) / @sizeOf(u16) - @intFromPtr(line.ptr) / @sizeOf(u16) + @intFromBool(quoted_name);
            const end_character = character + raw_name.len - (if (quoted_name) @as(usize, 2) else 0);
            const detail = try arena.print("autoload {s}: {s}", .{ name, path });
            const entry: Autoload = .{
                .name = try std.unicode.utf8ToUtf16LeAlloc(arena, name),
                .range = .{
                    .start = .{ .offset = offset + character, .line = line_number, .character = character },
                    .end = .{ .offset = offset + end_character, .line = line_number, .character = end_character },
                },
                .path = path,
                .singleton = singleton,
                .detail = try std.unicode.utf8ToUtf16LeAlloc(arena, detail),
            };
            const slot = try names.getOrPut(name);
            if (slot.found_existing) {
                entries.items[slot.value_ptr.*] = entry;
            } else {
                slot.value_ptr.* = entries.items.len;
                try entries.append(arena, entry);
            }
        }
        result.autoloads = entries.items;
        return result;
    }
};

fn stringEnd(source: []const u16) ?usize {
    if (source.len == 0 or source[0] != '"') return null;
    var index: usize = 1;
    while (index < source.len) : (index += 1) {
        if (source[index] == '"') return index + 1;
        if (source[index] == '\\') index += 1;
    }
    return null;
}

fn decodeString(arena: Allocator, source: []const u16) Allocator.Error!?[]const u8 {
    const bytes = std.unicode.utf16LeToUtf8Alloc(arena, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const parsed = std.json.parseFromSlice([]const u8, arena, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return parsed.value;
}

/// Reads the engine's numeric separator setting from a `[editor]` or `[node]`
/// section line. Godot stores it as an integer: 0 none, 1 space, 2 `_`, 3 `-`;
/// any other value falls back to the engine's space default. Godot 3 keys the
/// same setting under `[node]` as `name_num_separator`. A value outside the
/// enum is kept as a space because `_get_name_num_separator` returns one for
/// unknown integers.
fn nameSeparator(arena: Allocator, content: []const u16) Allocator.Error!?[]const u16 {
    const equals = std.mem.indexOfScalar(u16, content, '=') orelse return null;
    const key = std.mem.trimEnd(u16, content[0..equals], &.{ ' ', '\t' });
    if (!std.mem.eql(u16, key, std.unicode.utf8ToUtf16LeStringLiteral("naming/node_name_num_separator")) and
        !std.mem.eql(u16, key, std.unicode.utf8ToUtf16LeStringLiteral("name_num_separator"))) return null;
    const value = std.mem.trim(u16, content[equals + 1 ..], &.{ ' ', '\t', '\r' });
    const number = std.fmt.parseInt(u16, std.unicode.utf16LeToUtf8Alloc(arena, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }, 10) catch return null;
    return switch (number) {
        0 => &.{},
        1 => &.{' '},
        2 => &.{'_'},
        3 => &.{'-'},
        else => &.{' '},
    };
}

/// Reads `text_editor/completion/use_single_quotes` from an `[editor]` line.
/// Godot stores the editor setting as a boolean, so only `true`/`false` (and
/// the numeric forms the variant serializer can produce) are accepted; any
/// other value keeps the registered `false` default.
fn singleQuotes(arena: Allocator, content: []const u16) Allocator.Error!?bool {
    const equals = std.mem.indexOfScalar(u16, content, '=') orelse return null;
    const key = std.mem.trimEnd(u16, content[0..equals], &.{ ' ', '\t' });
    if (!std.mem.eql(u16, key, std.unicode.utf8ToUtf16LeStringLiteral("text_editor/completion/use_single_quotes"))) return null;
    const value = std.mem.trim(u16, content[equals + 1 ..], &.{ ' ', '\t', '\r' });
    const text = std.unicode.utf16LeToUtf8Alloc(arena, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    const number = std.fmt.parseInt(i64, text, 10) catch return null;
    return number != 0;
}

test "project config reads the node name numeric separator" {
    inline for (.{
        .{ "[editor]\nnaming/node_name_num_separator=0\n", @as([]const u8, "") },
        .{ "[editor]\nnaming/node_name_num_separator=1\n", " " },
        .{ "[editor]\nnaming/node_name_num_separator=2\n", "_" },
        .{ "[editor]\nnaming/node_name_num_separator=3\n", "-" },
        // Godot 3 keys the same setting under `[node]`.
        .{ "[node]\nname_num_separator=2\n", "_" },
        // Unset and unknown values keep the registered `0` default.
        .{ "", "" },
        .{ "[editor]\nnaming/node_name_num_separator=9\n", " " },
    }) |case| {
        var config = try Config.create(std.testing.allocator, case[0], .godot4);
        defer config.deinit();
        const expected = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, case[1]);
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualSlices(u16, expected, config.name_num_separator);
    }
}

test "project config reads the editor single-quote completion preference" {
    inline for (.{
        .{ "", false },
        .{ "[editor]\ntext_editor/completion/use_single_quotes=true\n", true },
        .{ "[editor]\ntext_editor/completion/use_single_quotes=false\n", false },
        .{ "[editor]\ntext_editor/completion/use_single_quotes=1\n", true },
        .{ "[editor]\ntext_editor/completion/use_single_quotes=maybe\n", false },
        // The key only applies inside the `[editor]` section.
        .{ "[node]\ntext_editor/completion/use_single_quotes=true\n", false },
    }) |case| {
        var config = try Config.create(std.testing.allocator, case[0], .godot4);
        defer config.deinit();
        try std.testing.expectEqual(case[1], config.use_single_quotes);
    }
}

test "project config reads enabled disabled and quoted autoloads with UTF-16 ranges" {
    var config = try Config.create(std.testing.allocator, "\xef\xbb\xbf; project\r\nconfig_version=5\r\n[autoload]\r\n" ++
        "  Global = \"*res://scripts/global.gd\" ; enabled\r\n" ++
        "Disabled=\"res://scripts/disabled.gd\"\r\n" ++
        "\"\u{5168}\u{5c40}\"=\"*res://scripts/global\\u0020name.gd\"\r\n" ++
        "[application]\r\nIgnored=\"*res://ignored.gd\"\r\n", .godot4);
    defer config.deinit();
    try std.testing.expectEqual(@as(usize, 3), config.autoloads.len);
    const entry = config.autoloads[0];
    try std.testing.expect(entry.singleton);
    try std.testing.expectEqualStrings("res://scripts/global.gd", entry.path);
    try std.testing.expectEqual(@as(usize, 3), entry.range.start.line);
    try std.testing.expectEqual(@as(usize, 2), entry.range.start.character);
    try std.testing.expectEqual(@as(usize, 8), entry.range.end.character);
    try std.testing.expect(!config.autoloads[1].singleton);
    try std.testing.expectEqualStrings("res://scripts/global name.gd", config.autoloads[2].path);
    try std.testing.expectEqual(@as(usize, 1), config.autoloads[2].range.start.character);
    try std.testing.expectEqual(@as(usize, 3), config.autoloads[2].range.end.character);
}

test "project config rejects malformed entries and takes the last assignment" {
    var config = try Config.create(std.testing.allocator, "[autoload]\nBad Name=\"*res://bad.gd\"\nBroken=\"*res://bad.gd\n" ++
        "Wrong=123\nGarbage=\"*res://bad.gd\" trailing\nEscaped=\"*res://bad\\q.gd\"\n" ++
        "Global=\"*res://first.gd\"\nGlobal=\"res://second.gd\"\n" ++
        "[other]\nHidden=\"*res://hidden.gd\"\n[autoload] wrong\nAlsoHidden=\"*res://hidden.gd\"\n", .godot3);
    defer config.deinit();
    try std.testing.expectEqual(@as(usize, 1), config.autoloads.len);
    try std.testing.expect(!config.autoloads[0].singleton);
    try std.testing.expectEqualStrings("res://second.gd", config.autoloads[0].path);
}
