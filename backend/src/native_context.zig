const std = @import("std");
const documents = @import("document_store.zig");
const workspace_index = @import("workspace_index.zig");
const engine_api = @import("engine_api.zig");
const Allocator = std.mem.Allocator;
const Error = Allocator.Error || error{InvalidParams};

pub const Result = struct { name: []const u8, owner: ?[]const u8, member: bool, start: usize };
pub const Query = struct {
    allocator: Allocator,
    document: *const documents.Document,
    offset: usize,
    workspace: ?*workspace_index.Store,
    uri: []const u8,
    api: engine_api.Api,
};

fn identifier(unit: u16) bool {
    return unit == '_' or (unit >= 'a' and unit <= 'z') or (unit >= 'A' and unit <= 'Z') or (unit >= '0' and unit <= '9');
}

fn utf8(allocator: Allocator, text: []const u16) Allocator.Error![]const u8 {
    return std.unicode.utf16LeToUtf8Alloc(allocator, text) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => try allocator.dupe(u8, "\xef\xbf\xbd"),
    };
}

fn fallback(query: Query, start: usize) Allocator.Error!workspace_index.NativeContext {
    var base: ?[]const u8 = null;
    for (query.document.parsed.script.declarations) |declaration| {
        if (declaration.kind != .extends) continue;
        base = try utf8(query.allocator, declaration.name orelse &.{});
        break;
    }
    const source = query.document.source;
    if (start == 0 or source[start - 1] != '.') return .{ .owner = base, .member = false };
    var receiver = start - 1;
    while (receiver > 0 and identifier(source[receiver - 1])) receiver -= 1;
    const name = try utf8(query.allocator, source[receiver .. start - 1]);
    const owner = if (std.mem.eql(u8, name, "self") or std.mem.eql(u8, name, "super")) base else name;
    return .{ .owner = owner, .member = true };
}

pub fn infer(query: Query) Error!Result {
    const source = query.document.source;
    var start = @min(query.offset, source.len);
    var end = start;
    while (start > 0 and identifier(source[start - 1])) start -= 1;
    while (end < source.len and identifier(source[end])) end += 1;
    const context = if (query.workspace) |index|
        index.nativeContext(query.uri, query.offset, query.api) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidParams,
        }
    else
        try fallback(query, start);
    return .{ .name = try utf8(query.allocator, source[start..end]), .owner = context.owner, .member = context.member, .start = start };
}

pub fn member(api: engine_api.Api, context: Result) ?engine_api.Member {
    if (context.owner) |owner| if (engine_api.findMember(api, owner, context.name)) |found| return found;
    return if (!context.member) engine_api.global(api, context.name) else null;
}
