const std = @import("std");
const documents = @import("document_store.zig");
const workspace_index = @import("workspace_index.zig");
const references = @import("references.zig");
const engine_api = @import("engine_api.zig");
const workspace_io = @import("workspace_io.zig");
const native_context = @import("native_context.zig");
const Allocator = std.mem.Allocator;
pub const Error = Allocator.Error || std.json.Stringify.Error || error{InvalidParams};

const Kind = struct { name: []const u8, value: u8 };
const kinds = [_]Kind{
    .{ .name = "function", .value = 2 },
    .{ .name = "variable", .value = 6 },
    .{ .name = "class", .value = 7 },
    .{ .name = "class_name", .value = 7 },
    .{ .name = "property", .value = 10 },
    .{ .name = "enum", .value = 13 },
    .{ .name = "enum_member", .value = 20 },
    .{ .name = "constant", .value = 21 },
    .{ .name = "signal", .value = 23 },
};

pub fn kind(name: []const u8) u8 {
    for (kinds) |entry| if (std.mem.eql(u8, name, entry.name)) return entry.value;
    return 1;
}

const Declaration = struct { uri: []const u8, version: u64, offset: usize, source_hash: []const u8 };
const Trigger = struct { triggerKind: u8 = 1, triggerCharacter: []const u8 = "" };
const Data = struct {
    declaration: ?Declaration = null,
    native_class: ?[]const u8 = null,
    symbol_name: ?[]const u8 = null,
    context: ?Trigger = null,
    textDocument: ?struct { uri: []const u8 } = null,
    position: ?struct { line: usize, character: usize } = null,
};
pub const Candidate = struct {
    completion: references.Completion,
    uri: []const u8,
    document: *const documents.Document,
    context: std.json.Value = .null,
};
const Changes = struct { documentation: ?[]const u8 = null, insert_text: ?[]const u8 = null };
const SymbolId = struct {
    owner: []const u8,
    member: []const u8,
    inner: ?[]const u8 = null,

    fn parse(value: []const u8) ?SymbolId {
        var parts = std.mem.tokenizeSequence(u8, value, "::");
        const owner = parts.next() orelse return null;
        const second = parts.next() orelse return null;
        var result = SymbolId{ .owner = owner, .member = second };
        while (parts.next()) |part| {
            result.inner = second;
            result.member = part;
        }
        return result;
    }
};

fn symbolIndex(document: *const documents.Document, name: []const u16, parent: ?usize) ?usize {
    var found: ?usize = null;
    for (document.symbols, 0..) |symbol, index| {
        if (symbol.parent != parent or !std.mem.eql(u16, symbol.name, name)) continue;
        if (found != null) return null;
        found = index;
    }
    return found;
}

pub const Context = struct {
    allocator: Allocator,
    store: ?*documents.Store = null,
    workspace: ?*workspace_index.Store = null,
    api: engine_api.Api,
    godot3: bool = false,
    /// `text_editor/completion/use_single_quotes` from the project's editor
    /// settings. Both generations use it to quote signal labels completed
    /// after a `(` trigger.
    use_single_quotes: bool = false,

    fn document(self: Context, uri: []const u8) ?*const documents.Document {
        if (self.store) |store| if (store.documents.getPtr(uri)) |active| return active;
        const workspace = self.workspace orelse return null;
        const file = workspace.files.getPtr(uri) orelse return null;
        return &file.document;
    }

    pub fn writeCandidate(self: Context, json: *std.json.Stringify, candidate: Candidate) Error!void {
        const item = candidate.completion;
        const uri = item.declaration_uri orelse candidate.uri;
        const active = if (std.mem.eql(u8, uri, candidate.uri)) candidate.document else self.document(uri);
        const declaration: ?Declaration = if (active != null and item.declaration_offset != null)
            .{ .uri = uri, .version = active.?.version, .offset = item.declaration_offset.?, .source_hash = try self.allocator.print("{x}", .{active.?.source_hash}) }
        else
            null;
        try json.write(.{
            .label = try utf8(self.allocator, item.name),
            .kind = kind(item.kind),
            .detail = try utf8(self.allocator, item.detail),
            .data = .{ .declaration = declaration, .context = candidate.context },
        });
    }

    fn scriptDocumentation(self: Context, declaration: Declaration, label: []const u8) Error!?[]const u8 {
        const active = self.document(declaration.uri) orelse return null;
        if (active.version != declaration.version or declaration.offset >= active.source.len) return null;
        const source_hash = std.fmt.parseInt(u64, declaration.source_hash, 16) catch return null;
        if (source_hash != active.source_hash) return null;
        const found = try references.hoverAt(self.allocator, active, declaration.offset);
        const hover = found.hover orelse return null;
        if (hover.range.start.offset != declaration.offset) return null;
        if (!std.mem.eql(u8, label, try utf8(self.allocator, hover.name))) return null;
        return try self.hoverDocumentation(hover);
    }

    fn hoverDocumentation(self: Context, hover: references.Hover) Error![]const u8 {
        const detail = try utf8(self.allocator, if (hover.detail.len == 0) hover.name else hover.detail);
        if (hover.documentation.len == 0) return detail;
        return try self.allocator.print("{s}\n\n{s}", .{ detail, try utf8(self.allocator, hover.documentation) });
    }

    fn documentation(self: Context, data: Data, label: []const u8) Error!?[]const u8 {
        if (data.declaration) |declaration| return self.scriptDocumentation(declaration, label);
        const owner = data.native_class orelse return self.requestDocumentation(data, label);
        const name = data.symbol_name orelse {
            if (!std.mem.eql(u8, owner, label)) return null;
            return (engine_api.findClass(self.api, owner) orelse return null).documentation;
        };
        if (!std.mem.eql(u8, name, label)) return null;
        const member = engine_api.findMember(self.api, owner, name) orelse return null;
        return member.documentation;
    }

    fn candidateDocumentation(self: Context, candidate: references.Completion, uri: []const u8) Error!?[]const u8 {
        const active = self.document(candidate.declaration_uri orelse uri) orelse return null;
        return self.declarationDocumentation(active, candidate.declaration_offset orelse return null);
    }

    fn requestDocumentation(self: Context, data: Data, label: []const u8) Error!?[]const u8 {
        const uri = (data.textDocument orelse return null).uri;
        const position = data.position orelse return null;
        const active = self.document(uri) orelse return null;
        const offset = documents.offsetAt(active.source, position.line, position.character) orelse return null;
        const name = try utf16(self.allocator, label) orelse return null;
        const local = try references.completionAt(self.allocator, active, offset);
        for (local.completions) |candidate| {
            if (std.mem.eql(u16, candidate.name, name)) return self.candidateDocumentation(candidate, uri);
        }
        if (self.workspace) |workspace| {
            const candidates = workspace.completions(uri, offset) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            for (candidates) |candidate| {
                if (std.mem.eql(u16, candidate.name, name)) return self.candidateDocumentation(candidate, uri);
            }
        }
        var context = native_context.infer(.{ .allocator = self.allocator, .document = active, .offset = offset, .workspace = self.workspace, .uri = uri, .api = self.api }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const prefix = try utf8(self.allocator, active.source[context.start..offset]);
        if (!std.mem.startsWith(u8, label, prefix)) return null;
        context.name = label;
        if (native_context.member(self.api, context)) |member| return member.documentation;
        if (context.member) return null;
        return (engine_api.findClass(self.api, label) orelse return null).documentation;
    }

    fn symbolDocument(self: Context, owner: []const u8) Error!?*const documents.Document {
        if (self.document(owner)) |active| return active;
        if (!std.mem.startsWith(u8, owner, "res://")) return null;
        const workspace = self.workspace orelse return null;
        const root = workspace.root_uri orelse return null;
        const relative = workspace_io.resourcePath(self.allocator, root, root, owner) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const root_path = workspace_io.filePath(self.allocator, root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const path = try std.fs.path.join(self.allocator, &.{ root_path, relative });
        return self.document(try workspace_io.fileUri(self.allocator, path));
    }

    fn symbolDocumentation(self: Context, id: SymbolId) Error!?[]const u8 {
        if (engine_api.findMember(self.api, id.owner, id.member)) |member| return member.documentation;
        const active = try self.symbolDocument(id.owner) orelse return null;
        const name = try utf16(self.allocator, id.member) orelse return null;
        var parent: ?usize = null;
        if (id.inner) |inner| {
            const inner_name = try utf16(self.allocator, inner) orelse return null;
            parent = symbolIndex(active, inner_name, null) orelse return null;
            if (!std.mem.eql(u8, active.symbols[parent.?].kind, "class")) return null;
        }
        const symbol = active.symbols[symbolIndex(active, name, parent) orelse return null];
        return self.declarationDocumentation(active, symbol.name_offset);
    }

    fn declarationDocumentation(self: Context, active: *const documents.Document, offset: usize) Error!?[]const u8 {
        const result = try references.hoverAt(self.allocator, active, offset);
        const hover = result.hover orelse return null;
        if (hover.range.start.offset != offset) return null;
        return try self.hoverDocumentation(hover);
    }

    fn changes(self: Context, item: std.json.ObjectMap) Error!Changes {
        const label = text(item, "label") orelse return error.InvalidParams;
        const data_value = item.get("data") orelse return .{};
        if (data_value == .string) {
            const id = SymbolId.parse(data_value.string) orelse return .{};
            return .{ .documentation = try self.symbolDocumentation(id) };
        }
        const data = std.json.parseFromValueLeaky(Data, self.allocator, data_value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{},
        };
        return .{
            .documentation = try self.documentation(data, label),
            .insert_text = try self.insertion(item, data.context),
        };
    }

    fn insertion(self: Context, item: std.json.ObjectMap, context: ?Trigger) Error!?[]const u8 {
        const trigger = context orelse return null;
        if (trigger.triggerKind != 2) return null;
        const item_kind = switch (item.get("kind") orelse return null) {
            .integer => |value| value,
            .number_string => |value| std.fmt.parseInt(i64, value, 10) catch return null,
            else => return null,
        };
        if (item_kind == 23 and std.mem.eql(u8, trigger.triggerCharacter, "(")) {
            const quote: u8 = if (self.use_single_quotes) '\'' else '"';
            return try self.allocator.print("{c}{s}{c}", .{ quote, text(item, "label").?, quote });
        }
        if (self.godot3 or item_kind != 2) return null;
        if (!std.mem.eql(u8, trigger.triggerCharacter, "\"") and !std.mem.eql(u8, trigger.triggerCharacter, "'")) return null;
        const inserted = text(item, "insertText") orelse return null;
        if (inserted.len < 2 or inserted[0] != inserted[inserted.len - 1]) return null;
        if (inserted[0] != '\'' and inserted[0] != '"') return null;
        return inserted[1 .. inserted.len - 1];
    }

    pub fn resolve(self: Context, json: *std.json.Stringify, item: std.json.ObjectMap) Error!void {
        const updates = try self.changes(item);
        try json.beginObject();
        var iterator = item.iterator();
        while (iterator.next()) |entry| {
            if (updates.documentation != null and std.mem.eql(u8, entry.key_ptr.*, "documentation")) continue;
            if (updates.insert_text != null and std.mem.eql(u8, entry.key_ptr.*, "insertText")) continue;
            try json.objectField(entry.key_ptr.*);
            try json.write(entry.value_ptr.*);
        }
        if (updates.documentation) |value| {
            try json.objectField("documentation");
            try json.write(value);
        }
        if (updates.insert_text) |value| {
            try json.objectField("insertText");
            try json.write(value);
        }
        try json.endObject();
    }
};

fn text(item: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = item.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

fn utf8(allocator: Allocator, source: []const u16) Allocator.Error![]const u8 {
    return std.unicode.utf16LeToUtf8Alloc(allocator, source) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => try allocator.dupe(u8, "\xef\xbf\xbd"),
    };
}

fn utf16(allocator: Allocator, source: []const u8) Allocator.Error!?[]const u16 {
    return std.unicode.utf8ToUtf16LeAlloc(allocator, source) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

const test_api = engine_api.Api{
    .version = "4.5.1",
    .classes = &.{
        .{ .name = "Node", .inherits = "", .documentation = "Base node.", .members = &.{
            .{ .name = "ready", .kind = "signal", .documentation = "Emitted when ready." },
        } },
    },
};

fn resolveTestItem(source: []const u8, context: Context, output: *std.Io.Writer.Allocating) !std.json.Parsed(std.json.Value) {
    const allocator = context.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, source, .{ .parse_numbers = false });
    defer parsed.deinit();
    var json: std.json.Stringify = .{ .writer = &output.writer };
    try context.resolve(&json, parsed.value.object);
    return try std.json.parseFromSlice(std.json.Value, allocator, output.written(), .{});
}

test "completion kind maps language symbols to LSP completion kinds" {
    try std.testing.expectEqual(@as(u8, 2), kind("function"));
    try std.testing.expectEqual(@as(u8, 23), kind("signal"));
    try std.testing.expectEqual(@as(u8, 7), kind("class_name"));
    try std.testing.expectEqual(@as(u8, 1), kind("unknown"));
}

test "signal completion with a parenthesis trigger inserts an escaped quoted label in both generations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]bool{ false, true }) |godot3| {
        var output: std.Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        const item = try std.fmt.allocPrint(allocator,
            \\{{"label":"ready","kind":23,"data":{{"context":{{"triggerKind":2,"triggerCharacter":"("}}}}}}
        , .{});
        defer allocator.free(item);
        const resolved = try resolveTestItem(item, .{ .allocator = allocator, .api = test_api, .godot3 = godot3 }, &output);
        defer resolved.deinit();
        try std.testing.expectEqualStrings("\"ready\"", resolved.value.object.get("insertText").?.string);
    }
}

test "signal completion without a parenthesis trigger keeps the client insertion text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const resolved = try resolveTestItem(
        \\{"label":"ready","kind":23,"insertText":"ready","data":{"context":{"triggerKind":1}}}
    , .{ .allocator = allocator, .api = test_api }, &output);
    defer resolved.deinit();
    try std.testing.expectEqualStrings("ready", resolved.value.object.get("insertText").?.string);
    try std.testing.expect(resolved.value.object.get("documentation") == null);
}

test "signal label quoting follows the editor single-quote preference without escaping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { label: []const u8, single: bool, expected: []const u8 }{
        .{ .label = "ready", .single = false, .expected = "\"ready\"" },
        .{ .label = "ready", .single = true, .expected = "'ready'" },
        // Godot's `String::quote` only wraps the label; an embedded quote stays as is.
        .{ .label = "it's", .single = true, .expected = "'it's'" },
        .{ .label = "say \"hi\"", .single = false, .expected = "\"say \"hi\"\"" },
    };
    for (cases) |case| {
        var output: std.Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        const item = try std.fmt.allocPrint(allocator,
            \\{{"label":{s},"kind":23,"data":{{"context":{{"triggerKind":2,"triggerCharacter":"("}}}}}}
        , .{try std.json.Stringify.valueAlloc(allocator, case.label, .{})});
        defer allocator.free(item);
        const resolved = try resolveTestItem(item, .{ .allocator = allocator, .api = test_api, .use_single_quotes = case.single }, &output);
        defer resolved.deinit();
        try std.testing.expectEqualStrings(case.expected, resolved.value.object.get("insertText").?.string);
    }
}

test "method quote trigger strips enclosing quotes only for Godot 4" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const item =
        \\{"label":"queue_free","kind":2,"insertText":"\"queue_free()\"","data":{"context":{"triggerKind":2,"triggerCharacter":"\""}}}
    ;
    var godot4: std.Io.Writer.Allocating = .init(allocator);
    defer godot4.deinit();
    const resolved4 = try resolveTestItem(item, .{ .allocator = allocator, .api = test_api }, &godot4);
    defer resolved4.deinit();
    try std.testing.expectEqualStrings("queue_free()", resolved4.value.object.get("insertText").?.string);

    var godot3: std.Io.Writer.Allocating = .init(allocator);
    defer godot3.deinit();
    const resolved3 = try resolveTestItem(item, .{ .allocator = allocator, .api = test_api, .godot3 = true }, &godot3);
    defer resolved3.deinit();
    try std.testing.expectEqualStrings("\"queue_free()\"", resolved3.value.object.get("insertText").?.string);
}

test "resolve preserves client fields and documentation when data is absent or malformed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{
        \\{"label":"ready","documentation":"client docs","customField":[1,2]}
        ,
        \\{"label":"ready","documentation":"client docs","data":{"declaration":{"uri":"file:///missing.gd","version":1,"offset":0}}}
        ,
    }) |item| {
        var output: std.Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        const resolved = try resolveTestItem(item, .{ .allocator = allocator, .api = test_api }, &output);
        defer resolved.deinit();
        try std.testing.expectEqualStrings("client docs", resolved.value.object.get("documentation").?.string);
    }
}

test "native symbol resolve supplies engine documentation and keeps unknown fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const resolved = try resolveTestItem(
        \\{"label":"ready","kind":23,"detail":"signal","data":{"native_class":"Node","symbol_name":"ready"},"range":null}
    , .{ .allocator = allocator, .api = test_api }, &output);
    defer resolved.deinit();
    try std.testing.expectEqualStrings("Emitted when ready.", resolved.value.object.get("documentation").?.string);
    try std.testing.expect(resolved.value.object.get("range").? == .null);
}

test "resolve rejects items without a string label" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const item =
        \\{"kind":23}
    ;
    try std.testing.expectError(error.InvalidParams, resolveTestItem(item, .{ .allocator = allocator, .api = test_api }, &output));
}

test "official string symbol IDs resolve native members in the selected generation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]bool{ false, true }) |godot3| {
        const catalog = try engine_api.load(allocator, godot3);
        defer catalog.deinit();
        const cases = [_]struct { id: []const u8, found: bool }{
            .{ .id = "Node::ready", .found = true },
            .{ .id = "Node::ignored::ready", .found = true },
            .{ .id = "::Node::::ready::", .found = true },
            .{ .id = "Spatial::translate", .found = godot3 },
            .{ .id = "Node3D::translate", .found = !godot3 },
            .{ .id = "Node::does_not_exist", .found = false },
            .{ .id = "Node", .found = false },
            .{ .id = "::::", .found = false },
        };
        for (cases) |case| {
            var output: std.Io.Writer.Allocating = .init(allocator);
            const item = try std.json.Stringify.valueAlloc(allocator, .{ .label = "client label", .data = case.id, .insertText = "unchanged", .custom = 42 }, .{});
            const resolved = try resolveTestItem(item, .{ .allocator = allocator, .api = catalog.value, .godot3 = godot3 }, &output);
            const object = resolved.value.object;
            try std.testing.expectEqual(case.found, object.contains("documentation"));
            try std.testing.expectEqualStrings("unchanged", object.get("insertText").?.string);
            try std.testing.expectEqual(@as(i64, 42), object.get("custom").?.integer);
        }
    }
}

test "script symbol IDs resolve root and inner members from indexed files and open buffers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var workspace = workspace_index.Store.init(std.testing.allocator);
    defer workspace.deinit();
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const uri = try allocator.print("{s}/actor%20one.gd", .{root});
    try workspace.setRoot(root);
    try workspace.put(1, uri, std.unicode.utf8ToUtf16LeStringLiteral("## Disk value.\nvar health: int\nclass Inner:\n    ## Inner value.\n    var health: float\n"));
    const context = Context{ .allocator = allocator, .store = &store, .workspace = &workspace, .api = test_api };
    const ids = [_]struct { id: []const u8, expected: ?[]const u8 }{
        .{ .id = "res://actor one.gd::health", .expected = "int\n\nDisk value." },
        .{ .id = "res://actor one.gd::Inner::health", .expected = "float\n\nInner value." },
        .{ .id = try allocator.print("{s}::Inner::health", .{uri}), .expected = "float\n\nInner value." },
        .{ .id = "res://actor one.gd::Missing::health", .expected = null },
        .{ .id = "res://actor one.gd::Inner::missing", .expected = null },
        .{ .id = "res://../actor one.gd::health", .expected = null },
        .{ .id = "res://missing.gd::health", .expected = null },
    };
    for (ids) |case| {
        const result = try context.symbolDocumentation(SymbolId.parse(case.id).?);
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, result.?);
        } else try std.testing.expect(result == null);
    }
    _ = try store.put(uri, std.unicode.utf8ToUtf16LeStringLiteral("## Unsaved value.\nvar health: String\n"), 1);
    const id = SymbolId.parse("res://actor one.gd::health").?;
    try std.testing.expectEqualStrings("String\n\nUnsaved value.", (try context.symbolDocumentation(id)).?);
    try std.testing.expect((try context.symbolDocumentation(SymbolId.parse("res://actor one.gd::Inner::health").?)) == null);
    store.close(uri);
    try std.testing.expectEqualStrings("int\n\nDisk value.", (try context.symbolDocumentation(id)).?);
}

test "script symbol IDs leave ambiguous declarations unresolved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("file:///actor.gd", std.unicode.utf8ToUtf16LeStringLiteral("var health: int\nvar health: float\n"), 1);
    var output: std.Io.Writer.Allocating = .init(allocator);
    const resolved = try resolveTestItem(
        \\{"label":"health","data":"file:///actor.gd::health","documentation":"client docs"}
    , .{ .allocator = allocator, .store = &store, .api = test_api }, &output);
    try std.testing.expectEqualStrings("client docs", resolved.value.object.get("documentation").?.string);
}

test "official dictionary completion data resolves current scoped script and native symbols" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    var workspace = workspace_index.Store.init(std.testing.allocator);
    defer workspace.deinit();
    const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Node\r\n## Script health.\r\nvar health: int\r\nfunc run():\r\n\tself.\r\n");
    _ = try store.put("file:///actor.gd", source, 1);
    try workspace.put(1, "file:///actor.gd", source);
    const cases = [_]struct { label: []const u8, expected: ?[]const u8 }{
        .{ .label = "health", .expected = "int\n\nScript health." },
        .{ .label = "ready", .expected = "Emitted when ready." },
        .{ .label = "missing", .expected = null },
    };
    const context = Context{ .allocator = allocator, .store = &store, .workspace = &workspace, .api = test_api };
    for (cases) |case| {
        var output: std.Io.Writer.Allocating = .init(allocator);
        const item = try std.json.Stringify.valueAlloc(allocator, .{
            .label = case.label,
            .kind = @as(u8, 23),
            .data = .{ .textDocument = .{ .uri = "file:///actor.gd" }, .position = .{ .line = @as(usize, 4), .character = @as(usize, 6) }, .context = .{ .triggerKind = @as(u8, 2), .triggerCharacter = "(" } },
        }, .{});
        const resolved = try resolveTestItem(item, context, &output);
        const result = resolved.value.object.get("documentation");
        if (case.expected) |expected| {
            try std.testing.expect(result != null);
            try std.testing.expectEqualStrings(expected, result.?.string);
        } else try std.testing.expect(result == null);
        try std.testing.expectEqualStrings(try std.json.Stringify.valueAlloc(allocator, case.label, .{}), resolved.value.object.get("insertText").?.string);
    }
    const updated = std.unicode.utf8ToUtf16LeStringLiteral("extends Node\n## Script ready.\nvar ready: String\nfunc run():\n\tself.\n");
    _ = try store.put("file:///actor.gd", updated, 2);
    try workspace.put(2, "file:///actor.gd", updated);
    const data = Data{ .textDocument = .{ .uri = "file:///actor.gd" }, .position = .{ .line = 4, .character = 6 } };
    try std.testing.expectEqualStrings("String\n\nScript ready.", (try context.documentation(data, "ready")).?);
}

test "official dictionary completion data preserves documentation on missing or malformed origins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("file:///actor.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nready\n"), 1);
    const data_cases = [_][]const u8{
        \\{"textDocument":{"uri":"file:///missing.gd"},"position":{"line":0,"character":0}}
        ,
        \\{"textDocument":{"uri":"file:///actor.gd"},"position":{"line":-1,"character":0}}
        ,
        \\{"textDocument":{"uri":"file:///actor.gd"},"position":{"line":0,"character":-1}}
        ,
        \\{"textDocument":{"uri":"file:///actor.gd"},"position":{"line":99,"character":0}}
        ,
        \\{"textDocument":{"uri":"file:///actor.gd"},"position":{"line":0.5,"character":0}}
        ,
        \\{"textDocument":{"uri":"file:///actor.gd"}}
        ,
        \\{"textDocument":{"uri":"file:///actor.gd"},"position":{"line":1,"character":3}}
        ,
    };
    for (data_cases) |data| {
        var output: std.Io.Writer.Allocating = .init(allocator);
        const item = try allocator.print("{{\"label\":\"missing\",\"data\":{s},\"documentation\":\"client docs\"}}", .{data});
        const resolved = try resolveTestItem(item, .{ .allocator = allocator, .store = &store, .api = test_api }, &output);
        try std.testing.expectEqualStrings("client docs", resolved.value.object.get("documentation").?.string);
    }
}
