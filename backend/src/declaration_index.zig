const std = @import("std");
const Allocator = std.mem.Allocator;

const Key = struct {
    parent: ?usize,
    name: []const u16,
};

const Context = struct {
    pub fn hash(_: Context, key: Key) u64 {
        const owner = key.parent orelse std.math.maxInt(usize);
        return std.hash.Wyhash.hash(@intCast(owner), std.mem.sliceAsBytes(key.name));
    }

    pub fn eql(_: Context, left: Key, right: Key) bool {
        return left.parent == right.parent and std.mem.eql(u16, left.name, right.name);
    }
};

pub const Index = struct {
    by_parent: std.AutoHashMap(?usize, std.ArrayList(usize)),
    by_name: std.HashMap(Key, std.ArrayList(usize), Context, std.hash_map.default_max_load_percentage),

    pub fn create(allocator: Allocator, symbols: anytype) Allocator.Error!Index {
        var index: Index = .{
            .by_parent = std.AutoHashMap(?usize, std.ArrayList(usize)).init(allocator),
            .by_name = std.HashMap(Key, std.ArrayList(usize), Context, std.hash_map.default_max_load_percentage).init(allocator),
        };
        errdefer index.deinit(allocator);
        for (symbols, 0..) |symbol, position| {
            const parent = try index.by_parent.getOrPut(symbol.parent);
            if (!parent.found_existing) parent.value_ptr.* = .empty;
            try parent.value_ptr.append(allocator, position);
            const named = try index.by_name.getOrPut(.{ .parent = symbol.parent, .name = symbol.name });
            if (!named.found_existing) named.value_ptr.* = .empty;
            try named.value_ptr.append(allocator, position);
        }
        return index;
    }

    pub fn deinit(self: *Index, allocator: Allocator) void {
        var parents = self.by_parent.valueIterator();
        while (parents.next()) |entries| entries.deinit(allocator);
        self.by_parent.deinit();
        var names = self.by_name.valueIterator();
        while (names.next()) |entries| entries.deinit(allocator);
        self.by_name.deinit();
    }

    pub fn query(self: *const Index, parent: ?usize, name: ?[]const u16) []const usize {
        const entries = if (name) |text|
            self.by_name.get(.{ .parent = parent, .name = text })
        else
            self.by_parent.get(parent);
        return if (entries) |found| found.items else &.{};
    }
};

test "index compares exact UTF-16 names including unpaired surrogates" {
    const Symbol = struct { name: []const u16, parent: ?usize };
    const symbols = [_]Symbol{
        .{ .name = std.unicode.utf8ToUtf16LeStringLiteral("中文"), .parent = null },
        .{ .name = &.{ 0xd800, 'a' }, .parent = null },
        .{ .name = &.{ 0xdc00, 'a' }, .parent = null },
        .{ .name = std.unicode.utf8ToUtf16LeStringLiteral("中文"), .parent = 0 },
    };
    var index = try Index.create(std.testing.allocator, &symbols);
    defer index.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(usize, &.{0}, index.query(null, symbols[0].name));
    try std.testing.expectEqualSlices(usize, &.{1}, index.query(null, &.{ 0xd800, 'a' }));
    try std.testing.expectEqualSlices(usize, &.{2}, index.query(null, &.{ 0xdc00, 'a' }));
    try std.testing.expectEqualSlices(usize, &.{3}, index.query(0, symbols[0].name));
}
