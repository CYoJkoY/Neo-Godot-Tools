const std = @import("std");
const Allocator = std.mem.Allocator;
const metadata = @import("scene_metadata.zig");
const brotli = @import("brotli");

pub const Error = Allocator.Error || error{ InvalidScene, Unsupported };
const max_entries = 1_000_000;

const Reader = struct {
    source: []const u8,
    offset: usize = 0,
    big: bool = false,
    real64: bool = false,

    fn take(self: *Reader, length: usize) Error![]const u8 {
        if (self.offset > self.source.len or length > self.source.len - self.offset) return error.InvalidScene;
        const bytes = self.source[self.offset .. self.offset + length];
        self.offset += length;
        return bytes;
    }

    fn int(self: *Reader, comptime T: type) Error!T {
        const bytes = try self.take(@sizeOf(T));
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], if (self.big) .big else .little);
    }

    fn text(self: *Reader, allocator: Allocator) Error![]const u8 {
        const length = try self.int(u32);
        return self.textLength(allocator, length);
    }

    fn textLength(self: *Reader, allocator: Allocator, length: u32) Error![]const u8 {
        if (length > max_entries * 64) return error.InvalidScene;
        const terminated = try self.take(length);
        var bytes = terminated;
        if (bytes.len >= 3 and std.mem.eql(u8, bytes[0..3], &.{ 0xef, 0xbb, 0xbf })) bytes = bytes[3..];
        if (std.mem.indexOfScalar(u8, bytes, 0)) |end| bytes = bytes[0..end];
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidScene;
        return try allocator.dupe(u8, bytes);
    }

    fn getName(self: *Reader, allocator: Allocator, names: [][]const u8) Error![]const u8 {
        const id = try self.int(u32);
        if (id & 0x80000000 != 0) return self.textLength(allocator, id & 0x7fffffff);
        if (id >= names.len) return error.InvalidScene;
        return names[id];
    }

    fn real(self: *Reader) Error!void {
        _ = try self.take(if (self.real64) 8 else 4);
    }
};

const Value = union(enum) { none, integer: i64, text: []const u8, internal: u32, external: u32, array: []Value, dictionary: Dictionary, other };
const Dictionary = struct { keys: []Value, values: []Value };
const Externals = struct { paths: [][]const u8, uids: []?u64 };
const Script = metadata.EmbeddedScript;
const Variant = struct {
    const nil: u32 = 1;
    const boolean: u32 = 2;
    const integer: u32 = 3;
    const real: u32 = 4;
    const string: u32 = 5;
    const vector2: u32 = 10;
    const rect2: u32 = 11;
    const vector3: u32 = 12;
    const plane: u32 = 13;
    const quaternion: u32 = 14;
    const aabb: u32 = 15;
    const basis: u32 = 16;
    const transform: u32 = 17;
    const transform2d: u32 = 18;
    const color: u32 = 20;
    const legacy_image: u32 = 21;
    const node_path: u32 = 22;
    const rid: u32 = 23;
    const object: u32 = 24;
    const dictionary: u32 = 26;
    const array: u32 = 30;
    const byte_array: u32 = 31;
    const int32_array: u32 = 32;
    const float32_array: u32 = 33;
    const string_array: u32 = 34;
    const vector3_array: u32 = 35;
    const color_array: u32 = 36;
    const vector2_array: u32 = 37;
    const int64: u32 = 40;
    const double: u32 = 41;
    const callable: u32 = 42;
    const signal: u32 = 43;
    const string_name: u32 = 44;
    const vector2i: u32 = 45;
    const rect2i: u32 = 46;
    const vector3i: u32 = 47;
    const packed_int64: u32 = 48;
    const packed_float64: u32 = 49;
    const vector4: u32 = 50;
    const vector4i: u32 = 51;
    const projection: u32 = 52;
    const packed_vector4: u32 = 53;
};

pub fn create(allocator: Allocator, source: []const u8) Error!metadata.Metadata {
    if (std.mem.startsWith(u8, source, "RSCC")) {
        const unpacked = try decompress(allocator, source);
        defer allocator.free(unpacked);
        return createResource(allocator, unpacked, 0);
    }
    if (!std.mem.startsWith(u8, source, "RSRC")) return error.Unsupported;
    return createResource(allocator, source, 4);
}

const Header = struct { major: u32, format: u32, flags: u32, resource: metadata.ResourceHeader };

fn readHeader(header: *Reader, allocator: Allocator) Error!Header {
    header.big = (try header.int(u32)) != 0;
    header.real64 = (try header.int(u32)) != 0;
    const major = try header.int(u32);
    _ = try header.int(u32);
    const format = try header.int(u32);
    const is3 = major == 3;
    if ((!is3 and major != 4) or (is3 and format > 3) or (!is3 and format > 6)) return error.Unsupported;
    const main_type = try header.text(allocator);
    if (main_type.len == 0) return error.InvalidScene;
    _ = try header.int(u64);
    var uid: ?u64 = null;
    var flags: u32 = 0;
    if (is3) {
        for (0..14) |_| _ = try header.int(u32);
    } else {
        flags = try header.int(u32);
        header.real64 = flags & 4 != 0;
        const id = try header.int(u64);
        if (flags & 2 != 0 and id <= std.math.maxInt(i64)) uid = id;
        if (flags & 8 != 0) _ = try header.text(allocator);
        for (0..11) |_| _ = try header.int(u32);
    }
    return .{ .major = major, .format = format, .flags = flags, .resource = .{ .type_name = main_type, .uid = uid } };
}

pub fn readResourceHeader(allocator: Allocator, source: []const u8) Error!metadata.ResourceHeader {
    if (std.mem.startsWith(u8, source, "RSCC")) {
        const unpacked = try decompress(allocator, source);
        defer allocator.free(unpacked);
        var reader = Reader{ .source = unpacked };
        return readResourceMetadata(&reader, allocator);
    }
    if (!std.mem.startsWith(u8, source, "RSRC")) return error.Unsupported;
    var reader = Reader{ .source = source, .offset = 4 };
    return readResourceMetadata(&reader, allocator);
}

const Tables = struct { strings: [][]const u8, externals: Externals, offsets: []u64, ids: [][]const u8 };

fn readTables(header: *Reader, allocator: Allocator, flags: u32) Error!Tables {
    const strings = try readStrings(header, allocator);
    const external_count = try boundedCount(header);
    const externals = Externals{ .paths = try allocator.alloc([]const u8, external_count), .uids = try allocator.alloc(?u64, external_count) };
    for (externals.paths, 0..) |*path, index| {
        _ = try header.text(allocator);
        path.* = try header.text(allocator);
        externals.uids[index] = if (flags & 2 != 0) try header.int(u64) else null;
    }
    const internal_count = try boundedCount(header);
    const offsets = try allocator.alloc(u64, internal_count);
    const ids = try allocator.alloc([]const u8, internal_count);
    for (offsets, ids) |*resource_offset, *id| {
        id.* = try header.text(allocator);
        resource_offset.* = try header.int(u64);
    }
    return .{ .strings = strings, .externals = externals, .offsets = offsets, .ids = ids };
}

fn readResourceMetadata(header: *Reader, allocator: Allocator) Error!metadata.ResourceHeader {
    const info = try readHeader(header, allocator);
    var result = info.resource;
    result.script = readBinaryResourceScript(header, allocator, info) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidScene, error.Unsupported => null,
    };
    return result;
}

fn readBinaryResourceScript(header: *Reader, allocator: Allocator, info: Header) Error!?metadata.AttachedScript {
    const tables = try readTables(header, allocator, info.flags);
    if (tables.offsets.len == 0) return error.InvalidScene;
    const main_offset = tables.offsets[tables.offsets.len - 1];
    if (main_offset < header.offset or main_offset > header.source.len) return error.InvalidScene;
    var resource = header.*;
    resource.offset = @intCast(main_offset);
    const resource_type = try resource.text(allocator);
    if (!std.mem.eql(u8, resource_type, info.resource.type_name)) return error.InvalidScene;
    const properties = try boundedCount(&resource);
    var attachment: Value = .none;
    for (0..properties) |_| {
        const name = try resource.getName(allocator, tables.strings);
        const value = try readVariant(&resource, allocator, tables.strings, tables.externals, info.format, info.major == 3);
        if (std.mem.eql(u8, name, "script")) attachment = value;
    }
    switch (attachment) {
        .external => |index| {
            const path = tables.externals.paths[index];
            if (std.mem.endsWith(u8, path, ".gd") or std.mem.startsWith(u8, path, "uid://")) {
                return .{ .external = .{ .path = path, .uid = tables.externals.uids[index] } };
            }
        },
        .internal => |id| {
            const index = internalIndex(id, tables.ids, info.flags & 1 != 0) orelse return null;
            const offset = tables.offsets[index];
            if (offset < header.offset or offset >= main_offset) return error.InvalidScene;
            resource = header.*;
            resource.source = resource.source[0..@intCast(main_offset)];
            resource.offset = @intCast(offset);
            if (!std.mem.eql(u8, try resource.text(allocator), "GDScript")) return null;
            var source: ?[]const u8 = null;
            for (0..try boundedCount(&resource)) |_| {
                const name = try resource.getName(allocator, tables.strings);
                const value = try readVariant(&resource, allocator, tables.strings, tables.externals, info.format, info.major == 3);
                if (std.mem.eql(u8, name, "script/source")) source = if (value == .text) value.text else null;
            }
            if (source) |script_source| return .{ .embedded = .{ .id = localId(tables.ids[index]), .source = script_source } };
        },
        else => {},
    }
    return null;
}

fn createResource(allocator: Allocator, source: []const u8, offset: usize) Error!metadata.Metadata {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var header = Reader{ .source = source, .offset = offset };
    const info = try readHeader(&header, arena.allocator());
    if (!std.mem.eql(u8, info.resource.type_name, "PackedScene")) return error.InvalidScene;
    const flags = info.flags;
    const tables = try readTables(&header, arena.allocator(), flags);
    const offsets = tables.offsets;
    const ids = tables.ids;
    const internal_count = offsets.len;
    const scripts = try arena.allocator().alloc(?Script, internal_count);
    const bundles = try arena.allocator().alloc(?Dictionary, internal_count);
    @memset(scripts, null);
    @memset(bundles, null);
    const data = header.source;
    for (offsets, 0..) |resource_offset, resource_index| {
        if (resource_offset > data.len) return error.InvalidScene;
        var resource = Reader{ .source = data, .offset = @intCast(resource_offset), .big = header.big, .real64 = header.real64 };
        const type_name = try resource.text(arena.allocator());
        const properties = try boundedCount(&resource);
        for (0..properties) |_| {
            const name = try resource.getName(arena.allocator(), tables.strings);
            const value = try readVariant(&resource, arena.allocator(), tables.strings, tables.externals, info.format, info.major == 3);
            if (std.mem.eql(u8, type_name, "PackedScene") and std.mem.eql(u8, name, "_bundled") and value == .dictionary) bundles[resource_index] = value.dictionary;
            if (std.mem.eql(u8, type_name, "GDScript") and std.mem.eql(u8, name, "script/source") and value == .text) {
                scripts[resource_index] = .{ .id = ids[resource_index], .source = value.text };
            }
        }
    }
    const resources = Resources{ .externals = tables.externals, .scripts = scripts, .named = flags & 1 != 0, .ids = ids, .bundles = bundles };
    if (bundles.len == 0) return error.InvalidScene;
    const packed_bundle = bundles[bundles.len - 1] orelse return error.InvalidScene;
    const version_limit: i64 = if (info.major == 3) 2 else 3;
    var result = try fromBundledScene(allocator, packed_bundle, info.resource.uid, resources, version_limit);
    errdefer result.deinit();
    const retained = result.arena.allocator();
    var packed_scenes: std.ArrayList(metadata.PackedScene) = .empty;
    for (bundles[0 .. bundles.len - 1], 0..) |bundle, index| {
        var child = try fromBundledScene(allocator, bundle orelse continue, null, resources, version_limit);
        defer child.deinit();
        const nodes = try retained.alloc(metadata.Node, child.nodes.len);
        for (nodes, child.nodes) |*target, node| target.* = try node.copy(retained);
        try packed_scenes.append(retained, .{ .id = try retained.dupe(u8, localId(ids[index])), .root = try child.root.copy(retained), .nodes = nodes });
    }
    result.packed_scenes = packed_scenes.items;
    return result;
}

fn boundedCount(reader: *Reader) Error!usize {
    const count = try reader.int(u32);
    if (count > max_entries) return error.InvalidScene;
    return count;
}

fn readStrings(reader: *Reader, allocator: Allocator) Error![][]const u8 {
    const count = try boundedCount(reader);
    const strings = try allocator.alloc([]const u8, count);
    for (strings) |*string| string.* = try reader.text(allocator);
    return strings;
}

/// Variants nest through arrays and dictionaries, so the decoder keeps an
/// explicit stack of pending containers instead of recursing. The stack grows
/// with the input, which bounds nesting only by the source length and the
/// available memory rather than a fixed depth.
const Pending = struct { target: *Value, remaining: usize };

/// A decoded variant plus the number of child variants still to read for it.
/// Arrays and dictionaries report their slot count; packed arrays decode
/// their elements inline and report zero so the stack never refills them.
const Scalar = struct { value: Value, slots: usize = 0 };

fn readVariant(reader: *Reader, allocator: Allocator, strings: [][]const u8, externals: Externals, format: u32, is3: bool) Error!Value {
    var stack: std.ArrayList(Pending) = .empty;
    defer stack.deinit(allocator);
    var result: Value = .none;
    var target: *Value = &result;
    while (true) {
        const scalar = try readScalar(reader, allocator, strings, externals, format, is3);
        target.* = scalar.value;
        if (scalar.slots != 0) try stack.append(allocator, .{ .target = target, .remaining = scalar.slots });
        while (stack.items.len != 0 and stack.items[stack.items.len - 1].remaining == 0) _ = stack.pop();
        if (stack.items.len == 0) return result;
        const top = &stack.items[stack.items.len - 1];
        top.remaining -= 1;
        target = nextPending(top);
    }
}

/// Selects the next slot of the innermost pending container. Array elements
/// fill forward; dictionary entries alternate key then value.
fn nextPending(top: *Pending) *Value {
    const container = top.target.*;
    const filled = switch (container) {
        .array => |values| values.len - top.remaining - 1,
        .dictionary => |entries| (entries.keys.len * 2) - top.remaining - 1,
        else => unreachable,
    };
    return switch (container) {
        .array => |values| &values[filled],
        .dictionary => |entries| if (filled % 2 == 0) &entries.keys[filled / 2] else &entries.values[filled / 2],
        else => unreachable,
    };
}

fn readScalar(reader: *Reader, allocator: Allocator, strings: [][]const u8, externals: Externals, format: u32, is3: bool) Error!Scalar {
    const kind = try reader.int(u32);
    switch (kind) {
        Variant.nil => return .{ .value = .none },
        Variant.callable, Variant.signal => return .{ .value = .other },
        Variant.boolean => return .{ .value = .{ .integer = if (try reader.int(u32) != 0) 1 else 0 } },
        Variant.integer => return .{ .value = .{ .integer = @as(i32, @bitCast(try reader.int(u32))) } },
        Variant.int64 => return .{ .value = .{ .integer = @bitCast(try reader.int(u64)) } },
        Variant.real => {
            try reader.real();
            return .{ .value = .other };
        },
        Variant.double => {
            _ = try reader.take(8);
            return .{ .value = .other };
        },
        Variant.string => return .{ .value = .{ .text = try reader.text(allocator) } },
        Variant.string_name => return .{ .value = .{ .text = try reader.text(allocator) } },
        Variant.vector2, Variant.vector3, Variant.vector4 => {
            for (0..if (kind == Variant.vector2) 2 else if (kind == Variant.vector3) 3 else 4) |_| try reader.real();
            return .{ .value = .other };
        },
        Variant.rect2, Variant.plane, Variant.quaternion => {
            for (0..4) |_| try reader.real();
            return .{ .value = .other };
        },
        Variant.aabb => {
            for (0..6) |_| try reader.real();
            return .{ .value = .other };
        },
        Variant.basis => {
            for (0..9) |_| try reader.real();
            return .{ .value = .other };
        },
        Variant.transform => {
            for (0..12) |_| try reader.real();
            return .{ .value = .other };
        },
        Variant.transform2d => {
            for (0..6) |_| try reader.real();
            return .{ .value = .other };
        },
        Variant.color => {
            _ = try reader.take(if (is3 and reader.real64) 32 else 16);
            return .{ .value = .other };
        },
        Variant.legacy_image => {
            if (!is3) return error.Unsupported;
            // Godot 3 stores an Image as an encoding tag. RAW follows with
            // width/height/mipmaps/format, and every non-empty encoding ends
            // with a padded byte payload. The format's version bits only
            // affect how the engine interprets the pixels, not the layout, so
            // the payload is skipped for any format.
            switch (try reader.int(u32)) {
                0 => return .{ .value = .other },
                1 => _ = try reader.take(16),
                2, 3 => {},
                else => return error.Unsupported,
            }
            try skipBytePayload(reader);
            return .{ .value = .other };
        },
        Variant.node_path => {
            const names = try reader.int(u16);
            var subnames: u32 = try reader.int(u16);
            const absolute = subnames & 0x8000 != 0;
            subnames &= 0x7fff;
            if (format < 3) subnames += 1;
            var path: std.ArrayList(u8) = .empty;
            if (absolute) try path.append(allocator, '/');
            for (0..names) |index| {
                if (index != 0) try path.append(allocator, '/');
                try path.appendSlice(allocator, try reader.getName(allocator, strings));
            }
            for (0..subnames) |_| {
                try path.append(allocator, ':');
                try path.appendSlice(allocator, try reader.getName(allocator, strings));
            }
            return .{ .value = .{ .text = path.items } };
        },
        Variant.rid => {
            _ = try reader.int(u32);
            return .{ .value = .other };
        },
        Variant.object => {
            const subtype = try reader.int(u32);
            if (subtype == 1) {
                _ = try reader.text(allocator);
                return .{ .value = .{ .text = try reader.text(allocator) } };
            } else if (subtype == 2 or subtype == 3) {
                const id = try reader.int(u32);
                if (subtype == 2) return .{ .value = .{ .internal = id } };
                if (id >= externals.paths.len) return error.InvalidScene;
                return .{ .value = .{ .external = id } };
            } else if (subtype == 4) {
                // A built-in engine object stored inline carries its class name
                // and a property list whose values are ordinary variants.
                _ = try reader.text(allocator);
                const properties = try boundedCount(reader);
                for (0..properties) |_| {
                    _ = try reader.text(allocator);
                    _ = try readVariant(reader, allocator, strings, externals, format, is3);
                }
                return .{ .value = .other };
            } else if (subtype != 0) {
                return error.InvalidScene;
            }
            return .{ .value = .other };
        },
        Variant.dictionary => {
            const count = try containerCount(reader);
            const keys = try allocator.alloc(Value, count);
            const values = try allocator.alloc(Value, count);
            return .{ .value = .{ .dictionary = .{ .keys = keys, .values = values } }, .slots = count * 2 };
        },
        Variant.array => {
            const count = try containerCount(reader);
            const values = try allocator.alloc(Value, count);
            return .{ .value = .{ .array = values }, .slots = count };
        },
        Variant.byte_array => {
            try skipBytePayload(reader);
            return .{ .value = .other };
        },
        Variant.int32_array => {
            const count = try boundedCount(reader);
            const values = try allocator.alloc(Value, count);
            for (values) |*value| value.* = .{ .integer = @as(i32, @bitCast(try reader.int(u32))) };
            return .{ .value = .{ .array = values } };
        },
        Variant.float32_array => {
            const count = try boundedCount(reader);
            const stride: usize = if (is3 and reader.real64) 8 else 4;
            _ = try reader.take(count * stride);
            return .{ .value = .other };
        },
        Variant.string_array => {
            const count = try boundedCount(reader);
            const values = try allocator.alloc(Value, count);
            for (values) |*value| value.* = .{ .text = try reader.text(allocator) };
            return .{ .value = .{ .array = values } };
        },
        Variant.vector2_array, Variant.vector3_array, Variant.color_array => {
            const count = try boundedCount(reader);
            const real: usize = if (reader.real64) 8 else 4;
            const stride: usize = if (kind == Variant.vector2_array) 2 * real else if (kind == Variant.vector3_array) 3 * real else if (is3 and reader.real64) 32 else 16;
            _ = try reader.take(count * stride);
            return .{ .value = .other };
        },
        Variant.packed_int64, Variant.packed_float64 => {
            const count = try boundedCount(reader);
            _ = try reader.take(count * 8);
            return .{ .value = .other };
        },
        Variant.vector2i, Variant.rect2i, Variant.vector3i, Variant.vector4i => {
            const count: usize = if (kind == Variant.vector2i) 2 else if (kind == Variant.vector3i) 3 else 4;
            _ = try reader.take(count * 4);
            return .{ .value = .other };
        },
        Variant.projection => {
            for (0..16) |_| try reader.real();
            return .{ .value = .other };
        },
        Variant.packed_vector4 => {
            const count = try boundedCount(reader);
            const stride: usize = if (reader.real64) 32 else 16;
            _ = try reader.take(count * stride);
            return .{ .value = .other };
        },
        else => {
            return error.Unsupported;
        },
    }
}

fn skipBytePayload(reader: *Reader) Error!void {
    const length = try reader.int(u32);
    _ = try reader.take(length);
    _ = try reader.take((4 - (length & 3)) & 3);
}

fn containerCount(reader: *Reader) Error!usize {
    const count = (try reader.int(u32)) & 0x7fffffff;
    if (count > max_entries) return error.InvalidScene;
    return count;
}

fn get(dictionary: Dictionary, name: []const u8) ?Value {
    for (dictionary.keys, dictionary.values) |key, value| if (key == .text and std.mem.eql(u8, key.text, name)) return value;
    return null;
}

fn integer(dictionary: Dictionary, name: []const u8) ?i64 {
    const value = get(dictionary, name) orelse return null;
    return if (value == .integer) value.integer else null;
}

fn text(dictionary: Dictionary, name: []const u8) ?[]const u8 {
    const value = get(dictionary, name) orelse return null;
    return if (value == .text) value.text else null;
}

fn array(dictionary: Dictionary, name: []const u8) ?[]Value {
    const value = get(dictionary, name) orelse return null;
    return if (value == .array) value.array else null;
}

const Resources = struct { externals: Externals, scripts: []?Script, named: bool, ids: []const []const u8 = &.{}, bundles: []const ?Dictionary = &.{} };

fn localId(id: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, id, "local://")) id[8..] else id;
}

fn internalIndex(id: u32, ids: []const []const u8, named: bool) ?usize {
    if (named) return if (id < ids.len) id else null;
    for (ids, 0..) |name, index| {
        if (id == (std.fmt.parseInt(u32, localId(name), 10) catch continue)) return index;
    }
    return null;
}

fn sceneBase(allocator: Allocator, value: Value, resources: Resources) Error!?[]const u8 {
    if (value != .internal) return resourcePath(value, resources);
    const index = internalIndex(value.internal, resources.ids, resources.named) orelse return error.InvalidScene;
    if (index >= resources.bundles.len or resources.bundles[index] == null) return error.InvalidScene;
    return try allocator.print("#{s}", .{localId(resources.ids[index])});
}

fn resourcePath(value: Value, resources: Resources) ?[]const u8 {
    return switch (value) {
        .text => value.text,
        .external => if (value.external < resources.externals.paths.len) resources.externals.paths[value.external] else null,
        else => null,
    };
}

fn resourceUid(allocator: Allocator, value: Value, resources: Resources) Allocator.Error!?[]const u8 {
    if (value != .external or value.external >= resources.externals.uids.len) return null;
    var id = resources.externals.uids[value.external] orelse return null;
    if (id > std.math.maxInt(i64)) return null;
    var buffer: [13]u8 = undefined;
    var start = buffer.len;
    while (id != 0) {
        start -= 1;
        const digit: u8 = @intCast(id % 34);
        buffer[start] = if (digit < 25) 'a' + digit else '0' + digit - 25;
        id /= 34;
    }
    return try allocator.print("uid://{s}", .{buffer[start..]});
}

fn fromBundledScene(allocator: Allocator, bundle: Dictionary, uid: ?u64, resources: Resources, version_limit: i64) Error!metadata.Metadata {
    const count = integer(bundle, "node_count") orelse return error.InvalidScene;
    const node_values = array(bundle, "nodes") orelse return error.InvalidScene;
    const names = array(bundle, "names") orelse return error.InvalidScene;
    const variants = array(bundle, "variants") orelse return error.InvalidScene;
    const node_paths = array(bundle, "node_paths") orelse &.{};
    if (integer(bundle, "version")) |version| {
        if (version > version_limit) return error.Unsupported;
    }
    if (count <= 0) return error.InvalidScene;
    if (@as(u64, @intCast(count)) > node_values.len / 7) return error.InvalidScene;
    var scene = metadata.Metadata{ .arena = std.heap.ArenaAllocator.init(allocator), .binary_uid = uid };
    errdefer scene.deinit();
    const retained = scene.arena.allocator();
    var cursor: usize = 0;
    var found_root = false;
    const nodes = try retained.alloc(metadata.Node, @intCast(count - 1));
    const paths = try retained.alloc([]const u8, @intCast(count));
    var node_count: usize = 0;
    for (0..@intCast(count)) |node_index| {
        if (cursor + 6 > node_values.len) return error.InvalidScene;
        const parent = try nodeInteger(node_values, cursor);
        const owner = try nodeInteger(node_values, cursor + 1);
        const node_type = try nodeInteger(node_values, cursor + 2);
        const packed_name = try nodeInteger(node_values, cursor + 3);
        const instance_index = try nodeInteger(node_values, cursor + 4);
        const property_count = try nodeInteger(node_values, cursor + 5);
        if (property_count < 0 or property_count > 65536) return error.InvalidScene;
        cursor += 6;
        if (packed_name < std.math.minInt(i32) or packed_name > std.math.maxInt(i32)) return error.InvalidScene;
        const name_index: usize = @intCast(@as(u32, @bitCast(@as(i32, @intCast(packed_name)))) & 0x3ffff);
        if (name_index >= names.len or names[name_index] != .text) return error.InvalidScene;
        const node_name = names[name_index].text;
        var node: metadata.Node = .{ .name = node_name };
        if (node_type >= 0 and node_type != 0x7fffffff) {
            const type_index: usize = @intCast(node_type);
            if (type_index >= names.len or names[type_index] != .text) return error.InvalidScene;
            node.native_type = names[type_index].text;
        }
        if (node_type == 0x7fffffff or instance_index >= 0) {
            node.instance = true;
            if (instance_index >= 0) {
                const instance: usize = @intCast(instance_index & 0xffffff);
                if (instance >= variants.len) return error.InvalidScene;
                if (instance_index & 0x40000000 == 0) {
                    node.base = try sceneBase(retained, variants[instance], resources);
                    node.base_uid = try resourceUid(retained, variants[instance], resources);
                }
            }
        }
        if (parent == 0x7fffffff or parent < 0) {
            if (found_root or node_index != 0) return error.InvalidScene;
            found_root = true;
            if (integer(bundle, "base_scene")) |base| {
                if (base < 0 or base >= variants.len) return error.InvalidScene;
                node.base = try sceneBase(retained, variants[@intCast(base)], resources);
                node.base_uid = try resourceUid(retained, variants[@intCast(base)], resources);
                node.instance = true;
            }
        } else {
            if (node_index == 0) return error.InvalidScene;
            node.parent = try recordPath(parent, paths[0..node_index], node_paths);
            if (node.parent.?.len == 0) node.parent = ".";
        }
        if (owner >= 0 and owner != 0x7fffffff) {
            node.owner = try recordPath(owner, paths[0..node_index], node_paths);
            if (node.owner.?.len == 0) node.owner = ".";
        }
        for (0..@intCast(property_count)) |_| {
            if (cursor + 2 > node_values.len) return error.InvalidScene;
            const property_name = try nameAt(names, .{ .integer = (try nodeInteger(node_values, cursor)) & 0x3fffffff });
            const value_index = try nodeInteger(node_values, cursor + 1);
            cursor += 2;
            if (value_index < 0 or value_index >= variants.len) return error.InvalidScene;
            if (std.mem.eql(u8, property_name, "script")) {
                node.overrides_script = true;
                const value = variants[@intCast(value_index)];
                node.script = resourcePath(value, resources);
                node.script_uid = try resourceUid(retained, value, resources);
                if (value == .internal) {
                    for (resources.scripts, 0..) |script, script_index| if (script) |embedded| {
                        const local_id = if (std.mem.startsWith(u8, embedded.id, "local://")) embedded.id[8..] else embedded.id;
                        const matches = if (resources.named) value.internal == script_index else value.internal == (std.fmt.parseInt(u32, local_id, 10) catch continue);
                        if (!matches) continue;
                        node.embedded_id = local_id;
                        node.embedded_source = embedded.source;
                        break;
                    };
                }
            }
            if (std.mem.eql(u8, property_name, "unique_name_in_owner") and variants[@intCast(value_index)] == .integer) {
                node.unique_in_owner = variants[@intCast(value_index)].integer != 0;
            }
        }
        if (cursor >= node_values.len) return error.InvalidScene;
        const group_count = try nodeInteger(node_values, cursor);
        cursor += 1;
        if (group_count < 0 or group_count > 65536 or @as(usize, @intCast(group_count)) > node_values.len - cursor) return error.InvalidScene;
        cursor += @intCast(group_count);
        if (node_index != 0) {
            const parent_path = if (std.mem.eql(u8, node.parent.?, ".")) "" else node.parent.?;
            paths[node_index] = if (parent_path.len == 0) try retained.dupe(u8, node_name) else try retained.print("{s}/{s}", .{ parent_path, node_name });
            const node_copy = try node.copy(retained);
            nodes[node_count] = node_copy;
            node_count += 1;
        } else {
            paths[node_index] = "";
            scene.root = try node.copy(retained);
        }
    }
    if (!found_root) return error.InvalidScene;
    scene.nodes = nodes[0..node_count];
    return scene;
}

fn recordPath(id: i64, paths: []const []const u8, node_paths: []const Value) Error![]const u8 {
    if (id < 0) return error.InvalidScene;
    const index: usize = @intCast(id & 0xffffff);
    if (id & 0x40000000 != 0) {
        if (index >= node_paths.len or node_paths[index] != .text) return error.InvalidScene;
        const path = node_paths[index].text;
        return if (std.mem.startsWith(u8, path, "./")) path[2..] else if (std.mem.eql(u8, path, ".")) "" else path;
    }
    if (index >= paths.len) return error.InvalidScene;
    return paths[index];
}

fn decompress(allocator: Allocator, source: []const u8) Error![]u8 {
    var header = Reader{ .source = source, .offset = 4 };
    const mode = try header.int(u32);
    if (mode > 4) return error.Unsupported;
    const block_size = try header.int(u32);
    const total = try header.int(u32);
    if (block_size == 0 or block_size > 64 * max_entries or total > 64 * max_entries) return error.InvalidScene;
    const count = total / block_size + 1;
    if (count > max_entries) return error.InvalidScene;
    const sizes = try allocator.alloc(u32, count);
    defer allocator.free(sizes);
    for (sizes) |*size| size.* = try header.int(u32);
    const result = try allocator.alloc(u8, total);
    errdefer allocator.free(result);
    const window = try allocator.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
    defer allocator.free(window);
    var offset: usize = 0;
    for (sizes, 0..) |size, index| {
        const compressed = try header.take(size);
        const length: usize = if (index == sizes.len - 1) total % block_size else block_size;
        const target = result[offset..][0..length];
        var input: std.Io.Reader = .fixed(compressed);
        switch (mode) {
            1, 3 => {
                var decoder: std.compress.flate.Decompress = .init(&input, if (mode == 1) .zlib else .gzip, window);
                decoder.reader.readSliceAll(target) catch return error.InvalidScene;
                if ((decoder.reader.takeByte() catch null) != null or decoder.err != null) return error.InvalidScene;
            },
            2 => {
                var decoder: std.compress.zstd.Decompress = .init(&input, window, .{});
                decoder.reader.readSliceAll(target) catch return error.InvalidScene;
                if ((decoder.reader.takeByte() catch null) != null or decoder.err != null) return error.InvalidScene;
            },
            0 => {
                var padded: [16]u8 = undefined;
                const output = if (target.len < padded.len) &padded else target;
                const written = try fastLz(compressed, output);
                if (written != output.len) return error.InvalidScene;
                if (target.len < padded.len) @memcpy(target, padded[0..target.len]);
            },
            4 => {
                var decoder = brotli.Decompressor.init(allocator, .{ .maxOutputSize = length, .ringBufferSizeLimit = 1 << 24 });
                defer decoder.deinit();
                var remaining = compressed;
                var output = target;
                var written: u64 = 0;
                const status = decoder.decompressStream(&remaining, &output, &written);
                if (status != .success or decoder.br.remainingBytes() != 0 or written != length) return error.InvalidScene;
            },
            else => return error.Unsupported,
        }
        offset += length;
    }
    return result;
}

fn fastLz(source: []const u8, target: []u8) Error!usize {
    if (source.len == 0) return error.InvalidScene;
    const level = (source[0] >> 5) + 1;
    if (level != 1 and level != 2) return error.InvalidScene;
    var reader = Reader{ .source = source, .offset = 1 };
    var control: usize = source[0] & 31;
    var written: usize = 0;
    while (true) {
        var length: usize = (control >> 5);
        if (length != 0) {
            length -= 1;
            if (length == 6) {
                while (true) {
                    const extra = try reader.int(u8);
                    if (length > target.len or extra > target.len - length) return error.InvalidScene;
                    length += extra;
                    if (level == 1 or extra != 255) break;
                }
            }
            const low = try reader.int(u8);
            var distance = ((control & 31) << 8) + low + 1;
            if (level == 2 and low == 255 and control & 31 == 31) {
                const high = try reader.int(u8);
                distance = (@as(usize, high) << 8) + try reader.int(u8) + 8192;
            }
            length += 3;
            if (distance > written or length > target.len - written) return error.InvalidScene;
            for (0..length) |_| {
                target[written] = target[written - distance];
                written += 1;
            }
        } else {
            length = control + 1;
            if (length > target.len - written) return error.InvalidScene;
            @memcpy(target[written..][0..length], try reader.take(length));
            written += length;
        }
        if (reader.offset == source.len) break;
        control = try reader.int(u8);
    }
    return written;
}

fn nodeInteger(values: []Value, index: usize) Error!i64 {
    if (index >= values.len or values[index] != .integer) return error.InvalidScene;
    return values[index].integer;
}

fn nameAt(names: []Value, value: Value) Error![]const u8 {
    if (value != .integer or value.integer < 0 or value.integer >= names.len) return error.InvalidScene;
    const name = names[@intCast(value.integer)];
    return if (name == .text) name.text else error.InvalidScene;
}

test "binary resource decoder rejects malformed and unsupported inputs safely" {
    try std.testing.expectError(error.Unsupported, create(std.testing.allocator, "not a scene"));
    try std.testing.expectError(error.InvalidScene, create(std.testing.allocator, "RSRC"));
}

test "compressed containers decode zlib and gzip blocks" {
    const payload = "RSRC compressed payload for the scene decoder";
    inline for (.{ 1, 3 }) |mode| {
        var compressed = try std.Io.Writer.Allocating.initCapacity(std.testing.allocator, 128);
        defer compressed.deinit();
        const window = try std.testing.allocator.alloc(u8, std.compress.flate.max_window_len);
        defer std.testing.allocator.free(window);
        var flate = try std.compress.flate.Compress.init(&compressed.writer, window, switch (mode) {
            1 => .zlib,
            else => .gzip,
        }, .default);
        try flate.writer.writeAll(payload);
        try flate.finish();
        const block = compressed.written();
        var source: [256]u8 = undefined;
        @memcpy(source[0..4], "RSCC");
        std.mem.writeInt(u32, source[4..8], mode, .little);
        std.mem.writeInt(u32, source[8..12], @intCast(payload.len + 1), .little);
        std.mem.writeInt(u32, source[12..16], @intCast(payload.len), .little);
        std.mem.writeInt(u32, source[16..20], @intCast(block.len), .little);
        @memcpy(source[20..][0..block.len], block);
        const decoded = try decompress(std.testing.allocator, source[0 .. 20 + block.len]);
        defer std.testing.allocator.free(decoded);
        try std.testing.expectEqualStrings(payload, decoded);
    }
    try std.testing.expectError(error.Unsupported, decompress(std.testing.allocator, "RSCC\x05\x00\x00\x00"));
}

test "FastLZ levels decode overlapping matches and reject corrupt distances and truncation" {
    var output: [32]u8 = undefined;
    for ([_]u8{ 0, 32 }) |level| {
        const encoded = [_]u8{ level + 2, 'a', 'b', 'c', 64, 2 };
        const length = try fastLz(&encoded, &output);
        try std.testing.expectEqualStrings("abcabca", output[0..length]);
        try std.testing.expectError(error.InvalidScene, fastLz(encoded[0 .. encoded.len - 1], &output));
    }
    try std.testing.expectError(error.InvalidScene, fastLz(&.{ 0, 'a', 32, 255 }, &output));
    try std.testing.expectError(error.InvalidScene, fastLz(&.{ 64, 'a' }, &output));
    try std.testing.expectError(error.InvalidScene, fastLz(&.{ 2, 'a' }, &output));
    try std.testing.expectError(error.InvalidScene, fastLz(&.{ 0, 'a', 224, 255 }, &output));
}

test "FastLZ containers handle padded short blocks and Brotli validates output bounds and truncation" {
    const allocator = std.testing.allocator;
    var source: [256]u8 = @splat(0);
    @memcpy(source[0..4], "RSCC");
    std.mem.writeInt(u32, source[8..12], 17, .little);
    std.mem.writeInt(u32, source[12..16], 3, .little);
    std.mem.writeInt(u32, source[16..20], 17, .little);
    source[20] = 15;
    @memcpy(source[21..24], "abc");
    const fast = try decompress(allocator, source[0..37]);
    defer allocator.free(fast);
    try std.testing.expectEqualStrings("abc", fast);
    // Brotli (quality 1) encoding of the payload below. The first bytes are a
    // stored metablock, so the fixture stays readable and regenerable with
    // `printf '<payload>' | brotli -q 1`.
    const block = [_]u8{ 15, 22, 128, 82, 83, 82, 67, 32, 99, 111, 109, 112, 114, 101, 115, 115, 101, 100, 32, 112, 97, 121, 108, 111, 97, 100, 32, 102, 111, 114, 32, 116, 104, 101, 32, 115, 99, 101, 110, 101, 32, 100, 101, 99, 111, 100, 101, 114, 3 };
    const payload = "RSRC compressed payload for the scene decoder";
    std.mem.writeInt(u32, source[4..8], 4, .little);
    std.mem.writeInt(u32, source[8..12], 64, .little);
    std.mem.writeInt(u32, source[12..16], payload.len, .little);
    std.mem.writeInt(u32, source[16..20], block.len, .little);
    @memcpy(source[20..][0..block.len], &block);
    const decoded = try decompress(allocator, source[0 .. 20 + block.len]);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings(payload, decoded);
    std.mem.writeInt(u32, source[12..16], payload.len - 1, .little);
    try std.testing.expectError(error.InvalidScene, decompress(allocator, source[0 .. 20 + block.len]));
    std.mem.writeInt(u32, source[12..16], payload.len + 1, .little);
    try std.testing.expectError(error.InvalidScene, decompress(allocator, source[0 .. 20 + block.len]));
    std.mem.writeInt(u32, source[12..16], payload.len, .little);
    std.mem.writeInt(u32, source[16..20], block.len - 1, .little);
    try std.testing.expectError(error.InvalidScene, decompress(allocator, source[0 .. 19 + block.len]));
}

test "FastLZ extended lengths far distances and exact block boundaries" {
    const allocator = std.testing.allocator;
    var extended: [275]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 275), try fastLz(&.{ 32, 'a', 224, 255, 10, 0 }, &extended));
    for (extended) |byte| try std.testing.expectEqual(@as(u8, 'a'), byte);
    var encoded: [256 * 33 + 4]u8 = undefined;
    for (0..256) |index| {
        encoded[index * 33] = if (index == 0) 63 else 31;
        @memset(encoded[index * 33 + 1 ..][0..32], 'a');
    }
    @memcpy(encoded[256 * 33 ..], &[_]u8{ 63, 255, 0, 0 });
    var output: [8195]u8 = undefined;
    try std.testing.expectEqual(output.len, try fastLz(&encoded, &output));
    for (output) |byte| try std.testing.expectEqual(@as(u8, 'a'), byte);
    try std.testing.expectError(error.InvalidScene, fastLz(encoded[0 .. encoded.len - 1], &output));
    var container: [58]u8 = @splat(0);
    @memcpy(container[0..4], "RSCC");
    std.mem.writeInt(u32, container[8..12], 16, .little);
    std.mem.writeInt(u32, container[12..16], 16, .little);
    std.mem.writeInt(u32, container[16..20], 17, .little);
    std.mem.writeInt(u32, container[20..24], 17, .little);
    container[24] = 15;
    @memset(container[25..41], 'a');
    container[41] = 15;
    const decoded = try decompress(allocator, &container);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("aaaaaaaaaaaaaaaa", decoded);
}

test "Brotli compressed metablocks reject trailing bytes and truncated input" {
    const allocator = std.testing.allocator;
    var payload: [517]u8 = undefined;
    @memcpy(payload[0..5], "RSRC ");
    for (0..32) |index| @memcpy(payload[5 + index * 16 ..][0..16], "scene semantics ");
    const block = [_]u8{ 27, 4, 2, 248, 69, 39, 71, 122, 242, 192, 30, 80, 107, 135, 160, 228, 5, 133, 49, 128, 86, 153, 12, 184, 117, 130, 181, 117, 63, 109 };
    var source: [20 + block.len + 1]u8 = @splat(0);
    @memcpy(source[0..4], "RSCC");
    std.mem.writeInt(u32, source[4..8], 4, .little);
    std.mem.writeInt(u32, source[8..12], 1024, .little);
    std.mem.writeInt(u32, source[12..16], payload.len, .little);
    std.mem.writeInt(u32, source[16..20], block.len, .little);
    @memcpy(source[20..][0..block.len], &block);
    const decoded = try decompress(allocator, source[0 .. 20 + block.len]);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings(&payload, decoded);
    std.mem.writeInt(u32, source[16..20], block.len + 1, .little);
    try std.testing.expectError(error.InvalidScene, decompress(allocator, &source));
    for (0..block.len) |length| {
        std.mem.writeInt(u32, source[16..20], @intCast(length), .little);
        try std.testing.expectError(error.InvalidScene, decompress(allocator, source[0 .. 20 + length]));
    }
}

test "binary numeric variants preserve alignment for both real precisions" {
    for ([_]bool{ false, true }) |real64| {
        for ([_]u32{ Variant.vector2_array, Variant.vector3_array, Variant.color_array, Variant.vector4i }) |kind| {
            var bytes: [80]u8 = @splat(0);
            std.mem.writeInt(u32, bytes[0..4], kind, .little);
            const is_array = kind != Variant.vector4i;
            if (is_array) std.mem.writeInt(u32, bytes[4..8], 1, .little);
            const real: usize = if (real64) 8 else 4;
            const stride: usize = if (kind == Variant.vector2_array) 2 * real else if (kind == Variant.vector3_array) 3 * real else 16;
            const end: usize = (if (is_array) @as(usize, 8) else 4) + stride;
            std.mem.writeInt(u32, bytes[end..][0..4], Variant.integer, .little);
            std.mem.writeInt(u32, bytes[end + 4 ..][0..4], 42, .little);
            var reader = Reader{ .source = &bytes, .real64 = real64 };
            const externals = Externals{ .paths = &.{}, .uids = &.{} };
            _ = try readVariant(&reader, std.testing.allocator, &.{}, externals, 6, false);
            const following = try readVariant(&reader, std.testing.allocator, &.{}, externals, 6, false);
            try std.testing.expectEqual(@as(i64, 42), following.integer);
        }
    }
}

test "Godot 3 packed real and color arrays follow the file real precision" {
    for ([_]bool{ false, true }) |real64| {
        for ([_]u32{ Variant.float32_array, Variant.color_array, Variant.color }) |kind| {
            var bytes: [96]u8 = @splat(0);
            std.mem.writeInt(u32, bytes[0..4], kind, .little);
            const is_array = kind != Variant.color;
            if (is_array) std.mem.writeInt(u32, bytes[4..8], 1, .little);
            const stride: usize = if (real64) (if (kind == Variant.float32_array) 8 else 32) else (if (kind == Variant.float32_array) 4 else 16);
            const end: usize = (if (is_array) @as(usize, 8) else 4) + stride;
            std.mem.writeInt(u32, bytes[end..][0..4], Variant.integer, .little);
            std.mem.writeInt(u32, bytes[end + 4 ..][0..4], 42, .little);
            var reader = Reader{ .source = &bytes, .real64 = real64 };
            const externals = Externals{ .paths = &.{}, .uids = &.{} };
            _ = try readVariant(&reader, std.testing.allocator, &.{}, externals, 3, true);
            const following = try readVariant(&reader, std.testing.allocator, &.{}, externals, 3, true);
            try std.testing.expectEqual(@as(i64, 42), following.integer);
        }
    }
}

test "Godot 3 legacy image variants are skipped through their declared payload" {
    var bytes: [160]u8 = @splat(0);
    var end: usize = 0;
    const raw = [_]struct { encoding: u32, extra: []const u32, length: u32 }{
        .{ .encoding = 0, .extra = &.{}, .length = 0 },
        // RAW: width, height, mipmaps, then a format with a version tag in its
        // high byte. The version only selects pixel interpretation, so the
        // payload is skipped for every format.
        .{ .encoding = 1, .extra = &.{ 2, 2, 0, 0x0100_0005 }, .length = 5 },
        .{ .encoding = 1, .extra = &.{ 2, 2, 0, 0xff00_0002 }, .length = 3 },
        .{ .encoding = 2, .extra = &.{}, .length = 7 },
        .{ .encoding = 3, .extra = &.{}, .length = 9 },
    };
    for (raw) |image| {
        std.mem.writeInt(u32, bytes[end..][0..4], Variant.legacy_image, .little);
        std.mem.writeInt(u32, bytes[end + 4 ..][0..4], image.encoding, .little);
        if (image.encoding == 0) {
            end += 8;
            continue;
        }
        for (image.extra, 0..) |value, index| std.mem.writeInt(u32, bytes[end + 8 + index * 4 ..][0..4], value, .little);
        const length_at = end + 8 + image.extra.len * 4;
        std.mem.writeInt(u32, bytes[length_at..][0..4], image.length, .little);
        end = length_at + 4 + image.length + ((4 - (image.length & 3)) & 3);
    }
    std.mem.writeInt(u32, bytes[end..][0..4], Variant.integer, .little);
    std.mem.writeInt(u32, bytes[end + 4 ..][0..4], 42, .little);
    var reader = Reader{ .source = bytes[0 .. end + 8] };
    const externals = Externals{ .paths = &.{}, .uids = &.{} };
    for (raw) |_| {
        const image = try readVariant(&reader, std.testing.allocator, &.{}, externals, 3, true);
        try std.testing.expectEqual(Value.other, image);
    }
    try std.testing.expectEqual(@as(i64, 42), (try readVariant(&reader, std.testing.allocator, &.{}, externals, 3, true)).integer);
    var modern = Reader{ .source = bytes[0..8] };
    try std.testing.expectError(error.Unsupported, readVariant(&modern, std.testing.allocator, &.{}, externals, 6, false));

    var unknown = Reader{ .source = &(.{ 21, 0, 0, 0, 9, 0, 0, 0 }) };
    try std.testing.expectError(error.Unsupported, readVariant(&unknown, std.testing.allocator, &.{}, externals, 3, true));

    var truncated = Reader{ .source = &(.{ 21, 0, 0, 0, 2, 0, 0, 0, 8, 0, 0, 0, 1, 2, 3 }) };
    try std.testing.expectError(error.InvalidScene, readVariant(&truncated, std.testing.allocator, &.{}, externals, 3, true));

    // A RAW payload whose declared length exceeds the remaining bytes is
    // rejected as a truncated scene rather than read past the buffer.
    var oversized = Reader{ .source = &(.{ 21, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }) };
    try std.testing.expectError(error.InvalidScene, readVariant(&oversized, std.testing.allocator, &.{}, externals, 3, true));
}

test "binary variants decode nesting far past the former fixed depth" {
    // Each level is an array header holding one element, so the depth equals
    // the level count and the innermost value is a single integer.
    const levels = 2048;
    const bytes = try std.testing.allocator.alloc(u8, levels * 8 + 8);
    defer std.testing.allocator.free(bytes);
    for (0..levels) |level| {
        std.mem.writeInt(u32, bytes[level * 8 ..][0..4], Variant.array, .little);
        std.mem.writeInt(u32, bytes[level * 8 + 4 ..][0..4], 1, .little);
    }
    std.mem.writeInt(u32, bytes[levels * 8 ..][0..4], Variant.integer, .little);
    std.mem.writeInt(u32, bytes[levels * 8 + 4 ..][0..4], 7, .little);
    var reader = Reader{ .source = bytes };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var value = try readVariant(&reader, arena.allocator(), &.{}, .{ .paths = &.{}, .uids = &.{} }, 6, false);
    var depth: usize = 0;
    while (value == .array) : (depth += 1) value = value.array[0];
    try std.testing.expectEqual(levels, depth);
    try std.testing.expectEqual(@as(i64, 7), value.integer);
}

test "binary variants fill nested dictionaries in stream order" {
    // {"a": [1, 2], "b": 5} with every header and scalar in little-endian form.
    const bytes = [_]u8{
        Variant.dictionary, 0, 0,               0,
        2,                  0, 0,               0,
        Variant.string,     0, 0,               0,
        2,                  0, 0,               0,
        'a',                0, Variant.array,   0,
        0,                  0, 2,               0,
        0,                  0, Variant.integer, 0,
        0,                  0, 1,               0,
        0,                  0, Variant.integer, 0,
        0,                  0, 2,               0,
        0,                  0, Variant.string,  0,
        0,                  0, 2,               0,
        0,                  0, 'b',             0,
        Variant.integer,    0, 0,               0,
        5,                  0, 0,               0,
    };
    var reader = Reader{ .source = &bytes };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try readVariant(&reader, arena.allocator(), &.{}, .{ .paths = &.{}, .uids = &.{} }, 6, false);
    try std.testing.expectEqual(@as(usize, 2), value.dictionary.keys.len);
    try std.testing.expectEqualStrings("a", value.dictionary.keys[0].text);
    try std.testing.expectEqual(@as(i64, 1), value.dictionary.values[0].array[0].integer);
    try std.testing.expectEqual(@as(i64, 2), value.dictionary.values[0].array[1].integer);
    try std.testing.expectEqualStrings("b", value.dictionary.keys[1].text);
    try std.testing.expectEqual(@as(i64, 5), value.dictionary.values[1].integer);
    try std.testing.expectEqual(@as(usize, bytes.len), reader.offset);
}

test "binary variants skip inline engine objects with their properties" {
    const bytes = [_]u8{
        Variant.object, 0,   0,               0,
        4,              0,   0,               0,
        9,              0,   0,               0,
        'N',            'o', 'd',             'e',
        'P',            'a', 't',             'h',
        0,              1,   0,               0,
        0,              5,   0,               0,
        0,              'p', 'a',             't',
        'h',            0,   Variant.string,  0,
        0,              0,   4,               0,
        0,              0,   '.',             '.',
        '/',            0,   Variant.integer, 0,
        0,              0,   42,              0,
        0,              0,
    };
    var reader = Reader{ .source = &bytes };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const externals = Externals{ .paths = &.{}, .uids = &.{} };
    try std.testing.expectEqual(Value.other, try readVariant(&reader, arena.allocator(), &.{}, externals, 6, false));
    try std.testing.expectEqual(@as(i64, 42), (try readVariant(&reader, arena.allocator(), &.{}, externals, 6, false)).integer);
}

test "binary scene propagates external UIDs and rejects invalid root parents" {
    var names = [_]Value{ .{ .text = "Root" }, .{ .text = "Child" }, .{ .text = "script" }, .{ .text = "Label" } };
    var variants = [_]Value{ .{ .external = 0 }, .{ .external = 1 } };
    const integers = [_]i64{
        -1, -1, 0x7fffffff, 0, -1, 0, 0,
        0,  0,  3,          1, -1, 1, 2,
        1,  0,
    };
    var nodes: [integers.len]Value = undefined;
    for (&nodes, integers) |*node, value| node.* = .{ .integer = value };
    var keys = [_]Value{ .{ .text = "node_count" }, .{ .text = "nodes" }, .{ .text = "names" }, .{ .text = "variants" }, .{ .text = "base_scene" } };
    var values = [_]Value{ .{ .integer = 2 }, .{ .array = &nodes }, .{ .array = &names }, .{ .array = &variants }, .{ .integer = 0 } };
    var paths = [_][]const u8{ "res://old_base.tscn", "res://old_script.gd" };
    var uids = [_]?u64{ 34, 25 };
    const resources = Resources{ .externals = .{ .paths = &paths, .uids = &uids }, .scripts = &.{}, .named = true };
    const bundle = Dictionary{ .keys = &keys, .values = &values };
    var scene = try fromBundledScene(std.testing.allocator, bundle, 7, resources, 3);
    defer scene.deinit();
    try std.testing.expectEqualStrings("uid://ba", scene.root.base_uid.?);
    try std.testing.expectEqualStrings("uid://0", scene.nodes[0].script_uid.?);
    try std.testing.expectEqualStrings("res://old_script.gd", scene.nodes[0].script.?);
    nodes[0] = .{ .integer = 0 };
    try std.testing.expectError(error.InvalidScene, fromBundledScene(std.testing.allocator, bundle, 7, resources, 3));
}

test "bundled scene node count is bounded by records rather than an arbitrary cap" {
    const child_count = 8192;
    const node_count = child_count + 1;
    const names = [_]Value{ .{ .text = "Root" }, .{ .text = "Child" } };
    const node_values = try std.testing.allocator.alloc(Value, node_count * 7);
    defer std.testing.allocator.free(node_values);
    for (0..node_count) |index| {
        const offset = index * 7;
        node_values[offset] = .{ .integer = if (index == 0) -1 else 0 };
        node_values[offset + 1] = .{ .integer = -1 };
        node_values[offset + 2] = .{ .integer = 0x7fffffff };
        node_values[offset + 3] = .{ .integer = if (index == 0) 0 else 1 };
        node_values[offset + 4] = .{ .integer = -1 };
        node_values[offset + 5] = .{ .integer = 0 };
        node_values[offset + 6] = .{ .integer = 0 };
    }
    const keys = [_]Value{ .{ .text = "node_count" }, .{ .text = "nodes" }, .{ .text = "names" }, .{ .text = "variants" } };
    const values = [_]Value{ .{ .integer = node_count }, .{ .array = node_values }, .{ .array = @constCast(&names) }, .{ .array = &.{} } };
    const bundle = Dictionary{ .keys = @constCast(&keys), .values = @constCast(&values) };
    var scene = try fromBundledScene(std.testing.allocator, bundle, null, .{ .externals = .{ .paths = &.{}, .uids = &.{} }, .scripts = &.{}, .named = true }, 3);
    defer scene.deinit();
    try std.testing.expectEqual(child_count, scene.nodes.len);
}

test "bundled scene rejects versions newer than the matching engine" {
    const names = [_]Value{.{ .text = "Root" }};
    const node_values = [_]Value{ .{ .integer = -1 }, .{ .integer = -1 }, .{ .integer = 0x7fffffff }, .{ .integer = 0 }, .{ .integer = -1 }, .{ .integer = 0 }, .{ .integer = 0 } };
    const keys = [_]Value{ .{ .text = "node_count" }, .{ .text = "nodes" }, .{ .text = "names" }, .{ .text = "variants" }, .{ .text = "version" } };
    const values = [_]Value{ .{ .integer = 1 }, .{ .array = @constCast(&node_values) }, .{ .array = @constCast(&names) }, .{ .array = &.{} }, .{ .integer = 4 } };
    const bundle = Dictionary{ .keys = @constCast(&keys), .values = @constCast(&values) };
    try std.testing.expectError(error.Unsupported, fromBundledScene(std.testing.allocator, bundle, null, .{ .externals = .{ .paths = &.{}, .uids = &.{} }, .scripts = &.{}, .named = true }, 3));
}

test "binary strings skip a UTF-8 BOM and stop at the first NUL" {
    var reader = Reader{ .source = &.{ 0xef, 0xbb, 0xbf, 'a', 0, 'b', 0 } };
    const value = try reader.textLength(std.testing.allocator, 7);
    defer std.testing.allocator.free(value);
    try std.testing.expectEqualStrings("a", value);
    try std.testing.expectEqual(@as(usize, 7), reader.offset);
}

test "bundled scene fixtures expose internal scripts and instances" {
    for ([_][]const u8{ "godot3_bundled.scn", "godot4_bundled.scn" }) |name| {
        const io = std.Io.Threaded.global_single_threaded.io();
        const cwd = std.Io.Dir.cwd();
        const fixture_path = try std.fs.path.join(std.testing.allocator, &.{ "../test_fixtures", "scene_semantics", name });
        defer std.testing.allocator.free(fixture_path);
        const source = cwd.readFileAlloc(io, fixture_path, std.testing.allocator, .limited(1 << 20)) catch return error.SkipZigTest;
        defer std.testing.allocator.free(source);
        var scene = try create(std.testing.allocator, source);
        defer scene.deinit();
        try std.testing.expect(scene.packed_scenes.len > 0);
        var embedded: usize = 0;
        for (scene.nodes) |node| {
            if (node.embedded_source != null) embedded += 1;
        }
        try std.testing.expect(embedded > 0);
    }
}
