const std = @import("std");
const Allocator = std.mem.Allocator;
const documents = @import("document_store.zig");
const workspace_index = @import("workspace_index.zig");
const references = @import("references.zig");
const rename = @import("rename.zig");
const parser = @import("parser.zig");
const engine_api = @import("engine_api.zig");
const workspace_io = @import("workspace_io.zig");
const lexer = @import("lexer.zig");
const formatter = @import("formatter.zig");
const generation_diagnostics = @import("generation_diagnostics.zig");
const return_diagnostics = @import("return_diagnostics.zig");
const type_diagnostics = @import("type_diagnostics.zig");
const completion_items = @import("completion_items.zig");
const language_completions = @import("language_completions.zig");
const annotation_arguments = @import("annotation_arguments.zig");
const native_context = @import("native_context.zig");

pub const Session = struct {
    initialized: bool = false,
    workspace_ready: bool = false,
    mirrored_scripts: bool = false,
    watch_files: bool = false,
    pending_watch_registration: bool = false,
    stopping: bool = false,
    generation: GodotGeneration = .godot4,
    catalog: ?std.json.Parsed(engine_api.Api) = null,
    root_uri: ?[]const u8 = null,
    allocator: ?Allocator = null,
    cancelled: std.ArrayListUnmanaged([]const u8) = .empty,

    pub fn deinit(self: *Session) void {
        if (self.catalog) |catalog| catalog.deinit();
        self.catalog = null;
        if (self.root_uri) |uri| self.allocator.?.free(uri);
        self.root_uri = null;
        if (self.allocator) |allocator| {
            for (self.cancelled.items) |id| allocator.free(id);
            self.cancelled.deinit(allocator);
        }
        self.cancelled = .empty;
    }

    /// Records a `$/cancelRequest` id. Requests run sequentially, so this only
    /// matters for a cancel that arrives before its request is dispatched.
    /// Cancels received before `initialize` are ignored, and the pending set
    /// is bounded so a client cannot grow it without limit.
    pub fn cancel(self: *Session, id: []const u8) void {
        const allocator = self.allocator orelse return;
        for (self.cancelled.items) |pending| {
            if (std.mem.eql(u8, pending, id)) return;
        }
        if (self.cancelled.items.len >= max_cancelled_requests) {
            allocator.free(self.cancelled.orderedRemove(0));
        }
        const owned = allocator.dupe(u8, id) catch return;
        self.cancelled.append(allocator, owned) catch {
            allocator.free(owned);
            return;
        };
    }

    /// Returns true once for a cancel recorded against `id`, removing it.
    pub fn takeCancelled(self: *Session, id: []const u8) bool {
        for (self.cancelled.items, 0..) |pending, index| {
            if (!std.mem.eql(u8, pending, id)) continue;
            const removed = self.cancelled.orderedRemove(index);
            self.allocator.?.free(removed);
            return true;
        }
        return false;
    }

    fn engine(self: *Session, allocator: Allocator) Allocator.Error!engine_api.Api {
        if (self.catalog == null) self.catalog = try engine_api.load(allocator, self.generation == .godot3);
        return self.catalog.?.value;
    }
};

const max_cancelled_requests: usize = 64;

pub const Error = Allocator.Error || std.json.Stringify.Error || error{ InvalidParams, UnknownMethod };

pub const GodotGeneration = generation_diagnostics.Generation;

pub fn generationFromOptions(options: ?std.json.Value) GodotGeneration {
    const options_map = switch (options orelse return .godot4) {
        .object => |value| value,
        else => return .godot4,
    };
    const value = options_map.get("godotVersion") orelse return .godot4;
    const text = switch (value) {
        .string => |version_text| version_text,
        else => return .godot4,
    };
    return if (std.mem.eql(u8, text, "3") or std.mem.startsWith(u8, text, "3.")) .godot3 else .godot4;
}

pub fn initializeResult(allocator: Allocator, id: std.json.Value, generation: GodotGeneration) Error![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    var json: std.json.Stringify = .{ .writer = &output.writer };
    try envelope(&json, id);
    try json.write(.{
        .capabilities = .{
            .positionEncoding = "utf-16",
            .textDocumentSync = .{ .openClose = true, .change = @as(u8, 2), .save = true, .willSaveWaitUntil = generation == .godot4 },
            .documentSymbolProvider = true,
            .definitionProvider = true,
            .declarationProvider = true,
            .referencesProvider = true,
            .documentHighlightProvider = true,
            .hoverProvider = true,
            .completionProvider = .{ .triggerCharacters = [_][]const u8{ ".", "$", "'", "\"" }, .resolveProvider = true },
            .signatureHelpProvider = .{ .triggerCharacters = [_][]const u8{ "(", "," } },
            .workspaceSymbolProvider = true,
            .renameProvider = .{ .prepareProvider = true },
            .foldingRangeProvider = true,
            .documentLinkProvider = .{ .resolveProvider = false },
            .documentFormattingProvider = true,
            .semanticTokensProvider = .{
                .legend = .{ .tokenTypes = [_][]const u8{ "nodePath", "parameter" }, .tokenModifiers = [_][]const u8{} },
                .full = true,
            },
            .experimental = .{ .nativeSymbolProvider = true, .embeddedScriptProvider = true },
        },
        .serverInfo = .{ .name = "Neo Godot Zig LSP", .version = @import("protocol.zig").backend_version },
    });
    try json.endObject();
    return output.toOwnedSlice();
}

pub fn godotCapabilities(allocator: Allocator, session: *Session) Error![]u8 {
    const api = try session.engine(allocator);
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    var json: std.json.Stringify = .{ .writer = &output.writer };
    try json.beginObject();
    try json.objectField("jsonrpc");
    try json.write("2.0");
    try json.objectField("method");
    try json.write("gdscript/capabilities");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("native_classes");
    try json.beginArray();
    for (api.classes) |class| try json.write(.{ .name = class.name, .inherits = class.inherits });
    try json.endArray();
    try json.endObject();
    try json.endObject();
    return output.toOwnedSlice();
}

pub fn registerFileWatchers(allocator: Allocator, generation: GodotGeneration) Error![]u8 {
    const Watcher = struct { globPattern: []const u8 };
    const watchers = [_]Watcher{
        .{ .globPattern = "**/project.godot" },
        .{ .globPattern = "**/*.gd" },
        .{ .globPattern = "**/*.tscn" },
        .{ .globPattern = "**/*.escn" },
        .{ .globPattern = "**/*.scn" },
        .{ .globPattern = "**/*.tres" },
        .{ .globPattern = "**/*.res" },
        .{ .globPattern = "**/*.gd.uid" },
    };
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    var json: std.json.Stringify = .{ .writer = &output.writer };
    try json.write(.{
        .jsonrpc = "2.0",
        .id = "neo-godot/watch-files",
        .method = "client/registerCapability",
        .params = .{ .registrations = .{.{
            .id = "neo-godot/watch-files",
            .method = "workspace/didChangeWatchedFiles",
            .registerOptions = .{ .watchers = watchers[0..if (generation == .godot3) watchers.len - 1 else watchers.len] },
        }} },
    });
    return output.toOwnedSlice();
}

test "Godot capabilities publish the selected catalog with the official notification shape" {
    for ([_]GodotGeneration{ .godot3, .godot4 }) |generation| {
        var session = Session{ .generation = generation };
        defer session.deinit();
        const body = try godotCapabilities(std.testing.allocator, &session);
        defer std.testing.allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
        defer parsed.deinit();
        const message = parsed.value.object;
        try std.testing.expectEqualStrings("2.0", message.get("jsonrpc").?.string);
        try std.testing.expectEqualStrings("gdscript/capabilities", message.get("method").?.string);
        try std.testing.expect(!message.contains("id") and !message.contains("result"));
        const classes = message.get("params").?.object.get("native_classes").?.array.items;
        const api = session.catalog.?.value;
        try std.testing.expectEqual(api.classes.len, classes.len);
        for (classes, api.classes) |class, expected| {
            try std.testing.expectEqual(@as(usize, 2), class.object.count());
            try std.testing.expectEqualStrings(expected.name, class.object.get("name").?.string);
            try std.testing.expectEqualStrings(expected.inherits, class.object.get("inherits").?.string);
        }
        try std.testing.expect(engine_api.findClass(api, if (generation == .godot3) "Spatial" else "Node3D") != null);
        try std.testing.expect(engine_api.findClass(api, if (generation == .godot3) "Node3D" else "Spatial") == null);
    }
}

test "initialize advertises semantic tokens with the node path and parameter legend" {
    const body = try initializeResult(std.testing.allocator, .{ .integer = 7 }, .godot4);
    defer std.testing.allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const provider = parsed.value.object.get("result").?.object.get("capabilities").?.object.get("semanticTokensProvider").?.object;
    const legend = provider.get("legend").?.object;
    const types = legend.get("tokenTypes").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), types.len);
    try std.testing.expectEqualStrings("nodePath", types[0].string);
    try std.testing.expectEqualStrings("parameter", types[1].string);
    try std.testing.expectEqual(@as(usize, 0), legend.get("tokenModifiers").?.array.items.len);
    try std.testing.expect(provider.get("full").?.bool);
}

test "semantic tokens encode node path literals and parameter bindings relative to the previous token" {
    const Decoded = struct { line: usize, start: usize, length: usize, kind: usize };
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const source = "func heal(health: int) -> void:\n\tvar other = health\n\thealth += 1\n\tget_node(\"Player/Camera\")\n";
    _ = try store.put("file:///tokens.gd", std.unicode.utf8ToUtf16LeStringLiteral(source), 1);

    var session: Session = .{ .initialized = true };
    defer session.deinit();
    var request_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer request_arena.deinit();
    const params = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"textDocument\":{\"uri\":\"file:///tokens.gd\"}}", .{});
    defer params.deinit();
    const response = try request(std.Io.Threaded.global_single_threaded.io(), std.testing.allocator, request_arena.allocator(), .{ .integer = 3 }, "textDocument/semanticTokens/full", params.value, &store, null, &session);
    defer std.testing.allocator.free(response);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
    defer parsed.deinit();
    const data = parsed.value.object.get("result").?.object.get("data").?.array.items;
    try std.testing.expectEqual(@as(usize, 20), data.len);

    var decoded: std.ArrayList(Decoded) = .empty;
    defer decoded.deinit(std.testing.allocator);
    var line: usize = 0;
    var character: usize = 0;
    var index: usize = 0;
    while (index < data.len) : (index += 5) {
        const delta_line: usize = @intCast(data[index].integer);
        const delta_character: usize = @intCast(data[index + 1].integer);
        line += delta_line;
        character = if (delta_line == 0) character + delta_character else delta_character;
        try decoded.append(std.testing.allocator, .{ .line = line, .start = character, .length = @intCast(data[index + 2].integer), .kind = @intCast(data[index + 3].integer) });
        try std.testing.expectEqual(@as(i64, 0), data[index + 4].integer);
    }
    try std.testing.expectEqual(@as(usize, 4), decoded.items.len);
    try std.testing.expectEqual(Decoded{ .line = 0, .start = 10, .length = 6, .kind = 1 }, decoded.items[0]);
    try std.testing.expectEqual(Decoded{ .line = 1, .start = 13, .length = 6, .kind = 1 }, decoded.items[1]);
    try std.testing.expectEqual(Decoded{ .line = 2, .start = 1, .length = 6, .kind = 1 }, decoded.items[2]);
    try std.testing.expectEqual(Decoded{ .line = 3, .start = 10, .length = 15, .kind = 0 }, decoded.items[3]);
}

fn parseNativeSymbol(allocator: Allocator, api: engine_api.Api, owner: []const u8, name: []const u8) Error!std.json.Parsed(std.json.Value) {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output: std.Io.Writer.Allocating = .init(arena);
    defer output.deinit();
    var json: std.json.Stringify = .{ .writer = &output.writer };
    try nativeSymbol(&json, arena, api, owner, name);
    return std.json.parseFromSlice(std.json.Value, allocator, output.written(), .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => unreachable,
    };
}

test "native symbols follow the official detail and children format" {
    var session = Session{ .generation = .godot4 };
    defer session.deinit();
    const api = try session.engine(std.testing.allocator);

    const class = try parseNativeSymbol(std.testing.allocator, api, "Control", "");
    defer class.deinit();
    const class_object = class.value.object;
    try std.testing.expectEqualStrings("Control", class_object.get("name").?.string);
    try std.testing.expectEqualStrings("<Native> class Control extends CanvasItem", class_object.get("detail").?.string);
    try std.testing.expectEqual(@as(i64, 5), class_object.get("kind").?.integer);
    const children = class_object.get("children").?.array.items;
    var constants: usize = 0;
    var properties: usize = 0;
    var functions: usize = 0;
    for (children) |child| {
        const entry = child.object;
        const detail = entry.get("detail").?.string;
        try std.testing.expectEqualStrings("Control", entry.get("native_class").?.string);
        if (entry.get("kind").?.integer == 14) {
            constants += 1;
            // const Control.NAME: Type (the engine data carries no values)
            try std.testing.expect(std.mem.startsWith(u8, detail, "const Control."));
            try std.testing.expect(std.mem.indexOfScalar(u8, detail, ':') != null);
        } else if (entry.get("kind").?.integer == 7) {
            properties += 1;
            try std.testing.expect(std.mem.startsWith(u8, detail, "var Control."));
            try std.testing.expect(std.mem.indexOfScalar(u8, detail, ':') != null);
        } else if (entry.get("kind").?.integer == 6) {
            functions += 1;
            try std.testing.expect(std.mem.startsWith(u8, detail, "func Control."));
            // The return type may be `void`, a class or an array type such as `Node[]`.
            try std.testing.expect(std.mem.indexOf(u8, detail, ") -> ") != null);
            const parameters = entry.get("children").?.array.items;
            const member = engine_api.findMember(api, "Control", entry.get("name").?.string) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(member.parameters.len, parameters.len);
            for (parameters, member.parameters) |parameter, expected| {
                try std.testing.expectEqualStrings(expected.name, parameter.object.get("name").?.string);
                try std.testing.expectEqual(@as(i64, 13), parameter.object.get("kind").?.integer);
                try std.testing.expectEqualStrings(expected.type, parameter.object.get("detail").?.string);
            }
        } else if (entry.get("kind").?.integer == 10) {
            // enum Control.FocusMode: the TS documentation builder keeps these as
            // anchors for [enum Name] references, although the official server
            // does not emit enum children.
            try std.testing.expect(std.mem.startsWith(u8, detail, "enum Control."));
        }
    }
    try std.testing.expect(constants > 0 and properties > 0 and functions > 0);

    const member = try parseNativeSymbol(std.testing.allocator, api, "Control", "grab_focus");
    defer member.deinit();
    try std.testing.expectEqualStrings("grab_focus", member.value.object.get("name").?.string);
    try std.testing.expect(std.mem.startsWith(u8, member.value.object.get("detail").?.string, "func Control.grab_focus("));
    try std.testing.expectEqual(@as(i64, 6), member.value.object.get("kind").?.integer);
    try std.testing.expect(member.value.object.get("children") != null);

    const unknown = try parseNativeSymbol(std.testing.allocator, api, "Control", "not_a_member");
    defer unknown.deinit();
    try std.testing.expectEqual(std.json.Value.null, unknown.value);
}

test "native constructors are Constructor symbols of the class" {
    var session = Session{ .generation = .godot4 };
    defer session.deinit();
    const api = try session.engine(std.testing.allocator);
    const class = try parseNativeSymbol(std.testing.allocator, api, "Vector2", "");
    defer class.deinit();
    var constructors: usize = 0;
    for (class.value.object.get("children").?.array.items) |child| {
        const entry = child.object;
        if (entry.get("kind").?.integer != 9) continue;
        constructors += 1;
        try std.testing.expectEqualStrings("Vector2", entry.get("name").?.string);
        try std.testing.expect(std.mem.startsWith(u8, entry.get("detail").?.string, "func Vector2.Vector2("));
        try std.testing.expect(entry.get("children") != null);
    }
    const expected = engine_api.findClass(api, "Vector2").?.constructors orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(expected.len, constructors);
}

fn envelope(json: *std.json.Stringify, id: std.json.Value) Error!void {
    try json.beginObject();
    try json.objectField("jsonrpc");
    try json.write("2.0");
    try json.objectField("id");
    try json.write(id);
    try json.objectField("result");
}

fn object(value: std.json.Value) Error!std.json.ObjectMap {
    return switch (value) {
        .object => |map| map,
        else => error.InvalidParams,
    };
}

fn field(map: std.json.ObjectMap, name: []const u8) Error!std.json.Value {
    return map.get(name) orelse error.InvalidParams;
}

fn string(value: std.json.Value) Error![]const u8 {
    return switch (value) {
        .string => |text| text,
        else => error.InvalidParams,
    };
}

fn optionalBoolean(map: std.json.ObjectMap, name: []const u8) Error!bool {
    return switch (map.get(name) orelse return false) {
        .bool => |value| value,
        else => error.InvalidParams,
    };
}

fn formattingOptions(params: std.json.ObjectMap) Error!formatter.Options {
    const options = try object(try field(params, "options"));
    const tab_size = switch (try field(options, "tabSize")) {
        .integer => |value| value,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch return error.InvalidParams,
        else => return error.InvalidParams,
    };
    if (tab_size <= 0 or tab_size > std.math.maxInt(u32)) return error.InvalidParams;
    const insert_spaces = switch (try field(options, "insertSpaces")) {
        .bool => |value| value,
        else => return error.InvalidParams,
    };
    return .{
        .insert_final_newline = try optionalBoolean(options, "insertFinalNewline"),
        .trim_final_newlines = try optionalBoolean(options, "trimFinalNewlines"),
        .trim_trailing_whitespace = try optionalBoolean(options, "trimTrailingWhitespace"),
        .tab_size = @intCast(tab_size),
        .insert_spaces = insert_spaces,
        .max_line_length = try formattingInteger(options, "maxLineLength", 100, 40, 240),
        .continuation_indent_level = try formattingInteger(options, "continuationIndentLevel", 1, 1, 4),
    };
}

fn formattingInteger(options: std.json.ObjectMap, name: []const u8, fallback: usize, minimum: usize, maximum: usize) Error!usize {
    const value = options.get(name) orelse return fallback;
    const integer = switch (value) {
        .integer => |number| number,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch return error.InvalidParams,
        else => return error.InvalidParams,
    };
    return @intCast(std.math.clamp(integer, @as(i64, @intCast(minimum)), @as(i64, @intCast(maximum))));
}

fn utf8(arena: Allocator, text: []const u16) Allocator.Error![]const u8 {
    return std.unicode.utf16LeToUtf8Alloc(arena, text) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => try arena.dupe(u8, "\xef\xbf\xbd"),
    };
}

fn writeRange(json: *std.json.Stringify, range: parser.Range) Error!void {
    try json.write(.{
        .start = .{ .line = range.start.line, .character = range.start.character },
        .end = .{ .line = range.end.line, .character = range.end.character },
    });
}

fn writeLocation(json: *std.json.Stringify, uri: []const u8, range: parser.Range) Error!void {
    try json.beginObject();
    try json.objectField("uri");
    try json.write(uri);
    try json.objectField("range");
    try writeRange(json, range);
    try json.endObject();
}

fn symbolKind(kind: []const u8) u8 {
    const kinds = [_]struct { name: []const u8, value: u8 }{
        .{ .name = "class", .value = 5 },     .{ .name = "class_name", .value = 5 },
        .{ .name = "function", .value = 12 }, .{ .name = "variable", .value = 13 },
        .{ .name = "constant", .value = 14 }, .{ .name = "signal", .value = 24 },
        .{ .name = "enum", .value = 10 },     .{ .name = "enum_member", .value = 22 },
    };
    for (kinds) |entry| {
        if (std.mem.eql(u8, kind, entry.name)) return entry.value;
    }
    return 13;
}

fn writeSymbol(json: *std.json.Stringify, arena: Allocator, uri: []const u8, symbol: documents.Symbol) Error!void {
    try json.beginObject();
    try json.objectField("name");
    try json.write(try utf8(arena, symbol.name));
    try json.objectField("kind");
    try json.write(symbolKind(symbol.kind));
    try json.objectField("location");
    try writeLocation(json, uri, symbol.range);
    try json.endObject();
}

fn positionAt(source: []const u16, offset: usize) parser.Position {
    const bounded = @min(offset, source.len);
    var line: usize = 0;
    var line_start: usize = 0;
    var index: usize = 0;
    while (index < bounded) : (index += 1) {
        if (source[index] == '\r' or source[index] == '\n') {
            if (source[index] == '\r' and index + 1 < bounded and source[index + 1] == '\n') index += 1;
            line += 1;
            line_start = index + 1;
        }
    }
    return .{ .offset = bounded, .line = line, .character = bounded - line_start };
}

fn symbolSelectionRange(source: []const u16, symbol: documents.Symbol) parser.Range {
    const start = positionAt(source, symbol.name_offset);
    const end = positionAt(source, symbol.name_offset + symbol.name.len);
    return .{ .start = start, .end = end };
}

const SemanticToken = struct { start: usize, end: usize, kind: u32 };

fn isNodePathCall(source: []const u16, tokens: []const lexer.Token, string_index: usize) bool {
    if (string_index < 2 or tokens[string_index - 1].kind != .punctuation or source[tokens[string_index - 1].start] != '(') return false;
    const callee = tokens[string_index - 2];
    if (callee.kind != .identifier) return false;
    const names = [_][]const u8{ "get_node", "has_node", "find_node", "get_node_or_null", "has_node_and_resource" };
    for (names) |name| {
        if (callee.end - callee.start != name.len) continue;
        var matches = true;
        for (source[callee.start..callee.end], name) |unit, byte| if (unit != byte) {
            matches = false;
            break;
        };
        if (matches) return true;
    }
    return false;
}

fn semanticTokens(json: *std.json.Stringify, allocator: Allocator, document: *const documents.Document) Error!void {
    const tokens = try lexer.lex(allocator, document.source);
    var semantic: std.ArrayList(SemanticToken) = .empty;
    const snapshot = try references.bindingSnapshot(allocator, document);
    const parameter_offsets = try allocator.alloc(bool, document.source.len);
    @memset(parameter_offsets, false);
    collectParameterOffsets(document.parsed.script.declarations, parameter_offsets);
    for (snapshot.tokens, snapshot.declarations) |token, declaration| {
        if (token.kind != .identifier or declaration == null or declaration.? >= parameter_offsets.len) continue;
        if (!parameter_offsets[declaration.?]) continue;
        try semantic.append(allocator, .{ .start = token.start, .end = @min(token.end, document.source.len), .kind = 1 });
    }
    for (tokens, 0..) |token, index| {
        if (token.kind == .string and isNodePathCall(document.source, tokens, index))
            try semantic.append(allocator, .{ .start = token.start, .end = token.end, .kind = 0 });
    }
    std.mem.sort(SemanticToken, semantic.items, {}, struct {
        fn lessThan(_: void, left: SemanticToken, right: SemanticToken) bool {
            return left.start < right.start;
        }
    }.lessThan);
    try json.beginObject();
    try json.objectField("data");
    try json.beginArray();
    var previous_line: usize = 0;
    var previous_character: usize = 0;
    for (semantic.items) |token| {
        const position = positionAt(document.source, token.start);
        const delta_line = position.line - previous_line;
        const delta_character = if (delta_line == 0) position.character - previous_character else position.character;
        try json.write(delta_line);
        try json.write(delta_character);
        try json.write(token.end - token.start);
        try json.write(token.kind);
        try json.write(@as(u32, 0));
        previous_line = position.line;
        previous_character = position.character;
    }
    try json.endArray();
    try json.endObject();
}

fn collectParameterOffsets(declarations: []const parser.Declaration, offsets: []bool) void {
    for (declarations) |declaration| {
        for (declaration.parameters) |parameter| {
            if (parameter.range.start.offset < offsets.len) offsets[parameter.range.start.offset] = true;
        }
        collectParameterOffsets(declaration.declarations, offsets);
    }
}

fn writeHierarchicalSymbol(json: *std.json.Stringify, arena: Allocator, source: []const u16, symbols: []const documents.Symbol, index: usize) Error!void {
    const symbol = symbols[index];
    try json.beginObject();
    try json.objectField("name");
    try json.write(try utf8(arena, symbol.name));
    try json.objectField("detail");
    try json.write(try utf8(arena, symbol.detail));
    try json.objectField("kind");
    try json.write(symbolKind(symbol.kind));
    try json.objectField("deprecated");
    try json.write(false);
    try json.objectField("range");
    try writeRange(json, symbol.range);
    try json.objectField("selectionRange");
    try writeRange(json, symbolSelectionRange(source, symbol));

    var child_count: usize = 0;
    for (symbols) |child| if (child.parent != null and child.parent.? == index) {
        child_count += 1;
    };
    if (child_count != 0) {
        try json.objectField("children");
        try json.beginArray();
        for (symbols, 0..) |child, child_index| {
            if (child.parent != null and child.parent.? == index)
                try writeHierarchicalSymbol(json, arena, source, symbols, child_index);
        }
        try json.endArray();
    }
    try json.endObject();
}

fn writeGodot3Symbol(json: *std.json.Stringify, arena: Allocator, uri: []const u8, symbols: []const documents.Symbol, symbol: documents.Symbol) Error!void {
    try json.beginObject();
    try json.objectField("name");
    try json.write(try utf8(arena, symbol.name));
    try json.objectField("kind");
    try json.write(symbolKind(symbol.kind));
    try json.objectField("location");
    try writeLocation(json, uri, symbol.range);
    if (symbol.parent) |parent| {
        try json.objectField("containerName");
        try json.write(try utf8(arena, symbols[parent].name));
    }
    try json.endObject();
}

pub fn request(
    io: std.Io,
    allocator: Allocator,
    arena: Allocator,
    id: std.json.Value,
    method: []const u8,
    params_value: std.json.Value,
    store: *documents.Store,
    workspace: ?*workspace_index.Store,
    session: *Session,
) Error![]u8 {
    const supported = [_][]const u8{
        "workspace/symbol",               "textDocument/nativeSymbol", "textDocument/documentSymbol",    "textDocument/documentLink",
        "textDocument/foldingRange",      "textDocument/definition",   "textDocument/declaration",       "textDocument/references",
        "textDocument/documentHighlight", "textDocument/hover",        "textDocument/completion",        "textDocument/signatureHelp",
        "textDocument/prepareRename",     "textDocument/rename",       "completionItem/resolve",         "textDocument/willSaveWaitUntil",
        "textDocument/formatting",        "textDocument/codeLens",     "textDocument/colorPresentation", "textDocument/semanticTokens/full",
        "gdscript/embeddedScript",
    };
    var recognized = false;
    for (supported) |name| if (std.mem.eql(u8, method, name)) {
        recognized = true;
        break;
    };
    if (!recognized) return error.UnknownMethod;
    if (std.mem.eql(u8, method, "textDocument/willSaveWaitUntil") and session.generation != .godot4) return error.UnknownMethod;
    const params = try object(params_value);
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    var json: std.json.Stringify = .{ .writer = &output.writer };
    try envelope(&json, id);
    if (std.mem.eql(u8, method, "completionItem/resolve")) {
        const context = completion_items.Context{
            .allocator = arena,
            .store = store,
            .workspace = workspace,
            .api = try session.engine(store.allocator),
            .godot3 = session.generation == .godot3,
            .use_single_quotes = if (workspace) |index| index.project.use_single_quotes else false,
        };
        try context.resolve(&json, params);
        try json.endObject();
        return output.toOwnedSlice();
    }
    if (std.mem.eql(u8, method, "workspace/symbol")) {
        const needle = try string(try field(params, "query"));
        try json.beginArray();
        if (workspace) |index| {
            var iterator = index.files.iterator();
            while (iterator.next()) |entry| for (entry.value_ptr.document.symbols) |symbol| {
                const name = try utf8(arena, symbol.name);
                if (std.mem.indexOf(u8, name, needle) != null) try writeSymbol(&json, arena, entry.key_ptr.*, symbol);
            };
        }
        try json.endArray();
    } else if (std.mem.eql(u8, method, "textDocument/nativeSymbol")) {
        const owner = try string(try field(params, "native_class"));
        const name = try string(try field(params, "symbol_name"));
        try nativeSymbol(&json, arena, try session.engine(store.allocator), owner, name);
    } else {
        const text_document = try object(try field(params, "textDocument"));
        const uri = try string(try field(text_document, "uri"));
        if (std.mem.eql(u8, method, "textDocument/codeLens") or std.mem.eql(u8, method, "textDocument/colorPresentation")) {
            try json.beginArray();
            try json.endArray();
            try json.endObject();
            return output.toOwnedSlice();
        }
        const embedded = std.mem.indexOfScalar(u8, uri, '#') != null;
        const indexed = if (workspace) |index| index.files.getPtr(uri) else null;
        if (std.mem.eql(u8, method, "gdscript/embeddedScript")) {
            if (embedded and indexed != null) {
                try json.write(.{ .text = try utf8(arena, indexed.?.document.source) });
            } else {
                try json.write(null);
            }
            try json.endObject();
            return output.toOwnedSlice();
        }
        const document = store.documents.getPtr(uri) orelse if (indexed) |file| &file.document else return error.InvalidParams;
        if (std.mem.eql(u8, method, "textDocument/semanticTokens/full")) {
            try semanticTokens(&json, arena, document);
            try json.endObject();
            return output.toOwnedSlice();
        }
        if (std.mem.eql(u8, method, "textDocument/formatting")) {
            const options = try formattingOptions(params);
            try json.beginArray();
            if (!embedded) {
                const source = try utf8(arena, document.source);
                const formatted = try formatter.format(arena, source, options);
                if (!std.mem.eql(u8, source, formatted)) {
                    try json.write(.{
                        .range = .{
                            .start = .{ .line = 0, .character = 0 },
                            .end = .{ .line = document.parsed.script.range.end.line, .character = document.parsed.script.range.end.character },
                        },
                        .newText = formatted,
                    });
                }
            }
            try json.endArray();
        } else if (std.mem.eql(u8, method, "textDocument/willSaveWaitUntil")) {
            try json.beginArray();
            try json.endArray();
        } else if (std.mem.eql(u8, method, "textDocument/documentSymbol")) {
            try json.beginArray();
            if (session.generation == .godot3) {
                for (document.symbols) |symbol| try writeGodot3Symbol(&json, arena, uri, document.symbols, symbol);
            } else {
                for (document.symbols, 0..) |symbol, index| {
                    if (symbol.parent == null) try writeHierarchicalSymbol(&json, arena, document.source, document.symbols, index);
                }
            }
            try json.endArray();
        } else if (std.mem.eql(u8, method, "textDocument/documentLink")) {
            try documentLinks(&json, io, arena, session.root_uri, uri, document, workspace, session.generation == .godot3);
        } else if (std.mem.eql(u8, method, "textDocument/foldingRange")) {
            try foldingRanges(&json, document.symbols);
        } else {
            const position = positionFromValue(try field(params, "position")) orelse return error.InvalidParams;
            const offset = offsetAt(document.source, position.line, position.character) orelse return error.InvalidParams;
            try query(&json, .{ .arena = arena, .method = method, .params = params, .uri = uri, .document = document, .offset = offset, .store = store, .workspace = workspace, .api = try session.engine(store.allocator), .generation = session.generation });
        }
    }
    try json.endObject();
    return output.toOwnedSlice();
}

pub fn foldingRanges(json: *std.json.Stringify, symbols: []const documents.Symbol) std.json.Stringify.Error!void {
    try json.beginArray();
    for (symbols) |symbol| {
        if (symbol.range.end.line <= symbol.range.start.line) continue;
        const end_line = symbol.range.end.line - @as(usize, if (symbol.range.end.character == 0) 1 else 0);
        if (end_line > symbol.range.start.line) try json.write(.{ .startLine = symbol.range.start.line, .endLine = end_line, .kind = "region" });
    }
    try json.endArray();
}

const Query = struct {
    arena: Allocator,
    method: []const u8,
    params: std.json.ObjectMap,
    uri: []const u8,
    document: *const documents.Document,
    offset: usize,
    store: *documents.Store,
    workspace: ?*workspace_index.Store,
    api: engine_api.Api,
    generation: GodotGeneration,
};

fn query(json: *std.json.Stringify, input: Query) Error!void {
    const arena = input.arena;
    const method = input.method;
    const params = input.params;
    const uri = input.uri;
    const document = input.document;
    const offset = input.offset;
    const workspace = input.workspace;
    const api = input.api;
    if (std.mem.eql(u8, method, "textDocument/prepareRename") or std.mem.eql(u8, method, "textDocument/rename")) {
        if (std.mem.indexOfScalar(u8, uri, '#') != null) {
            try json.write(null);
            return;
        }
        const found = try references.referencesAt(arena, document, offset, true);
        var selected: ?parser.Range = null;
        for (found.references) |reference| if (reference.range.start.offset <= offset and offset <= reference.range.end.offset) {
            selected = reference.range;
            break;
        };
        var linked: ?workspace_index.Query = null;
        if (workspace) |index| {
            linked = index.query(index.revision, uri, offset, false, true) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidParams,
            };
            for (linked.?.locations) |location| {
                if (std.mem.indexOfScalar(u8, location.uri, '#') != null) {
                    try json.write(null);
                    return;
                }
                if (std.mem.eql(u8, location.uri, uri) and location.range.start.offset <= offset and offset <= location.range.end.offset) {
                    selected = location.range;
                }
            }
        }
        const range = selected orelse {
            try json.write(null);
            return;
        };
        if (std.mem.endsWith(u8, method, "/prepareRename")) {
            try writeRange(json, range);
            return;
        }
        const replacement = try string(try field(params, "newName"));
        if (!rename.isValidIdentifier(replacement, input.generation)) return error.InvalidParams;
        try json.beginObject();
        try json.objectField("changes");
        try json.beginObject();
        if (linked != null and linked.?.resolved) {
            var written = std.StringHashMap(void).init(arena);
            for (linked.?.locations) |location| {
                if (written.contains(location.uri)) continue;
                try written.put(location.uri, {});
                try json.objectField(location.uri);
                try json.beginArray();
                for (linked.?.locations) |edit| {
                    if (!std.mem.eql(u8, edit.uri, location.uri)) continue;
                    try writeEdit(json, edit.range, replacement);
                }
                try json.endArray();
            }
        } else {
            try json.objectField(uri);
            try json.beginArray();
            for (found.references) |reference| try writeEdit(json, reference.range, replacement);
            try json.endArray();
        }
        try json.endObject();
        try json.endObject();
    } else if (std.mem.eql(u8, method, "textDocument/definition") or std.mem.eql(u8, method, "textDocument/declaration") or std.mem.eql(u8, method, "textDocument/references")) {
        const definitions = !std.mem.endsWith(u8, method, "/references");
        var include_declaration = true;
        if (!definitions) {
            const context = try object(try field(params, "context"));
            include_declaration = switch (try field(context, "includeDeclaration")) {
                .bool => |value| value,
                else => return error.InvalidParams,
            };
        }
        try json.beginArray();
        var resolved = false;
        if (workspace) |index| {
            const result = index.query(index.revision, uri, offset, definitions, include_declaration) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidParams,
            };
            resolved = result.resolved;
            for (result.locations) |location| try writeLocation(json, location.uri, location.range);
        }
        if (!resolved) {
            if (definitions) {
                const result = try references.definitionAt(arena, document, offset);
                if (result.definition) |definition| try writeLocation(json, uri, definition.range);
            } else {
                const result = try references.referencesAt(arena, document, offset, include_declaration);
                for (result.references) |reference| try writeLocation(json, uri, reference.range);
            }
        }
        try json.endArray();
    } else if (std.mem.eql(u8, method, "textDocument/documentHighlight")) {
        const result = try references.referencesAt(arena, document, offset, true);
        try json.beginArray();
        for (result.references) |reference| {
            try json.beginObject();
            try json.objectField("range");
            try writeRange(json, reference.range);
            try json.endObject();
        }
        try json.endArray();
    } else if (std.mem.eql(u8, method, "textDocument/hover")) {
        const result = try references.hoverAt(arena, document, offset);
        const script_hover = try workspaceHover(workspace, uri, offset) orelse result.hover;
        if (script_hover) |hover| {
            try json.beginObject();
            try json.objectField("contents");
            try json.write(.{ .kind = "plaintext", .value = try utf8(arena, hover.detail) });
            try json.objectField("range");
            try writeRange(json, hover.range);
            try json.endObject();
        } else {
            const context = try engineContext(arena, document, offset, workspace, uri, api);
            if (engineMember(api, context)) |member| {
                try json.write(.{ .contents = .{ .kind = "plaintext", .value = member.documentation } });
            } else if (!context.member and engine_api.findClass(api, context.name) != null) {
                try json.write(.{ .contents = .{ .kind = "plaintext", .value = engine_api.findClass(api, context.name).?.documentation } });
            } else try json.write(null);
        }
    } else if (std.mem.eql(u8, method, "textDocument/completion")) {
        if (workspace) |index| if (try index.scenePathCompletions(arena, uri, offset, api)) |paths| {
            try json.beginObject();
            try json.objectField("isIncomplete");
            try json.write(false);
            try json.objectField("items");
            try json.beginArray();
            const start = positionAt(document.source, paths.start);
            const end = positionAt(document.source, paths.end);
            for (paths.items) |item| try json.write(.{
                .label = item.label,
                .kind = @as(u8, 17),
                .textEdit = .{ .range = .{
                    .start = .{ .line = start.line, .character = start.character },
                    .end = .{ .line = end.line, .character = end.character },
                }, .newText = item.text },
            });
            try json.endArray();
            try json.endObject();
            return;
        };
        if (try annotation_arguments.complete(arena, .{ .query = .{ .source = document.source, .offset = offset }, .api = api, .workspace = workspace, .uri = uri })) |result| {
            try writeAnnotationArguments(json, .{ .source = document.source, .result = result });
            return;
        }
        const language_context = try language_completions.context(arena, .{ .source = document.source, .offset = offset });
        const language_items = try language_completions.items(arena, .{
            .context = language_context,
            .generation = if (std.mem.startsWith(u8, api.version, "3.")) .godot3 else .godot4,
        });
        if (language_context.mode == .annotation) {
            try json.write(.{ .isIncomplete = false, .items = language_items });
            return;
        }
        const result = try references.completionAt(arena, document, offset);
        const context = try engineContext(arena, document, offset, workspace, uri, api);
        const completion_context = completion_items.Context{ .allocator = arena, .store = input.store, .workspace = workspace, .api = api };
        const trigger = params.get("context") orelse .null;
        try json.beginObject();
        try json.objectField("isIncomplete");
        try json.write(false);
        try json.objectField("items");
        try json.beginArray();
        for (result.completions) |completion| {
            try completion_context.writeCandidate(json, .{ .completion = completion, .uri = uri, .document = document, .context = trigger });
        }
        const prefix = try utf8(arena, document.source[context.start..offset]);
        var seen = std.StringHashMap(void).init(arena);
        for (result.completions) |completion| try seen.put(try utf8(arena, completion.name), {});
        if (workspace) |index| {
            const candidates = index.completions(uri, offset) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidParams,
            };
            for (candidates) |candidate| {
                const name = try utf8(arena, candidate.name);
                if (!std.mem.startsWith(u8, name, prefix) or seen.contains(name)) continue;
                try seen.put(name, {});
                try completion_context.writeCandidate(json, .{ .completion = candidate, .uri = uri, .document = document, .context = trigger });
            }
        }
        if (context.owner) |owner| try engineCompletions(json, .{ .api = api, .owner = owner, .prefix = prefix, .seen = &seen, .trigger = trigger });
        if (!context.member) {
            try engineCompletions(json, .{ .api = api, .owner = "@GDScript", .prefix = prefix, .seen = &seen, .trigger = trigger });
            try engineCompletions(json, .{ .api = api, .owner = "@GlobalScope", .prefix = prefix, .seen = &seen, .trigger = trigger });
            for (api.classes) |class| {
                if (std.mem.startsWith(u8, class.name, "@") or !std.mem.startsWith(u8, class.name, prefix) or seen.contains(class.name)) continue;
                try json.write(.{ .label = class.name, .kind = @as(u8, 7), .detail = class.documentation, .data = .{ .native_class = class.name } });
            }
        }
        for (language_items) |item| {
            if (seen.contains(item.label)) continue;
            try seen.put(item.label, {});
            try json.write(item);
        }
        try json.endArray();
        try json.endObject();
    } else if (std.mem.eql(u8, method, "textDocument/signatureHelp")) {
        const result = try references.signatureAt(arena, document, offset);
        const script_signature = result.signature orelse try workspaceSignature(arena, workspace, uri, document, offset);
        if (script_signature) |signature| {
            try json.beginObject();
            try json.objectField("activeSignature");
            try json.write(@as(u8, 0));
            try json.objectField("activeParameter");
            try json.write(signature.active_parameter);
            try json.objectField("signatures");
            try json.beginArray();
            try json.beginObject();
            try json.objectField("label");
            try json.write(try utf8(arena, signature.label));
            try json.objectField("parameters");
            try json.beginArray();
            for (signature.parameters) |parameter| try json.write(.{ .label = try utf8(arena, parameter) });
            try json.endArray();
            try json.endObject();
            try json.endArray();
            try json.endObject();
        } else if (try references.callContextAt(arena, document, offset)) |call| {
            const context = try engineContext(arena, document, call.name_offset, workspace, uri, api);
            if (engineMember(api, context)) |member| {
                if (!std.mem.eql(u8, member.kind, "function")) {
                    try json.write(null);
                } else {
                    try json.write(.{
                        .activeSignature = @as(u8, 0),
                        .activeParameter = if (member.parameters.len == 0) 0 else @min(call.active_parameter, member.parameters.len - 1),
                        .signatures = [_]struct { label: []const u8, documentation: []const u8, parameters: []const SignatureParameter }{.{
                            .label = try memberLabel(arena, member),
                            .documentation = member.documentation,
                            .parameters = try parameterLabels(arena, member),
                        }},
                    });
                }
            } else try json.write(null);
        } else try json.write(null);
    } else return error.UnknownMethod;
}

const SignatureParameter = struct { label: []const u8 };

fn workspaceHover(workspace: ?*workspace_index.Store, uri: []const u8, offset: usize) Error!?references.Hover {
    const index = workspace orelse return null;
    const resolved = index.query(index.revision, uri, offset, true, true) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidParams,
    };
    if (resolved.locations.len != 1) return null;
    const location = resolved.locations[0];
    const origin = index.files.getPtr(uri) orelse return null;
    var range: ?parser.Range = null;
    for (origin.snapshot.tokens) |token| {
        if (token.kind == .identifier and token.start <= offset and offset <= token.end) {
            range = .{
                .start = .{ .offset = token.start, .line = token.line, .character = token.character },
                .end = .{ .offset = token.end, .line = token.line, .character = token.character + token.end - token.start },
            };
            break;
        }
    }
    if (resolved.autoload) |autoload| return .{ .name = autoload.name, .detail = autoload.detail, .kind = "constant", .range = range orelse return null };
    const file = index.files.getPtr(location.uri) orelse return null;
    for (file.document.symbols) |symbol| {
        if (symbol.name_offset != location.range.start.offset) continue;
        return .{ .name = symbol.name, .detail = symbol.detail, .kind = symbol.kind, .range = range orelse return null };
    }
    return null;
}

fn writeAnnotationArguments(json: *std.json.Stringify, input: struct { source: []const u16, result: annotation_arguments.Result }) Error!void {
    try json.beginObject();
    try json.objectField("isIncomplete");
    try json.write(false);
    try json.objectField("items");
    try json.beginArray();
    const start = positionAt(input.source, input.result.context.start);
    const end = positionAt(input.source, input.result.context.end);
    for (input.result.items) |item| {
        try json.write(.{ .label = item.label, .kind = item.kind, .insertText = item.insertText, .textEdit = .{
            .range = .{ .start = .{ .line = start.line, .character = start.character }, .end = .{ .line = end.line, .character = end.character } },
            .newText = item.insertText,
        } });
    }
    try json.endArray();
    try json.endObject();
}

fn workspaceSignature(arena: Allocator, workspace: ?*workspace_index.Store, uri: []const u8, document: *const documents.Document, offset: usize) Error!?references.Signature {
    const index = workspace orelse return null;
    const call = (try references.callContextAt(arena, document, offset)) orelse return null;
    const resolved = index.query(index.revision, uri, call.name_offset, true, true) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidParams,
    };
    if (resolved.locations.len != 1) return null;
    const location = resolved.locations[0];
    const declaring = index.files.getPtr(location.uri) orelse return null;
    return references.signatureForDeclaration(arena, &declaring.document, location.range.start.offset, call.active_parameter);
}

const LinkLiteral = struct { text: []const u8, length: usize };

fn linkLiteral(arena: Allocator, literal: []const u16, delimiter: usize, godot3: bool, raw: bool) Error!?LinkLiteral {
    if (literal.len <= delimiter * 2) return null;
    const quote = literal[0];
    if (godot3 and delimiter == 3 and quote == '\'') return null;
    const decoded = try arena.alloc(u16, literal.len - delimiter * 2);
    var cursor = delimiter;
    var length: usize = 0;
    while (cursor < literal.len) {
        const unit = literal[cursor];
        if (unit == quote and (delimiter == 1 or (cursor + 2 < literal.len and literal[cursor + 1] == quote and literal[cursor + 2] == quote))) {
            if (cursor + delimiter != literal.len or length == 0) return null;
            const text = std.unicode.utf16LeToUtf8Alloc(arena, decoded[0..length]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            return .{ .text = text, .length = length };
        }
        if (length >= decoded.len or unit == '\r' or unit == '\n' or unit == 0) return null;
        cursor += 1;
        if (unit != '\\' or raw) {
            decoded[length] = unit;
            length += 1;
            if (unit == '\\' and cursor < literal.len - delimiter and (literal[cursor] == quote or literal[cursor] == '\\')) {
                decoded[length] = literal[cursor];
                length += 1;
                cursor += 1;
            }
            continue;
        }
        if (cursor >= literal.len - delimiter) return null;
        const escape = literal[cursor];
        cursor += 1;
        if (!godot3 and (escape == '\n' or escape == '\r')) {
            // Godot 4 continues a string across the line break; the escape adds no character.
            // A lone carriage return is not a continuation and leaves no usable path.
            if (escape == '\r') {
                if (cursor >= literal.len or literal[cursor] != '\n') return null;
                cursor += 1;
            }
            continue;
        }
        switch (escape) {
            'a' => decoded[length] = 7,
            'b' => decoded[length] = 8,
            't' => decoded[length] = 9,
            'n' => decoded[length] = 10,
            'v' => decoded[length] = 11,
            'f' => decoded[length] = 12,
            'r' => decoded[length] = 13,
            '\'', '"', '\\' => decoded[length] = escape,
            '/' => decoded[length] = if (godot3) '/' else return null,
            'u', 'U' => {
                if (escape == 'U' and godot3) return null;
                const width: usize = if (escape == 'U') 6 else 4;
                if (width > literal.len - delimiter - cursor) return null;
                var scalar: u32 = 0;
                for (literal[cursor..][0..width]) |digit| {
                    if (digit > 127) return null;
                    scalar = scalar * 16 + (std.fmt.charToDigit(@intCast(digit), 16) catch return null);
                }
                cursor += width;
                if (scalar < 32 or scalar > 0x10ffff) return null;
                length += encodeScalar(decoded[length..], scalar);
                continue;
            },
            else => return null,
        }
        length += 1;
    }
    return null;
}

fn encodeScalar(buffer: []u16, scalar: u32) usize {
    if (scalar > 0xffff) {
        const supplementary = scalar - 0x10000;
        buffer[0] = @intCast(0xd800 + (supplementary >> 10));
        buffer[1] = @intCast(0xdc00 + (supplementary & 0x3ff));
        return 2;
    }
    buffer[0] = @intCast(scalar);
    return 1;
}

const LinkPosition = struct { line: usize, character: usize };
const LinkRange = struct { start: LinkPosition, end: LinkPosition };

fn documentLinkRange(source: []const u16, token: lexer.Token, delimiter: usize, prefix: usize, godot3: bool, decoded_length: usize) LinkRange {
    const end = positionAt(source, token.end);
    if (end.line == token.line) {
        const end_column = token.character + (token.end - token.start) - @as(usize, if (godot3) 1 else 0);
        return .{
            .start = .{ .line = token.line, .character = if (godot3) end_column -| decoded_length else token.character - prefix },
            .end = .{ .line = token.line, .character = end_column },
        };
    }
    // A token that spans lines: the official Godot 4 parser reports the whole token, while the
    // Godot 3 content-range formula is degenerate across lines, so report the literal content.
    if (godot3) {
        const start = positionAt(source, token.start + delimiter);
        const content_end = positionAt(source, token.end -| delimiter);
        return .{ .start = .{ .line = start.line, .character = start.character }, .end = .{ .line = content_end.line, .character = content_end.character } };
    }
    const start = positionAt(source, token.start -| prefix);
    return .{ .start = .{ .line = start.line, .character = start.character }, .end = .{ .line = end.line, .character = end.character } };
}

fn documentLinks(json: *std.json.Stringify, io: std.Io, arena: Allocator, root: ?[]const u8, uri: []const u8, document: *const documents.Document, workspace: ?*workspace_index.Store, godot3: bool) Error!void {
    try json.beginArray();
    if (root) |root_uri| {
        const tokens = try lexer.lex(arena, document.source);
        for (tokens, 0..) |token, index| {
            if (token.kind != .string or token.end > document.source.len or token.end <= token.start + 2) continue;
            const literal = document.source[token.start..token.end];
            if ((literal[0] != '"' and literal[0] != '\'') or literal[literal.len - 1] != literal[0]) continue;
            const delimiter: usize = if (literal[1] == literal[0] and literal[2] == literal[0]) 3 else 1;
            var prefix: usize = 0;
            var raw = false;
            if (index > 0 and tokens[index - 1].end == token.start) {
                const prior = tokens[index - 1];
                const preceding = document.source[prior.start..prior.end];
                if (preceding.len == 1) switch (preceding[0]) {
                    '&', '^', '@' => continue,
                    'r' => {
                        if (godot3) continue;
                        prefix = 1;
                        raw = true;
                    },
                    else => {},
                };
            }
            const decoded = (try linkLiteral(arena, literal, delimiter, godot3, raw)) orelse continue;
            const value = decoded.text;
            const target = target: {
                if (std.mem.startsWith(u8, value, "uid://")) {
                    const store = workspace orelse continue;
                    const resolved = store.resolveResourceUri(arena, uri, value) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        continue;
                    };
                    break :target workspace_io.existingResourceUri(io, arena, root_uri, resolved);
                }
                break :target workspace_io.linkedResourceUri(io, arena, root_uri, uri, value, godot3);
            } catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                continue;
            };
            const range = documentLinkRange(document.source, token, delimiter, prefix, godot3, decoded.length);
            try json.write(.{
                .range = .{ .start = range.start, .end = range.end },
                .target = target,
            });
        }
    }
    try json.endArray();
}

fn parameterLabels(arena: Allocator, member: engine_api.Member) Allocator.Error![]const SignatureParameter {
    const labels = try arena.alloc(SignatureParameter, member.parameters.len);
    for (member.parameters, labels) |parameter, *label| {
        label.* = .{ .label = parameter.name };
    }
    return labels;
}

/// The full parameter list of a method-like member, with types and the
/// defaults the engine data records: `name: Type = default`.
fn writeParameterList(writer: anytype, member: engine_api.Member) Error!void {
    for (member.parameters, 0..) |parameter, index| {
        if (index > 0) try writer.writeAll(", ");
        try writer.print("{s}: {s}", .{ parameter.name, parameter.type });
        if (parameter.defaultValue) |value| try writer.print(" = {s}", .{value});
    }
}

/// Parameters of a method-like member as the official symbol children list
/// them: one `Variable` symbol per argument, in the engine's signature order.
fn writeParameterChildren(json: *std.json.Stringify, arena: Allocator, owner: []const u8, member: engine_api.Member) Error!void {
    try json.beginArray();
    for (member.parameters) |parameter| {
        try nativeSymbolFields(json, arena, owner, parameter.name, parameter.type, "", 13);
        try json.endObject();
    }
    try json.endArray();
}

fn memberLabel(arena: Allocator, member: engine_api.Member) Error![]const u8 {
    if (!std.mem.eql(u8, member.kind, "function") and !std.mem.eql(u8, member.kind, "signal"))
        return arena.print("{s}: {s}", .{ member.name, member.type orelse "Variant" });
    var buffer: std.Io.Writer.Allocating = .init(arena);
    try buffer.writer.print("{s}(", .{member.name});
    try writeParameterList(&buffer.writer, member);
    try buffer.writer.print(") -> {s}", .{member.returnType orelse "void"});
    return buffer.toOwnedSlice();
}

/// The official `DocumentSymbol.detail` of a native member (`gdscript_workspace.cpp`):
/// `const Class.name: Enum = value`, `var Class.name: Type`, or
/// `func Class.name(params) -> ret`. The engine data carries no constant values,
/// so the ` = value` tail is omitted for constants.
fn nativeDetail(arena: Allocator, owner: []const u8, member: engine_api.Member) Error![]const u8 {
    if (std.mem.eql(u8, member.kind, "constant")) return arena.print("const {s}.{s}: {s}", .{ owner, member.name, member.type orelse "Variant" });
    if (std.mem.eql(u8, member.kind, "enum")) return arena.print("enum {s}.{s}", .{ owner, member.name });
    if (std.mem.eql(u8, member.kind, "variable")) return arena.print("var {s}.{s}: {s}", .{ owner, member.name, member.type orelse "Variant" });
    var buffer: std.Io.Writer.Allocating = .init(arena);
    try buffer.writer.print("func {s}.{s}(", .{ owner, member.name });
    try writeParameterList(&buffer.writer, member);
    try buffer.writer.print(") -> {s}", .{member.returnType orelse "void"});
    return buffer.toOwnedSlice();
}

fn nativeSymbol(json: *std.json.Stringify, arena: Allocator, api: engine_api.Api, owner: []const u8, name: []const u8) Error!void {
    const class = engine_api.findClass(api, owner) orelse {
        try json.write(null);
        return;
    };
    if (name.len != 0 and !std.mem.eql(u8, name, owner)) {
        const member = engine_api.findMember(api, owner, name) orelse {
            try json.write(null);
            return;
        };
        try nativeSymbolFields(json, arena, owner, member.name, try nativeDetail(arena, owner, member), member.documentation, nativeKind(member.kind));
        if (std.mem.eql(u8, member.kind, "function") or std.mem.eql(u8, member.kind, "signal")) {
            try json.objectField("children");
            try writeParameterChildren(json, arena, owner, member);
        }
        try json.endObject();
        return;
    }
    try nativeSymbolFields(json, arena, owner, owner, try nativeClassDetail(arena, owner, class.inherits), class.documentation, 5);
    try json.objectField("children");
    try json.beginArray();
    for (class.members) |member| {
        try nativeSymbolFields(json, arena, owner, member.name, try nativeDetail(arena, owner, member), member.documentation, nativeKind(member.kind));
        if (std.mem.eql(u8, member.kind, "function") or std.mem.eql(u8, member.kind, "signal")) {
            try json.objectField("children");
            try writeParameterChildren(json, arena, owner, member);
        }
        try json.endObject();
    }
    if (class.constructors) |constructors| for (constructors) |constructor| {
        try nativeSymbolFields(json, arena, owner, constructor.name, try nativeDetail(arena, owner, constructor), constructor.documentation, 9);
        try json.objectField("children");
        try writeParameterChildren(json, arena, owner, constructor);
        try json.endObject();
    };
    try json.endArray();
    try json.endObject();
}

fn nativeClassDetail(arena: Allocator, owner: []const u8, inherits: []const u8) Error![]const u8 {
    if (inherits.len == 0) return arena.print("<Native> class {s}", .{owner});
    return arena.print("<Native> class {s} extends {s}", .{ owner, inherits });
}

fn nativeKind(kind: []const u8) u8 {
    if (std.mem.eql(u8, kind, "function")) return 6;
    if (std.mem.eql(u8, kind, "signal")) return 24;
    if (std.mem.eql(u8, kind, "constant")) return 14;
    if (std.mem.eql(u8, kind, "enum")) return 10;
    return 7;
}

fn nativeSymbolFields(json: *std.json.Stringify, arena: Allocator, owner: []const u8, name: []const u8, detail: []const u8, documentation: []const u8, kind: u8) Error!void {
    _ = arena;
    try json.beginObject();
    try json.objectField("name");
    try json.write(name);
    try json.objectField("native_class");
    try json.write(owner);
    try json.objectField("documentation");
    try json.write(documentation);
    try json.objectField("detail");
    try json.write(detail);
    try json.objectField("kind");
    try json.write(kind);
    try json.objectField("deprecated");
    try json.write(false);
    const zero = .{ .start = .{ .line = @as(u8, 0), .character = @as(u8, 0) }, .end = .{ .line = @as(u8, 0), .character = @as(u8, 0) } };
    try json.objectField("range");
    try json.write(zero);
    try json.objectField("selectionRange");
    try json.write(zero);
}

fn writeEdit(json: *std.json.Stringify, range: parser.Range, replacement: []const u8) Error!void {
    try json.beginObject();
    try json.objectField("range");
    try writeRange(json, range);
    try json.objectField("newText");
    try json.write(replacement);
    try json.endObject();
}

const EngineContext = native_context.Result;

fn engineContext(arena: Allocator, document: *const documents.Document, offset: usize, workspace: ?*workspace_index.Store, uri: []const u8, api: engine_api.Api) Error!EngineContext {
    return native_context.infer(.{ .allocator = arena, .document = document, .offset = offset, .workspace = workspace, .uri = uri, .api = api });
}

fn engineMember(api: engine_api.Api, context: EngineContext) ?engine_api.Member {
    return native_context.member(api, context);
}

const EngineCompletions = struct {
    api: engine_api.Api,
    owner: []const u8,
    prefix: []const u8,
    seen: *std.StringHashMap(void),
    trigger: std.json.Value,
};

fn engineCompletions(json: *std.json.Stringify, options: EngineCompletions) Error!void {
    var walk = engine_api.ancestors(options.api, options.owner);
    while (walk.next()) |class| {
        for (class.members) |member| {
            if (!std.mem.startsWith(u8, member.name, options.prefix) or options.seen.contains(member.name)) continue;
            try options.seen.put(member.name, {});
            try json.write(.{ .label = member.name, .kind = completion_items.kind(member.kind), .detail = member.documentation, .data = .{ .native_class = options.owner, .symbol_name = member.name, .context = options.trigger } });
        }
    }
}

const DiagnosticPublication = struct {
    uri: []const u8,
    document: ?*const documents.Document,
    generation: GodotGeneration,
};

fn writeDiagnostic(json: *std.json.Stringify, diagnostic: struct { range: parser.Range, message: []const u8, code: ?[]const u8 = null }) Error!void {
    try json.beginObject();
    try json.objectField("range");
    try writeRange(json, diagnostic.range);
    try json.objectField("severity");
    try json.write(@as(u8, 1));
    try json.objectField("source");
    try json.write("neo-godot-zig");
    if (diagnostic.code) |code| {
        try json.objectField("code");
        try json.write(code);
    }
    try json.objectField("message");
    try json.write(diagnostic.message);
    try json.endObject();
}

pub fn diagnostics(allocator: Allocator, arena: Allocator, publication: DiagnosticPublication) Error![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    var json: std.json.Stringify = .{ .writer = &output.writer };
    try json.beginObject();
    try json.objectField("jsonrpc");
    try json.write("2.0");
    try json.objectField("method");
    try json.write("textDocument/publishDiagnostics");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("uri");
    try json.write(publication.uri);
    if (publication.document) |active| {
        try json.objectField("version");
        try json.write(@as(i64, @intCast(active.version)) - 2147483648);
    }
    try json.objectField("diagnostics");
    try json.beginArray();
    if (publication.document) |active| {
        for (active.parsed.diagnostics) |diagnostic| try writeDiagnostic(&json, .{ .range = diagnostic.range, .message = diagnostic.message });
        const generation_errors = try generation_diagnostics.analyze(arena, active.source, publication.generation);
        for (generation_errors) |diagnostic| try writeDiagnostic(&json, .{ .range = diagnostic.range, .message = diagnostic.message, .code = diagnostic.code });
        const return_errors = try return_diagnostics.analyze(arena, .{ .source = active.source, .script = active.parsed.script, .generation = publication.generation });
        for (return_errors) |diagnostic| try writeDiagnostic(&json, .{ .range = diagnostic.range, .message = diagnostic.message, .code = diagnostic.code });
        const catalog = try engine_api.load(arena, publication.generation == .godot3);
        const type_errors = try type_diagnostics.analyze(arena, .{ .source = active.source, .script = active.parsed.script, .api = catalog.value });
        for (type_errors) |diagnostic| try writeDiagnostic(&json, .{ .range = diagnostic.range, .message = diagnostic.message, .code = diagnostic.code });
    }
    try json.endArray();
    try json.endObject();
    try json.endObject();
    return output.toOwnedSlice();
}

pub fn documentVersion(value: std.json.Value) ?u64 {
    const number: i64 = switch (value) {
        .integer => |integer| integer,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch return null,
        else => return null,
    };
    if (number < std.math.minInt(i32) or number > std.math.maxInt(i32)) return null;
    return @intCast(number + 2147483648);
}

pub const offsetAt = documents.offsetAt;

pub fn positionFromValue(value: std.json.Value) ?struct { line: usize, character: usize } {
    const position_map = switch (value) {
        .object => |map| map,
        else => return null,
    };
    const line_value = position_map.get("line") orelse return null;
    const character_value = position_map.get("character") orelse return null;
    const line = jsonUnsigned(line_value) orelse return null;
    const character = jsonUnsigned(character_value) orelse return null;
    return .{ .line = line, .character = character };
}

pub fn jsonUnsigned(value: std.json.Value) ?usize {
    const text = switch (value) {
        .integer => |number| return std.math.cast(usize, number),
        .number_string => |number| number,
        else => return null,
    };
    return std.fmt.parseInt(usize, text, 10) catch null;
}

test "position lookup handles CRLF, EOF and missing lines" {
    const source = std.unicode.utf8ToUtf16LeStringLiteral("a\r\nb\n");
    try std.testing.expectEqual(@as(?usize, 1), offsetAt(source, 0, 20));
    try std.testing.expectEqual(@as(?usize, 4), offsetAt(source, 1, 1));
    try std.testing.expectEqual(@as(?usize, 5), offsetAt(source, 2, 0));
    try std.testing.expectEqual(@as(?usize, null), offsetAt(source, 3, 0));
    const mixed = std.unicode.utf8ToUtf16LeStringLiteral("a\r😀x");
    try std.testing.expectEqual(@as(?usize, 1), offsetAt(mixed, 0, 9));
    try std.testing.expectEqual(@as(?usize, 4), offsetAt(mixed, 1, 2));
}

test "formatting request returns a whole document edit and empty list when unchanged" {
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("file:///format.gd", std.unicode.utf8ToUtf16LeStringLiteral("var value=1+2\n"), 1);

    var session: Session = .{};
    defer session.deinit();
    var request_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer request_arena.deinit();
    const params = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"textDocument\":{\"uri\":\"file:///format.gd\"},\"options\":{\"tabSize\":4,\"insertSpaces\":false}}", .{});
    defer params.deinit();
    const id = std.json.Value{ .integer = 1 };
    const response = try request(std.Io.Threaded.global_single_threaded.io(), std.testing.allocator, request_arena.allocator(), id, "textDocument/formatting", params.value, &store, null, &session);
    defer std.testing.allocator.free(response);
    const parsed_response = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
    defer parsed_response.deinit();
    const edits = parsed_response.value.object.get("result").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), edits.len);
    const edit = edits[0].object;
    try std.testing.expectEqualStrings("var value = 1 + 2\n", edit.get("newText").?.string);
    const range = edit.get("range").?.object;
    const start = range.get("start").?.object;
    const end = range.get("end").?.object;
    try std.testing.expectEqual(@as(i64, 0), start.get("line").?.integer);
    try std.testing.expectEqual(@as(i64, 0), start.get("character").?.integer);
    try std.testing.expectEqual(@as(i64, 1), end.get("line").?.integer);
    try std.testing.expectEqual(@as(i64, 0), end.get("character").?.integer);

    _ = try store.put("file:///format.gd", std.unicode.utf8ToUtf16LeStringLiteral("var value = 1 + 2"), 2);
    const unchanged = try request(std.Io.Threaded.global_single_threaded.io(), std.testing.allocator, request_arena.allocator(), id, "textDocument/formatting", params.value, &store, null, &session);
    defer std.testing.allocator.free(unchanged);
    const parsed_unchanged = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, unchanged, .{});
    defer parsed_unchanged.deinit();
    try std.testing.expectEqual(@as(usize, 0), parsed_unchanged.value.object.get("result").?.array.items.len);
}

test "formatting options validate mandatory fields and optional newline policies" {
    const invalid = [_][]const u8{
        "{}",
        "{\"options\":{}}",
        "{\"options\":{\"tabSize\":0,\"insertSpaces\":true}}",
        "{\"options\":{\"tabSize\":1.5,\"insertSpaces\":true}}",
        "{\"options\":{\"tabSize\":4,\"insertSpaces\":1}}",
        "{\"options\":{\"tabSize\":4,\"insertSpaces\":true,\"insertFinalNewline\":null}}",
        "{\"options\":{\"tabSize\":4,\"insertSpaces\":true,\"maxLineLength\":null}}",
        "{\"options\":{\"tabSize\":4,\"insertSpaces\":true,\"maxLineLength\":40.5}}",
        "{\"options\":{\"tabSize\":4,\"insertSpaces\":true,\"continuationIndentLevel\":true}}",
    };
    for (invalid) |source| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, source, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidParams, formattingOptions(parsed.value.object));
    }
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"options\":{\"tabSize\":4,\"insertSpaces\":true,\"insertFinalNewline\":true,\"trimFinalNewlines\":true}}", .{});
    defer parsed.deinit();
    const options = try formattingOptions(parsed.value.object);
    try std.testing.expect(options.insert_final_newline);
    try std.testing.expect(options.trim_final_newlines);
    try std.testing.expectEqual(@as(usize, 100), options.max_line_length);
    try std.testing.expectEqual(@as(usize, 1), options.continuation_indent_level);
    const custom = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"options\":{\"tabSize\":4,\"insertSpaces\":true,\"maxLineLength\":-1,\"continuationIndentLevel\":99}}", .{});
    defer custom.deinit();
    const clamped = try formattingOptions(custom.value.object);
    try std.testing.expectEqual(@as(usize, 40), clamped.max_line_length);
    try std.testing.expectEqual(@as(usize, 4), clamped.continuation_indent_level);
}

test "formatting request reindents with the client tab size and insert spaces" {
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("file:///indent.gd", std.unicode.utf8ToUtf16LeStringLiteral("func f():\n   if true:\n      return\n"), 1);

    var session: Session = .{};
    defer session.deinit();
    var request_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer request_arena.deinit();
    const id = std.json.Value{ .integer = 1 };
    const params = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"textDocument\":{\"uri\":\"file:///indent.gd\"},\"options\":{\"tabSize\":4,\"insertSpaces\":true}}", .{});
    defer params.deinit();
    const response = try request(std.Io.Threaded.global_single_threaded.io(), std.testing.allocator, request_arena.allocator(), id, "textDocument/formatting", params.value, &store, null, &session);
    defer std.testing.allocator.free(response);
    const parsed_response = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
    defer parsed_response.deinit();
    const edit = parsed_response.value.object.get("result").?.array.items[0].object;
    try std.testing.expectEqualStrings("func f():\n    if true:\n        return\n", edit.get("newText").?.string);
}

test "Godot generation profiles select documented protocol labels" {
    const godot3 = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"godotVersion\":\"3.6\"}", .{});
    defer godot3.deinit();
    const godot4 = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"godotVersion\":\"4.5\"}", .{});
    defer godot4.deinit();
    try std.testing.expectEqual(GodotGeneration.godot3, generationFromOptions(godot3.value));
    try std.testing.expectEqual(GodotGeneration.godot4, generationFromOptions(godot4.value));
    try std.testing.expectEqual(@as(?usize, 3), offsetAt(std.unicode.utf8ToUtf16LeStringLiteral("a😀\nb"), 0, 9));
    try std.testing.expectEqual(@as(?usize, 5), offsetAt(std.unicode.utf8ToUtf16LeStringLiteral("a😀\nb"), 1, 1));
}

test "document link literals decode escapes, triple quotes and raw prefixes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const expectValue = struct {
        fn check(alloc: Allocator, literal: []const u8, delimiter: usize, godot3: bool, raw: bool, expected: ?[]const u8) !void {
            const units = try std.unicode.utf8ToUtf16LeAlloc(alloc, literal);
            defer alloc.free(units);
            const decoded = try linkLiteral(alloc, units, delimiter, godot3, raw);
            if (expected) |value| {
                try std.testing.expect(decoded != null);
                try std.testing.expectEqualStrings(value, decoded.?.text);
            } else try std.testing.expect(decoded == null);
        }
    };

    try expectValue.check(allocator, "\"res://a.gd\"", 1, false, false, "res://a.gd");
    try expectValue.check(allocator, "\"a\\nb\"", 1, false, false, "a\nb");
    try expectValue.check(allocator, "\"caf\\u00e9\"", 1, false, false, "café");
    try expectValue.check(allocator, "\"\\U01F600\"", 1, false, false, "😀");
    try expectValue.check(allocator, "\"\\U01F600\"", 1, true, false, null);
    try expectValue.check(allocator, "\"a\\/b\"", 1, true, false, "a/b");
    try expectValue.check(allocator, "\"a\\/b\"", 1, false, false, null);
    try expectValue.check(allocator, "\"\"\"res://b.gd\"\"\"", 3, false, false, "res://b.gd");
    try expectValue.check(allocator, "'''res://b.gd'''", 3, true, false, null);
    try expectValue.check(allocator, "\"raw\\n\"", 1, false, true, "raw\\n");
    try expectValue.check(allocator, "\"raw\\\"quote\"", 1, false, true, "raw\\\"quote");
    try expectValue.check(allocator, "\"\\uD800\"", 1, false, false, null);
    try expectValue.check(allocator, "\"raw\\n\"", 1, false, false, "raw\n");
    try expectValue.check(allocator, "\"res://c.gd\"", 1, false, false, "res://c.gd");
    try expectValue.check(allocator, "\"a\\\nb\"", 1, false, false, "ab");
    try expectValue.check(allocator, "\"a\\\r\nb\"", 1, false, false, "ab");
    try expectValue.check(allocator, "\"a\\\rb\"", 1, false, false, null);
    try expectValue.check(allocator, "\"a\\\nb\"", 1, true, false, null);
}

test "document link ranges cover multi-line tokens and Godot 3 content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const source = std.unicode.utf8ToUtf16LeStringLiteral("const Multi = \"\"\"res://godot3_\\\nlegacy.gd\"\"\"");
    const tokens = try lexer.lex(allocator, source);
    var string_token: ?lexer.Token = null;
    for (tokens) |token| if (token.kind == .string) {
        string_token = token;
        break;
    };
    try std.testing.expect(string_token != null);
    const token = string_token.?;
    try std.testing.expectEqual(@as(usize, 0), token.line);
    try std.testing.expectEqual(@as(usize, 14), token.character);

    const godot4 = documentLinkRange(source, token, 3, 0, false, 28);
    try std.testing.expectEqual(LinkPosition{ .line = 0, .character = 14 }, godot4.start);
    try std.testing.expectEqual(LinkPosition{ .line = 1, .character = 12 }, godot4.end);

    const godot3 = documentLinkRange(source, token, 3, 0, true, 28);
    try std.testing.expectEqual(LinkPosition{ .line = 0, .character = 17 }, godot3.start);
    try std.testing.expectEqual(LinkPosition{ .line = 1, .character = 9 }, godot3.end);
}
