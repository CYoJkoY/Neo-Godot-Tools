const std = @import("std");
const data = @import("engine_data");
const Allocator = std.mem.Allocator;

pub const Parameter = struct { name: []const u8, type: []const u8 = "Variant", defaultValue: ?[]const u8 = null };
pub const Member = struct {
    name: []const u8,
    kind: []const u8,
    type: ?[]const u8 = null,
    returnType: ?[]const u8 = null,
    parameters: []const Parameter = &.{},
    documentation: []const u8 = "",
};
pub const Class = struct { name: []const u8, inherits: []const u8, documentation: []const u8, members: []const Member, constructors: ?[]const Member = null };
pub const Api = struct { version: []const u8, classes: []const Class };

pub fn load(allocator: Allocator, godot3: bool) Allocator.Error!std.json.Parsed(Api) {
    return std.json.parseFromSlice(Api, allocator, if (godot3) data.godot3 else data.godot4, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => unreachable,
    };
}

pub fn findClass(api: Api, name: []const u8) ?Class {
    for (api.classes) |class| if (std.mem.eql(u8, class.name, name)) return class;
    return null;
}

/// Walks `name` and its base classes, yielding each class once. The walk is
/// bounded by the catalog size rather than a fixed step count, so a deep but
/// real inheritance chain is never truncated, while a cyclic one still
/// terminates after every class has been visited.
pub const Ancestors = struct {
    api: Api,
    current: []const u8,
    visited: usize = 0,

    pub fn next(self: *Ancestors) ?Class {
        if (self.current.len == 0 or self.visited >= self.api.classes.len) return null;
        const class = findClass(self.api, self.current) orelse return null;
        self.visited += 1;
        self.current = class.inherits;
        return class;
    }
};

pub fn ancestors(api: Api, name: []const u8) Ancestors {
    return .{ .api = api, .current = name };
}

/// True when `name` is `ancestor` itself or derives from it in the catalog.
pub fn isSubclass(api: Api, name: []const u8, ancestor: []const u8) bool {
    var walk = ancestors(api, name);
    while (walk.next()) |class| {
        if (std.mem.eql(u8, class.name, ancestor)) return true;
    }
    return false;
}

pub fn builtinType(api: Api, name: []const u8) ?Class {
    inline for (.{ "bool", "int", "float", "String", "Vector2", "Vector2i", "Rect2", "Rect2i", "Vector3", "Vector3i", "Vector4", "Vector4i", "Transform2D", "Plane", "Quat", "Quaternion", "AABB", "Basis", "Transform", "Transform3D", "Projection", "Color", "NodePath", "StringName", "RID", "Callable", "Signal", "Dictionary", "Array", "PoolByteArray", "PoolIntArray", "PoolRealArray", "PoolStringArray", "PoolVector2Array", "PoolVector3Array", "PoolColorArray", "PackedByteArray", "PackedInt32Array", "PackedInt64Array", "PackedFloat32Array", "PackedFloat64Array", "PackedStringArray", "PackedVector2Array", "PackedVector3Array", "PackedColorArray", "PackedVector4Array" }) |builtin_name| {
        if (std.mem.eql(u8, name, builtin_name)) return findClass(api, name);
    }
    return null;
}

pub fn packedArrayElement(api: Api, name: []const u8) ?[]const u8 {
    const godot3 = std.mem.startsWith(u8, api.version, "3.");
    const prefix = if (godot3) "Pool" else "Packed";
    if (!std.mem.startsWith(u8, name, prefix) or !std.mem.endsWith(u8, name, "Array") or name.len <= prefix.len + "Array".len) return null;
    const element = name[prefix.len .. name.len - "Array".len];
    if (std.mem.eql(u8, element, "Byte")) return "int";
    if (godot3) {
        if (std.mem.eql(u8, element, "Int")) return "int";
        if (std.mem.eql(u8, element, "Real")) return "float";
    } else {
        if (std.mem.eql(u8, element, "Int32") or std.mem.eql(u8, element, "Int64")) return "int";
        if (std.mem.eql(u8, element, "Float32") or std.mem.eql(u8, element, "Float64")) return "float";
        if (std.mem.eql(u8, element, "Vector4")) return "Vector4";
    }
    inline for (.{ "String", "Vector2", "Vector3", "Color" }) |element_name| {
        if (std.mem.eql(u8, element, element_name)) return element_name;
    }
    return null;
}

pub fn subscriptElement(api: Api, name: []const u8) ?[]const u8 {
    const godot3 = std.mem.startsWith(u8, api.version, "3.");
    inline for (.{
        .{ "String", "String" },
        .{ "Vector2", "float" },
        .{ "Vector3", "float" },
        .{ "Quat", "float" },
        .{ "Rect2", "Vector2" },
        .{ "Transform2D", "Vector2" },
        .{ "AABB", "Vector3" },
        .{ "Basis", "Vector3" },
    }) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    if (!godot3) {
        inline for (.{
            .{ "Vector2i", "int" },  .{ "Vector3i", "int" },    .{ "Vector4i", "int" },
            .{ "Vector4", "float" }, .{ "Rect2i", "Vector2i" },
        }) |entry| {
            if (std.mem.eql(u8, name, entry[0])) return entry[1];
        }
    }
    return null;
}

pub fn findMember(api: Api, owner: []const u8, name: []const u8) ?Member {
    var walk = ancestors(api, owner);
    while (walk.next()) |class| {
        for (class.members) |member| if (std.mem.eql(u8, member.name, name)) return member;
    }
    return null;
}

pub fn global(api: Api, name: []const u8) ?Member {
    return findMember(api, "@GDScript", name) orelse findMember(api, "@GlobalScope", name);
}

const Conversion = struct { to: []const u8, from: []const []const u8 };

const strict_conversions = [_]Conversion{
    .{ .to = "bool", .from = &.{ "int", "float" } },
    .{ .to = "int", .from = &.{ "bool", "float" } },
    .{ .to = "float", .from = &.{ "bool", "int" } },
    .{ .to = "String", .from = &.{ "NodePath", "StringName" } },
    .{ .to = "Vector2", .from = &.{"Vector2i"} },
    .{ .to = "Vector2i", .from = &.{"Vector2"} },
    .{ .to = "Rect2", .from = &.{"Rect2i"} },
    .{ .to = "Rect2i", .from = &.{"Rect2"} },
    .{ .to = "Transform2D", .from = &.{"Transform3D"} },
    .{ .to = "Vector3", .from = &.{"Vector3i"} },
    .{ .to = "Vector3i", .from = &.{"Vector3"} },
    .{ .to = "Vector4", .from = &.{"Vector4i"} },
    .{ .to = "Vector4i", .from = &.{"Vector4"} },
    .{ .to = "Quaternion", .from = &.{"Basis"} },
    .{ .to = "Basis", .from = &.{"Quaternion"} },
    .{ .to = "Transform3D", .from = &.{ "Transform2D", "Quaternion", "Basis", "Projection" } },
    .{ .to = "Projection", .from = &.{"Transform3D"} },
    .{ .to = "Color", .from = &.{ "String", "int" } },
    .{ .to = "RID", .from = &.{"Object"} },
    .{ .to = "StringName", .from = &.{"String"} },
    .{ .to = "NodePath", .from = &.{"String"} },
    .{ .to = "Array", .from = &.{ "PackedByteArray", "PackedInt32Array", "PackedInt64Array", "PackedFloat32Array", "PackedFloat64Array", "PackedStringArray", "PackedColorArray", "PackedVector2Array", "PackedVector3Array", "PackedVector4Array" } },
    .{ .to = "PackedByteArray", .from = &.{"Array"} },
    .{ .to = "PackedInt32Array", .from = &.{"Array"} },
    .{ .to = "PackedInt64Array", .from = &.{"Array"} },
    .{ .to = "PackedFloat32Array", .from = &.{"Array"} },
    .{ .to = "PackedFloat64Array", .from = &.{"Array"} },
    .{ .to = "PackedStringArray", .from = &.{"Array"} },
    .{ .to = "PackedColorArray", .from = &.{"Array"} },
    .{ .to = "PackedVector2Array", .from = &.{"Array"} },
    .{ .to = "PackedVector3Array", .from = &.{"Array"} },
    .{ .to = "PackedVector4Array", .from = &.{"Array"} },
};

const loose_conversions = [_]Conversion{
    .{ .to = "bool", .from = &.{ "int", "float", "String" } },
    .{ .to = "int", .from = &.{ "bool", "float", "String" } },
    .{ .to = "float", .from = &.{ "bool", "int", "String" } },
    .{ .to = "Transform2D", .from = &.{"Transform"} },
    .{ .to = "Quat", .from = &.{"Basis"} },
    .{ .to = "Basis", .from = &.{ "Quat", "Vector3" } },
    .{ .to = "Transform", .from = &.{ "Transform2D", "Quat", "Basis" } },
    .{ .to = "Color", .from = &.{ "String", "int" } },
    .{ .to = "RID", .from = &.{"Object"} },
    .{ .to = "NodePath", .from = &.{"String"} },
    .{ .to = "Array", .from = &.{ "PoolByteArray", "PoolIntArray", "PoolStringArray", "PoolRealArray", "PoolColorArray", "PoolVector2Array", "PoolVector3Array" } },
    .{ .to = "PoolByteArray", .from = &.{"Array"} },
    .{ .to = "PoolIntArray", .from = &.{"Array"} },
    .{ .to = "PoolStringArray", .from = &.{"Array"} },
    .{ .to = "PoolRealArray", .from = &.{"Array"} },
    .{ .to = "PoolColorArray", .from = &.{"Array"} },
    .{ .to = "PoolVector2Array", .from = &.{"Array"} },
    .{ .to = "PoolVector3Array", .from = &.{"Array"} },
};

fn conversionList(comptime table: []const Conversion, from: []const u8, to: []const u8) bool {
    var result = false;
    inline for (table) |entry| {
        if (std.mem.eql(u8, entry.to, to)) {
            inline for (entry.from) |candidate| {
                if (std.mem.eql(u8, candidate, from)) result = true;
            }
        }
    }
    return result;
}

/// Mirrors `Variant::can_convert_strict` for Godot 4 and `Variant::can_convert`
/// (the implicit-conversion table used by the 3.x GDScript parser) for Godot 3.
/// Unknown names are treated as compatible so callers only reject provable mismatches.
pub fn convertible(api: Api, from: []const u8, to: []const u8) bool {
    if (std.mem.eql(u8, from, to)) return true;
    if (std.mem.eql(u8, to, "Variant")) return true;
    // Generic `Array[T]`/`Dictionary[K, V]` types convert like their untyped
    // counterparts; element types are checked when a value is read back.
    if (genericBase(from)) |source| return genericBase(to) != null or conversionBase(api, source, to);
    if (genericBase(to)) |target| return conversionBase(api, from, target);
    return conversionBase(api, from, to);
}

fn genericBase(name: []const u8) ?[]const u8 {
    const open = std.mem.indexOfScalar(u8, name, '[') orelse return null;
    if (!std.mem.endsWith(u8, name, "]")) return null;
    const base = name[0..open];
    if (!std.mem.eql(u8, base, "Array") and !std.mem.eql(u8, base, "Dictionary")) return null;
    return base;
}

fn conversionBase(api: Api, from: []const u8, to: []const u8) bool {
    const from_builtin = builtinType(api, from) != null;
    const to_builtin = builtinType(api, to) != null;
    if (std.mem.eql(u8, from, "Nil")) return !to_builtin;
    if (from_builtin and to_builtin) {
        if (std.mem.startsWith(u8, api.version, "3.")) {
            if (std.mem.eql(u8, to, "String")) return !std.mem.eql(u8, from, "Object");
            return conversionList(&loose_conversions, from, to);
        }
        return conversionList(&strict_conversions, from, to);
    }
    if (from_builtin or to_builtin) {
        const source = if (from_builtin) from else "Object";
        const target = if (to_builtin) to else "Object";
        if (std.mem.startsWith(u8, api.version, "3.")) {
            if (std.mem.eql(u8, target, "String")) return !std.mem.eql(u8, source, "Object");
            return conversionList(&loose_conversions, source, target);
        }
        return conversionList(&strict_conversions, source, target);
    }
    var walk = ancestors(api, from);
    while (walk.next()) |class| {
        if (std.mem.eql(u8, class.name, to)) return true;
        if (class.inherits.len == 0) return false;
    }
    return true;
}

test "bundled native catalogs distinguish Godot generations and inheritance" {
    const godot3 = try load(std.testing.allocator, true);
    defer godot3.deinit();
    const godot4 = try load(std.testing.allocator, false);
    defer godot4.deinit();
    try std.testing.expect(findClass(godot3.value, "Spatial") != null);
    try std.testing.expect(findClass(godot3.value, "Node3D") == null);
    try std.testing.expect(findClass(godot4.value, "Node3D") != null);
    try std.testing.expect(findClass(godot4.value, "Spatial") == null);
    try std.testing.expect(global(godot3.value, "yield") != null);
    try std.testing.expect(global(godot4.value, "yield") == null);
    try std.testing.expect(findMember(godot4.value, "Node3D", "queue_free") != null);
    inline for (.{ "Vector2", "String", "Dictionary" }) |name| {
        try std.testing.expect(builtinType(godot3.value, name) != null);
        try std.testing.expect(builtinType(godot4.value, name) != null);
    }
    try std.testing.expect(builtinType(godot3.value, "Quat") != null);
    try std.testing.expect(builtinType(godot4.value, "Quat") == null);
    try std.testing.expect(builtinType(godot4.value, "Quaternion") != null);
    try std.testing.expect(builtinType(godot3.value, "Quaternion") == null);
    inline for (.{ "Node", "Object", "@GlobalScope", "Variant" }) |name| {
        try std.testing.expect(builtinType(godot3.value, name) == null);
        try std.testing.expect(builtinType(godot4.value, name) == null);
    }
}

test "implicit conversions follow each generation's Variant table" {
    const godot3 = try load(std.testing.allocator, true);
    defer godot3.deinit();
    const godot4 = try load(std.testing.allocator, false);
    defer godot4.deinit();
    try std.testing.expect(convertible(godot3.value, "int", "float"));
    try std.testing.expect(convertible(godot4.value, "int", "float"));
    try std.testing.expect(convertible(godot3.value, "String", "float"));
    try std.testing.expect(!convertible(godot4.value, "String", "float"));
    try std.testing.expect(convertible(godot3.value, "Vector2", "String"));
    try std.testing.expect(!convertible(godot4.value, "Vector2", "String"));
    try std.testing.expect(convertible(godot4.value, "int", "Color"));
    try std.testing.expect(convertible(godot4.value, "Quaternion", "Basis"));
    try std.testing.expect(!convertible(godot4.value, "Vector3", "Basis"));
    try std.testing.expect(!convertible(godot4.value, "Vector3", "Quaternion"));
    try std.testing.expect(convertible(godot4.value, "Node", "Object"));
    try std.testing.expect(convertible(godot4.value, "Node3D", "Node"));
    try std.testing.expect(!convertible(godot4.value, "Node", "Node3D"));
    try std.testing.expect(!convertible(godot4.value, "int", "Node"));
    try std.testing.expect(convertible(godot3.value, "Spatial", "Node"));
    try std.testing.expect(!convertible(godot3.value, "Node2D", "Spatial"));
    try std.testing.expect(convertible(godot3.value, "Object", "RID"));
    try std.testing.expect(!convertible(godot4.value, "Object", "int"));
}

test "builtin subscript result tables match supported Godot generations" {
    const godot3 = try load(std.testing.allocator, true);
    defer godot3.deinit();
    const godot4 = try load(std.testing.allocator, false);
    defer godot4.deinit();
    inline for (.{
        .{ godot3.value, "String", "String" },
        .{ godot3.value, "Vector2", "float" },
        .{ godot3.value, "Vector3", "float" },
        .{ godot3.value, "Quat", "float" },
        .{ godot3.value, "Rect2", "Vector2" },
        .{ godot3.value, "Transform2D", "Vector2" },
        .{ godot3.value, "AABB", "Vector3" },
        .{ godot3.value, "Basis", "Vector3" },
        .{ godot4.value, "Vector2i", "int" },
        .{ godot4.value, "Vector3i", "int" },
        .{ godot4.value, "Vector4", "float" },
        .{ godot4.value, "Vector4i", "int" },
        .{ godot4.value, "Rect2i", "Vector2i" },
    }) |case| try std.testing.expectEqualStrings(case[2], subscriptElement(case[0], case[1]).?);
    try std.testing.expect(subscriptElement(godot3.value, "Vector2i") == null);
    try std.testing.expect(subscriptElement(godot4.value, "Color") == null);
    try std.testing.expect(subscriptElement(godot4.value, "Transform3D") == null);
}

test "ancestor walks follow chains longer than the former 128 steps and stop on cycles" {
    var classes: [200]Class = undefined;
    var names: [200][12]u8 = undefined;
    var labels: [200][]const u8 = undefined;
    for (0..classes.len) |index| labels[index] = try std.fmt.bufPrint(&names[index], "Chain{d}", .{index});
    for (0..classes.len) |index| classes[index] = .{ .name = labels[index], .inherits = if (index + 1 < classes.len) labels[index + 1] else "", .documentation = "", .members = &.{} };
    const api = Api{ .version = "4.5", .classes = &classes };
    var walk = ancestors(api, "Chain0");
    var visited: usize = 0;
    while (walk.next()) |_| visited += 1;
    try std.testing.expectEqual(classes.len, visited);
    // A cycle is bounded by the catalog size rather than looping forever.
    classes[classes.len - 1].inherits = labels[0];
    var cyclic = ancestors(api, "Chain0");
    var steps: usize = 0;
    while (cyclic.next()) |_| steps += 1;
    try std.testing.expectEqual(classes.len, steps);
}
