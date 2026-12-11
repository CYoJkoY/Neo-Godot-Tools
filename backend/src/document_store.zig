const std = @import("std");
const parser = @import("parser.zig");
const declaration_index = @import("declaration_index.zig");
const Allocator = std.mem.Allocator;

pub const StoreError = parser.ParserError || error{ MissingDocument, StaleVersion, InvalidEdit, InvalidContainer, CapacityExceeded };

pub fn offsetAt(source: []const u16, line: usize, character: usize) ?usize {
    var current_line: usize = 0;
    var line_start: usize = 0;
    var offset: usize = 0;
    while (offset < source.len) : (offset += 1) {
        const unit = source[offset];
        if (unit != '\r' and unit != '\n') continue;
        if (current_line == line) return line_start + @min(character, offset - line_start);
        if (unit == '\r' and offset + 1 < source.len and source[offset + 1] == '\n') offset += 1;
        current_line += 1;
        line_start = offset + 1;
    }
    if (current_line != line) return null;
    return line_start + @min(character, source.len - line_start);
}

pub const Symbol = struct {
    name: []const u16,
    detail: []const u16,
    kind: []const u8,
    range: parser.Range,
    name_offset: usize,
    parent: ?usize,
};

pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    source: []const u16,
    source_hash: u64,
    version: u64,
    parsed: parser.ParseResult,
    symbols: []const Symbol,
    base_version: ?u64 = null,
    changes: ?[]const usize = null,
    declaration_index: ?declaration_index.Index = null,

    pub fn create(allocator: Allocator, source: []const u16, version: u64) StoreError!Document {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const owned = try arena.allocator().dupe(u16, source);
        const parsed = try parser.parse(arena.allocator(), owned);
        var symbols: std.ArrayList(Symbol) = .empty;
        try collect(arena.allocator(), parsed.script.declarations, null, &symbols);
        return .{ .arena = arena, .source = owned, .source_hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(owned)), .version = version, .parsed = parsed, .symbols = symbols.items };
    }
};

fn sameSymbol(left: Symbol, right: Symbol) bool {
    return std.mem.eql(u16, left.name, right.name) and
        std.mem.eql(u16, left.detail, right.detail) and
        std.mem.eql(u8, left.kind, right.kind) and
        std.meta.eql(left.range, right.range) and
        left.name_offset == right.name_offset and left.parent == right.parent;
}

fn appendText(allocator: Allocator, buffer: *std.ArrayList(u16), text: []const u8) Allocator.Error!void {
    for (text) |byte| try buffer.append(allocator, byte);
}

fn detail(allocator: Allocator, declaration: parser.Declaration) Allocator.Error![]const u16 {
    if (declaration.kind == .function or declaration.kind == .signal) {
        var buffer: std.ArrayList(u16) = .empty;
        try buffer.appendSlice(allocator, declaration.name orelse &.{});
        try appendText(allocator, &buffer, "(");
        for (declaration.parameters, 0..) |parameter, index| {
            if (index != 0) try appendText(allocator, &buffer, ", ");
            try buffer.appendSlice(allocator, parameter.name);
            if (parameter.type_name) |name| {
                if (name.len != 0) {
                    try appendText(allocator, &buffer, ": ");
                    try buffer.appendSlice(allocator, name);
                }
            }
            if (parameter.default_value) |value| {
                try appendText(allocator, &buffer, " = ");
                try buffer.appendSlice(allocator, value);
            }
        }
        try appendText(allocator, &buffer, ")");
        if (declaration.return_type) |name| {
            if (name.len != 0) {
                try appendText(allocator, &buffer, " -> ");
                try buffer.appendSlice(allocator, name);
            }
        }
        return buffer.items;
    }
    if (declaration.type_name) |name| return name;
    if (declaration.extends_name) |name| {
        if (name.len != 0) {
            var buffer: std.ArrayList(u16) = .empty;
            try appendText(allocator, &buffer, "extends ");
            try buffer.appendSlice(allocator, name);
            return buffer.items;
        }
    }
    return &.{};
}

fn collect(allocator: Allocator, declarations: []const parser.Declaration, parent: ?usize, symbols: *std.ArrayList(Symbol)) Allocator.Error!void {
    const Frame = struct {
        declarations: []const parser.Declaration,
        parent: ?usize,
        index: usize = 0,
    };
    var frames: std.ArrayList(Frame) = .empty;
    defer frames.deinit(allocator);
    try frames.append(allocator, .{ .declarations = declarations, .parent = parent });
    while (frames.items.len > 0) {
        const frame = &frames.items[frames.items.len - 1];
        if (frame.index == frame.declarations.len) {
            _ = frames.pop();
            continue;
        }
        const declaration = frame.declarations[frame.index];
        frame.index += 1;
        if (declaration.kind == .extends) continue;
        var owner = frame.parent;
        if (declaration.name) |name| {
            if (name.len != 0) {
                const index = symbols.items.len;
                try symbols.append(allocator, .{
                    .name = name,
                    .detail = try detail(allocator, declaration),
                    .kind = declaration.kind.wireName(),
                    .range = declaration.range,
                    .name_offset = declaration.name_offset orelse declaration.range.start.offset,
                    .parent = frame.parent,
                });
                if (declaration.kind == .class or declaration.kind == .enum_decl) owner = index;
            }
        }
        if (declaration.kind == .class) try frames.append(allocator, .{ .declarations = declaration.declarations, .parent = owner });
        if (declaration.kind == .enum_decl) {
            for (declaration.members) |member| {
                try symbols.append(allocator, .{
                    .name = member.name,
                    .detail = declaration.name orelse &.{},
                    .kind = "enum_member",
                    .range = member.range,
                    .name_offset = member.range.start.offset,
                    .parent = owner,
                });
            }
        }
    }
}

test "document symbols preserve parents at the parser depth limit" {
    var source: std.ArrayList(u16) = .empty;
    defer source.deinit(std.testing.allocator);
    const class_line = std.unicode.utf8ToUtf16LeStringLiteral("class A:\n");
    for (0..parser.max_class_nesting) |level| {
        try source.appendNTimes(std.testing.allocator, '\t', level);
        try source.appendSlice(std.testing.allocator, class_line);
    }
    try source.appendNTimes(std.testing.allocator, '\t', parser.max_class_nesting);
    try source.appendSlice(std.testing.allocator, std.unicode.utf8ToUtf16LeStringLiteral("var leaf = 1\n"));
    var document = try Document.create(std.testing.allocator, source.items, 1);
    defer document.arena.deinit();
    try std.testing.expectEqual(parser.max_class_nesting + 1, document.symbols.len);
    try std.testing.expectEqual(@as(?usize, null), document.symbols[0].parent);
    for (document.symbols[1..], 0..) |symbol, index| {
        try std.testing.expectEqual(@as(?usize, index), symbol.parent);
    }
    try std.testing.expectEqualStrings("variable", document.symbols[parser.max_class_nesting].kind);
}

pub const Store = struct {
    allocator: Allocator,
    documents: std.StringHashMap(Document),
    source_units: usize = 0,
    parses: usize = 0,

    pub fn init(allocator: Allocator) Store {
        return .{ .allocator = allocator, .documents = std.StringHashMap(Document).init(allocator) };
    }

    pub fn deinit(self: *Store) void {
        var iterator = self.documents.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.arena.deinit();
        }
        self.documents.deinit();
    }

    pub fn get(self: *Store, uri: []const u8, version: u64) StoreError!*const Document {
        const document = self.documents.getPtr(uri) orelse return error.MissingDocument;
        if (document.version != version) return error.StaleVersion;
        return document;
    }

    pub fn put(self: *Store, uri: []const u8, source: []const u16, version: u64) StoreError!*const Document {
        const previous = self.documents.getPtr(uri);
        if (previous) |document| {
            if (version < document.version) return error.StaleVersion;
            if (version == document.version) {
                if (!std.mem.eql(u16, document.source, source)) return error.StaleVersion;
                return document;
            }
            if (std.mem.eql(u16, document.source, source)) {
                document.base_version = document.version;
                document.version = version;
                document.changes = &.{};
                return document;
            }
        }
        const old_length = if (previous) |document| document.source.len else 0;
        const source_units = std.math.add(usize, self.source_units - old_length, source.len) catch return error.CapacityExceeded;
        var replacement = try Document.create(self.allocator, source, version);
        errdefer replacement.arena.deinit();
        if (previous) |document| {
            if (replacement.symbols.len == document.symbols.len) {
                var changes: std.ArrayList(usize) = .empty;
                for (replacement.symbols, document.symbols, 0..) |current, old, index| {
                    if (!sameSymbol(current, old)) try changes.append(replacement.arena.allocator(), index);
                }
                replacement.base_version = document.version;
                replacement.changes = changes.items;
            }
            document.arena.deinit();
            document.* = replacement;
        } else {
            const key = try self.allocator.dupe(u8, uri);
            errdefer self.allocator.free(key);
            try self.documents.put(key, replacement);
        }
        self.source_units = source_units;
        self.parses += 1;
        return self.documents.getPtr(uri).?;
    }

    pub fn edit(self: *Store, uri: []const u8, version: u64, base_version: u64, start: usize, end: usize, text: []const u16) StoreError!*const Document {
        const document = try self.get(uri, base_version);
        if (version <= base_version) return error.StaleVersion;
        if (start > end or end > document.source.len) return error.InvalidEdit;
        const retained = document.source.len - (end - start);
        const source_length = std.math.add(usize, retained, text.len) catch return error.CapacityExceeded;
        const source = try self.allocator.alloc(u16, source_length);
        defer self.allocator.free(source);
        @memcpy(source[0..start], document.source[0..start]);
        @memcpy(source[start..][0..text.len], text);
        @memcpy(source[start + text.len ..], document.source[end..]);
        return self.put(uri, source, version);
    }

    pub fn close(self: *Store, uri: []const u8) void {
        const removed = self.documents.fetchRemove(uri) orelse return;
        self.source_units -= removed.value.source.len;
        var document = removed.value;
        document.arena.deinit();
        self.allocator.free(removed.key);
    }

    pub fn queryDeclarations(self: *Store, uri: []const u8, version: u64, parent: ?usize, name: ?[]const u16) StoreError![]const usize {
        _ = try self.get(uri, version);
        const document = self.documents.getPtr(uri).?;
        if (parent) |owner| {
            if (owner >= document.symbols.len) return error.InvalidContainer;
            const kind = document.symbols[owner].kind;
            if (!std.mem.eql(u8, kind, "class") and !std.mem.eql(u8, kind, "enum")) return error.InvalidContainer;
        }
        if (document.declaration_index == null) {
            document.declaration_index = try declaration_index.Index.create(document.arena.allocator(), document.symbols);
        }
        return document.declaration_index.?.query(parent, name);
    }
};

test "documents cache revisions and reject edits transactionally" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const source = std.unicode.utf8ToUtf16LeStringLiteral("var first: int = 1\r\n");
    const first = try store.put("file:///test.gd", source, 1);
    try std.testing.expectEqual(@as(usize, 1), first.symbols.len);
    _ = try store.get("file:///test.gd", 1);
    _ = try store.put("file:///test.gd", source, 1);
    try std.testing.expectEqual(@as(usize, 1), store.parses);
    try std.testing.expectError(error.StaleVersion, store.edit("file:///test.gd", 2, 0, 4, 9, &.{}));
    try std.testing.expectError(error.InvalidEdit, store.edit("file:///test.gd", 2, 1, 9, 4, &.{}));
    const edited = try store.edit("file:///test.gd", 2, 1, 4, 9, std.unicode.utf8ToUtf16LeStringLiteral("second"));
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("second"), edited.symbols[0].name);
    try std.testing.expectEqual(@as(usize, 2), store.parses);
    store.close("file:///test.gd");
    try std.testing.expectEqual(@as(usize, 0), store.source_units);
    try std.testing.expectError(error.MissingDocument, store.get("file:///test.gd", 2));
    _ = try store.put("file:///test.gd", source, 1);
}

test "document edits preserve UTF-16 code units including split surrogate pairs" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const source = [_]u16{ 'v', 'a', 'r', ' ', 'a', ' ', '=', ' ', '"', 0xd83d, 0xde00, '"', '\r', '\n' };
    _ = try store.put("unicode", &source, 1);
    const edited = try store.edit("unicode", 2, 1, 10, 11, &.{0xde01});
    try std.testing.expectEqual(@as(u16, 0xd83d), edited.source[9]);
    try std.testing.expectEqual(@as(u16, 0xde01), edited.source[10]);
    try std.testing.expectEqual(@as(u16, '\r'), edited.source[12]);
    try std.testing.expectError(error.StaleVersion, store.put("unicode", &source, 1));
    try std.testing.expectError(error.StaleVersion, store.put("unicode", &source, 2));
    try std.testing.expectEqual(@as(u64, 2), (try store.get("unicode", 2)).version);
}

test "document count grows with the allocator while the source budget is reclaimed on close" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const count = 512;
    for (0..count) |index| {
        const uri = try std.fmt.allocPrint(std.testing.allocator, "file{d}", .{index});
        defer std.testing.allocator.free(uri);
        _ = try store.put(uri, &.{}, 1);
    }
    try std.testing.expectEqual(@as(usize, count), store.documents.count());
    const source = std.unicode.utf8ToUtf16LeStringLiteral("var value = 1\n");
    _ = try store.put("budget", source, 1);
    try std.testing.expectEqual(source.len, store.source_units);
    store.close("budget");
    try std.testing.expectEqual(@as(usize, 0), store.source_units);
}

test "document source storage grows beyond the former budget and is reclaimed on shrink" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const source_length = 32 * 1024 * 1024 + 1;
    const source = try std.testing.allocator.alloc(u16, source_length);
    defer std.testing.allocator.free(source);
    @memset(source, 'a');
    _ = try store.put("budget", source, 1);
    try std.testing.expectEqual(source_length, store.source_units);
    _ = try store.put("budget", &.{}, 2);
    try std.testing.expectEqual(@as(usize, 0), store.source_units);
}

test "outline changes omit identical entries and invalidate after structural edits" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("delta", std.unicode.utf8ToUtf16LeStringLiteral("var a = 1\nvar b = 2\n"), 1);
    const unchanged = try store.edit("delta", 2, 1, 8, 9, &.{'3'});
    try std.testing.expectEqual(@as(usize, 0), unchanged.changes.?.len);
    try std.testing.expectEqual(@as(?u64, 1), unchanged.base_version);
    const renamed = try store.edit("delta", 3, 2, 4, 5, &.{'c'});
    try std.testing.expectEqualSlices(usize, &.{0}, renamed.changes.?);
    const structural = try store.edit("delta", 4, 3, 10, 20, &.{});
    try std.testing.expectEqual(@as(?[]const usize, null), structural.changes);
}

test "version advances without text changes reuse the native parse" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const source = std.unicode.utf8ToUtf16LeStringLiteral("var a = 1\n");
    _ = try store.put("same", source, 1);
    const updated = try store.put("same", source, 2);
    try std.testing.expectEqual(@as(usize, 1), store.parses);
    try std.testing.expectEqual(@as(u64, 2), updated.version);
    try std.testing.expectEqual(@as(?u64, 1), updated.base_version);
    try std.testing.expectEqual(@as(usize, 0), updated.changes.?.len);
}

test "declaration index separates containers and duplicate names in source order" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("members", std.unicode.utf8ToUtf16LeStringLiteral(
        "var value = 1\nvar value = 2\nclass First:\n\tvar value = 3\n\tenum Mode { ON, OFF }\nclass Second:\n\tvar value = 4\n",
    ), 1);
    try std.testing.expect((try store.get("members", 1)).declaration_index == null);
    const name = std.unicode.utf8ToUtf16LeStringLiteral("value");
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, try store.queryDeclarations("members", 1, null, name));
    try std.testing.expectEqualSlices(usize, &.{ 3, 4 }, try store.queryDeclarations("members", 1, 2, null));
    try std.testing.expectEqualSlices(usize, &.{3}, try store.queryDeclarations("members", 1, 2, name));
    try std.testing.expectEqualSlices(usize, &.{ 5, 6 }, try store.queryDeclarations("members", 1, 4, null));
    try std.testing.expectEqualSlices(usize, &.{8}, try store.queryDeclarations("members", 1, 7, name));
    try std.testing.expectEqual(@as(usize, 0), (try store.queryDeclarations("members", 1, null, &.{})).len);
    try std.testing.expectError(error.InvalidContainer, store.queryDeclarations("members", 1, 0, null));
    try std.testing.expectError(error.InvalidContainer, store.queryDeclarations("members", 1, 99, null));
    try std.testing.expectError(error.StaleVersion, store.queryDeclarations("members", 2, null, null));
    try std.testing.expectEqual(@as(usize, 1), store.parses);
    _ = try store.edit("members", 2, 1, 4, 9, std.unicode.utf8ToUtf16LeStringLiteral("other"));
    try std.testing.expect((try store.get("members", 2)).declaration_index == null);
    try std.testing.expectEqualSlices(usize, &.{1}, try store.queryDeclarations("members", 2, null, name));
    try std.testing.expectEqualSlices(usize, &.{0}, try store.queryDeclarations("members", 2, null, std.unicode.utf8ToUtf16LeStringLiteral("other")));
    store.close("members");
    try std.testing.expectError(error.MissingDocument, store.queryDeclarations("members", 2, null, null));
}

test "declaration names compare UTF-16 units without case folding" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("names", std.unicode.utf8ToUtf16LeStringLiteral("var Name = 1\nvar name = 2\n"), 1);
    try std.testing.expectEqualSlices(usize, &.{0}, try store.queryDeclarations("names", 1, null, std.unicode.utf8ToUtf16LeStringLiteral("Name")));
    try std.testing.expectEqualSlices(usize, &.{1}, try store.queryDeclarations("names", 1, null, std.unicode.utf8ToUtf16LeStringLiteral("name")));
}

fn exerciseAllocationFailures(allocator: Allocator) !void {
    var store = Store.init(allocator);
    defer store.deinit();
    _ = try store.put("allocation", std.unicode.utf8ToUtf16LeStringLiteral("class Inner:\n\tfunc run(value: int = 1) -> int:\n\t\treturn value\n"), 1);
    _ = try store.queryDeclarations("allocation", 1, null, null);
    _ = try store.queryDeclarations("allocation", 1, 0, std.unicode.utf8ToUtf16LeStringLiteral("run"));
    _ = try store.edit("allocation", 2, 1, 6, 11, std.unicode.utf8ToUtf16LeStringLiteral("Other"));
    _ = try store.queryDeclarations("allocation", 2, null, null);
    store.close("allocation");
}

test "document ownership releases every failed allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseAllocationFailures, .{});
}
