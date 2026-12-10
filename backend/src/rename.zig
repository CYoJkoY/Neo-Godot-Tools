//! Native intra-document rename planning.
//!
//! Rename reuses the binding reference engine: every occurrence of the
//! binding under the cursor, declaration included, becomes one edit that
//! replaces the identifier range with the requested name. The engine is
//! single-document; cross-file rename stays with the workspace index.

const std = @import("std");
const Allocator = std.mem.Allocator;
const documents = @import("document_store.zig");
const generation_diagnostics = @import("generation_diagnostics.zig");
const parser = @import("parser.zig");
const references = @import("references.zig");
const unicode_identifiers = @import("unicode_identifiers.zig");

pub const Generation = generation_diagnostics.Generation;

pub const Edit = struct {
    new_name: []const u16,
    range: parser.Range,
};

pub const Result = struct {
    resolved: bool,
    edits: []const Edit,
};

/// Plans rename edits for the binding under `offset`.
///
/// `new_name` is UTF-16 like every other identifier in the document model.
/// An unresolved token yields `resolved: false` with no edits instead of an
/// error so the adapter can fall back to the workspace index.
pub fn renameAt(
    allocator: Allocator,
    document: *const documents.Document,
    offset: usize,
    new_name: []const u16,
) Allocator.Error!Result {
    const found = try references.referencesAt(allocator, document, offset, true);
    if (!found.resolved or found.references.len == 0) return .{ .resolved = false, .edits = &.{} };
    const edits = try allocator.alloc(Edit, found.references.len);
    for (found.references, edits) |reference, *edit| {
        edit.* = .{ .new_name = new_name, .range = reference.range };
    }
    return .{ .resolved = true, .edits = edits };
}

const godot3_keywords = [_][]const u8{
    "and",        "as",     "assert",     "break",  "breakpoint", "class",
    "class_name", "const",  "continue",   "elif",   "else",       "enum",
    "extends",    "for",    "func",       "if",     "in",         "is",
    "match",      "not",    "onready",    "or",     "pass",       "preload",
    "return",     "self",   "setget",     "signal", "static",     "tool",
    "var",        "void",   "while",      "yield",  "export",     "master",
    "mastersync", "puppet", "puppetsync", "remote", "remotesync", "slave",
    "sync",       "PI",     "TAU",        "_",      "INF",        "NAN",
    "null",       "true",   "false",
};

const godot4_keywords = [_][]const u8{
    "and",     "as",         "assert",    "await",    "break",  "breakpoint",
    "class",   "class_name", "const",     "continue", "elif",   "else",
    "enum",    "extends",    "for",       "func",     "if",     "in",
    "is",      "match",      "namespace", "not",      "or",     "pass",
    "preload", "return",     "self",      "signal",   "static", "super",
    "trait",   "var",        "void",      "when",     "while",  "yield",
    "INF",     "NAN",        "PI",        "TAU",      "_",      "false",
    "null",    "true",
};

fn isGodot3Identifier(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |byte, index| {
        const allowed = byte == '_' or std.ascii.isAlphabetic(byte) or (index > 0 and std.ascii.isDigit(byte));
        if (!allowed) return false;
    }
    return true;
}

fn isGodot4Identifier(name: []const u8) bool {
    var iterator = (std.unicode.Utf8View.init(name) catch return false).iterator();
    const first = iterator.nextCodepoint() orelse return false;
    if (!unicode_identifiers.isXidStart(first)) return false;
    while (iterator.nextCodepoint()) |codepoint| {
        if (!unicode_identifiers.isXidContinue(codepoint)) return false;
    }
    return true;
}

fn isKeyword(name: []const u8, list: []const []const u8) bool {
    for (list) |keyword| {
        if (std.mem.eql(u8, name, keyword)) return true;
    }
    return false;
}

/// Whether `name` can spell a GDScript identifier in `generation`.
///
/// Godot 3 accepts ASCII letters, digits and `_`; Godot 4 follows Unicode
/// `XID_Start`/`XID_Continue` as the engine tokenizer does. Reserved words of
/// the selected generation are rejected because the rename would produce
/// unparsable code. Invalid UTF-8 is never an identifier.
pub fn isValidIdentifier(name: []const u8, generation: Generation) bool {
    return switch (generation) {
        .godot3 => isGodot3Identifier(name) and !isKeyword(name, &godot3_keywords),
        .godot4 => isGodot4Identifier(name) and !isKeyword(name, &godot4_keywords),
    };
}

fn parseTestDocument(store: *documents.Store, source: []const u8) !*const documents.Document {
    const units = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, source);
    defer std.testing.allocator.free(units);
    return store.put("file:///rename.gd", units, 1);
}

fn sourceIndexOf(source: []const u8, needle: []const u8) usize {
    return std.mem.indexOf(u8, source, needle) orelse std.debug.panic("missing needle: {s}", .{needle});
}

test "rename edits declaration and every reference" {
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const source =
        "var speed: int = 1\n" ++
        "func run() -> void:\n" ++
        "\tspeed = speed + 1\n";
    const document = try parseTestDocument(&store, source);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const new_name = std.unicode.utf8ToUtf16LeStringLiteral("velocity");

    const result = try renameAt(arena.allocator(), document, sourceIndexOf(source, "speed + 1"), new_name);

    try std.testing.expect(result.resolved);
    try std.testing.expectEqual(@as(usize, 3), result.edits.len);
    for (result.edits) |edit| {
        try std.testing.expectEqualSlices(u16, new_name, edit.new_name);
    }
    try std.testing.expectEqual(@as(usize, sourceIndexOf(source, "speed: int")), result.edits[0].range.start.offset);
}

test "rename reports unresolved tokens without edits" {
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, "var value: int = 1\n");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try renameAt(arena.allocator(), document, 0, std.unicode.utf8ToUtf16LeStringLiteral("other"));

    try std.testing.expect(!result.resolved);
    try std.testing.expectEqual(@as(usize, 0), result.edits.len);
}

test "identifier validation rejects malformed and reserved names" {
    for ([_]Generation{ .godot3, .godot4 }) |generation| {
        try std.testing.expect(isValidIdentifier("velocity", generation));
        try std.testing.expect(isValidIdentifier("_inner2", generation));
        try std.testing.expect(!isValidIdentifier("", generation));
        try std.testing.expect(!isValidIdentifier("2fast", generation));
        try std.testing.expect(!isValidIdentifier("has space", generation));
        try std.testing.expect(!isValidIdentifier("if", generation));
        try std.testing.expect(!isValidIdentifier("PI", generation));
    }
}

test "identifier validation follows each generation's keyword set" {
    try std.testing.expect(!isValidIdentifier("onready", .godot3));
    try std.testing.expect(isValidIdentifier("onready", .godot4));
    try std.testing.expect(!isValidIdentifier("sync", .godot3));
    try std.testing.expect(isValidIdentifier("sync", .godot4));
    try std.testing.expect(!isValidIdentifier("await", .godot4));
    try std.testing.expect(isValidIdentifier("await", .godot3));
    try std.testing.expect(!isValidIdentifier("namespace", .godot4));
    try std.testing.expect(isValidIdentifier("namespace", .godot3));
    try std.testing.expect(!isValidIdentifier("trait", .godot4));
    try std.testing.expect(isValidIdentifier("trait", .godot3));
    try std.testing.expect(!isValidIdentifier("when", .godot4));
    try std.testing.expect(!isValidIdentifier("_", .godot4));
    try std.testing.expect(!isValidIdentifier("_", .godot3));
}

test "identifier validation follows each generation's character set" {
    try std.testing.expect(isValidIdentifier("café", .godot4));
    try std.testing.expect(!isValidIdentifier("café", .godot3));
    try std.testing.expect(isValidIdentifier("変数", .godot4));
    try std.testing.expect(!isValidIdentifier("変数", .godot3));
    try std.testing.expect(!isValidIdentifier("\xff\xfe", .godot4));
    try std.testing.expect(!isValidIdentifier("2変数", .godot4));
    try std.testing.expect(isValidIdentifier("a\u{0301}", .godot4));
    try std.testing.expect(!isValidIdentifier("\u{0301}a", .godot4));
}
