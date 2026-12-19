const std = @import("std");
const Allocator = std.mem.Allocator;
const ParseError = Allocator.Error || error{InvalidScene};

pub const Metadata = struct {
    arena: std.heap.ArenaAllocator,
    root: Node = .{},
    uid: ?[]const u8 = null,
    binary_uid: ?u64 = null,
    nodes: []const Node = &.{},
    packed_scenes: []const PackedScene = &.{},

    pub fn deinit(self: *Metadata) void {
        self.arena.deinit();
    }

    pub fn create(allocator: Allocator, bytes: []const u8) ParseError!Metadata {
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidScene;
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const scene = try parse(scratch.allocator(), bytes);
        var result: Metadata = .{ .arena = std.heap.ArenaAllocator.init(allocator) };
        errdefer result.deinit();
        const retained = result.arena.allocator();
        result.root = try scene.root.copy(retained);
        result.uid = try copyText(retained, scene.uid);
        const nodes = try retained.alloc(Node, scene.nodes.items.len);
        for (nodes, scene.nodes.items) |*target, node| target.* = try node.copy(retained);
        result.nodes = nodes;
        return result;
    }
};

pub const PackedScene = struct {
    id: []const u8,
    root: Node,
    nodes: []const Node,
};

pub const ResourceHeader = struct {
    type_name: []const u8,
    uid: ?u64 = null,
    script: ?AttachedScript = null,
    dependencies: []const ResourceDependency = &.{},
};

pub const ScriptReference = struct { path: []const u8, uid: ?u64 = null };
pub const ResourceDependency = struct { path: []const u8, uid: ?u64 = null };
pub const EmbeddedScript = struct { id: []const u8, source: []const u8 };
pub const AttachedScript = union(enum) { external: ScriptReference, embedded: EmbeddedScript };

const Token = struct { kind: enum { atom, string, punctuation, eof }, text: []const u8 };
const Value = struct { kind: enum { atom, string, external, internal, other }, text: []const u8 = "" };
const Resource = struct { path: []const u8, kind: []const u8, uid: ?[]const u8 };
const ResourceBody = struct { script: ?AttachedScript = null, dependencies: []const ResourceDependency = &.{} };

const Slot = usize;

const Frame = union(enum) {
    group: Group,
    identifier: Identifier,
    prefix: Slot,

    const Group = struct {
        closing: []const u8,
        on_close: OnClose,
        base: usize,
    };

    const Identifier = struct {
        value: Slot,
        result: Slot,
        external: bool,
    };

    const OnClose = union(enum) {
        discard: Slot,
        typed_atom: struct { token: Token, slot: Slot },
    };
};

pub const Node = struct {
    name: ?[]const u8 = null,
    parent: ?[]const u8 = null,
    owner: ?[]const u8 = null,
    script: ?[]const u8 = null,
    embedded_id: ?[]const u8 = null,
    embedded_source: ?[]const u8 = null,
    base: ?[]const u8 = null,
    native_type: ?[]const u8 = null,
    overrides_script: bool = false,
    instance: bool = false,
    unique_in_owner: ?bool = null,
    script_uid: ?[]const u8 = null,
    base_uid: ?[]const u8 = null,

    pub fn copy(self: Node, allocator: Allocator) Allocator.Error!Node {
        var result = self;
        result.name = try copyText(allocator, self.name);
        result.parent = try copyText(allocator, self.parent);
        result.owner = try copyText(allocator, self.owner);
        result.script = try copyText(allocator, self.script);
        result.embedded_id = try copyText(allocator, self.embedded_id);
        result.embedded_source = try copyText(allocator, self.embedded_source);
        result.base = try copyText(allocator, self.base);
        result.native_type = try copyText(allocator, self.native_type);
        result.script_uid = try copyText(allocator, self.script_uid);
        result.base_uid = try copyText(allocator, self.base_uid);
        return result;
    }
};

fn copyText(allocator: Allocator, text: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (text) |value| try allocator.dupe(u8, value) else null;
}

const Scene = struct {
    root: Node = .{},
    uid: ?[]const u8 = null,
    nodes: std.ArrayList(Node) = .empty,
};

pub fn isResourcePath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".tres") or std.mem.endsWith(u8, path, ".res");
}

const Reader = struct {
    source: []const u8,
    offset: usize = 0,
    pending: ?Token = null,
    allocator: Allocator,

    fn next(self: *Reader) ParseError!Token {
        if (self.pending) |token| {
            self.pending = null;
            return token;
        }
        while (self.offset < self.source.len) {
            const byte = self.source[self.offset];
            if (std.ascii.isWhitespace(byte)) {
                self.offset += 1;
                continue;
            }
            if (byte == ';') {
                while (self.offset < self.source.len and self.source[self.offset] != '\n') self.offset += 1;
                continue;
            }
            break;
        }
        const start = self.offset;
        if (start == self.source.len) return .{ .kind = .eof, .text = "" };
        self.offset += 1;
        const byte = self.source[start];
        if (byte == '"') {
            while (self.offset < self.source.len) {
                const current = self.source[self.offset];
                self.offset += 1;
                if (current == '"') return .{ .kind = .string, .text = self.source[start..self.offset] };
                if (current == '\\') self.offset = @min(self.offset + 1, self.source.len);
            }
            return error.InvalidScene;
        }
        if (std.mem.indexOfScalar(u8, "[](){}=,:&^", byte) != null) return .{ .kind = .punctuation, .text = self.source[start..self.offset] };
        while (self.offset < self.source.len) : (self.offset += 1) {
            const current = self.source[self.offset];
            if (std.ascii.isWhitespace(current) or std.mem.indexOfScalar(u8, "[](){}=,:&^;\"", current) != null) break;
        }
        return .{ .kind = .atom, .text = self.source[start..self.offset] };
    }

    fn peek(self: *Reader) ParseError!Token {
        const token = try self.next();
        self.pending = token;
        return token;
    }

    fn expect(self: *Reader, expected: []const u8) ParseError!void {
        const token = try self.next();
        if (token.kind != .punctuation or !std.mem.eql(u8, token.text, expected)) return error.InvalidScene;
    }

    fn value(self: *Reader) ParseError!Value {
        var values: std.ArrayList(Value) = .empty;
        defer values.deinit(self.allocator);
        var frames: std.ArrayList(Frame) = .empty;
        defer frames.deinit(self.allocator);
        try values.append(self.allocator, .{ .kind = .other });
        var target: Slot = 0;
        while (true) {
            if (frames.items.len > 0 and std.meta.activeTag(frames.items[frames.items.len - 1]) == .group) {
                const group = frames.items[frames.items.len - 1].group;
                const entry = try self.peek();
                if (entry.kind == .eof) return error.InvalidScene;
                if (entry.kind == .punctuation and std.mem.eql(u8, entry.text, group.closing)) {
                    _ = try self.next();
                    _ = frames.pop();
                    values.shrinkRetainingCapacity(group.base);
                    if (try self.closeGroup(group.on_close, &values, &frames, &target)) return values.items[0];
                    continue;
                }
                if (entry.kind == .punctuation and (std.mem.eql(u8, entry.text, ",") or std.mem.eql(u8, entry.text, ":"))) {
                    _ = try self.next();
                    continue;
                }
                try values.append(self.allocator, .{ .kind = .other });
                target = values.items.len - 1;
            }
            const token = try self.next();
            if (token.kind == .string) {
                const decoded = decodeString(self.allocator, token.text[1 .. token.text.len - 1]) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
                values.items[target] = if (decoded) |text| .{ .kind = .string, .text = text } else .{ .kind = .other };
                if (try self.finish(&values, &frames)) return values.items[0];
                continue;
            }
            if (token.kind == .punctuation) {
                if (std.mem.eql(u8, token.text, "&") or std.mem.eql(u8, token.text, "^")) {
                    try frames.append(self.allocator, .{ .prefix = target });
                    try values.append(self.allocator, .{ .kind = .other });
                    target = values.items.len - 1;
                    continue;
                }
                if (std.mem.eql(u8, token.text, "[") or std.mem.eql(u8, token.text, "{")) {
                    try frames.append(self.allocator, .{ .group = .{
                        .closing = if (token.text[0] == '[') "]" else "}",
                        .on_close = .{ .discard = target },
                        .base = values.items.len,
                    } });
                    continue;
                }
                return error.InvalidScene;
            }
            if (token.kind != .atom) return error.InvalidScene;
            const following = try self.peek();
            if ((std.mem.eql(u8, token.text, "Array") or std.mem.eql(u8, token.text, "Dictionary")) and following.kind == .punctuation and std.mem.eql(u8, following.text, "[")) {
                _ = try self.next();
                try frames.append(self.allocator, .{ .group = .{
                    .closing = "]",
                    .on_close = .{ .typed_atom = .{ .token = token, .slot = target } },
                    .base = values.items.len,
                } });
                continue;
            }
            if (following.kind == .punctuation and std.mem.eql(u8, following.text, "(")) {
                _ = try self.next();
                if (std.mem.eql(u8, token.text, "ExtResource") or std.mem.eql(u8, token.text, "SubResource")) {
                    try values.append(self.allocator, .{ .kind = .other });
                    const value_slot = values.items.len - 1;
                    try frames.append(self.allocator, .{ .identifier = .{
                        .value = value_slot,
                        .result = target,
                        .external = std.mem.eql(u8, token.text, "ExtResource"),
                    } });
                    target = value_slot;
                    continue;
                }
                try frames.append(self.allocator, .{ .group = .{
                    .closing = ")",
                    .on_close = .{ .discard = target },
                    .base = values.items.len,
                } });
                continue;
            }
            values.items[target] = .{ .kind = .atom, .text = token.text };
            if (try self.finish(&values, &frames)) return values.items[0];
        }
    }

    fn finish(self: *Reader, values: *std.ArrayList(Value), frames: *std.ArrayList(Frame)) ParseError!bool {
        while (frames.pop()) |frame| {
            switch (frame) {
                .prefix => |result| values.items[result] = .{ .kind = .other },
                .identifier => |identifier| {
                    const id = values.items[identifier.value];
                    if (id.kind != .string and id.kind != .atom) return error.InvalidScene;
                    try self.expect(")");
                    values.items[identifier.result] = .{
                        .kind = if (identifier.external) .external else .internal,
                        .text = id.text,
                    };
                },
                .group => {
                    try frames.append(self.allocator, frame);
                    return false;
                },
            }
        }
        return true;
    }

    fn closeGroup(self: *Reader, on_close: Frame.OnClose, values: *std.ArrayList(Value), frames: *std.ArrayList(Frame), target: *Slot) ParseError!bool {
        switch (on_close) {
            .discard => |slot| {
                values.items[slot] = .{ .kind = .other };
                return self.finish(values, frames);
            },
            .typed_atom => |typed| {
                const following = try self.peek();
                if (following.kind == .punctuation and std.mem.eql(u8, following.text, "(")) {
                    _ = try self.next();
                    if (std.mem.eql(u8, typed.token.text, "ExtResource") or std.mem.eql(u8, typed.token.text, "SubResource")) {
                        try values.append(self.allocator, .{ .kind = .other });
                        const value_slot = values.items.len - 1;
                        try frames.append(self.allocator, .{ .identifier = .{
                            .value = value_slot,
                            .result = typed.slot,
                            .external = std.mem.eql(u8, typed.token.text, "ExtResource"),
                        } });
                        target.* = value_slot;
                        return false;
                    }
                    try frames.append(self.allocator, .{ .group = .{
                        .closing = ")",
                        .on_close = .{ .discard = typed.slot },
                        .base = values.items.len,
                    } });
                    return false;
                }
                values.items[typed.slot] = .{ .kind = .atom, .text = typed.token.text };
                return self.finish(values, frames);
            },
        }
    }
};

fn decodeString(allocator: Allocator, raw: []const u8) ParseError![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidScene;
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return raw;
    const decoded = try allocator.alloc(u8, raw.len);
    errdefer allocator.free(decoded);
    var input: usize = 0;
    var output: usize = 0;
    while (input < raw.len) : (output += 1) {
        const byte = raw[input];
        input += 1;
        if (byte != '\\') {
            decoded[output] = byte;
            continue;
        }
        if (input == raw.len) return error.InvalidScene;
        const escaped = raw[input];
        input += 1;
        if (escaped == 'u' or escaped == 'U') {
            var codepoint = try readHexEscape(raw, &input, if (escaped == 'u') 4 else 6);
            if (codepoint >= 0xd800 and codepoint <= 0xdbff) {
                if (!std.mem.startsWith(u8, raw[input..], "\\u")) return error.InvalidScene;
                input += 2;
                const trail = try readHexEscape(raw, &input, 4);
                if (trail < 0xdc00 or trail > 0xdfff) return error.InvalidScene;
                codepoint = 0x10000 + (codepoint - 0xd800) * 0x400 + trail - 0xdc00;
            }
            const length = std.unicode.utf8Encode(codepoint, decoded[output..]) catch return error.InvalidScene;
            output += length - 1;
            continue;
        }
        decoded[output] = switch (escaped) {
            'b' => 8,
            't' => '\t',
            'n' => '\n',
            'f' => 12,
            'r' => '\r',
            else => escaped,
        };
    }
    return decoded[0..output];
}

fn readHexEscape(raw: []const u8, input: *usize, count: usize) ParseError!u21 {
    if (count > raw.len - input.*) return error.InvalidScene;
    var codepoint: u24 = 0;
    for (raw[input.*..][0..count]) |digit| {
        codepoint = (codepoint << 4) | (std.fmt.charToDigit(digit, 16) catch return error.InvalidScene);
    }
    input.* += count;
    return std.math.cast(u21, codepoint) orelse error.InvalidScene;
}

pub fn readResourceHeader(allocator: Allocator, source: []const u8) ParseError!ResourceHeader {
    var reader = Reader{ .source = if (std.mem.startsWith(u8, source, "\xef\xbb\xbf")) source[3..] else source, .allocator = allocator };
    try reader.expect("[");
    const tag = try reader.next();
    if (tag.kind != .atom or !std.mem.eql(u8, tag.text, "gd_resource")) return error.InvalidScene;
    var type_name: ?[]const u8 = null;
    var uid: ?u64 = null;
    while (true) {
        const field = try reader.next();
        if (field.kind == .punctuation and std.mem.eql(u8, field.text, "]")) break;
        if (field.kind != .atom) return error.InvalidScene;
        try reader.expect("=");
        const assigned = try reader.value();
        if (assigned.kind != .string) continue;
        if (std.mem.eql(u8, field.text, "type") and assigned.text.len > 0) type_name = assigned.text;
        if (std.mem.eql(u8, field.text, "uid")) uid = @import("resource_uid.zig").parse(assigned.text);
    }
    const native_type = type_name orelse return error.InvalidScene;
    const body = readResourceBody(&reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidScene => ResourceBody{},
    };
    return .{ .type_name = native_type, .uid = uid, .script = body.script, .dependencies = body.dependencies };
}

fn readResourceBody(reader: *Reader) ParseError!ResourceBody {
    var externals = std.StringHashMap(Resource).init(reader.allocator);
    var embedded = std.StringHashMap([]const u8).init(reader.allocator);
    var current_script: ?[]const u8 = null;
    var main = false;
    var script: ?AttachedScript = null;
    while (true) {
        const token = try reader.next();
        if (token.kind == .eof) {
            if (!main) return .{};
            var dependencies: std.ArrayList(ResourceDependency) = .empty;
            var iterator = externals.valueIterator();
            while (iterator.next()) |resource| {
                if (resource.path.len == 0 and resource.uid == null) continue;
                try dependencies.append(reader.allocator, .{
                    .path = resource.path,
                    .uid = if (resource.uid) |value| @import("resource_uid.zig").parse(value) else null,
                });
            }
            return .{ .script = script, .dependencies = try dependencies.toOwnedSlice(reader.allocator) };
        }
        if (token.kind == .atom) {
            try reader.expect("=");
            const assigned = try reader.value();
            if (current_script) |id| {
                if (std.mem.eql(u8, token.text, "script/source") and assigned.kind == .string) try embedded.put(id, assigned.text);
            }
            if (main and std.mem.eql(u8, token.text, "script")) {
                script = null;
                if (externalResource(externals, assigned, "Script")) |resource| {
                    if (indexedPath(resource.path, ".gd")) |path| script = .{ .external = .{
                        .path = path,
                        .uid = if (resource.uid) |uid| @import("resource_uid.zig").parse(uid) else null,
                    } };
                } else if (assigned.kind == .internal) {
                    if (embedded.get(assigned.text)) |source| script = .{ .embedded = .{ .id = assigned.text, .source = source } };
                }
            }
            continue;
        }
        if (main or token.kind != .punctuation or !std.mem.eql(u8, token.text, "[")) return error.InvalidScene;
        const tag = try reader.next();
        if (tag.kind != .atom) return error.InvalidScene;
        main = std.mem.eql(u8, tag.text, "resource");
        current_script = null;
        var id: ?[]const u8 = null;
        var external: Resource = .{ .path = "", .kind = "", .uid = null };
        while (true) {
            const field = try reader.next();
            if (field.kind == .punctuation and std.mem.eql(u8, field.text, "]")) break;
            if (field.kind != .atom) return error.InvalidScene;
            try reader.expect("=");
            const assigned = try reader.value();
            if (assigned.kind != .string and assigned.kind != .atom) continue;
            if (std.mem.eql(u8, field.text, "id")) id = assigned.text;
            if (std.mem.eql(u8, field.text, "path")) external.path = assigned.text;
            if (std.mem.eql(u8, field.text, "type")) external.kind = assigned.text;
            if (std.mem.eql(u8, field.text, "uid")) external.uid = assigned.text;
        }
        if (std.mem.eql(u8, tag.text, "ext_resource")) {
            if (id) |identifier| try externals.put(identifier, external);
        } else if (std.mem.eql(u8, tag.text, "sub_resource")) {
            if (id) |identifier| {
                _ = embedded.remove(identifier);
                if (std.mem.eql(u8, external.kind, "GDScript")) current_script = identifier;
            }
        } else if (!main) return error.InvalidScene;
    }
}

fn parse(allocator: Allocator, source: []const u8) ParseError!Scene {
    var reader = Reader{ .source = if (std.mem.startsWith(u8, source, "\xef\xbb\xbf")) source[3..] else source, .allocator = allocator };
    var resources = std.StringHashMap(Resource).init(allocator);
    var scripts = std.StringHashMap([]const u8).init(allocator);
    var result: Scene = .{};
    var header = false;
    var root = false;
    var current: ?*Node = null;
    var current_script: ?[]const u8 = null;
    while (true) {
        const tag = try reader.next();
        if (tag.kind == .eof) return if (root) result else error.InvalidScene;
        if (tag.kind == .atom) {
            try reader.expect("=");
            const assigned = try reader.value();
            if (current_script) |id| {
                if (std.mem.eql(u8, tag.text, "script/source") and assigned.kind == .string) try scripts.put(id, assigned.text);
            }
            if (current) |node| {
                if (std.mem.eql(u8, tag.text, "unique_name_in_owner") and assigned.kind == .atom) {
                    if (std.mem.eql(u8, assigned.text, "true")) node.unique_in_owner = true;
                    if (std.mem.eql(u8, assigned.text, "false")) node.unique_in_owner = false;
                }
                if (!std.mem.eql(u8, tag.text, "script")) continue;
                node.overrides_script = true;
                const resource = externalResource(resources, assigned, "Script");
                node.script = if (resource) |entry| indexedPath(entry.path, ".gd") else null;
                node.script_uid = if (resource) |entry| entry.uid else null;
                node.embedded_source = if (assigned.kind == .internal) scripts.get(assigned.text) else null;
                node.embedded_id = if (node.embedded_source != null) assigned.text else null;
            }
            continue;
        }
        if (tag.kind != .punctuation or !std.mem.eql(u8, tag.text, "[")) return error.InvalidScene;
        const name = try reader.next();
        if (name.kind != .atom) return error.InvalidScene;
        current_script = null;
        if (root and !std.mem.eql(u8, name.text, "node")) return result;
        if (!header) {
            if (!std.mem.eql(u8, name.text, "gd_scene")) return error.InvalidScene;
            header = true;
        }
        if (std.mem.eql(u8, name.text, "gd_scene")) {
            while (true) {
                const field = try reader.next();
                if (field.kind == .punctuation and std.mem.eql(u8, field.text, "]")) break;
                if (field.kind != .atom) return error.InvalidScene;
                try reader.expect("=");
                const assigned = try reader.value();
                if (std.mem.eql(u8, field.text, "uid") and assigned.kind == .string) result.uid = assigned.text;
            }
            continue;
        }
        if (!std.mem.eql(u8, name.text, "ext_resource") and !std.mem.eql(u8, name.text, "sub_resource") and !std.mem.eql(u8, name.text, "node")) return error.InvalidScene;
        if (std.mem.eql(u8, name.text, "ext_resource") or std.mem.eql(u8, name.text, "sub_resource")) {
            var id: ?[]const u8 = null;
            var path: ?[]const u8 = null;
            var uid: ?[]const u8 = null;
            var kind: []const u8 = "";
            while (true) {
                const field = try reader.next();
                if (field.kind == .punctuation and std.mem.eql(u8, field.text, "]")) break;
                if (field.kind != .atom) return error.InvalidScene;
                try reader.expect("=");
                const assigned = try reader.value();
                if (std.mem.eql(u8, field.text, "id")) id = assigned.text;
                if (std.mem.eql(u8, field.text, "path") and (assigned.kind == .string or assigned.kind == .atom)) path = assigned.text;
                if (std.mem.eql(u8, field.text, "type")) kind = assigned.text;
                if (std.mem.eql(u8, field.text, "uid") and assigned.kind == .string) uid = assigned.text;
            }
            if (std.mem.eql(u8, name.text, "ext_resource")) {
                if (id) |identifier| if (path) |resource_path| try resources.put(identifier, .{ .path = resource_path, .kind = kind, .uid = uid });
            } else if (std.mem.eql(u8, kind, "GDScript")) {
                current_script = id;
            }
            continue;
        }
        if (std.mem.eql(u8, name.text, "node")) {
            const first_root = !root;
            var node: Node = .{};
            while (true) {
                const field = try reader.next();
                if (field.kind == .punctuation and std.mem.eql(u8, field.text, "]")) break;
                if (field.kind != .atom) return error.InvalidScene;
                try reader.expect("=");
                const assigned = try reader.value();
                if (std.mem.eql(u8, field.text, "name") and assigned.kind == .string) node.name = assigned.text;
                if (std.mem.eql(u8, field.text, "parent")) {
                    if (first_root) return error.InvalidScene;
                    if (assigned.kind == .string) node.parent = assigned.text;
                }
                if (std.mem.eql(u8, field.text, "type") and assigned.kind == .string) node.native_type = assigned.text;
                if (std.mem.eql(u8, field.text, "owner") and assigned.kind == .string) node.owner = assigned.text;
                if (std.mem.eql(u8, field.text, "instance_placeholder")) node.instance = true;
                if (std.mem.eql(u8, field.text, "instance")) {
                    node.instance = true;
                    if (externalResource(resources, assigned, "PackedScene")) |resource| {
                        node.base = if (isScenePath(resource.path) or std.mem.startsWith(u8, resource.path, "uid://")) resource.path else null;
                        node.base_uid = resource.uid;
                    }
                }
            }
            if (first_root) {
                root = true;
                result.root = node;
                current = &result.root;
            } else {
                if (node.name == null or node.parent == null) return error.InvalidScene;
                try result.nodes.append(allocator, node);
                current = &result.nodes.items[result.nodes.items.len - 1];
            }
            continue;
        }
    }
}

fn externalResource(resources: std.StringHashMap(Resource), value: Value, kind: []const u8) ?Resource {
    if (value.kind != .external) return null;
    const resource = resources.get(value.text) orelse return null;
    if (!std.mem.eql(u8, resource.kind, kind) and !(std.mem.eql(u8, kind, "Script") and std.mem.eql(u8, resource.kind, "GDScript"))) return null;
    return resource;
}

pub fn isScenePath(path: []const u8) bool {
    // Godot 3 exports text scenes as `.escn`; the header is the same
    // `[gd_scene ...]` text format, so it shares the text reader.
    return std.mem.endsWith(u8, path, ".tscn") or std.mem.endsWith(u8, path, ".scn") or std.mem.endsWith(u8, path, ".escn");
}

fn indexedPath(path: []const u8, extension: []const u8) ?[]const u8 {
    return if (std.mem.endsWith(u8, path, extension) or std.mem.startsWith(u8, path, "uid://")) path else null;
}

test "scene metadata resolves the root script and inherited base scene" {
    var scene = try Metadata.create(std.testing.allocator, "[gd_scene load_steps=3 format=3]\n\n" ++
        "[ext_resource type=\"Script\" path=\"res://service.gd\" id=\"1_abc\"]\n" ++
        "[ext_resource type=\"PackedScene\" path=\"res://base.tscn\" id=\"2_def\"]\n\n" ++
        "[node name=\"Root\" type=\"Node\"]\nscript = ExtResource(\"1_abc\")\n\n" ++
        "[node name=\"Child\" type=\"Node\" parent=\".\"]\nscript = null\n");
    defer scene.deinit();
    try std.testing.expectEqualStrings("res://service.gd", scene.root.script.?);
    try std.testing.expect(scene.root.base == null);
    try std.testing.expect(scene.root.overrides_script);
    try std.testing.expectEqualStrings("Node", scene.root.native_type.?);
    try std.testing.expectEqualStrings("Child", scene.nodes[0].name.?);
    try std.testing.expectEqualStrings(".", scene.nodes[0].parent.?);
    try std.testing.expect(scene.nodes[0].overrides_script and scene.nodes[0].script == null);
}

test "scene metadata honours root script overrides and instance inheritance" {
    var inherited = try Metadata.create(std.testing.allocator, "[gd_scene format=3]\n[ext_resource type=\"PackedScene\" path=\"res://base.tscn\" id=\"1\"]\n" ++
        "[node name=\"Root\" instance=ExtResource(\"1\")]\n");
    defer inherited.deinit();
    try std.testing.expectEqualStrings("res://base.tscn", inherited.root.base.?);
    try std.testing.expect(inherited.root.script == null);
    var overridden = try Metadata.create(std.testing.allocator, "[gd_scene format=3]\n[ext_resource type=\"Script\" path=\"res://override.gd\" id=\"1\"]\n" ++
        "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(\"1\")\n");
    defer overridden.deinit();
    try std.testing.expectEqualStrings("res://override.gd", overridden.root.script.?);
    try std.testing.expect(overridden.root.overrides_script);
    try std.testing.expectError(error.InvalidScene, Metadata.create(std.testing.allocator, "[node name=\"Root\"\n"));
}

test "scene metadata reads Godot 3 numeric ids and separates root and child scripts" {
    var scene = try Metadata.create(std.testing.allocator, "\xef\xbb\xbf[gd_scene load_steps=3 format=2]\r\n" ++
        "[ext_resource path=\"res://scripts/service\\u0020name.gd\" type=\"Script\" id=1]\n" ++
        "[ext_resource path=\"res://child.gd\" type=\"Script\" id=2]\n" ++
        "[sub_resource type=\"Resource\" id=1]\nscript = ExtResource( 2 )\n" ++
        "data = {\"script\": [Vector2(1, 2), ExtResource(2)]}\n" ++
        "[node name=\"Root\" type=\"Node\" groups=[\"global\"]]\n" ++
        "metadata/array = Array[String]([\"[node]\", \"script = null\"])\n" ++
        "; script = null\nscript = ExtResource( 1 ) ; root\n" ++
        "[node name=\"Child\" parent=\".\"]\nscript = ExtResource( 2 )\n");
    defer scene.deinit();
    try std.testing.expectEqualStrings("res://scripts/service name.gd", scene.root.script.?);
    try std.testing.expect(scene.root.overrides_script);
    try std.testing.expectEqualStrings("res://child.gd", scene.nodes[0].script.?);
    var cleared = try Metadata.create(std.testing.allocator, "[gd_scene format=3]\n" ++
        "[ext_resource type=\"PackedScene\" path=\"res://base.tscn\" id=\"1\"]\n" ++
        "[node name=\"Root\" instance=ExtResource(\"1\")]\nscript = null\n");
    defer cleared.deinit();
    try std.testing.expect(cleared.root.script == null and cleared.root.overrides_script);
    try std.testing.expectEqualStrings("res://base.tscn", cleared.root.base.?);
    try std.testing.expectError(error.InvalidScene, Metadata.create(std.testing.allocator, "[gd_scene format=3]\n[node name=\"Child\" type=\"Node\" parent=\".\"]\n"));
}

test "standalone resources resolve scripts attached to internal GDScript resources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const resource = try readResourceHeader(arena.allocator(), "[gd_resource type=\"StyleBoxFlat\" load_steps=2 format=3]\n" ++
        "[sub_resource type=\"GDScript\" id=\"GDScript_style\"]\n" ++
        "script/source = \"extends StyleBoxFlat\nvar embedded_marker = 42\\nvar text = \\\"hi\\\"\n\"\n" ++
        "[resource]\nscript = SubResource(\"GDScript_style\")\n");
    try std.testing.expectEqualStrings("StyleBoxFlat", resource.type_name);
    try std.testing.expect(resource.script.? == .embedded);
    try std.testing.expectEqualStrings("GDScript_style", resource.script.?.embedded.id);
    try std.testing.expectEqualStrings("extends StyleBoxFlat\nvar embedded_marker = 42\nvar text = \"hi\"\n", resource.script.?.embedded.source);
}

test "standalone resource headers retain every external dependency" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const resource = try readResourceHeader(arena.allocator(),
        "[gd_resource type=\"Material\" load_steps=3 format=3]\n" ++
        "[ext_resource type=\"Texture2D\" path=\"res://icon.svg\" id=\"1_texture\"]\n" ++
        "[ext_resource type=\"Script\" path=\"res://material.gd\" uid=\"uid://material\" id=\"2_script\"]\n" ++
        "[resource]\ntexture = ExtResource(\"1_texture\")\nscript = ExtResource(\"2_script\")\n");
    try std.testing.expectEqual(@as(usize, 2), resource.dependencies.len);
    var texture = false;
    var script = false;
    for (resource.dependencies) |dependency| {
        if (std.mem.eql(u8, dependency.path, "res://icon.svg")) texture = true;
        if (std.mem.eql(u8, dependency.path, "res://material.gd")) script = true;
    }
    try std.testing.expect(texture and script);
}

test "Godot text strings read physical line breaks and Variant escapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqualStrings("line\r\n\t\\\";é😀😀q", try decodeString(allocator, "line\r\n\\t\\\\\\\";\\u00e9\\ud83d\\ude00\\U01f600\\q"));
    try std.testing.expectError(error.InvalidScene, decodeString(allocator, "\\ud83dx"));
    try std.testing.expectError(error.InvalidScene, decodeString(allocator, "\\Uffffff"));
    try std.testing.expectError(error.InvalidScene, decodeString(allocator, "\\u12z4"));
}

test "scene metadata retains more than 8192 child nodes" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "[gd_scene format=3]\n[node name=\"Root\" type=\"Node\"]\n");
    for (0..8193) |index| {
        var name_buffer: [24]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "Node{d}", .{index});
        try source.appendSlice(std.testing.allocator, "[node name=\"");
        try source.appendSlice(std.testing.allocator, name);
        try source.appendSlice(std.testing.allocator, "\" parent=\".\"]\n");
    }
    var scene = try Metadata.create(std.testing.allocator, source.items);
    defer scene.deinit();
    try std.testing.expectEqual(@as(usize, 8193), scene.nodes.len);
    try std.testing.expectEqualStrings("Node8192", scene.nodes[8192].name.?);
}

test "scene metadata parses deeply nested container values without a fixed depth limit" {
    const depth = 4096;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, "[gd_scene format=3]\n[ext_resource type=\"Script\" path=\"res://deep.gd\" id=\"1\"]\n" ++
        "[node name=\"Root\" type=\"Node\"]\nmetadata/deep = ");
    for (0..depth) |_| try source.append(std.testing.allocator, '[');
    try source.appendSlice(std.testing.allocator, "ExtResource(\"1\")");
    for (0..depth) |_| try source.append(std.testing.allocator, ']');
    try source.appendSlice(std.testing.allocator, "\nmetadata/mixed = Array[Dictionary]({");
    for (0..depth) |_| try source.appendSlice(std.testing.allocator, "&[");
    try source.appendSlice(std.testing.allocator, "1");
    for (0..depth) |_| try source.appendSlice(std.testing.allocator, "]");
    try source.appendSlice(std.testing.allocator, "})\nscript = ExtResource(\"1\")\n");
    var scene = try Metadata.create(std.testing.allocator, source.items);
    defer scene.deinit();
    try std.testing.expectEqualStrings("res://deep.gd", scene.root.script.?);
}

test "scene metadata rejects malformed nested values" {
    try std.testing.expectError(error.InvalidScene, Metadata.create(std.testing.allocator, "[gd_scene format=3]\n[node name=\"Root\" type=\"Node\"]\nmetadata/deep = [[[\n"));
    try std.testing.expectError(error.InvalidScene, Metadata.create(std.testing.allocator, "[gd_scene format=3]\n[node name=\"Root\" type=\"Node\"]\nmetadata/deep = ExtResource([1])\n"));
    try std.testing.expectError(error.InvalidScene, Metadata.create(std.testing.allocator, "[gd_scene format=3]\n[node name=\"Root\" type=\"Node\"]\nmetadata/deep = Array[String](\n"));
}
