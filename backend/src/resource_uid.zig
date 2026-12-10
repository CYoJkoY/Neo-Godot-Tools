const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn parse(text: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, text, "uid://")) return null;
    var result: u64 = 0;
    for (text[6..]) |byte| {
        const digit: u64 = switch (byte) {
            'a'...'z' => byte - 'a',
            '0'...'9' => byte - '0' + 25,
            else => return null,
        };
        result = result *% 34 +% digit;
    }
    return result & 0x7fffffffffffffff;
}

pub const Registry = struct {
    const Target = struct { uri: []const u8, count: usize };

    allocator: Allocator,
    paths: std.StringHashMap(u64),
    ids: std.AutoHashMap(u64, Target),

    pub fn init(allocator: Allocator) Registry {
        return .{
            .allocator = allocator,
            .paths = std.StringHashMap(u64).init(allocator),
            .ids = std.AutoHashMap(u64, Target).init(allocator),
        };
    }

    pub fn deinit(self: *Registry) void {
        var paths = self.paths.keyIterator();
        while (paths.next()) |uri| self.allocator.free(uri.*);
        self.paths.deinit();
        self.ids.deinit();
    }

    pub fn set(self: *Registry, uri: []const u8, id: ?u64) Allocator.Error!void {
        if (id == null) {
            self.remove(uri);
            return;
        }
        if (self.paths.get(uri)) |previous| if (previous == id.?) return;
        try self.paths.ensureUnusedCapacity(1);
        try self.ids.ensureUnusedCapacity(1);
        const owned = try self.allocator.dupe(u8, uri);
        self.remove(uri);
        self.paths.putAssumeCapacity(owned, id.?);
        const target = self.ids.getOrPutAssumeCapacity(id.?);
        if (target.found_existing) {
            target.value_ptr.count += 1;
        } else {
            target.value_ptr.* = .{ .uri = owned, .count = 1 };
        }
    }

    pub fn remove(self: *Registry, uri: []const u8) void {
        const removed = self.paths.fetchRemove(uri) orelse return;
        defer self.allocator.free(removed.key);
        const target = self.ids.getPtr(removed.value).?;
        if (target.count == 1) {
            _ = self.ids.remove(removed.value);
            return;
        }
        target.count -= 1;
        if (std.mem.eql(u8, target.uri, removed.key)) {
            var entries = self.paths.iterator();
            while (entries.next()) |entry| if (entry.value_ptr.* == removed.value) {
                target.uri = entry.key_ptr.*;
                break;
            };
        }
    }

    pub fn resolve(self: *const Registry, id: u64) ?[]const u8 {
        const target = self.ids.get(id) orelse return null;
        return if (target.count == 1) target.uri else null;
    }
};

test "UID decoding matches Godot's historical alphabet overflow and sign masking" {
    try std.testing.expectEqual(@as(?u64, 0), parse("uid://a"));
    try std.testing.expectEqual(@as(?u64, 25), parse("uid://0"));
    try std.testing.expectEqual(parse("uid://0"), parse("uid://z"));
    try std.testing.expectEqual(parse("uid://ba"), parse("uid://9"));
    try std.testing.expectEqual(@as(?u64, 0x7fffffffffffffff), parse("uid://d4n4ub6itg400"));
    try std.testing.expectEqual(@as(?u64, 0), parse("uid://d4n4ub6itg401"));
    try std.testing.expectEqual(parse("uid://b"), parse("uid://aab"));
    for ([_][]const u8{ "res://b", "uid://<invalid>", "uid://A", "uid://b/", "uid://b\n" }) |invalid| {
        try std.testing.expect(parse(invalid) == null);
    }
}

test "UID registry invalidates old mappings and rejects duplicate identities until removal" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.set("file:///project/a.gd", 1);
    try std.testing.expectEqualStrings("file:///project/a.gd", registry.resolve(1).?);
    try registry.set("file:///project/b.gd", 1);
    try std.testing.expect(registry.resolve(1) == null);
    registry.remove("file:///project/a.gd");
    try std.testing.expectEqualStrings("file:///project/b.gd", registry.resolve(1).?);
    try registry.set("file:///project/b.gd", 2);
    try std.testing.expect(registry.resolve(1) == null);
    try std.testing.expectEqualStrings("file:///project/b.gd", registry.resolve(2).?);
    try registry.set("file:///project/b.gd", null);
    try std.testing.expect(registry.resolve(2) == null);
}

test "UID registry grows past eight thousand entries without dropping data" {
    var registry = Registry.init(std.testing.allocator);
    defer registry.deinit();
    var buffer: [32]u8 = undefined;
    for (0..8193) |index| {
        try registry.set(try std.fmt.bufPrint(&buffer, "file:///project/{d}.gd", .{index}), @intCast(index + 1));
    }
    try std.testing.expectEqual(@as(usize, 8193), registry.paths.count());
    try std.testing.expectEqualStrings("file:///project/0.gd", registry.resolve(1).?);
    try std.testing.expectEqualStrings("file:///project/8192.gd", registry.resolve(8193).?);
}
