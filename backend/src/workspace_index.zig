const std = @import("std");
const receiver_expression = @import("receiver_expression.zig");
const container_literal = @import("container_literal.zig");
const control_flow = @import("control_flow.zig");
const scalar_expression = @import("scalar_expression.zig");
const format_expression = @import("format_expression.zig");
const documents = @import("document_store.zig");
const bindings = @import("references.zig");
const parser = @import("parser.zig");
const workspace_io = @import("workspace_io.zig");
const project_config = @import("project_config.zig");
const scene_metadata = @import("scene_metadata.zig");
const scene_dynamic = @import("scene_dynamic.zig");
const resource_uid = @import("resource_uid.zig");
const engine_api = @import("engine_api.zig");
const lexer = @import("lexer.zig");
const Allocator = std.mem.Allocator;

pub const IndexError = documents.StoreError || error{RevisionMismatch};
/// Shared recursion budget for cross-file value resolution. Each nested
/// lookup consumes one step so cyclic inheritance, scene instances and
/// initializers terminate instead of looping. The budget grows with the
/// indexed source, keeping the historical 64-step floor for small
/// workspaces.
const min_resolution_depth = receiver_expression.max_nesting_depth;
const Key = struct { file: u32, offset: usize };
pub const Location = struct { uri: []const u8, range: parser.Range };
pub const Query = struct { resolved: bool, locations: []const Location, autoload: ?project_config.Autoload = null };
const AutoloadTarget = struct { declaration: Key, owner: ?Key, native_type: ?[]const u8 };
const SceneNode = struct {
    script_uri: ?[]const u8,
    script_uid: ?u64,
    native_type: ?[]const u8,
    instance: bool,
    base_uri: ?[]const u8,
    base_uid: ?u64,
    overrides_script: bool,
    owner: ?[]const u8,
    unique_in_owner: ?bool,
};
const SceneTarget = struct {
    arena: std.heap.ArenaAllocator,
    root: SceneNode,
    nodes: SceneNodes = .empty,
    embedded: std.ArrayList([]const u8) = .empty,
    packed_scenes: std.ArrayList([]const u8) = .empty,
};
const SceneNodes = std.StringHashMapUnmanaged(?SceneNode);
const SceneOrigin = struct { scene: []const u8, path: []const u8 };
pub const NativeContext = struct { owner: ?[]const u8, member: bool };

const File = struct {
    id: u32,
    uri: []const u8,
    document: documents.Document,
    snapshot: bindings.BindingSnapshot,
    written_containers: std.AutoHashMapUnmanaged(usize, void) = .empty,
};

fn sceneResourceUri(allocator: Allocator, root: []const u8, scene_uri: []const u8, resource: []const u8) ![]const u8 {
    const relative = try workspace_io.resourcePath(allocator, root, scene_uri, resource);
    const root_path = try workspace_io.filePath(allocator, root);
    return workspace_io.fileUri(allocator, try std.fs.path.join(allocator, &.{ root_path, relative }));
}

fn sceneFileUri(allocator: Allocator, root: []const u8, scene_uri: []const u8, resource: ?[]const u8) Allocator.Error!?[]const u8 {
    const path = resource orelse return null;
    if (std.mem.startsWith(u8, path, "#")) {
        const end = std.mem.indexOfScalar(u8, scene_uri, '#') orelse scene_uri.len;
        return try embeddedUri(allocator, scene_uri[0..end], path[1..]);
    }
    if (std.mem.startsWith(u8, path, "uid://")) return null;
    return sceneResourceUri(allocator, root, scene_uri, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn makeSceneNode(allocator: Allocator, root: []const u8, scene_uri: []const u8, node: scene_metadata.Node) Allocator.Error!SceneNode {
    var result: SceneNode = .{
        .script_uri = if (node.embedded_id) |id| try embeddedUri(allocator, scene_uri, id) else try sceneFileUri(allocator, root, scene_uri, node.script),
        .script_uid = if (node.script_uid orelse node.script) |path| resource_uid.parse(path) else null,
        .native_type = if (node.native_type) |name| try allocator.dupe(u8, name) else null,
        .instance = node.instance,
        .base_uri = try sceneFileUri(allocator, root, scene_uri, node.base),
        .base_uid = if (node.base_uid orelse node.base) |path| resource_uid.parse(path) else null,
        .overrides_script = node.overrides_script,
        .owner = null,
        .unique_in_owner = node.unique_in_owner,
    };
    if (node.parent != null) if (node.owner) |owner| {
        if (try normalizeScenePath(allocator, owner)) |normalized| {
            result.owner = normalized;
        } else {
            result.unique_in_owner = false;
        }
    };
    return result;
}

fn embeddedUri(allocator: Allocator, scene_uri: []const u8, id: []const u8) Allocator.Error![]const u8 {
    const fragment: std.Uri.Component = .{ .raw = id };
    const end = std.mem.indexOfScalar(u8, scene_uri, '#') orelse scene_uri.len;
    return allocator.print("{s}#{f}", .{ scene_uri[0..end], std.fmt.alt(fragment, .formatFragment) });
}

fn sceneJoin(allocator: Allocator, base: []const u8, path: []const u8) Allocator.Error![]const u8 {
    if (base.len == 0) return path;
    if (path.len == 0) return base;
    return allocator.print("{s}/{s}", .{ base, path });
}

fn simpleScenePath(path: []const u8) bool {
    if (path.len == 0 or std.mem.indexOfAny(u8, path, ":%\\\x00\r\n") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn normalizeScenePath(allocator: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    if (path.len == 0 or std.mem.indexOfAny(u8, path, ":%\\\x00\r\n") != null) return null;
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return null;
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (segments.items.len == 0) return null;
            _ = segments.pop();
            continue;
        }
        try segments.append(allocator, part);
    }
    if (segments.items.len == 0) return "";
    return try std.mem.join(allocator, "/", segments.items);
}

const ResourceLiteral = struct { type_name: []const u8, script: ?Key = null };
const ResourceTarget = struct {
    type_name: []const u8,
    script: ?union(enum) { external: scene_metadata.ScriptReference, embedded: []const u8 } = null,
    dependencies: []scene_metadata.ResourceDependency = &.{},
};

pub const Store = struct {
    allocator: Allocator,
    files: std.StringHashMap(File),
    classes: std.StringHashMap(?Key),
    autoloads: std.StringHashMap(AutoloadTarget),
    scenes: std.StringHashMap(SceneTarget),
    scene_origins: std.StringHashMap(std.ArrayList(SceneOrigin)),
    scene_graphs: std.StringHashMap(?SceneNodes),
    scene_links: std.heap.ArenaAllocator,
    resource_uids: resource_uid.Registry,
    resource_types: std.StringHashMap(ResourceTarget),
    project: project_config.Config,
    project_uri: ?[]const u8 = null,
    reverse: std.AutoHashMap(Key, std.ArrayList(Location)),
    scripts: std.AutoHashMap(Key, Key),
    resource_literals: std.AutoHashMap(Key, ResourceLiteral),
    /// Native base of each script owner, keyed by the resolved owner and
    /// cleared whenever the workspace invalidates. Values point into file or
    /// engine data, so the map owns only its keys and buckets.
    native_bases: std.AutoHashMap(Key, ?[]const u8),
    active_function_inferences: std.AutoHashMapUnmanaged(Key, void) = .empty,
    active_value_inferences: std.AutoHashMapUnmanaged(Key, void) = .empty,
    root_uri: ?[]const u8 = null,
    links: std.heap.ArenaAllocator,
    queries: std.heap.ArenaAllocator,
    revision: u64 = 0,
    next_id: u32 = 1,
    lookup_ready: bool = false,
    references_ready: bool = false,
    scene_origins_ready: bool = false,
    parses: usize = 0,
    link_builds: usize = 0,
    native_base_walks: usize = 0,
    native_base_hits: usize = 0,
    source_units: usize = 0,
    godot3: bool = false,
    catalog_cache: ?std.json.Parsed(engine_api.Api) = null,

    /// One resolution step per source unit with the historical 64-step
    /// floor. Fixed budgets truncated legitimate long chains (deep
    /// inheritance, nested initializers) in large workspaces. Expression
    /// atom resolution runs on an allocator-backed frame stack, so this
    /// budget only bounds pathological or cyclic chains, not the native
    /// stack.
    fn resolutionDepth(self: *const Store) usize {
        return @max(self.source_units, min_resolution_depth);
    }

    pub fn init(allocator: Allocator) Store {
        return .{
            .allocator = allocator,
            .files = std.StringHashMap(File).init(allocator),
            .classes = std.StringHashMap(?Key).init(allocator),
            .autoloads = std.StringHashMap(AutoloadTarget).init(allocator),
            .scenes = std.StringHashMap(SceneTarget).init(allocator),
            .scene_origins = std.StringHashMap(std.ArrayList(SceneOrigin)).init(allocator),
            .scene_graphs = std.StringHashMap(?SceneNodes).init(allocator),
            .scene_links = std.heap.ArenaAllocator.init(allocator),
            .resource_uids = resource_uid.Registry.init(allocator),
            .resource_types = std.StringHashMap(ResourceTarget).init(allocator),
            .project = project_config.Config.init(allocator),
            .reverse = std.AutoHashMap(Key, std.ArrayList(Location)).init(allocator),
            .scripts = std.AutoHashMap(Key, Key).init(allocator),
            .resource_literals = std.AutoHashMap(Key, ResourceLiteral).init(allocator),
            .native_bases = std.AutoHashMap(Key, ?[]const u8).init(allocator),
            .links = std.heap.ArenaAllocator.init(allocator),
            .queries = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *Store) void {
        if (self.catalog_cache) |catalog| catalog.deinit();
        self.clearScenes();
        self.clearResourceTypes();
        var iterator = self.files.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.document.arena.deinit();
            self.allocator.free(entry.key_ptr.*);
        }
        self.files.deinit();
        self.classes.deinit();
        self.autoloads.deinit();
        self.scenes.deinit();
        self.scene_origins.deinit();
        self.scene_graphs.deinit();
        self.scene_links.deinit();
        self.resource_uids.deinit();
        self.resource_types.deinit();
        self.project.deinit();
        self.reverse.deinit();
        self.scripts.deinit();
        self.resource_literals.deinit();
        self.native_bases.deinit();
        self.active_function_inferences.deinit(self.allocator);
        self.active_value_inferences.deinit(self.allocator);
        if (self.root_uri) |uri| self.allocator.free(uri);
        self.links.deinit();
        self.queries.deinit();
    }

    pub fn setRoot(self: *Store, uri: []const u8) Allocator.Error!void {
        const owned = try self.allocator.dupe(u8, uri);
        if (self.root_uri) |previous| self.allocator.free(previous);
        self.root_uri = owned;
        self.invalidateScenes();
        self.project.deinit();
        self.project = project_config.Config.init(self.allocator);
        self.clearScenes();
        self.resource_uids.deinit();
        self.resource_uids = resource_uid.Registry.init(self.allocator);
        self.clearResourceTypes();
    }

    pub fn setGodot3(self: *Store, godot3: bool) void {
        if (self.godot3 == godot3) return;
        if (self.catalog_cache) |catalog| catalog.deinit();
        self.catalog_cache = null;
        self.godot3 = godot3;
        self.invalidateScenes();
    }

    pub fn setProject(self: *Store, source: []const u8) !void {
        const generation: project_config.Generation = if (self.godot3) .godot3 else .godot4;
        var project = try project_config.Config.create(self.allocator, source, generation);
        errdefer project.deinit();
        self.invalidate();
        self.project.deinit();
        self.project = project;
    }

    pub fn setScene(self: *Store, uri: []const u8, source: []const u8) !void {
        var metadata = try scene_metadata.Metadata.create(self.allocator, source);
        defer metadata.deinit();
        try self.setSceneMetadata(uri, metadata);
    }

    pub fn setSceneBinary(self: *Store, uri: []const u8, source: []const u8) !void {
        var metadata = try @import("scene_binary.zig").create(self.allocator, source);
        defer metadata.deinit();
        try self.setSceneMetadata(uri, metadata);
    }

    fn setSceneMetadata(self: *Store, uri: []const u8, metadata: scene_metadata.Metadata) !void {
        const root = self.root_uri orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const retained = arena.allocator();
        const owned_uri = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(owned_uri);
        var target: SceneTarget = .{
            .arena = undefined,
            .root = try makeSceneNode(retained, root, uri, metadata.root),
        };
        for (metadata.packed_scenes) |subscene| {
            const packed_uri = try embeddedUri(retained, uri, subscene.id);
            try self.setSceneMetadata(packed_uri, .{ .arena = undefined, .root = subscene.root, .nodes = subscene.nodes });
            try target.packed_scenes.append(retained, packed_uri);
        }
        for (metadata.nodes) |node| {
            const name = node.name.?;
            if (!simpleScenePath(name) or std.mem.indexOfScalar(u8, name, '/') != null) continue;
            const parent = (try normalizeScenePath(retained, node.parent.?)) orelse continue;
            const path = if (parent.len == 0) try retained.dupe(u8, name) else try retained.print("{s}/{s}", .{ parent, name });
            const slot = try target.nodes.getOrPut(retained, path);
            slot.value_ptr.* = if (slot.found_existing) null else try makeSceneNode(retained, root, uri, node);
        }
        try self.scenes.ensureUnusedCapacity(1);
        var embedded_sources = std.StringHashMap([]const u8).init(retained);
        if (std.mem.indexOfScalar(u8, uri, '#') == null) {
            for (metadata.nodes) |node| try collectEmbedded(retained, uri, &embedded_sources, node);
            try collectEmbedded(retained, uri, &embedded_sources, metadata.root);
            for (metadata.packed_scenes) |subscene| {
                try collectEmbedded(retained, uri, &embedded_sources, subscene.root);
                for (subscene.nodes) |node| try collectEmbedded(retained, uri, &embedded_sources, node);
            }
        }
        try target.embedded.ensureTotalCapacity(retained, embedded_sources.count());
        self.invalidateScenes();
        var scripts = embedded_sources.iterator();
        while (scripts.next()) |entry| {
            const units = try std.unicode.utf8ToUtf16LeAlloc(retained, entry.value_ptr.*);
            try self.putFile(self.revision, entry.key_ptr.*, units);
            target.embedded.appendAssumeCapacity(entry.key_ptr.*);
        }
        try self.resource_uids.set(uri, metadata.binary_uid orelse if (metadata.uid) |uid| resource_uid.parse(uid) else null);
        if (self.scenes.fetchRemove(uri)) |removed| {
            var previous = removed;
            for (previous.value.embedded.items) |prior| if (!embedded_sources.contains(prior)) self.removeFile(prior);
            for (previous.value.packed_scenes.items) |prior| {
                var present = false;
                for (target.packed_scenes.items) |current| {
                    if (std.mem.eql(u8, prior, current)) {
                        present = true;
                        break;
                    }
                }
                if (!present) self.removeScene(prior);
            }
            self.allocator.free(previous.key);
            previous.value.arena.deinit();
        }
        target.arena = arena;
        self.scenes.putAssumeCapacity(owned_uri, target);
    }

    fn collectEmbedded(allocator: Allocator, scene: []const u8, sources: *std.StringHashMap([]const u8), node: scene_metadata.Node) Allocator.Error!void {
        const source = node.embedded_source orelse return;
        try sources.put(try embeddedUri(allocator, scene, node.embedded_id.?), source);
    }

    pub fn removeScene(self: *Store, uri: []const u8) void {
        self.removeResourceUid(uri);
        if (self.scenes.fetchRemove(uri)) |removed| {
            var previous = removed;
            for (previous.value.embedded.items) |script| self.removeFile(script);
            for (previous.value.packed_scenes.items) |subscene| self.removeScene(subscene);
            self.allocator.free(previous.key);
            previous.value.arena.deinit();
        }
    }

    fn clearScenes(self: *Store) void {
        var scenes = self.scenes.iterator();
        while (scenes.next()) |entry| {
            for (entry.value_ptr.embedded.items) |script| self.removeFile(script);
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.arena.deinit();
        }
        self.scenes.clearRetainingCapacity();
    }

    pub fn setResourceUid(self: *Store, uri: []const u8, id: ?u64) !void {
        try self.resource_uids.set(uri, id);
        self.invalidateScenes();
    }

    pub fn setResource(self: *Store, uri: []const u8, info: scene_metadata.ResourceHeader) !void {
        const previous = self.resource_types.getPtr(uri);
        const key = if (previous == null) blk: {
            try self.resource_types.ensureUnusedCapacity(1);
            break :blk try self.allocator.dupe(u8, uri);
        } else null;
        errdefer if (key) |owned| self.allocator.free(owned);
        var value: ResourceTarget = .{
            .type_name = try self.allocator.dupe(u8, info.type_name),
            .dependencies = try self.copyResourceDependencies(info.dependencies),
        };
        errdefer self.freeResource(value);
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        var source: ?[]const u16 = null;
        if (info.script) |script| switch (script) {
            .external => |external| value.script = .{ .external = .{ .path = try self.allocator.dupe(u8, external.path), .uid = external.uid } },
            .embedded => |embedded| {
                if (std.unicode.utf8ValidateSlice(embedded.source)) {
                    source = try std.unicode.utf8ToUtf16LeAlloc(scratch.allocator(), embedded.source);
                    value.script = .{ .embedded = try embeddedUri(self.allocator, uri, embedded.id) };
                }
            },
        };
        try self.setResourceUid(uri, if (self.godot3) null else info.uid);
        errdefer self.removeResource(uri);
        if (source) |units| try self.putFile(self.revision, value.script.?.embedded, units);
        if (previous) |slot| {
            if (embeddedResourceUri(slot.*)) |old_uri| {
                const new_uri = embeddedResourceUri(value);
                if (new_uri == null or !std.mem.eql(u8, new_uri.?, old_uri)) self.removeFile(old_uri);
            }
            self.freeResource(slot.*);
            slot.* = value;
        } else {
            self.resource_types.putAssumeCapacity(key.?, value);
        }
    }

    pub fn removeResource(self: *Store, uri: []const u8) void {
        self.removeResourceUid(uri);
        if (self.resource_types.fetchRemove(uri)) |removed| {
            if (embeddedResourceUri(removed.value)) |script_uri| self.removeFile(script_uri);
            self.allocator.free(removed.key);
            self.freeResource(removed.value);
        }
    }

    fn embeddedResourceUri(info: ResourceTarget) ?[]const u8 {
        const script = info.script orelse return null;
        return if (script == .embedded) script.embedded else null;
    }

    fn freeResource(self: *Store, info: ResourceTarget) void {
        self.allocator.free(info.type_name);
        for (info.dependencies) |dependency| self.allocator.free(dependency.path);
        if (info.dependencies.len != 0) self.allocator.free(info.dependencies);
        if (info.script) |script| self.allocator.free(switch (script) {
            .external => |external| external.path,
            .embedded => |uri| uri,
        });
    }

    fn copyResourceDependencies(self: *Store, dependencies: []const scene_metadata.ResourceDependency) Allocator.Error![]scene_metadata.ResourceDependency {
        if (dependencies.len == 0) return &.{};
        const copied = try self.allocator.alloc(scene_metadata.ResourceDependency, dependencies.len);
        var count: usize = 0;
        errdefer {
            for (copied[0..count]) |dependency| self.allocator.free(dependency.path);
            self.allocator.free(copied);
        }
        for (dependencies, 0..) |dependency, index| {
            copied[index] = .{ .path = try self.allocator.dupe(u8, dependency.path), .uid = dependency.uid };
            count = index + 1;
        }
        return copied;
    }

    pub fn resourceDependencies(self: *const Store, uri: []const u8) []const scene_metadata.ResourceDependency {
        return if (self.resource_types.get(uri)) |resource| resource.dependencies else &.{};
    }

    fn clearResourceTypes(self: *Store) void {
        var iterator = self.resource_types.iterator();
        while (iterator.next()) |entry| {
            if (embeddedResourceUri(entry.value_ptr.*)) |script_uri| self.removeFile(script_uri);
            self.allocator.free(entry.key_ptr.*);
            self.freeResource(entry.value_ptr.*);
        }
        self.resource_types.clearRetainingCapacity();
    }

    pub fn removeResourceUid(self: *Store, uri: []const u8) void {
        self.resource_uids.remove(uri);
        self.invalidateScenes();
    }

    pub fn resolveResourceUri(self: *Store, arena: Allocator, document_uri: []const u8, literal: []const u8) ![]const u8 {
        if (std.mem.startsWith(u8, literal, "uid://")) {
            if (self.godot3) return error.InvalidUri;
            const id = resource_uid.parse(literal) orelse return error.InvalidUri;
            return self.resource_uids.resolve(id) orelse error.InvalidUri;
        }
        const end = std.mem.indexOfScalar(u8, document_uri, '#') orelse document_uri.len;
        return sceneResourceUri(arena, self.root_uri orelse return error.InvalidUri, document_uri[0..end], literal);
    }

    fn externalScriptUri(self: *Store, arena: Allocator, uri: []const u8, script: scene_metadata.ScriptReference) Allocator.Error!?[]const u8 {
        const by_uid = if (self.godot3) null else if (script.uid) |id| self.resource_uids.resolve(id) else null;
        return by_uid orelse self.resolveResourceUri(arena, uri, script.path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }

    fn resourceScript(self: *Store, arena: Allocator, uri: []const u8, info: ResourceTarget) Allocator.Error!?Key {
        const script = info.script orelse return null;
        const target_uri = switch (script) {
            .external => |external| try self.externalScriptUri(arena, uri, external) orelse return null,
            .embedded => |embedded| embedded,
        };
        const target = self.files.getPtr(target_uri) orelse return null;
        _ = try self.cachedCatalog();
        return rootClass(target);
    }

    fn cachedCatalog(self: *Store) Allocator.Error!engine_api.Api {
        if (self.catalog_cache == null) self.catalog_cache = try engine_api.load(self.allocator, self.godot3);
        return self.catalog_cache.?.value;
    }

    fn invalidateScenes(self: *Store) void {
        self.resetSceneLinks();
        self.invalidate();
    }

    fn resetSceneLinks(self: *Store) void {
        self.scene_origins.clearRetainingCapacity();
        self.scene_graphs.clearRetainingCapacity();
        _ = self.scene_links.reset(.free_all);
        self.scene_origins_ready = false;
    }

    fn invalidate(self: *Store) void {
        self.classes.clearRetainingCapacity();
        self.autoloads.clearRetainingCapacity();
        self.project_uri = null;
        self.reverse.clearRetainingCapacity();
        self.scripts.clearRetainingCapacity();
        self.resource_literals.clearRetainingCapacity();
        self.native_bases.clearRetainingCapacity();
        _ = self.links.reset(.free_all);
        _ = self.queries.reset(.free_all);
        self.lookup_ready = false;
        self.references_ready = false;
    }

    pub fn put(self: *Store, revision: u64, uri: []const u8, source: []const u16) IndexError!void {
        if (revision <= self.revision) return error.RevisionMismatch;
        try self.putFile(revision, uri, source);
        self.revision = revision;
    }

    fn putFile(self: *Store, revision: u64, uri: []const u8, source: []const u16) IndexError!void {
        const old = self.files.getPtr(uri);
        const old_length = if (old) |file| file.document.source.len else 0;
        const source_units = std.math.add(usize, self.source_units - old_length, source.len) catch return error.CapacityExceeded;
        if (old) |file| {
            if (std.mem.eql(u16, source, file.document.source)) {
                return;
            }
        }
        var document = try documents.Document.create(self.allocator, source, revision);
        errdefer document.arena.deinit();
        const snapshot = try bindings.bindingSnapshot(document.arena.allocator(), &document);
        const written_containers = try containerWrites(self.allocator, document.arena.allocator(), &.{
            .id = if (old) |file| file.id else self.next_id,
            .uri = uri,
            .document = document,
            .snapshot = snapshot,
        });
        if (old) |file| {
            self.invalidate();
            file.document.arena.deinit();
            file.document = document;
            file.snapshot = snapshot;
            file.written_containers = written_containers;
        } else {
            const owned_uri = try self.allocator.dupe(u8, uri);
            errdefer self.allocator.free(owned_uri);
            try self.files.put(owned_uri, .{ .id = self.next_id, .uri = owned_uri, .document = document, .snapshot = snapshot, .written_containers = written_containers });
            self.next_id += 1;
            self.invalidate();
        }
        self.source_units = source_units;
        self.parses += 1;
    }

    pub fn remove(self: *Store, revision: u64, uri: []const u8) IndexError!void {
        if (revision <= self.revision) return error.RevisionMismatch;
        self.removeFile(uri);
        self.revision = revision;
    }

    fn removeFile(self: *Store, uri: []const u8) void {
        if (self.files.fetchRemove(uri)) |removed| {
            self.invalidate();
            var file = removed.value;
            self.source_units -= file.document.source.len;
            file.document.arena.deinit();
            self.allocator.free(removed.key);
        }
    }

    pub fn clear(self: *Store, revision: u64) IndexError!void {
        if (revision <= self.revision) return error.RevisionMismatch;
        const allocator = self.allocator;
        const root = self.root_uri;
        const project = self.project;
        const godot3 = self.godot3;
        self.root_uri = null;
        self.project = project_config.Config.init(allocator);
        self.deinit();
        self.* = Store.init(allocator);
        self.root_uri = root;
        self.project = project;
        self.godot3 = godot3;
        self.revision = revision;
    }

    fn fileFor(self: *Store, id: u32) ?*File {
        var iterator = self.files.valueIterator();
        while (iterator.next()) |file| if (file.id == id) return file;
        return null;
    }

    fn text(file: *const File, index: usize) []const u16 {
        const token = file.snapshot.tokens[index];
        return file.document.source[@min(token.start, file.document.source.len)..@min(token.end, file.document.source.len)];
    }

    fn is(file: *const File, index: usize, ascii: []const u8) bool {
        if (index >= file.snapshot.tokens.len) return false;
        const value = text(file, index);
        if (value.len != ascii.len) return false;
        for (value, ascii) |unit, byte| if (unit != byte) return false;
        return true;
    }

    /// Index of the token that begins exactly at `start`. Tokens are sorted by
    /// position, so a receiver recorded by source bounds maps back to its
    /// tokens without a linear scan.
    fn tokenAt(file: *const File, start: usize) ?usize {
        const tokens = file.snapshot.tokens;
        var low: usize = 0;
        var high: usize = tokens.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (tokens[middle].start < start) low = middle + 1 else high = middle;
        }
        if (low >= tokens.len or tokens[low].start != start) return null;
        return low;
    }

    fn namedClass(self: *Store, name: []const u16) ?Key {
        return self.classes.get(std.mem.sliceAsBytes(name)) orelse null;
    }

    fn globalBinding(self: *Store, name: []const u16) ?Key {
        const bytes = std.mem.sliceAsBytes(name);
        if (self.autoloads.get(bytes)) |autoload| {
            if (self.classes.contains(bytes)) return null;
            return autoload.declaration;
        }
        return self.namedClass(name);
    }

    fn globalOwner(self: *Store, name: []const u16) ?Key {
        const bytes = std.mem.sliceAsBytes(name);
        if (self.autoloads.get(bytes)) |autoload| {
            if (self.classes.contains(bytes)) return null;
            return autoload.owner;
        }
        return self.namedClass(name);
    }

    fn rootClass(file: *const File) Key {
        for (file.document.symbols) |symbol| {
            if (symbol.parent == null and std.mem.eql(u8, symbol.kind, "class_name"))
                return .{ .file = file.id, .offset = symbol.name_offset };
        }
        return .{ .file = file.id, .offset = std.math.maxInt(usize) };
    }

    fn findDeclaration(declarations: []const parser.Declaration, offset: usize) ?parser.Declaration {
        var current = declarations;
        while (true) {
            var nested: ?[]const parser.Declaration = null;
            for (current) |declaration| {
                if (declaration.name_offset == offset) return declaration;
                if (declaration.kind == .class and declaration.range.start.offset <= offset and offset < declaration.range.end.offset) {
                    nested = declaration.declarations;
                    break;
                }
            }
            current = nested orelse return null;
        }
    }

    test "nested declaration lookup is iterative beyond one thousand classes" {
        const allocator = std.testing.allocator;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var source: std.ArrayList(u16) = .empty;
        for (0..1100) |level| {
            try source.appendNTimes(scratch, '\t', level);
            const header = try std.fmt.allocPrint(scratch, "class Nested{d}:\n", .{level});
            try source.appendSlice(scratch, try std.unicode.utf8ToUtf16LeAlloc(scratch, header));
        }
        const source_start = source.items.len;
        try source.appendNTimes(scratch, '\t', 1100);
        try source.appendSlice(scratch, std.unicode.utf8ToUtf16LeStringLiteral("var marker: int\n"));
        const parsed = try parser.parse(scratch, source.items);
        const declaration = findDeclaration(parsed.script.declarations, source_start + 1100 + 4) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(parser.Kind.variable, declaration.kind);
        try std.testing.expectEqualStrings("marker", try std.unicode.utf16LeToUtf8Alloc(scratch, declaration.name.?));
    }

    const ClassScope = struct { symbol: ?usize };
    const MemberLookup = union(enum) {
        missing,
        ambiguous,
        found: usize,
    };

    fn classScope(file: *const File, owner: Key) ?ClassScope {
        if (std.meta.eql(rootClass(file), owner)) return .{ .symbol = null };
        for (file.document.symbols, 0..) |symbol, index| {
            if (symbol.name_offset == owner.offset and std.mem.eql(u8, symbol.kind, "class")) return .{ .symbol = index };
        }
        var inner: ?usize = null;
        for (file.document.symbols, 0..) |symbol, index| {
            if (symbol.parent == null or !std.mem.eql(u8, symbol.kind, "class")) continue;
            if (symbol.name_offset != owner.offset) continue;
            if (inner != null) return null;
            inner = index;
        }
        if (inner) |index| return .{ .symbol = index };
        return null;
    }

    fn directMember(file: *const File, scope: ClassScope, name: []const u16) MemberLookup {
        var found: MemberLookup = .missing;
        for (file.document.symbols, 0..) |symbol, index| {
            if (symbol.parent != scope.symbol or std.mem.eql(u8, symbol.kind, "class_name")) continue;
            if (!std.mem.eql(u16, symbol.name, name)) continue;
            if (found == .found) return .ambiguous;
            found = .{ .found = index };
        }
        return found;
    }

    fn lexicalMember(file: *const File, scope: ClassScope, name: []const u16) MemberLookup {
        var current = scope;
        while (true) {
            const match = directMember(file, current, name);
            if (match != .missing) return match;
            const index = current.symbol orelse return .missing;
            current = .{ .symbol = file.document.symbols[index].parent };
        }
    }

    fn enclosingClass(file: *const File, offset: usize) Key {
        var result = rootClass(file);
        var result_start: usize = 0;
        var result_end: usize = std.math.maxInt(usize);
        for (file.document.symbols) |symbol| {
            if (!std.mem.eql(u8, symbol.kind, "class") or symbol.range.start.offset > offset or offset >= symbol.range.end.offset) continue;
            const start = symbol.range.start.offset;
            const end = symbol.range.end.offset;
            if (start > result_start or (start == result_start and end < result_end)) {
                result = .{ .file = file.id, .offset = symbol.name_offset };
                result_start = start;
                result_end = end;
            }
        }
        return result;
    }

    fn nestedClassChain(self: *Store, initial: Key, chain: *std.mem.SplitIterator(u16, .scalar)) ?Key {
        const file = self.fileFor(initial.file) orelse return null;
        var owner = initial;
        while (chain.next()) |part| {
            const scope = classScope(file, owner) orelse return null;
            const match = directMember(file, scope, part);
            if (match != .found) return null;
            const symbol = file.document.symbols[match.found];
            if (!std.mem.eql(u8, symbol.kind, "class")) return null;
            owner = .{ .file = file.id, .offset = symbol.name_offset };
        }
        return owner;
    }

    fn baseSpec(file: *const File, scope: ClassScope) ?struct { name: []const u16, start: usize } {
        if (scope.symbol) |index| {
            const symbol = file.document.symbols[index];
            const declaration = findDeclaration(file.document.parsed.script.declarations, symbol.name_offset) orelse return null;
            return .{ .name = declaration.extends_name orelse return null, .start = symbol.name_offset };
        }
        for (file.document.parsed.script.declarations) |declaration| {
            if (declaration.kind == .extends) return .{ .name = declaration.name orelse return null, .start = declaration.range.start.offset };
        }
        return null;
    }

    fn baseClass(self: *Store, file: *const File, scope: ClassScope) ?Key {
        const spec = baseSpec(file, scope) orelse return null;
        if (spec.name.len == 0) return null;
        if (spec.name[0] == '"' or spec.name[0] == '\'') {
            for (file.snapshot.tokens) |token| {
                if (token.start <= spec.start) continue;
                if (token.kind == .newline) break;
                if (token.kind != .string) continue;
                const base = self.scripts.get(.{ .file = file.id, .offset = token.start }) orelse return null;
                const path_len = token.end - token.start;
                if (spec.name.len == path_len) return base;
                if (spec.name.len < path_len or spec.name[path_len] != '.') return null;
                var chain = std.mem.splitScalar(u16, spec.name[path_len + 1 ..], '.');
                return self.nestedClassChain(base, &chain);
            }
            return null;
        }
        var chain = std.mem.splitScalar(u16, spec.name, '.');
        const first = chain.next() orelse return null;
        const match = lexicalMember(file, scope, first);
        if (match != .missing) {
            if (match != .found or scope.symbol == match.found) return null;
            const base = file.document.symbols[match.found];
            if (!std.mem.eql(u8, base.kind, "class")) return null;
            return self.nestedClassChain(.{ .file = file.id, .offset = base.name_offset }, &chain);
        }
        if (self.namedClass(first)) |base| return self.nestedClassChain(base, &chain);
        return null;
    }

    fn member(self: *Store, owner: Key, name: []const u16, depth: usize) ?Key {
        const limit = self.resolutionDepth();
        var current = owner;
        var steps = depth;
        while (steps < limit) : (steps += 1) {
            const file = self.fileFor(current.file) orelse return null;
            const scope = classScope(file, current) orelse return null;
            switch (directMember(file, scope, name)) {
                .ambiguous => return null,
                .found => |index| return .{ .file = file.id, .offset = file.document.symbols[index].name_offset },
                .missing => {},
            }
            current = self.baseClass(file, scope) orelse return null;
        }
        return null;
    }

    fn resolve(self: *Store, file: *const File, index: usize) ?Key {
        const token = file.snapshot.tokens[index];
        if (token.kind != .identifier) return null;
        if (receiver_expression.isNodePathSegment(file.document.source, file.snapshot.tokens, index)) return null;
        if (index > 0 and is(file, index - 1, ".")) {
            if (self.memberOwner(file, index - 1) catch null) |owner| return self.member(owner, text(file, index), 0);
            if (!self.godot3 and index >= 2 and is(file, index - 2, "super")) return null;
        }
        if (file.snapshot.declarations[index]) |offset| return .{ .file = file.id, .offset = offset };
        if (index > 0 and is(file, index - 1, ".")) return null;
        if (self.globalBinding(text(file, index))) |key| return key;
        const scope = classScope(file, enclosingClass(file, token.start)) orelse return null;
        return self.member(self.baseClass(file, scope) orelse return null, text(file, index), 0);
    }

    fn memberOwner(self: *Store, file: *const File, dot: usize) Allocator.Error!?Key {
        var tree = try receiver_expression.endingAt(self.allocator, file.document.source, file.snapshot.tokens, dot) orelse return null;
        defer tree.deinit();
        return ((try self.expressionValue(file, &tree, tree.root, null, 0)) orelse return null).script;
    }

    fn returnTypeToken(allocator: Allocator, file: *const File, declaration: parser.Declaration) ?usize {
        _ = declaration.return_type orelse return null;
        const offset = declaration.name_offset orelse return null;
        for (file.snapshot.tokens, 0..) |token, index| {
            if (token.start <= offset or token.start >= declaration.range.end.offset) continue;
            if (!is(file, index, "->") or index + 1 >= file.snapshot.tokens.len) continue;
            const annotation = typeAnnotation(allocator, file, index + 1) orelse return null;
            return if (is(file, annotation.end, ":")) index + 1 else null;
        }
        return null;
    }

    fn scriptMemberValue(self: *Store, target: Key, api: ?engine_api.Api, depth: usize, pending: ?*?BindingCall) Allocator.Error!?Value {
        if (depth >= self.resolutionDepth()) return null;
        const file = self.fileFor(target.file) orelse return null;
        const declaration = findDeclaration(file.document.parsed.script.declarations, target.offset) orelse return null;
        if (declaration.kind == .class) return self.valueForScript(target, api, depth + 1);
        if (declaration.kind != .variable and declaration.kind != .constant) return null;
        for (file.snapshot.tokens, 0..) |token, index| {
            if (token.start == target.offset) return try self.valueReceiver(file, index, api, depth + 1, pending);
        }
        return null;
    }

    pub fn completions(self: *Store, uri: []const u8, offset: usize) IndexError![]const bindings.Completion {
        const file = self.files.getPtr(uri) orelse return error.MissingDocument;
        if (offset > file.document.source.len) return error.InvalidEdit;
        try self.ensureLookup();
        _ = self.queries.reset(.free_all);
        var owner: ?Key = null;
        var member_access = false;
        for (file.snapshot.tokens, 0..) |token, index| {
            if (is(file, index, ".") and token.end == offset) {
                member_access = true;
                owner = self.memberOwner(file, index) catch null;
                break;
            }
            if (token.kind == .identifier and token.start <= offset and offset <= token.end and index > 0 and is(file, index - 1, ".")) {
                member_access = true;
                owner = self.memberOwner(file, index - 1) catch null;
                break;
            }
        }
        var results: std.ArrayList(bindings.Completion) = .empty;
        var seen = std.StringHashMap(void).init(self.queries.allocator());
        if (!member_access) {
            var iterator = self.classes.iterator();
            while (iterator.next()) |entry| {
                if (self.autoloads.contains(entry.key_ptr.*)) continue;
                const key = entry.value_ptr.* orelse continue;
                const declaring = self.fileFor(key.file).?;
                for (declaring.document.symbols) |symbol| {
                    if (symbol.name_offset == key.offset) try results.append(self.queries.allocator(), .{ .name = symbol.name, .detail = symbol.detail, .kind = symbol.kind, .declaration_offset = symbol.name_offset, .declaration_uri = declaring.uri });
                }
            }
            var autoloads = self.autoloads.iterator();
            while (autoloads.next()) |entry| {
                if (self.classes.contains(entry.key_ptr.*)) continue;
                const autoload = self.project.autoloads[entry.value_ptr.declaration.offset];
                try results.append(self.queries.allocator(), .{ .name = autoload.name, .detail = autoload.detail, .kind = "constant" });
            }
            owner = self.baseClass(file, classScope(file, enclosingClass(file, offset)) orelse return results.items);
        }
        var depth: usize = 0;
        while (owner) |key| : (depth += 1) {
            if (depth >= self.resolutionDepth()) break;
            const declaring = self.fileFor(key.file) orelse break;
            const scope = classScope(declaring, key) orelse break;
            for (declaring.document.symbols) |symbol| {
                if (symbol.parent != scope.symbol or std.mem.eql(u8, symbol.kind, "class_name")) continue;
                const name = std.mem.sliceAsBytes(symbol.name);
                if (seen.contains(name)) continue;
                try seen.put(name, {});
                try results.append(self.queries.allocator(), .{ .name = symbol.name, .detail = symbol.detail, .kind = symbol.kind, .declaration_offset = symbol.name_offset, .declaration_uri = declaring.uri });
            }
            owner = self.baseClass(declaring, scope);
        }
        return results.items;
    }

    fn location(file: *const File, index: usize) Location {
        const token = file.snapshot.tokens[index];
        return .{ .uri = file.uri, .range = .{
            .start = .{ .offset = token.start, .line = token.line, .character = token.character },
            .end = .{ .offset = token.end, .line = token.line, .character = token.character + token.end - token.start },
        } };
    }

    fn resourceDefinition(self: *Store, file: *const File, index: usize) Allocator.Error!?Location {
        if (index < 2 or !is(file, index - 1, "(") or
            (!is(file, index - 2, "preload") and !is(file, index - 2, "load")) or
            file.snapshot.declarations[index - 2] != null or
            (index > 2 and is(file, index - 3, ".")) or
            !is(file, index + 1, ")"))
        {
            return null;
        }
        const token = file.snapshot.tokens[index];
        if (token.kind != .string or token.end > file.document.source.len or token.end <= token.start + 2) return null;
        const literal = file.document.source[token.start..token.end];
        if ((literal[0] != '"' and literal[0] != '\'') or literal[literal.len - 1] != literal[0] or
            std.mem.indexOfAny(u16, literal, &.{ '\\', '\r', '\n' }) != null)
        {
            return null;
        }
        const allocator = self.queries.allocator();
        const path = std.unicode.utf16LeToUtf8Alloc(allocator, literal[1 .. literal.len - 1]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const uri = self.resolveResourceUri(allocator, file.uri, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (!self.scenes.contains(uri) and !self.resource_types.contains(uri)) return null;
        return .{ .uri = uri, .range = .{ .start = .{ .offset = 0, .line = 0, .character = 0 }, .end = .{ .offset = 0, .line = 0, .character = 0 } } };
    }

    fn ensureLookup(self: *Store) Allocator.Error!void {
        if (self.lookup_ready) return;
        errdefer self.invalidate();
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        var iterator = self.files.valueIterator();
        while (iterator.next()) |file| {
            if (self.root_uri != null) {
                for (file.snapshot.tokens, 0..) |token, index| {
                    if (token.kind != .string or token.end > file.document.source.len or token.end <= token.start + 2) continue;
                    const literal = file.document.source[token.start..token.end];
                    if ((literal[0] != '"' and literal[0] != '\'') or literal[literal.len - 1] != literal[0]) continue;
                    if (std.mem.indexOfAny(u16, literal, &.{ '\\', '\r', '\n' }) != null) continue;
                    _ = scratch.reset(.retain_capacity);
                    var value = std.unicode.utf16LeToUtf8Alloc(scratch.allocator(), literal[1 .. literal.len - 1]) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        continue;
                    };
                    const standalone_call = index >= 2 and is(file, index - 1, "(") and is(file, index + 1, ")") and
                        (index == 2 or !is(file, index - 3, "."));
                    const runtime_load = standalone_call and is(file, index - 2, "load") and file.snapshot.declarations[index - 2] == null;
                    if (runtime_load and !std.mem.startsWith(u8, value, "res://") and !std.mem.startsWith(u8, value, "uid://")) {
                        value = try scratch.allocator().print("res://{s}", .{value});
                    }
                    const uri = self.resolveResourceUri(scratch.allocator(), file.uri, value) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        continue;
                    };
                    const key: Key = .{ .file = file.id, .offset = token.start };
                    if (self.files.getPtr(uri)) |target| {
                        try self.scripts.put(key, rootClass(target));
                    } else if (standalone_call and (runtime_load or is(file, index - 2, "preload"))) {
                        const info = self.resource_types.get(uri) orelse if (self.scenes.contains(uri)) ResourceTarget{ .type_name = "PackedScene" } else continue;
                        const script = try self.resourceScript(scratch.allocator(), uri, info);
                        try self.resource_literals.put(key, .{ .type_name = info.type_name, .script = script });
                    }
                }
            }
            for (file.document.symbols) |symbol| {
                if (symbol.parent != null or !std.mem.eql(u8, symbol.kind, "class_name")) continue;
                const entry = try self.classes.getOrPut(std.mem.sliceAsBytes(symbol.name));
                entry.value_ptr.* = if (entry.found_existing) null else .{ .file = file.id, .offset = symbol.name_offset };
            }
        }
        try self.ensureSceneOrigins();
        if (self.root_uri) |root| {
            const path = workspace_io.filePath(self.links.allocator(), root) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (path) |root_path| {
                self.project_uri = try workspace_io.fileUri(self.links.allocator(), try std.fs.path.join(self.links.allocator(), &.{ root_path, "project.godot" }));
                for (self.project.autoloads, 0..) |autoload, entry_index| {
                    if (!autoload.singleton or (!std.mem.startsWith(u8, autoload.path, "res://") and !std.mem.startsWith(u8, autoload.path, "uid://"))) continue;
                    const uri = self.resolveResourceUri(self.links.allocator(), self.project_uri.?, autoload.path) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        continue;
                    };
                    const target = self.files.getPtr(uri);
                    var owner: ?Key = if (target) |script| rootClass(script) else null;
                    const scene = if (self.scene_graphs.get(uri) orelse null) |graph| graph.get("") orelse null else null;
                    if (owner == null) if (scene) |node| if (self.sceneScript(node)) |script| {
                        owner = rootClass(script);
                    };
                    try self.autoloads.put(std.mem.sliceAsBytes(autoload.name), .{
                        .declaration = .{ .file = 0, .offset = entry_index },
                        .owner = owner,
                        .native_type = if (scene) |node| node.native_type else null,
                    });
                }
            }
        }
        self.lookup_ready = true;
    }

    fn ensureReferences(self: *Store) Allocator.Error!void {
        if (self.references_ready) return;
        try self.ensureLookup();
        errdefer self.invalidate();
        var iterator = self.files.valueIterator();
        while (iterator.next()) |file| {
            for (0..file.snapshot.tokens.len) |index| {
                const target = self.resolve(file, index) orelse continue;
                const entry = try self.reverse.getOrPut(target);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(self.links.allocator(), location(file, index));
            }
        }
        self.references_ready = true;
        self.link_builds += 1;
    }

    fn sceneUri(self: *Store, uid: ?u64, fallback: ?[]const u8) ?[]const u8 {
        if (!self.godot3) if (uid) |id| if (self.resource_uids.resolve(id)) |uri| return uri;
        return fallback;
    }

    fn sceneScript(self: *Store, node: SceneNode) ?*const File {
        return self.files.getPtr(self.sceneUri(node.script_uid, node.script_uri) orelse return null);
    }

    fn ensureSceneOrigins(self: *Store) Allocator.Error!void {
        if (self.scene_origins_ready) return;
        errdefer self.resetSceneLinks();
        var scenes = self.scenes.iterator();
        while (scenes.next()) |scene| {
            const uri = scene.key_ptr.*;
            if (std.mem.indexOfScalar(u8, uri, '#') != null) continue;
            const graph = (try self.sceneGraph(uri, 0)) orelse continue;
            var nodes = graph.iterator();
            while (nodes.next()) |entry| {
                if (entry.value_ptr.*) |node| try self.recordSceneOrigin(uri, entry.key_ptr.*, node);
            }
        }
        self.scene_origins_ready = true;
    }

    fn recordSceneOrigin(self: *Store, uri: []const u8, path: []const u8, node: SceneNode) Allocator.Error!void {
        const script_uri = self.sceneUri(node.script_uid, node.script_uri) orelse return;
        const slot = try self.scene_origins.getOrPut(script_uri);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(self.scene_links.allocator(), .{ .scene = uri, .path = path });
    }

    fn sceneGraph(self: *Store, uri: []const u8, depth: usize) Allocator.Error!?SceneNodes {
        if (self.scene_graphs.get(uri)) |graph| return graph;
        if (depth >= self.resolutionDepth()) return null;
        const Frame = struct {
            uri: []const u8,
            depth: usize,
            dependencies: []const []const u8,
            next: usize = 0,
        };
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var frames: std.ArrayList(Frame) = .empty;
        defer frames.deinit(scratch);

        const root_scene = self.scenes.getPtr(uri) orelse return null;
        try self.scene_graphs.put(uri, null);
        try frames.append(scratch, .{
            .uri = uri,
            .depth = depth,
            .dependencies = try self.sceneDependencies(scratch, root_scene),
        });
        while (frames.items.len != 0) {
            const frame_index = frames.items.len - 1;
            if (frames.items[frame_index].next < frames.items[frame_index].dependencies.len) {
                const dependency = frames.items[frame_index].dependencies[frames.items[frame_index].next];
                const dependency_depth = frames.items[frame_index].depth + 1;
                frames.items[frame_index].next += 1;
                if (self.scene_graphs.contains(dependency) or dependency_depth >= self.resolutionDepth()) continue;
                const dependency_scene = self.scenes.getPtr(dependency) orelse continue;
                try self.scene_graphs.put(dependency, null);
                try frames.append(scratch, .{
                    .uri = dependency,
                    .depth = dependency_depth,
                    .dependencies = try self.sceneDependencies(scratch, dependency_scene),
                });
                continue;
            }

            const completed = frames.pop().?;
            const scene = self.scenes.getPtr(completed.uri) orelse continue;
            const graph = try self.buildSceneGraph(scene);
            self.scene_graphs.getPtr(completed.uri).?.* = graph;
        }
        return self.scene_graphs.get(uri) orelse null;
    }

    fn sceneDependencies(self: *Store, allocator: Allocator, scene: *const SceneTarget) Allocator.Error![]const []const u8 {
        var dependencies: std.ArrayList([]const u8) = .empty;
        try self.appendSceneDependency(&dependencies, allocator, scene.root);
        var nodes = scene.nodes.iterator();
        while (nodes.next()) |entry| {
            if (entry.value_ptr.*) |node| try self.appendSceneDependency(&dependencies, allocator, node);
        }
        return try dependencies.toOwnedSlice(allocator);
    }

    fn appendSceneDependency(self: *Store, dependencies: *std.ArrayList([]const u8), allocator: Allocator, node: SceneNode) Allocator.Error!void {
        const uri = self.sceneUri(node.base_uid, node.base_uri) orelse return;
        try dependencies.append(allocator, uri);
    }

    fn buildSceneGraph(self: *Store, scene: *const SceneTarget) Allocator.Error!SceneNodes {
        var graph: SceneNodes = .empty;
        try self.copySceneBranch(&graph, "", scene.root);
        try self.overlaySceneNode(&graph, "", scene.root);
        var nodes = scene.nodes.iterator();
        while (nodes.next()) |entry| {
            const path = entry.key_ptr.*;
            const node = entry.value_ptr.* orelse continue;
            if (node.base_uri != null or node.base_uid != null) try self.copySceneBranch(&graph, path, node);
        }
        nodes = scene.nodes.iterator();
        while (nodes.next()) |entry| {
            const path = entry.key_ptr.*;
            if (entry.value_ptr.*) |node| {
                try self.overlaySceneNode(&graph, path, node);
            } else try graph.put(self.scene_links.allocator(), path, null);
        }
        return graph;
    }

    fn copySceneBranch(self: *Store, graph: *SceneNodes, path: []const u8, node: SceneNode) Allocator.Error!void {
        const uri = self.sceneUri(node.base_uid, node.base_uri) orelse return;
        const base = (self.scene_graphs.get(uri) orelse null) orelse return;
        const arena = self.scene_links.allocator();
        var children = base.iterator();
        while (children.next()) |entry| {
            const child_path = entry.key_ptr.*;
            var child = entry.value_ptr.*;
            if (child) |*value| if (value.owner) |owner| {
                value.owner = try sceneJoin(arena, path, owner);
            };
            try graph.put(arena, try sceneJoin(arena, path, child_path), child);
        }
    }

    fn overlaySceneNode(self: *Store, graph: *SceneNodes, path: []const u8, node: SceneNode) Allocator.Error!void {
        var effective = node;
        const previous = graph.get(path) orelse null;
        if (previous) |prior| {
            if (!node.overrides_script) {
                effective.script_uri = prior.script_uri;
                effective.script_uid = prior.script_uid;
            }
            effective.native_type = node.native_type orelse prior.native_type;
            effective.owner = node.owner orelse prior.owner;
            effective.unique_in_owner = node.unique_in_owner orelse prior.unique_in_owner;
        }
        if (path.len != 0 and effective.owner == null) effective.owner = "";
        try graph.put(self.scene_links.allocator(), path, effective);
    }

    fn sceneUnique(graph: SceneNodes, owner: []const u8, name: []const u8) ?[]const u8 {
        var found: ?[]const u8 = null;
        var nodes = graph.iterator();
        while (nodes.next()) |entry| {
            const node = entry.value_ptr.* orelse continue;
            if (node.unique_in_owner != true or !std.mem.eql(u8, node.owner orelse continue, owner)) continue;
            const path = entry.key_ptr.*;
            if (!std.mem.eql(u8, sceneName(path), name)) continue;
            if (found != null) return null;
            found = path;
        }
        return found;
    }

    fn sceneName(path: []const u8) []const u8 {
        return if (std.mem.lastIndexOfScalar(u8, path, '/')) |end| path[end + 1 ..] else path;
    }

    fn sceneParent(path: []const u8) []const u8 {
        return if (std.mem.lastIndexOfScalar(u8, path, '/')) |end| path[0..end] else "";
    }

    fn followScenePath(allocator: Allocator, graph: SceneNodes, from: []const u8, path: []const u8) Allocator.Error!?[]const u8 {
        if (path.len == 0 or path[0] == '/' or std.mem.indexOfAny(u8, path, ":\\\x00\r\n") != null) return null;
        var buffer: std.ArrayList(u8) = .empty;
        errdefer buffer.deinit(allocator);
        try buffer.appendSlice(allocator, from);
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| {
            const current_path = buffer.items;
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                if (buffer.items.len == 0) return null;
                buffer.shrinkRetainingCapacity(sceneParent(current_path).len);
            } else if (part[0] == '%') {
                const node = (graph.get(current_path) orelse return null) orelse return null;
                const found = sceneUnique(graph, current_path, part[1..]) orelse if (node.owner) |owner| sceneUnique(graph, owner, part[1..]) orelse return null else return null;
                buffer.clearRetainingCapacity();
                try buffer.appendSlice(allocator, found);
            } else {
                if (buffer.items.len != 0) try buffer.append(allocator, '/');
                try buffer.appendSlice(allocator, part);
            }
            const reached = (graph.get(buffer.items) orelse null) orelse return null;
            if (reached.instance and reached.base_uri == null and reached.base_uid == null) return null;
        }
        return buffer.items;
    }

    fn scenePathValue(self: *Store, file: *const File, start: usize, units: []const u16, api: ?engine_api.Api) !?Value {
        if (!std.meta.eql(enclosingClass(file, start), rootClass(file))) return null;
        if (units.len == 0) return null;
        const autoload_prefix = std.unicode.utf8ToUtf16LeStringLiteral("/root/");
        if (std.mem.startsWith(u16, units, autoload_prefix)) {
            const autoload = self.autoloads.get(std.mem.sliceAsBytes(units[autoload_prefix.len..])) orelse return null;
            var value = if (autoload.owner) |owner| self.valueForScript(owner, api, 0) else Value{};
            if (api) |catalog| {
                if (autoload.native_type) |name| if (engine_api.findClass(catalog, name)) |class| {
                    value.native = class.name;
                };
            }
            return value;
        }
        const origins = self.scene_origins.get(file.uri) orelse return null;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const allocator = scratch.allocator();
        const dynamic = try self.analyzeDynamicScene(allocator, file, start);
        const path = std.unicode.utf16LeToUtf8Alloc(allocator, units) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        var common: ?Value = null;
        for (origins.items) |origin| {
            const base = (self.scene_graphs.get(origin.scene) orelse null) orelse return null;
            const graph = (try self.dynamicSceneGraph(allocator, origin, base, dynamic, api)) orelse {
                if (!dynamic.touched and dynamic.complete) return null;
                common = .{ .native = "Node" };
                continue;
            };
            const target = (try followScenePath(allocator, graph, origin.path, path)) orelse {
                if (!dynamic.touched and dynamic.complete) return null;
                common = .{ .native = "Node" };
                continue;
            };
            const node = (graph.get(target) orelse null) orelse {
                if (!dynamic.touched and dynamic.complete) return null;
                common = .{ .native = "Node" };
                continue;
            };
            const native = if (api) |catalog| if (node.native_type) |name| engine_api.findClass(catalog, name) else null else null;
            const value: Value = .{ .script = if (self.sceneScript(node)) |script| rootClass(script) else null, .native = if (native) |class| class.name else null };
            if (common) |previous| {
                common = .{
                    .script = if (std.meta.eql(previous.script, value.script)) previous.script else null,
                    .native = if (optionalTextEqual(previous.native, value.native)) previous.native else if ((std.mem.eql(u8, previous.native orelse "", "Node") or std.mem.eql(u8, value.native orelse "", "Node"))) "Node" else null,
                };
            } else common = value;
        }
        return common;
    }

    const DynamicSceneScope = struct {
        store: *Store,
        /// Workspace root of the queried file; inherited helpers must live
        /// inside it.
        root: []const u8,
        allocator: Allocator,

        fn files(context: *const anyopaque, id: u32) ?scene_dynamic.FileData {
            const scope: *const DynamicSceneScope = @ptrCast(@alignCast(context));
            const file = scope.store.fileFor(id) orelse return null;
            return .{ .source = file.document.source, .tokens = file.snapshot.tokens };
        }

        /// Resolves a helper call to the top-level `func` token of its most
        /// derived declaration, which may live in an inherited script.
        fn helper(context: *const anyopaque, call: scene_dynamic.Origin) ?scene_dynamic.Origin {
            const scope: *const DynamicSceneScope = @ptrCast(@alignCast(context));
            const caller = scope.store.fileFor(call.file) orelse return null;
            if (call.index >= caller.snapshot.tokens.len) return null;
            const target = scope.store.resolve(caller, call.index) orelse return null;
            const file = scope.store.fileFor(target.file) orelse return null;
            // A helper outside the queried file's project tree is not indexed
            // workspace code; following it would read arbitrary local scripts.
            if (scope.root.len != 0) _ = workspace_io.relativeScript(scope.allocator, scope.root, file.uri) catch return null;
            for (file.snapshot.tokens, 0..) |token, index| {
                if (token.start != target.offset) continue;
                if (index == 0 or !is(file, index - 1, "func")) return null;
                if (index >= 2 and file.snapshot.tokens[index - 2].line == token.line) return null;
                return .{ .file = file.id, .index = index - 1 };
            }
            return null;
        }
    };

    fn analyzeDynamicScene(self: *Store, allocator: Allocator, file: *const File, offset: usize) Allocator.Error!scene_dynamic.Analysis {
        const scope = DynamicSceneScope{ .store = self, .root = self.root_uri orelse "", .allocator = allocator };
        const files = scene_dynamic.FileSet{
            .context = &scope,
            .get = DynamicSceneScope.files,
            .budget = @max(self.source_units, 1),
            .godot3 = self.godot3,
            .rest_parameter = !self.godot3,
        };
        return scene_dynamic.analyze(allocator, file.id, file.document.source, file.snapshot.tokens, offset, .{ .context = &scope, .files = files, .find = DynamicSceneScope.helper });
    }

    /// Resolves `preload("res://child.tscn").instantiate()` (Godot 4) or
    /// `.instance()` (Godot 3) to the instantiated scene root. Static
    /// `load("res://child.tscn")` is accepted the same way; computed paths stay
    /// unproven.
    fn sceneConstructorValue(self: *Store, file: *const File, tree: *const receiver_expression.Tree, base: receiver_expression.Node, catalog: ?engine_api.Api) Allocator.Error!?Value {
        if (base.value != .call) return null;
        if ((!is(file, base.start, "preload") and !is(file, base.start, "load")) or base.end != base.start + 4 or tree.nodes.items[base.value.call].value != .name or self.resolve(file, base.start) != null) return null;
        const token = file.snapshot.tokens[base.start + 2];
        if (token.kind != .string or token.end <= token.start + 2 or token.end > file.document.source.len) return null;
        const literal = file.document.source[token.start..token.end];
        if ((literal[0] != '"' and literal[0] != '\'') or literal[literal.len - 1] != literal[0]) return null;
        if (std.mem.indexOfAny(u16, literal, &.{ '\r', '\n' }) != null) return null;
        const path_units = (try self.decodeScenePath(literal)) orelse return null;
        defer self.allocator.free(path_units);
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const allocator = scratch.allocator();
        const path = std.unicode.utf16LeToUtf8Alloc(allocator, path_units) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const uri = self.resolveResourceUri(allocator, file.uri, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const graph = (try self.sceneGraph(uri, 0)) orelse return null;
        const node = (graph.get("") orelse null) orelse return null;
        if (self.sceneScript(node)) |script| return self.valueForScript(rootClass(script), catalog, 1);
        const native = node.native_type orelse return null;
        const class = engine_api.findClass(catalog orelse return null, native) orelse return null;
        return .{ .native = class.name };
    }

    fn dynamicSceneConstructor(self: *Store, file: *const File, bounds: receiver_expression.Bounds, catalog: engine_api.Api) Allocator.Error!?Value {
        var tree = try receiver_expression.between(self.allocator, file.document.source, file.snapshot.tokens, bounds) orelse return null;
        defer tree.deinit();
        const root = tree.nodes.items[tree.root].value;
        if (root != .call) return null;
        const callee = tree.nodes.items[root.call].value;
        if (callee != .member) return null;
        const constructs_script = is(file, callee.member.name, "new");
        const scene_method = if (self.godot3) "instance" else "instantiate";
        if (!constructs_script and !is(file, callee.member.name, scene_method)) return null;
        const base = tree.nodes.items[callee.member.base];
        if (!constructs_script) return self.sceneConstructorValue(file, &tree, base, catalog);
        const value = switch (base.value) {
            .name, .member => value: {
                if (is(file, base.start, "self") or is(file, base.start, "super")) return null;
                if (typeNameEnd(file, base.start, base.end) != base.end) return null;
                break :value (try self.resolveTypeName(file, base.start, base.end, catalog, 1)) orelse return null;
            },
            .call => |index| value: {
                if (!is(file, base.start, "preload") or base.end != base.start + 4 or tree.nodes.items[index].value != .name or self.resolve(file, base.start) != null) return null;
                const owner = self.scripts.get(.{ .file = file.id, .offset = file.snapshot.tokens[base.start + 2].start }) orelse return null;
                break :value self.valueForScript(owner, catalog, 1);
            },
            else => return null,
        };
        if (value.script) |script| {
            const declaring = self.fileFor(script.file) orelse return null;
            if (!std.meta.eql(script, rootClass(declaring))) return null;
            if (self.member(script, text(file, callee.member.name), 0) != null) return null;
        }
        return value;
    }

    fn dynamicSceneGraph(self: *Store, allocator: Allocator, origin: SceneOrigin, base: SceneNodes, analysis: scene_dynamic.Analysis, api: ?engine_api.Api) Allocator.Error!?SceneNodes {
        if (analysis.nodes.items.len == 0 and !analysis.touched) return base;
        if (!analysis.complete) return null;
        const catalog = api orelse try self.cachedCatalog();
        for (analysis.calls.items) |call| {
            const call_file = self.fileFor(call.file) orelse return null;
            if (self.resolve(call_file, call.index) != null or self.member(rootClass(call_file), text(call_file, call.index), 0) != null) return null;
        }
        var graph = base;
        if (analysis.touched) graph = try base.clone(allocator);
        // `add_child(child, true)` renames on collision with any existing
        // sibling, including static scene children. The analysis records the
        // requested path; the final suffix is resolved here against the
        // merged graph.
        for (analysis.nodes.items) |node| {
            const relative = node.path orelse continue;
            // `var parent = $Path` aliases an existing scene node; it only
            // supplies the parent path for `parent.add_child(child)`.
            if (node.path_alias) continue;
            const path = std.unicode.utf16LeToUtf8Alloc(allocator, relative) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            var absolute = (try dynamicScenePath(allocator, graph, origin, path)) orelse return null;
            if (node.readable_name) {
                absolute = try readableScenePath(allocator, graph, absolute, self.project.name_num_separator);
            } else if (graph.contains(absolute)) return null;
            const initializer = node.initializer orelse return null;
            const value = (try self.dynamicSceneConstructor(self.fileFor(initializer.file) orelse return null, initializer.bounds, catalog)) orelse return null;
            if (value.script) |script| {
                if (node.calls_set_name and self.member(script, std.unicode.utf8ToUtf16LeStringLiteral("set_name"), 0) != null) return null;
                // `name = "..."` goes through the script's own setter: a member
                // `name` (with or without a setter) or a `_set` override handles
                // the assignment instead of renaming the node.
                if (node.name_intercepted) {
                    if (self.member(script, std.unicode.utf8ToUtf16LeStringLiteral("name"), 0) != null) return null;
                    if (self.member(script, std.unicode.utf8ToUtf16LeStringLiteral("_set"), 0) != null) return null;
                }
            }
            const annotation = if (node.annotation) |expression| (try self.resolveTypeName(self.fileFor(expression.file) orelse return null, expression.bounds.start, expression.bounds.end, catalog, 0)) orelse return null else null;
            if (annotation) |expected| {
                if (expected.script != null and !std.meta.eql(expected.script, value.script)) return null;
            }
            const expected_native = if (annotation) |expected| expected.native orelse return null else "Node";
            // The annotation matches when it names the node's type or any of
            // its ancestors, including ancestors above `Node` such as
            // `Object`. `add_child` still requires the constructed value to be
            // a Node, so a Resource annotated as its own type stays unproven.
            // The catalog walk is cycle-safe and bounded by the catalog size.
            var matches_annotation = false;
            var is_node = false;
            var walk = engine_api.ancestors(catalog, value.native orelse return null);
            while (walk.next()) |class| {
                if (std.mem.eql(u8, class.name, expected_native)) matches_annotation = true;
                if (std.mem.eql(u8, class.name, "Node")) is_node = true;
            }
            if (!is_node or !matches_annotation) return null;
            try graph.put(allocator, absolute, .{
                .script_uri = if (value.script) |script| (self.fileFor(script.file) orelse return null).uri else null,
                .script_uid = null,
                .native_type = value.native,
                .instance = false,
                .base_uri = null,
                .base_uid = null,
                .overrides_script = true,
                .owner = null,
                .unique_in_owner = false,
            });
        }
        return graph;
    }

    /// Resolves the parent part of a dynamically added node path so that
    /// aliases such as `$Child`, `%Unique` or `$"../Inherited"` are expanded
    /// against the scene before the new node name is appended.
    fn dynamicScenePath(allocator: Allocator, graph: SceneNodes, origin: SceneOrigin, path: []const u8) Allocator.Error!?[]const u8 {
        if (std.mem.lastIndexOfScalar(u8, path, '/')) |index| {
            // A path such as `$Child/NewNode` expands its parent against the
            // scene. When the parent cannot be followed statically, the path is
            // still a plain relative path whose leading segments may name
            // dynamically attached nodes, so keep it relative to the origin.
            if (try followScenePath(allocator, graph, origin.path, path[0..index])) |parent| {
                if (parent.len == 0) return path[index + 1 ..];
                return try allocator.print("{s}/{s}", .{ parent, path[index + 1 ..] });
            }
            // Dot segments still normalize relative to the origin even when the
            // named parent (often a dynamically attached node) is not in the
            // static graph yet.
            const joined = try sceneJoin(allocator, origin.path, path);
            return try normalizeScenePath(allocator, joined) orelse joined;
        }
        if (path.len != 0 and (path[0] == '%' or std.mem.startsWith(u8, path, "../") or std.mem.startsWith(u8, path, "./") or std.mem.eql(u8, path, "..") or std.mem.eql(u8, path, "."))) {
            return try followScenePath(allocator, graph, origin.path, path);
        }
        const joined = try sceneJoin(allocator, origin.path, path);
        return try normalizeScenePath(allocator, joined) orelse joined;
    }

    /// Mirrors `Node::_generate_serial_child_name` for
    /// `add_child(child, true)`: trailing digits are stripped, then the name is
    /// retried with `2`, `3`, … (the configured separator sits between the base
    /// and the number) until a free sibling name is found. A stripped number is
    /// incremented first, including decimal carry (`9` -> `10`). The
    /// non-readable path uses the engine's global `@Name@N` counter instead,
    /// which is not statically known, so it stays unproven.
    fn readableScenePath(allocator: Allocator, graph: SceneNodes, requested: []const u8, separator: []const u16) Allocator.Error![]const u8 {
        if (!graph.contains(requested)) return requested;
        const separator_utf8 = std.unicode.utf16LeToUtf8Alloc(allocator, separator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => "",
        };
        const slash = std.mem.lastIndexOfScalar(u8, requested, '/');
        const parent = if (slash) |index| requested[0 .. index + 1] else "";
        const name = if (slash) |index| requested[index + 1 ..] else requested;
        var digits: usize = 0;
        while (digits < name.len and std.ascii.isDigit(name[name.len - 1 - digits])) : (digits += 1) {}
        var base = name[0 .. name.len - digits];
        var numbers: []const u8 = name[name.len - digits ..];
        while (true) {
            const attempt = try allocator.print("{s}{s}{s}", .{ parent, base, numbers });
            if (!graph.contains(attempt)) return attempt;
            if (numbers.len == 0) {
                // The engine skips to 2 for a natural first suffix and only
                // then inserts the separator.
                numbers = "2";
                base = try allocator.print("{s}{s}", .{ base, separator_utf8 });
            } else {
                numbers = try increaseNumericString(allocator, numbers);
            }
        }
    }

    /// `increase_numeric_string`: decimal increment of a digit string, with a
    /// leading `1` when every digit carried.
    fn increaseNumericString(allocator: Allocator, source: []const u8) Allocator.Error![]const u8 {
        const result = try allocator.dupe(u8, source);
        var carry = result.len > 0;
        var index = result.len;
        while (index > 0 and carry) {
            index -= 1;
            if (result[index] == '9') {
                result[index] = '0';
            } else {
                result[index] += 1;
                carry = false;
            }
        }
        if (!carry) return result;
        const widened = try allocator.alloc(u8, result.len + 1);
        widened[0] = '1';
        @memcpy(widened[1..], result);
        return widened;
    }

    fn optionalTextEqual(left: ?[]const u8, right: ?[]const u8) bool {
        return if (left) |name| std.mem.eql(u8, name, right orelse return false) else right == null;
    }

    const PathItem = struct { label: []const u8, text: []const u8 };
    pub const PathCompletion = struct {
        start: usize,
        end: usize,
        items: []const PathItem,
    };

    const PathContext = struct {
        start: usize,
        end: usize,
        unique: bool = false,
        quote: ?u16 = null,
        receiver_end: ?usize = null,
    };

    fn pathContext(self: *Store, file: *const File, offset: usize) ?PathContext {
        const source = file.document.source;
        const tokens = file.snapshot.tokens;
        if (offset > source.len) return null;
        for (tokens, 0..) |token, index| {
            if (token.kind != .string or offset <= token.start or offset > @min(token.end, source.len)) continue;
            if (token.start + 2 < source.len and source[token.start + 1] == source[token.start] and source[token.start + 2] == source[token.start]) return null;
            var before = index;
            const quote = source[token.start];
            var context = PathContext{ .start = token.start + 1, .end = @min(token.end, source.len), .quote = quote };
            if (context.end > context.start and source[context.end - 1] == quote) context.end -= 1;
            if (offset > context.end or std.mem.indexOfAny(u16, source[context.start..offset], &.{ '\\', '\n', '\r' }) != null) return null;
            if (token.start > 0 and source[token.start - 1] == '$') return context;
            if (before > 0 and is(file, before - 1, "%") and tokens[before - 1].end == token.start) {
                if (!self.godot3) {
                    if (!pathUnary(file, before - 1)) return null;
                    context.unique = true;
                    return context;
                }
            }
            if (before > 0 and tokens[before - 1].end == token.start and (is(file, before - 1, "^") or is(file, before - 1, "@"))) {
                if (!self.pathPrefix(file, before - 1)) return null;
                before -= 1;
            }
            if (before < 2 or !is(file, before - 1, "(")) return null;
            const name = before - 2;
            if (!is(file, name, "get_node") and !is(file, name, "get_node_or_null")) return null;
            if (self.resolve(file, name) != null) return null;
            if (name > 0 and is(file, name - 1, ".") and (name < 2 or !is(file, name - 2, "self"))) {
                context.receiver_end = name - 1;
            }
            return context;
        }
        var start = offset;
        while (start > 0) {
            const unit = source[start - 1];
            if (unit == '$' or unit == '%') break;
            if (unit == '.') {
                const before = if (start >= 2) source[start - 2] else 0;
                const after = if (start < source.len) source[start] else 0;
                if (before != '.' and after != '.') return null;
            }
            if (unit < 0x80 and !std.ascii.isAlphanumeric(@intCast(unit)) and unit != '_' and unit != '/' and unit != '.') return null;
            start -= 1;
        }
        if (start == 0) return null;
        const unique = source[start - 1] == '%';
        if (unique) {
            if (self.godot3) return null;
            for (tokens, 0..) |token, index| if (token.start == start - 1 and !pathUnary(file, index)) return null;
        }
        var end = offset;
        while (end < source.len) : (end += 1) {
            const unit = source[end];
            if (unit < 0x80 and !std.ascii.isAlphanumeric(@intCast(unit)) and unit != '_' and unit != '/') break;
        }
        return .{ .start = start, .end = end, .unique = unique };
    }

    fn pathUnary(file: *const File, index: usize) bool {
        if (index == 0) return true;
        const previous = file.snapshot.tokens[index - 1];
        if (previous.kind == .newline) return true;
        inline for (.{ "=", ":=", "(", "[", ",", ":", "return" }) |operator| if (is(file, index - 1, operator)) return true;
        return false;
    }

    fn relativeScenePath(allocator: Allocator, from: []const u8, to: []const u8) Allocator.Error![]const u8 {
        var base = from;
        var prefix: std.ArrayList(u8) = .empty;
        while (base.len != 0 and !std.mem.eql(u8, base, to) and !(std.mem.startsWith(u8, to, base) and to.len > base.len and to[base.len] == '/')) {
            try prefix.appendSlice(allocator, "../");
            base = sceneParent(base);
        }
        const suffix = if (base.len == 0) to else if (base.len == to.len) "" else to[base.len + 1 ..];
        try prefix.appendSlice(allocator, suffix);
        if (prefix.items.len == 0) return ".";
        return std.mem.trimEnd(u8, prefix.items, "/");
    }

    pub fn scenePathCompletions(self: *Store, allocator: Allocator, uri: []const u8, offset: usize, api: ?engine_api.Api) Allocator.Error!?PathCompletion {
        try self.ensureLookup();
        const file = self.files.getPtr(uri) orelse return null;
        const context = self.pathContext(file, offset) orelse return null;
        var items: std.ArrayList(PathItem) = .empty;
        var result = PathCompletion{ .start = context.start, .end = context.end, .items = &.{} };
        const origins = self.scene_origins.get(uri) orelse return result;
        if (origins.items.len == 0 or !std.meta.eql(enclosingClass(file, offset), rootClass(file))) return result;
        const prefix = std.unicode.utf16LeToUtf8Alloc(allocator, file.document.source[context.start..offset]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return result,
        };
        const dynamic = try self.analyzeDynamicScene(allocator, file, offset);
        var receiver: ?[]const u8 = null;
        if (context.receiver_end) |receiver_end| {
            var tree = (try receiver_expression.endingAt(self.allocator, file.document.source, file.snapshot.tokens, receiver_end)) orelse return null;
            defer tree.deinit();
            const units = (try self.chainedNodePath(file, &tree, tree.root, 0)) orelse return null;
            defer self.allocator.free(units);
            receiver = std.unicode.utf16LeToUtf8Alloc(allocator, units) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return result,
            };
        }
        const Attachment = struct { graph: SceneNodes, from: []const u8 };
        const attachments = try allocator.alloc(Attachment, origins.items.len);
        for (origins.items, attachments) |origin, *attachment| {
            const base = (self.scene_graphs.get(origin.scene) orelse null) orelse return result;
            const graph = (try self.dynamicSceneGraph(allocator, origin, base, dynamic, api)) orelse return result;
            const from = if (receiver) |start| (try followScenePath(allocator, graph, origin.path, start)) orelse return result else origin.path;
            attachment.* = .{ .graph = graph, .from = from };
        }
        var candidates = std.StringHashMap(void).init(allocator);
        var nodes = attachments[0].graph.iterator();
        while (nodes.next()) |entry| {
            const node = entry.value_ptr.* orelse continue;
            if (!context.unique) try candidates.put(try relativeScenePath(allocator, attachments[0].from, entry.key_ptr.*), {});
            if (node.unique_in_owner == true) {
                const name = sceneName(entry.key_ptr.*);
                try candidates.put(if (context.unique) name else try allocator.print("%{s}", .{name}), {});
            }
        }
        var paths = candidates.keyIterator();
        while (paths.next()) |candidate| {
            if (!std.mem.startsWith(u8, candidate.*, prefix)) continue;
            const path = if (context.unique) try allocator.print("%{s}", .{candidate.*}) else candidate.*;
            var valid = true;
            for (attachments) |attachment| {
                if (try followScenePath(allocator, attachment.graph, attachment.from, path) == null) {
                    valid = false;
                    break;
                }
            }
            if (!valid) continue;
            var inserted = candidate.*;
            if (context.quote) |quote| {
                var escaped: std.ArrayList(u8) = .empty;
                for (inserted) |byte| {
                    if (byte == quote or byte == '\\') try escaped.append(allocator, '\\');
                    try escaped.append(allocator, byte);
                }
                inserted = escaped.items;
            } else {
                var needs_quote = inserted.len == 0;
                for (inserted) |byte| if (byte < 0x80 and !std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "_/.", byte) == null) {
                    needs_quote = true;
                };
                if (needs_quote) inserted = try std.json.Stringify.valueAlloc(allocator, inserted, .{});
            }
            try items.append(allocator, .{ .label = candidate.*, .text = inserted });
        }
        std.mem.sort(PathItem, items.items, {}, struct {
            fn less(_: void, left: PathItem, right: PathItem) bool {
                return std.mem.lessThan(u8, left.label, right.label);
            }
        }.less);
        result.items = items.items;
        return result;
    }

    fn decodeScenePath(self: *Store, literal: []const u16) Allocator.Error!?[]const u16 {
        if (literal.len < 2 or (literal[0] != '"' and literal[0] != '\'')) return null;
        const token = lexer.Token{
            .kind = .string,
            .start = 0,
            .end = literal.len,
            .line = 0,
            .character = 0,
            .indent = 0,
        };
        const decoded = (try container_literal.decodeString(self.allocator, literal, token, self.godot3)) orelse return null;
        defer self.allocator.free(decoded.text);
        return try self.allocator.dupe(u16, decoded.slice());
    }

    fn staticScenePath(self: *Store, file: *const File, start: usize, end: usize) Allocator.Error!?[]const u16 {
        return self.staticPathExpression(file, start, end, 0);
    }

    fn nodePathUnits(self: *Store, file: *const File, bounds: receiver_expression.Bounds) Allocator.Error!?[]const u16 {
        if (bounds.start >= bounds.end or bounds.end > file.document.source.len) return null;
        const raw = file.document.source[bounds.start..bounds.end];
        if (raw.len > 2 and (raw[0] == '^' or raw[0] == '@')) {
            if (!self.pathPrefix(file, tokenAt(file, bounds.start) orelse return null)) return null;
            return self.decodeScenePath(raw[1..]);
        }
        if (raw[0] == '%') {
            if (self.godot3) return null;
            if (raw.len > 2 and (raw[1] == '"' or raw[1] == '\'')) {
                const unique = (try self.decodeScenePath(raw[1..])) orelse return null;
                defer self.allocator.free(unique);
                const path = try self.allocator.alloc(u16, unique.len + 1);
                path[0] = '%';
                @memcpy(path[1..], unique);
                return path;
            }
            return try self.allocator.dupe(u16, raw);
        }
        if (raw[0] == '"' or raw[0] == '\'') {
            return self.decodeScenePath(raw);
        }
        return try self.allocator.dupe(u16, raw);
    }

    fn chainedNodePath(self: *Store, file: *const File, tree: *const receiver_expression.Tree, node_index: usize, depth: usize) Allocator.Error!?[]const u16 {
        if (depth >= self.resolutionDepth()) return null;
        var chain = (try receiver_expression.SceneChain.collect(self.allocator, file.document.source, file.snapshot.tokens, tree, node_index)) orelse return null;
        defer chain.deinit(self.allocator);
        var path: std.ArrayList(u16) = .empty;
        defer path.deinit(self.allocator);
        if (chain.atom) |bounds| {
            const atom = (try self.nodePathUnits(file, bounds)) orelse return null;
            defer self.allocator.free(atom);
            if (!try receiver_expression.SceneChain.append(self.allocator, &path, atom)) return null;
        }
        while (chain.calls.pop()) |index| {
            const node = tree.nodes.items[index];
            const target = tree.nodes.items[node.value.call];
            const name = target.end - 1;
            if (path.items.len == 0) {
                if (self.resolve(file, name) != null or self.member(rootClass(file), text(file, name), 0) != null) return null;
            } else {
                const base = (try self.scenePathValue(file, file.snapshot.tokens[node.start].start, path.items, null)) orelse return null;
                if (base.script) |script| if (self.member(script, text(file, name), 0) != null) return null;
            }
            const argument = (try self.staticPathExpression(file, target.end + 1, node.end - 1, depth + 1)) orelse return null;
            defer self.allocator.free(argument);
            if (!try receiver_expression.SceneChain.append(self.allocator, &path, argument)) return null;
        }
        return try path.toOwnedSlice(self.allocator);
    }

    /// Rightmost operator at bracket depth zero in [begin, end), mirroring
    /// GDScript's left associativity: searching the loosest operator first
    /// makes the rightmost match the root of the expression.
    fn topLevelOperator(file: *const File, begin: usize, end: usize, operator: []const u8) ?usize {
        var found: ?usize = null;
        var nesting: usize = 0;
        var index = begin;
        while (index < end) : (index += 1) {
            if (is(file, index, "(") or is(file, index, "[") or is(file, index, "{")) {
                nesting += 1;
                continue;
            }
            if (is(file, index, ")") or is(file, index, "]") or is(file, index, "}")) {
                if (nesting == 0) return null;
                nesting -= 1;
                continue;
            }
            if (nesting == 0 and is(file, index, operator)) found = index;
        }
        return found;
    }

    /// True when the `(` at `begin` closes exactly at `end - 1`.
    fn wrappedExpression(file: *const File, begin: usize, end: usize) bool {
        var nesting: usize = 0;
        var index = begin;
        while (index < end) : (index += 1) {
            if (is(file, index, "(") or is(file, index, "[") or is(file, index, "{")) {
                nesting += 1;
                continue;
            }
            if (is(file, index, ")") or is(file, index, "]") or is(file, index, "}")) {
                if (nesting == 0) return false;
                nesting -= 1;
                if (nesting == 0) return index == end - 1;
            }
        }
        return false;
    }

    /// One comma-separated element of an array literal in [start, limit),
    /// respecting nested brackets. Returns null for an empty or unbalanced
    /// element.
    fn nextSegment(file: *const File, start: usize, limit: usize) ?receiver_expression.Bounds {
        if (start >= limit) return null;
        var index = start;
        var depth: usize = 0;
        while (index < limit) : (index += 1) {
            if (is(file, index, "(") or is(file, index, "[") or is(file, index, "{")) {
                depth += 1;
            } else if (is(file, index, ")") or is(file, index, "]") or is(file, index, "}")) {
                if (depth == 0) return null;
                depth -= 1;
            } else if (depth == 0 and is(file, index, ",")) {
                break;
            }
        }
        if (depth != 0 or index == start) return null;
        return .{ .start = start, .end = index };
    }

    /// True when `index` spells this generation's NodePath literal prefix
    /// glued to a string: Godot 3 writes `@"Path"` and Godot 4 `^"Path"`.
    /// The other generation's prefix and `&` (a StringName) never mark a
    /// path, and a space between the prefix and the literal is not one.
    fn pathPrefix(self: *const Store, file: *const File, index: usize) bool {
        const tokens = file.snapshot.tokens;
        if (index + 1 >= tokens.len or tokens[index + 1].kind != .string) return false;
        if (tokens[index].end != tokens[index + 1].start) return false;
        return if (self.godot3) is(file, index, "@") else is(file, index, "^");
    }

    /// Folds a path argument made of plain string literals and class-level
    /// `const` string expressions joined by `+`, and `%` formatting whose
    /// arguments are likewise provable strings (or an array literal of them),
    /// where a string may carry the generation's NodePath prefix. Mirrors the
    /// dynamic-scene fold so both halves of the backend agree on one grammar.
    /// Returns an owned string.
    fn staticPathExpression(self: *Store, file: *const File, start: usize, end: usize, depth: usize) Allocator.Error!?[]const u16 {
        if (depth >= self.resolutionDepth()) return null;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const work_allocator = arena.allocator();
        const EvalFrame = struct { start: usize, end: usize, depth: usize };
        const AtomFrame = struct {
            path: std.ArrayList(u16),
            cursor: usize,
            end: usize,
            depth: usize,
        };
        const FormatFrame = struct {
            base: []const u16,
            arguments: std.ArrayList(format_expression.Argument),
            cursor: usize,
            argument_end: usize,
            depth: usize,
        };
        const PathTask = union(enum) {
            eval: EvalFrame,
            atom: AtomFrame,
            atom_append: AtomFrame,
            concat: void,
            format_start: struct { begin: usize, end: usize, depth: usize },
            format: FormatFrame,
            format_append: struct { frame: FormatFrame, next_cursor: usize },
        };
        var tasks: std.ArrayList(PathTask) = .empty;
        defer tasks.deinit(work_allocator);
        var values: std.ArrayList([]const u16) = .empty;
        defer values.deinit(work_allocator);
        try tasks.append(work_allocator, .{ .eval = .{ .start = start, .end = end, .depth = depth } });

        while (tasks.pop()) |task| {
            switch (task) {
                .eval => |frame| {
                    if (frame.depth >= self.resolutionDepth()) return null;
                    var expression_start = frame.start;
                    var expression_end = frame.end;
                    while (expression_start < expression_end) {
                        if (is(file, expression_start, "(") and is(file, expression_end - 1, ")") and
                            wrappedExpression(file, expression_start, expression_end))
                        {
                            expression_start += 1;
                            expression_end -= 1;
                            continue;
                        }
                        if (is(file, expression_start, "NodePath") and expression_start + 1 < expression_end and
                            is(file, expression_start + 1, "(") and wrappedExpression(file, expression_start + 1, expression_end))
                        {
                            expression_start += 2;
                            expression_end -= 1;
                            continue;
                        }
                        break;
                    }
                    if (expression_start >= expression_end) return null;
                    if (topLevelOperator(file, expression_start, expression_end, "+")) |plus| {
                        if (plus == expression_start or plus + 1 >= expression_end) return null;
                        try tasks.append(work_allocator, .concat);
                        try tasks.append(work_allocator, .{ .eval = .{ .start = plus + 1, .end = expression_end, .depth = frame.depth + 1 } });
                        try tasks.append(work_allocator, .{ .eval = .{ .start = expression_start, .end = plus, .depth = frame.depth + 1 } });
                        continue;
                    }
                    if (topLevelOperator(file, expression_start, expression_end, "%")) |operator| {
                        if (operator == expression_start or operator + 1 >= expression_end) return null;
                        try tasks.append(work_allocator, .{ .format_start = .{ .begin = operator + 1, .end = expression_end, .depth = frame.depth + 1 } });
                        try tasks.append(work_allocator, .{ .eval = .{ .start = expression_start, .end = operator, .depth = frame.depth + 1 } });
                        continue;
                    }
                    try tasks.append(work_allocator, .{ .atom = .{
                        .path = .empty,
                        .cursor = expression_start,
                        .end = expression_end,
                        .depth = frame.depth,
                    } });
                },
                .atom => |frame| {
                    var atom = frame;
                    const tokens = file.snapshot.tokens;
                    if (atom.cursor >= atom.end) {
                        try values.append(work_allocator, try atom.path.toOwnedSlice(work_allocator));
                        continue;
                    }
                    if (self.pathPrefix(file, atom.cursor)) atom.cursor += 1;
                    if (atom.cursor >= atom.end) return null;
                    if (tokens[atom.cursor].kind == .string) {
                        const segment = (try self.decodeScenePath(text(file, atom.cursor))) orelse return null;
                        defer self.allocator.free(segment);
                        try atom.path.appendSlice(work_allocator, segment);
                    } else {
                        const bounds = self.constantStringBounds(file, atom.cursor) orelse return null;
                        const next = atom.cursor + 1;
                        if (next < atom.end and (!is(file, next, "+") or next + 1 >= atom.end)) return null;
                        try tasks.append(work_allocator, .{ .atom_append = .{ .path = atom.path, .cursor = if (next == atom.end) next else next + 1, .end = atom.end, .depth = atom.depth } });
                        try tasks.append(work_allocator, .{ .eval = .{ .start = bounds.start, .end = bounds.end, .depth = atom.depth + 1 } });
                        continue;
                    }
                    atom.cursor += 1;
                    if (atom.cursor < atom.end) {
                        if (!is(file, atom.cursor, "+") or atom.cursor + 1 >= atom.end) return null;
                        atom.cursor += 1;
                        try tasks.append(work_allocator, .{ .atom = atom });
                    } else {
                        try values.append(work_allocator, try atom.path.toOwnedSlice(work_allocator));
                    }
                },
                .atom_append => |frame| {
                    var atom = frame;
                    const value = values.pop() orelse return null;
                    try atom.path.appendSlice(work_allocator, value);
                    try tasks.append(work_allocator, .{ .atom = atom });
                },
                .concat => {
                    const right = values.pop() orelse return null;
                    const left = values.pop() orelse return null;
                    const joined = try work_allocator.alloc(u16, left.len + right.len);
                    @memcpy(joined[0..left.len], left);
                    @memcpy(joined[left.len..], right);
                    try values.append(work_allocator, joined);
                },
                .format_start => |frame| {
                    const base = values.pop() orelse return null;
                    const array = frame.end > frame.begin + 1 and is(file, frame.begin, "[") and is(file, frame.end - 1, "]");
                    try tasks.append(work_allocator, .{ .format = .{
                        .base = base,
                        .arguments = .empty,
                        .cursor = if (array) frame.begin + 1 else frame.begin,
                        .argument_end = if (array) frame.end - 1 else frame.end,
                        .depth = frame.depth,
                    } });
                },
                .format => |frame| {
                    var format_frame = frame;
                    if (format_frame.cursor >= format_frame.argument_end) {
                        const formatted = (try format_expression.format(work_allocator, format_frame.base, format_frame.arguments.items, self.godot3)) orelse return null;
                        try values.append(work_allocator, formatted);
                        continue;
                    }
                    const bounds = nextSegment(file, format_frame.cursor, format_frame.argument_end) orelse return null;
                    var argument_start = bounds.start;
                    var sign: ?bool = null;
                    if (bounds.end > argument_start + 1 and (is(file, argument_start, "-") or is(file, argument_start, "+"))) {
                        sign = is(file, argument_start, "-");
                        argument_start += 1;
                    }
                    const next_cursor = if (bounds.end < format_frame.argument_end) bounds.end + 1 else bounds.end;
                    if (bounds.end == argument_start + 1 and file.snapshot.tokens[argument_start].kind == .number) {
                        const spelling = text(file, argument_start);
                        if (container_literal.integerLiteral(spelling, self.godot3)) |value| {
                            const signed = if (sign == null or value == 0) value else if (sign.? and value == std.math.minInt(i64)) return null else if (sign.?) -value else value;
                            try format_frame.arguments.append(work_allocator, .{ .integer = signed });
                        } else {
                            const value = container_literal.floatLiteral(work_allocator, spelling, self.godot3) orelse return null;
                            try format_frame.arguments.append(work_allocator, .{ .float = if (sign != null and sign.?) -value else value });
                        }
                        format_frame.cursor = next_cursor;
                        try tasks.append(work_allocator, .{ .format = format_frame });
                        continue;
                    }
                    if (sign == null and bounds.end == bounds.start + 1) {
                        if (is(file, bounds.start, "true") or is(file, bounds.start, "false")) {
                            try format_frame.arguments.append(work_allocator, .{ .boolean = is(file, bounds.start, "true") });
                            format_frame.cursor = next_cursor;
                            try tasks.append(work_allocator, .{ .format = format_frame });
                            continue;
                        }
                        if (try self.constantBooleanValue(file, bounds.start)) |value| {
                            try format_frame.arguments.append(work_allocator, .{ .boolean = value });
                            format_frame.cursor = next_cursor;
                            try tasks.append(work_allocator, .{ .format = format_frame });
                            continue;
                        }
                        if (self.constantFloatValue(file, bounds.start)) |value| {
                            try format_frame.arguments.append(work_allocator, .{ .float = value });
                            format_frame.cursor = next_cursor;
                            try tasks.append(work_allocator, .{ .format = format_frame });
                            continue;
                        }
                    }
                    if (sign != null) return null;
                    if (bounds.end == bounds.start + 1) {
                        if (try self.constantIntegerValue(file, bounds.start)) |value| {
                            try format_frame.arguments.append(work_allocator, .{ .integer = value });
                            format_frame.cursor = next_cursor;
                            try tasks.append(work_allocator, .{ .format = format_frame });
                            continue;
                        }
                    }
                    try tasks.append(work_allocator, .{ .format_append = .{ .frame = format_frame, .next_cursor = next_cursor } });
                    try tasks.append(work_allocator, .{ .eval = .{ .start = bounds.start, .end = bounds.end, .depth = format_frame.depth + 1 } });
                },
                .format_append => |frame| {
                    var format_frame = frame.frame;
                    const value = values.pop() orelse return null;
                    try format_frame.arguments.append(work_allocator, .{ .string = value });
                    format_frame.cursor = frame.next_cursor;
                    try tasks.append(work_allocator, .{ .format = format_frame });
                },
            }
        }
        if (values.items.len != 1) return null;
        return try self.allocator.dupe(u16, values.items[0]);
    }

    fn constantBooleanValue(_: *Store, file: *const File, index: usize) Allocator.Error!?bool {
        if (index >= file.snapshot.tokens.len or file.snapshot.tokens[index].kind != .identifier) return null;
        const name = text(file, index);
        var nearest: ?usize = null;
        for (file.snapshot.tokens, 0..) |_, declaration| {
            if (declaration >= index) break;
            if (declaration == 0 or declaration + 1 >= file.snapshot.tokens.len) continue;
            if (!is(file, declaration - 1, "const")) continue;
            if (std.mem.eql(u16, text(file, declaration), name)) nearest = declaration;
        }
        const name_index = nearest orelse return null;
        const declaration = name_index - 1;
        if (!visibleConstant(file, declaration, index)) return null;
        var value_start = name_index + 1;
        const end = lineEnd(file, declaration);
        if (value_start < end and is(file, value_start, ":")) {
            value_start += 1;
            if (value_start >= end or file.snapshot.tokens[value_start].kind != .identifier) return null;
            value_start += 1;
        }
        if (value_start >= end or !is(file, value_start, "=")) return null;
        const value_index = value_start + 1;
        if (value_index + 1 != end or reassigned(file, name, value_index)) return null;
        if (is(file, value_index, "true")) return true;
        if (is(file, value_index, "false")) return false;
        return null;
    }

    fn constantFloatValue(self: *Store, file: *const File, index: usize) ?f64 {
        const tokens = file.snapshot.tokens;
        if (index >= tokens.len or tokens[index].kind != .identifier) return null;
        const offset = file.snapshot.declarations[index] orelse return null;
        const name_index = tokenAt(file, offset) orelse return null;
        if (name_index == 0 or name_index >= index) return null;
        const declaration = name_index - 1;
        if (!is(file, declaration, "const")) return null;
        var value_start = name_index + 1;
        const end = lineEnd(file, declaration);
        if (value_start < end and is(file, value_start, ":")) {
            value_start += 1;
            if (value_start >= end or !is(file, value_start, "float")) return null;
            value_start += 1;
        }
        if (value_start + 1 >= end or (!is(file, value_start, "=") and !is(file, value_start, ":="))) return null;
        if (reassigned(file, text(file, index), value_start + 1)) return null;
        var literal_start = value_start + 1;
        var negative = false;
        if (is(file, literal_start, "-") or is(file, literal_start, "+")) {
            negative = is(file, literal_start, "-");
            literal_start += 1;
        }
        if (literal_start + 1 != end or tokens[literal_start].kind != .number) return null;
        const value = container_literal.floatLiteral(self.allocator, text(file, literal_start), self.godot3) orelse return null;
        return if (negative) -value else value;
    }

    fn constantIntegerValue(self: *Store, file: *const File, index: usize) Allocator.Error!?i64 {
        const tokens = file.snapshot.tokens;
        if (index >= tokens.len or tokens[index].kind != .identifier) return null;
        const name = text(file, index);
        var nearest: ?usize = null;
        for (tokens, 0..) |_, declaration| {
            if (declaration >= index) break;
            if (declaration == 0 or declaration + 1 >= tokens.len) continue;
            if (!is(file, declaration - 1, "const") and !is(file, declaration - 1, "var")) continue;
            if (std.mem.eql(u16, text(file, declaration), name)) nearest = declaration;
        }
        const name_index = nearest orelse return null;
        const declaration = name_index - 1;
        if (!is(file, declaration, "const") or !visibleConstant(file, declaration, index)) return null;
        var value_start = name_index + 1;
        const end = lineEnd(file, declaration);
        if (value_start < end and is(file, value_start, ":")) {
            value_start += 1;
            if (value_start >= end or tokens[value_start].kind != .identifier) return null;
            value_start += 1;
        }
        if (value_start + 1 >= end or !is(file, value_start, "=")) return null;
        if (reassigned(file, name, value_start + 1)) return null;
        var expression_start = value_start + 1;
        var negative = false;
        if (is(file, expression_start, "-") or is(file, expression_start, "+")) {
            negative = is(file, expression_start, "-");
            expression_start += 1;
        }
        if (expression_start + 1 != end or tokens[expression_start].kind != .number) return null;
        const value = container_literal.integerLiteral(text(file, expression_start), self.godot3) orelse return null;
        if (!negative or value == 0) return value;
        if (value == std.math.minInt(i64)) return null;
        return -value;
    }

    fn constantStringBounds(_: *Store, file: *const File, index: usize) ?struct { start: usize, end: usize } {
        const tokens = file.snapshot.tokens;
        if (index >= tokens.len or tokens[index].kind != .identifier) return null;
        const name = text(file, index);
        var declaration = index;
        while (declaration > 0) {
            declaration -= 1;
            if ((!is(file, declaration, "const") and !is(file, declaration, "var")) or declaration + 1 >= tokens.len) continue;
            if (!std.mem.eql(u16, text(file, declaration + 1), name)) continue;
            const constant = is(file, declaration, "const");
            if (constant) {
                if (!visibleConstant(file, declaration, index)) return null;
            } else if (!visibleLocal(file, declaration, index)) return null;
            const end = lineEnd(file, declaration);
            var value_start = declaration + 2;
            if (value_start < end and is(file, value_start, ":")) {
                value_start += 1;
                if (value_start >= end or tokens[value_start].kind != .identifier) return null;
                value_start += 1;
            }
            if (value_start + 1 >= end or (!is(file, value_start, "=") and !is(file, value_start, ":="))) return null;
            if (reassigned(file, name, value_start + 1)) return null;
            return .{ .start = value_start + 1, .end = end };
        }
        return null;
    }

    fn lineEnd(file: *const File, index: usize) usize {
        const tokens = file.snapshot.tokens;
        var end = index;
        while (end < tokens.len and tokens[end].kind != .newline and tokens[end].kind != .eof) : (end += 1) {}
        return end;
    }

    /// True when a `const` declaration is visible at `index`: either a class
    /// constant, or a local constant declared at the function body indent
    /// before the use. A constant declared inside a branch or loop body stays
    /// out of scope because its suite may not run; locals of another function
    /// do not carry across either.
    fn visibleConstant(file: *const File, declaration: usize, index: usize) bool {
        if (classLevel(file, declaration)) return true;
        return visibleLocal(file, declaration, index);
    }

    /// True when a local binding is declared at the function body indent and
    /// remains in that function's scope at the use site.
    fn visibleLocal(file: *const File, declaration: usize, index: usize) bool {
        const tokens = file.snapshot.tokens;
        var function: ?usize = null;
        for (tokens, 0..) |_, cursor| {
            if (cursor >= index) break;
            if (!is(file, cursor, "func")) continue;
            if (tokens[cursor].indent < tokens[index].indent) function = cursor;
        }
        const header = function orelse return false;
        if (declaration <= header) return false;
        // The function body indent is the first line deeper than the header,
        // which may be the declaration itself when it opens the body.
        var body_indent: ?usize = null;
        for (tokens[header + 1 .. declaration + 1]) |token| {
            if (token.kind == .newline or token.kind == .eof) continue;
            if (token.indent <= tokens[header].indent) continue;
            body_indent = token.indent;
            break;
        }
        const indent = body_indent orelse return false;
        return tokens[declaration].indent == indent and tokens[index].indent >= indent;
    }

    /// True when `name` is assigned again after `from`, which makes a folded
    /// constant value dynamic. A read is not a reassignment: only an operator
    /// directly after the name changes it, and a dot after it is a member
    /// access.
    fn reassigned(file: *const File, name: []const u16, from: usize) bool {
        const tokens = file.snapshot.tokens;
        for (tokens[from..], from..) |_, assignment| {
            if (!std.mem.eql(u16, text(file, assignment), name)) continue;
            if (assignment + 1 < tokens.len and is(file, assignment + 1, ".")) continue;
            if (assignment + 1 >= tokens.len) continue;
            if (lexer.assignmentAt(file.document.source, tokens, assignment + 1)) return true;
        }
        return false;
    }

    /// True when the token sits at the class body rather than inside a
    /// function, suite or nested class. The outermost `func` has the smallest
    /// indent, so any token indented at most that far is class level.
    fn classLevel(file: *const File, index: usize) bool {
        const tokens = file.snapshot.tokens;
        var function_indent: ?usize = null;
        for (tokens, 0..) |token, cursor| {
            if (cursor >= index) break;
            if (!is(file, cursor, "func")) continue;
            if (function_indent == null or token.indent < function_indent.?) function_indent = token.indent;
        }
        return if (function_indent) |indent| tokens[index].indent <= indent else true;
    }

    fn sceneCallValue(self: *Store, file: *const File, name: usize, end: usize, api: ?engine_api.Api) !?Value {
        if (!is(file, name, "get_node") and !is(file, name, "get_node_or_null")) return null;
        const argument = name + 2;
        const tokens = file.snapshot.tokens;
        // The NodePath prefix belongs to the folded path grammar, so
        // `staticPathExpression` decides it for plain and formatted arguments
        // alike; this only rejects a call whose outer tokens are not a clean
        // `get_node(<argument>)`.
        if (end < argument + 2 or !is(file, name + 1, "(") or !is(file, end - 1, ")")) return null;
        const source = file.document.source;
        for (source[tokens[name + 1].end..tokens[argument].start]) |unit| if (unit != ' ' and unit != '\t') return null;
        for (source[tokens[end - 2].end..tokens[end - 1].start]) |unit| if (unit != ' ' and unit != '\t') return null;
        const path = (try self.staticScenePath(file, argument, end - 1)) orelse return null;
        defer self.allocator.free(path);
        const value = (try self.scenePathValue(file, tokens[name].start, path, api)) orelse return null;
        return if (value.script != null or value.native != null) value else null;
    }

    fn nativeBase(self: *Store, owner: Key, api: engine_api.Api, depth: usize) ?[]const u8 {
        if (depth >= self.resolutionDepth()) return null;
        if (self.native_bases.get(owner)) |cached| {
            self.native_base_hits += 1;
            return cached;
        }
        const walk = self.walkNativeBase(owner, api, depth);
        // A base found before the budget ran out does not depend on the
        // starting depth, so it is always cacheable. Exhausting the budget is
        // not a settled answer, so it is never cached.
        if (walk.base != null or walk.settled) {
            // A cache write failure only costs a repeated walk; the answer
            // itself is still correct.
            self.native_bases.put(owner, walk.base) catch {};
        }
        return walk.base;
    }

    const NativeBaseWalk = struct { base: ?[]const u8, settled: bool };

    fn walkNativeBase(self: *Store, owner: Key, api: engine_api.Api, depth: usize) NativeBaseWalk {
        self.native_base_walks += 1;
        const unsettled: NativeBaseWalk = .{ .base = null, .settled = false };
        const limit = self.resolutionDepth();
        const godot3 = std.mem.startsWith(u8, api.version, "3.");
        // Walk the inheritance chain iteratively. Each step is one script
        // lookup, so a cycle or a chain longer than the source-derived budget
        // stops instead of exhausting the native stack.
        var current = owner;
        var steps = depth;
        while (steps < limit) : (steps += 1) {
            const file = self.fileFor(current.file) orelse return unsettled;
            const scope = classScope(file, current) orelse return unsettled;
            const spec = baseSpec(file, scope) orelse return .{ .base = if (godot3) "Reference" else "RefCounted", .settled = true };
            if (self.baseClass(file, scope)) |base| {
                current = base;
                continue;
            }
            const key = std.mem.sliceAsBytes(spec.name);
            if (self.classes.contains(key) or self.autoloads.contains(key)) return .{ .base = null, .settled = true };
            if (spec.name.len > 0 and (spec.name[0] == '"' or spec.name[0] == '\'')) return .{ .base = null, .settled = true };
            for (api.classes) |class| if (equalName(spec.name, class.name)) return .{ .base = class.name, .settled = true };
            return .{ .base = null, .settled = true };
        }
        return unsettled;
    }

    fn equalName(name: []const u16, ascii: []const u8) bool {
        if (name.len != ascii.len) return false;
        for (name, ascii) |unit, byte| if (unit != byte) return false;
        return true;
    }

    const TypeReference = union(enum) {
        annotation: struct { file: u32, index: usize },
        catalog: []const u8,
    };

    const Value = struct {
        native: ?[]const u8 = null,
        script: ?Key = null,
        key: ?TypeReference = null,
        element: ?TypeReference = null,
        literal: ?struct { file: u32, bounds: receiver_expression.Bounds } = null,
    };

    fn containerWrites(scratch: Allocator, allocator: Allocator, file: *const File) Allocator.Error!std.AutoHashMapUnmanaged(usize, void) {
        var origins: std.AutoHashMapUnmanaged(usize, usize) = .empty;
        defer origins.deinit(scratch);
        var written: std.AutoHashMapUnmanaged(usize, void) = .empty;
        for (file.snapshot.tokens, file.snapshot.declarations, 0..) |token, declared, index| {
            const declaration = declared orelse continue;
            if (token.start == declaration) {
                if (index == 0 or (!is(file, index - 1, "var") and !is(file, index - 1, "const"))) continue;
                if (!is(file, index + 1, "=") and !is(file, index + 1, ":=")) continue;
                const origin = containerInitializerOrigin(file, index + 2, origins) orelse continue;
                try origins.put(scratch, declaration, origin);
            } else if (origins.get(declaration)) |origin| {
                if (!written.contains(origin) and containerWriteAt(file, index + 1)) try written.put(allocator, origin, {});
            }
        }
        return written;
    }

    fn containerInitializerOrigin(file: *const File, start: usize, origins: std.AutoHashMapUnmanaged(usize, usize)) ?usize {
        const tokens = file.snapshot.tokens;
        var base = start;
        while (is(file, base, "(")) : (base += 1) {}
        const literal = is(file, base, "[") or is(file, base, "{");
        const name = if (is(file, base, "self") and is(file, base + 1, ".")) base + 2 else base;
        var end = if (literal) delimitedEnd(file, base) orelse return null else name + 1;
        for (start..base) |_| {
            if (!is(file, end, ")")) return null;
            end += 1;
        }
        if (end >= tokens.len or (tokens[end].kind != .newline and tokens[end].kind != .eof and !is(file, end, ";"))) return null;
        if (literal) return base;
        return origins.get(file.snapshot.declarations[name] orelse return null);
    }

    fn delimitedEnd(file: *const File, start: usize) ?usize {
        var depth: usize = 1;
        for (start + 1..file.snapshot.tokens.len) |index| {
            if (is(file, index, "[") or is(file, index, "{") or is(file, index, "(")) {
                depth += 1;
            } else if (is(file, index, "]") or is(file, index, "}") or is(file, index, ")")) {
                depth -= 1;
                if (depth == 0) return index + 1;
            }
        }
        return null;
    }

    fn containerWriteAt(file: *const File, start: usize) bool {
        const tokens = file.snapshot.tokens;
        var cursor = start;
        while (cursor < tokens.len) {
            if (lexer.assignmentAt(file.document.source, tokens, cursor)) return true;
            if (is(file, cursor, "[")) {
                cursor = delimitedEnd(file, cursor) orelse return false;
            } else if (is(file, cursor, ".") and cursor + 1 < tokens.len and tokens[cursor + 1].kind == .identifier) {
                const member_index = cursor + 1;
                cursor += 2;
                if (is(file, cursor, "(")) {
                    for ([_][]const u8{
                        "append", "append_array", "assign", "clear", "erase", "fill", "insert", "merge",
                        "pop_at", "pop_back", "pop_front", "push_back", "push_front", "remove", "remove_at",
                        "resize", "reverse", "set", "shuffle", "sort", "sort_custom",
                    }) |method| if (is(file, member_index, method)) return true;
                    return false;
                }
            } else return false;
        }
        return false;
    }

    fn valueForScript(self: *Store, owner: Key, api: ?engine_api.Api, depth: usize) Value {
        return .{ .script = owner, .native = if (api) |catalog| self.nativeBase(owner, catalog, depth + 1) else null };
    }

    fn valueForResource(self: *Store, literal: ResourceLiteral, api: ?engine_api.Api, depth: usize) ?Value {
        if (literal.script) |script| {
            const catalog = api orelse self.catalog_cache.?.value;
            if (self.nativeBase(script, catalog, depth + 1)) |base| {
                var matches_base = false;
                var is_resource = false;
                var walk = engine_api.ancestors(catalog, literal.type_name);
                while (walk.next()) |class| {
                    matches_base = matches_base or std.mem.eql(u8, class.name, base);
                    is_resource = is_resource or std.mem.eql(u8, class.name, "Resource");
                    if (matches_base and is_resource) {
                        return .{ .script = script, .native = literal.type_name };
                    }
                }
            }
        }
        return catalogValue(literal.type_name, api orelse return null);
    }

    fn valueReceiver(self: *Store, file: *const File, index: usize, api: ?engine_api.Api, depth: usize, pending: ?*?BindingCall) Allocator.Error!?Value {
        if (depth >= self.resolutionDepth() or index >= file.snapshot.tokens.len) return null;
        const current_file = file;
        var current_index = index;
        var active_values: std.ArrayList(Key) = .empty;
        defer {
            for (active_values.items) |target| _ = self.active_value_inferences.remove(target);
            active_values.deinit(self.allocator);
        }
        while (current_index < current_file.snapshot.tokens.len) {
            const offset = current_file.snapshot.declarations[current_index] orelse break;
            const target: Key = .{ .file = current_file.id, .offset = offset };
            if (classScope(current_file, target) != null) return self.valueForScript(target, api, depth + 1);
            const active = try self.active_value_inferences.getOrPut(self.allocator, target);
            if (active.found_existing) return null;
            errdefer _ = self.active_value_inferences.remove(target);
            try active_values.append(self.allocator, target);
            for (current_file.snapshot.tokens, 0..) |token, declaration_index| {
                if (token.start != offset) continue;
                if (is(current_file, declaration_index + 1, ":")) {
                    return try self.annotationValue(current_file, declaration_index + 2, api, depth + 1);
                }
                if (!is(current_file, declaration_index + 1, "=") and !is(current_file, declaration_index + 1, ":=")) return null;
                const value_start = declaration_index + 2;
                var tree = try receiver_expression.initializer(self.allocator, current_file.document.source, current_file.snapshot.tokens, value_start) orelse return null;
                var expression = tree.root;
                while (tree.nodes.items[expression].value == .group) expression = tree.nodes.items[expression].value.group;
                if (tree.nodes.items[expression].value == .name) {
                    const alias_index = tree.nodes.items[expression].value.name;
                    if (current_file.snapshot.declarations[alias_index] != null) {
                        current_index = alias_index;
                        tree.deinit();
                        break;
                    }
                    current_index = alias_index;
                    if (pending) |binding| {
                        binding.* = .{ .target = target, .depth = depth + 1 };
                        tree.deinit();
                        return null;
                    }
                    const value = try self.expressionValue(current_file, &tree, tree.root, api, depth + 1);
                    tree.deinit();
                    return value;
                }
                if (tree.nodes.items[expression].value == .member) {
                    const access = tree.nodes.items[expression].value.member;
                    const receiver = tree.nodes.items[access.base];
                    if (receiver.value == .name and is(current_file, receiver.value.name, "self") and
                        current_file.snapshot.declarations[access.name] != null)
                    {
                        current_index = access.name;
                        tree.deinit();
                        break;
                    }
                }
                if (pending) |binding| {
                    binding.* = .{ .target = target, .depth = depth + 1 };
                    tree.deinit();
                    return null;
                }
                const value = try self.expressionValue(current_file, &tree, tree.root, api, depth + 1);
                tree.deinit();
                return value;
            } else return null;
        }
        const scope_owner = enclosingClass(current_file, current_file.snapshot.tokens[current_index].start);
        if (is(current_file, current_index, "self")) return self.valueForScript(scope_owner, api, depth + 1);
        if (!self.godot3 and is(current_file, current_index, "super")) {
            if (self.baseClass(current_file, classScope(current_file, scope_owner) orelse return null)) |base| return self.valueForScript(base, api, depth + 1);
            const catalog = api orelse return null;
            return .{ .native = self.nativeBase(scope_owner, catalog, depth + 1) orelse return null };
        }
        const name = text(current_file, current_index);
        const key = std.mem.sliceAsBytes(name);
        if (scopeBaseMember(self, current_file, scope_owner, name)) |target| return try self.scriptMemberValue(target, api, depth + 1, pending);
        if (self.globalOwner(name)) |owner| return self.valueForScript(owner, api, depth + 1);
        if (self.classes.contains(key)) return null;
        const catalog = api orelse return null;
        if (self.autoloads.get(key)) |autoload| {
            const native_type = autoload.native_type orelse return null;
            return if (engine_api.findClass(catalog, native_type)) |class| .{ .native = class.name } else null;
        }
        if (equalName(name, "Variant")) return null;
        for (catalog.classes) |class| if (equalName(name, class.name)) return .{ .native = class.name };
        return null;
    }

    fn scopeBaseMember(self: *Store, file: *const File, owner: Key, name: []const u16) ?Key {
        const scope = classScope(file, owner) orelse return null;
        return self.member(self.baseClass(file, scope) orelse return null, name, 0);
    }

    fn simpleTypeValue(self: *Store, file: *const File, index: usize, api: ?engine_api.Api, depth: usize) Allocator.Error!?Value {
        if (depth >= self.resolutionDepth() or index >= file.snapshot.tokens.len or file.snapshot.tokens[index].kind != .identifier) return null;
        const name = text(file, index);
        const binding: ?Key = if (file.snapshot.declarations[index]) |offset|
            .{ .file = file.id, .offset = offset }
        else
            self.member(enclosingClass(file, file.snapshot.tokens[index].start), name, 0) orelse
                self.member(rootClass(file), name, 0);
        if (binding) |target| {
            const declaring = self.fileFor(target.file) orelse return null;
            if (classScope(declaring, target) != null) return self.valueForScript(target, api, depth + 1);
            for (declaring.snapshot.tokens, 0..) |token, declaration_index| {
                if (token.start != target.offset) continue;
                if (declaration_index == 0 or !is(declaring, declaration_index - 1, "const")) return null;
                if (!is(declaring, declaration_index + 1, "=") and !is(declaring, declaration_index + 1, ":=")) return null;
                const start = declaration_index + 2;
                var tree = try receiver_expression.initializer(self.allocator, declaring.document.source, declaring.snapshot.tokens, start) orelse return null;
                defer tree.deinit();
                switch (tree.nodes.items[tree.root].value) {
                    .name => |alias| return try self.constantTypeAliasValue(declaring, alias, api, depth + 1),
                    .member => return try self.typeNameValue(declaring, start, api, depth + 1),
                    .call => |callee| {
                        if (tree.nodes.items[callee].value != .name or !is(declaring, tree.nodes.items[callee].value.name, "preload") or tree.nodes.items[tree.root].end != start + 4) return null;
                        const owner = self.scripts.get(.{ .file = declaring.id, .offset = declaring.snapshot.tokens[start + 2].start }) orelse return null;
                        return self.valueForScript(owner, api, depth + 1);
                    },
                    else => return null,
                }
            }
            return null;
        }
        const key = std.mem.sliceAsBytes(name);
        if (self.autoloads.contains(key)) return null;
        if (self.namedClass(name)) |owner| return self.valueForScript(owner, api, depth + 1);
        if (self.classes.contains(key) or equalName(name, "Variant")) return null;
        const catalog = api orelse return null;
        for (catalog.classes) |class| if (equalName(name, class.name)) return .{ .native = class.name };
        return null;
    }

    fn constantTypeAliasValue(self: *Store, initial_file: *const File, initial_index: usize, api: ?engine_api.Api, initial_depth: usize) Allocator.Error!?Value {
        var file = initial_file;
        var index = initial_index;
        var depth = initial_depth;
        while (depth < self.resolutionDepth() and index < file.snapshot.tokens.len and file.snapshot.tokens[index].kind == .identifier) : (depth += 1) {
            const name = text(file, index);
            const binding: ?Key = if (file.snapshot.declarations[index]) |offset|
                .{ .file = file.id, .offset = offset }
            else
                self.member(enclosingClass(file, file.snapshot.tokens[index].start), name, 0) orelse
                    self.member(rootClass(file), name, 0);
            const target = binding orelse {
                if (self.autoloads.contains(std.mem.sliceAsBytes(name))) return null;
                if (self.namedClass(name)) |owner| return self.valueForScript(owner, api, depth + 1);
                if (self.classes.contains(std.mem.sliceAsBytes(name)) or equalName(name, "Variant")) return null;
                const catalog = api orelse return null;
                for (catalog.classes) |class| if (equalName(name, class.name)) return .{ .native = class.name };
                return null;
            };
            const declaring = self.fileFor(target.file) orelse return null;
            if (classScope(declaring, target) != null) return self.valueForScript(target, api, depth + 1);
            var found = false;
            for (declaring.snapshot.tokens, 0..) |token, declaration_index| {
                if (token.start != target.offset) continue;
                if (declaration_index == 0 or !is(declaring, declaration_index - 1, "const")) return null;
                if (!is(declaring, declaration_index + 1, "=") and !is(declaring, declaration_index + 1, ":=")) return null;
                const start = declaration_index + 2;
                var tree = try receiver_expression.initializer(self.allocator, declaring.document.source, declaring.snapshot.tokens, start) orelse return null;
                defer tree.deinit();
                switch (tree.nodes.items[tree.root].value) {
                    .name => |alias| {
                        file = declaring;
                        index = alias;
                        found = true;
                    },
                    .member => return try self.typeNameValue(declaring, start, api, depth + 1),
                    .call => |callee| {
                        if (tree.nodes.items[callee].value != .name or !is(declaring, tree.nodes.items[callee].value.name, "preload") or tree.nodes.items[tree.root].end != start + 4) return null;
                        const owner = self.scripts.get(.{ .file = declaring.id, .offset = declaring.snapshot.tokens[start + 2].start }) orelse return null;
                        return self.valueForScript(owner, api, depth + 1);
                    },
                    else => return null,
                }
                break;
            }
            if (!found) return null;
        }
        return null;
    }

    fn typeNameEnd(file: *const File, start: usize, limit: usize) ?usize {
        if (start >= limit or file.snapshot.tokens[start].kind != .identifier) return null;
        var end = start + 1;
        while (end < limit and is(file, end, ".")) : (end += 2) {
            if (end + 1 >= limit or file.snapshot.tokens[end + 1].kind != .identifier) return null;
        }
        return end;
    }

    fn typeNameValue(self: *Store, file: *const File, start: usize, api: ?engine_api.Api, depth: usize) Allocator.Error!?Value {
        const end = typeNameEnd(file, start, file.snapshot.tokens.len) orelse return null;
        return self.resolveTypeName(file, start, end, api, depth);
    }

    fn resolveTypeName(self: *Store, file: *const File, start: usize, end: usize, api: ?engine_api.Api, depth: usize) Allocator.Error!?Value {
        var value = (try self.simpleTypeValue(file, start, api, depth)) orelse return null;
        var index = start + 2;
        while (index < end) : (index += 2) {
            const target = self.member(value.script orelse return null, text(file, index), 0) orelse return null;
            const declaring = self.fileFor(target.file) orelse return null;
            if (classScope(declaring, target) == null) return null;
            value = self.valueForScript(target, api, depth + 1);
        }
        return value;
    }

    const TypeAnnotation = struct { end: usize, key: ?usize = null, element: ?usize = null };

    fn typeAnnotation(allocator: Allocator, file: *const File, start: usize) ?TypeAnnotation {
        return typeAnnotationDepth(allocator, file, start, 0);
    }

    /// One open container argument. Container arguments are annotations
    /// themselves (`Array[Dictionary[String, Node]]`), so they are read with
    /// an explicit frame stack that grows with the source instead of a fixed
    /// nesting cap or native recursion.
    const AnnotationFrame = struct {
        dictionary: bool,
        first_start: usize,
        second_start: ?usize = null,
        stage: enum { first, second } = .first,
        key: ?usize = null,
        element: ?usize = null,
    };

    fn typeAnnotationDepth(allocator: Allocator, file: *const File, start: usize, depth: usize) ?TypeAnnotation {
        const limit = file.snapshot.tokens.len;
        var frames: std.ArrayList(AnnotationFrame) = .empty;
        defer frames.deinit(allocator);
        var begin = start;
        while (true) {
            const end = typeNameEnd(file, begin, limit) orelse return null;
            if (is(file, end, "[")) {
                if (end != begin + 1 or (!is(file, begin, "Array") and !is(file, begin, "Dictionary"))) return null;
                frames.append(allocator, .{ .dictionary = is(file, begin, "Dictionary"), .first_start = end + 1 }) catch return null;
                begin = end + 1;
                continue;
            }
            // `[begin, end)` is one complete type name. Bubble it through
            // completed containers until another argument must be read.
            var finished = end;
            var key: ?usize = null;
            var element: ?usize = null;
            while (frames.items.len > 0) {
                const frame = &frames.items[frames.items.len - 1];
                if (frame.stage == .first) {
                    if (frame.dictionary) {
                        if (!is(file, finished, ",")) return null;
                        frame.key = frame.first_start;
                        frame.stage = .second;
                        frame.second_start = finished + 1;
                        begin = frame.second_start.?;
                        break;
                    }
                    frame.element = frame.first_start;
                } else {
                    frame.element = frame.second_start;
                }
                if (!is(file, finished, "]")) return null;
                finished += 1;
                if (frames.items.len == 1) {
                    key = frame.key;
                    element = frame.element;
                }
                frames.items.len -= 1;
            }
            if (frames.items.len > 0) continue;
            return annotationEnd(file, finished, depth, key, element);
        }
    }

    /// The annotation ending at `end`: a container argument ends at its
    /// closing `]`, while a top-level annotation still needs one of the
    /// tokens that can follow it, which keeps `Array[Node].Invalid` invalid.
    fn annotationEnd(file: *const File, end: usize, depth: usize, key: ?usize, element: ?usize) ?TypeAnnotation {
        if (end >= file.snapshot.tokens.len) return null;
        const kind = file.snapshot.tokens[end].kind;
        const closes_argument = depth > 0 and is(file, end, "]");
        if (!closes_argument and kind != .newline and kind != .eof and !is(file, end, "=") and !is(file, end, ":=") and !is(file, end, ":") and !is(file, end, ",") and !is(file, end, ")") and !is(file, end, ";")) return null;
        return .{ .end = end, .key = key, .element = element };
    }

    fn annotationValue(self: *Store, file: *const File, index: usize, api: ?engine_api.Api, depth: usize) Allocator.Error!?Value {
        return self.annotationValueMode(file, index, api, depth, false);
    }

    /// Element and key references are always read from inside a container
    /// argument, where the closing `]` follows the annotation.
    fn annotationValueMode(self: *Store, file: *const File, index: usize, api: ?engine_api.Api, depth: usize, nested: bool) Allocator.Error!?Value {
        if (depth >= self.resolutionDepth()) return null;
        const annotation = (if (nested) typeAnnotationDepth(self.allocator, file, index, 1) else typeAnnotation(self.allocator, file, index)) orelse return null;
        if (annotation.element) |element| {
            const godot3 = if (api) |catalog| std.mem.startsWith(u8, catalog.version, "3.") else self.godot3;
            if (godot3) return null;
            return .{
                .native = if (is(file, index, "Array")) "Array" else "Dictionary",
                .key = if (annotation.key) |key| .{ .annotation = .{ .file = file.id, .index = key } } else null,
                .element = .{ .annotation = .{ .file = file.id, .index = element } },
            };
        }
        return self.typeNameValue(file, index, api, depth + 1);
    }

    fn catalogValue(name: []const u8, api: engine_api.Api) ?Value {
        if (std.mem.eql(u8, name, "Variant")) return null;
        if (!std.mem.startsWith(u8, api.version, "3.") and std.mem.endsWith(u8, name, "[]")) {
            const element = name[0 .. name.len - 2];
            if (engine_api.findClass(api, element) == null) return null;
            return .{ .native = "Array", .element = .{ .catalog = element } };
        }
        const class = engine_api.findClass(api, name) orelse return null;
        return .{ .native = class.name };
    }

    fn memberValue(self: *Store, base: Value, name: []const u16, call: ?*?FunctionCall, literal: ?*?LiteralCall, api: ?engine_api.Api, recursion: usize, binding: ?*?BindingCall) Allocator.Error!?Value {
        const called = call != null;
        if (!called and base.literal != null) {
            if (literal) |pending| {
                pending.* = .{ .base = base, .key = .{ .string = name }, .api = api, .depth = recursion + 1 };
                return null;
            }
        }
        if (called) if (try self.genericArrayMember(base, name, api, recursion + 1)) |value| return value;
        // `dict.name` is element access for a Dictionary, so a typed entry
        // yields the value type when its key type can hold a string. A key
        // type that provably cannot (int, a script class) is an engine error.
        if (!called and base.element != null and base.native != null and std.mem.eql(u8, base.native.?, "Dictionary")) {
            if (base.key) |key| {
                const key_value = (try self.referenceValue(key, api, recursion + 1)) orelse return null;
                if (key_value.script != null) return null;
                const key_name = key_value.native orelse return null;
                if (!std.mem.eql(u8, key_name, "String") and !std.mem.eql(u8, key_name, "StringName")) return null;
            }
            return self.referenceValue(base.element.?, api, recursion + 1);
        }
        if (base.script) |script| if (self.member(script, name, 0)) |target| {
            if (call) |pending| {
                pending.* = .{ .target = target, .depth = recursion + 1 };
                return null;
            }
            return self.scriptMemberValue(target, api, recursion + 1, binding);
        };
        const catalog = api orelse return null;
        var walk = engine_api.ancestors(catalog, base.native orelse return null);
        while (walk.next()) |class| {
            for (class.members) |entry| {
                if (!equalName(name, entry.name)) continue;
                if (called != std.mem.eql(u8, entry.kind, "function")) return null;
                const result = (if (called) entry.returnType else entry.type) orelse return null;
                return catalogValue(result, catalog);
            }
        }
        return null;
    }

    fn genericArrayMember(self: *Store, base: Value, name: []const u16, api: ?engine_api.Api, depth: usize) Allocator.Error!?Value {
        const godot3 = if (api) |catalog| std.mem.startsWith(u8, catalog.version, "3.") else self.godot3;
        if (godot3) return null;
        const element = base.element orelse return null;
        if (base.native == null or !std.mem.eql(u8, base.native.?, "Array")) return null;
        inline for (.{ "back", "front", "get", "max", "min", "pick_random", "pop_at", "pop_back", "pop_front" }) |method| {
            if (std.mem.eql(u16, name, std.unicode.utf8ToUtf16LeStringLiteral(method))) {
                return self.referenceValue(element, api, depth);
            }
        }
        return null;
    }

    fn referenceValue(self: *Store, reference: TypeReference, api: ?engine_api.Api, depth: usize) Allocator.Error!?Value {
        return switch (reference) {
            .annotation => |entry| try self.annotationValueMode(self.fileFor(entry.file) orelse return null, entry.index, api, depth, true),
            .catalog => |name| catalogValue(name, api orelse return null),
        };
    }

    fn literalValue(file: *const File, index: usize, api: engine_api.Api) ?Value {
        if (is(file, index, "true") or is(file, index, "false")) return catalogValue("bool", api);
        const token = file.snapshot.tokens[index];
        const value = text(file, index);
        if (token.kind == .string) {
            if (value.len < 2 or token.end > file.document.source.len) return null;
            var flavor: []const u8 = "String";
            if (token.start > 0) {
                const preceding = file.document.source[token.start - 1];
                const godot3 = std.mem.startsWith(u8, api.version, "3.");
                switch (preceding) {
                    '^' => {
                        if (godot3) return null;
                        flavor = "NodePath";
                    },
                    '&' => {
                        if (godot3) return null;
                        flavor = "StringName";
                    },
                    '@' => {
                        if (!godot3) return null;
                        flavor = "NodePath";
                    },
                    'r' => if (godot3) return null,
                    else => {},
                }
            }
            const quote = value[0];
            const delimiter: usize = if (value.len >= 3 and value[1] == quote and value[2] == quote) 3 else 1;
            var cursor = delimiter;
            while (cursor < value.len) : (cursor += 1) {
                if (value[cursor] == '\\') {
                    cursor += 1;
                    continue;
                }
                if (value[cursor] != quote) continue;
                if (delimiter == 3 and (cursor + 3 > value.len or value[cursor + 1] != quote or value[cursor + 2] != quote)) continue;
                return if (cursor + delimiter == value.len) catalogValue(flavor, api) else null;
            }
            return null;
        }
        if (token.kind != .number or value.len == 0) return null;
        const kind = container_literal.numberKind(value, std.mem.startsWith(u8, api.version, "3.")) orelse return null;
        return catalogValue(if (kind == .float) "float" else "int", api);
    }

    fn nativeOperand(operand: ?Value) ?[]const u8 {
        const value = operand orelse return null;
        return if (value.script == null) value.native else null;
    }

    fn equalityOperand(self: *Store, file: *const File, tree: *const receiver_expression.Tree, node_index: usize, api: engine_api.Api, depth: usize) Allocator.Error!?[]const u8 {
        var index = node_index;
        while (tree.nodes.items[index].value == .group) index = tree.nodes.items[index].value.group;
        const expression = tree.nodes.items[index].value;
        if (expression == .literal and is(file, expression.literal, "null")) return "Nil";
        const value = (try self.expressionValue(file, tree, node_index, api, depth)) orelse return null;
        if (value.script != null) return "Object";
        const name = value.native orelse return null;
        if (engine_api.builtinType(api, name) != null) return name;
        var walk = engine_api.ancestors(api, name);
        while (walk.next()) |class| {
            if (std.mem.eql(u8, class.name, "Object")) return "Object";
            if (class.inherits.len == 0) break;
        }
        return null;
    }

    const LiteralCall = struct {
        base: Value,
        key: container_literal.Key,
        api: ?engine_api.Api,
        depth: usize,
        key_origin: ?container_literal.Query = null,
    };

    fn beginLiteral(self: *Store, call: LiteralCall, value: *?Value) Allocator.Error!?LiteralFrame {
        value.* = null;
        if (call.depth >= self.resolutionDepth()) return null;
        var key = call.key;
        var decoded: ?container_literal.Decoded = null;
        defer if (decoded) |string| self.allocator.free(string.text);
        if (key == .string_token or key == .string_expression) {
            const origin = call.key_origin orelse return null;
            decoded = try origin.decodeStringKey(key) orelse return null;
            key = .{ .string = decoded.?.slice() };
        }
        const literal = call.base.literal orelse return null;
        const file = self.fileFor(literal.file) orelse return null;
        var tree = try receiver_expression.between(self.allocator, file.document.source, file.snapshot.tokens, literal.bounds) orelse return null;
        var keep_tree = false;
        defer if (!keep_tree) tree.deinit();
        const contents = container_literal.Query{ .source = file.document.source, .tokens = file.snapshot.tokens, .tree = &tree, .godot3 = if (call.api) |api| std.mem.startsWith(u8, api.version, "3.") else false, .allocator = self.allocator };
        const index = try contents.select(tree.root, key) orelse return null;
        keep_tree = true;
        return .{ .file = file, .tree = tree, .expression = .{ .index = index, .steps = call.depth + @intFromBool(call.key_origin != null) } };
    }

    const FunctionCall = struct { target: Key, depth: usize };

    const BindingCall = struct { target: Key, depth: usize };

    const ConstructorCall = struct { node: usize, class: engine_api.Class, depth: usize };

    const ExpressionResult = union(enum) { value: ?Value, call: FunctionCall, constructor: ConstructorCall, literal: LiteralCall, binding: BindingCall };

    const ExpressionState = struct {
        frames: std.ArrayList(ExpressionFrame) = .empty,
        suffixes: std.ArrayList(usize) = .empty,
        index: usize,
        steps: usize,
        floor: usize = 0,
        value: ?Value = null,
        have_value: bool = false,

        fn deinit(state: *ExpressionState, allocator: Allocator) void {
            state.frames.deinit(allocator);
            state.suffixes.deinit(allocator);
        }
    };

    const FunctionFrame = struct {
        target: Key,
        file: *const File,
        flow: control_flow.Analysis,
        tree: receiver_expression.Tree,
        expression: ExpressionState,
        depth: usize,
        next_return: usize = 1,
        inferred: ?Value = null,

        fn deinit(frame: *FunctionFrame, store: *Store) void {
            frame.expression.deinit(store.allocator);
            frame.tree.deinit();
            frame.flow.deinit(store.allocator);
            _ = store.active_function_inferences.remove(frame.target);
        }
    };

    const ConstructorFrame = struct {
        file: *const File,
        class: engine_api.Class,
        cursor: usize,
        last: usize,
        depth: usize,
        arguments: std.ArrayList([]const u8) = .empty,
        all_known: bool = true,
        tree: receiver_expression.Tree = .{},
        expression: ExpressionState = .{ .index = 0, .steps = 0 },

        fn deinit(frame: *ConstructorFrame, allocator: Allocator) void {
            frame.arguments.deinit(allocator);
            frame.expression.deinit(allocator);
            frame.tree.deinit();
        }
    };

    const LiteralFrame = struct {
        file: *const File,
        tree: receiver_expression.Tree,
        expression: ExpressionState,

        fn deinit(frame: *LiteralFrame, allocator: Allocator) void {
            frame.expression.deinit(allocator);
            frame.tree.deinit();
        }
    };

    const EvaluationFrame = union(enum) {
        function: FunctionFrame,
        constructor: ConstructorFrame,
        literal: LiteralFrame,
        binding: BindingFrame,

        fn deinit(frame: *EvaluationFrame, store: *Store) void {
            switch (frame.*) {
                .function => |*function| function.deinit(store),
                .constructor => |*constructor| constructor.deinit(store.allocator),
                .literal => |*literal| literal.deinit(store.allocator),
                .binding => |*binding| binding.deinit(store),
            }
        }

        fn state(frame: *EvaluationFrame) *ExpressionState {
            return switch (frame.*) {
                inline else => |*item| &item.expression,
            };
        }
    };

    const BindingFrame = struct {
        target: Key,
        file: *const File,
        tree: receiver_expression.Tree,
        expression: ExpressionState,

        fn deinit(frame: *BindingFrame, store: *Store) void {
            frame.expression.deinit(store.allocator);
            frame.tree.deinit();
            _ = store.active_value_inferences.remove(frame.target);
        }
    };

    fn beginBinding(self: *Store, call: BindingCall) Allocator.Error!?BindingFrame {
        if (call.depth >= self.resolutionDepth() or self.active_value_inferences.contains(call.target)) return null;
        const file = self.fileFor(call.target.file) orelse return null;
        for (file.snapshot.tokens, 0..) |token, index| {
            if (token.start != call.target.offset) continue;
            if (!is(file, index + 1, "=") and !is(file, index + 1, ":=")) return null;
            var tree = try receiver_expression.initializer(self.allocator, file.document.source, file.snapshot.tokens, index + 2) orelse return null;
            errdefer tree.deinit();
            try self.active_value_inferences.put(self.allocator, call.target, {});
            return .{ .target = call.target, .file = file, .tree = tree, .expression = .{ .index = tree.root, .steps = call.depth } };
        }
        return null;
    }

    fn beginFunction(self: *Store, call: FunctionCall, api: ?engine_api.Api, value: *?Value) Allocator.Error!?FunctionFrame {
        value.* = null;
        if (call.depth >= self.resolutionDepth()) return null;
        const file = self.fileFor(call.target.file) orelse return null;
        const declaration = findDeclaration(file.document.parsed.script.declarations, call.target.offset) orelse return null;
        if (declaration.kind != .function) return null;
        if (returnTypeToken(self.allocator, file, declaration)) |return_type| {
            value.* = try self.annotationValue(file, return_type, api, call.depth + 1);
            return null;
        }
        if (call.depth + 1 >= self.resolutionDepth() or self.active_function_inferences.contains(call.target)) return null;
        const body = declaration.body_range orelse return null;
        var flow = try control_flow.analyze(self.allocator, .{ .source = file.document.source, .tokens = file.snapshot.tokens, .body = body, .generation = if (self.godot3) .godot3 else .godot4 });
        var keep_flow = false;
        defer if (!keep_flow) flow.deinit(self.allocator);
        if (!flow.always_returns or flow.has_match_binding or flow.returns.items.len == 0) return null;
        var tree = try receiver_expression.initializer(self.allocator, file.document.source, file.snapshot.tokens, flow.returns.items[0] + 1) orelse return null;
        errdefer tree.deinit();
        try self.active_function_inferences.put(self.allocator, call.target, {});
        keep_flow = true;
        const depth = call.depth + 2;
        return .{ .target = call.target, .file = file, .flow = flow, .tree = tree, .depth = depth, .expression = .{ .index = tree.root, .steps = depth } };
    }

    fn expressionValue(self: *Store, file: *const File, tree: *const receiver_expression.Tree, node_index: usize, api: ?engine_api.Api, depth: usize) Allocator.Error!?Value {
        var root: ExpressionState = .{ .index = node_index, .steps = depth };
        defer root.deinit(self.allocator);
        var evaluations: std.ArrayList(EvaluationFrame) = .empty;
        defer {
            for (evaluations.items) |*frame| frame.deinit(self);
            evaluations.deinit(self.allocator);
        }
        while (true) {
            const current = if (evaluations.items.len == 0) null else &evaluations.items[evaluations.items.len - 1];
            const state = if (current) |frame| frame.state() else &root;
            const current_file = if (current) |frame| switch (frame.*) {
                .function => |*item| item.file,
                .constructor => |*item| item.file,
                .literal => |*item| item.file,
                .binding => |*item| item.file,
            } else file;
            const current_tree = if (current) |frame| switch (frame.*) {
                .function => |*item| &item.tree,
                .constructor => |*item| &item.tree,
                .literal => |*item| &item.tree,
                .binding => |*item| &item.tree,
            } else tree;
            const result = try self.advanceExpression(current_file, current_tree, api, state);
            switch (result) {
                .call => |call| {
                    if (try self.beginFunction(call, api, &state.value)) |frame| {
                        var child: EvaluationFrame = .{ .function = frame };
                        errdefer child.deinit(self);
                        try evaluations.append(self.allocator, child);
                    }
                },
                .constructor => |call| {
                    if (try self.beginConstructor(current_file, current_tree, call, api.?, &state.value)) |frame| {
                        var child: EvaluationFrame = .{ .constructor = frame };
                        errdefer child.deinit(self);
                        try evaluations.append(self.allocator, child);
                    }
                },
                .literal => |call| {
                    if (try self.beginLiteral(call, &state.value)) |frame| {
                        var child: EvaluationFrame = .{ .literal = frame };
                        errdefer child.deinit(self);
                        try evaluations.append(self.allocator, child);
                    }
                },
                .binding => |call| {
                    if (try self.beginBinding(call)) |frame| {
                        var child: EvaluationFrame = .{ .binding = frame };
                        errdefer child.deinit(self);
                        try evaluations.append(self.allocator, child);
                    }
                },
                .value => |value| {
                    const evaluation = current orelse return value;
                    var inferred: ?Value = null;
                    switch (evaluation.*) {
                        .constructor => |*frame| {
                            try self.addConstructorArgument(frame, nativeOperand(value));
                            if (try self.nextConstructorArgument(frame, api.?, &inferred)) continue;
                        },
                        .literal => inferred = value,
                        .binding => inferred = value,
                        .function => |*frame| if (value != null and (frame.inferred == null or std.meta.eql(frame.inferred, value))) {
                            inferred = value;
                            if (frame.next_return < frame.flow.returns.items.len) {
                                const start = frame.flow.returns.items[frame.next_return] + 1;
                                if (try receiver_expression.initializer(self.allocator, frame.file.document.source, frame.file.snapshot.tokens, start)) |next| {
                                    frame.tree.deinit();
                                    frame.tree = next;
                                    frame.expression.frames.clearRetainingCapacity();
                                    frame.expression.suffixes.clearRetainingCapacity();
                                    frame.expression = .{ .frames = frame.expression.frames, .suffixes = frame.expression.suffixes, .index = next.root, .steps = frame.depth };
                                    frame.inferred = inferred;
                                    frame.next_return += 1;
                                    continue;
                                }
                                inferred = null;
                            }
                        },
                    }
                    var finished = evaluations.pop().?;
                    finished.deinit(self);
                    const parent = if (evaluations.items.len == 0) &root else evaluations.items[evaluations.items.len - 1].state();
                    parent.value = inferred;
                },
            }
        }
    }

    fn advanceExpression(self: *Store, file: *const File, tree: *const receiver_expression.Tree, api: ?engine_api.Api, state: *ExpressionState) Allocator.Error!ExpressionResult {
        const limit = self.resolutionDepth();
        const frames = &state.frames;
        const suffixes = &state.suffixes;
        // Every unfinished operand is one frame on an allocator-backed stack,
        // so a long chain of atoms (aliases, initializers, returns) is bounded
        // by memory instead of the native call stack. `floor` is the suffix
        // count of the expression currently being resolved: postfix suffixes
        // above it belong to that expression, while the ones below are
        // suspended for enclosing expressions and applied once a frame result
        // returns to them. Pushing a frame suspends the suffixes collected so
        // far, so `(a + b).c` applies `.c` to the sum and not to `a`.
        var index = state.index;
        var steps = state.steps;
        var floor = state.floor;
        // `null` means the operand could not be established. Operators decide
        // whether that is fatal: equality still maps a `null` literal to `Nil`,
        // while arithmetic and member access propagate the unknown result.
        var value = state.value;
        var have_value = state.have_value;
        var call: ?FunctionCall = null;
        var constructor: ?ConstructorCall = null;
        var literal_call: ?LiteralCall = null;
        var binding: ?BindingCall = null;
        defer {
            state.index = index;
            state.steps = steps;
            state.floor = floor;
            state.value = value;
            state.have_value = have_value;
        }
        evaluation: while (true) {
            if (have_value) {
                while (suffixes.items.len > floor) {
                    const suffix = suffixes.pop().?;
                    const operation = tree.nodes.items[suffix].value;
                    if (operation == .subscript) {
                        if (try self.dynamicChildrenSubscript(file, tree, suffix, operation.subscript.index, api)) |child| {
                            value = child;
                            continue;
                        }
                    }
                    const origin = tree.nodes.items[index];
                    if (value) |base| if (base.literal) |literal| {
                        if (origin.value == .container and literal.file == file.id and literal.bounds.start == origin.start and literal.bounds.end == origin.end and (operation == .member or operation == .subscript)) {
                            const contents = container_literal.Query{ .source = file.document.source, .tokens = file.snapshot.tokens, .tree = tree, .godot3 = if (api) |catalog| std.mem.startsWith(u8, catalog.version, "3.") else false, .allocator = self.allocator };
                            const key: ?container_literal.Key = switch (operation) {
                                .member => |access| .{ .string = text(file, access.name) },
                                .subscript => |access| contents.key(access.index),
                                else => unreachable,
                            };
                            if (key) |target| {
                                if (steps + 2 < limit) if (try contents.select(index, target)) |selected| {
                                    const fallback: ?LiteralFallback = if (operation == .member) .{ .native = base.native, .name = operation.member.name } else null;
                                    try frames.append(self.allocator, .{ .literal = .{ .floor = floor, .steps = steps, .fallback = fallback } });
                                    floor = suffixes.items.len;
                                    index = selected;
                                    steps += 2;
                                    have_value = false;
                                    continue :evaluation;
                                };
                            }
                            var without_literal = base;
                            without_literal.literal = null;
                            value = if (operation == .member) try self.memberValue(without_literal, text(file, operation.member.name), null, null, api, steps + 1, &binding) else null;
                            if (binding) |pending| return .{ .binding = pending };
                            continue;
                        }
                    };
                    value = switch (operation) {
                        .member => |access| if (value) |base| try self.memberValue(base, text(file, access.name), null, &literal_call, api, steps + 1, &binding) else null,
                        .subscript => |access| if (value) |base| try self.subscriptValue(file, tree, access.index, base, &literal_call, api, steps) else null,
                        .call => if (value) |base| try self.calledMemberValue(file, tree, suffix, base, api, steps, &call) else null,
                        else => unreachable,
                    };
                    if (call) |pending| return .{ .call = pending };
                    if (literal_call) |pending| return .{ .literal = pending };
                    if (binding) |pending| return .{ .binding = pending };
                }
                const frame = frames.pop() orelse return .{ .value = value };
                switch (frame) {
                    .literal => |pending| {
                        floor = pending.floor;
                        steps = pending.steps;
                        if (value == null) if (pending.fallback) |fallback| {
                            value = try self.memberValue(.{ .native = fallback.native }, text(file, fallback.name), null, null, api, steps + 1, &binding);
                            if (binding) |pending_binding| return .{ .binding = pending_binding };
                        };
                    },
                    .binary => |pending| {
                        try frames.append(self.allocator, .{ .binary_right = .{ .operation = pending.operation, .left = value, .floor = pending.floor } });
                        floor = suffixes.items.len;
                        index = pending.operation.right;
                        steps += 1;
                        have_value = false;
                    },
                    .binary_right => |pending| {
                        const catalog = api orelse return .{ .value = null };
                        value = try self.binaryValue(file, tree, pending.operation, pending.left, value, catalog);
                        floor = pending.floor;
                    },
                    .conditional_true => |pending| {
                        try frames.append(self.allocator, .{ .conditional_false = .{ .operation = pending.operation, .when_true = value, .floor = pending.floor } });
                        floor = suffixes.items.len;
                        index = pending.operation.when_false;
                        steps += 1;
                        have_value = false;
                    },
                    .conditional_false => |pending| {
                        value = self.conditionalValue(pending.when_true, value, api);
                        floor = pending.floor;
                    },
                    .unary => |pending| {
                        value = if (value) |operand| self.unaryValue(file, pending.operation, operand, api) else null;
                        floor = pending.floor;
                    },
                    .await => |pending| {
                        value = if (value) |operand| self.awaitValue(pending.operation, operand) else null;
                        floor = pending.floor;
                    },
                }
                continue;
            }
            if (steps >= limit) return .{ .value = null };
            scan: while (true) {
                switch (tree.nodes.items[index].value) {
                    .group => |operand| index = operand,
                    .member => |access| {
                        try suffixes.append(self.allocator, index);
                        index = access.base;
                    },
                    .subscript => |access| {
                        try suffixes.append(self.allocator, index);
                        index = access.base;
                    },
                    .call => |callee| {
                        if (tree.nodes.items[callee].value != .member) {
                            value = try self.expressionAtomValue(file, tree, index, api, steps, &call, &constructor, &binding);
                            have_value = true;
                            if (call) |pending| return .{ .call = pending };
                            if (constructor) |pending| return .{ .constructor = pending };
                            if (binding) |pending| return .{ .binding = pending };
                            break :scan;
                        }
                        const access = tree.nodes.items[callee].value.member;
                        const base_node = tree.nodes.items[access.base];
                        if ((is(file, access.name, "get_node") or is(file, access.name, "get_node_or_null")) and base_node.value != .name) {
                            if (try self.chainedNodePath(file, tree, index, steps + 1)) |path| {
                                defer self.allocator.free(path);
                                if (try self.scenePathValue(file, file.snapshot.tokens[base_node.start].start, path, api)) |result| {
                                    value = result;
                                    have_value = true;
                                    break :scan;
                                }
                            }
                        }
                        const scene_method = if (self.godot3) "instance" else "instantiate";
                        if (is(file, access.name, scene_method) and base_node.value == .call) {
                            if (self.sceneConstructorValue(file, tree, base_node, api) catch null) |result| {
                                value = result;
                                have_value = true;
                                break :scan;
                            }
                        }
                        try suffixes.append(self.allocator, index);
                        index = access.base;
                    },
                    .unary => |operation| {
                        try frames.append(self.allocator, .{ .unary = .{ .operation = operation, .floor = floor } });
                        floor = suffixes.items.len;
                        index = operation.operand;
                        steps += 1;
                    },
                    .await => |operation| {
                        try frames.append(self.allocator, .{ .await = .{ .operation = operation, .floor = floor } });
                        floor = suffixes.items.len;
                        index = operation.operand;
                        steps += 1;
                    },
                    .binary => |operation| {
                        try frames.append(self.allocator, .{ .binary = .{ .operation = operation, .floor = floor } });
                        floor = suffixes.items.len;
                        index = operation.left;
                        steps += 1;
                    },
                    .conditional => |operation| {
                        try frames.append(self.allocator, .{ .conditional_true = .{ .operation = operation, .floor = floor } });
                        floor = suffixes.items.len;
                        index = operation.when_true;
                        steps += 1;
                    },
                    else => {
                        value = try self.expressionAtomValue(file, tree, index, api, steps, &call, &constructor, &binding);
                        have_value = true;
                        if (binding) |pending| return .{ .binding = pending };
                        break :scan;
                    },
                }
            }
        }
    }

    const LiteralFallback = struct { native: ?[]const u8, name: usize };

    /// Operand of an expression whose result is still pending. Frames keep the
    /// operators in evaluation order while their operands are resolved on the
    /// same loop, so nested operands no longer consume the native stack.
    /// `floor` is the suffix baseline to restore once the frame's result is
    /// complete; suffixes above it belong to the pending operand.
    const ExpressionFrame = union(enum) {
        literal: struct { floor: usize, steps: usize, fallback: ?LiteralFallback },
        unary: struct { operation: receiver_expression.Unary, floor: usize },
        await: struct { operation: receiver_expression.Await, floor: usize },
        binary: struct { operation: receiver_expression.Binary, floor: usize },
        binary_right: struct { operation: receiver_expression.Binary, left: ?Value, floor: usize },
        conditional_true: struct { operation: receiver_expression.Conditional, floor: usize },
        conditional_false: struct { operation: receiver_expression.Conditional, when_true: ?Value, floor: usize },
    };

    fn dynamicChildrenSubscript(self: *Store, file: *const File, tree: *const receiver_expression.Tree, subscript_index: usize, index: usize, api: ?engine_api.Api) Allocator.Error!?Value {
        const subscript = tree.nodes.items[subscript_index];
        const access = subscript.value.subscript;
        const array = tree.nodes.items[access.base];
        if (array.value != .call) return null;
        const call = array.value.call;
        if (!self.selfMethod(file, tree, call, "get_children")) return null;
        const callee = tree.nodes.items[call];
        // The tree stores token indexes, not source offsets: the callee ends
        // right before its `(` and the call must have no arguments.
        if (!is(file, callee.end, "(") or !is(file, callee.end + 1, ")")) return null;
        // Godot 3's get_children() returns an untyped Array, so its element has
        // no static type; only Godot 4's Node[] result carries one.
        if (self.godot3) return null;
        const selected = self.childIndex(file, tree, index) orelse return null;
        // With a single child every in-range index selects it: `[0]` is the
        // first element and `[-1]` the last, so both need the same proof.
        if (selected != 0 and selected != -1) return null;
        return self.dynamicChildValue(file, subscript.start, api);
    }

    /// `get_child(<index>[, false])` returns a typed `Node` in both
    /// generations. Godot 3 has no `include_internal` parameter and rejects
    /// negative indexes; Godot 4 accepts them from the end of the list.
    fn dynamicChildCall(self: *Store, file: *const File, name: usize, call_end: usize, api: ?engine_api.Api) Allocator.Error!?Value {
        if (!is(file, name + 1, "(") or call_end < name + 4 or !is(file, call_end - 1, ")")) return null;
        var arguments_end = call_end - 1;
        // Godot 4's second argument is `include_internal`; only the default
        // `false` keeps the list free of internal children.
        if (!self.godot3 and arguments_end >= name + 4 and is(file, arguments_end - 1, "false") and is(file, arguments_end - 2, ",")) arguments_end -= 2;
        var tree = try receiver_expression.between(self.allocator, file.document.source, file.snapshot.tokens, .{ .start = name + 2, .end = arguments_end }) orelse return null;
        defer tree.deinit();
        const index = self.childIndex(file, &tree, tree.root) orelse return null;
        if (index != 0 and index != -1) return null;
        if (index < 0 and self.godot3) return null;
        return self.dynamicChildValue(file, name, api);
    }

    fn childIndex(self: *Store, file: *const File, tree: *const receiver_expression.Tree, index: usize) ?i64 {
        const contents = container_literal.Query{ .source = file.document.source, .tokens = file.snapshot.tokens, .tree = tree, .godot3 = self.godot3, .allocator = self.allocator };
        const key = contents.key(index) orelse return null;
        return if (key == .integer) key.integer else null;
    }

    /// True when `callee` is `name(...)` or `self.name(...)` and no script
    /// member or local declaration shadows the engine method.
    fn selfMethod(self: *Store, file: *const File, tree: *const receiver_expression.Tree, callee_index: usize, name: []const u8) bool {
        const callee = tree.nodes.items[callee_index];
        const name_index = switch (callee.value) {
            .member => |access| blk: {
                const receiver = tree.nodes.items[access.base];
                if (receiver.value != .name or !is(file, receiver.value.name, "self")) return false;
                break :blk access.name;
            },
            .name => |index| index,
            else => return false,
        };
        if (!is(file, name_index, name)) return false;
        return file.snapshot.declarations[name_index] == null and self.member(rootClass(file), text(file, name_index), 0) == null;
    }

    /// Type of the sole ordinary direct child of the querying node, or null
    /// when the merged graph does not prove exactly one.
    fn dynamicChildValue(self: *Store, file: *const File, position_token: usize, api: ?engine_api.Api) Allocator.Error!?Value {
        const origins = self.scene_origins.get(file.uri) orelse return null;
        // `position_token` is a token index; symbol ranges use source offsets.
        const offset = file.snapshot.tokens[position_token].start;
        if (origins.items.len == 0 or !std.meta.eql(enclosingClass(file, offset), rootClass(file))) return null;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const allocator = scratch.allocator();
        // Analyze the statements before the one holding the access: the access
        // statement itself is not a modeled attachment statement and would
        // otherwise mark the walk incomplete.
        var statement_token = position_token;
        while (statement_token > 0 and file.snapshot.tokens[statement_token - 1].kind != .newline) statement_token -= 1;
        const analysis = try self.analyzeDynamicScene(allocator, file, file.snapshot.tokens[statement_token].start);
        if (!analysis.complete or !analysis.touched) return null;
        for (analysis.nodes.items) |node| if (node.internal) return null;
        var common: ?Value = null;
        for (origins.items) |origin| {
            const base = (self.scene_graphs.get(origin.scene) orelse null) orelse return null;
            const graph = (try self.dynamicSceneGraph(allocator, origin, base, analysis, api)) orelse return null;
            var selected: ?SceneNode = null;
            var nodes = graph.iterator();
            while (nodes.next()) |entry| {
                const node = entry.value_ptr.* orelse continue;
                // The origin node is its own parent-less entry; it is not one
                // of its own children.
                if (std.mem.eql(u8, entry.key_ptr.*, origin.path)) continue;
                if (!std.mem.eql(u8, sceneParent(entry.key_ptr.*), origin.path)) continue;
                if (selected != null) return null;
                selected = node;
            }
            const node = selected orelse return null;
            const native = if (api) |catalog| if (node.native_type) |class_name| engine_api.findClass(catalog, class_name) else null else null;
            const value: Value = .{ .script = if (self.sceneScript(node)) |script| rootClass(script) else null, .native = if (native) |class| class.name else null };
            if (value.script == null and value.native == null) return null;
            if (common) |previous| {
                if (!std.meta.eql(previous.script, value.script) or !optionalTextEqual(previous.native, value.native)) return null;
            } else common = value;
        }
        return common;
    }

    fn subscriptValue(self: *Store, file: *const File, tree: *const receiver_expression.Tree, index: usize, value: Value, pending: *?LiteralCall, api: ?engine_api.Api, depth: usize) Allocator.Error!?Value {
        if (value.literal != null) {
            const contents = container_literal.Query{ .source = file.document.source, .tokens = file.snapshot.tokens, .tree = tree, .godot3 = if (api) |generation| std.mem.startsWith(u8, generation.version, "3.") else false, .allocator = self.allocator };
            const key = contents.key(index) orelse return null;
            pending.* = .{ .base = value, .key = key, .key_origin = contents, .api = api, .depth = depth + 1 };
            return null;
        }
        if (value.element) |element| {
            return self.referenceValue(element, api, depth + 1);
        }
        if (value.script != null) return null;
        const catalog = api orelse return null;
        if (engine_api.subscriptElement(catalog, value.native orelse return null)) |element| return catalogValue(element, catalog);
        const element = engine_api.packedArrayElement(catalog, value.native orelse return null) orelse return null;
        return catalogValue(element, catalog);
    }

    fn calledMemberValue(self: *Store, file: *const File, tree: *const receiver_expression.Tree, node_index: usize, base: Value, api: ?engine_api.Api, depth: usize, call: *?FunctionCall) Allocator.Error!?Value {
        const access = tree.nodes.items[tree.nodes.items[node_index].value.call].value.member;
        // `self.get_child(0)` names the engine method explicitly; a script
        // member of the same name is resolved below instead.
        if (is(file, access.name, "get_child") and self.member(base.script orelse rootClass(file), text(file, access.name), 0) == null) {
            const receiver = tree.nodes.items[access.base];
            if (receiver.value == .name and is(file, receiver.value.name, "self")) {
                if (try self.dynamicChildCall(file, access.name, tree.nodes.items[node_index].end, api)) |value| return value;
            }
        }
        if (tree.nodes.items[access.base].value == .name and is(file, tree.nodes.items[access.base].value.name, "self")) {
            if (base.script) |script| {
                if (self.member(script, text(file, access.name), 0) == null) {
                    if (try self.sceneCallValue(file, access.name, tree.nodes.items[node_index].end, api)) |value| return value;
                }
            }
        }
        if (is(file, access.name, "new")) {
            if (base.script) |script| if (self.member(script, text(file, access.name), 0) != null) return null;
            return if (base.element == null) base else null;
        }
        return self.memberValue(base, text(file, access.name), call, null, api, depth + 1, null);
    }

    fn expressionAtomValue(self: *Store, file: *const File, tree: *const receiver_expression.Tree, node_index: usize, api: ?engine_api.Api, depth: usize, call: *?FunctionCall, constructor: *?ConstructorCall, binding: *?BindingCall) Allocator.Error!?Value {
        switch (tree.nodes.items[node_index].value) {
            .name => |index| return self.valueReceiver(file, index, api, depth + 1, binding),
            .literal => |index| return literalValue(file, index, api orelse return null),
            .node_path => |bounds| {
                const path = (try self.nodePathUnits(file, bounds)) orelse return null;
                defer self.allocator.free(path);
                return self.scenePathValue(file, bounds.start, path, api);
            },
            .unary => |operation| {
                const value = (try self.expressionValue(file, tree, operation.operand, api, depth + 1)) orelse return null;
                return self.unaryValue(file, operation, value, api);
            },
            .await => |operation| {
                const value = (try self.expressionValue(file, tree, operation.operand, api, depth + 1)) orelse return null;
                return self.awaitValue(operation, value);
            },
            .binary => |operation| {
                const catalog = api orelse return null;
                const context: scalar_expression.Context = .{ .source = file.document.source, .tokens = file.snapshot.tokens };
                // Equality and membership both dispatch on Variant types, so
                // they resolve operands the same way (script instances count
                // as Object, null as Nil).
                const typed = scalar_expression.isEquality(context, operation.operator) or scalar_expression.isMembership(context, operation.operator);
                const left = if (typed)
                    (try self.equalityOperand(file, tree, operation.left, catalog, depth + 1)) orelse return null
                else
                    nativeOperand(try self.expressionValue(file, tree, operation.left, catalog, depth + 1)) orelse return null;
                const right = if (typed)
                    (try self.equalityOperand(file, tree, operation.right, catalog, depth + 1)) orelse return null
                else
                    nativeOperand(try self.expressionValue(file, tree, operation.right, catalog, depth + 1)) orelse return null;
                return try self.binaryValue(file, tree, operation, .{ .native = left }, .{ .native = right }, catalog);
            },
            .conditional => |operation| {
                const left = (try self.expressionValue(file, tree, operation.when_true, api, depth + 1)) orelse return null;
                const right = (try self.expressionValue(file, tree, operation.when_false, api, depth + 1)) orelse return null;
                return self.conditionalValue(left, right, api);
            },
            .cast => |cast| {
                const annotation = typeAnnotation(self.allocator, file, cast.target) orelse return null;
                if (annotation.end != tree.nodes.items[node_index].end) return null;
                return self.annotationValue(file, cast.target, api, depth + 1);
            },
            .group, .member, .subscript => unreachable,
            .container => |value| {
                const node = tree.nodes.items[node_index];
                return .{
                    .native = if (value.kind == .array) "Array" else "Dictionary",
                    .literal = if (file.written_containers.contains(node.start)) null else .{ .file = file.id, .bounds = .{ .start = node.start, .end = node.end } },
                };
            },
            .call => |callee| switch (tree.nodes.items[callee].value) {
                .member => unreachable,
                .name => |index| {
                    // `get_child(0)` returns a typed Node in both generations,
                    // so the sole proven child can be inferred like `[0]`.
                    if (self.selfMethod(file, tree, callee, "get_child")) {
                        if (try self.dynamicChildCall(file, index, tree.nodes.items[node_index].end, api)) |value| return value;
                    }
                    const script = enclosingClass(file, file.snapshot.tokens[index].start);
                    if (self.member(script, text(file, index), 0)) |target| {
                        if (file.snapshot.declarations[index]) |declared| if (target.file != file.id or declared != target.offset) return null;
                        call.* = .{ .target = target, .depth = depth + 1 };
                        return null;
                    }
                    if (file.snapshot.declarations[index] != null) return null;
                    if ((is(file, index, "preload") or is(file, index, "load")) and tree.nodes.items[node_index].end == index + 4) {
                        const literal_index = index + 2;
                        const key: Key = .{ .file = file.id, .offset = file.snapshot.tokens[literal_index].start };
                        if (self.scripts.get(key)) |target| {
                            return self.valueForScript(target, api, depth + 1);
                        }
                        if (self.resource_literals.get(key)) |resource| return self.valueForResource(resource, api, depth + 1);
                    }
                    if (self.classes.contains(std.mem.sliceAsBytes(text(file, index))) or self.autoloads.contains(std.mem.sliceAsBytes(text(file, index)))) return null;
                    if (try self.sceneCallValue(file, index, tree.nodes.items[node_index].end, api)) |value| return value;
                    if (api) |catalog| {
                        for (catalog.classes) |class| {
                            if (!equalName(text(file, index), class.name)) continue;
                            if (engine_api.builtinType(catalog, class.name) != null) {
                                constructor.* = .{ .node = node_index, .class = class, .depth = depth + 1 };
                                return null;
                            }
                            return null;
                        }
                        for ([_][]const u8{ "@GDScript", "@GlobalScope" }) |owner| {
                            const class = engine_api.findClass(catalog, owner) orelse continue;
                            for (class.members) |entry| {
                                if (!equalName(text(file, index), entry.name) or !std.mem.eql(u8, entry.kind, "function")) continue;
                                return catalogValue(entry.returnType orelse return null, catalog);
                            }
                        }
                    }
                    return self.memberValue(self.valueForScript(script, api, depth + 1), text(file, index), call, null, api, depth + 1, null);
                },
                else => return null,
            },
        }
    }

    fn unaryValue(self: *Store, file: *const File, operation: receiver_expression.Unary, value: Value, api: ?engine_api.Api) ?Value {
        _ = self;
        if (value.script != null) return null;
        const catalog = api orelse return null;
        const name = scalar_expression.unary(.{ .source = file.document.source, .tokens = file.snapshot.tokens }, .{ .index = operation.operator, .operand = value.native orelse return null, .godot3 = std.mem.startsWith(u8, catalog.version, "3.") }) orelse return null;
        return catalogValue(name, catalog);
    }

    fn awaitValue(self: *Store, operation: receiver_expression.Await, value: Value) ?Value {
        _ = operation;
        // Godot 4's `await` evaluates to its operand's type, except that
        // waiting for a signal has no inferable result. Godot 3's analyzer
        // says "yield can return anything", so `yield()` stays unknown.
        if (self.godot3) return null;
        if (value.native) |name| if (std.mem.eql(u8, name, "Signal")) return null;
        return value;
    }

    fn binaryValue(self: *Store, file: *const File, tree: *const receiver_expression.Tree, operation: receiver_expression.Binary, left: ?Value, right: ?Value, api: engine_api.Api) Allocator.Error!?Value {
        const context: scalar_expression.Context = .{ .source = file.document.source, .tokens = file.snapshot.tokens };
        // Equality and membership dispatch on Variant types; operands resolved
        // by the frame machine already went through `equalityOperand` for those
        // operators, so a script receiver arrives here as `Object`.
        const typed = scalar_expression.isEquality(context, operation.operator) or scalar_expression.isMembership(context, operation.operator);
        const left_name = if (typed) self.typedOperand(file, tree, operation.left, left, api) else nativeOperand(left);
        const right_name = if (typed) self.typedOperand(file, tree, operation.right, right, api) else nativeOperand(right);
        const name = scalar_expression.binary(context, .{ .index = operation.operator, .left = left_name orelse return null, .right = right_name orelse return null, .godot3 = std.mem.startsWith(u8, api.version, "3.") }) orelse return null;
        return catalogValue(name, api);
    }

    /// Equality and membership compare Variant types, so a script instance is
    /// `Object` and `null` is `Nil`. Values that the frame machine resolved
    /// without the equality context are re-read here from their source node.
    fn typedOperand(self: *Store, file: *const File, tree: *const receiver_expression.Tree, node_index: usize, value: ?Value, api: engine_api.Api) ?[]const u8 {
        _ = self;
        var index = node_index;
        while (tree.nodes.items[index].value == .group) index = tree.nodes.items[index].value.group;
        const expression = tree.nodes.items[index].value;
        if (expression == .literal and is(file, expression.literal, "null")) return "Nil";
        const resolved = value orelse return null;
        if (resolved.script != null) return "Object";
        const name = resolved.native orelse return null;
        if (engine_api.builtinType(api, name) != null) return name;
        var walk = engine_api.ancestors(api, name);
        while (walk.next()) |class| {
            if (std.mem.eql(u8, class.name, "Object")) return "Object";
            if (class.inherits.len == 0) break;
        }
        return null;
    }

    fn conditionalValue(self: *Store, left: ?Value, right: ?Value, api: ?engine_api.Api) ?Value {
        _ = self;
        const when_true = left orelse return null;
        const when_false = right orelse return null;
        if (std.meta.eql(when_true, when_false)) return when_true;
        // Both generations keep the wider branch type when one branch's
        // type is compatible with the other's: the ternary narrows to
        // the common ancestor instead of falling back to Variant.
        // Only plain native results participate, because script
        // branches with unrelated scripts are Variant in the engine.
        if (when_true.script != null or when_false.script != null) return null;
        const catalog = api orelse return null;
        const left_name = when_true.native orelse return null;
        const right_name = when_false.native orelse return null;
        if (engine_api.isSubclass(catalog, left_name, right_name)) return catalogValue(right_name, catalog);
        if (engine_api.isSubclass(catalog, right_name, left_name)) return catalogValue(left_name, catalog);
        return null;
    }

    fn beginConstructor(self: *Store, file: *const File, tree: *const receiver_expression.Tree, pending: ConstructorCall, api: engine_api.Api, value: *?Value) Allocator.Error!?ConstructorFrame {
        value.* = null;
        if (pending.depth >= self.resolutionDepth()) return null;
        const call = tree.nodes.items[pending.node];
        const open = tree.nodes.items[call.value.call].end;
        if (open >= call.end or !is(file, open, "(") or !is(file, call.end - 1, ")")) {
            value.* = .{ .native = pending.class.name };
            return null;
        }
        var frame: ConstructorFrame = .{ .file = file, .class = pending.class, .cursor = open + 1, .last = call.end - 1, .depth = pending.depth };
        var keep_frame = false;
        defer if (!keep_frame) frame.deinit(self.allocator);
        if (!try self.nextConstructorArgument(&frame, api, value)) return null;
        keep_frame = true;
        return frame;
    }

    fn addConstructorArgument(self: *Store, frame: *ConstructorFrame, name: ?[]const u8) Allocator.Error!void {
        try frame.arguments.append(self.allocator, name orelse "");
        frame.all_known = frame.all_known and name != null;
    }

    fn nextConstructorArgument(self: *Store, frame: *ConstructorFrame, api: engine_api.Api, value: *?Value) Allocator.Error!bool {
        frame.tree.deinit();
        const file = frame.file;
        while (true) {
            while (frame.cursor < frame.last and file.snapshot.tokens[frame.cursor].kind == .newline) frame.cursor += 1;
            if (frame.cursor >= frame.last) {
                value.* = if (try self.constructorAccepts(frame.class, api, frame.arguments.items, frame.all_known)) .{ .native = frame.class.name } else null;
                return false;
            }
            const start = frame.cursor;
            var end = start;
            var nesting: usize = 0;
            while (end < frame.last) : (end += 1) {
                if (is(file, end, "(") or is(file, end, "[") or is(file, end, "{")) nesting += 1;
                if (is(file, end, ")") or is(file, end, "]") or is(file, end, "}")) {
                    if (nesting == 0) {
                        value.* = .{ .native = frame.class.name };
                        return false;
                    }
                    nesting -= 1;
                }
                if (nesting == 0 and is(file, end, ",")) break;
            }
            frame.cursor = end + 1;
            if (start < end and frame.depth + 1 < self.resolutionDepth()) {
                if (try receiver_expression.between(self.allocator, file.document.source, file.snapshot.tokens, .{ .start = start, .end = end })) |tree| {
                    frame.tree = tree;
                    const root = tree.nodes.items[tree.root].value;
                    if (root == .call) {
                        const callee = tree.nodes.items[root.call].value;
                        if (callee == .name) {
                            const builtin = for (api.classes) |class| {
                                if (!equalName(text(file, callee.name), class.name)) continue;
                                break if (engine_api.builtinType(api, class.name) != null) class.name else null;
                            } else null;
                            if (builtin) |name| {
                                try self.addConstructorArgument(frame, name);
                                frame.tree.deinit();
                                continue;
                            }
                        }
                    }
                    frame.expression.frames.clearRetainingCapacity();
                    frame.expression.suffixes.clearRetainingCapacity();
                    frame.expression = .{ .frames = frame.expression.frames, .suffixes = frame.expression.suffixes, .index = tree.root, .steps = frame.depth + 2 };
                    return true;
                }
            }
            try self.addConstructorArgument(frame, null);
        }
    }

    /// Bounded, conservative constructor check. It only rejects an argument list
    /// when every argument has a known type and no official constructor overload
    /// accepts it, mirroring the GDScript parser's own overload matching.
    fn constructorAccepts(self: *Store, class: engine_api.Class, api: engine_api.Api, arguments: []const []const u8, all_known: bool) Allocator.Error!bool {
        var legacy: std.ArrayList(engine_api.Member) = .empty;
        defer legacy.deinit(self.allocator);
        if (class.constructors == null) {
            for (class.members) |entry| {
                if (!std.mem.eql(u8, entry.name, class.name)) continue;
                if (!std.mem.eql(u8, entry.kind, "function")) continue;
                try legacy.append(self.allocator, entry);
            }
        }
        const explicit: ?[]const engine_api.Member = class.constructors orelse if (legacy.items.len == 0) null else legacy.items;
        const count = arguments.len;
        if (!all_known) {
            // An unknown argument type can only be rejected when no overload
            // accepts the argument count at all.
            if (count <= 1) return true;
            const constructors = explicit orelse return count <= 1;
            for (constructors) |constructor| {
                const required = requiredCount(constructor);
                if (count >= required and count <= constructor.parameters.len) return true;
            }
            return false;
        }
        // Every builtin type is default-constructible.
        if (count == 0) return true;
        const constructors = explicit orelse {
            // Godot 3's constructor list also contains one implicit conversion
            // constructor per convertible source type even when the type itself
            // declares no custom constructors.
            if (count > 1) return false;
            if (std.mem.eql(u8, arguments[0], class.name)) return true;
            return std.mem.startsWith(u8, api.version, "3.") and engine_api.convertible(api, arguments[0], class.name);
        };
        if (count == 1) {
            if (std.mem.eql(u8, arguments[0], class.name)) return true;
            // Godot 3's constructor list also contains one-argument implicit conversions.
            if (std.mem.startsWith(u8, api.version, "3.") and engine_api.convertible(api, arguments[0], class.name)) return true;
        }
        for (constructors) |constructor| {
            const required = requiredCount(constructor);
            if (count < required or count > constructor.parameters.len) continue;
            var matches = true;
            for (constructor.parameters[0..count], arguments) |parameter, argument| {
                if (!engine_api.convertible(api, argument, parameter.type)) {
                    matches = false;
                    break;
                }
            }
            if (matches) return true;
        }
        return false;
    }

    fn requiredCount(constructor: engine_api.Member) usize {
        var required: usize = 0;
        for (constructor.parameters, 0..) |parameter, index| {
            if (parameter.defaultValue == null) required = index + 1;
        }
        return required;
    }

    pub fn nativeContext(self: *Store, uri: []const u8, offset: usize, api: engine_api.Api) IndexError!NativeContext {
        const file = self.files.getPtr(uri) orelse return error.MissingDocument;
        if (offset > file.document.source.len) return error.InvalidEdit;
        try self.ensureLookup();
        for (file.snapshot.tokens, 0..) |token, index| {
            const dot = if (is(file, index, ".") and token.end == offset)
                index
            else if (token.kind == .identifier and token.start <= offset and offset <= token.end and index > 0 and is(file, index - 1, "."))
                index - 1
            else
                continue;
            var tree = try receiver_expression.endingAt(self.allocator, file.document.source, file.snapshot.tokens, dot) orelse return .{ .member = true, .owner = null };
            defer tree.deinit();
            const value = try self.expressionValue(file, &tree, tree.root, api, 0);
            return .{ .member = true, .owner = if (value) |native| native.native else null };
        }
        return .{ .member = false, .owner = self.nativeBase(enclosingClass(file, offset), api, 0) };
    }

    pub fn query(self: *Store, revision: u64, uri: []const u8, offset: usize, definitions: bool, include_declaration: bool) IndexError!Query {
        if (revision != self.revision) return error.RevisionMismatch;
        const file = self.files.getPtr(uri) orelse return error.MissingDocument;
        if (offset > file.document.source.len) return error.InvalidEdit;
        try self.ensureLookup();
        _ = self.queries.reset(.free_all);
        var target: ?Key = null;
        for (file.snapshot.tokens, 0..) |token, index| {
            if (definitions and token.kind == .string and token.start <= offset and offset < token.end) {
                if (self.scripts.get(.{ .file = file.id, .offset = token.start })) |script| {
                    const declaring = self.fileFor(script.file).?;
                    const results = try self.queries.allocator().alloc(Location, 1);
                    var range = declaring.document.parsed.script.range;
                    range.end = range.start;
                    for (declaring.document.symbols) |symbol| {
                        if (symbol.name_offset == script.offset) range = symbol.range;
                    }
                    results[0] = .{ .uri = declaring.uri, .range = range };
                    return .{ .resolved = true, .locations = results };
                }
                if (try self.resourceDefinition(file, index)) |definition| {
                    const results = try self.queries.allocator().alloc(Location, 1);
                    results[0] = definition;
                    return .{ .resolved = true, .locations = results };
                }
            }
            if (token.kind == .identifier and token.start <= offset and offset <= token.end) {
                target = self.resolve(file, index);
                break;
            }
        }
        const key = target orelse return .{ .resolved = false, .locations = &.{} };
        var results: std.ArrayList(Location) = .empty;
        if (key.file == 0) {
            const autoload = self.project.autoloads[key.offset];
            if (definitions) {
                var declaration = Location{ .uri = self.project_uri.?, .range = autoload.range };
                if (self.autoloads.get(std.mem.sliceAsBytes(autoload.name)).?.owner) |owner| {
                    const declaring = self.fileFor(owner.file).?;
                    declaration = .{ .uri = declaring.uri, .range = declaring.document.parsed.script.range };
                    declaration.range.end = declaration.range.start;
                    for (declaring.document.symbols) |symbol| {
                        if (symbol.name_offset == owner.offset) declaration.range = symbol.range;
                    }
                }
                try results.append(self.queries.allocator(), declaration);
            } else {
                try self.ensureReferences();
                if (include_declaration) try results.append(self.queries.allocator(), .{ .uri = self.project_uri.?, .range = autoload.range });
                if (self.reverse.get(key)) |occurrences| try results.appendSlice(self.queries.allocator(), occurrences.items);
            }
            return .{ .resolved = true, .locations = results.items, .autoload = autoload };
        }
        const declaring = self.fileFor(key.file).?;
        if (definitions) {
            for (declaring.snapshot.tokens, 0..) |token, index| {
                if (token.start > key.offset) break;
                if (token.start != key.offset) continue;
                const declaration = self.resolve(declaring, index) orelse continue;
                if (!std.meta.eql(declaration, key)) continue;
                try results.append(self.queries.allocator(), location(declaring, index));
            }
            return .{ .resolved = true, .locations = results.items };
        }
        try self.ensureReferences();
        if (self.reverse.get(key)) |occurrences| {
            for (occurrences.items) |occurrence| {
                const declaration = std.mem.eql(u8, occurrence.uri, declaring.uri) and occurrence.range.start.offset == key.offset;
                if (!include_declaration and declaration) continue;
                try results.append(self.queries.allocator(), occurrence);
            }
        }
        std.mem.sort(Location, results.items, {}, struct {
            fn less(_: void, left: Location, right: Location) bool {
                const order = std.mem.order(u8, left.uri, right.uri);
                return order == .lt or (order == .eq and left.range.start.offset < right.range.start.offset);
            }
        }.less);
        return .{ .resolved = true, .locations = results.items };
    }
};

fn expectNativeContext(store: *Store, uri: []const u8, source: []const u16, expression: []const u16, api: engine_api.Api, owner: ?[]const u8, member_access: bool) !void {
    const offset = std.mem.indexOf(u16, source, expression).? + expression.len;
    const context = try store.nativeContext(uri, offset, api);
    try std.testing.expectEqual(member_access, context.member);
    if (owner) |name| {
        try std.testing.expectEqualStrings(name, context.owner orelse return error.TestUnexpectedResult);
    } else try std.testing.expect(context.owner == null);
}

test "native receiver inference follows script inheritance types and shadowing in both generations" {
    @setEvalBranchQuota(10000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        const api = catalog.value;
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
        const base_uri = try allocator.print("{s}/base.gd", .{root});
        const derived_uri = try allocator.print("{s}/derived.gd", .{root});
        const caller_uri = try allocator.print("{s}/caller.gd", .{root});
        try store.setRoot(root);
        const native_type = if (godot3) "Spatial" else "Node3D";
        try store.put(1, base_uri, try std.unicode.utf8ToUtf16LeAlloc(allocator, try allocator.print("class_name Base\nextends {s}\n", .{native_type})));
        try store.put(2, derived_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Derived\nextends \"res://base.gd\"\nfunc run():\n\tself.queue_free()\n"));
        const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, try allocator.print("extends Derived\nconst Alias = preload(\"res://derived.gd\")\nfunc run(typed: {s}, script: Derived):\n\tvar instance = Alias.new()\n\tinstance.queue_free()\n\ttyped.queue_free()\n\tscript.queue_free()\n\tDerived.new().queue_free()\n\tself.queue_free()\n\tsuper.queue_free()\n\tqueue_free()\n\tunknown.queue_free()\nfunc shadow(Derived, Node):\n\tDerived.queue_free()\n\tNode.queue_free()\n", .{native_type}));
        try store.put(3, caller_uri, source);
        inline for (.{ "instance.queue_free", "typed.queue_free", "script.queue_free", "Derived.new().queue_free", "self.queue_free", "super.queue_free" }) |expression| {
            try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), api, native_type, true);
        }
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("\n\tqueue_free"), api, native_type, false);
        inline for (.{ "unknown.queue_free", "Derived.queue_free", "Node.queue_free" }) |expression| {
            try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), api, null, true);
        }
        try store.put(4, base_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Base\nextends Control\n"));
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("self.queue_free"), api, "Control", true);
        try store.put(5, base_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Base\nextends Derived\n"));
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("self.queue_free"), api, null, true);
        try store.put(6, base_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Base\n"));
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("self.queue_free"), api, if (godot3) "Reference" else "RefCounted", true);
        const nested = std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nclass Inner extends Resource:\n\tfunc run():\n\t\tself.inner_probe()\n\t\tinner_probe()\nclass Nested:\n\tclass Deep extends Control:\n\t\tfunc run():\n\t\t\tself.deep_probe()\nclass Derived extends Inner:\n\tfunc run():\n\t\tself.derived_probe()\nclass Plain:\n\tfunc run():\n\t\tself.plain_probe()\nclass Base extends Control:\n\tpass\nclass LocalDerived extends Base:\n\tfunc run():\n\t\tself.local_probe()\nclass Twin:\n\tpass\nclass Twin:\n\tpass\nclass Ambiguous extends Twin:\n\tfunc run():\n\t\tself.twin_probe()\nclass CycleA extends CycleB:\n\tfunc run():\n\t\tself.cycle_probe()\nclass CycleB extends CycleA:\n\tpass\nclass HolderA:\n\tclass Shared extends Control:\n\t\tfunc run():\n\t\t\tself.first_shared_probe()\nclass HolderB:\n\tclass Shared extends Node:\n\t\tfunc run():\n\t\t\tself.second_shared_probe()\nclass Same extends Control:\n\tclass Same extends Node:\n\t\tfunc run():\n\t\t\tself.nested_same_probe()\n\tfunc run():\n\t\tself.outer_same_probe()\n");
        try store.put(7, caller_uri, nested);
        try expectNativeContext(&store, caller_uri, nested, std.unicode.utf8ToUtf16LeStringLiteral("self.inner_probe"), api, "Resource", true);
        try expectNativeContext(&store, caller_uri, nested, std.unicode.utf8ToUtf16LeStringLiteral("\n\t\tinner_probe"), api, "Resource", false);
        try expectNativeContext(&store, caller_uri, nested, std.unicode.utf8ToUtf16LeStringLiteral("self.deep_probe"), api, "Control", true);
        try expectNativeContext(&store, caller_uri, nested, std.unicode.utf8ToUtf16LeStringLiteral("self.derived_probe"), api, "Resource", true);
        try expectNativeContext(&store, caller_uri, nested, std.unicode.utf8ToUtf16LeStringLiteral("self.plain_probe"), api, if (godot3) "Reference" else "RefCounted", true);
        try expectNativeContext(&store, caller_uri, nested, std.unicode.utf8ToUtf16LeStringLiteral("self.local_probe"), api, "Control", true);
        try expectNativeContext(&store, caller_uri, nested, std.unicode.utf8ToUtf16LeStringLiteral("self.twin_probe"), api, null, true);
        try expectNativeContext(&store, caller_uri, nested, std.unicode.utf8ToUtf16LeStringLiteral("self.cycle_probe"), api, null, true);
        try expectNativeContext(&store, caller_uri, nested, std.unicode.utf8ToUtf16LeStringLiteral("self.first_shared_probe"), api, "Control", true);
        try expectNativeContext(&store, caller_uri, nested, std.unicode.utf8ToUtf16LeStringLiteral("self.second_shared_probe"), api, "Node", true);
        try expectNativeContext(&store, caller_uri, nested, std.unicode.utf8ToUtf16LeStringLiteral("self.nested_same_probe"), api, "Node", true);
        try expectNativeContext(&store, caller_uri, nested, std.unicode.utf8ToUtf16LeStringLiteral("self.outer_same_probe"), api, "Control", true);
        const changed_nested = std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nclass Inner extends Control:\n\tfunc run():\n\t\tself.inner_probe()\n");
        try store.put(8, caller_uri, changed_nested);
        try expectNativeContext(&store, caller_uri, changed_nested, std.unicode.utf8ToUtf16LeStringLiteral("self.inner_probe"), api, "Control", true);
    }
}

test "native instance inference handles constructors and annotated variables" {
    const catalog = try engine_api.load(std.testing.allocator, false);
    defer catalog.deinit();
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nfunc run():\n\tvar created := Control.new()\n\tvar annotated: Control\n\tcreated.show()\n\tannotated.show()\n\tControl.new().show()\n");
    try store.put(1, "caller", source);
    inline for (.{ "created.show", "annotated.show", "Control.new().show" }) |expression| {
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, "Control", true);
    }
}

test "builtin constructor calls reject provably invalid argument lists" {
    @setEvalBranchQuota(20000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Node\nfunc run(unknown):\n" ++
                "\tVector2(1, 2).length()\n\tVector2().length()\n\tVector2(Vector2()).length()\n" ++
                "\tVector2(1).length()\n\tVector2(1, 2, 3).length()\n\tVector2(\"a\").length()\n\tVector2(Vector3()).length()\n" ++
                "\tVector2(unknown).length()\n\tVector2(unknown, 2).length()\n" ++
                "\tColor(1, 2, 3).probe\n\tColor(1, 2, 3, 4, 5).probe\n" ++
                "\tDictionary().size()\n\tDictionary(1).size()\n",
        );
        try store.put(1, "caller", source);
        inline for (.{ "Vector2(1, 2).length", "Vector2().length", "Vector2(Vector2()).length", "Vector2(unknown).length", "Vector2(unknown, 2).length", "Color(1, 2, 3).probe", "Dictionary().size" }) |expression| {
            errdefer std.debug.print("constructor accept case: {s}, godot3={}\n", .{ expression, godot3 });
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, if (std.mem.startsWith(u8, expression, "Vector")) "Vector2" else if (std.mem.startsWith(u8, expression, "Color")) "Color" else "Dictionary", true);
        }
        inline for (.{ "Vector2(1).length", "Vector2(1, 2, 3).length", "Vector2(\"a\").length", "Vector2(Vector3()).length", "Color(1, 2, 3, 4, 5).probe", "Dictionary(1).size" }) |expression| {
            errdefer std.debug.print("constructor reject case: {s}, godot3={}\n", .{ expression, godot3 });
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, null, true);
        }
    }
}

test "constructor checks stay unknown when the resolution budget is exhausted" {
    const allocator = std.testing.allocator;
    const catalog = try engine_api.load(allocator, false);
    defer catalog.deinit();
    var store = Store.init(allocator);
    defer store.deinit();
    const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nfunc run():\n\tVector2(1, 2).length()\n");
    try store.put(1, "caller", source);
    const file = store.files.get("caller").?;
    const dot = for (file.snapshot.tokens, 0..) |token, index| {
        if (token.kind == .punctuation and std.mem.eql(u16, file.document.source[token.start..token.end], std.unicode.utf8ToUtf16LeStringLiteral("."))) break index;
    } else return error.TestExpectedEqual;
    var tree = try receiver_expression.endingAt(allocator, source, file.snapshot.tokens, dot) orelse return error.TestExpectedEqual;
    defer tree.deinit();
    const constructor = tree.nodes.items[tree.root];
    try std.testing.expect(constructor.value == .call);
    try std.testing.expect((try store.expressionValue(&file, &tree, tree.root, catalog.value, store.resolutionDepth() - 1)) == null);
}

test "generic array arguments satisfy array constructor parameters" {
    @setEvalBranchQuota(20000);
    const catalog = try engine_api.load(std.testing.allocator, false);
    defer catalog.deinit();
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const source = std.unicode.utf8ToUtf16LeStringLiteral(
        "extends Node\nfunc run(nodes: Array[Node], names: Array[String]):\n" ++
            "\tArray(nodes).size()\n\tArray(names).size()\n\tArray(1).size()\n" ++
            "\tvar typed: Array[int]\n\ttyped.append(1)\n\ttyped.size()\n" ++
            "\t(1e-5).abs()\n\t(-1.5e+3).abs()\n\t(.5).abs()\n\t(5.).abs()\n",
    );
    try store.put(1, "caller", source);
    try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("Array(nodes).size"), catalog.value, "Array", true);
    try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("Array(names).size"), catalog.value, "Array", true);
    try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("typed.size"), catalog.value, "Array", true);
    inline for (.{ "(1e-5).abs", "(-1.5e+3).abs", "(.5).abs", "(5.).abs" }) |expression| {
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, "float", true);
    }
    try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("Array(1).size"), catalog.value, null, true);
}

test "generic array member resolution preserves the shared depth budget" {
    const catalog = try engine_api.load(std.testing.allocator, false);
    defer catalog.deinit();
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nvar values: Array[Node]\n");
    try store.put(1, "caller", source);
    const file = store.files.get("caller").?;
    const array_index = for (file.snapshot.tokens, 0..) |token, index| {
        if (token.kind == .identifier and Store.is(&file, index, "Array")) break index;
    } else return error.TestExpectedEqual;
    const annotation = Store.typeAnnotation(std.testing.allocator, &file, array_index) orelse return error.TestExpectedEqual;
    const element = annotation.element orelse return error.TestExpectedEqual;
    const base: Store.Value = .{
        .native = "Array",
        .element = .{ .annotation = .{ .file = file.id, .index = element } },
    };
    const method = std.unicode.utf8ToUtf16LeStringLiteral("front");
    const limit = store.resolutionDepth();
    try std.testing.expect((try store.genericArrayMember(base, method, catalog.value, limit - 1)) == null);
    const resolved = (try store.genericArrayMember(base, method, catalog.value, 0)) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("Node", resolved.native.?);
}

test "native postfix inference follows method returns property chains and grouped initializers in both generations" {
    @setEvalBranchQuota(20000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Node\nfunc run(control: Control):\n" ++
                "\tget_tree().root.get_parent()\n" ++
                "\tself.get_tree().root.get_parent()\n" ++
                "\t(Node.new()).get_tree().root.get_parent()\n" ++
                "\tget_node(nested([1], {\"path\": \"(\"})).get_parent().get_tree()\n" ++
                "\tvar tree := get_tree()\n\ttree.root.get_parent()\n" ++
                "\tvar root := (\n\t\tget_tree()\n\t).root\n\troot.get_parent()\n" ++
                "\tvar children: Array[Node] = []\n\tchildren[0].get_tree()\n" ++
                "\tvar typed: Array = []\n\ttyped[0].get_tree()\n" ++
                "\tvar names: Dictionary = {}\n\tnames[\"key\"].get_tree()\n" ++
                "\tvar invalid := get_tree() if condition else unknown\n\tinvalid.root\n" ++
                "\t(get_tree() if condition else unknown).root\n" ++
                "\tget_tree.root\n\tget_tree().root().get_parent()\n" ++
                "\tunknown.get_tree().root\n\tget_node(\"Child\").missing.get_parent()\n" ++
                "\tcontrol.position.length()\n\tcontrol.rect_position.length()\n" ++
                "func shadow(get_tree):\n\tget_tree().root\n",
        );
        try store.put(1, "caller", source);
        const root_type = if (godot3) "Viewport" else "Window";
        inline for (.{ "get_tree().root.get_parent", "self.get_tree().root.get_parent", "(Node.new()).get_tree().root.get_parent", "tree.root.get_parent", "root.get_parent" }) |expression| {
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, root_type, true);
        }
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("get_parent().get_tree"), catalog.value, "Node", true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("children[0].get_tree"), catalog.value, if (godot3) null else "Node", true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("typed[0].get_tree"), catalog.value, null, true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("names[\"key\"].get_tree"), catalog.value, null, true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("control.position"), catalog.value, "Control", true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("control.rect_position"), catalog.value, "Control", true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("control.position.length"), catalog.value, if (godot3) null else "Vector2", true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("control.rect_position.length"), catalog.value, if (godot3) "Vector2" else null, true);
        inline for (.{ "invalid.root", "(get_tree() if condition else unknown).root", "get_tree.root", "get_tree().root().get_parent", "unknown.get_tree().root", "missing.get_parent" }) |expression| {
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, null, true);
        }
        const shadow_offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("get_tree().root")).?;
        try std.testing.expect((try store.nativeContext("caller", shadow_offset + "get_tree().root".len, catalog.value)).owner == null);
    }
}

test "long postfix chains resolve catalog and script owners without consuming recursive lookup depth" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        inline for (.{
            .{ "Node.new()", ".get_parent()", "Node" },
            .{ "self", ".get_tree().root", if (godot3) "Viewport" else "Window" },
            .{ "\"text\"", "[0]", "String" },
            .{ "unknown", ".get_parent()", "" },
        }) |case| {
            var source: std.ArrayList(u16) = .empty;
            defer source.deinit(allocator);
            try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n\t" ++ case[0]));
            for (0..256) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(case[1]));
            try source.append(allocator, '.');
            try store.put(store.revision + 1, "caller", source.items);
            const context = try store.nativeContext("caller", source.items.len, catalog.value);
            try std.testing.expect(context.member);
            if (case[2].len == 0) {
                try std.testing.expect(context.owner == null);
            } else try std.testing.expectEqualStrings(case[2], context.owner orelse return error.TestUnexpectedResult);
        }
        try store.put(store.revision + 1, "chain", std.unicode.utf8ToUtf16LeStringLiteral("class_name Chain\nextends Control\nvar marker: int\nfunc next() -> Chain:\n\treturn self\n"));
        var source: std.ArrayList(u16) = .empty;
        defer source.deinit(allocator);
        try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run(node: Chain):\n\tvar alias = node"));
        for (0..256) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(".next()"));
        try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("\n\talias.marker"));
        try store.put(store.revision + 1, "caller", source.items);
        const query = try store.query(store.revision, "caller", source.items.len, true, true);
        try std.testing.expect(query.resolved);
        try std.testing.expectEqual(@as(usize, 1), query.locations.len);
        try std.testing.expectEqualStrings("chain", query.locations[0].uri);
    }
}

test "script members shadow native method return inference across workspace overlays" {
    @setEvalBranchQuota(10000);
    const catalog = try engine_api.load(std.testing.allocator, false);
    defer catalog.deinit();
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.put(1, "base", std.unicode.utf8ToUtf16LeStringLiteral("class_name Base\nextends Node\n"));
    const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Base\nfunc run(typed: Base):\n\tself.get_tree().root\n\tget_tree().root\n\ttyped.get_tree().root\n\tvar alias := self\n\talias.get_tree().root\n\tvar invalid := Base.new() if condition else unknown\n\tinvalid.get_tree().root\n");
    try store.put(2, "caller", source);
    inline for (.{ "self.get_tree().root", "\n\tget_tree().root", "typed.get_tree().root", "alias.get_tree().root" }) |expression| {
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, "SceneTree", true);
    }
    try store.put(3, "base", std.unicode.utf8ToUtf16LeStringLiteral("class_name Base\nextends Node\nfunc get_tree():\n\treturn null\n"));
    try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("invalid.get_tree().root"), catalog.value, null, true);
    inline for (.{ "self.get_tree().root", "\n\tget_tree().root", "typed.get_tree().root", "alias.get_tree().root" }) |expression| {
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, null, true);
    }
}

test "script return annotations and typed properties resolve in their declaring file and refresh after edits" {
    @setEvalBranchQuota(20000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
        const base_uri = try allocator.print("{s}/base.gd", .{root});
        const caller_uri = try allocator.print("{s}/caller.gd", .{root});
        const target_uri = try allocator.print("{s}/target.gd", .{root});
        try store.setRoot(root);
        try store.put(1, target_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Target\nextends Control\n"));
        const base = std.unicode.utf8ToUtf16LeStringLiteral("class_name Base\nextends Node\nconst Result = preload(\"res://target.gd\")\nvar target: Result\nfunc make() -> Result:\n\treturn null\nfunc inferred():\n\treturn Result.new()\nfunc consistent(flag):\n\tif flag:\n\t\treturn Result.new()\n\treturn Result.new()\nfunc mixed(flag):\n\tif flag:\n\t\treturn Result.new()\n\treturn Node.new()\nfunc scene() -> SceneTree:\n\treturn null\nfunc unknown():\n\treturn null\nfunc wrong() -> Missing:\n\treturn null\nfunc children() -> Array[Target]:\n\treturn []\n");
        try store.put(2, base_uri, base);
        const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Base\nfunc run(typed: Base):\n\tmake().show()\n\tself.make().show()\n\ttyped.make().show()\n\ttyped.inferred().show()\n\ttyped.consistent(true).show()\n\tvar inferred := typed.inferred()\n\tinferred.show()\n\ttyped.mixed(true).show()\n\ttyped.target.show()\n\ttyped.scene().root.get_parent()\n\tvar result := typed.make()\n\tresult.show()\n\ttyped.unknown().show()\n\ttyped.wrong().show()\n\ttyped.children().show()\nfunc shadow(make):\n\tmake().show()\n");
        try store.put(3, caller_uri, source);
        inline for (.{
            "\n\tmake().show",             "self.make().show", "typed.make().show", "typed.inferred().show",
            "typed.consistent(true).show", "inferred.show",    "typed.target.show", "result.show",
        }) |expression| {
            try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, "Control", true);
        }
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("typed.mixed(true).show"), catalog.value, null, true);
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("typed.scene().root.get_parent"), catalog.value, if (godot3) "Viewport" else "Window", true);
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("typed.children().show"), catalog.value, if (godot3) null else "Array", true);
        inline for (.{ "typed.unknown().show", "typed.wrong().show", "func shadow(make):\n\tmake().show" }) |expression| {
            try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, null, true);
        }
        try store.put(4, target_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Target\nextends Resource\n"));
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("typed.make().show"), catalog.value, "Resource", true);
        try store.put(5, base_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Base\nextends Node\nfunc make():\n\treturn null\n"));
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("typed.make().show"), catalog.value, null, true);
        try store.put(6, base_uri, base);
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("typed.make().show"), catalog.value, "Resource", true);
        try store.remove(7, target_uri);
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("typed.make().show"), catalog.value, null, true);
    }
}

test "inferred script returns require coverage and ignore nested or unreachable returns" {
    @setEvalBranchQuota(30000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const uri = try arena.allocator().print("{s}/factory.gd", .{root});
        const caller = try arena.allocator().print("{s}/caller.gd", .{root});
        const factory = std.unicode.utf8ToUtf16LeStringLiteral(
            "class_name Factory\n" ++
                "func partial(flag):\n    if flag:\n        return Control.new()\n" ++
                "func exhaustive(flag):\n    if flag:\n        return Control.new()\n    else:\n        return Control.new()\n" ++
                "func dead():\n    return Control.new()\n    return Resource.new()\n" ++
                "func nested():\n    var callback = func():\n        return Resource.new()\n    return Control.new()\n" ++
                "func loop_only(items):\n    for item in items:\n        return Control.new()\n" ++
                "func after_loop(items):\n    for item in items:\n        break\n        return Resource.new()\n    return Control.new()\n" ++
                "func mixed(flag):\n    if flag:\n        return Resource.new()\n    return Control.new()\n" ++
                "func captured(value):\n    match value:\n        var capture:\n            return Control.new()\n",
        );
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "func run(factory: Factory):\n" ++
                "    factory.partial(true).show()\n    factory.exhaustive(true).show()\n" ++
                "    factory.dead().show()\n    factory.nested().show()\n" ++
                "    factory.loop_only([]).show()\n    factory.after_loop([]).show()\n    factory.mixed(true).show()\n" ++
                "    factory.captured(null).show()\n",
        );
        try store.setRoot(root);
        try store.put(1, uri, factory);
        try store.put(2, caller, source);
        inline for (.{ "factory.exhaustive(true).show", "factory.dead().show", "factory.nested().show", "factory.after_loop([]).show" }) |expression| {
            try expectNativeContext(&store, caller, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, "Control", true);
        }
        inline for (.{ "factory.partial(true).show", "factory.loop_only([]).show", "factory.mixed(true).show", "factory.captured(null).show" }) |expression| {
            try expectNativeContext(&store, caller, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, null, true);
        }
        try store.put(3, uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Factory\nfunc exhaustive(flag):\n    if flag:\n        return Control.new()\n"));
        try expectNativeContext(&store, caller, source, std.unicode.utf8ToUtf16LeStringLiteral("factory.exhaustive(true).show"), catalog.value, null, true);
        try store.put(4, uri, factory);
        try expectNativeContext(&store, caller, source, std.unicode.utf8ToUtf16LeStringLiteral("factory.exhaustive(true).show"), catalog.value, "Control", true);
    }
}

test "function return inference stops at direct and cross-file call cycles" {
    @setEvalBranchQuota(30000);
    inline for (.{ true, false }) |godot3| {
        const allocator = std.testing.allocator;
        const catalog = try engine_api.load(allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
        try store.setRoot(root);
        try store.put(1, root ++ "/first.gd", std.unicode.utf8ToUtf16LeStringLiteral(
            "class_name First\n" ++
                "func direct():\n    return direct()\n" ++
                "func mutual():\n    return Second.new().mutual()\n" ++
                "func annotated() -> Control:\n    return annotated()\n" ++
                "func independent(flag):\n    if flag:\n        return (self.leaf() if flag else leaf()).get_parent()\n    return Node.new()\n" ++
                "func leaf():\n    return Control.new()\n",
        ));
        try store.put(2, root ++ "/second.gd", std.unicode.utf8ToUtf16LeStringLiteral(
            "class_name Second\nfunc mutual():\n    return First.new().mutual()\n",
        ));
        const uri = root ++ "/caller.gd";
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "func run(factory: First):\n" ++
                "    factory.direct().show()\n" ++
                "    factory.mutual().show()\n" ++
                "    factory.annotated().show()\n" ++
                "    factory.independent(true).show()\n",
        );
        try store.put(3, uri, source);
        inline for (.{ "factory.direct().show", "factory.mutual().show" }) |expression| {
            try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, null, true);
        }
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("factory.annotated().show"), catalog.value, "Control", true);
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("factory.independent(true).show"), catalog.value, "Node", true);
        try store.put(4, root ++ "/second.gd", std.unicode.utf8ToUtf16LeStringLiteral(
            "class_name Second\nfunc mutual():\n    return Control.new()\n",
        ));
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("factory.mutual().show"), catalog.value, "Control", true);
    }
}

test "operator and conditional expressions carry only established result types into queries" {
    @setEvalBranchQuota(30000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        const uri = "file:///expressions.gd";
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "func make(flag):\n    return Control.new() if flag else Control.new()\n" ++
                "func run(flag):\n" ++
                "    (Control.new() if flag else Control.new()).show()\n" ++
                "    (Button.new() if flag else Control.new()).show()\n" ++
                "    (Control.new() if flag else Node.new()).get_parent()\n" ++
                "    (Node.new() if flag else Resource.new()).get_parent()\n" ++
                "    var choice := Control.new() if flag else Control.new()\n    choice.show()\n" ++
                "    var widened := Button.new() if flag else Control.new()\n    widened.show()\n" ++
                "    var message := 'hello' + ' world'\n    message.length()\n" ++
                "    (1 + 2 * 3).probe\n    (1 + 2.5).probe\n    (-3).probe\n" ++
                "    (2 / 3).probe\n    (2.0 / 3).probe\n    (2 ** 3).probe\n" ++
                "    (1 < 2 and not false).probe\n    (1 << 2).probe\n" ++
                "    ('value %s' % 1).length()\n    (1 + 'text').probe\n" ++
                "    make(flag).show()\n",
        );
        try store.put(1, uri, source);
        inline for (.{ "(Control.new() if flag else Control.new()).show", "(Button.new() if flag else Control.new()).show", "choice.show", "widened.show", "make(flag).show" }) |expression| {
            try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, "Control", true);
        }
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("(Control.new() if flag else Node.new()).get_parent"), catalog.value, "Node", true);
        inline for (.{ "message.length", "('value %s' % 1).length" }) |expression| {
            try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, "String", true);
        }
        inline for (.{ "(1 + 2 * 3).probe", "(-3).probe", "(2 / 3).probe", "(1 << 2).probe" }) |expression| {
            try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, "int", true);
        }
        inline for (.{ "(1 + 2.5).probe", "(2.0 / 3).probe" }) |expression| {
            try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, "float", true);
        }
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("(1 < 2 and not false).probe"), catalog.value, "bool", true);
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("(2 ** 3).probe"), catalog.value, if (godot3) null else "int", true);
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("(Node.new() if flag else Resource.new()).get_parent"), catalog.value, null, true);
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("(1 + 'text').probe"), catalog.value, null, true);
    }
}

test "workspace receivers infer booleans only for supported Variant equality pairs" {
    @setEvalBranchQuota(30000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        const uri = "file:///equality.gd";
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Node\nfunc run(unknown):\n" ++
                "    ([] == []).probe\n    ({} != {}).probe\n    (1 == 2.0).probe\n" ++
                "    (self != (null)).probe\n    (Node.new() == Control.new()).probe\n" ++
                "    (NodePath('child') == 'child').probe\n    ('child' != StringName('child')).probe\n" ++
                "    (PoolIntArray() == PoolIntArray()).probe\n    (PackedInt32Array() == PackedInt32Array()).probe\n" ++
                "    (1 == 'text').probe\n    (unknown != null).probe\n",
        );
        try store.put(1, uri, source);
        const cases = .{
            .{ "([] == []).probe", true },
            .{ "({} != {}).probe", true },
            .{ "(1 == 2.0).probe", true },
            .{ "(self != (null)).probe", true },
            .{ "(Node.new() == Control.new()).probe", true },
            .{ "(NodePath('child') == 'child').probe", godot3 },
            .{ "('child' != StringName('child')).probe", !godot3 },
            .{ "(PoolIntArray() == PoolIntArray()).probe", godot3 },
            .{ "(PackedInt32Array() == PackedInt32Array()).probe", !godot3 },
            .{ "(1 == 'text').probe", false },
            .{ "(unknown != null).probe", false },
        };
        inline for (cases) |case| {
            try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral(case[0]), catalog.value, if (case[1]) "bool" else null, true);
        }
    }
}

test "workspace receivers resolve membership operands like equality and reject unregistered pairs" {
    @setEvalBranchQuota(30000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        const uri = "file:///membership.gd";
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Node\nfunc run(unknown, items: Array, names: Dictionary, text: String):\n" ++
                "    ('child' in 'parent/child').probe\n    (1 in items).probe\n" ++
                "    (unknown in names).probe\n    (self in names).probe\n" ++
                "    ('visible' in self).probe\n    (1 in self).probe\n" ++
                "    (1 in text).probe\n    (Vector2(1, 2) in PackedVector2Array()).probe\n",
        );
        try store.put(1, uri, source);
        const cases = .{
            .{ "('child' in 'parent/child').probe", true },
            .{ "(1 in items).probe", true },
            .{ "(unknown in names).probe", false },
            .{ "(self in names).probe", true },
            // Godot 4 only registers String/StringName property names for
            // Object; Godot 3 accepts any index type through Variant::in.
            .{ "('visible' in self).probe", true },
            .{ "(1 in self).probe", godot3 },
            .{ "(1 in text).probe", false },
            .{ "(Vector2(1, 2) in PackedVector2Array()).probe", !godot3 },
        };
        inline for (cases) |case| {
            try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral(case[0]), catalog.value, if (case[1]) "bool" else null, true);
        }
    }
}

test "content test infers bool for registered membership pairs and stays unresolved otherwise" {
    @setEvalBranchQuota(30000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        const uri = "file:///content_test.gd";
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Node\nfunc run(items: Array, text: String, unknown):\n" ++
                "    (1 not in items).probe\n    (unknown not in items).probe\n" ++
                "    (1 not in text).probe\n    (1 + 1 not in items).probe\n",
        );
        try store.put(1, uri, source);
        const cases = .{
            .{ "(1 not in items).probe", true },
            .{ "(unknown not in items).probe", false },
            .{ "(1 not in text).probe", false },
            .{ "(1 + 1 not in items).probe", true },
        };
        inline for (cases) |case| {
            try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral(case[0]), catalog.value, if (case[1]) "bool" else null, true);
        }
    }
}

test "await evaluates to its operand type while signals and Godot 3 yield stay unknown" {
    @setEvalBranchQuota(30000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        const uri = "file:///await.gd";
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Node\nsignal finished\n" ++
                "func make():\n    return Control.new()\n" ++
                "func run():\n" ++
                "    (await make()).show()\n" ++
                "    (await finished).show()\n" ++
                "    (yield(make(), 'finished')).show()\n" ++
                "    (await make()).get_parent().show()\n",
        );
        try store.put(1, uri, source);
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("(await make()).show"), catalog.value, if (godot3) null else "Control", true);
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("(await make()).get_parent"), catalog.value, if (godot3) null else "Control", true);
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("(await finished).show"), catalog.value, null, true);
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("(yield(make(), 'finished')).show"), catalog.value, null, true);
    }
}

test "compound expression results follow generation rules through cross file factories and edits" {
    @setEvalBranchQuota(30000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        const factory_uri = "file:///math_factory.gd";
        const uri = "file:///math_caller.gd";
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "func run(factory: MathFactory):\n" ++
                "    factory.make().length()\n    var alias := factory.make()\n    alias.length()\n" ++
                "    (Vector2(1, 2) * Transform2D()).length()\n" ++
                "    (Vector2i(1, 2) * 0.5).length()\n" ++
                "    (+Color()).probe\n    (-Color()).probe\n" ++
                "    (Transform2D() + Transform2D()).probe\n    (-Transform2D()).probe\n" ++
                "    (~1 ^ 2).probe\n    (~1.0).probe\n",
        );
        try store.put(1, factory_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name MathFactory\nfunc make():\n    return Transform2D() * Vector2(1, 2)\n"));
        try store.put(2, uri, source);
        inline for (.{ "factory.make().length", "alias.length" }) |expression| {
            try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, "Vector2", true);
        }
        inline for (.{ "(Vector2(1, 2) * Transform2D()).length", "(Vector2i(1, 2) * 0.5).length" }) |expression| {
            try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, if (godot3) null else "Vector2", true);
        }
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("(+Color()).probe"), catalog.value, if (godot3) null else "Color", true);
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("(-Color()).probe"), catalog.value, "Color", true);
        try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral("(~1 ^ 2).probe"), catalog.value, "int", true);
        inline for (.{ "(Transform2D() + Transform2D()).probe", "(-Transform2D()).probe", "(~1.0).probe" }) |expression| {
            try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, null, true);
        }
        try store.put(3, factory_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name MathFactory\nfunc make():\n    return Transform2D() + Transform2D()\n"));
        inline for (.{ "factory.make().length", "alias.length" }) |expression| {
            try expectNativeContext(&store, uri, source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, null, true);
        }
    }
}

test "casts constructors utility returns and literal types share the selected generation and respect shadows" {
    @setEvalBranchQuota(30000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Node\nfunc run(value):\n" ++
                "\t(value as Control).show()\n\tvar casted := value as Control\n\tcasted.show()\n" ++
                "\t(value as Array[Control])[0].show()\n\t(value as Dictionary[String, Control])[0].show()\n" ++
                "\tVector2(1, 2).length()\n\tvar constructed := String(1)\n\tconstructed.length()\n" ++
                "\tDictionary().size()\n\tNode().get_tree()\n\tStringName(\"name\").length()\n" ++
                "\tPoolVector2Array().size()\n\tPackedVector2Array().size()\n" ++
                "\tstr(value).length()\n\tvar converted := str(value)\n\tconverted.length()\n\tprint(value).show()\n" ++
                "\t\"text\".length()\n\tvar literal := \"emoji 😀\"\n\tliteral.length()\n" ++
                "\t(42).probe\n\t(0xFF_FF).probe\n\t(0b10_10).probe\n\t(1.25e2).probe\n\t(1E+3).probe\n\t(true).probe\n" ++
                "\t(1invalid).probe\n\t(1__2).probe\n\t(1.2.3).probe\n\t(null).probe\n\t(0b12).probe\n" ++
                "\tvar unfinished := \"missing\n\tunfinished.length()\n\t(^\"Node\").length()\n" ++
                "\t(^\"Node\").get_name_count()\n\tvar prefixed := &\"name\"\n\tprefixed.length()\n" ++
                "\t(@\"Node/Child\").get_name_count()\n\tr\"raw\".length()\n" ++
                "\t(value as Variant).show()\n\t(value as Missing).show()\n\t(value as Control.Invalid).show()\n" ++
                "\tvar instance := Control.new()\n\t(value as instance).show()\n" ++
                "func shadow(Control, Vector2, str):\n\t(value as Control).show()\n\tVector2(1, 2).length()\n\tstr(1).length()\n",
        );
        try store.put(1, "caller", source);
        inline for (.{
            .{ "(value as Control).show", "Control" }, .{ "casted.show", "Control" },
            .{ "Vector2(1, 2).length", "Vector2" },    .{ "str(value).length", "String" },
            .{ "converted.length", "String" },         .{ "\"text\".length", "String" },
            .{ "literal.length", "String" },           .{ "Dictionary().size", "Dictionary" },
            .{ "(42).probe", "int" },                  .{ "(0xFF_FF).probe", "int" },
            .{ "(0b10_10).probe", "int" },             .{ "(1.25e2).probe", "float" },
            .{ "(1E+3).probe", "float" },              .{ "(true).probe", "bool" },
        }) |case| {
            errdefer std.debug.print("cast case: {s}, godot3={}\n", .{ case[0], godot3 });
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(case[0]), catalog.value, case[1], true);
        }
        // Godot 4 rejects String(1); Godot 3 accepts it through an implicit conversion.
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("constructed.length"), catalog.value, if (godot3) "String" else null, true);
        inline for (.{ "(value as Array[Control])[0].show", "(value as Dictionary[String, Control])[0].show" }) |expression| {
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, if (godot3) null else "Control", true);
        }
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("StringName(\"name\").length"), catalog.value, if (godot3) null else "StringName", true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("PoolVector2Array().size"), catalog.value, if (godot3) "PoolVector2Array" else null, true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("PackedVector2Array().size"), catalog.value, if (godot3) null else "PackedVector2Array", true);
        inline for (.{ "Node().get_tree", "print(value).show", "(1invalid).probe", "(1.2.3).probe", "(null).probe", "unfinished.length", "(value as Variant).show", "(value as Missing).show", "(value as Control.Invalid).show", "(value as instance).show", "func shadow(Control, Vector2, str):\n\t(value as Control).show", "\n\tVector2(1, 2).length()\n\tstr(1).length" }) |expression| {
            errdefer std.debug.print("Unresolved expression case: {s}, godot3={}\n", .{ expression, godot3 });
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, null, true);
        }
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("(^\"Node\").get_name_count"), catalog.value, if (godot3) null else "NodePath", true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("prefixed.length"), catalog.value, if (godot3) null else "StringName", true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("(@\"Node/Child\").get_name_count"), catalog.value, if (godot3) "NodePath" else null, true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("r\"raw\".length"), catalog.value, if (godot3) null else "String", true);
        inline for (.{ .{ "(1__2).probe", "int" }, .{ "(0b12).probe", "int" } }) |case| {
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(case[0]), catalog.value, if (godot3) case[1] else null, true);
        }
        const shadow = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("Vector2(1, 2).length")).? + "Vector2(1, 2).length".len;
        try std.testing.expect((try store.nativeContext("caller", shadow, catalog.value)).owner == null);
    }
}

test "pool and packed array subscripts propagate generation-specific catalog element types" {
    @setEvalBranchQuota(12000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "func run(legacy: PoolStringArray, modern: PackedStringArray):\n" ++
                "\tvar alias := legacy\n\talias[0].length()\n\tmodern[0].length()\n" ++
                "\tPoolVector2Array()[0].length()\n\tPackedVector2Array()[0].length()\n" ++
                "\tPoolByteArray()[0].probe\n\tPackedInt64Array()[0].probe\n" ++
                "\tPoolRealArray()[0].probe\n\tPackedFloat64Array()[0].probe\n" ++
                "\tPackedVector4Array()[0].length()\n\tPackedVector4Array()[0][0].probe\n" ++
                "\tstr(legacy).split(\",\")[0].length()\n",
        );
        try store.put(1, "caller", source);
        inline for (.{
            .{ "alias[0].length", "String", true },                  .{ "modern[0].length", "String", false },
            .{ "PoolVector2Array()[0].length", "Vector2", true },    .{ "PackedVector2Array()[0].length", "Vector2", false },
            .{ "PoolByteArray()[0].probe", "int", true },            .{ "PackedInt64Array()[0].probe", "int", false },
            .{ "PoolRealArray()[0].probe", "float", true },          .{ "PackedFloat64Array()[0].probe", "float", false },
            .{ "PackedVector4Array()[0].length", "Vector4", false }, .{ "PackedVector4Array()[0][0].probe", "float", false },
        }) |case| {
            const expected = if (case[1].len != 0 and case[2] == godot3) case[1] else null;
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(case[0]), catalog.value, expected, true);
        }
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("str(legacy).split(\",\")[0].length"), catalog.value, "String", true);
    }
}

test "scalar builtin subscripts infer stable Godot generation-specific element types" {
    @setEvalBranchQuota(12000);
    inline for (.{
        .{ true, "Vector2(1, 2)[0].probe", "float" },
        .{ true, "Vector3(1, 2, 3)[0].probe", "float" },
        .{ false, "Vector2i(1, 2)[0].probe", "int" },
        .{ false, "Vector3i(1, 2, 3)[0].probe", "int" },
        .{ false, "Vector4(1, 2, 3, 4)[0].probe", "float" },
        .{ false, "Vector4i(1, 2, 3, 4)[0].probe", "int" },
        .{ false, "Color()[0].probe", "" },
        .{ false, "Transform3D()[0].probe", "" },
    }) |case| {
        const catalog = try engine_api.load(std.testing.allocator, case[0]);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        const source = std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\t" ++ case[1] ++ "\n");
        try store.put(1, "caller", source);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(case[1]), catalog.value, if (case[2].len == 0) null else case[2], true);
    }
}

test "script cast targets follow constant type aliases and invalidate across file changes" {
    @setEvalBranchQuota(30000);
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
        const target_uri = try arena.allocator().print("{s}/target.gd", .{root});
        const caller_uri = try arena.allocator().print("{s}/caller.gd", .{root});
        try store.setRoot(root);
        const target = std.unicode.utf8ToUtf16LeStringLiteral("class_name Result\nextends Control\nvar health: int\n");
        try store.put(1, target_uri, target);
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "const Alias = preload(\"res://target.gd\")\nconst Copied = Alias\n" ++
                "const Instance = Alias.new()\nfunc run(value):\n\t(value as Result).health\n\t(value as Copied).health\n" ++
                "\tvar casted := value as Alias\n\tcasted.health\n\t(value as Instance).health\n" ++
                "func shadow(Result):\n\t(value as Result).health\n",
        );
        try store.put(2, caller_uri, source);
        inline for (.{ "(value as Result).health", "(value as Copied).health", "casted.health" }) |expression| {
            const units = std.unicode.utf8ToUtf16LeStringLiteral(expression);
            const offset = std.mem.indexOf(u16, source, units).? + units.len;
            const definition = try store.query(2, caller_uri, offset, true, true);
            try std.testing.expectEqual(@as(usize, 1), definition.locations.len);
            try std.testing.expectEqualStrings(target_uri, definition.locations[0].uri);
            const completions = try store.completions(caller_uri, offset);
            try std.testing.expectEqual(@as(usize, 1), completions.len);
        }
        const health = std.mem.indexOf(u16, target, std.unicode.utf8ToUtf16LeStringLiteral("health")).? + 2;
        const references = try store.query(2, target_uri, health, false, true);
        try std.testing.expectEqual(@as(usize, 4), references.locations.len);
        inline for (.{ "(value as Instance).health", "func shadow(Result):\n\t(value as Result).health" }) |expression| {
            const units = std.unicode.utf8ToUtf16LeStringLiteral(expression);
            const offset = std.mem.indexOf(u16, source, units).? + units.len;
            try std.testing.expect(!(try store.query(2, caller_uri, offset, true, true)).resolved);
        }
        const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("casted.health")).? + "casted.health".len;
        try store.put(3, target_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Result\nextends Control\n"));
        try std.testing.expect(!(try store.query(3, caller_uri, offset, true, true)).resolved);
        try store.put(4, target_uri, target);
        try std.testing.expect((try store.query(4, caller_uri, offset, true, true)).resolved);
        try store.remove(5, target_uri);
        try std.testing.expect(!(try store.query(5, caller_uri, offset, true, true)).resolved);
    }
}

test "constant script type aliases resolve through long chains without recursive alias walks" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    try store.setRoot(root);
    const target_uri = if (@import("builtin").os.tag == .windows) "file:///E:/project/target.gd" else "file:///project/target.gd";
    const caller_uri = if (@import("builtin").os.tag == .windows) "file:///E:/project/caller.gd" else "file:///project/caller.gd";
    try store.put(1, target_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Result\nextends Control\nvar health: int\n"));
    var source: std.ArrayList(u16) = .empty;
    defer source.deinit(std.testing.allocator);
    try source.appendSlice(std.testing.allocator, std.unicode.utf8ToUtf16LeStringLiteral("const Alias0 = preload(\"res://target.gd\")\n"));
    for (1..201) |alias| {
        const line = try std.fmt.allocPrint(std.testing.allocator, "const Alias{d} = Alias{d}\n", .{ alias, alias - 1 });
        defer std.testing.allocator.free(line);
        const units = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, line);
        defer std.testing.allocator.free(units);
        try source.appendSlice(std.testing.allocator, units);
    }
    try source.appendSlice(std.testing.allocator, std.unicode.utf8ToUtf16LeStringLiteral("func run(value):\n\t(value as Alias200).health\n"));
    try store.put(2, caller_uri, source.items);
    const expression = std.unicode.utf8ToUtf16LeStringLiteral("(value as Alias200).health");
    const offset = std.mem.indexOf(u16, source.items, expression).? + expression.len;
    const definition = try store.query(2, caller_uri, offset, true, true);
    try std.testing.expect(definition.resolved);
    try std.testing.expectEqual(@as(usize, 1), definition.locations.len);
    try std.testing.expectEqualStrings(target_uri, definition.locations[0].uri);
}

test "cyclic constant value aliases stop at the active declaration" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/target.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nvar marker: int\n"));
        var source: std.ArrayList(u16) = .empty;
        defer source.deinit(allocator);
        const aliases = 256;
        for (0..aliases) |index| {
            const next = (index + 1) % aliases;
            const line = try std.fmt.allocPrint(allocator, "const Alias{d} = Alias{d}\n", .{ index, next });
            const units = try std.unicode.utf8ToUtf16LeAlloc(allocator, line);
            try source.appendSlice(allocator, units);
            allocator.free(units);
            allocator.free(line);
        }
        try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\tAlias0.marker\n"));
        try store.put(2, root ++ "/caller.gd", source.items);
        const expression = std.unicode.utf8ToUtf16LeStringLiteral("Alias0.marker");
        const offset = std.mem.indexOf(u16, source.items, expression).? + expression.len;
        try std.testing.expect(!(try store.query(2, root ++ "/caller.gd", offset, true, true)).resolved);
    }
}

test "typed containers retain element types across annotations native returns and inferred aliases" {
    @setEvalBranchQuota(30000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        // Container arguments nest on an explicit frame stack, so an
        // annotation deeper than the old 32-level recursion cap still parses.
        var deep_source: std.ArrayList(u16) = .empty;
        defer deep_source.deinit(std.testing.allocator);
        try deep_source.appendSlice(std.testing.allocator, std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nvar deep: "));
        for (0..40) |_| try deep_source.appendSlice(std.testing.allocator, std.unicode.utf8ToUtf16LeStringLiteral("Array["));
        try deep_source.appendSlice(std.testing.allocator, std.unicode.utf8ToUtf16LeStringLiteral("Control"));
        for (0..40) |_| try deep_source.append(std.testing.allocator, ']');
        try deep_source.appendSlice(std.testing.allocator, std.unicode.utf8ToUtf16LeStringLiteral("\nfunc run():\n\tdeep[0].show()\n"));
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Node\nvar nodes: Array[Node]\nvar values: Dictionary[String, Control]\n" ++
                "var named_keys: Dictionary[StringName, Control]\nvar number_keys: Dictionary[int, Node]\nvar class_keys: Dictionary[Node, Control]\n" ++
                "func run(parameter: Array[Control]):\n" ++
                "\tnodes.size()\n\tnodes[0].get_tree()\n\tvalues.size()\n\tvalues[\"key\"].show()\n" ++
                "\tvalues.title.show()\n\tnamed_keys.title.show()\n\tnumber_keys.title.get_tree()\n\tclass_keys.title.show()\n" ++
                "\tparameter[0].show()\n\tvar alias := values\n\talias[\"key\"].show()\n" ++
                "\tget_children().size()\n\tget_children()[0].get_tree()\n" ++
                "\tvar children := get_children()\n\tchildren[0].get_tree()\n" ++
                "\tvar first := children[0]\n\tfirst.get_tree()\n" ++
                "\tparameter.front().show()\n\tparameter.back().show()\n\tget_children().front().get_tree()\n" ++
                "\tvar picked := parameter.get(1)\n\tpicked.show()\n" ++
                "\tvar primitive: Array[Vector2]\n\tprimitive[0].length()\n" ++
                "\tvar unknown: Array[Missing]\n\tunknown[0].show()\n" ++
                "\tvar dynamic: Array[Variant]\n\tdynamic[0].show()\n" ++
                "\tvar untyped: Array\n\tuntyped[0].show()\n" ++
                "\tvar nested: Array[Array[Node]]\n\tnested[0][0].get_tree()\n" ++
                "\tvar rows: Dictionary[String, Array[Control]]\n\trows[\"row\"][0].show()\n" ++
                "\tvar mixed: Array[Dictionary[String, Node]]\n\tmixed[0][\"key\"].get_tree()\n" ++
                "\tvar deep: Array[Dictionary[String, Array[Control]]]\n\tdeep[0][\"row\"][0].show()\n" ++
                "\tvar invalid: Dictionary[Node]\n\tinvalid[0].get_tree()\n" ++
                "\tvar empty: Array[]\n\tempty[0].get_tree()\n" ++
                "\tvar dotted: Array[Node].Invalid\n\tdotted[0].get_tree()\n" ++
                "func shadow(nodes):\n\tnodes[0].get_tree()\n",
        );
        try store.put(1, "caller", source);
        try store.put(2, "deep", deep_source.items);
        try expectNativeContext(&store, "deep", deep_source.items, std.unicode.utf8ToUtf16LeStringLiteral("deep[0].show"), catalog.value, if (godot3) null else "Array", true);
        inline for (.{ "nodes.size", "get_children().size" }) |expression| {
            const expected: ?[]const u8 = if (std.mem.eql(u8, expression, "nodes.size") and godot3) null else "Array";
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, expected, true);
        }
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("values.size"), catalog.value, if (godot3) null else "Dictionary", true);
        inline for (.{ "nodes[0].get_tree", "get_children()[0].get_tree", "children[0].get_tree", "first.get_tree" }) |expression| {
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, if (godot3) null else "Node", true);
        }
        inline for (.{ "values[\"key\"].show", "parameter[0].show", "alias[\"key\"].show", "rows[\"row\"][0].show", "deep[0][\"row\"][0].show" }) |expression| {
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, if (godot3) null else "Control", true);
        }
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("nested[0][0].get_tree"), catalog.value, if (godot3) null else "Node", true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("mixed[0][\"key\"].get_tree"), catalog.value, if (godot3) null else "Node", true);
        inline for (.{ "values.title.show", "named_keys.title.show" }) |expression| {
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, if (godot3) null else "Control", true);
        }
        inline for (.{ "number_keys.title.get_tree", "class_keys.title.show" }) |expression| {
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, null, true);
        }
        inline for (.{ "parameter.front().show", "parameter.back().show", "picked.show" }) |expression| {
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, if (godot3) null else "Control", true);
        }
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("get_children().front().get_tree"), catalog.value, if (godot3) null else "Node", true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("primitive[0].length"), catalog.value, if (godot3) null else "Vector2", true);
        inline for (.{ "unknown[0].show", "dynamic[0].show", "untyped[0].show", "invalid[0].get_tree", "empty[0].get_tree", "dotted[0].get_tree", "func shadow(nodes):\n\tnodes[0].get_tree" }) |expression| {
            errdefer std.debug.print("Unresolved container case: {s}, godot3={}\n", .{ expression, godot3 });
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, null, true);
        }
    }
}

test "deep typed container references resolve without consuming the native stack" {
    const allocator = std.testing.allocator;
    const catalog = try engine_api.load(allocator, false);
    defer catalog.deinit();
    var store = Store.init(allocator);
    defer store.deinit();
    store.setGodot3(false);
    const levels = 1024;
    var source: std.ArrayList(u16) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nvar nested: "));
    for (0..levels) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("Array["));
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("Control"));
    for (0..levels) |_| try source.append(allocator, ']');
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("\nfunc run():\n\tnested"));
    for (0..levels) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(".front()"));
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(".show()\n"));
    try store.put(1, "deep_containers", source.items);
    const offset = std.mem.indexOf(u16, source.items, std.unicode.utf8ToUtf16LeStringLiteral("show")).?;
    const context = try store.nativeContext("deep_containers", offset, catalog.value);
    try std.testing.expect(context.member);
    try std.testing.expectEqualStrings("Control", context.owner.?);
}

test "literal containers select exact elements through aliases nested keys and generation catalogs" {
    @setEvalBranchQuota(30000);
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "func run(index):\n" ++
                "\tvar nodes := [Control.new(), Vector2()]\n\tvar alias := nodes\n" ++
                "\tvar nested := {name = [Control.new()], other = Vector2()}\n" ++
                "\tvar cycle := cycle\n" ++
                "\t[].size\n\t{}.size\n\t[Control.new(), Vector2()][0].show\n" ++
                "\tnodes[1].length\n\talias[0].show\n\tnested.name[0].show\n" ++
                "\tnested['other'].length\n\t[[Control.new()]][0][0].show\n" ++
                "\tnodes[index].show\n\tnodes[2].show\n\tcycle[0].show\n" ++
                "\t{'key': Control.new(), index: Node.new()}['key'].show\n" ++
                "\t[Spatial.new()][0].show\n\t[Node3D.new()][0].show\n",
        );
        try store.put(1, "caller", source);
        inline for (.{
            .{ "[].size", "Array" },                              .{ "{}.size", "Dictionary" },
            .{ "[Control.new(), Vector2()][0].show", "Control" }, .{ "nodes[1].length", "Vector2" },
            .{ "alias[0].show", "Control" },                      .{ "nested.name[0].show", "Control" },
            .{ "nested['other'].length", "Vector2" },             .{ "[[Control.new()]][0][0].show", "Control" },
        }) |case| {
            errdefer std.debug.print("literal receiver: {s}\n", .{case[0]});
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(case[0]), catalog.value, case[1], true);
        }
        inline for (.{ "nodes[index].show", "nodes[2].show", "cycle[0].show", "{'key': Control.new(), index: Node.new()}['key'].show" }) |expression| {
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, null, true);
        }
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("[Spatial.new()][0].show"), catalog.value, if (godot3) "Spatial" else null, true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("[Node3D.new()][0].show"), catalog.value, if (godot3) null else "Node3D", true);
    }
}

test "literal container inference ignores elements with writes through bindings and aliases" {
    @setEvalBranchQuota(30000);
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "func run(flag):\n" ++
                "\tvar nodes := [Control.new()]\n" ++
                "\tvar alias := nodes\n\tvar second = alias\n" ++
                "\tvar untouched := [Control.new()]\n\tuntouched.size()\n" ++
                "\tsecond.size()\n\tnodes[0].show()\n" ++
                "\tif flag:\n\t\tsecond[0] = Node.new()\n" ++
                "\tnodes[0].hide()\n\talias[0].hide()\n\tuntouched[0].hide()\n" ++
                "\tvar named := ({unit = Control.new()})\n" ++
                "\tvar dict = named\n\tdict.unit = Node.new()\n\tnamed.unit.show()\n" ++
                "\tvar items := [Control.new()]\n\titems.clear()\n\titems[0].show()\n" ++
                "\tvar reassigned := [Control.new()]\n\treassigned = [Node.new()]\n\treassigned[0].show()\n",
        );
        try store.put(1, "caller", source);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("untouched[0].hide"), catalog.value, "Control", true);
        try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral("items.clear"), catalog.value, "Array", true);
        inline for (.{ "nodes[0].show", "nodes[0].hide", "alias[0].hide", "named.unit.show", "items[0].show", "reassigned[0].show" }) |expression| {
            errdefer std.debug.print("Stale literal container: {s}, godot3={}\n", .{ expression, godot3 });
            try expectNativeContext(&store, "caller", source, std.unicode.utf8ToUtf16LeStringLiteral(expression), catalog.value, null, true);
        }
        const updated = std.unicode.utf8ToUtf16LeStringLiteral(
            "func run():\n\tvar items := [Control.new()]\n\titems.size()\n\titems[0].show()\n",
        );
        try store.put(2, "caller", updated);
        try expectNativeContext(&store, "caller", updated, std.unicode.utf8ToUtf16LeStringLiteral("items[0].show"), catalog.value, "Control", true);
    }
}

test "constant bitwise container keys preserve cross file ownership and reject division overflow" {
    @setEvalBranchQuota(30000);
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const result_uri = root ++ "/result.gd";
    const factory_uri = root ++ "/factory.gd";
    const caller_uri = root ++ "/caller.gd";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, result_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nvar health: int\n"));
        const factory = std.unicode.utf8ToUtf16LeStringLiteral("class_name Factory\nconst Local = preload(\"res://result.gd\")\nvar nodes := {3 & 1: Local.new()}\n");
        try store.put(2, factory_uri, factory);
        const source = std.unicode.utf8ToUtf16LeStringLiteral("func run(typed: Factory):\n\ttyped.nodes[~(-2)].health\n\ttyped.nodes[3 ^ 2].health\n\ttyped.nodes[0 | 1].health\n\ttyped.nodes[1 << 0].health\n\ttyped.nodes[2 >> 1].health\n\ttyped.nodes[1 << 64].health\n\ttyped.nodes[-1 << 1].health\n\ttyped.nodes[(-9223372036854775807 - 1) / -1].health\n");
        try store.put(3, caller_uri, source);
        inline for (.{ "typed.nodes[~(-2)].health", "typed.nodes[3 ^ 2].health", "typed.nodes[0 | 1].health", "typed.nodes[1 << 0].health", "typed.nodes[2 >> 1].health" }) |expression| {
            const units = std.unicode.utf8ToUtf16LeStringLiteral(expression);
            const offset = std.mem.indexOf(u16, source, units).? + units.len;
            const definition = try store.query(3, caller_uri, offset, true, true);
            try std.testing.expect(definition.resolved);
            try std.testing.expectEqualStrings(result_uri, definition.locations[0].uri);
            const completions = try store.completions(caller_uri, offset);
            try std.testing.expectEqual(@as(usize, 1), completions.len);
            try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("health"), completions[0].name);
        }
        // A Variant shift is only defined for a non-negative value and a count
        // below 64, so out-of-range shift keys stay unproven.
        inline for (.{ "typed.nodes[1 << 64].health", "typed.nodes[-1 << 1].health" }) |expression| {
            const units = std.unicode.utf8ToUtf16LeStringLiteral(expression);
            const offset = std.mem.indexOf(u16, source, units).? + units.len;
            try std.testing.expect(!(try store.query(3, caller_uri, offset, true, true)).resolved);
        }
        const overflow_offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("(-9223372036854775807 - 1) / -1].health")).? + "(-9223372036854775807 - 1) / -1].health".len;
        try std.testing.expect(!(try store.query(3, caller_uri, overflow_offset, true, true)).resolved);
        const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("health")).? + "health".len;
        try store.put(4, factory_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Factory\nvar nodes := {3 & 1: Node.new()}\n"));
        try std.testing.expect(!(try store.query(4, caller_uri, offset, true, true)).resolved);
        try store.put(5, factory_uri, factory);
        try std.testing.expect((try store.query(5, caller_uri, offset, true, true)).resolved);
        try store.remove(6, result_uri);
        try std.testing.expect(!(try store.query(6, caller_uri, offset, true, true)).resolved);
    }
}

test "constant string concatenation container keys preserve cross file ownership" {
    @setEvalBranchQuota(30000);
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const result_uri = root ++ "/result.gd";
    const factory_uri = root ++ "/factory.gd";
    const caller_uri = root ++ "/caller.gd";
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(std.testing.allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, result_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nvar health: int\n"));
        try store.put(2, factory_uri, std.unicode.utf8ToUtf16LeStringLiteral(
            "class_name Factory\nconst Local = preload(\"res://result.gd\")\n" ++
                "var joined := {\"ab\": Local.new()}\nvar computed := {\"a\" + \"b\": Local.new()}\n",
        ));
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "func run(typed: Factory):\n" ++
                "\ttyped.joined[\"a\" + (\"b\")].health\n" ++
                "\ttyped.computed[\"ab\"].health\n" ++
                "\ttyped.joined[\"a\" + 1].health\n" ++
                "\ttyped.joined[1 + \"a\"].health\n",
        );
        try store.put(3, caller_uri, source);
        inline for (.{
            .{ "typed.joined", "\"a\" + (\"b\")", true },
            .{ "typed.computed", "\"ab\"", true },
            .{ "typed.joined", "\"a\" + 1", false },
            .{ "typed.joined", "1 + \"a\"", false },
        }) |case| {
            const query = try std.mem.concat(std.testing.allocator, u16, &.{
                std.unicode.utf8ToUtf16LeStringLiteral(case[0]),
                std.unicode.utf8ToUtf16LeStringLiteral("["),
                std.unicode.utf8ToUtf16LeStringLiteral(case[1]),
                std.unicode.utf8ToUtf16LeStringLiteral("].health"),
            });
            defer std.testing.allocator.free(query);
            const context = try store.nativeContext(caller_uri, std.mem.indexOf(u16, source, query).? + query.len, catalog.value);
            try std.testing.expectEqual(case[2], context.member and context.owner != null);
            if (case[2]) try std.testing.expectEqualStrings("Control", context.owner.?);
        }
    }
}

test "literal container script origins refresh cross file queries after edits and removal" {
    @setEvalBranchQuota(30000);
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const result_uri = root ++ "/result.gd";
    const factory_uri = root ++ "/factory.gd";
    const caller_uri = root ++ "/caller.gd";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(std.testing.allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, result_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nvar health: int\n"));
        const factory = std.unicode.utf8ToUtf16LeStringLiteral("class_name Factory\nconst Local = preload(\"res://result.gd\")\nvar nodes := [Local.new()]\nfunc named():\n\treturn {unit = Local.new()}\n");
        try store.put(2, factory_uri, factory);
        const source = std.unicode.utf8ToUtf16LeStringLiteral("func run(typed: Factory):\n\ttyped.nodes[0].health\n\ttyped.named().unit.health\n\tvar alias := typed.nodes\n\talias[0].health\n");
        try store.put(3, caller_uri, source);
        inline for (.{ "typed.nodes[0].health", "typed.named().unit.health", "alias[0].health" }) |expression| {
            const units = std.unicode.utf8ToUtf16LeStringLiteral(expression);
            const offset = std.mem.indexOf(u16, source, units).? + units.len;
            const definition = try store.query(3, caller_uri, offset, true, true);
            try std.testing.expect(definition.resolved);
            try std.testing.expectEqualStrings(result_uri, definition.locations[0].uri);
            const completions = try store.completions(caller_uri, offset);
            try std.testing.expectEqual(@as(usize, 1), completions.len);
            try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("health"), completions[0].name);
        }
        const references = try store.query(3, result_uri, 22, false, true);
        try std.testing.expectEqual(@as(usize, 4), references.locations.len);
        const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("typed.nodes[0].health")).? + "typed.nodes[0].health".len;
        try store.put(4, factory_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Factory\nvar nodes := [Node.new()]\n"));
        try std.testing.expect(!(try store.query(4, caller_uri, offset, true, true)).resolved);
        try store.put(5, factory_uri, factory);
        try std.testing.expect((try store.query(5, caller_uri, offset, true, true)).resolved);
        try store.remove(6, result_uri);
        try std.testing.expect(!(try store.query(6, caller_uri, offset, true, true)).resolved);
    }
}

test "container script elements resolve in their declaring file and invalidate across edits deletion and profile changes" {
    @setEvalBranchQuota(30000);
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const catalog = try engine_api.load(std.testing.allocator, false);
    defer catalog.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const factory_uri = try arena.allocator().print("{s}/factory.gd", .{root});
    const target_uri = try arena.allocator().print("{s}/target.gd", .{root});
    const caller_uri = try arena.allocator().print("{s}/caller.gd", .{root});
    try store.setRoot(root);
    try store.put(1, target_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nvar health: int\n"));
    const factory = std.unicode.utf8ToUtf16LeStringLiteral("class_name Factory\nconst Result = preload(\"res://target.gd\")\nvar nodes: Array[Result]\nfunc many() -> Array[Result]:\n\treturn []\nfunc named() -> Dictionary[String, Result]:\n\treturn {}\n");
    try store.put(2, factory_uri, factory);
    const source = std.unicode.utf8ToUtf16LeStringLiteral(
        "extends Factory\nfunc run(typed: Factory):\n" ++
            "\ttyped.nodes[0].health\n\ttyped.many()[0].health\n\tnamed()[\"key\"].health\n" ++
            "\tvar results := typed.many()\n\tresults[0].health\n" ++
            "\tvar first := results[0]\n\tfirst.health\n" ++
            "\tFactory.new()[0].health\n\ttyped[0].health\n" ++
            "\ttyped.nodes.front().health\n\ttyped.many().get(0).health\n",
    );
    try store.put(3, caller_uri, source);
    inline for (.{ "typed.nodes[0].health", "typed.many()[0].health", "named()[\"key\"].health", "results[0].health", "first.health", "typed.nodes.front().health", "typed.many().get(0).health" }) |expression| {
        const units = std.unicode.utf8ToUtf16LeStringLiteral(expression);
        const offset = std.mem.indexOf(u16, source, units).? + units.len;
        const definition = try store.query(3, caller_uri, offset, true, true);
        try std.testing.expect(definition.resolved);
        try std.testing.expectEqual(@as(usize, 1), definition.locations.len);
        try std.testing.expectEqualStrings(target_uri, definition.locations[0].uri);
        const completions = try store.completions(caller_uri, offset);
        try std.testing.expectEqual(@as(usize, 1), completions.len);
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("health"), completions[0].name);
        try expectNativeContext(&store, caller_uri, source, units, catalog.value, "Control", true);
    }
    const references = try store.query(3, target_uri, 21, false, true);
    try std.testing.expectEqual(@as(usize, 8), references.locations.len);
    inline for (.{ "Factory.new()[0].health", "typed[0].health" }) |expression| {
        const units = std.unicode.utf8ToUtf16LeStringLiteral(expression);
        const offset = std.mem.indexOf(u16, source, units).? + units.len;
        try std.testing.expect(!(try store.query(3, caller_uri, offset, true, true)).resolved);
        try expectNativeContext(&store, caller_uri, source, units, catalog.value, null, true);
    }
    const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("typed.many()[0].health")).? + "typed.many()[0].health".len;
    store.setGodot3(true);
    try std.testing.expect(!(try store.query(3, caller_uri, offset, true, true)).resolved);
    try store.clear(4);
    try std.testing.expect(store.godot3);
    store.setGodot3(false);
    try store.put(5, target_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nvar health: int\n"));
    try store.put(6, factory_uri, factory);
    try store.put(7, caller_uri, source);
    try std.testing.expect((try store.query(7, caller_uri, offset, true, true)).resolved);
    try store.put(8, factory_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Factory\nfunc many() -> Array:\n\treturn []\n"));
    try std.testing.expect(!(try store.query(8, caller_uri, offset, true, true)).resolved);
    try store.put(9, factory_uri, factory);
    try std.testing.expect((try store.query(9, caller_uri, offset, true, true)).resolved);
    try store.remove(10, target_uri);
    try std.testing.expect(!(try store.query(10, caller_uri, offset, true, true)).resolved);
}

test "native scene receiver inference survives script overrides and refreshes without guessing missing types" {
    const catalog = try engine_api.load(std.testing.allocator, false);
    defer catalog.deinit();
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const scene_uri = try allocator.print("{s}/main.tscn", .{root});
    const derived_uri = try allocator.print("{s}/derived.tscn", .{root});
    const caller_uri = try allocator.print("{s}/caller.gd", .{root});
    try store.setRoot(root);
    try store.setProject("[autoload]\nScene=\"*res://derived.tscn\"\n");
    try store.setScene(scene_uri, "[gd_scene format=3]\n[node name=\"Root\" type=\"Control\"]\n");
    try store.setScene(derived_uri, "[gd_scene format=3]\n[ext_resource type=\"PackedScene\" path=\"res://main.tscn\" id=\"1\"]\n[node name=\"Root\" instance=ExtResource(\"1\")]\nscript = null\n");
    const source = std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\tScene.visible\nfunc shadow(Scene):\n\tScene.show()\n");
    try store.put(1, caller_uri, source);
    try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("Scene.visible"), catalog.value, "Control", true);
    try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("Scene.show"), catalog.value, null, true);
    try store.setScene(scene_uri, "[gd_scene format=3]\n[node name=\"Root\" type=\"Node3D\"]\n");
    try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("Scene.visible"), catalog.value, "Node3D", true);
    store.removeScene(scene_uri);
    try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("Scene.visible"), catalog.value, null, true);
}

test "scene paths use unique direct script attachments and track overlays in both generations" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const caller_uri = root ++ "/caller.gd";
    const member_uri = root ++ "/widget.gd";
    const scene_uri = root ++ "/main.tscn";
    const duplicate_uri = root ++ "/duplicate.tscn";
    const source = try std.unicode.utf8ToUtf16LeAlloc(
        allocator,
        "extends Control\nvar Panel: int\nvar Widget: int\nfunc inspect():\n" ++
            "\t$Panel/Widget.marker\n\t$\"带空格 🐱\".marker\n" ++
            "\tget_node(\"Panel/Widget\").marker\n\tself.get_node_or_null(\"Panel/Widget\").marker\n" ++
            "\tget_node(\"Panel/\" + \"Widget\").marker\n" ++
            "\tget_node(@\"Panel/Widget\").marker\n\tget_node(^\"Panel/Widget\").marker\n" ++
            "\tget_node($\"Panel/Widget\").marker\n\t$Missing.marker\n\t$Branch/Widget.marker\n" ++
            "\tget_node(\"../Widget\").marker\n\t$Panel/Widget.show()\n" ++
            "func shadow(get_node):\n\tget_node(\"Panel/Widget\").absent\n",
    );
    defer allocator.free(source);
    inline for (.{ true, false }) |godot3| {
        const id = if (godot3) "1" else "\"1_caller\"";
        const member_id = if (godot3) "2" else "\"2_widget\"";
        const scene = "[gd_scene format=" ++ (if (godot3) "2" else "3") ++ "]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=" ++ id ++ "]\n" ++
            "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=" ++ member_id ++ "]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(" ++ id ++ ")\n";
        var store = Store.init(allocator);
        defer store.deinit();
        const catalog = try engine_api.load(allocator, godot3);
        defer catalog.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, caller_uri, source);
        try store.put(2, member_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\nvar absent: int\n"));
        try store.setScene(scene_uri, scene ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
            "[node name=\"Widget\" type=\"Label\" parent=\"Panel\"]\nscript = ExtResource(" ++ member_id ++ ")\n" ++
            "[node name=\"带空格 🐱\" type=\"Label\" parent=\".\"]\nscript = ExtResource(" ++ member_id ++ ")\n" ++
            "[node name=\"Branch\" parent=\".\" instance_placeholder=\"res://external.tscn\"]\n" ++
            "[node name=\"Widget\" type=\"Label\" parent=\"Branch\"]\nscript = ExtResource(" ++ member_id ++ ")\n");
        const member_name = std.unicode.utf8ToUtf16LeStringLiteral(".marker");
        const expected = [_]bool{ true, true, true, true, true, godot3, !godot3, false, false, false, false };
        var cursor: usize = 0;
        for (expected) |resolves| {
            const offset = std.mem.indexOfPos(u16, source, cursor, member_name) orelse return error.TestUnexpectedResult;
            cursor = offset + member_name.len;
            const result = try store.query(2, caller_uri, offset + 1, true, true);
            try std.testing.expectEqual(resolves, result.resolved);
            if (resolves) try std.testing.expectEqualStrings(member_uri, result.locations[0].uri);
        }
        const first_member = std.mem.indexOf(u16, source, member_name).? + 1;
        const first_path = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("$Panel/Widget")).?;
        for ([_]usize{ first_path + 1, first_path + 7 }) |offset| {
            try std.testing.expect(!(try store.query(2, caller_uri, offset, true, true)).resolved);
        }
        const first_query = try store.query(2, caller_uri, first_member, false, true);
        try std.testing.expectEqual(@as(usize, 7), first_query.locations.len);
        const shadowed = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral(".absent")).? + 1;
        try std.testing.expect(!(try store.query(2, caller_uri, shadowed, true, true)).resolved);
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("$Panel/Widget.show"), catalog.value, "Label", true);
        try store.setScene(duplicate_uri, scene);
        try std.testing.expect(!(try store.query(2, caller_uri, first_member, true, true)).resolved);
        store.removeScene(duplicate_uri);
        try std.testing.expect((try store.query(2, caller_uri, first_member, true, true)).resolved);
        try store.remove(3, member_uri);
        try std.testing.expect(!(try store.query(3, caller_uri, first_member, true, true)).resolved);
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("$Panel/Widget.show"), catalog.value, "Label", true);
        store.removeScene(scene_uri);
        try expectNativeContext(&store, caller_uri, source, std.unicode.utf8ToUtf16LeStringLiteral("$Panel/Widget.show"), catalog.value, null, true);
    }
}

test "scene paths resolve parent traversal unique names instances and embedded scripts" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const caller_uri = root ++ "/caller.gd";
    const widget_uri = root ++ "/widget.gd";
    const base_uri = root ++ "/base.tscn";
    const scene_uri = root ++ "/main.tscn";
    const source = try std.unicode.utf8ToUtf16LeAlloc(
        allocator,
        "extends Control\nvar Panel: int\nvar Widget: int\nfunc inspect():\n" ++
            "\t$Panel/Widget.marker\n\t$Panel/Widget/../Widget.marker\n\t$Panel/../../Widget.marker\n\t$%Unique.marker\n\t$%Missing.marker\n" ++
            "\t$Inherited.marker\n\t$Branch/Inherited.marker\n\t$Embedded.marker\n" ++
            "\t$Dup.marker\n\t$MainInstance/Inherited.marker\n\t$%Dup.marker\n",
    );
    defer allocator.free(source);
    inline for (.{ true, false }) |godot3| {
        const id = if (godot3) "1" else "\"1_caller\"";
        const widget_id = if (godot3) "2" else "\"2_widget\"";
        const base_id = if (godot3) "3" else "\"3_base\"";
        const format = if (godot3) "2" else "3";
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, caller_uri, source);
        try store.put(2, widget_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(base_uri, "[gd_scene format=" ++ format ++ "]\n" ++
            "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=" ++ widget_id ++ "]\n" ++
            "[node name=\"Root\" type=\"Control\"]\n" ++
            "[node name=\"Inherited\" type=\"Label\" parent=\".\"]\nscript = ExtResource(" ++ widget_id ++ ")\n");
        try store.setScene(scene_uri, "[gd_scene format=" ++ format ++ "]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=" ++ id ++ "]\n" ++
            "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=" ++ widget_id ++ "]\n" ++
            "[ext_resource type=\"PackedScene\" path=\"res://base.tscn\" id=" ++ base_id ++ "]\n" ++
            "[sub_resource type=\"GDScript\" id=\"script_1\"]\nscript/source = \"extends Label\\nvar marker: int\\n\"\n" ++
            "[node name=\"Root\" instance=ExtResource(" ++ base_id ++ ")]\nscript = ExtResource(" ++ id ++ ")\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
            "[node name=\"Widget\" type=\"Label\" parent=\"Panel\"]\nscript = ExtResource(" ++ widget_id ++ ")\n" ++
            "[node name=\"Unique\" type=\"Label\" parent=\".\"]\nunique_name_in_owner = true\nscript = ExtResource(" ++ widget_id ++ ")\n" ++
            "[node name=\"Embedded\" type=\"Label\" parent=\".\"]\nscript = SubResource(\"script_1\")\n" ++
            "[node name=\"Dup\" type=\"Label\" parent=\".\"]\nunique_name_in_owner = true\nscript = ExtResource(" ++ widget_id ++ ")\n" ++
            "[node name=\"Dup\" type=\"Label\" parent=\"Panel\"]\nunique_name_in_owner = true\nscript = ExtResource(" ++ widget_id ++ ")\n" ++
            "[node name=\"Branch\" parent=\".\" instance=ExtResource(" ++ base_id ++ ")]\n" ++
            "[node name=\"MainInstance\" parent=\".\" instance=ExtResource(" ++ base_id ++ ")]\n");
        const member = std.unicode.utf8ToUtf16LeStringLiteral(".marker");
        const expected = [_]bool{ true, true, false, !godot3, false, true, true, true, true, true, false };
        var cursor: usize = 0;
        for (expected) |resolves| {
            const offset = std.mem.indexOfPos(u16, source, cursor, member) orelse return error.TestUnexpectedResult;
            cursor = offset + member.len;
            const result = try store.query(2, caller_uri, offset + 1, true, true);
            try std.testing.expectEqual(resolves, result.resolved);
        }
    }
}

test "scene inheritance expansion uses heap frames beyond the small-workspace depth floor" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const caller_uri = root ++ "/caller.gd";
    const widget_uri = root ++ "/widget.gd";
    const caller_source = std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nfunc inspect():\n\t$Leaf.marker\n");
    const filler_source = try allocator.alloc(u16, 2048);
    defer allocator.free(filler_source);
    @memset(filler_source, ' ');
    const chain_length = 1024;

    inline for (.{ true, false }) |godot3| {
        const format = if (godot3) "2" else "3";
        const caller_id = if (godot3) "1" else "\"1_caller\"";
        const packed_id = if (godot3) "2" else "\"2_packed\"";
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, caller_uri, caller_source);
        try store.put(2, widget_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.put(3, root ++ "/filler.gd", filler_source);

        for (0..chain_length) |index| {
            const scene_uri = try allocator.print("{s}/scene-{d}.tscn", .{ root, index });
            defer allocator.free(scene_uri);
            const next_index = index + 1;
            const scene_text = if (next_index < chain_length)
                try allocator.print(
                    "[gd_scene format={s}]\n[ext_resource type=\"PackedScene\" path=\"res://scene-{d}.tscn\" id={s}]\n[node name=\"Root\" instance=ExtResource({s})]\n",
                    .{ format, next_index, packed_id, packed_id },
                )
            else
                try allocator.print(
                    "[gd_scene format={s}]\n[ext_resource type=\"Script\" path=\"res://widget.gd\" id={s}]\n[node name=\"Root\" type=\"Node\"]\n[node name=\"Leaf\" type=\"Label\" parent=\".\"]\nscript = ExtResource({s})\n",
                    .{ format, packed_id, packed_id },
                );
            defer allocator.free(scene_text);
            try store.setScene(scene_uri, scene_text);
        }

        const main_scene = try allocator.print(
            "[gd_scene format={s}]\n[ext_resource type=\"Script\" path=\"res://caller.gd\" id={s}]\n" ++
                "[ext_resource type=\"PackedScene\" path=\"res://scene-0.tscn\" id={s}]\n" ++
                "[node name=\"Root\" instance=ExtResource({s})]\nscript = ExtResource({s})\n",
            .{ format, caller_id, packed_id, packed_id, caller_id },
        );
        defer allocator.free(main_scene);
        try store.setScene(root ++ "/main.tscn", main_scene);

        const offset = std.mem.indexOf(u16, caller_source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(3, caller_uri, offset, true, true);
        try std.testing.expect(result.resolved);
        try std.testing.expectEqualStrings(widget_uri, result.locations[0].uri);
    }
}

test "internal scene replacement retains shared scripts and removes stale subtrees" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const scene_uri = root ++ "/main.scn";
    const caller_uri = root ++ "/caller.gd";
    const script_uri = scene_uri ++ "#shared";
    const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n\t$Branch/Leaf.marker\n\t$Leaf.marker\n\t$Embedded.marker\n");
    const leaf: scene_metadata.Node = .{
        .name = "Leaf",
        .parent = ".",
        .native_type = "Label",
        .embedded_id = "shared",
        .embedded_source = "extends Label\nvar marker: int\n",
    };
    const embedded: scene_metadata.Node = .{
        .name = "Embedded",
        .parent = ".",
        .native_type = "Label",
        .embedded_id = "shared",
        .embedded_source = "extends Label\nvar marker: int\n",
    };
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, caller_uri, source);
        const metadata: scene_metadata.Metadata = .{
            .arena = undefined,
            .root = .{ .script = "res://caller.gd", .base = "#base", .instance = true, .overrides_script = true },
            .nodes = &.{ embedded, .{ .name = "Branch", .parent = ".", .instance = true, .base = "#base" } },
            .packed_scenes = &.{.{ .id = "base", .root = .{ .native_type = "Control" }, .nodes = &.{leaf} }},
        };
        for (0..3) |_| {
            try store.setSceneMetadata(scene_uri, metadata);
            var cursor: usize = 0;
            for (0..3) |_| {
                const offset = std.mem.indexOfPos(u16, source, cursor, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
                cursor = offset + 6;
                const result = try store.query(store.revision, caller_uri, offset, true, true);
                try std.testing.expect(result.resolved);
                try std.testing.expectEqual(@as(usize, 1), result.locations.len);
                try std.testing.expectEqualStrings(script_uri, result.locations[0].uri);
            }
            try store.setSceneMetadata(scene_uri, .{ .arena = undefined, .root = .{ .script = "res://caller.gd", .native_type = "Control" }, .nodes = &.{embedded} });
            try std.testing.expect(!store.scenes.contains(scene_uri ++ "#base"));
            try std.testing.expect(store.files.contains(script_uri));
            const missing = try store.query(store.revision, caller_uri, std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?, true, true);
            try std.testing.expect(!missing.resolved);
        }
        store.removeScene(scene_uri);
        try std.testing.expect(!store.files.contains(script_uri));
        try std.testing.expectEqual(@as(u32, 0), store.scenes.count());
    }
}

test "static scene parent paths accept dot segments and reject root escapes" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const caller_uri = root ++ "/caller.gd";
    const widget_uri = root ++ "/widget.gd";
    const scene_uri = root ++ "/main.tscn";
    const source = try std.unicode.utf8ToUtf16LeAlloc(
        allocator,
        "extends Control\nvar Widget: int\nfunc inspect():\n\t$Sibling.marker\n\t$Sub/Nested.marker\n\t$Escaped.marker\n",
    );
    defer allocator.free(source);
    inline for (.{ true, false }) |godot3| {
        const id = if (godot3) "1" else "\"1_caller\"";
        const widget_id = if (godot3) "2" else "\"2_widget\"";
        const format = if (godot3) "2" else "3";
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, caller_uri, source);
        try store.put(2, widget_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(scene_uri, "[gd_scene format=" ++ format ++ "]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=" ++ id ++ "]\n" ++
            "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=" ++ widget_id ++ "]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(" ++ id ++ ")\n" ++
            "[node name=\"Sub\" type=\"Control\" parent=\".\"]\n" ++
            "[node name=\"Sibling\" type=\"Label\" parent=\"Sub/..\"]\nscript = ExtResource(" ++ widget_id ++ ")\n" ++
            "[node name=\"Nested\" type=\"Label\" parent=\"./Sub\"]\nscript = ExtResource(" ++ widget_id ++ ")\n" ++
            "[node name=\"Escaped\" type=\"Label\" parent=\"../\"]\nscript = ExtResource(" ++ widget_id ++ ")\n");
        const member = std.unicode.utf8ToUtf16LeStringLiteral(".marker");
        const expected = [_]bool{ true, true, false };
        var cursor: usize = 0;
        for (expected) |resolves| {
            const offset = std.mem.indexOfPos(u16, source, cursor, member) orelse return error.TestUnexpectedResult;
            cursor = offset + member.len;
            const result = try store.query(2, caller_uri, offset + 1, true, true);
            try std.testing.expectEqual(resolves, result.resolved);
        }
    }
}

test "scene completion intersects attachments and replaces complete paths with safe quoting" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n\t$\n\t$ChZZ\n\tget_node(\"../\")\n\t%\n\tget_node(\"%\")\n");
        try store.put(1, root ++ "/caller.gd", source);
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\n" ++
            "[node name=\"A\" type=\"Control\" parent=\".\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"B\" type=\"Control\" parent=\".\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Child\" type=\"Label\" parent=\"A\"]\n" ++
            "[node name=\"Child\" type=\"Label\" parent=\"B\"]\n" ++
            "[node name=\"OnlyA\" type=\"Label\" parent=\"A\"]\n" ++
            "[node name=\"Named Widget\" type=\"Label\" parent=\"A\"]\n" ++
            "[node name=\"Named Widget\" type=\"Label\" parent=\"B\"]\n" ++
            "[node name=\"Unique\" type=\"Label\" parent=\".\"]\nunique_name_in_owner = true\n");
        const empty = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("$\n")).? + 1;
        const paths = (try store.scenePathCompletions(arena.allocator(), root ++ "/caller.gd", empty, null)).?;
        var child = false;
        var quoted = false;
        var unique = false;
        for (paths.items) |item| {
            child = child or std.mem.eql(u8, item.label, "Child");
            quoted = quoted or std.mem.eql(u8, item.text, "\"Named Widget\"");
            unique = unique or std.mem.eql(u8, item.label, "%Unique");
            try std.testing.expect(!std.mem.eql(u8, item.label, "OnlyA"));
        }
        try std.testing.expect(child and quoted);
        try std.testing.expect(unique);
        const middle = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("$ChZZ")).? + 3;
        const filtered = (try store.scenePathCompletions(arena.allocator(), root ++ "/caller.gd", middle, null)).?;
        try std.testing.expectEqual(@as(usize, 1), filtered.items.len);
        try std.testing.expectEqualStrings("Child", filtered.items[0].text);
        try std.testing.expectEqual(middle + 2, filtered.end);
        const parent = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("../\"")).? + 3;
        const relatives = (try store.scenePathCompletions(arena.allocator(), root ++ "/caller.gd", parent, null)).?;
        try std.testing.expect(relatives.items.len > 0);
        for (relatives.items) |item| try std.testing.expect(std.mem.startsWith(u8, item.label, "../"));
        const percent = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("%\n")).? + 1;
        const uniques = try store.scenePathCompletions(arena.allocator(), root ++ "/caller.gd", percent, null);
        try std.testing.expectEqual(godot3, uniques == null);
        if (uniques) |result| {
            try std.testing.expectEqual(@as(usize, 1), result.items.len);
            try std.testing.expectEqualStrings("Unique", result.items[0].text);
        }
        const quoted_unique = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("get_node(\"%")).? + std.unicode.utf8ToUtf16LeStringLiteral("get_node(\"%").len;
        const quoted_uniques = (try store.scenePathCompletions(arena.allocator(), root ++ "/caller.gd", quoted_unique, null)).?;
        try std.testing.expectEqual(@as(usize, 1), quoted_uniques.items.len);
        try std.testing.expectEqualStrings("%Unique", quoted_uniques.items[0].label);
    }
}

test "scene dynamic nodes require explicit names straight line attachment and no collisions" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Existing\" type=\"Label\" parent=\".\"]\n");
        inline for (.{
            .{ "", "Runtime", true },
            .{ "\tif flag:\n\t\tpass\n", "Runtime", false },
            .{ "\tchild = null\n", "Runtime", false },
            .{ "\tchild.queue_free()\n", "Runtime", false },
            .{ "\tremove_child(child)\n", "Runtime", false },
            .{ "", "Existing", false },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"" ++ case[1] ++ "\"\n" ++
                "\tadd_child(child)\n" ++ case[0] ++ "\t$" ++ case[1] ++ ".marker\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case[2], result.resolved);
        }
    }
}

test "instantiated scene expressions type plain assignments from static preloads and loads" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar scene_marker: int\n"));
        try store.setScene(root ++ "/runtime_scene.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        const method = if (godot3) "instance" else "instantiate";
        inline for (.{
            .{ "preload(\"res://runtime_scene.tscn\")", true },
            .{ "load(\"res://runtime_scene.tscn\")", true },
        }) |case| {
            const source = std.fmt.allocPrintSentinel(allocator, "extends Control\nfunc run():\n\tvar node = {s}.{s}()\n\tnode.scene_marker\n", .{ case[0], method }, 0) catch return error.TestUnexpectedResult;
            defer allocator.free(source);
            const utf16 = try std.unicode.utf8ToUtf16LeAlloc(allocator, source);
            defer allocator.free(utf16);
            try store.put(store.revision + 1, root ++ "/caller.gd", utf16);
            const offset = std.mem.lastIndexOf(u16, utf16, std.unicode.utf8ToUtf16LeStringLiteral("scene_marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case[1], result.resolved);
            if (case[1]) {
                try std.testing.expectEqual(@as(usize, 1), result.locations.len);
                try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
            }
        }
    }
}

test "scene paths and constructors use long literals beyond the former 1024-byte buffers" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        const long_name = comptime blk: {
            var data: [604]u8 = undefined;
            @memcpy(data[0..4], "Node");
            @memset(data[4..], 'x');
            break :blk data;
        };
        const long_directory = comptime blk: {
            var data: [1100]u8 = undefined;
            @memset(&data, 'a');
            break :blk data;
        };
        const widget_uri = root ++ "/widget.gd";
        const scene_uri = root ++ "/main.tscn";
        const long_scene_uri = try std.fmt.allocPrint(allocator, "{s}/{s}/runtime_scene.tscn", .{ root, long_directory });
        defer allocator.free(long_scene_uri);
        try store.put(1, widget_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(scene_uri, "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=2]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"" ++ long_name ++ "\" type=\"Label\" parent=\".\"]\nunique_name_in_owner = true\nscript = ExtResource(2)\n");
        try store.setScene(long_scene_uri, "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\n" ++
            "script = ExtResource(1)\n");
        const method = if (godot3) "instance" else "instantiate";
        const unique = if (godot3)
            try std.fmt.allocPrint(allocator, "\tget_node(\"%{s}\").marker\n", .{long_name})
        else
            try std.fmt.allocPrint(allocator, "\t$%\"{s}\".marker\n", .{long_name});
        defer allocator.free(unique);
        const source_text = try std.fmt.allocPrint(allocator, "extends Control\nfunc run():\n{s}\tvar node = preload(\"res://{s}/runtime_scene.tscn\").{s}()\n\tnode.marker\n", .{ unique, long_directory, method });
        defer allocator.free(source_text);
        const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, source_text);
        defer allocator.free(source);
        try store.put(store.revision + 1, root ++ "/caller.gd", source);
        var cursor: usize = 0;
        for (0..2) |_| {
            const offset = std.mem.indexOfPos(u16, source, cursor, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            cursor = offset + 6;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expect(result.resolved);
            try std.testing.expectEqualStrings(widget_uri, result.locations[0].uri);
        }
    }
}

test "scene node paths beyond 1024 bytes resolve through nested parents and inherited branches" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const caller_uri = root ++ "/caller.gd";
    const widget_uri = root ++ "/widget.gd";
    const base_uri = root ++ "/base.tscn";
    const scene_uri = root ++ "/main.tscn";
    const segment = comptime blk: {
        var data: [60]u8 = undefined;
        @memset(&data, 'S');
        break :blk data;
    };
    const deep = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}/{s}", .{
        segment, segment, segment, segment, segment, segment, segment, segment, segment, segment, segment,
        segment, segment, segment, segment, segment, segment, segment, segment, segment, segment, segment,
    });
    defer allocator.free(deep);
    const source_text = try std.fmt.allocPrint(allocator, "extends Control\nfunc inspect():\n\t$Branch/{s}/Leaf.marker\n\tget_node(\"Branch/{s}/Leaf\").marker\n", .{ deep, deep });
    defer allocator.free(source_text);
    const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, source_text);
    defer allocator.free(source);
    inline for (.{ true, false }) |godot3| {
        const id = if (godot3) "1" else "\"1_caller\"";
        const widget_id = if (godot3) "2" else "\"2_widget\"";
        const base_id = if (godot3) "3" else "\"3_base\"";
        const format = if (godot3) "2" else "3";
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, caller_uri, source);
        try store.put(2, widget_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        var base_text: std.ArrayList(u8) = .empty;
        defer base_text.deinit(allocator);
        try base_text.appendSlice(allocator, "[gd_scene format=" ++ format ++ "]\n");
        try base_text.appendSlice(allocator, "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=" ++ widget_id ++ "]\n");
        try base_text.appendSlice(allocator, "[node name=\"Root\" type=\"Control\"]\n");
        var parent: std.ArrayList(u8) = .empty;
        defer parent.deinit(allocator);
        try parent.appendSlice(allocator, ".");
        for (0..22) |_| {
            const line = try std.fmt.allocPrint(allocator, "[node name=\"{s}\" type=\"Control\" parent=\"{s}\"]\n", .{ segment, parent.items });
            defer allocator.free(line);
            try base_text.appendSlice(allocator, line);
            if (std.mem.eql(u8, parent.items, ".")) parent.clearRetainingCapacity() else try parent.append(allocator, '/');
            try parent.appendSlice(allocator, &segment);
        }
        const leaf = try std.fmt.allocPrint(allocator, "[node name=\"Leaf\" type=\"Label\" parent=\"{s}\"]\nscript = ExtResource({s})\n", .{ parent.items, widget_id });
        defer allocator.free(leaf);
        try base_text.appendSlice(allocator, leaf);
        try store.setScene(base_uri, base_text.items);
        const scene_text = try std.fmt.allocPrint(allocator, "[gd_scene format={s}]\n[ext_resource type=\"Script\" path=\"res://caller.gd\" id={s}]\n" ++
            "[ext_resource type=\"PackedScene\" path=\"res://base.tscn\" id={s}]\n" ++
            "[node name=\"Root\"]\nscript = ExtResource({s})\n[node name=\"Branch\" parent=\".\" instance=ExtResource({s})]\n", .{ format, id, base_id, id, base_id });
        defer allocator.free(scene_text);
        try store.setScene(scene_uri, scene_text);
        const member = std.unicode.utf8ToUtf16LeStringLiteral(".marker");
        var cursor: usize = 0;
        for (0..2) |_| {
            const offset = std.mem.indexOfPos(u16, source, cursor, member).?;
            cursor = offset + member.len;
            const result = try store.query(2, caller_uri, offset + 1, true, true);
            try std.testing.expect(result.resolved);
            try std.testing.expectEqualStrings(widget_uri, result.locations[0].uri);
        }
    }
}

test "dynamic scene attachment accepts the readable-name argument only as a literal boolean" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        inline for (.{
            .{ "\tadd_child(child, true)\n", true },
            .{ "\tadd_child(child, false)\n", true },
            .{ "\tself.add_child(child, true)\n", true },
            .{ "\tadd_child(child, flag)\n", false },
            .{ "\tadd_child(child, true, true)\n", false },
            // Godot 4's third argument is the internal mode: a literal number
            // or enum name keeps the attachment provable. An internal child
            // is still reachable by name, so the path is unchanged. Godot 3
            // has no such parameter.
            .{ "\tadd_child(child, true, 2)\n", !godot3 },
            .{ "\tadd_child(child, false, Node.INTERNAL_MODE_FRONT)\n", !godot3 },
            .{ "\tadd_child.call_deferred(child, false, 1)\n", !godot3 },
            .{ "\tcall_deferred(\"add_child\", child, false, 1)\n", !godot3 },
            .{ "\tadd_child(child, true, mode)\n", false },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run(flag):\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n" ++ case[0] ++
                "\t$Runtime.marker\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case[1], result.resolved);
        }
    }
}

test "dynamic scene factories merge only continuing paths and isolate each call" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    for ([_]bool{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        const widget = root ++ "/widget.gd";
        const caller = root ++ "/caller.gd";
        try store.put(1, widget, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        for ([_]struct { []const u8, bool }{
            .{ "\tif flag:\n\t\tresult = other\n\treturn result", false },
            .{ "\tif flag: result = other\n\treturn result", false },
            .{ "\tif flag: result = other\n\telse: return result\n\treturn node", true },
            .{ "\tif flag: var local = node\n\treturn local", false },
            .{ "\tif flag:\n\t\tresult = other\n\telse:\n\t\tresult = node\n\treturn result", false },
            .{ "\tresult = other\n\tif flag:\n\t\tresult = node\n\telse:\n\t\tresult = node\n\treturn result", true },
            .{ "\tresult = other\n\tif flag:\n\t\tresult = node\n\telif other_flag:\n\t\tresult = node\n\telse:\n\t\tresult = node\n\treturn result", true },
            .{ "\tresult = other\n\tif flag:\n\t\tresult = node\n\telif other_flag:\n\t\tresult = node\n\treturn result", false },
            .{ "\tresult = other\n\tif true: result = node\n\telse: return null\n\treturn result", true },
            .{ "\tif flag:\n\t\tif flag: result = other\n\treturn result", false },
            .{ "\tif flag:\n\t\tresult = other\n\t\treturn node\n\treturn result", true },
            .{ "\tif flag: result = other\n\tresult = node\n\treturn result", true },
            .{ "\tif flag: result = other\n\treturn node", true },
            .{ "\tif flag: result = null\n\treturn result", false },
            // A condition over a local the earlier chain may have rebound is
            // not decided: the conservative answer is an unproven factory.
            .{ "\tif flag: flag = false\n\tif flag: return other\n\treturn node", false },
            .{ "\tif true: flag = false\n\tif flag: return other\n\treturn node", false },
            // The condition is not decidable, but both paths return the same
            // construction, so the factory result is still provable.
            .{ "\tif check(node): return node\n\treturn node", true },
            .{ "\treturn capture()\nfunc capture():\n\treturn node", false },
            // More arguments than declared parameters (and no rest parameter)
            // and a missing argument both leave the factory unproven.
            .{ "\treturn forward(node, other)\nfunc forward(value):\n\treturn value", false },
            .{ "\treturn forward(node)\nfunc forward(value, missing):\n\treturn value", false },
        }) |case| {
            const script = try std.fmt.allocPrint(allocator, "extends Control\nvar flag: bool\nfunc run():\n" ++
                "\tvar child = wrapper(preload(\"res://widget.gd\").new(), Node.new())\n" ++
                "\tchild.name = \"Wrapped\"\n\tadd_child(child)\n\t$Wrapped.marker\n" ++
                "func wrapper(node, other):\n\tvar result = node\n{s}\n", .{case[0]});
            defer allocator.free(script);
            const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, script);
            defer allocator.free(source);
            try store.put(store.revision + 1, caller, source);
            const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, caller, offset, true, true);
            errdefer std.debug.print("factory body {s}\n", .{case[0]});
            try std.testing.expectEqual(case[1], result.resolved);
            if (case[1]) try std.testing.expectEqualStrings(widget, result.locations[0].uri);
        }
    }
}

test "Godot 4 dynamic add_sibling preserves the proven parent path" {
    @setEvalBranchQuota(30000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        const widget = root ++ "/widget.gd";
        const caller = root ++ "/caller.gd";
        try store.put(1, widget, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Node\" parent=\".\"]\n" ++
            "[node name=\"Anchor\" type=\"Node\" parent=\"Panel\"]\n");
        inline for (.{
            .{ "\tadd_sibling(child)\n", true },
            .{ "\tadd_sibling(child, true)\n", true },
            .{ "\tadd_sibling(child, flag)\n", false },
            .{ "\tanchor.add_sibling(child)\n", true },
            .{ "\t$Anchor.add_sibling(child)\n", true },
            .{ "\t$Anchor.add_sibling(child, true)\n", true },
            .{ "\t$Anchor.add_sibling(child, flag)\n", false },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run(flag):\n" ++
                "\tvar anchor = Node.new()\n\tanchor.name = \"Anchor\"\n\tadd_child(anchor)\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n" ++
                "\tchild.name = \"Runtime\"\n" ++ case[0] ++
                "\t$Runtime.marker\n");
            try store.put(store.revision + 1, caller, source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, caller, offset, true, true);
            errdefer std.debug.print("add_sibling godot3={} case={s}\n", .{ godot3, case[0] });
            try std.testing.expectEqual(case[1] and !godot3, result.resolved);
            if (case[1] and !godot3) try std.testing.expectEqualStrings(widget, result.locations[0].uri);
        }
        const nested_source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n" ++
            "\tvar child = preload(\"res://widget.gd\").new()\n" ++
            "\tchild.name = \"Runtime\"\n\t$Panel/Anchor.add_sibling(child)\n" ++
            "\t$Panel/Runtime.marker\n");
        try store.put(store.revision + 1, caller, nested_source);
        const nested_offset = std.mem.lastIndexOf(u16, nested_source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const nested_result = try store.query(store.revision, caller, nested_offset, true, true);
        errdefer std.debug.print("nested add_sibling godot3={} resolved={}\n", .{ godot3, nested_result.resolved });
        try std.testing.expectEqual(!godot3, nested_result.resolved);
        if (!godot3) try std.testing.expectEqualStrings(widget, nested_result.locations[0].uri);
    }
}

test "dynamic factory branch frames grow past the former nesting limit" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    var store = Store.init(allocator);
    defer store.deinit();
    try store.setRoot(root);
    const widget = root ++ "/widget.gd";
    const caller = root ++ "/caller.gd";
    try store.put(1, widget, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
    try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
        "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
        "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");

    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(allocator);
    try script.appendSlice(allocator, "extends Control\nvar flag: bool\nfunc run():\n\tvar child = wrapper(preload(\"res://widget.gd\").new())\n\tchild.name = \"Wrapped\"\n\tadd_child(child)\n\t$Wrapped.marker\nfunc wrapper(node):\n");
    const nesting = 300;
    for (1..nesting + 1) |indent| {
        try script.appendNTimes(allocator, '\t', indent);
        try script.appendSlice(allocator, "if flag:\n");
    }
    try script.appendNTimes(allocator, '\t', nesting + 1);
    const deepest = script.items.len;
    try script.appendSlice(allocator, "return node\n");
    var level: usize = nesting;
    while (level > 0) {
        level -= 1;
        try script.appendNTimes(allocator, '\t', level + 1);
        try script.appendSlice(allocator, "else:\n");
        try script.appendNTimes(allocator, '\t', level + 2);
        try script.appendSlice(allocator, "return node\n");
    }

    const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, script.items);
    defer allocator.free(source);
    const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
    for ([_]bool{ true, false }) |godot3| {
        store.setGodot3(godot3);
        for ([_]bool{ true, false }) |matches| {
            const statement = if (matches) std.unicode.utf8ToUtf16LeStringLiteral("return node") else std.unicode.utf8ToUtf16LeStringLiteral("return null");
            @memcpy(source[deepest..][0..statement.len], statement);
            try store.put(store.revision + 1, caller, source);
            const result = try store.query(store.revision, caller, offset, true, true);
            try std.testing.expectEqual(matches, result.resolved);
            if (matches) try std.testing.expectEqualStrings(widget, result.locations[0].uri);
        }
    }
}

test "deep dynamic factory chains follow the source-derived call budget" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const widget = root ++ "/widget.gd";
    const caller = root ++ "/caller.gd";
    var store = Store.init(allocator);
    defer store.deinit();
    try store.setRoot(root);
    try store.put(1, widget, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
    try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
        "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
        "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");

    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(allocator);
    try script.appendSlice(allocator,
        "extends Control\nfunc run():\n\tvar child = make_0()\n\tchild.name = \"Deep\"\n\tadd_child(child)\n\t$Deep.marker\n",
    );
    const chain_length = 256;
    for (0..chain_length) |index| {
        const function = try std.fmt.allocPrint(allocator, "func make_{d}():\n\treturn make_{d}()\n", .{ index, index + 1 });
        defer allocator.free(function);
        try script.appendSlice(allocator, function);
    }
    try script.appendSlice(allocator, "func make_256():\n\treturn preload(\"res://widget.gd\").new()\n");
    const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, script.items);
    defer allocator.free(source);
    try store.put(2, caller, source);
    const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
    const result = try store.query(store.revision, caller, offset, true, true);
    try std.testing.expect(result.resolved);
    try std.testing.expectEqual(@as(usize, 1), result.locations.len);
    try std.testing.expectEqualStrings(widget, result.locations[0].uri);
}

test "delayed node creation remains provable after a generation sync point" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        const source_text = if (godot3)
            "extends Control\nfunc run():\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Delayed\"\n\tyield(get_tree(), \"idle_frame\")\n\tadd_child(child)\n\t$Delayed.marker\n"
        else
            "extends Control\nfunc run():\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Delayed\"\n\tawait get_tree().process_frame\n\tadd_child(child)\n\t$Delayed.marker\n";
        const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, source_text);
        defer allocator.free(source);
        try store.put(2, root ++ "/caller.gd", source);
        const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
        try std.testing.expect(result.resolved);
        try std.testing.expectEqual(@as(usize, 1), result.locations.len);
        try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
    }
}

test "awaited calls with unknown node graph effects stay conservative" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    var store = Store.init(allocator);
    defer store.deinit();
    try store.setRoot(root);
    try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
    try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
        "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
        "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
    const source_text = "extends Control\nfunc remove_later(child):\n\tchild.free()\n\treturn get_tree().process_frame\nfunc run():\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Delayed\"\n\tadd_child(child)\n\tawait remove_later(child)\n\t$Delayed.marker\n";
    const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, source_text);
    defer allocator.free(source);
    try store.put(2, root ++ "/caller.gd", source);
    const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
    const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
    try std.testing.expect(!result.resolved);
}

test "dynamic scene factories forward parameters and require matching return origins" {
    @setEvalBranchQuota(200000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        inline for ([_]struct { statement: []const u8, helper: []const u8, expected: bool }{
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node: Node) -> Node:\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\treturn forward(node)\nfunc forward(node: Node) -> Node:\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\treturn node\n", .expected = false },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node: Node = null) -> Node:\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper()\n", .helper = "func wrapper(node: Node = preload(\"res://widget.gd\").new()) -> Node:\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(null, preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(unused, node: Node) -> Node:\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), null)\n", .helper = "func wrapper(node: Node, unused = null) -> Node:\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(null)\n", .helper = "func wrapper(node: Node = null) -> Node:\n\treturn node\n", .expected = false },
            .{ .statement = "\tvar child = wrapper()\n", .helper = "func wrapper(node = 1) -> Node:\n\treturn node\n", .expected = false },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node: Node = null, other = null) -> Node:\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tnode.queue_free()\n\treturn node\n", .expected = false },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tvar result = node\n\treturn result\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tvar result: Node = node\n\tresult = node\n\treturn result\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tvar result = node\n\tvar alias := result\n\treturn alias\n", .expected = true },
            // A non-exhaustive `if` may fall through; the following return
            // still agrees with the branch, so both paths construct the same.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tvar result = node\n\tif result:\n\t\treturn result\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tvar result = node\n\tresult.queue_free()\n\treturn result\n", .expected = false },
            .{ .statement = "\tvar child = wrapper()\n", .helper = "func wrapper(node: Node = marker):\n\treturn node\n", .expected = false },
            // A default that calls another factory must not discard the
            // enclosing factory's parameter bindings.
            .{ .statement = "\tvar child = wrapper()\n", .helper = "func inner() -> Node:\n\treturn preload(\"res://widget.gd\").new()\nfunc wrapper(node: Node = inner()) -> Node:\n\treturn node\n", .expected = true },
            // A class constant default is a constant expression: it is
            // evaluated at its declaration, like an inline construction.
            .{ .statement = "\tvar child = wrapper()\n", .helper = "const WIDGET = preload(\"res://widget.gd\").new()\nfunc wrapper(node: Node = WIDGET) -> Node:\n\treturn node\n", .expected = true },
            // A constant declared after the use, reassigned later, or declared
            // inside a function body does not carry across scopes.
            .{ .statement = "\tvar child = wrapper()\n", .helper = "func wrapper(node: Node = WIDGET) -> Node:\n\treturn node\nconst WIDGET = preload(\"res://widget.gd\").new()\n", .expected = false },
            .{ .statement = "\tvar child = wrapper()\n", .helper = "const WIDGET = preload(\"res://widget.gd\").new()\nfunc wrapper(node: Node = WIDGET) -> Node:\n\treturn node\nfunc reset():\n\tWIDGET = null\n", .expected = false },
            .{ .statement = "\tvar child = wrapper()\n", .helper = "func wrapper(node: Node = WIDGET) -> Node:\n\tconst WIDGET = preload(\"res://widget.gd\").new()\n\treturn node\n", .expected = false },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func inner() -> Node:\n\treturn preload(\"res://widget.gd\").new()\nfunc helper(child: Node = inner()) -> Node:\n\treturn child\nfunc wrapper(node) -> Node:\n\tvar made = helper()\n\treturn node\n", .expected = true },
            // A trailing rest parameter collects the remaining arguments; it
            // stays provable only when each of them is a provable construction.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node, ...rest) -> Node:\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), preload(\"res://widget.gd\").new(), null)\n", .helper = "func wrapper(node, ...rest) -> Node:\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), marker)\n", .helper = "func wrapper(node, ...rest) -> Node:\n\treturn node\n", .expected = false },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(...rest, node) -> Node:\n\treturn node\n", .expected = false },
            // A rest parameter may carry a type annotation; it is still a rest parameter.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node, ...rest: Array) -> Node:\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node, ...rest: Array[Node]) -> Node:\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node, ...rest: Array[Dictionary[String, Node]]) -> Node:\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node, ...rest = null) -> Node:\n\treturn node\n", .expected = false },
            // An exhaustive if/elif/else chain whose reachable branches all
            // return the same construction keeps the factory provable.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tif node:\n\t\treturn node\n\telse:\n\t\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tif flag:\n\t\treturn node\n\telif other:\n\t\treturn node\n\telse:\n\t\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tvar result = node\n\tif flag:\n\t\tresult = node\n\telse:\n\t\tresult = node\n\treturn result\n", .expected = true },
            // A literal condition decides which branch runs; the other one is
            // dead and skipped.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tif true:\n\t\treturn node\n\treturn null\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tif false:\n\t\treturn null\n\treturn node\n", .expected = true },
            // A parameter that only feeds a condition is folded at the call
            // site: `false` kills the branch, `true` settles the chain.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), false)\n", .helper = "func wrapper(node, flag):\n\tif flag:\n\t\treturn null\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), true)\n", .helper = "func wrapper(node, flag):\n\tif flag:\n\t\treturn node\n\treturn null\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), false)\n", .helper = "func wrapper(node, flag):\n\tif flag:\n\t\treturn node\n\treturn null\n", .expected = false },
            // A scalar-only local or reassignment is tracked like a node
            // binding, so it can decide a later condition.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tvar flag = false\n\tif flag:\n\t\treturn null\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tvar flag = true\n\tflag = false\n\tif flag:\n\t\treturn null\n\treturn node\n", .expected = true },
            // A same-file constant is a provable scalar too.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "const DEBUG = false\nfunc wrapper(node):\n\tif DEBUG:\n\t\treturn null\n\treturn node\n", .expected = true },
            // A settled chain proves the rebinding: `flag` was true, so it is
            // false afterwards and the second branch is dead.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), true)\n", .helper = "func wrapper(node, flag):\n\tif flag: flag = false\n\tif flag:\n\t\treturn null\n\treturn node\n", .expected = true },
            // With an unknown flag the chain may or may not have run, so the
            // rebound value is not decided and the result stays conservative.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "var flag: bool\nfunc wrapper(node):\n\tif flag: flag = false\n\tif flag:\n\t\treturn null\n\treturn node\n", .expected = false },
            // Float literals and float-valued parameters are scalars too: a
            // zero float is false, a nonzero one is true, and an int/float
            // pair is equal when the integer converts exactly.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), 0.0)\n", .helper = "func wrapper(node, scale):\n\tif scale:\n\t\treturn null\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), 0.5)\n", .helper = "func wrapper(node, scale):\n\tif scale:\n\t\treturn node\n\treturn null\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), 1)\n", .helper = "func wrapper(node, scale):\n\tif scale == 1.0:\n\t\treturn node\n\treturn null\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), 1.5)\n", .helper = "func wrapper(node, scale):\n\tif scale == 1:\n\t\treturn node\n\treturn null\n", .expected = false },
            // A float local decides a later condition like an integer one.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tvar scale = -0.0\n\tif scale:\n\t\treturn null\n\treturn node\n", .expected = true },
            // Simple scalar arithmetic in factory arguments and conditions is
            // folded with GDScript precedence, while overflow remains unknown.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), 1 + 2 * 3)\n", .helper = "func wrapper(node, count):\n\tif count == 7:\n\t\treturn node\n\treturn null\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), 1 + 2)\n", .helper = "func wrapper(node, count):\n\tif count == 4:\n\t\treturn node\n\treturn null\n", .expected = false },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tvar count = 9223372036854775807 + 1\n\tif count:\n\t\treturn node\n\treturn null\n", .expected = false },
            // An integer an f64 cannot represent exactly never compares equal,
            // so the comparison stays undecided instead of picking a branch.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), 9007199254740993)\n", .helper = "func wrapper(node, big):\n\tif big == 9007199254740992.0:\n\t\treturn node\n\telse:\n\t\treturn null\n", .expected = false },
            // The mirrored branches keep the ambiguity visible: whichever
            // branch a rounded comparison would wrongly pick, one direction
            // fails. An exact comparison decides both.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), 9007199254740993)\n", .helper = "func wrapper(node, big):\n\tif big == 9007199254740992.0:\n\t\treturn null\n\telse:\n\t\treturn node\n", .expected = false },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), 9007199254740992)\n", .helper = "func wrapper(node, big):\n\tif big == 9007199254740992.0:\n\t\treturn node\n\telse:\n\t\treturn null\n", .expected = true },
            // A factory default literal carries a float through the body.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node, scale = 0.0):\n\tif scale:\n\t\treturn null\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node, enabled = 1 + 1):\n\tif enabled == 2:\n\t\treturn node\n\treturn null\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node, enabled = 1 + 1):\n\tif enabled == 3:\n\t\treturn node\n\treturn null\n", .expected = false },
            // A float larger than 0.5 keeps a `>` comparison true.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), 0.75)\n", .helper = "func wrapper(node, scale):\n\tif scale > 0.5:\n\t\treturn node\n\treturn null\n", .expected = true },
            // An unknown runtime value never decides the branch.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new(), marker)\n", .helper = "func wrapper(node, scale):\n\tif scale:\n\t\treturn node\n\treturn null\n", .expected = false },
            // A chain that may fall through, is not exhaustive, or returns
            // different constructions stays unproven.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tif flag:\n\t\treturn node\n\treturn node\n", .expected = true },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tif flag:\n\t\treturn node\n", .expected = false },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tif flag:\n\t\treturn node\n\telse:\n\t\tpass\n", .expected = false },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tif flag:\n\t\treturn node\n\telse:\n\t\treturn null\n", .expected = false },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tif flag:\n\t\treturn node\n\telif other:\n\t\treturn node\n", .expected = false },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tif flag:\n\t\treturn node\n\telse:\n\t\treturn preload(\"res://widget.gd\").new()\n", .expected = false },
            // A branch that mutates bindings must not leak them into the
            // following branch or the code after the chain.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tif flag:\n\t\tvar result = node\n\t\treturn result\n\telse:\n\t\treturn result\n", .expected = false },
            // A callee does not inherit the caller's locals: only its own
            // parameters are visible, so an unbound name inside the helper
            // cannot resolve even though the caller binds it.
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\treturn forward(node)\nfunc forward(value):\n\treturn node\n", .expected = false },
            .{ .statement = "\tvar child = wrapper(preload(\"res://widget.gd\").new())\n", .helper = "func wrapper(node):\n\tvar local = node\n\treturn forward(node)\nfunc forward(value):\n\treturn local\n", .expected = false },
        }) |case| {
            // Godot 3 has no rest parameter in user functions.
            if (comptime (godot3 and std.mem.indexOf(u8, case.helper, "...") != null)) continue;
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n" ++ case.statement ++
                "\tchild.name = \"Wrapped\"\n\tadd_child(child)\n\t$Wrapped.marker\n" ++ case.helper);
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("$Wrapped.marker")).? +
                std.unicode.utf8ToUtf16LeStringLiteral("$Wrapped.").len;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case.expected, result.resolved);
        }
    }
}

test "dynamic attachment annotations accept the constructed type and its native ancestors" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.put(2, root ++ "/data.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Resource\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        inline for ([_]struct { script: []const u8, annotation: []const u8, expected: bool }{
            .{ .script = "widget", .annotation = "Label", .expected = true },
            .{ .script = "widget", .annotation = "CanvasItem", .expected = true },
            .{ .script = "widget", .annotation = "Object", .expected = true },
            .{ .script = "widget", .annotation = "Button", .expected = false },
            // The annotation matches the value, but `add_child` still needs a
            // Node, so a constructed Resource stays unproven.
            .{ .script = "data", .annotation = "Resource", .expected = false },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n\tvar child: " ++ case.annotation ++
                " = preload(\"res://" ++ case.script ++ ".gd\").new()\n\tchild.name = \"Wrapped\"\n\tadd_child(child)\n\t$Wrapped.marker\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("$Wrapped.marker")).? +
                std.unicode.utf8ToUtf16LeStringLiteral("$Wrapped.").len;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case.expected, result.resolved);
        }
    }
}

test "dynamic scene analysis continues past container annotations" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    var store = Store.init(allocator);
    defer store.deinit();
    try store.setRoot(root);
    try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
    try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
        "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
        "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
        "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
        "[node name=\"Marker\" type=\"Label\" parent=\"Panel\"]\n");
    inline for ([_]struct { prefix: []const u8, statements: []const u8, expression: []const u8, expected: bool }{
        // A container annotation on an unrelated local used to end the walk,
        // hiding the attachment that follows it.
        .{
            .prefix = "",
            .statements = "\tvar unused: Array[Node]\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Made\"\n\tadd_child(made)\n",
            .expression = "$Made.marker",
            .expected = true,
        },
        .{
            .prefix = "",
            .statements = "\tvar unused: Dictionary[String, Array[Node]]\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Made\"\n\tadd_child(made)\n",
            .expression = "$Made.marker",
            .expected = true,
        },
        .{
            .prefix = "",
            .statements = "\tvar unused: Array[Node] = preload(\"res://widget.gd\").new()\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Made\"\n\tadd_child(made)\n",
            .expression = "$Made.marker",
            .expected = true,
        },
        // A constant with a container annotation still folds as a path.
        .{
            .prefix = "const NAMES: Array[String] = \"Marker\"\n",
            .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Made\"\n\tget_node(\"Panel/%s\" % NAMES).add_child(child)\n",
            .expression = "$Panel/Marker/Made.marker",
            .expected = true,
        },
        // The annotation is still enforced for the attached node itself.
        .{
            .prefix = "",
            .statements = "\tvar child: Array[Node] = preload(\"res://widget.gd\").new()\n\tchild.name = \"Made\"\n\tadd_child(child)\n",
            .expression = "$Made.marker",
            .expected = false,
        },
    }) |case| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\n" ++ case.prefix ++ "func run():\n" ++ case.statements ++ "\t" ++ case.expression ++ "\n");
        try store.put(store.revision + 1, root ++ "/caller.gd", source);
        const marker = std.unicode.utf8ToUtf16LeStringLiteral(case.expression);
        const offset = std.mem.lastIndexOf(u16, source, marker).? + marker.len;
        const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
        try std.testing.expectEqual(case.expected, result.resolved);
        if (case.expected) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
    }
}

test "dynamic scene type annotations use a growable explicit nesting stack" {
	const allocator = std.testing.allocator;
	const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
	var store = Store.init(allocator);
	defer store.deinit();
	try store.setRoot(root);
	try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
	try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
		"[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
		"[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
	var utf8: std.ArrayList(u8) = .empty;
	defer utf8.deinit(allocator);
	try utf8.appendSlice(allocator, "extends Control\nfunc run():\n\tvar unused: ");
	for (0..1200) |_| try utf8.appendSlice(allocator, "Array[");
	try utf8.appendSlice(allocator, "Node");
	for (0..1200) |_| try utf8.append(allocator, ']');
	try utf8.appendSlice(allocator, "\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Made\"\n\tadd_child(made)\n\t$Made.marker\n");
	const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, utf8.items);
	defer allocator.free(source);
	try store.put(2, root ++ "/caller.gd", source);
	const marker = std.unicode.utf8ToUtf16LeStringLiteral("$Made.marker");
	const offset = std.mem.lastIndexOf(u16, source, marker).? + marker.len;
	const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
	try std.testing.expect(result.resolved);
	try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
}

test "member and local path aliases resolve dynamic scene parents" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Child\" type=\"Label\" parent=\".\"]\n");
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Control\n" ++
                "@onready var ready_parent = $Child\n" ++
                "@onready var shadow = $Child\n" ++
                "func attach():\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n" ++
                "\tchild.name = \"ReadyChild\"\n" ++
                "\tready_parent.add_child(child)\n" ++
                "\t$Child/ReadyChild.marker\n" ++
                "func shadowed():\n" ++
                "\tvar shadow = preload(\"res://widget.gd\").new()\n" ++
                "\tshadow.name = \"LocalShadow\"\n" ++
                "\tadd_child(shadow)\n" ++
                "\t$LocalShadow.marker\n",
        );
        try store.put(2, root ++ "/caller.gd", source);
        inline for (.{ "$Child/ReadyChild.marker", "$LocalShadow.marker" }) |expression| {
            const units = std.unicode.utf8ToUtf16LeStringLiteral(expression);
            const offset = std.mem.indexOf(u16, source, units).? + units.len;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expect(result.resolved);
            try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "member initializers attach dynamic nodes from other methods" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Control\n" ++
                "@onready var owned = preload(\"res://widget.gd\").new()\n" ++
                "var unproven = compute()\n" ++
                "func attach():\n" ++
                "\towned.name = \"Owned\"\n" ++
                "\tadd_child(owned)\n" ++
                "\t$Owned.marker\n" ++
                "func other():\n" ++
                "\tunproven.name = \"Unproven\"\n" ++
                "\tadd_child(unproven)\n" ++
                "\t$Unproven.marker\n",
        );
        try store.put(2, root ++ "/caller.gd", source);
        const owned = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("$Owned.marker")).? +
            std.unicode.utf8ToUtf16LeStringLiteral("$Owned.").len;
        const owned_result = try store.query(store.revision, root ++ "/caller.gd", owned, true, true);
        try std.testing.expect(owned_result.resolved);
        try std.testing.expectEqualStrings(root ++ "/widget.gd", owned_result.locations[0].uri);
        const unproven = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("$Unproven.marker")).? +
            std.unicode.utf8ToUtf16LeStringLiteral("$Unproven.").len;
        const unproven_result = try store.query(store.revision, root ++ "/caller.gd", unproven, true, true);
        try std.testing.expect(!unproven_result.resolved);
    }
}

test "dynamic attachment paths normalize dot segments against the origin" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n");
        inline for (.{
            // `./Panel` and `Panel/../Panel` name the same static node.
            "\tvar panel = get_node(\"./Panel\")\n",
            "\tvar panel = get_node(\"Panel/../Panel\")\n",
        }) |parent| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n" ++ parent ++
                "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Attached\"\n\tpanel.add_child(child)\n\t$Panel/Attached.marker\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expect(result.resolved);
            try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "readable add_child names a colliding child with the engine serial suffix" {
    @setEvalBranchQuota(20000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Existing\" type=\"Label\" parent=\".\"]\n" ++
            "[node name=\"Existing2\" type=\"Label\" parent=\".\"]\n" ++
            "[node name=\"Existing9\" type=\"Label\" parent=\".\"]\n");
        inline for (.{
            // A unique name is kept as-is.
            .{ "Runtime", "\tadd_child(child, true)\n\t$Runtime.marker\n", true },
            // A collision appends the next free number.
            .{ "Existing", "\tadd_child(child, true)\n\t$Existing3.marker\n", true },
            // A trailing number is stripped before counting, so Existing2
            // continues from the same base.
            .{ "Existing2", "\tadd_child(child, true)\n\t$Existing3.marker\n", true },
            // The stripped number is incremented with decimal carry.
            .{ "Existing9", "\tadd_child(child, true)\n\t$Existing10.marker\n", true },
            // Without the readable flag the engine uses its global counter,
            // which is not statically known.
            .{ "Existing", "\tadd_child(child)\n\t$Existing2.marker\n", false },
            .{ "Existing", "\tadd_child(child, false)\n\t$Existing2.marker\n", false },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"" ++ case[0] ++ "\"\n" ++ case[1]);
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case[2], result.resolved);
        }
    }
}

test "readable add_child suffixes honour the project numeric separator" {
    @setEvalBranchQuota(20000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const Case = struct { setting: []const u8, path: []const u8 };
    for ([_]Case{
        .{ .setting = "naming/node_name_num_separator=2", .path = "$Existing_2.marker" },
        .{ .setting = "naming/node_name_num_separator=2", .path = "get_node(\"Existing_2\").marker" },
        .{ .setting = "naming/node_name_num_separator=1", .path = "get_node(\"Existing 2\").marker" },
        .{ .setting = "naming/node_name_num_separator=3", .path = "get_node(\"Existing-2\").marker" },
        .{ .setting = "naming/node_name_num_separator=0", .path = "get_node(\"Existing2\").marker" },
        // An unset setting keeps the engine's registered `0` default.
        .{ .setting = "", .path = "get_node(\"Existing2\").marker" },
    }) |case| {
        var store = Store.init(allocator);
        defer store.deinit();
        try store.setRoot(root);
        const project = try std.fmt.allocPrint(allocator, "[editor]\n{s}\n", .{case.setting});
        defer allocator.free(project);
        try store.setProject(project);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Existing\" type=\"Label\" parent=\".\"]\n");
        const text = try std.fmt.allocPrint(allocator, "extends Control\nfunc run():\n" ++
            "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Existing\"\n\tadd_child(child, true)\n\t{s}\n", .{case.path});
        defer allocator.free(text);
        const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, text);
        defer allocator.free(source);
        try store.put(store.revision + 1, root ++ "/caller.gd", source);
        const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
        try std.testing.expect(result.resolved);
        try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
    }
}

test "literal parent expressions resolve dynamic scene attachment paths" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
            "[node name=\"Marker\" type=\"Label\" parent=\"Panel\"]\n");
        inline for (.{
            .{ "\t$Panel.add_child(child)\n\t$Panel/Made.marker\n", true },
            .{ "\tget_node(\"Panel\").add_child(child)\n\t$Panel/Made.marker\n", true },
            .{ "\tget_node(\"Panel/\" + \"Marker\").add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            .{ "\tself.get_node(\"Panel\").add_child(child)\n\t$Panel/Made.marker\n", true },
            .{ "\t$Panel.add_child(child, true)\n\t$Panel/Made.marker\n", true },
            .{ "\t$Panel/Marker.add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            .{ "\t$Panel.get_node(\"Marker\").add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            .{ "\t$Panel.get_node(\"Marker\").add_child(child, true)\n\t$Panel/Marker/Made.marker\n", true },
            .{ "\tget_node(\"Panel\").get_node(\"Marker\").add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            .{ "\t$Panel.get_node(\"Absent\").add_child(child)\n\t$Panel/Absent/Made.marker\n", false },
            .{ "\tget_node(\"Panel\").get_node_or_null(\"Marker\").call_deferred(\"add_child\", child)\n\t$Panel/Marker/Made.marker\n", true },
            .{ "\t$Panel.call_deferred(&\"add_child\", child)\n\t$Panel/Made.marker\n", !godot3 },
            .{ "\t$Missing.add_child(child)\n\t$Missing/Made.marker\n", false },
            .{ "\tchild.add_child(grand)\n\t$Made/Grand.marker\n", false },
        }) |case| {
            const expected = case[1];
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Made\"\n" ++
                "\tvar grand = preload(\"res://widget.gd\").new()\n\tgrand.name = \"Grand\"\n" ++ case[0]);
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(expected, result.resolved);
        }
    }
}

test "class-level constants fold into static scene paths" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
            "[node name=\"Marker\" type=\"Label\" parent=\"Panel\"]\n");
        inline for (.{
            // A class-level constant folds into the path, alone or joined with
            // string literals and another constant.
            .{ "const BASE = \"Panel\"\nconst CHILD = BASE + \"/Marker\"\n", "\tget_node(BASE).add_child(child)\n\t$Panel/Made.marker\n", true },
            .{ "const BASE = \"Panel\"\nconst CHILD = BASE + \"/Marker\"\n", "\tget_node(CHILD).add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            .{ "const BASE = \"Panel/\"\n", "\tget_node(BASE + \"Marker\").add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            // A later reassignment makes the value dynamic.
            .{ "const BASE = \"Panel\"\n", "\tBASE = other\n\tget_node(BASE).add_child(child)\n\t$Panel/Made.marker\n", false },
            // A function-local constant declared before the use folds like a
            // class constant.
            .{ "", "\tconst LOCAL = \"Panel\"\n\tget_node(LOCAL).add_child(child)\n\t$Panel/Made.marker\n", true },
            // It does not leak into another function.
            .{ "func other():\n\tconst OUTER = \"Panel\"\n", "\tget_node(OUTER).add_child(child)\n\t$Panel/Made.marker\n", false },
            // A constant declared inside a branch may not run, so it is not
            // visible after the suite.
            .{ "", "\tif flag:\n\t\tconst LOCAL = \"Panel\"\n\tget_node(LOCAL).add_child(child)\n\t$Panel/Made.marker\n", false },
            // A local constant reassigned later is dynamic.
            .{ "", "\tconst LOCAL = \"Panel\"\n\tLOCAL = other\n\tget_node(LOCAL).add_child(child)\n\t$Panel/Made.marker\n", false },
            // A constant declared after the use is not visible, even in the
            // same function.
            .{ "", "\tget_node(AFTER).add_child(child)\n\tconst AFTER = \"Panel\"\n\t$Panel/Made.marker\n", false },
            // A constant declared after the use is not visible.
            .{ "const BASE = \"Panel\"\n", "\tget_node(LATER).add_child(child)\n\t$Panel/Made.marker\n", false },
            // A non-constant value stays unproven.
            .{ "var BASE = \"Panel\"\n", "\tget_node(BASE).add_child(child)\n\t$Panel/Made.marker\n", false },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\n" ++ case[0] ++ "func run():\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Made\"\n" ++ case[1] ++
                "const LATER = \"Panel\"\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case[2], result.resolved);
        }
    }
}

test "static scene path constants respect the nearest declaration and scope" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/outer.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.put(2, root ++ "/inner.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: String\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[ext_resource type=\"Script\" path=\"res://outer.gd\" id=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://inner.gd\" id=3]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Outer\" type=\"Label\" parent=\".\"]\nscript = ExtResource(2)\n" ++
            "[node name=\"Inner\" type=\"Label\" parent=\".\"]\nscript = ExtResource(3)\n");
        inline for (.{
            .{ "", "\tconst PATH = \"Inner\"\n", true },
            .{ "", "\tconst PATH: String = \"Inner\"\n", true },
            .{ "", "\tconst PATH := \"Inner\"\n", true },
            .{ "", "\tvar PATH = \"Inner\"\n", true },
            .{ "", "\tvar PATH: String = \"Inner\"\n", true },
            .{ "", "\tvar PATH = \"Inner\"\n\tPATH += \"Other\"\n", false },
            .{ "", "\tvar PATH = runtime_path\n", false },
            .{ "", "\tconst PATH = runtime_path\n", false },
            .{ "func other():\n\tconst PATH = \"Inner\"\n", "", false },
            .{ "func other():\n\tvar PATH = \"Inner\"\n", "", false },
            .{ "", "\tif flag:\n\t\tconst PATH = \"Inner\"\n", false },
            .{ "", "\tif flag:\n\t\tvar PATH = \"Inner\"\n", false },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nconst PATH = \"Outer\"\n" ++
                case[0] ++ "func run():\n" ++ case[1] ++ "\tget_node(PATH).marker\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case[2], result.resolved);
            if (case[2]) {
                try std.testing.expectEqual(@as(usize, 1), result.locations.len);
                try std.testing.expectEqualStrings(root ++ "/inner.gd", result.locations[0].uri);
            }
        }
    }
}

test "Unicode padded scene paths resolve the character width of the selected profile" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=2]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"X \u{1f600}\" type=\"Label\" parent=\".\"]\nscript = ExtResource(2)\n");
        inline for (.{ "\"X%2s\" % \"\u{1f600}\"", "\"X%2c\" % 128512" }) |expression| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n\tget_node(" ++ expression ++ ").marker\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(!godot3, result.resolved);
            if (result.resolved) {
                try std.testing.expectEqual(@as(usize, 1), result.locations.len);
                try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
            }
        }
    }
}

test "deeply nested static path wrappers fold without recursive calls" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        const layers = 1000;
        var path: std.ArrayList(u8) = .empty;
        defer path.deinit(allocator);
        try path.appendSlice(allocator, "\"Panel\"");
        for (0..layers) |_| {
            try path.insertSlice(allocator, 0, "(");
            try path.append(allocator, ')');
        }
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(allocator);
        try source.appendSlice(allocator, "const PATH = ");
        try source.appendSlice(allocator, path.items);
        try source.append(allocator, '\n');
        const wide = try std.unicode.utf8ToUtf16LeAlloc(allocator, source.items);
        defer allocator.free(wide);
        const revision = store.revision + 1;
        try store.put(revision, root ++ "/caller.gd", wide);
        const file = store.files.getPtr(root ++ "/caller.gd").?;
        const string_index = for (file.snapshot.tokens, 0..) |token, index| {
            if (token.kind == .string) break index;
        } else return error.TestUnexpectedResult;
        const folded = (try store.staticPathExpression(file, string_index - layers, string_index + layers + 1, 0)) orelse
            return error.TestUnexpectedResult;
        defer allocator.free(folded);
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("Panel"), folded);
    }
}

test "deeply nested path formatting folds without recursive calls" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        const layers = 200;
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(allocator);
        try source.appendSlice(allocator, "const PATH0 = \"Panel\"\n");
        for (1..layers + 1) |layer| {
            const layer_text = try std.fmt.allocPrint(allocator, "{d}", .{layer});
            defer allocator.free(layer_text);
            const previous_text = try std.fmt.allocPrint(allocator, "{d}\n", .{layer - 1});
            defer allocator.free(previous_text);
            try source.appendSlice(allocator, "const PATH");
            try source.appendSlice(allocator, layer_text);
            try source.appendSlice(allocator, " = \"Panel%s\" % PATH");
            try source.appendSlice(allocator, previous_text);
        }
        try source.appendSlice(allocator, "const QUERY = PATH200\n");
        const wide = try std.unicode.utf8ToUtf16LeAlloc(allocator, source.items);
        defer allocator.free(wide);
        const revision = store.revision + 1;
        try store.put(revision, root ++ "/caller.gd", wide);
        const file = store.files.getPtr(root ++ "/caller.gd").?;
        const query_index = for (file.snapshot.tokens, 0..) |token, index| {
            if (token.kind == .identifier and std.mem.eql(u16, file.document.source[@min(token.start, file.document.source.len)..@min(token.end, file.document.source.len)], std.unicode.utf8ToUtf16LeStringLiteral("QUERY"))) break index;
        } else return error.TestUnexpectedResult;
        var expression_end = query_index + 1;
        while (expression_end < file.snapshot.tokens.len and file.snapshot.tokens[expression_end].kind != .newline and
            file.snapshot.tokens[expression_end].kind != .eof) : (expression_end += 1)
        {}
        const folded = (try store.staticPathExpression(file, query_index + 2, expression_end, 0)) orelse
            return error.TestUnexpectedResult;
        defer allocator.free(folded);
        var expected: std.ArrayList(u16) = .empty;
        defer expected.deinit(allocator);
        for (0..layers + 1) |_| try expected.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("Panel"));
        try std.testing.expectEqualSlices(u16, expected.items, folded);
    }
}

test "dynamic construction wrappers grow with the source instead of a fixed nesting cap" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        var source: std.ArrayList(u16) = .empty;
        defer source.deinit(allocator);
        try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n\tvar made = "));
        for (0..5000) |_| try source.append(allocator, '(');
        try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("preload(\"res://widget.gd\").new()"));
        for (0..5000) |_| try source.append(allocator, ')');
        try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("\n\tmade.name = \"Deep\"\n\tadd_child(made)\n\t$Deep.marker\n"));
        try store.put(2, root ++ "/caller.gd", source.items);
        const offset = std.mem.lastIndexOf(u16, source.items, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
        try std.testing.expect(result.resolved);
        try std.testing.expectEqual(@as(usize, 1), result.locations.len);
        try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
    }
}

test "local path variables fold into static scene paths" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    var store = Store.init(allocator);
    defer store.deinit();
    try store.setRoot(root);
    try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
    try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
        "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
        "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
        "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
        "[node name=\"Marker\" type=\"Label\" parent=\"Panel\"]\n");
    inline for (.{
        // A local `var` path declared before the use folds like a constant.
        .{ "", "\tvar local = \"Panel\"\n\tget_node(local).add_child(child)\n\t$Panel/Made.marker\n", true },
        // A typed local with a qualified type annotation folds too.
        .{ "", "\tvar local: NodePath = \"Panel\"\n\tget_node(local).add_child(child)\n\t$Panel/Made.marker\n", true },
        // A later reassignment makes the value dynamic.
        .{ "", "\tvar local = \"Panel\"\n\tlocal = other\n\tget_node(local).add_child(child)\n\t$Panel/Made.marker\n", false },
        // Compound string formatting assignment also makes the value dynamic.
        .{ "", "\tvar local = \"Panel\"\n\tlocal %= suffix\n\tget_node(local).add_child(child)\n\t$Panel/Made.marker\n", false },
        // Another function's local does not leak into this one.
        .{ "func other():\n\tvar outer = \"Panel\"\n", "\tget_node(outer).add_child(child)\n\t$Panel/Made.marker\n", false },
        // A local declared inside a branch may not run.
        .{ "", "\tif flag:\n\t\tvar local = \"Panel\"\n\tget_node(local).add_child(child)\n\t$Panel/Made.marker\n", false },
        // A class member is not a function local.
        .{ "var member = \"Panel\"\n", "\tget_node(member).add_child(child)\n\t$Panel/Made.marker\n", false },
        // A nearer `var` shadows an outer constant.
        .{ "const BASE = \"Panel\"\n", "\tvar BASE = dynamic\n\tget_node(BASE).add_child(child)\n\t$Panel/Made.marker\n", false },
        // A local declaration after the use is not visible.
        .{ "", "\tget_node(later).add_child(child)\n\tvar later = \"Panel\"\n\t$Panel/Made.marker\n", false },
    }) |case| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\n" ++ case[0] ++ "func run():\n" ++
            "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Made\"\n" ++ case[1]);
        try store.put(store.revision + 1, root ++ "/caller.gd", source);
        const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
        try std.testing.expectEqual(case[2], result.resolved);
    }
}

test "provable format expressions fold into static scene paths" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
            "[node name=\"True\" type=\"Control\" parent=\"Panel\"]\n" ++
            "[node name=\"False\" type=\"Control\" parent=\"Panel\"]\n" ++
            "[node name=\"true\" type=\"Control\" parent=\"Panel\"]\n" ++
            "[node name=\"false\" type=\"Control\" parent=\"Panel\"]\n" ++
            "[node name=\"Item1\" type=\"Control\" parent=\"Panel\"]\n" ++
            "[node name=\"Itemff\" type=\"Control\" parent=\"Panel\"]\n" ++
            "[node name=\"ItemFF\" type=\"Control\" parent=\"Panel\"]\n" ++
            "[node name=\"Item10\" type=\"Control\" parent=\"Panel\"]\n" ++
            "[node name=\"Item16\" type=\"Control\" parent=\"Panel\"]\n" ++
            "[node name=\"Item1000\" type=\"Control\" parent=\"Panel\"]\n" ++
            "[node name=\"Item7\" type=\"Control\" parent=\"Panel\"]\n" ++
            "[node name=\"Item-7\" type=\"Control\" parent=\"Panel\"]\n" ++
            "[node name=\"Item00001\" type=\"Control\" parent=\"Panel\"]\n" ++
            "[node name=\"Marker\" type=\"Label\" parent=\"Panel\"]\n" ++
            "[node name=\"Sub2\" type=\"Control\" parent=\"Panel/Marker\"]\n" ++
            "[node name=\"Unique\" type=\"Control\" parent=\".\"]\nunique_name_in_owner = true\n");
        inline for (.{
            // A single `%s` and a literal `%%` fold to a concrete path.
            .{ "", "\tget_node(\"Panel/%s\" % \"Marker\").add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            .{ "", "\tget_node(\"Panel/%s\" % true).add_child(child)\n\t$Panel/True/Made.marker\n", godot3 },
            .{ "", "\tget_node(\"Panel/%s\" % true).add_child(child)\n\t$Panel/true/Made.marker\n", !godot3 },
            .{ "const ENABLED = true\n", "\tget_node(\"Panel/%s\" % ENABLED).add_child(child)\n\t$Panel/True/Made.marker\n", godot3 },
            .{ "const ENABLED = true\n", "\tget_node(\"Panel/%s\" % ENABLED).add_child(child)\n\t$Panel/true/Made.marker\n", !godot3 },
            .{ "", "\tget_node(NodePath(\"Panel/Marker\")).add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            .{ "", "\tget_node(\"%%Unique\" % []).add_child(child)\n\t$Unique/Made.marker\n", true },
            // A constant argument folds like a literal.
            .{ "const NAME = \"Marker\"\n", "\tget_node(\"Panel/%s\" % NAME).add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            // A typed constant and a parenthesized expression fold the same way.
            .{ "const NAME: String = \"Marker\"\n", "\tget_node(\"Panel/%s\" % NAME).add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            .{ "", "\tget_node((\"Panel\" + \"/Marker\")).add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            // A constant declared in a branch is visible inside that suite...
            .{ "", "\tif true:\n\t\tconst INNER = \"Marker\"\n\t\tget_node(\"Panel/%s\" % INNER).add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            // ...including a deeper nested suite, but not after the suite ends.
            .{ "", "\tif true:\n\t\tconst INNER = \"Marker\"\n\t\tif true:\n\t\t\tget_node(\"Panel/%s\" % INNER).add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            .{ "", "\tif true:\n\t\tconst INNER = \"Marker\"\n\tget_node(\"Panel/%s\" % INNER).add_child(child)\n\t$Panel/Marker/Made.marker\n", false },
            .{ "", "\tfor step in [1]:\n\t\tconst INNER = \"Marker\"\n\tget_node(\"Panel/%s\" % INNER).add_child(child)\n\t$Panel/Marker/Made.marker\n", false },
            // Multiple placeholders consume arguments left to right, and an
            // array literal supplies one element per placeholder.
            .{ "", "\tget_node(\"%s/%s\" % [\"Panel\", \"Marker\"]).add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            // Concatenation binds looser than formatting on both sides.
            .{ "", "\tget_node(\"Panel/\" + \"%s\" % \"Marker\").add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            // An unknown name, a non-string directive or a placeholder count
            // mismatch stays unproven instead of guessing.
            .{ "", "\tget_node(\"Panel/%s\" % NAME).add_child(child)\n\t$Panel/Marker/Made.marker\n", false },
            // A line continuation inside the literal is decoded; an unknown
            // escape stays unproven.
            .{ "", "\tget_node(\"Panel/Mar\\\nker\").add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
            .{ "", "\tget_node(\"Panel/\\qMarker\").add_child(child)\n\t$Panel/qMarker/Made.marker\n", false },
            // An integer directive folds too, with the engine's base rules.
            // A formatted segment is prefixed because a purely numeric path
            // segment is a child index, not a node name.
            .{ "", "\tget_node(\"Panel/Item%d\" % 1).add_child(child)\n\tget_node(\"Panel/Item1/Made\").marker\n", true },
            .{ "", "\tget_node(\"Panel/Item%x\" % 255).add_child(child)\n\tget_node(\"Panel/Itemff/Made\").marker\n", true },
            .{ "", "\tget_node(\"Panel/Item%X\" % 255).add_child(child)\n\tget_node(\"Panel/ItemFF/Made\").marker\n", true },
            .{ "", "\tget_node(\"Panel/Item%o\" % 8).add_child(child)\n\tget_node(\"Panel/Item10/Made\").marker\n", true },
            // Integer literals accept the generation's prefixes and underscores.
            .{ "", "\tget_node(\"Panel/Item%d\" % 0x10).add_child(child)\n\tget_node(\"Panel/Item16/Made\").marker\n", true },
            .{ "", "\tget_node(\"Panel/Item%d\" % 1_000).add_child(child)\n\tget_node(\"Panel/Item1000/Made\").marker\n", true },
            // `%s` prints an integer in decimal.
            .{ "", "\tget_node(\"Panel/Item%s\" % 7).add_child(child)\n\tget_node(\"Panel/Item7/Made\").marker\n", true },
            .{ "const INDEX: int = 7\n", "\tget_node(\"Panel/Item%d\" % INDEX).add_child(child)\n\tget_node(\"Panel/Item7/Made\").marker\n", true },
            .{ "const INDEX = 7\n", "\tvar INDEX = 8\n\tget_node(\"Panel/Item%d\" % INDEX).add_child(child)\n\tget_node(\"Panel/Item7/Made\").marker\n", false },
            .{ "", "\tconst INDEX = -7\n\tget_node(\"Panel/Item%d\" % INDEX).add_child(child)\n\tget_node(\"Panel/Item-7/Made\").marker\n", true },
            .{ "", "\tconst INDEX = 7\n\tINDEX = 8\n\tget_node(\"Panel/Item%d\" % INDEX).add_child(child)\n\tget_node(\"Panel/Item7/Made\").marker\n", false },
            .{ "", "\tconst INDEX = 42\n\tvar panel = preload(\"res://widget.gd\").new()\n\tpanel.name = \"Generated42\"\n\tadd_child(panel)\n\tget_node(\"Generated%d\" % INDEX).add_child(child)\n\t$Generated42/Made.marker\n", true },
            // An array literal supplies one argument per placeholder, mixing
            // strings and integers.
            .{ "", "\tget_node(\"Panel/%s/Sub%d\" % [\"Marker\", 2]).add_child(child)\n\tget_node(\"Panel/Marker/Sub2/Made\").marker\n", true },
            // Flags and width are applied exactly as the engine applies them.
            .{ "", "\tget_node(\"Panel/Item%05d\" % 1).add_child(child)\n\tget_node(\"Panel/Item00001/Made\").marker\n", true },
            // Precision only affects floating-point directives.
            .{ "", "\tget_node(\"Panel/Item%.3d\" % 1).add_child(child)\n\tget_node(\"Panel/Item1/Made\").marker\n", true },
            // A float whose expansion would need rounding stays unproven.
            .{ "", "\tget_node(\"Panel/Item%.2f\" % 0.125).add_child(child)\n\t$Panel/Item0.12/Made.marker\n", false },
            // The directive spellings Godot rejects stay unproven.
            .{ "", "\tget_node(\"Panel/%i\" % 1).add_child(child)\n\t$Panel/1/Made.marker\n", false },
            // A string is not a number for an integer directive.
            .{ "", "\tget_node(\"Panel/%d\" % \"1\").add_child(child)\n\t$Panel/1/Made.marker\n", false },
            .{ "", "\tget_node(\"Panel/%s/%s\" % [\"Marker\"]).add_child(child)\n\t$Panel/Marker/A/Made.marker\n", false },
            .{ "", "\tget_node(\"Panel\" % \"Marker\").add_child(child)\n\t$Panel/Marker/Made.marker\n", false },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\n" ++ case[0] ++ "func run():\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Made\"\n" ++ case[1]);
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case[2], result.resolved);
        }
    }
}

test "scene path formatting uses only proven float constant bindings" {
    @setEvalBranchQuota(100_000);
    const allocator = std.testing.allocator;
    const literal = std.unicode.utf8ToUtf16LeStringLiteral;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const uri = root ++ "/caller.gd";
    for ([_]bool{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", literal("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=2]\n" ++
            "[node name=\"Root\" type=\"Node\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"ItemA\" type=\"Label\" parent=\".\"]\nscript = ExtResource(2)\n");
        const cases = [_]struct { source: []const u16, expected: ?[]const u16 }{
            .{ .source = literal("const VALUE = 1.25\nfunc run():\n\tget_node(\"Item%s\" % VALUE).marker\n"), .expected = literal("Item1.25") },
            .{ .source = literal("const VALUE: float = -1.25\nfunc run():\n\tget_node(\"Item%f\" % VALUE).marker\n"), .expected = literal("Item-1.250000") },
            .{ .source = literal("const VALUE = 0.1\nfunc run():\n\tget_node(\"Item%f\" % VALUE).marker\n"), .expected = null },
            .{ .source = literal("const VALUE = 65.5\nfunc run():\n\tget_node(\"Item%c\" % VALUE).marker\n"), .expected = literal("ItemA") },
            .{ .source = literal("func run():\n\tconst VALUE := 65.5\n\tget_node(\"Item%c\" % VALUE).marker\n"), .expected = literal("ItemA") },
            .{ .source = literal("const VALUE = 65.5\nfunc run(VALUE):\n\tget_node(\"Item%c\" % VALUE).marker\n"), .expected = null },
            .{ .source = literal("const VALUE = 65.5\nfunc run():\n\tvar VALUE = input\n\tget_node(\"Item%c\" % VALUE).marker\n"), .expected = null },
            .{ .source = literal("const VALUE = 65.5\nfunc run():\n\tVALUE = input\n\tget_node(\"Item%c\" % VALUE).marker\n"), .expected = null },
            .{ .source = literal("const VALUE: int = 65.5\nfunc run():\n\tget_node(\"Item%c\" % VALUE).marker\n"), .expected = null },
        };
        for (cases, 0..) |case, case_index| {
            try store.put(store.revision + 1, uri, case.source);
            const file = store.files.getPtr(uri).?;
            const start = Store.tokenAt(file, std.mem.indexOfScalar(u16, case.source, '"').?).?;
            const end = Store.tokenAt(file, std.mem.lastIndexOfScalar(u16, case.source, ')').?).?;
            const path = try store.staticScenePath(file, start, end);
            defer if (path) |value| allocator.free(value);
            errdefer std.debug.print("float format case {d} (3.x profile: {})\n", .{ case_index, godot3 });
            if (case.expected) |expected| {
                try std.testing.expectEqualSlices(u16, expected, path orelse return error.TestUnexpectedResult);
            } else try std.testing.expect(path == null);
            const offset = std.mem.lastIndexOf(u16, case.source, literal("marker")).?;
            const result = try store.query(store.revision, uri, offset, true, true);
            try std.testing.expectEqual(if (case.expected) |expected| std.mem.eql(u16, expected, literal("ItemA")) else false, result.resolved);
        }
    }
}

test "inferred constants fold into static scene paths" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    var store = Store.init(allocator);
    defer store.deinit();
    try store.setRoot(root);
    try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
    try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
        "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
        "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
        "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
        "[node name=\"Marker\" type=\"Label\" parent=\"Panel\"]\n");
    inline for (.{
        // Godot 4's `:=` infers the constant type but keeps the value static.
        .{ "const NAME := \"Marker\"\n", "\tget_node(\"Panel/%s\" % NAME).add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
        .{ "", "\tconst NAME := \"Marker\"\n\tget_node(\"Panel/%s\" % NAME).add_child(child)\n\t$Panel/Marker/Made.marker\n", true },
        // A reassigned inferred constant is dynamic.
        .{ "const NAME := \"Marker\"\n", "\tNAME = \"Other\"\n\tget_node(\"Panel/%s\" % NAME).add_child(child)\n\t$Panel/Marker/Made.marker\n", false },
    }) |case| {
        const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\n" ++ case[0] ++ "func run():\n" ++
            "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Made\"\n" ++ case[1]);
        try store.put(store.revision + 1, root ++ "/caller.gd", source);
        const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
        try std.testing.expectEqual(case[2], result.resolved);
    }
}

test "direct get_node queries fold constants with the same scope rules" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=2]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
            "[node name=\"Marker\" type=\"Label\" parent=\"Panel\"]\nscript = ExtResource(2)\n");
        inline for (.{
            // A literal path resolves in both generations.
            .{ "", "\tget_node(\"Panel/Marker\").marker\n", true },
            .{ "", "\tget_node(NodePath(\"Panel/Marker\")).marker\n", true },
            .{ "", "\tget_node(NodePath((\"Panel\" + \"/Marker\"))).marker\n", true },
            // A class-level constant folds into a direct `get_node` argument.
            .{ "const BASE = \"Panel/Marker\"\n", "\tget_node(BASE).marker\n", true },
            // A function-local constant declared before the use folds too.
            .{ "", "\tconst LOCAL = \"Panel/Marker\"\n\tget_node(LOCAL).marker\n", true },
            // It does not leak into another function.
            .{ "func other():\n\tconst OUTER = \"Panel/Marker\"\n", "\tget_node(OUTER).marker\n", false },
            // A constant declared inside a branch may not run.
            .{ "", "\tif flag:\n\t\tconst LOCAL = \"Panel/Marker\"\n\tget_node(LOCAL).marker\n", false },
            // A reassigned constant is dynamic.
            .{ "", "\tconst LOCAL = \"Panel/Marker\"\n\tLOCAL = other\n\tget_node(LOCAL).marker\n", false },
            // A constant declared after the use is not visible.
            .{ "", "\tget_node(AFTER).marker\n\tconst AFTER = \"Panel/Marker\"\n", false },
            // A non-constant value stays unproven.
            .{ "var BASE = \"Panel/Marker\"\n", "\tget_node(BASE).marker\n", false },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\n" ++ case[0] ++ "func run():\n" ++ case[1]);
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            if (case[2] != result.resolved) std.debug.print("direct godot3={} expected={} got={} case={s}\n", .{ godot3, case[2], result.resolved, case[1] });
            try std.testing.expectEqual(case[2], result.resolved);
        }
    }
}

test "chained get_node receivers follow the receiver path" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=2]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
            "[node name=\"Child\" type=\"Label\" parent=\"Panel\"]\nscript = ExtResource(2)\n" ++
            "[node name=\"Marker\" type=\"Label\" parent=\"Panel/Child\"]\nscript = ExtResource(2)\n" ++
            "[node name=\"Sibling\" type=\"Label\" parent=\"Panel\"]\nscript = ExtResource(2)\n" ++
            "[node name=\"Unique\" type=\"Label\" parent=\".\"]\nunique_name_in_owner = true\nscript = ExtResource(2)\n");
        inline for (.{
            .{ "", "\t$Panel.get_node(\"Child\").marker\n", true },
            .{ "", "\t$Panel.get_node_or_null(\"Child\").marker\n", true },
            .{ "", "\t$Panel.get_node(\"Child\").get_node(\"Marker\").marker\n", true },
            .{ "", "\tget_node(\"Panel\").get_node(\"Child\").marker\n", true },
            .{ "", "\tself.get_node(\"Panel\").get_node(\"Child\").marker\n", true },
            .{ "", "\tget_node(\"Panel\").get_node(\"Child\").get_node(\"Marker\").marker\n", true },
            .{ "", "\t$Panel/Child.get_node(\"../Sibling\").marker\n", true },
            .{ "", "\t$Panel.get_node(\"%Unique\").marker\n", true },
            .{ "const CHILD = \"Child\"\n", "\t$Panel.get_node(CHILD).marker\n", true },
            .{ "", "\t$Panel.get_node(\"Ch\" + \"ild\").marker\n", true },
            .{ "", "\t$Panel.get_node(\".\").marker\n", false },
            .{ "", "\t$Panel.get_node(runtime_path()).marker\n", false },
            .{ "func get_node(path):\n\treturn null\n", "\tget_node(\"Panel\").get_node(\"Child\").marker\n", false },
            .{ "", "\t$Panel.get_node(\"Absent\").marker\n", false },
            .{ "", "\tvar panel = $Panel\n\tpanel.get_node(\"Child\").marker\n", false },
        }) |case| {
            const expected = case[2];
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\n" ++ case[0] ++ "func run():\n" ++ case[1]);
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(expected, result.resolved);
            if (expected) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "chained get_node completions list receiver children" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n\tget_node(\"Panel\").get_node_or_null(\"Ch\")\n");
        try store.put(1, root ++ "/caller.gd", source);
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
            "[node name=\"Child\" type=\"Label\" parent=\"Panel\"]\n" ++
            "[node name=\"Choice\" type=\"Label\" parent=\"Panel\"]\n" ++
            "[node name=\"Other\" type=\"Control\" parent=\".\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\"Other\"]\n" ++
            "[node name=\"Child\" type=\"Label\" parent=\"Other/Panel\"]\n" ++
            "[node name=\"Cherry\" type=\"Label\" parent=\"Other/Panel\"]\n");
        const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("Ch\"")).? + 2;
        const paths = (try store.scenePathCompletions(arena.allocator(), root ++ "/caller.gd", offset, null)).?;
        try std.testing.expectEqual(@as(usize, 1), paths.items.len);
        try std.testing.expectEqualStrings("Child", paths.items[0].text);
    }
}

test "provably false branches do not contribute dynamic scene nodes" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        inline for (.{
            // A condition that provably holds lets the attachment resolve.
            .{ "true", "Label" },
            .{ "not false", "Label" },
            .{ "(true)", "Label" },
            // A condition that provably cannot hold leaves the receiver
            // unresolved rather than proving an attachment.
            .{ "false", @as(?[]const u8, null) },
            .{ "\"a\" == \"b\"", @as(?[]const u8, null) },
            .{ "\"a\" != \"a\"", @as(?[]const u8, null) },
            .{ "not true", @as(?[]const u8, null) },
            // `and` / `or` short circuit: one deciding side is enough even
            // when the other is unknown, and `and` binds tighter than `or`.
            .{ "false and flag", @as(?[]const u8, null) },
            .{ "true or flag", "Label" },
            .{ "true and true", "Label" },
            .{ "false or false", @as(?[]const u8, null) },
            .{ "flag or true", "Label" },
            .{ "flag and false", @as(?[]const u8, null) },
            .{ "true or false and false", "Label" },
            .{ "(true or false) and false", @as(?[]const u8, null) },
            // Literals follow the engine's truthiness: zero numbers, an empty
            // string and `null` are false; other numbers and strings are true.
            .{ "0", @as(?[]const u8, null) },
            .{ "0.0", @as(?[]const u8, null) },
            .{ "0x0", @as(?[]const u8, null) },
            .{ "-0", @as(?[]const u8, null) },
            .{ "1", "Label" },
            .{ "0.5", "Label" },
            // Supported arithmetic folds to its numeric truthiness.
            .{ "1 + 1", "Label" },
            .{ "1 - 1", @as(?[]const u8, null) },
            .{ "2 * 3", "Label" },
            .{ "3 / 2", "Label" },
            .{ "1 / 2", @as(?[]const u8, null) },
            .{ "5.0 / 2 == 2.5", "Label" },
            .{ "5 % 2", "Label" },
            .{ "5 % 5", @as(?[]const u8, null) },
            .{ "-5 % 2 == -1", "Label" },
            .{ "5.5 % 2.0 == 1.5", "Label" },
            .{ "1 + 5 % 2", "Label" },
            .{ "8 / 2 / 2 == 2", "Label" },
            .{ "1 / 0 == 0", "Label" },
            .{ "1 | 2 == 3", "Label" },
            .{ "3 & 1 == 1", "Label" },
            .{ "1 ^ 3 == 2", "Label" },
            .{ "1 << 3 == 8", "Label" },
            .{ "8 >> 2 == 2", "Label" },
            .{ "~(-2) == 1", "Label" },
            .{ "1 | 2 + 3 == 5", "Label" },
            .{ "1 + 2 | 3 == 3", "Label" },
            .{ "1 << 64 == 0", "Label" },
            .{ "-1 << 2 == 0", "Label" },
            .{ "\"\"", @as(?[]const u8, null) },
            .{ "\"x\"", "Label" },
            .{ "null", @as(?[]const u8, null) },
            // Numeric comparisons use the value, not the spelling.
            .{ "1 == 1", "Label" },
            .{ "1 == 1.0", "Label" },
            .{ "1 != 1.0", @as(?[]const u8, null) },
            .{ "0x10 == 16", "Label" },
            .{ "0b101 == 5", "Label" },
            .{ "1 < 2", "Label" },
            .{ "2 <= 1", @as(?[]const u8, null) },
            .{ "1.5 > 1", "Label" },
            .{ "1 + 2 == 3", "Label" },
            .{ "2 * 3 < 5", @as(?[]const u8, null) },
            .{ "1 + 2 == 4", @as(?[]const u8, null) },
            .{ "-1 < 0", "Label" },
            // An integer an f64 cannot represent exactly is not compared.
            .{ "9007199254740993 == 9007199254740992.0", "Label" },
            // String comparisons decode escapes before comparing.
            .{ "\"a\" == \"\\u0061\"", "Label" },
            .{ "\"a\" != \"\\u0062\"", "Label" },
            .{ "\"a\" < \"b\"", "Label" },
            .{ "null == null", "Label" },
            .{ "1 == \"1\"", "Label" },
            // An undecided condition never proves the branch ran afterwards,
            // but the query inside it still sees the attachment made there.
            .{ "flag and flag", "Label" },
            .{ "flag or flag", "Label" },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Maybe\"\n\tif " ++ case[0] ++ ":\n" ++
                "\t\tadd_child(child)\n\t\t$Maybe.marker\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const context = try store.nativeContext(root ++ "/caller.gd", offset, catalog.value);
            try std.testing.expect(context.member);
            const expected: ?[]const u8 = case[1];
            if (expected) |name| {
                try std.testing.expectEqualStrings(name, context.owner orelse return error.TestUnexpectedResult);
            } else {
                try std.testing.expect(context.owner == null);
            }
        }
    }
}

test "uncertain dynamic scene nodes fall back to a conservative Node receiver" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        inline for (.{
            "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Maybe\"\n\tadd_child(child)\n\tif flag:\n\t\tchild.queue_free()\n",
            "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Maybe\"\n\tadd_child(child)\n\tchild = null\n",
            "\tvar child = preload(\"res://widget.gd\").new()\n\tvar alias := child\n\talias.name = \"Maybe\"\n\tadd_child(alias)\n\talias = null\n",
            "\tvar child = preload(\"res://widget.gd\").new()\n\tvar alias := child\n\talias.name = \"Maybe\"\n\tadd_child(child)\n\talias.queue_free()\n",
            "\tvar child = preload(\"res://widget.gd\").new()\n\tvar alias := child\n\talias.name = \"Maybe\"\n\tadd_child(child)\n\tadd_child(alias)\n",
            "\tbuild_nodes()\n",
        }) |statements| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run(flag):\n" ++ statements ++ "\tget_node(\"Maybe\").");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const context = try store.nativeContext(root ++ "/caller.gd", source.len, catalog.value);
            try std.testing.expect(context.member);
            try std.testing.expectEqualStrings("Node", context.owner orelse return error.TestUnexpectedResult);
        }
        // A branch that cannot be decided is walked, but the result stays
        // incomplete instead of proving the attachment in it.
        const undecided = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run(flag):\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Maybe\"\n\tif flag:\n\t\tadd_child(child)\n\tget_node(\"Maybe\").");
        try store.put(store.revision + 1, root ++ "/caller.gd", undecided);
        const uncertain = try store.nativeContext(root ++ "/caller.gd", undecided.len, catalog.value);
        try std.testing.expect(uncertain.member);
        try std.testing.expectEqualStrings("Node", uncertain.owner orelse return error.TestUnexpectedResult);
    }
}

test "scalar arithmetic in factory arguments is not capped at a fixed depth" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    var store = Store.init(allocator);
    defer store.deinit();
    try store.setRoot(root);
    try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
    try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
        "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
        "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, "extends Control\nfunc wrapper(node, flag):\n\tif flag:\n\t\tadd_child(node)\nfunc run():\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Made\"\n\twrapper(child, ");
    // 200 operands is well past the old 64-level recursive budget.
    for (0..200) |index| {
        if (index != 0) try source.appendSlice(allocator, " + ");
        try source.append(allocator, '1');
    }
    try source.appendSlice(allocator, ")\n\t$Made.marker\n");
    const units = try std.unicode.utf8ToUtf16LeAlloc(allocator, source.items);
    defer allocator.free(units);
    try store.put(2, root ++ "/caller.gd", units);
    const marker = std.unicode.utf8ToUtf16LeStringLiteral("marker");
    const result = try store.query(2, root ++ "/caller.gd", std.mem.lastIndexOf(u16, units, marker).? + marker.len, true, true);
    try std.testing.expect(result.resolved);
    try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
}

test "elif and else suites follow only provable branches" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        inline for (.{
            // The first branch is provably false, so `elif true` runs.
            .{ "if false:\n\t\tpass\n\telif true:\n\t\tadd_child(child)\n", "Label" },
            // The first branch is provably false, so `else` runs.
            .{ "if false:\n\t\tpass\n\telse:\n\t\tadd_child(child)\n", "Label" },
            // A provably taken branch makes `else` dead.
            .{ "if true:\n\t\tadd_child(child)\n\telse:\n\t\tpass\n", "Label" },
            // A provably taken branch makes `elif` dead, so a later query
            // does not see an attachment made only in that dead suite.
            .{ "if true:\n\t\tpass\n\telif true:\n\t\tadd_child(child)\n", "" },
            // A nested provable branch inside a provable suite.
            .{ "if true:\n\t\tif false:\n\t\t\tpass\n\t\telse:\n\t\t\tadd_child(child)\n", "Label" },
            .{ "if true:\n\t\tif false:\n\t\t\tadd_child(child)\n", "" },
            // An undecidable chain may not run: nothing after it is proven.
            .{ "if flag:\n\t\tadd_child(child)\n", "Node" },
            .{ "if flag:\n\t\tpass\n\telif true:\n\t\tadd_child(child)\n", "Node" },
        }) |case| {
            const source = if (case[1].len == 0) std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run(flag):\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Maybe\"\n\t" ++ case[0] ++
                "\t$Maybe.") else std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run(flag):\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Maybe\"\n\t" ++ case[0] ++
                "\tget_node(\"Maybe\").");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const context = try store.nativeContext(root ++ "/caller.gd", source.len, catalog.value);
            try std.testing.expect(context.member);
            if (case[1].len == 0) {
                try std.testing.expect(context.owner == null);
            } else {
                try std.testing.expectEqualStrings(case[1], context.owner orelse return error.TestUnexpectedResult);
            }
        }
        // A query inside an undecidable branch keeps the baseline behavior:
        // the attachment made inside that branch is followed.
        const inside = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run(flag):\n" ++
            "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Maybe\"\n\tif flag:\n\t\tadd_child(child)\n\t\t$Maybe.");
        try store.put(store.revision + 1, root ++ "/caller.gd", inside);
        const context = try store.nativeContext(root ++ "/caller.gd", inside.len, catalog.value);
        try std.testing.expect(context.member);
        try std.testing.expectEqualStrings("Label", context.owner orelse return error.TestUnexpectedResult);
    }
}

test "Godot 3 dynamic parents accept unique segments only inside path strings" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
            "[node name=\"Unique\" type=\"Control\" parent=\".\"]\nunique_name_in_owner = true\n");
        inline for (.{
            .{ "\tget_node(\"%Unique\").add_child(child)\n\t$Unique/Made.marker\n", true },
            .{ "\t$\"%Unique\".add_child(child)\n\t$Unique/Made.marker\n", true },
            .{ "\t%Unique.add_child(child)\n\t$Unique/Made.marker\n", !godot3 },
        }) |case| {
            const expected = case[1];
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Made\"\n" ++ case[0]);
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(expected, result.resolved);
        }
    }
}

test "match suites follow only provable branches" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        inline for (.{
            // The wildcard is the only pattern, so it always matches.
            .{ "match value:\n\t\t_:\n\t\t\tadd_child(child)\n", "Label" },
            // Both Godot 3 and 4 bind `var name` like `_`.
            .{ "match value:\n\t\tvar other:\n\t\t\tadd_child(child)\n", "Label" },
            // A guarded wildcard is decided only when the guard is literal.
            .{ "match value:\n\t\t_ when false:\n\t\t\tadd_child(child)\n", "Node" },
            .{ "match value:\n\t\t_ when true:\n\t\t\tadd_child(child)\n", "Label" },
            // An undecidable guard may not run, even on a wildcard.
            .{ "match value:\n\t\t_ when flag:\n\t\t\tadd_child(child)\n", "Node" },
            // A non-wildcard pattern may not match.
            .{ "match value:\n\t\t1:\n\t\t\tadd_child(child)\n", "Node" },
            // A wildcard inside a compound pattern is not a catch-all.
            .{ "match value:\n\t\t[_, other]:\n\t\t\tadd_child(child)\n", "Node" },
            // A later wildcard is not trusted while an earlier pattern may match.
            .{ "match value:\n\t\t1:\n\t\t\tpass\n\t\t_:\n\t\t\tadd_child(child)\n", "Node" },
            // An inline branch suite runs under the same branch rules.
            .{ "match value:\n\t\t_: add_child(child)\n", "Label" },
            .{ "match value:\n\t\t_ when true: add_child(child)\n", "Label" },
            .{ "match value:\n\t\t_ when flag: add_child(child)\n", "Node" },
            .{ "match value:\n\t\t1: add_child(child)\n", "Node" },
            // A dead inline branch is skipped, so a later wildcard still runs.
            .{ "match value:\n\t\t_: pass\n\t\t1: add_child(child)\n", "Node" },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run(value, flag):\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Maybe\"\n\t" ++ case[0] ++
                "\tget_node(\"Maybe\").");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const context = try store.nativeContext(root ++ "/caller.gd", source.len, catalog.value);
            try std.testing.expect(context.member);
            try std.testing.expectEqualStrings(case[1], context.owner orelse return error.TestUnexpectedResult);
        }
        // A query inside an undecidable pattern keeps the baseline behavior:
        // the attachment made inside that pattern is followed.
        const inside = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run(value, flag):\n" ++
            "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Maybe\"\n" ++
            "\tmatch value:\n\t\t_ when flag:\n\t\t\tadd_child(child)\n\t\t\t$Maybe.");
        try store.put(store.revision + 1, root ++ "/caller.gd", inside);
        const context = try store.nativeContext(root ++ "/caller.gd", inside.len, catalog.value);
        try std.testing.expect(context.member);
        try std.testing.expectEqualStrings("Label", context.owner orelse return error.TestUnexpectedResult);
    }
}

test "loop suites follow a stable first pass but never trust an unstable one" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        inline for (.{
            // A for loop whose body leaves the graph unchanged cannot change it
            // on a later pass, so the attachment after it is still provable.
            .{ "for item in items:\n\t\tpass\n\tadd_child(child)\n", "Label" },
            // The same holds for a while loop with an undecidable condition.
            .{ "while flag:\n\t\tpass\n\tadd_child(child)\n", "Label" },
            // Attaching inside the loop could run again and collide, so the
            // loop stays uncertain and a later statement is not trusted.
            .{ "for item in items:\n\t\tadd_child(child)\n", "Node" },
            // `range(1)` proves exactly one iteration, so its attachment is
            // neither optional nor repeatable.
            .{ "for item in range(1):\n\t\tadd_child(child)\n", "Label" },
            .{ "for item in range(4, 5):\n\t\tadd_child(child)\n", "Label" },
            .{ "for item in range(5, 4, -1):\n\t\tadd_child(child)\n", "Label" },
            .{ "for item in range(4, 5):\n\t\tif item == 4:\n\t\t\tadd_child(child)\n\t\telse:\n\t\t\tpass\n", "Label" },
            .{ "for item in range(5, 4, -1):\n\t\tif item == 5:\n\t\t\tadd_child(child)\n\t\telse:\n\t\t\tpass\n", "Label" },
            // Single-element literal arrays bind their sole scalar value,
            // while empty and repeating arrays retain exact loop behavior.
            .{ "for item in [4]:\n\t\tif item == 4:\n\t\t\tadd_child(child)\n\t\telse:\n\t\t\tpass\n", "Label" },
            .{ "for item in [\"ready\"]:\n\t\tif item == \"ready\":\n\t\t\tadd_child(child)\n\t\telse:\n\t\t\tpass\n", "Label" },
            // An escaped element is not folded: its runtime spelling could
            // differ from the source text, so the comparison stays undecided.
            .{ "for item in [\"re\\tady\"]:\n\t\tif item == \"re\\tady\":\n\t\t\tadd_child(child)\n\t\telse:\n\t\t\tpass\n", "Node" },
            .{ "for item in [true]:\n\t\tif item:\n\t\t\tadd_child(child)\n\t\telse:\n\t\t\tpass\n", "Label" },
            .{ "for item in []:\n\t\tadd_child(child)\n\tadd_child(child)\n", "Label" },
            // A repeating array whose elements all fold to the same scalar
            // decides the condition identically on every pass, so the else
            // branch is unreachable and the loop settles: a later attachment
            // stays provable. Without the binding the else branch could run
            // on a later pass and the loop would stay uncertain.
            .{ "for item in [4, 4]:\n\t\tif item == 4:\n\t\t\tpass\n\t\telse:\n\t\t\tadd_child(child)\n\tadd_child(child)\n", "Label" },
            // An attachment in the taken branch still repeats on later
            // passes, so the loop stays uncertain.
            .{ "for item in [4, 4]:\n\t\tif item == 4:\n\t\t\tadd_child(child)\n\t\telse:\n\t\t\tpass\n", "Node" },
            // Differing elements leave the condition undecided, so the else
            // branch may run on a later pass and the loop stays unstable.
            .{ "for item in [4, 5]:\n\t\tif item == 4:\n\t\t\tpass\n\t\telse:\n\t\t\tadd_child(child)\n", "Node" },
            // Reassigning the loop variable drops its sole-iteration value, so
            // the comparison below is no longer decidable.
            .{ "for item in range(4, 5):\n\t\titem = 7\n\t\tif item == 4:\n\t\t\tadd_child(child)\n\t\telse:\n\t\t\tpass\n", "Node" },
            // Unreassigned integer bindings carry the same range proof as
            // literals, including when the value is negated.
            .{ "const COUNT = 1\n\tfor item in range(COUNT):\n\t\tadd_child(child)\n", "Label" },
            .{ "var count = 1\n\tfor item in range(count):\n\t\tadd_child(child)\n", "Label" },
            .{ "const COUNT = 2\n\tfor item in range(COUNT):\n\t\tadd_child(child)\n", "Node" },
            // A scalar local that is reassigned is no longer provable.
            .{ "var count = 1\n\tcount = 2\n\tfor item in range(count):\n\t\tadd_child(child)\n", "Node" },
            // A longer range can repeat the attachment and stays uncertain.
            .{ "for item in range(2):\n\t\tadd_child(child)\n", "Node" },
            .{ "for item in range(1, 4):\n\t\tadd_child(child)\n", "Node" },
            .{ "for item in range(4, 1, -1):\n\t\tadd_child(child)\n", "Node" },
            // A provably false while body is dead and cannot run at all, so
            // the loop is settled and a later attachment stays provable.
            .{ "while false:\n\t\tpass\n\tadd_child(child)\n", "Label" },
            // Empty literal ranges skip their bodies entirely.
            .{ "for item in range(0):\n\t\tadd_child(child)\n\tadd_child(child)\n", "Label" },
            .{ "for item in range(-1):\n\t\tadd_child(child)\n\tadd_child(child)\n", "Label" },
            .{ "for item in range(4, 1):\n\t\tadd_child(child)\n\tadd_child(child)\n", "Label" },
            .{ "for item in range(1, 4, -1):\n\t\tadd_child(child)\n\tadd_child(child)\n", "Label" },
            .{ "const COUNT = 0\n\tfor item in range(-COUNT):\n\t\tadd_child(child)\n\tadd_child(child)\n", "Label" },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run(items, flag):\n" ++
                "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Maybe\"\n\t" ++ case[0] ++
                "\tget_node(\"Maybe\").");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const context = try store.nativeContext(root ++ "/caller.gd", source.len, catalog.value);
            try std.testing.expect(context.member);
            if (case[1].len == 0) {
                try std.testing.expect(context.owner == null);
            } else {
                try std.testing.expectEqualStrings(case[1], context.owner orelse return error.TestUnexpectedResult);
            }
        }
        // A query inside the loop body keeps the baseline behavior: the
        // attachment made there exists whenever the query line is reached.
        const inside = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run(items):\n" ++
            "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Maybe\"\n" ++
            "\tfor item in items:\n\t\tadd_child(child)\n\t\t$Maybe.");
        try store.put(store.revision + 1, root ++ "/caller.gd", inside);
        const context = try store.nativeContext(root ++ "/caller.gd", inside.len, catalog.value);
        try std.testing.expect(context.member);
        try std.testing.expectEqualStrings("Label", context.owner orelse return error.TestUnexpectedResult);
    }
}

test "dynamic scene constructors accept arguments without evaluating them" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nfunc _init(value: int):\n\tpass\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        inline for (.{
            .{ "\tvar child = preload(\"res://widget.gd\").new()\n", true },
            .{ "\tvar child = preload(\"res://widget.gd\").new(1)\n", true },
            .{ "\tvar child = preload(\"res://widget.gd\").new(1, 2)\n", true },
            .{ "\tvar child = preload(\"res://widget.gd\").new(flag)\n", true },
            .{ "\tvar child = preload(\"res://widget.gd\").new(1\n", false },
            .{ "\tvar child = preload(\"res://widget.gd\").new(1) + 1\n", false },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run(flag):\n" ++ case[0] ++
                "\tchild.name = \"Runtime\"\n\tadd_child(child)\n\t$Runtime.marker\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case[1], result.resolved);
        }
    }
}

test "scene constructors decode escaped resource paths in both generations" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const caller_uri = root ++ "/caller.gd";
    const member_uri = root ++ "/widget.gd";
    const scene_uri = root ++ "/child_scene.tscn";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, member_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(scene_uri, "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=1]\n" ++
            "[node name=\"Child\" type=\"Label\"]\nscript = ExtResource(1)\n");
        const source_text = try std.fmt.allocPrint(allocator,
            "extends Control\nfunc run():\n\tpreload(\"res://child\\u005fscene.tscn\").{s}().marker\n",
            .{if (godot3) "instance" else "instantiate"},
        );
        defer allocator.free(source_text);
        const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, source_text);
        defer allocator.free(source);
        try store.put(2, caller_uri, source);
        const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(store.revision, caller_uri, offset, true, true);
        try std.testing.expect(result.resolved);
        try std.testing.expectEqualStrings(member_uri, result.locations[0].uri);
    }
}

test "dynamic scene analysis grows past the former fixed node capacity" {
    @setEvalBranchQuota(20000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    var store = Store.init(allocator);
    defer store.deinit();
    try store.setRoot(root);
    try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
    try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
        "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
        "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
    var source = std.ArrayList(u16).empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n"));
    var name_buffer: [32]u8 = undefined;
    // 70 attached nodes: more than the former 64-node and 16-member limits.
    for (0..70) |index| {
        const name = try std.fmt.bufPrint(&name_buffer, "Node{d}", .{index});
        var utf16: [64]u16 = undefined;
        const units = utf16[0..try std.unicode.utf8ToUtf16Le(&utf16, name)];
        var statement: [128]u8 = undefined;
        const head = try std.fmt.bufPrint(&statement, "\tvar child{d} = preload(\"res://widget.gd\").new()\n\tchild{d}.name = \"", .{ index, index });
        var head16: [128]u16 = undefined;
        try source.appendSlice(allocator, head16[0..try std.unicode.utf8ToUtf16Le(&head16, head)]);
        try source.appendSlice(allocator, units);
        const tail = try std.fmt.bufPrint(&statement, "\"\n\tadd_child(child{d})\n", .{index});
        var tail16: [128]u16 = undefined;
        try source.appendSlice(allocator, tail16[0..try std.unicode.utf8ToUtf16Le(&tail16, tail)]);
    }
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("\t$Node69.marker\n"));
    try store.put(store.revision + 1, root ++ "/caller.gd", source.items);
    const marker = std.unicode.utf8ToUtf16LeStringLiteral("$Node69.marker");
    const offset = std.mem.lastIndexOf(u16, source.items, marker).? + marker.len;
    const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
    try std.testing.expect(result.resolved);
    try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
}

test "dynamic scene analysis follows same-script helpers that attach nodes" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Control\n" ++
                "func attach(child):\n\tadd_child(child)\n" ++
                "func recursive(child):\n\trecursive(child)\n" ++
                "func run():\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Helper\"\n\tattach(made)\n\t$Helper.marker\n" ++
                "func run_uncertain():\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Recursive\"\n\trecursive(made)\n\t$Recursive.marker\n",
        );
        try store.put(2, root ++ "/caller.gd", source);
        const helper = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("$Helper.marker")).?;
        const helper_marker = std.mem.indexOfPos(u16, source, helper, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const helper_result = try store.query(store.revision, root ++ "/caller.gd", helper_marker, true, true);
        try std.testing.expect(helper_result.resolved);
        try std.testing.expectEqualStrings(root ++ "/widget.gd", helper_result.locations[0].uri);
        const recursive = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("$Recursive.marker")).?;
        const recursive_marker = std.mem.indexOfPos(u16, source, recursive, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const recursive_result = try store.query(store.revision, root ++ "/caller.gd", recursive_marker, true, true);
        try std.testing.expect(!recursive_result.resolved);
    }
}

test "dynamic scene analysis follows inherited cross-script helpers" {
    @setEvalBranchQuota(20000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.put(2, root ++ "/base.gd", std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Control\n" ++
                "func attach(child):\n\tadd_child(child)\n" ++
                "func overridden(child):\n\tadd_child(child)\n" ++
                "func make_and_attach():\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Made\"\n\tadd_child(made)\n" ++
                "func wrap(node):\n\treturn node\n",
        ));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends \"res://base.gd\"\n" ++
                "func overridden(child):\n\tpass\n" ++
                "func run():\n" ++
                "\tvar made = preload(\"res://widget.gd\").new()\n" ++
                "\tmade.name = \"Inherited\"\n" ++
                "\tattach(made)\n" ++
                "\t$Inherited.marker\n" ++
                "func overridden_run():\n" ++
                "\tvar made = preload(\"res://widget.gd\").new()\n" ++
                "\tmade.name = \"Overridden\"\n" ++
                "\toverridden(made)\n" ++
                "\t$Overridden.marker\n" ++
                "func member_run():\n" ++
                "\tmake_and_attach()\n" ++
                "\t$Made.marker\n" ++
                "func factory_run():\n" ++
                "\tvar made = wrap(preload(\"res://widget.gd\").new())\n" ++
                "\tmade.name = \"Wrapped\"\n" ++
                "\tadd_child(made)\n" ++
                "\t$Wrapped.marker\n",
        );
        try store.put(3, root ++ "/caller.gd", source);
        inline for (.{
            .{ "$Inherited.marker", true },
            .{ "$Overridden.marker", false },
            .{ "$Made.marker", true },
            .{ "$Wrapped.marker", true },
        }) |case| {
            const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral(case[0])).? + std.unicode.utf8ToUtf16LeStringLiteral(case[0]).len;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case[1], result.resolved);
            if (case[1]) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "inline match resumes after inherited helpers and permits repeat calls" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    var store = Store.init(allocator);
    defer store.deinit();
    try store.setRoot(root);
    try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
    try store.put(2, root ++ "/base.gd", std.unicode.utf8ToUtf16LeStringLiteral(
        "extends Control\nfunc attach(child):\n\tadd_child(child)\n\treturn\n\tunknown_call()\n",
    ));
    try store.setScene(root ++ "/main.tscn", "[gd_scene format=3]\n" ++
        "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=\"1\"]\n" ++
        "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(\"1\")\n");
    const source = std.unicode.utf8ToUtf16LeStringLiteral(
        "extends \"res://base.gd\"\nfunc run(value):\n" ++
            "\tvar first = preload(\"res://widget.gd\").new()\n\tfirst.name = \"First\"\n" ++
            "\tmatch value:\n\t\t_: attach(first)\n\t\t1: unknown_call()\n" ++
            "\tvar second = preload(\"res://widget.gd\").new()\n\tsecond.name = \"Second\"\n" ++
            "\tattach(second)\n\t$Second.marker\n",
    );
    try store.put(3, root ++ "/caller.gd", source);
    const marker = std.unicode.utf8ToUtf16LeStringLiteral("marker");
    const offset = std.mem.indexOf(u16, source, marker).? + marker.len;
    const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
    try std.testing.expect(result.resolved);
    try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
}

test "inherited helper recursion across scripts terminates without resolving" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.put(2, root ++ "/base.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc attach(child):\n\tchild.attach(child)\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends \"res://base.gd\"\n" ++
                "func attach(child):\n\tattach(child)\n" ++
                "func run():\n" ++
                "\tvar made = preload(\"res://widget.gd\").new()\n" ++
                "\tmade.name = \"Looped\"\n" ++
                "\tattach(made)\n" ++
                "\t$Looped.marker\n",
        );
        try store.put(3, root ++ "/caller.gd", source);
        const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
        try std.testing.expect(!result.resolved);
    }
}

test "cross-file factories returning constructed nodes follow inherited scripts" {
    @setEvalBranchQuota(20000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.put(2, root ++ "/factory.gd", std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Control\n" ++
                "func make():\n\treturn preload(\"res://widget.gd\").new()\n" ++
                "func rebind(made):\n\tmade = null\n\treturn made\n",
        ));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends \"res://factory.gd\"\n" ++
                "func run():\n" ++
                "\tvar made = make()\n" ++
                "\tmade.name = \"Cross\"\n" ++
                "\tadd_child(made)\n" ++
                "\t$Cross.marker\n" ++
                "func uncertain():\n" ++
                "\tvar made = rebind(preload(\"res://widget.gd\").new())\n" ++
                "\tmade.name = \"Rebound\"\n" ++
                "\tadd_child(made)\n" ++
                "\t$Rebound.marker\n",
        );
        try store.put(3, root ++ "/caller.gd", source);
        inline for (.{ .{ "$Cross.marker", true }, .{ "$Rebound.marker", false } }) |case| {
            const marker = std.unicode.utf8ToUtf16LeStringLiteral(case[0]);
            const offset = std.mem.indexOf(u16, source, marker).? + marker.len;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case[1], result.resolved);
            if (case[1]) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "inherited factories ignore unreachable statements without accepting reachable side effects" {
    @setEvalBranchQuota(20000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.put(2, root ++ "/factory.gd", std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Control\n" ++
                "func make():\n\tvar child = preload(\"res://widget.gd\").new()\n\treturn child\n\tunknown_call()\n\treturn null\n" ++
                "func uncertain():\n\tunknown_call()\n\treturn preload(\"res://widget.gd\").new()\n" ++
                "func conditional(flag):\n\tif flag:\n\t\treturn preload(\"res://widget.gd\").new()\n\treturn null\n",
        ));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends \"res://factory.gd\"\n" ++
                "func run():\n\tvar child = make()\n\tchild.name = \"Proven\"\n\tadd_child(child)\n\t$Proven.marker\n" ++
                "func side_effect():\n\tvar child = uncertain()\n\tchild.name = \"Uncertain\"\n\tadd_child(child)\n\t$Uncertain.marker\n" ++
                "func branch():\n\tvar child = conditional(null)\n\tchild.name = \"Conditional\"\n\tadd_child(child)\n\t$Conditional.marker\n",
        );
        try store.put(3, root ++ "/caller.gd", source);
        inline for (.{ .{ "$Proven.marker", true }, .{ "$Uncertain.marker", false }, .{ "$Conditional.marker", false } }) |case| {
            const marker = std.unicode.utf8ToUtf16LeStringLiteral(case[0]);
            const offset = std.mem.indexOf(u16, source, marker).? + marker.len;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case[1], result.resolved);
            if (case[1]) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "helper parameters accept literal parent paths while runtime parents stay unproven" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n");
        inline for (.{
            .{ "\tattach_to($Panel, made)\n\t$Panel/Helper.marker\n", "func attach_to(parent, child):\n\tparent.add_child(child)\n", true },
            .{ "\tattach_to(get_node(\"Panel\"), made)\n\t$Panel/Helper.marker\n", "func attach_to(parent, child):\n\tparent.add_child(child)\n", true },
            .{ "\tforward($Panel, made)\n\t$Panel/Helper.marker\n", "func forward(parent, child):\n\tattach_to(parent, child)\nfunc attach_to(target, child):\n\ttarget.add_child(child)\n", true },
            .{ "\tforward($Panel, made)\n\t$Panel/Helper.marker\n", "func forward(parent, child):\n\tattach_to(parent, child)\nfunc attach_to(target, child):\n\ttarget.call_deferred(\"add_child\", child)\n", true },
            .{ "\tforward(\"Panel\", made)\n\t$Panel/Helper.marker\n", "func forward(parent, child):\n\tattach_to(parent, child)\nfunc attach_to(target, child):\n\ttarget.add_child(child)\n", false },
            .{ "\tforward($Panel, made)\n\t$Panel/Helper.marker\n", "func forward(parent, child):\n\tparent = compute()\n\tattach_to(parent, child)\nfunc attach_to(target, child):\n\ttarget.add_child(child)\n", false },
            .{ "\tattach_to($Panel, made)\n\t$Panel/Helper.marker\n", "func attach_to(parent, child):\n\tparent = $Missing\n\tparent.add_child(child)\n", false },
            .{ "\tvar runtime_parent = compute()\n\tattach_to(runtime_parent, made)\n\t$Helper.marker\n", "func attach_to(parent, child):\n\tparent.add_child(child)\n", false },
            .{ "\tattach_to($Panel, made)\n\t$Helper.marker\n", "func attach_to(parent, child):\n\tadd_child(child)\n", true },
            .{ "\tattach_to($Panel, made)\n\t$Panel/Helper.marker\n", "func attach_to(parent, child):\n\tparent.add_child(child)\n\tparent.add_child(child)\n", false },
            .{ "\tattach_to($Panel, made)\n\t$Panel/Helper.marker\n", "func attach_to(parent, child):\n\tvar parent = $Missing\n\tadd_child(child)\n", false },
            .{ "\tvar local_parent = $Panel\n\tattach_to(local_parent, made)\n\t$Panel/Helper.marker\n", "func attach_to(parent, child):\n\tparent.add_child(child)\n", true },
            // Omitted trailing parameters follow the factory rules: a
            // provable default is bound, a null or unprovable default binds
            // nothing, and a parameter without a default stays unproven.
            .{ "\tattach_default(made)\n\t$Helper.marker\n", "func attach_default(child, parent: Node = null):\n\tadd_child(child)\n", true },
            .{ "\tattach_default(made)\n\t$Helper.marker\n", "func attach_default(child, parent: Node = missing):\n\tadd_child(child)\n", true },
            .{ "\tattach_default(made)\n\t$Helper.marker\n", "func attach_default(child, parent):\n\tadd_child(child)\n", false },
            .{ "\tattach_default()\n\t$Helper.marker\n", "func attach_default(child = preload(\"res://widget.gd\").new()):\n\tchild.name = \"Helper\"\n\tadd_child(child)\n", true },
            .{ "\tattach_default()\n\t$Helper.marker\n", "func attach_default(child = null):\n\tadd_child(child)\n", false },
            .{ "\tattach_default(made)\n\t$Helper.marker\n", "func attach_default(child, enabled = true):\n\tif enabled:\n\t\tadd_child(child)\n", true },
            .{ "\tattach_default(made)\n\t$Helper.marker\n", "func attach_default(child, enabled = false):\n\tif enabled:\n\t\tadd_child(child)\n", false },
            .{ "\tattach_default(made, false)\n\t$Helper.marker\n", "func attach_default(child, enabled = true):\n\tif enabled:\n\t\tadd_child(child)\n", false },
            .{ "\tattach_default(made, true)\n\t$Helper.marker\n", "func attach_default(child, enabled = false):\n\tif enabled:\n\t\tadd_child(child)\n", true },
            .{ "\tattach_default(made)\n\t$Helper.marker\n", "func attach_default(child, enabled = 1):\n\tif enabled:\n\t\tadd_child(child)\n", true },
            .{ "\tattach_default(made)\n\t$Helper.marker\n", "func attach_default(child, enabled = 0.0):\n\tif enabled:\n\t\tadd_child(child)\n", false },
            .{ "\tattach_default(made)\n\t$Helper.marker\n", "func attach_default(child, enabled = -1.5):\n\tif enabled:\n\t\tadd_child(child)\n", true },
            .{ "\tattach_default(made)\n\t$Helper.marker\n", "func attach_default(child, enabled = 1 + 1):\n\tif enabled == 2:\n\t\tadd_child(child)\n", true },
            .{ "\tattach_default(made)\n\t$Helper.marker\n", "func attach_default(child, enabled = 1 + 1):\n\tif enabled == 3:\n\t\tadd_child(child)\n", false },
            .{ "\tattach_named(made)\n\t$Defaulted.marker\n", "func attach_named(child, node_name = \"Defaulted\"):\n\tchild.name = node_name\n\tadd_child(child)\n", true },
            .{ "\tattach_default(made)\n\t$Helper.marker\n", "func attach_default(child, enabled = missing):\n\tif enabled:\n\t\tadd_child(child)\n", false },
            .{ "\tattach_default(made)\n\t$Helper.marker\n", "func attach_default(child, enabled = false):\n\tif enabled:\n\t\tunknown_call()\n\telse:\n\t\tadd_child(child)\n", true },
            .{ "\tattach_default(made)\n\t$Helper.marker\n", "func attach_default(child, enabled = true):\n\tenabled = false\n\tif enabled:\n\t\tadd_child(child)\n", false },
            // An inline constructor argument binds a fresh node, so the helper
            // still attaches it; an unprovable expression stays unproven.
            .{ "\tattach(preload(\"res://widget.gd\").new())\n\t$Helper.marker\n", "func attach(child):\n\tchild.name = \"Helper\"\n\tadd_child(child)\n", true },
            .{ "\tattach(preload(\"res://widget.gd\").new())\n\t$Helper.marker\n", "func attach(child):\n\tadd_child(child)\n", false },
            .{ "\tattach(compute())\n\t$Helper.marker\n", "func attach(child):\n\tchild.name = \"Helper\"\n\tadd_child(child)\n", false },
            // An inline construction is also accepted directly by `add_child`
            // but it has no name of its own, so the attachment stays unproven.
            .{ "\tadd_child(preload(\"res://widget.gd\").new())\n\t$Helper.marker\n", "", false },
            .{ "\tadd_child.call_deferred(preload(\"res://widget.gd\").new())\n\t$Helper.marker\n", "", false },
            // A fully parenthesized construction folds like its content, so
            // redundant parentheses around a constructor argument keep the
            // node provable; a partial wrap such as `(a) + (b)` does not.
            .{ "\tattach((preload(\"res://widget.gd\").new()))\n\t$Helper.marker\n", "func attach(child):\n\tchild.name = \"Helper\"\n\tadd_child(child)\n", true },
            .{ "\tattach(((preload(\"res://widget.gd\").new())))\n\t$Helper.marker\n", "func attach(child):\n\tchild.name = \"Helper\"\n\tadd_child(child)\n", true },
            .{ "\tvar child = (preload(\"res://widget.gd\").new())\n\tchild.name = \"Helper\"\n\tadd_child(child)\n\t$Helper.marker\n", "", true },
            .{ "\tattach((preload(\"res://widget.gd\").new()) + (null))\n\t$Helper.marker\n", "func attach(child):\n\tchild.name = \"Helper\"\n\tadd_child(child)\n", false },
        }) |case| {
            const expected = case[2];
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n" ++
                "\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Helper\"\n" ++ case[0] ++ case[1]);
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(expected, result.resolved);
            if (expected) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "dynamic scene analysis follows explicit deferred add_child calls" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n");
        @setEvalBranchQuota(100_000);
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Control\n" ++
                "func defer_attach(child):\n\tcall_deferred(\"add_child\", child)\n" ++
                "func defer_method(child):\n\tadd_child.call_deferred(child)\n" ++
                "func direct_method_flags(child, readable):\n\tadd_child(child, readable)\n" ++
                "func defer_method_flags(child, readable):\n\tadd_child.call_deferred(child, readable)\n" ++
                "func defer_internal(child, mode):\n\tcall_deferred(\"add_child\", child, false, mode)\n" ++
                "func defer_internal_default(child, mode = 1):\n\tcall_deferred(\"add_child\", child, false, mode)\n" ++
                "func defer_method_bad(child, flag):\n\tadd_child.call_deferred(child, flag)\n" ++
                "func run():\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Deferred\"\n\tdefer_attach(made)\n\t$Deferred.marker\n" ++
                "func run_method():\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"DeferredMethod\"\n\tdefer_method(made)\n\t$DeferredMethod.marker\n" ++
                "func run_method_flags():\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Panel\"\n\tdefer_method_flags(made, true)\n\t$Panel2.marker\n" ++
                "func run_direct_method_flags():\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Panel\"\n\tdirect_method_flags(made, true)\n\t$Panel2.marker\n" ++
                "func run_method_false_flags():\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Panel\"\n\tdefer_method_flags(made, false)\n\t$Panel.marker\n" ++
                "func run_method_bad():\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"DeferredBad\"\n\tdefer_method_bad(made, flag)\n\t$DeferredBad.marker\n" ++
                "func defer_method_parent(child):\n\t$Panel.add_child.call_deferred(child)\n" ++
                "func run_method_parent():\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"DeferredParent\"\n\tdefer_method_parent(made)\n\t$Panel/DeferredParent.marker\n" ++
                "func run_internal():\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"DeferredInternal\"\n\tdefer_internal(made, 2)\n\t$DeferredInternal.marker\n" ++
                "func run_internal_default():\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"DeferredInternalDefault\"\n\tdefer_internal_default(made)\n\t$DeferredInternalDefault.marker\n" ++
                "func uncertain(flag):\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Unknown\"\n\tcall_deferred(flag, made)\n\t$Unknown.marker\n",
        );
        try store.put(2, root ++ "/caller.gd", source);
        const deferred = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("$Deferred.marker")).?;
        const marker = std.mem.indexOfPos(u16, source, deferred, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(store.revision, root ++ "/caller.gd", marker, true, true);
        try std.testing.expect(result.resolved);
        try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        inline for (.{ "$DeferredMethod.marker", "$Panel2.marker", "$Panel/DeferredParent.marker" }) |expression| {
            const units = std.unicode.utf8ToUtf16LeStringLiteral(expression);
            const offset = std.mem.indexOf(u16, source, units).? + units.len;
            const attached = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expect(attached.resolved);
            try std.testing.expectEqualStrings(root ++ "/widget.gd", attached.locations[0].uri);
        }
        inline for (.{ "$DeferredInternal.marker", "$DeferredInternalDefault.marker" }) |expression| {
            const units = std.unicode.utf8ToUtf16LeStringLiteral(expression);
            const offset = std.mem.indexOf(u16, source, units).? + units.len;
            const attached = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(!godot3, attached.resolved);
            if (!godot3) try std.testing.expectEqualStrings(root ++ "/widget.gd", attached.locations[0].uri);
        }
        const direct = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("$Panel2.marker")).? +
            std.unicode.utf8ToUtf16LeStringLiteral("$Panel2.marker").len;
        const direct_result = try store.query(store.revision, root ++ "/caller.gd", direct, true, true);
        try std.testing.expect(direct_result.resolved);
        try std.testing.expectEqualStrings(root ++ "/widget.gd", direct_result.locations[0].uri);
        const ambiguous = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("$Panel.marker")).? +
            std.unicode.utf8ToUtf16LeStringLiteral("$Panel.").len;
        const unresolved = try store.query(store.revision, root ++ "/caller.gd", ambiguous, true, true);
        try std.testing.expect(!unresolved.resolved);
        const bad = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("$DeferredBad.marker")).? +
            std.unicode.utf8ToUtf16LeStringLiteral("$DeferredBad.").len;
        const bad_result = try store.query(store.revision, root ++ "/caller.gd", bad, true, true);
        try std.testing.expect(!bad_result.resolved);
        const unknown = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const uncertain = try store.query(store.revision, root ++ "/caller.gd", unknown, true, true);
        try std.testing.expect(!uncertain.resolved);
    }
}

test "last get_children subscript infers the sole proven dynamic child" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ false, true }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Node\"]\nscript = ExtResource(1)\n");
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Node\nfunc run():\n" ++
                "\tvar made = preload(\"res://widget.gd\").new()\n" ++
                "\tmade.name = \"Made\"\n" ++
                "\tadd_child(made)\n" ++
                "\tvar last_child = get_children()[-1]\n" ++
                "\tlast_child.marker\n" ++
                "func internal_child():\n" ++
                "\tvar hidden = preload(\"res://widget.gd\").new()\n" ++
                "\thidden.name = \"Hidden\"\n" ++
                "\tadd_child(hidden, false, Node.INTERNAL_MODE_FRONT)\n" ++
                "\tvar last_child = get_children()[-1]\n" ++
                "\tlast_child.marker\n",
        );
        try store.put(2, root ++ "/caller.gd", source);
        const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
        // Godot 3 returns an untyped Array from get_children(), so the
        // subscript keeps the catalog's general element type.
        if (godot3) {
            try std.testing.expect(!result.resolved);
        } else {
            try std.testing.expect(result.resolved);
            try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
        const hidden_marker = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const hidden = try store.query(store.revision, root ++ "/caller.gd", hidden_marker, true, true);
        try std.testing.expect(!hidden.resolved);
    }
}

test "get_children subscripts need an endpoint index and a single ordinary proven child" {
    @setEvalBranchQuota(20000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const widget = std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nvar marker: int\n");
    inline for (.{
        // Two attached siblings: `[-1]` is ambiguous without an order.
        .{ "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar b = preload(\"WIDGET\").new()\n\tb.name = \"B\"\n\tadd_child(b)\n\tvar last_child = get_children()[-1]\n\tlast_child.marker\n", false },
        // A static scene child plus one attached sibling.
        .{ "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar last_child = get_children()[-1]\n\tlast_child.marker\n", false },
        // `[1]` is neither endpoint of a one-element list.
        .{ "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar other_child = get_children()[1]\n\tother_child.marker\n", false },
        // A shadowing member makes `get_children()` a different function.
        .{ "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar last_child = get_children()[-1]\n\tlast_child.marker\n", false },
        // The sole attached child is provable.
        .{ "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar last_child = get_children()[-1]\n\tlast_child.marker\n", true },
        // With one child the first and last element are the same node.
        .{ "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar first_child = get_children()[0]\n\tfirst_child.marker\n", true },
    }, 0..) |case, case_index| {
        var store = Store.init(allocator);
        defer store.deinit();
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", widget);
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Node\"]\nscript = ExtResource(1)\n" ++
            if (case_index == 1) "[node name=\"Static\" type=\"Node\" parent=\".\"]\n" else "");
        const shadow = if (case_index == 3) "func get_children():\n\treturn []\n" else "";
        const text = try std.fmt.allocPrint(allocator, "extends Node\n{s}func run():\n{s}", .{ shadow, case[0] });
        defer allocator.free(text);
        const replaced = try std.mem.replaceOwned(u8, allocator, text, "WIDGET", "res://widget.gd");
        defer allocator.free(replaced);
        const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, replaced);
        defer allocator.free(source);
        try store.put(store.revision + 1, root ++ "/caller.gd", source);
        const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
        try std.testing.expectEqual(case[1], result.resolved);
        if (case[1]) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
    }
}

test "dynamic scene nodes renamed after attachment keep their parent and reject collisions" {
    @setEvalBranchQuota(20000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
            "[node name=\"Taken\" type=\"Control\" parent=\".\"]\n");
        inline for ([_]struct { statements: []const u8, expression: []const u8, expected: bool, godot4_only: bool = false }{
            // A rename after attachment only changes the last path segment.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"First\"\n\tadd_child(child)\n\tchild.name = \"Second\"\n", .expression = "$Second.marker", .expected = true },
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"First\"\n\t$Panel.add_child(child)\n\tchild.set_name(\"Second\")\n", .expression = "$Panel/Second.marker", .expected = true },
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"First\"\n\t$Panel.add_child(child)\n\tchild.call_deferred(\"set_name\", \"Second\")\n", .expression = "$Panel/Second.marker", .expected = true },
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"First\"\n\t$Panel.add_child(child)\n\tchild.set_deferred(\"name\", \"Second\")\n", .expression = "$Panel/Second.marker", .expected = true },
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"First\"\n\t$Panel.add_child(child)\n\tchild.call_deferred(&\"set_name\", &\"Intermediate\")\n\tchild.set_deferred(&\"name\", &\"Second\")\n", .expression = "$Panel/Second.marker", .expected = true, .godot4_only = true },
            // Godot 4's StringName literal names the node like a plain string.
            // Godot 3 has no StringName literal: `&` is the bitwise operator,
            // so this case only applies to Godot 4.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = &\"First\"\n\t$Panel.add_child(child)\n\tchild.set_name(&\"Second\")\n", .expression = "$Panel/Second.marker", .expected = true, .godot4_only = true },
            // The old path no longer exists after the rename.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"First\"\n\tadd_child(child)\n\tchild.name = \"Second\"\n", .expression = "$First.marker", .expected = false },
            // Renaming onto an existing node is a collision.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"First\"\n\tadd_child(child)\n\tchild.name = \"Taken\"\n", .expression = "$Taken.marker", .expected = false },
            // A descendant of the old path would go stale.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"First\"\n\tadd_child(child)\n\tvar nested = preload(\"res://widget.gd\").new()\n\tnested.name = \"Nested\"\n\t$First.add_child(nested)\n\tchild.name = \"Second\"\n", .expression = "$First/Nested.marker", .expected = false },
            // A name built from provable strings folds like a path argument.
            .{ .statements = "\tconst BASE = \"Gener\"\n\tvar suffix = \"ated\"\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = BASE + suffix\n\tadd_child(child)\n", .expression = "$Generated.marker", .expected = true },
            .{ .statements = "\tconst INDEX = 42\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Node%d\" % INDEX\n\tadd_child(child)\n", .expression = "$Node42.marker", .expected = true },
            // `set_name` takes the same expression after its parentheses. The
            // node needs a name before it is attached, so it is named first.
            .{ .statements = "\tconst NAME = \"Called\"\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"First\"\n\tadd_child(child)\n\tchild.set_name(NAME)\n", .expression = "$Called.marker", .expected = true },
            // A reassigned local is not a provable name.
            .{ .statements = "\tvar suffix = \"ated\"\n\tsuffix = other\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Gener\" + suffix\n\tadd_child(child)\n", .expression = "$Generated.marker", .expected = false },
            .{ .statements = "\tvar suffix = \"nel\"\n\tsuffix %= other\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Pa\" + suffix\n\tadd_child(child)\n", .expression = "$Panel.marker", .expected = false },
            // A path separator in a folded name is not a valid node name.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Parent\" + \"/Child\"\n\tadd_child(child)\n", .expression = "$Parent/Child.marker", .expected = false },
        }) |case| {
            if (comptime (godot3 and case.godot4_only)) continue;
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n" ++ case.statements ++ "\t" ++ case.expression ++ "\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case.expected, result.resolved);
            if (case.expected) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "scene child lookups narrow only for proven endpoint indexes" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const cases = [_]struct { expression: []const u8, godot3: bool, godot4: bool }{
        .{ .expression = "get_child((0x2 - 2))", .godot3 = true, .godot4 = true },
        .{ .expression = "self.get_child(~0, false)", .godot3 = false, .godot4 = true },
        .{ .expression = "get_child(1 - 2)", .godot3 = false, .godot4 = true },
        .{ .expression = "self.get_children()[2 >> 2]", .godot3 = false, .godot4 = true },
        .{ .expression = "get_children()[~0]", .godot3 = false, .godot4 = true },
        .{ .expression = "get_child(1 + runtime_index)", .godot3 = false, .godot4 = false },
        .{ .expression = "get_child(0, true)", .godot3 = false, .godot4 = false },
        .{ .expression = "get_child(1 + 0)", .godot3 = false, .godot4 = false },
        .{ .expression = "get_child(0 / 0)", .godot3 = false, .godot4 = false },
        .{ .expression = "get_children()[9223372036854775807 + 1]", .godot3 = false, .godot4 = false },
    };
    for ([_]bool{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Node\"]\nscript = ExtResource(1)\n");
        for (cases) |case| {
            const script = try std.fmt.allocPrint(allocator, "extends Node\nfunc run(runtime_index):\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"A\"\n\tadd_child(child)\n\tvar selected = {s}\n\tselected.marker\n", .{case.expression});
            defer allocator.free(script);
            const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, script);
            defer allocator.free(source);
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            const expected = if (godot3) case.godot3 else case.godot4;
            try std.testing.expectEqual(expected, result.resolved);
            if (expected) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "get_child infers the sole proven child for literal endpoint indexes" {
    @setEvalBranchQuota(20000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const widget = std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nvar marker: int\n");
    const Case = struct { source: []const u8, godot3: bool, expected: bool };
    inline for (.{
        // Godot 3 has no include_internal parameter.
        Case{ .source = "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar first = get_child(0)\n\tfirst.marker\n", .godot3 = false, .expected = true },
        Case{ .source = "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar first = get_child(0)\n\tfirst.marker\n", .godot3 = true, .expected = true },
        // Negative indexes start from the end in Godot 4; Godot 3's
        // ERR_FAIL_INDEX_V rejects them.
        Case{ .source = "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar last = get_child(-1)\n\tlast.marker\n", .godot3 = false, .expected = true },
        Case{ .source = "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar last = get_child(-1)\n\tlast.marker\n", .godot3 = true, .expected = false },
        // The default include_internal=false keeps internal children out.
        Case{ .source = "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar first = get_child(0, false)\n\tfirst.marker\n", .godot3 = false, .expected = true },
        // include_internal=true would expose internal children.
        Case{ .source = "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar first = get_child(0, true)\n\tfirst.marker\n", .godot3 = false, .expected = false },
        // A runtime index is not statically known.
        Case{ .source = "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar index = 0\n\tvar first = get_child(index)\n\tfirst.marker\n", .godot3 = false, .expected = false },
        // Two children: both endpoints are ambiguous.
        Case{ .source = "\tvar a = preload(\"WIDGET\").new()\n\ta.name = \"A\"\n\tadd_child(a)\n\tvar b = preload(\"WIDGET\").new()\n\tb.name = \"B\"\n\tadd_child(b)\n\tvar first = get_child(0)\n\tfirst.marker\n", .godot3 = false, .expected = false },
    }) |case| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(case.godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", widget);
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Node\"]\nscript = ExtResource(1)\n");
        const text = try std.fmt.allocPrint(allocator, "extends Node\nfunc run():\n{s}", .{case.source});
        defer allocator.free(text);
        const replaced = try std.mem.replaceOwned(u8, allocator, text, "WIDGET", "res://widget.gd");
        defer allocator.free(replaced);
        const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, replaced);
        defer allocator.free(source);
        try store.put(store.revision + 1, root ++ "/caller.gd", source);
        const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
        try std.testing.expectEqual(case.expected, result.resolved);
        if (case.expected) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
    }
}

test "dynamic scene reparent moves an attached child under a provable parent" {
    @setEvalBranchQuota(40000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n" ++
            "[node name=\"Other\" type=\"Control\" parent=\".\"]\n" ++
            "[node name=\"Taken\" type=\"Control\" parent=\"Panel\"]\n");
        inline for ([_]struct { statements: []const u8, expression: []const u8, godot3: bool, godot4: bool }{
            // Godot 4 moves the attached node and keeps its name.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tchild.reparent($Panel)\n", .expression = "$Panel/Moved.marker", .godot3 = false, .godot4 = true },
            // The optional keep_global_transform flag does not change the path.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tchild.reparent($Panel, false)\n", .expression = "$Panel/Moved.marker", .godot3 = false, .godot4 = true },
            // A statically known local flag has the same path behavior as a
            // boolean literal.
            .{ .statements = "\tconst keep_global = false\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tchild.reparent($Panel, keep_global)\n", .expression = "$Panel/Moved.marker", .godot3 = false, .godot4 = true },
            // An unresolved flag keeps the reparent conservative.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tchild.reparent($Panel, keep_global)\n", .expression = "$Panel/Moved.marker", .godot3 = false, .godot4 = false },
            // The callable method form preserves the same Godot 4 graph update.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tchild.reparent.call_deferred($Panel)\n", .expression = "$Panel/Moved.marker", .godot3 = false, .godot4 = true },
            // The string-dispatched deferred form has the same final graph.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tchild.call_deferred(\"reparent\", $Panel)\n", .expression = "$Panel/Moved.marker", .godot3 = false, .godot4 = true },
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tchild.call_deferred(\"reparent\", $Panel, false)\n", .expression = "$Panel/Moved.marker", .godot3 = false, .godot4 = true },
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tchild.call_deferred(&\"reparent\", $Panel, false)\n", .expression = "$Panel/Moved.marker", .godot3 = false, .godot4 = true },
            // An unresolved flag or method name keeps it conservative.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tchild.call_deferred(\"reparent\", $Panel, keep_global)\n", .expression = "$Panel/Moved.marker", .godot3 = false, .godot4 = false },
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tchild.call_deferred(method, $Panel)\n", .expression = "$Panel/Moved.marker", .godot3 = false, .godot4 = false },
            // A parent attached by this walk works as well.
            .{ .statements = "\tvar panel = preload(\"res://widget.gd\").new()\n\tpanel.name = \"Runtime\"\n\tadd_child(panel)\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tchild.reparent(panel)\n", .expression = "$Runtime/Moved.marker", .godot3 = false, .godot4 = true },
            // The old path no longer exists after the move. Godot 3 has no
            // `reparent`, so the unmodeled call keeps the whole analysis
            // conservative and nothing is proven there.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tchild.reparent($Panel)\n", .expression = "$Moved.marker", .godot3 = false, .godot4 = false },
            // Previously attached descendants move with the subtree: their
            // paths are rebased instead of going stale.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tvar nested = preload(\"res://widget.gd\").new()\n\tnested.name = \"Nested\"\n\tchild.add_child(nested)\n\tchild.reparent($Panel)\n", .expression = "$Panel/Moved/Nested.marker", .godot3 = false, .godot4 = true },
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tvar nested = preload(\"res://widget.gd\").new()\n\tnested.name = \"Nested\"\n\tchild.add_child(nested)\n\tchild.reparent($Panel)\n", .expression = "$Moved/Nested.marker", .godot3 = false, .godot4 = false },
            // A node may not be reparented under itself or its own subtree.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tchild.reparent(child)\n", .expression = "$Moved.marker", .godot3 = false, .godot4 = false },
            // Moving onto an existing sibling is a collision.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Taken\"\n\tadd_child(child)\n\tchild.reparent($Panel)\n", .expression = "$Panel/Taken.marker", .godot3 = false, .godot4 = false },
            // An unattached node has no path to move.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tchild.reparent($Panel)\n", .expression = "$Panel/Moved.marker", .godot3 = false, .godot4 = false },
            // A relative parent path is normalized before the move, so `..`
            // climbs back out of the node's own subtree.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tadd_child(child)\n\tvar nested = preload(\"res://widget.gd\").new()\n\tnested.name = \"Nested\"\n\tchild.add_child(nested)\n\tnested.reparent($\"./../Other\")\n", .expression = "$Other/Nested.marker", .godot3 = false, .godot4 = true },
            // Reparenting onto the current parent is a no-op.
            .{ .statements = "\tvar panel = preload(\"res://widget.gd\").new()\n\tpanel.name = \"Runtime\"\n\tadd_child(panel)\n\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Moved\"\n\tpanel.add_child(child)\n\tchild.reparent(panel)\n", .expression = "$Runtime/Moved.marker", .godot3 = false, .godot4 = true },
        }) |case| {
            const expected = if (godot3) case.godot3 else case.godot4;
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n" ++ case.statements ++ "\t" ++ case.expression ++ "\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(expected, result.resolved);
            if (expected) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "helper arguments fold caller constants instead of same named helper constants" {
    @setEvalBranchQuota(20000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.put(2, root ++ "/helpers.gd", std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Control\n" ++
                "const NAME = \"Shadowed\"\n" ++
                "func attach(child, label):\n" ++
                "\tchild.name = label\n" ++
                "\tadd_child(child)\n" ++
                "func attach_path(child, parent):\n" ++
                "\tparent.add_child(child)\n",
        ));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n");
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends \"res://helpers.gd\"\n" ++
                "const NAME = \"Caller\"\n" ++
                "func run():\n" ++
                "\tvar made = preload(\"res://widget.gd\").new()\n" ++
                "\tattach(made, NAME + \"Node\")\n" ++
                "\t$CallerNode.marker\n" ++
                "\t$ShadowedNode.marker\n" ++
                "func run_path():\n" ++
                "\tvar made = preload(\"res://widget.gd\").new()\n" ++
                "\tmade.name = \"Nested\"\n" ++
                "\tattach_path(made, $Panel)\n" ++
                "\t$Panel/Nested.marker\n",
        );
        try store.put(3, root ++ "/caller.gd", source);
        inline for (.{
            .{ "$CallerNode.marker", true },
            .{ "$ShadowedNode.marker", false },
            .{ "$Panel/Nested.marker", true },
        }) |case| {
            const units = std.unicode.utf8ToUtf16LeStringLiteral(case[0]);
            const offset = std.mem.indexOf(u16, source, units).? + units.len;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case[1], result.resolved);
            if (case[1]) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "dynamic scene helpers stop at a provable return but keep unproven ones uncertain" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        inline for (.{ true, false }) |returns| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\n" ++
                "func attach(child):\n\tadd_child(child)\n" ++
                (if (returns) "\treturn child\n" else "\tflag = true\n") ++
                "\tchild.queue_free()\n" ++
                "func run():\n\tvar made = preload(\"res://widget.gd\").new()\n\tmade.name = \"Helper\"\n\tattach(made)\n\t$Helper.marker\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const marker = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", marker, true, true);
            try std.testing.expectEqual(returns, result.resolved);
            if (returns) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "dynamic scene remove_child detaches a proven subtree and allows reattachment" {
    @setEvalBranchQuota(40000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n");
        inline for ([_]struct { statements: []const u8, expression: []const u8, expected: bool }{
            // After `remove_child` the node no longer lives at its old path.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n\tadd_child(child)\n\tremove_child(child)\n", .expression = "$Runtime.marker", .expected = false },
            // The receiver of a method form is the current parent.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n\tadd_child(child)\n\tself.remove_child(child)\n", .expression = "$Runtime.marker", .expected = false },
            // Detaching from a different parent is an engine error and leaves
            // the graph as it was.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n\tadd_child(child)\n\t$Panel.remove_child(child)\n", .expression = "$Runtime.marker", .expected = true },
            // The binding survives a detach and can be attached again.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n\tadd_child(child)\n\tremove_child(child)\n\t$Panel.add_child(child)\n", .expression = "$Panel/Runtime.marker", .expected = true },
            // Attached descendants leave the tree with their parent.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Outer\"\n\tadd_child(child)\n\tvar nested = preload(\"res://widget.gd\").new()\n\tnested.name = \"Inner\"\n\tchild.add_child(nested)\n\tremove_child(child)\n", .expression = "$Outer/Inner.marker", .expected = false },
            // Reattaching that parent restores the proven paths of its named descendants.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Outer\"\n\tadd_child(child)\n\tvar nested = preload(\"res://widget.gd\").new()\n\tnested.name = \"Inner\"\n\tchild.add_child(nested)\n\tremove_child(child)\n\t$Panel.add_child(child)\n", .expression = "$Panel/Outer/Inner.marker", .expected = true },
            // The deferred form behaves the same.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n\tadd_child(child)\n\tcall_deferred(\"remove_child\", child)\n", .expression = "$Runtime.marker", .expected = false },
            // The method-call form defers the same removal.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n\tadd_child(child)\n\tremove_child.call_deferred(child)\n", .expression = "$Runtime.marker", .expected = false },
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n\t$Panel.add_child(child)\n\t$Panel.remove_child.call_deferred(child)\n", .expression = "$Panel/Runtime.marker", .expected = false },
            // A method-call receiver that is not the current parent leaves the graph unchanged.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n\tadd_child(child)\n\t$Panel.remove_child.call_deferred(child)\n", .expression = "$Runtime.marker", .expected = true },
            // A deferred removal from a different parent is an engine error.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n\tadd_child(child)\n\t$Panel.call_deferred(\"remove_child\", child)\n", .expression = "$Runtime.marker", .expected = true },
            // The binding remains available for a later deferred attachment.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n\tadd_child(child)\n\tcall_deferred(\"remove_child\", child)\n\t$Panel.call_deferred(\"add_child\", child)\n", .expression = "$Panel/Runtime.marker", .expected = true },
            // `free()` destroys the node immediately.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n\tadd_child(child)\n\tchild.free()\n", .expression = "$Runtime.marker", .expected = false },
            // A freed node can never be attached again, even under a new parent.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n\tadd_child(child)\n\tchild.free()\n\t$Panel.add_child(child)\n", .expression = "$Panel/Runtime.marker", .expected = false },
            // Freeing a node also frees its attached descendants, so their
            // bindings can never be attached again either.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Outer\"\n\tadd_child(child)\n\tvar nested = preload(\"res://widget.gd\").new()\n\tnested.name = \"Inner\"\n\tchild.add_child(nested)\n\tchild.free()\n\t$Panel.add_child(nested)\n", .expression = "$Panel/Inner.marker", .expected = false },
            // A detached parent still owns its descendants; freeing it must
            // invalidate those bindings even though their paths were cleared.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Outer\"\n\tadd_child(child)\n\tvar nested = preload(\"res://widget.gd\").new()\n\tnested.name = \"Inner\"\n\tchild.add_child(nested)\n\tremove_child(child)\n\tchild.free()\n\t$Panel.add_child(nested)\n", .expression = "$Panel/Inner.marker", .expected = false },
            // `queue_free` runs at the end of the frame, so the node may still
            // exist afterwards; the analysis stays conservative instead.
            .{ .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"Runtime\"\n\tadd_child(child)\n\tchild.queue_free()\n", .expression = "$Runtime.marker", .expected = false },
        }) |case| {
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n" ++ case.statements ++ "\t" ++ case.expression ++ "\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case.expected, result.resolved);
            if (case.expected) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "a script that intercepts the name property stops a dynamic rename" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        inline for ([_]struct { widget: []const u8, statements: []const u8, expected: bool }{
            // A plain node rename stays provable.
            .{ .widget = "extends Label\nvar marker: int\n", .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"First\"\n\tadd_child(child)\n", .expected = true },
            // A script member `name` handles the assignment instead of the node.
            .{ .widget = "extends Label\nvar name: String\nvar marker: int\n", .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"First\"\n\tadd_child(child)\n", .expected = false },
            // A `_set` override receives unknown properties before native ones.
            .{ .widget = "extends Label\nvar marker: int\nfunc _set(property, value):\n\treturn true\n", .statements = "\tvar child = preload(\"res://widget.gd\").new()\n\tchild.name = \"First\"\n\tadd_child(child)\n", .expected = false },
        }) |case| {
            try store.put(store.revision + 1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral(case.widget));
            const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Control\nfunc run():\n" ++ case.statements ++ "\t$First.marker\n");
            try store.put(store.revision + 1, root ++ "/caller.gd", source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
            try std.testing.expectEqual(case.expected, result.resolved);
            if (case.expected) try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
        }
    }
}

test "dynamic scene analysis grows the helper ancestry stack" {
    @setEvalBranchQuota(10000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    inline for (.{ true, false }) |godot3| {
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, root ++ "/widget.gd", std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(root ++ "/main.tscn", "[gd_scene format=2]\n" ++
            "[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
            "[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n");
        const source = std.unicode.utf8ToUtf16LeStringLiteral(
            "extends Control\n" ++
                "func attach0(child):\n\tattach1(child)\n" ++
                "func attach1(child):\n\tattach2(child)\n" ++
                "func attach2(child):\n\tattach3(child)\n" ++
                "func attach3(child):\n\tattach4(child)\n" ++
                "func attach4(child):\n\tattach5(child)\n" ++
                "func attach5(child):\n\tattach6(child)\n" ++
                "func attach6(child):\n\tattach7(child)\n" ++
                "func attach7(child):\n\tattach8(child)\n" ++
                "func attach8(child):\n\tattach9(child)\n" ++
                "func attach9(child):\n\tattach10(child)\n" ++
                "func attach10(child):\n\tattach11(child)\n" ++
                "func attach11(child):\n\tadd_child(child)\n" ++
                "func run():\n\tvar made = preload(\"res://widget.gd\").new()\n\t" ++
                "made.name = \"DeepHelper\"\n\tattach0(made)\n\t$DeepHelper.marker\n",
        );
        try store.put(2, root ++ "/caller.gd", source);
        const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(store.revision, root ++ "/caller.gd", offset, true, true);
        try std.testing.expect(result.resolved);
        try std.testing.expectEqualStrings(root ++ "/widget.gd", result.locations[0].uri);
    }
}

test "workspace queries follow annotated script return chains for definitions references and completions" {
    @setEvalBranchQuota(10000);
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const result = std.unicode.utf8ToUtf16LeStringLiteral("class_name Result\nvar health: int\nfunc get_health() -> int:\n\treturn health\n");
    try store.put(1, "result", result);
    try store.put(2, "factory", std.unicode.utf8ToUtf16LeStringLiteral("class_name Factory\nvar child: Result\nfunc make() -> Result:\n\treturn null\n"));
    const source = std.unicode.utf8ToUtf16LeStringLiteral("extends Factory\nfunc run(typed: Factory):\n\tmake().health\n\tself.make().health\n\ttyped.child.health\n\tvar created := typed.make()\n\tcreated.health\n\t(typed.make()).health\n\tFactory.new().make().health\n\tvar invalid := Result.new() if condition else unknown\n\tinvalid.health\nfunc shadow(make):\n\tmake().health\n");
    try store.put(3, "caller", source);
    inline for (.{ "\n\tmake().health", "self.make().health", "typed.child.health", "created.health", "(typed.make()).health", "Factory.new().make().health" }) |expression| {
        const units = std.unicode.utf8ToUtf16LeStringLiteral(expression);
        const offset = std.mem.indexOf(u16, source, units).? + units.len;
        const definition = try store.query(3, "caller", offset, true, true);
        try std.testing.expect(definition.resolved);
        try std.testing.expectEqual(@as(usize, 1), definition.locations.len);
        try std.testing.expectEqualStrings("result", definition.locations[0].uri);
        try std.testing.expectEqual(@as(usize, 22), definition.locations[0].range.start.offset);
        const completions = try store.completions("caller", offset);
        var has_health = false;
        var has_method = false;
        for (completions) |item| {
            has_health = has_health or std.mem.eql(u16, item.name, std.unicode.utf8ToUtf16LeStringLiteral("health"));
            has_method = has_method or std.mem.eql(u16, item.name, std.unicode.utf8ToUtf16LeStringLiteral("get_health"));
        }
        try std.testing.expect(has_health and has_method);
    }
    const references = try store.query(3, "result", 24, false, true);
    try std.testing.expectEqual(@as(usize, 8), references.locations.len);
    inline for (.{ "invalid.health", "func shadow(make):\n\tmake().health" }) |expression| {
        const units = std.unicode.utf8ToUtf16LeStringLiteral(expression);
        const offset = std.mem.indexOf(u16, source, units).? + units.len;
        try std.testing.expect(!(try store.query(3, "caller", offset, true, true)).resolved);
    }
    try store.put(4, "factory", std.unicode.utf8ToUtf16LeStringLiteral("class_name Factory\nfunc make():\n\treturn null\n"));
    const call_offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("self.make().health")).? + "self.make().health".len;
    try std.testing.expect(!(try store.query(4, "caller", call_offset, true, true)).resolved);
}

test "workspace links class names inheritance and typed receivers across incremental edits" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.put(1, "base", std.unicode.utf8ToUtf16LeStringLiteral("class_name Base\nvar speed: int\n"));
    try store.put(2, "child", std.unicode.utf8ToUtf16LeStringLiteral("class_name Child\nextends Base\nfunc run():\n\tspeed = 2\n"));
    const caller = std.unicode.utf8ToUtf16LeStringLiteral("func run(player: Base):\n\tplayer.speed = 1\n\tBase.new().speed = 2\n");
    try store.put(3, "caller", caller);
    const query = try store.query(3, "caller", 32, true, true);
    try std.testing.expect(query.resolved);
    try std.testing.expectEqual(@as(usize, 1), query.locations.len);
    try std.testing.expectEqualStrings("base", query.locations[0].uri);
    _ = try store.completions("caller", 32);
    try std.testing.expectEqual(@as(usize, 0), store.link_builds);
    const refs = try store.query(3, "base", 22, false, false);
    try std.testing.expectEqual(@as(usize, 3), refs.locations.len);
    try std.testing.expectEqual(@as(usize, 1), store.link_builds);
    try store.put(4, "base", std.unicode.utf8ToUtf16LeStringLiteral("class_name Base\nvar renamed: int\n"));
    try std.testing.expect(!(try store.query(4, "caller", 32, true, true)).resolved);
    try std.testing.expectEqual(@as(usize, 1), store.link_builds);
    const updated_refs = try store.query(4, "base", 22, false, true);
    try std.testing.expectEqual(@as(usize, 1), updated_refs.locations.len);
    try std.testing.expectEqualStrings("base", updated_refs.locations[0].uri);
    try std.testing.expectEqual(@as(usize, 2), store.link_builds);
    try std.testing.expectError(error.RevisionMismatch, store.query(3, "caller", 32, true, true));
    try store.remove(5, "base");
    try std.testing.expect(!(try store.query(5, "child", 25, true, true)).resolved);
}

test "workspace links unnamed script inheritance and preload members without engine runtime" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    try store.setRoot(root);
    const base_uri = try std.testing.allocator.print("{s}/base.gd", .{root});
    defer std.testing.allocator.free(base_uri);
    const child_uri = try std.testing.allocator.print("{s}/scripts/child.gd", .{root});
    defer std.testing.allocator.free(child_uri);
    try store.put(1, base_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nvar speed: int\n"));
    const source = std.unicode.utf8ToUtf16LeStringLiteral("extends \"../base.gd\"\nconst Base = preload(\"res://base.gd\")\nfunc run():\n\tspeed = Base.new().speed\n\tvar actor := Base.new()\n\tactor.speed = 3\n\tvar typed: Base\n\ttyped.speed = 4\n");
    try store.put(2, child_uri, source);
    const inherited_offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("speed")).?;
    const member_offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("speed")).?;
    for ([_]usize{ 10, 47, inherited_offset, member_offset }) |offset| {
        const result = try store.query(2, child_uri, offset, true, true);
        try std.testing.expect(result.resolved);
        try std.testing.expectEqual(@as(usize, 1), result.locations.len);
        try std.testing.expectEqualStrings(base_uri, result.locations[0].uri);
    }
    const references = try store.query(2, base_uri, 19, false, false);
    try std.testing.expectEqual(@as(usize, 4), references.locations.len);
    try store.remove(3, base_uri);
    try std.testing.expect(!(try store.query(3, child_uri, inherited_offset, true, true)).resolved);
}

test "workspace bounds cyclic inheritance and rejects ambiguous global classes" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const source = std.unicode.utf8ToUtf16LeStringLiteral("class_name First\nextends Second\nfunc run():\n\tunknown = 1\n");
    try store.put(1, "first", source);
    try store.put(2, "second", std.unicode.utf8ToUtf16LeStringLiteral("class_name Second\nextends First\n"));
    const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("unknown")).?;
    try std.testing.expect(!(try store.query(2, "first", offset, true, true)).resolved);
    try store.put(3, "duplicate", std.unicode.utf8ToUtf16LeStringLiteral("class_name Second\nvar unknown: int\n"));
    try std.testing.expect(!(try store.query(3, "first", offset, true, true)).resolved);
}

test "workspace resolution budget grows with indexed source beyond the former 64 steps" {
    const allocator = std.testing.allocator;
    const appendUtf16 = struct {
        fn call(list_allocator: std.mem.Allocator, list: *std.ArrayList(u16), utf8: []const u8) !void {
            const units = try std.unicode.utf8ToUtf16LeAlloc(list_allocator, utf8);
            defer list_allocator.free(units);
            try list.appendSlice(list_allocator, units);
        }
    }.call;
    var store = Store.init(allocator);
    defer store.deinit();
    var revision: u64 = 0;
    // A 100-class inheritance chain: every link is a cross-file script lookup,
    // so resolving `marker` from the last class needs more than 64 steps.
    const links = 100;
    for (0..links) |index| {
        var source: std.ArrayList(u16) = .empty;
        defer source.deinit(allocator);
        const header = try std.fmt.allocPrint(allocator, "class_name Link{d}\n", .{index});
        defer allocator.free(header);
        try appendUtf16(allocator, &source, header);
        if (index > 0) {
            const base = try std.fmt.allocPrint(allocator, "extends Link{d}\n", .{index - 1});
            defer allocator.free(base);
            try appendUtf16(allocator, &source, base);
        }
        if (index == 0) try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("var marker: int\n"));
        revision += 1;
        var uri: [16]u8 = undefined;
        try store.put(revision, try std.fmt.bufPrint(&uri, "link{d}", .{index}), source.items);
    }
    var caller: std.ArrayList(u16) = .empty;
    defer caller.deinit(allocator);
    const caller_source = try std.fmt.allocPrint(allocator, "func run(node: Link{d}):\n\tnode.marker\n", .{links - 1});
    defer allocator.free(caller_source);
    try appendUtf16(allocator, &caller, caller_source);
    revision += 1;
    try store.put(revision, "caller", caller.items);
    const offset = std.mem.indexOf(u16, caller.items, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
    const query = try store.query(revision, "caller", offset, true, true);
    try std.testing.expect(query.resolved);
    try std.testing.expectEqual(@as(usize, 1), query.locations.len);
    try std.testing.expectEqualStrings("link0", query.locations[0].uri);
}

test "cyclic script inheritance terminates instead of exhausting the stack" {
    const allocator = std.testing.allocator;
    var store = Store.init(allocator);
    defer store.deinit();
    // Two class names that extend each other. Resolution must stop at the
    // source-derived budget, not recurse until the native stack overflows.
    try store.put(1, "first", std.unicode.utf8ToUtf16LeStringLiteral("class_name First\nextends Second\n"));
    try store.put(2, "second", std.unicode.utf8ToUtf16LeStringLiteral("class_name Second\nextends First\n"));
    const source = std.unicode.utf8ToUtf16LeStringLiteral("func run(node: First):\n\tnode.marker\n");
    try store.put(3, "caller", source);
    const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
    const query = try store.query(3, "caller", offset, true, true);
    try std.testing.expect(!query.resolved);
}

test "flat operator chains resolve on the frame stack without exhausting the native stack" {
    const allocator = std.testing.allocator;
    const catalog = try engine_api.load(allocator, false);
    defer catalog.deinit();
    var store = Store.init(allocator);
    defer store.deinit();
    const uri = "file:///chain.gd";
    // Thousands of left-nested `+` operations: the recursive resolver used one
    // native frame per operator, so this source used to overflow the stack.
    const terms = 4000;
    var source: std.ArrayList(u16) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\tvar total := 0"));
    for (0..terms) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(" + 1"));
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("\n\ttotal.probe\n"));
    try store.put(1, uri, source.items);
    const expression = std.unicode.utf8ToUtf16LeStringLiteral("total.probe");
    const offset = std.mem.indexOf(u16, source.items, expression).? + expression.len;
    const context = try store.nativeContext(uri, offset, catalog.value);
    try std.testing.expect(context.member);
    try std.testing.expectEqualStrings("int", context.owner.?);
}

test "long local value alias chains resolve without consuming the native stack" {
    const allocator = std.testing.allocator;
    const catalog = try engine_api.load(allocator, false);
    defer catalog.deinit();
    var store = Store.init(allocator);
    defer store.deinit();
    const aliases = 2048;
    var source: std.ArrayList(u16) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\tvar value0 = Node.new()\n"));
    for (1..aliases) |index| {
        const line = try std.fmt.allocPrint(allocator, "\tvar value{d} = value{d}\n", .{ index, index - 1 });
        defer allocator.free(line);
        const units = try std.unicode.utf8ToUtf16LeAlloc(allocator, line);
        defer allocator.free(units);
        try source.appendSlice(allocator, units);
    }
    const probe_line = try std.fmt.allocPrint(allocator, "\tvalue{d}.probe\n", .{aliases - 1});
    defer allocator.free(probe_line);
    const probe_units = try std.unicode.utf8ToUtf16LeAlloc(allocator, probe_line);
    defer allocator.free(probe_units);
    try source.appendSlice(allocator, probe_units);
    try store.put(1, "file:///aliases.gd", source.items);
    const probe = std.unicode.utf8ToUtf16LeStringLiteral("probe");
    const offset = std.mem.indexOf(u16, source.items, probe).?;
    const context = try store.nativeContext("file:///aliases.gd", offset, catalog.value);
    try std.testing.expect(context.member);
    try std.testing.expectEqualStrings("Node", context.owner.?);
}

test "non-alias initializer chains resolve without consuming the native stack" {
    const allocator = std.testing.allocator;
    inline for (.{ true, false }) |godot3| {
        const catalog = try engine_api.load(allocator, godot3);
        defer catalog.deinit();
        var store = Store.init(allocator);
        defer store.deinit();
        const links = 1024;
        var source: std.ArrayList(u16) = .empty;
        defer source.deinit(allocator);
        try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\tvar value0 = 1\n"));
        for (1..links) |index| {
            const line = try std.fmt.allocPrint(allocator, "\tvar value{d} = +value{d}\n", .{ index, index - 1 });
            defer allocator.free(line);
            const units = try std.unicode.utf8ToUtf16LeAlloc(allocator, line);
            defer allocator.free(units);
            try source.appendSlice(allocator, units);
        }
        try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("\tvalue1023.probe\n"));
        try store.put(1, "file:///initializers.gd", source.items);
        const offset = std.mem.indexOf(u16, source.items, std.unicode.utf8ToUtf16LeStringLiteral("probe")).?;
        const context = try store.nativeContext("file:///initializers.gd", offset, catalog.value);
        try std.testing.expect(context.member);
        try std.testing.expectEqualStrings("int", context.owner.?);
    }
}

test "cyclic non-alias initializers stay conservative" {
    const allocator = std.testing.allocator;
    const catalog = try engine_api.load(allocator, false);
    defer catalog.deinit();
    var store = Store.init(allocator);
    defer store.deinit();
    const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, "func run():\n\tvar first = +second\n\tvar second = +first\n\tfirst.probe\n");
    defer allocator.free(source);
    try store.put(1, "file:///cyclic.gd", source);
    const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("probe")).?;
    const context = try store.nativeContext("file:///cyclic.gd", offset, catalog.value);
    try std.testing.expect(context.member);
    try std.testing.expect(context.owner == null);
}

test "long self member alias chains resolve without consuming the native stack" {
    const allocator = std.testing.allocator;
    const catalog = try engine_api.load(allocator, false);
    defer catalog.deinit();
    var store = Store.init(allocator);
    defer store.deinit();
    const aliases = 2048;
    var source: std.ArrayList(u16) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nvar value0 = Node.new()\n"));
    for (1..aliases) |index| {
        const line = try std.fmt.allocPrint(allocator, "var value{d} = self.value{d}\n", .{ index, index - 1 });
        defer allocator.free(line);
        const units = try std.unicode.utf8ToUtf16LeAlloc(allocator, line);
        defer allocator.free(units);
        try source.appendSlice(allocator, units);
    }
    const probe_line = try std.fmt.allocPrint(allocator, "func run():\n\tvalue{d}.probe\n", .{ aliases - 1 });
    defer allocator.free(probe_line);
    const probe_units = try std.unicode.utf8ToUtf16LeAlloc(allocator, probe_line);
    defer allocator.free(probe_units);
    try source.appendSlice(allocator, probe_units);
    try store.put(1, "file:///self-aliases.gd", source.items);
    const offset = std.mem.indexOf(u16, source.items, std.unicode.utf8ToUtf16LeStringLiteral("probe")).?;
    const context = try store.nativeContext("file:///self-aliases.gd", offset, catalog.value);
    try std.testing.expect(context.member);
    try std.testing.expectEqualStrings("Node", context.owner.?);
}

test "long inferred function return chains resolve without consuming the native stack" {
    const allocator = std.testing.allocator;
    const catalog = try engine_api.load(allocator, false);
    defer catalog.deinit();
    var store = Store.init(allocator);
    defer store.deinit();
    const links = 2048;
    var source: std.ArrayList(u16) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("func value0():\n\treturn Node.new()\n"));
    for (1..links) |index| {
        const prefix: []const u8 = if (index % 2 == 0) "self." else "";
        const line = try std.fmt.allocPrint(allocator, "func value{d}():\n\treturn {s}value{d}()\n", .{ index, prefix, index - 1 });
        defer allocator.free(line);
        const units = try std.unicode.utf8ToUtf16LeAlloc(allocator, line);
        defer allocator.free(units);
        try source.appendSlice(allocator, units);
    }
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\tvalue2047().probe\n"));
    try store.put(1, "file:///returns.gd", source.items);
    const probe = std.unicode.utf8ToUtf16LeStringLiteral("probe");
    const offset = std.mem.indexOf(u16, source.items, probe).?;
    const context = try store.nativeContext("file:///returns.gd", offset, catalog.value);
    try std.testing.expect(context.member);
    try std.testing.expectEqualStrings("Node", context.owner.?);
}

test "nested constructor arguments retain builtin result types" {
    const allocator = std.testing.allocator;
    const catalog = try engine_api.load(allocator, false);
    defer catalog.deinit();
    var store = Store.init(allocator);
    defer store.deinit();
    const levels = 32;
    var source: std.ArrayList(u16) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\t"));
    for (0..levels) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("Vector2("));
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("Vector2()"));
    for (0..levels) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(")"));
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(".length()\n"));
    try store.put(1, "file:///constructors.gd", source.items);
    const probe = std.unicode.utf8ToUtf16LeStringLiteral("length");
    const offset = std.mem.indexOf(u16, source.items, probe).?;
    const context = try store.nativeContext("file:///constructors.gd", offset, catalog.value);
    try std.testing.expect(context.member);
    try std.testing.expectEqualStrings("Vector2", context.owner.?);
}

test "constructor arguments with member suffixes resolve beyond native recursion depth" {
    const allocator = std.testing.allocator;
    const catalog = try engine_api.load(allocator, false);
    defer catalog.deinit();
    var store = Store.init(allocator);
    defer store.deinit();
    const levels = 2048;
    var source: std.ArrayList(u16) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\t"));
    for (0..levels) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("Vector2("));
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("1"));
    for (0..levels) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(", 0).length()"));
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("\n"));
    try store.put(1, "file:///constructor-recursion.gd", source.items);
    const probe = std.unicode.utf8ToUtf16LeStringLiteral("length");
    const offset = std.mem.lastIndexOf(u16, source.items, probe).?;
    const context = try store.nativeContext("file:///constructor-recursion.gd", offset, catalog.value);
    try std.testing.expect(context.member);
    try std.testing.expectEqualStrings("Vector2", context.owner.?);
}

test "nested literal subscripts and members reuse the expression tree" {
    const allocator = std.testing.allocator;
    const catalog = try engine_api.load(allocator, false);
    defer catalog.deinit();
    var store = Store.init(allocator);
    defer store.deinit();
    const levels = 512;
    var source: std.ArrayList(u16) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\t"));
    for (0..levels / 2) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("{\"entry\": ["));
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("Node.new()"));
    for (0..levels / 2) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("]}"));
    for (0..levels / 2) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(".entry[0]"));
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(".probe\n"));
    try store.put(1, "file:///nested-literals.gd", source.items);
    const probe = std.unicode.utf8ToUtf16LeStringLiteral("probe");
    const offset = std.mem.indexOf(u16, source.items, probe).?;
    const context = try store.nativeContext("file:///nested-literals.gd", offset, catalog.value);
    try std.testing.expect(context.member);
    try std.testing.expectEqualStrings("Node", context.owner.?);
}

test "literal members across expression trees resolve on the explicit stack" {
    const allocator = std.testing.allocator;
    const catalog = try engine_api.load(allocator, false);
    defer catalog.deinit();
    var store = Store.init(allocator);
    defer store.deinit();
    const levels = 512;
    var source: std.ArrayList(u16) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("const values = "));
    for (0..levels) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("{\"entry\": "));
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("Node.new()"));
    for (0..levels) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("}"));
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("\nfunc run():\n\tvalues"));
    for (0..levels) |_| try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(".entry"));
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral(".probe\n"));
    try store.put(1, "file:///literal-members.gd", source.items);
    const probe = std.unicode.utf8ToUtf16LeStringLiteral("probe");
    const offset = std.mem.lastIndexOf(u16, source.items, probe).?;
    const context = try store.nativeContext("file:///literal-members.gd", offset, catalog.value);
    try std.testing.expect(context.member);
    try std.testing.expectEqualStrings("Node", context.owner.?);
}

test "literal subscripts suspend evaluation across expression trees" {
    const allocator = std.testing.allocator;
    const catalog = try engine_api.load(allocator, false);
    defer catalog.deinit();
    var store = Store.init(allocator);
    defer store.deinit();
    const uri = "file:///literal-subscripts.gd";
    var source: std.ArrayList(u16) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("const value0 = {\"entry\": Node.new()}\n"));
    for (1..1024) |index| {
        const line = try std.fmt.allocPrint(allocator, "const value{d} = {{\"entry\": value{d}[\"en\" + \"try\"]}}\n", .{ index, index - 1 });
        defer allocator.free(line);
        const units = try std.unicode.utf8ToUtf16LeAlloc(allocator, line);
        defer allocator.free(units);
        try source.appendSlice(allocator, units);
    }
    try source.appendSlice(allocator, std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\tvalue1023[\"\\u0065ntry\"].get_parent().known_probe\n\tvalue0[\"missing\"].unknown_probe\n"));
    try store.put(1, uri, source.items);
    const known = try store.nativeContext(uri, std.mem.indexOf(u16, source.items, std.unicode.utf8ToUtf16LeStringLiteral("known_probe")).?, catalog.value);
    try std.testing.expect(known.member);
    try std.testing.expectEqualStrings("Node", known.owner.?);
    const unknown = try store.nativeContext(uri, std.mem.indexOf(u16, source.items, std.unicode.utf8ToUtf16LeStringLiteral("unknown_probe")).?, catalog.value);
    try std.testing.expect(unknown.member);
    try std.testing.expect(unknown.owner == null);
}

test "native base resolution caches ancestor walks until the workspace changes" {
    const allocator = std.testing.allocator;
    const catalog = try engine_api.load(allocator, false);
    defer catalog.deinit();
    const api = catalog.value;
    var store = Store.init(allocator);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var revision: u64 = 0;
    const links = 8;
    for (0..links) |index| {
        var source: std.ArrayList(u16) = .empty;
        defer source.deinit(allocator);
        const header = if (index == 0)
            try std.fmt.allocPrint(scratch, "class_name Chain{d}\nextends Node3D\n", .{index})
        else
            try std.fmt.allocPrint(scratch, "class_name Chain{d}\nextends Chain{d}\n", .{ index, index - 1 });
        try source.appendSlice(allocator, try std.unicode.utf8ToUtf16LeAlloc(scratch, header));
        revision += 1;
        try store.put(revision, try std.fmt.allocPrint(scratch, "chain{d}", .{index}), source.items);
    }
    const caller = try std.unicode.utf8ToUtf16LeAlloc(scratch, try std.fmt.allocPrint(scratch, "func run(node: Chain{d}):\n\tnode.queue_free()\n", .{links - 1}));
    revision += 1;
    try store.put(revision, "caller", caller);
    const offset = std.mem.indexOf(u16, caller, std.unicode.utf8ToUtf16LeStringLiteral("queue_free")).? + "queue_free".len;
    const first = try store.nativeContext("caller", offset, api);
    try std.testing.expectEqualStrings("Node3D", first.owner.?);
    try std.testing.expectEqual(@as(usize, 1), store.native_base_walks);
    try std.testing.expectEqual(@as(usize, 0), store.native_base_hits);
    const second = try store.nativeContext("caller", offset, api);
    try std.testing.expectEqualStrings("Node3D", second.owner.?);
    try std.testing.expectEqual(@as(usize, 1), store.native_base_walks);
    try std.testing.expectEqual(@as(usize, 1), store.native_base_hits);
    // A miss is cached too: repeating it must not walk the chain again.
    const broken = std.unicode.utf8ToUtf16LeStringLiteral("class_name Broken\nextends Missing\n");
    revision += 1;
    try store.put(revision, "broken", broken);
    const broken_caller = std.unicode.utf8ToUtf16LeStringLiteral("func run(node: Broken):\n\tnode.queue_free()\n");
    revision += 1;
    try store.put(revision, "broken_caller", broken_caller);
    const broken_offset = std.mem.indexOf(u16, broken_caller, std.unicode.utf8ToUtf16LeStringLiteral("queue_free")).? + "queue_free".len;
    try std.testing.expect((try store.nativeContext("broken_caller", broken_offset, api)).owner == null);
    const broken_walks = store.native_base_walks;
    try std.testing.expect((try store.nativeContext("broken_caller", broken_offset, api)).owner == null);
    try std.testing.expectEqual(broken_walks, store.native_base_walks);
    // Any indexed edit invalidates the cache, so the next resolution walks again.
    revision += 1;
    try store.put(revision, "unrelated", std.unicode.utf8ToUtf16LeStringLiteral("var value: int\n"));
    const walks = store.native_base_walks;
    try std.testing.expectEqualStrings("Node3D", (try store.nativeContext("caller", offset, api)).owner.?);
    try std.testing.expectEqual(walks + 1, store.native_base_walks);
}

test "workspace autoloads separate config bindings from script classes and local shadows" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    try store.setRoot(root);
    try store.setProject("[autoload]\nGlobal=\"*res://service.gd\"\nOther=\"*res://service.gd\"\nDisabled=\"res://service.gd\"\nScene=\"*res://scene.tscn\"\nEscape=\"*res://../outside.gd\"\n");
    const service_uri = try allocator.print("{s}/service.gd", .{root});
    const caller_uri = try allocator.print("{s}/caller.gd", .{root});
    const project_uri = try allocator.print("{s}/project.godot", .{root});
    try store.put(1, service_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Service\nextends Node\nvar health: int\nfunc get_health() -> int:\n\treturn health\n"));
    const source = std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\tGlobal.health = Other.health\n\tGlobal.get_health()\n\tDisabled.health\nfunc shadow(Global):\n\tGlobal.health\n");
    try store.put(2, caller_uri, source);
    const global_offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("Global")).?;
    const global_definition = try store.query(2, caller_uri, global_offset, true, true);
    try std.testing.expectEqual(@as(usize, 1), global_definition.locations.len);
    try std.testing.expectEqualStrings(service_uri, global_definition.locations[0].uri);
    try std.testing.expect(global_definition.autoload != null);
    const member_definition = try store.query(2, caller_uri, global_offset + 7, true, true);
    try std.testing.expectEqual(@as(usize, 1), member_definition.locations.len);
    try std.testing.expectEqualStrings(service_uri, member_definition.locations[0].uri);
    try std.testing.expectEqual(@as(usize, 2), member_definition.locations[0].range.start.line);
    const references = try store.query(2, caller_uri, global_offset, false, true);
    try std.testing.expectEqual(@as(usize, 3), references.locations.len);
    try std.testing.expectEqualStrings(project_uri, references.locations[0].uri);
    try std.testing.expectEqual(@as(usize, 1), references.locations[0].range.start.line);
    try std.testing.expectEqual(@as(usize, 6), references.locations[0].range.end.character);
    const uses = try store.query(2, caller_uri, global_offset, false, false);
    try std.testing.expectEqual(@as(usize, 2), uses.locations.len);
    const disabled_offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("Disabled")).?;
    try std.testing.expect(!(try store.query(2, caller_uri, disabled_offset, true, true)).resolved);
    const shadow_offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("health")).?;
    try std.testing.expect(!(try store.query(2, caller_uri, shadow_offset, true, true)).resolved);
    const completions = try store.completions(caller_uri, global_offset + 7);
    var found_health = false;
    var found_function = false;
    for (completions) |completion| {
        if (std.mem.eql(u16, completion.name, std.unicode.utf8ToUtf16LeStringLiteral("health"))) found_health = true;
        if (std.mem.eql(u16, completion.name, std.unicode.utf8ToUtf16LeStringLiteral("get_health"))) found_function = true;
    }
    try std.testing.expect(found_health and found_function);
    const globals = try store.completions(caller_uri, global_offset);
    var found_global = false;
    var found_scene = false;
    for (globals) |completion| {
        if (std.mem.eql(u16, completion.name, std.unicode.utf8ToUtf16LeStringLiteral("Global"))) found_global = true;
        if (std.mem.eql(u16, completion.name, std.unicode.utf8ToUtf16LeStringLiteral("Scene"))) found_scene = true;
        try std.testing.expect(!std.mem.eql(u16, completion.name, std.unicode.utf8ToUtf16LeStringLiteral("Disabled")));
        try std.testing.expect(!std.mem.eql(u16, completion.name, std.unicode.utf8ToUtf16LeStringLiteral("Escape")));
    }
    try std.testing.expect(found_global and found_scene);
    try store.setProject("[autoload]\nGlobal=\"res://service.gd\"\n");
    try std.testing.expect(!(try store.query(2, caller_uri, global_offset, true, true)).resolved);
    try store.setProject("[autoload]\nGlobal=\"*res://service.gd\"\n");
    try std.testing.expectError(error.InvalidUtf8, store.setProject("\xff"));
    try std.testing.expect((try store.query(2, caller_uri, global_offset, true, true)).resolved);
    try store.remove(3, service_uri);
    const missing_script = try store.query(3, caller_uri, global_offset, true, true);
    try std.testing.expectEqualStrings(project_uri, missing_script.locations[0].uri);
    try std.testing.expect(!(try store.query(3, caller_uri, global_offset + 7, true, true)).resolved);
    try store.clear(4);
    try store.put(5, caller_uri, source);
    try std.testing.expect((try store.query(5, caller_uri, global_offset, true, true)).resolved);
    try store.put(6, service_uri, std.unicode.utf8ToUtf16LeStringLiteral("class_name Global\nvar health: int\n"));
    try std.testing.expect(!(try store.query(6, caller_uri, global_offset, true, true)).resolved);
    try std.testing.expect(!(try store.query(6, caller_uri, global_offset + 7, true, true)).resolved);
}

test "workspace resolves scene autoload members through the root scene script" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    try store.setRoot(root);
    try store.setProject("[autoload]\nScene=\"*res://main.tscn\"\nInherited=\"*res://inherited.tscn\"\n");
    const scene_uri = try allocator.print("{s}/main.tscn", .{root});
    const inherited_uri = try allocator.print("{s}/inherited.tscn", .{root});
    const script_uri = try allocator.print("{s}/service.gd", .{root});
    const caller_uri = try allocator.print("{s}/caller.gd", .{root});
    try store.setScene(scene_uri, "[gd_scene format=3]\n[ext_resource type=\"Script\" path=\"res://service.gd\" id=\"1\"]\n[node name=\"Root\" type=\"Node\"]\nscript = ExtResource(\"1\")\n");
    try store.setScene(inherited_uri, "[gd_scene format=3]\n[ext_resource type=\"PackedScene\" path=\"res://main.tscn\" id=\"1\"]\n[node name=\"Root\" instance=ExtResource(\"1\")]\n");
    try store.put(1, script_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nvar health: int\nfunc get_health() -> int:\n\treturn health\n"));
    const source = std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\tScene.health = Inherited.health\n");
    try store.put(2, caller_uri, source);
    const global_offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("Scene")).?;
    const definition = try store.query(2, caller_uri, global_offset + 6, true, true);
    try std.testing.expect(definition.resolved);
    try std.testing.expectEqualStrings(script_uri, definition.locations[0].uri);
    const inherited_offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("health")).?;
    try std.testing.expect((try store.query(2, caller_uri, inherited_offset, true, true)).resolved);
    try store.setScene(inherited_uri, "[gd_scene format=3]\n[ext_resource type=\"PackedScene\" path=\"res://main.tscn\" id=\"1\"]\n[node name=\"Root\" instance=ExtResource(\"1\")]\nscript = null\n");
    try std.testing.expect(!(try store.query(2, caller_uri, inherited_offset, true, true)).resolved);
    try store.setScene(inherited_uri, "[gd_scene format=3]\n[ext_resource type=\"PackedScene\" path=\"res://main.tscn\" id=\"1\"]\n[node name=\"Root\" instance=ExtResource(\"1\")]\n");
    store.removeScene(scene_uri);
    try std.testing.expect(!(try store.query(2, caller_uri, inherited_offset, true, true)).resolved);
    try store.setScene(scene_uri, "[gd_scene format=3]\n[ext_resource type=\"PackedScene\" path=\"res://inherited.tscn\" id=\"1\"]\n[node name=\"Root\" instance=ExtResource(\"1\")]\n");
    try std.testing.expect(!(try store.query(2, caller_uri, inherited_offset, true, true)).resolved);
}

test "workspace prefers resource uids in godot 4 scenes and ignores them in godot 3" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    try store.setRoot(root);
    try store.setProject("[autoload]\nScene=\"*res://inherited.tscn\"\n");
    const script_uri = try allocator.print("{s}/service.gd", .{root});
    const decoy_uri = try allocator.print("{s}/fallback.gd", .{root});
    const base_uri = try allocator.print("{s}/base.tscn", .{root});
    const inherited_uri = try allocator.print("{s}/inherited.tscn", .{root});
    const caller_uri = try allocator.print("{s}/caller.gd", .{root});
    try store.put(1, script_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nvar health: int\n"));
    try store.put(2, decoy_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Node\nvar decoy: int\n"));
    try store.setResourceUid(script_uri, resource_uid.parse("uid://b"));
    try store.setScene(base_uri, "[gd_scene format=3 uid=\"uid://e\"]\n[ext_resource type=\"Script\" uid=\"uid://b\" path=\"res://fallback.gd\" id=\"1\"]\n[node name=\"Root\" type=\"Node\"]\nscript = ExtResource(\"1\")\n");
    try store.setScene(inherited_uri, "[gd_scene format=3 uid=\"uid://f\"]\n[ext_resource type=\"PackedScene\" uid=\"uid://e\" path=\"res://missing.tscn\" id=\"1\"]\n[node name=\"Root\" instance=ExtResource(\"1\")]\n");
    const source = std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\tScene.health\n\tScene.decoy\n");
    try store.put(3, caller_uri, source);
    const health_offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("health")).?;
    const decoy_offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("decoy")).?;
    const health = try store.query(3, caller_uri, health_offset, true, true);
    try std.testing.expect(health.resolved);
    try std.testing.expectEqualStrings(script_uri, health.locations[0].uri);
    try std.testing.expect(!(try store.query(3, caller_uri, decoy_offset, true, true)).resolved);
    store.setGodot3(true);
    try std.testing.expect(!(try store.query(3, caller_uri, health_offset, true, true)).resolved);
    try std.testing.expect(!(try store.query(3, caller_uri, decoy_offset, true, true)).resolved);
    try std.testing.expectError(error.InvalidUri, store.resolveResourceUri(allocator, caller_uri, "uid://b"));
    try store.setScene(inherited_uri, "[gd_scene format=3 uid=\"uid://f\"]\n[ext_resource type=\"PackedScene\" uid=\"uid://e\" path=\"res://base.tscn\" id=\"1\"]\n[node name=\"Root\" instance=ExtResource(\"1\")]\n");
    const decoy = try store.query(3, caller_uri, decoy_offset, true, true);
    try std.testing.expect(decoy.resolved);
    try std.testing.expectEqualStrings(decoy_uri, decoy.locations[0].uri);
    try std.testing.expect(!(try store.query(3, caller_uri, health_offset, true, true)).resolved);
}

test "indexed asset preload definitions" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const caller_uri = root ++ "/caller.gd";
    const scene_uri = root ++ "/main.tscn";
    const resource_uri = root ++ "/theme.tres";
    var store = Store.init(allocator);
    defer store.deinit();
    try store.setRoot(root);
    try store.setScene(scene_uri, "[gd_scene format=3]\n[node name=\"Root\" type=\"Node\"]\n");
    try store.setResource(resource_uri, .{ .type_name = "StyleBoxFlat", .uid = resource_uid.parse("uid://b") });
    const source = std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\tpreload(\"res://main.tscn\")\n\tload(\"res://theme.tres\")\n\tpreload(\"uid://b\")\n\tload(\"res://missing.tres\")\n");
    try store.put(1, caller_uri, source);
    for ([_]struct { literal: []const u16, uri: []const u8 }{
        .{ .literal = std.unicode.utf8ToUtf16LeStringLiteral("res://main.tscn"), .uri = scene_uri },
        .{ .literal = std.unicode.utf8ToUtf16LeStringLiteral("res://theme.tres"), .uri = resource_uri },
        .{ .literal = std.unicode.utf8ToUtf16LeStringLiteral("uid://b"), .uri = resource_uri },
    }) |item| {
        const offset = std.mem.indexOf(u16, source, item.literal).? + 2;
        const definition = try store.query(1, caller_uri, offset, true, true);
        try std.testing.expect(definition.resolved);
        try std.testing.expectEqual(@as(usize, 1), definition.locations.len);
        try std.testing.expectEqualStrings(item.uri, definition.locations[0].uri);
        try std.testing.expectEqual(@as(usize, 0), definition.locations[0].range.start.offset);
    }
    const missing = std.unicode.utf8ToUtf16LeStringLiteral("res://missing.tres");
    const missing_offset = std.mem.indexOf(u16, source, missing).? + 2;
    try std.testing.expect(!(try store.query(1, caller_uri, missing_offset, true, true)).resolved);
}

test "resource dependency indexes grow with text resource headers" {
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const resource_uri = root ++ "/material.tres";
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.setRoot(root);
    try store.setResource(resource_uri, .{
        .type_name = "Material",
        .dependencies = &.{
            .{ .path = "res://icon.svg" },
            .{ .path = "res://material.gd", .uid = resource_uid.parse("uid://b") },
        },
    });
    const dependencies = store.resourceDependencies(resource_uri);
    try std.testing.expectEqual(@as(usize, 2), dependencies.len);
    try std.testing.expectEqualStrings("res://icon.svg", dependencies[0].path);
    try std.testing.expectEqualStrings("res://material.gd", dependencies[1].path);
    try std.testing.expectEqual(@as(?u64, resource_uid.parse("uid://b")), dependencies[1].uid);
}

test "workspace file and resource indexes grow beyond eight thousand entries" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    var buffer: [48]u8 = undefined;
    for (0..8193) |index| {
        const uri = try std.fmt.bufPrint(&buffer, "file:///project/{d}.gd", .{index});
        try store.put(index + 1, uri, &.{});
        const resource_uri = try std.fmt.bufPrint(&buffer, "file:///project/{d}.tres", .{index});
        try store.setResource(resource_uri, .{ .type_name = "Resource" });
    }
    try std.testing.expectEqual(@as(usize, 8193), store.files.count());
    try std.testing.expectEqual(@as(usize, 8193), store.resource_types.count());
}

test "scene graphs grow beyond eight thousand nodes" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const caller_uri = root ++ "/caller.gd";
    const member_uri = root ++ "/widget.gd";
    const scene_uri = root ++ "/main.tscn";
    const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, "extends Control\nfunc inspect():\n\t$Node8192.marker\n");
    defer allocator.free(source);
    var store = Store.init(allocator);
    defer store.deinit();
    try store.setRoot(root);
    try store.put(1, caller_uri, source);
    try store.put(2, member_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
    var scene = std.ArrayList(u8).empty;
    defer scene.deinit(allocator);
    try scene.appendSlice(allocator, "[gd_scene format=3]\n[ext_resource type=\"Script\" path=\"res://caller.gd\" id=\"1_caller\"]\n[ext_resource type=\"Script\" path=\"res://widget.gd\" id=\"2_widget\"]\n[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(\"1_caller\")\n");
    var buffer: [96]u8 = undefined;
    for (0..8193) |index| {
        const line = try std.fmt.bufPrint(&buffer, "[node name=\"Node{d}\" type=\"Label\" parent=\".\"]\nscript = ExtResource(\"2_widget\")\n", .{index});
        try scene.appendSlice(allocator, line);
    }
    try store.setScene(scene_uri, scene.items);
    const offset = std.mem.indexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral(".marker")).? + 1;
    const result = try store.query(2, caller_uri, offset, true, true);
    try std.testing.expect(result.resolved);
    try std.testing.expectEqualStrings(member_uri, result.locations[0].uri);
}

test "node path literals accept the generation's prefix in receiver, alias and parent positions" {
    @setEvalBranchQuota(100000);
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const caller_uri = root ++ "/caller.gd";
    const member_uri = root ++ "/widget.gd";
    const scene_uri = root ++ "/main.tscn";
    inline for (.{ true, false }) |godot3| {
        // `@"..."` is Godot 3's NodePath literal and `^"..."` is Godot 4's;
        // the other generation's prefix is not a NodePath.
        const prefix = if (godot3) "@" else "^";
        const foreign = if (godot3) "^" else "@";
        // Godot 3's `String % Vector2` has no Vector2 argument here, so the
        // formatted case only needs a String argument in both generations.
        var store = Store.init(allocator);
        defer store.deinit();
        store.setGodot3(godot3);
        try store.setRoot(root);
        try store.put(1, member_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
        try store.setScene(scene_uri, if (godot3)
            "[gd_scene format=2]\n[ext_resource type=\"Script\" path=\"res://caller.gd\" id=1]\n" ++
                "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=2]\n[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(1)\n" ++
                "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n[node name=\"Item\" type=\"Label\" parent=\"Panel\"]\nscript = ExtResource(2)\n"
        else
            "[gd_scene format=3]\n[ext_resource type=\"Script\" path=\"res://caller.gd\" id=\"1_caller\"]\n" ++
                "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=\"2_widget\"]\n[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(\"1_caller\")\n" ++
                "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n[node name=\"Item\" type=\"Label\" parent=\"Panel\"]\nscript = ExtResource(\"2_widget\")\n");
        // `available` marks cases whose final path exists: a resolved query
        // must then point at the member script, and an unproven one stays
        // unresolved instead of guessing.
        inline for (.{
            // A prefixed literal is one value, so `+` and `%` fold around it
            // exactly like a plain string literal.
            .{ "\tget_node(PREFIX\"Panel/Item\").marker\n", true },
            .{ "\tget_node(PREFIX\"Panel/\" + \"Item\").marker\n", true },
            .{ "\tget_node(PREFIX\"%s/Item\" % \"Panel\").marker\n", true },
            .{ "\tself.get_node(PREFIX\"Panel/Item\").marker\n", true },
            .{ "\tget_node_or_null(PREFIX\"Panel/Item\").marker\n", true },
            // An untyped alias of the prefixed get_node keeps its node.
            .{ "\tvar item = get_node(PREFIX\"Panel/Item\")\n\titem.marker\n", true },
            // A prefixed literal is also a provable attachment parent.
            .{ "\tget_node(PREFIX\"Panel\").add_child(make)\n\t$Panel/Runtime.marker\n", true },
            .{ "\tget_node(PREFIX\"Panel/Item\").add_child(make)\n\t$Panel/Item/Runtime.marker\n", true },
            // The other generation's prefix, and `&` (a StringName, not a
            // NodePath), stay unproven instead of being read as a path.
            .{ "\tget_node(FOREIGN\"Panel/Item\").marker\n", false },
            .{ "\tvar item = FOREIGN\"Panel/Item\"\n\titem.marker\n", false },
            .{ "\tget_node(&\"Panel/Item\").marker\n", false },
            // A space between the prefix and the literal is not a NodePath
            // literal, and an unknown escape inside it stays unproven.
            .{ "\tget_node(PREFIX \"Panel/Item\").marker\n", false },
            .{ "\tget_node(PREFIX\"Panel/Item\\q\").marker\n", false },
        }) |case| {
            const with_prefix = try std.mem.replaceOwned(u8, allocator, case[0], "PREFIX", prefix);
            defer allocator.free(with_prefix);
            const statement = try std.mem.replaceOwned(u8, allocator, with_prefix, "FOREIGN", foreign);
            defer allocator.free(statement);
            const text = try std.fmt.allocPrint(allocator, "extends Control\nfunc run():\n\tvar make = preload(\"res://widget.gd\").new()\n\tmake.name = \"Runtime\"\n{s}", .{statement});
            defer allocator.free(text);
            const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, text);
            defer allocator.free(source);
            try store.put(store.revision + 1, caller_uri, source);
            const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
            const result = try store.query(store.revision, caller_uri, offset, true, true);
            if (case[1]) {
                try std.testing.expect(result.resolved);
                try std.testing.expectEqualStrings(member_uri, result.locations[0].uri);
            } else {
                try std.testing.expect(!result.resolved);
            }
        }
    }
}

test "quoted node path literals resolve through the scene graph" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "file:///E:/project" else "file:///project";
    const caller_uri = root ++ "/caller.gd";
    const member_uri = root ++ "/widget.gd";
    const scene_uri = root ++ "/main.tscn";
    var store = Store.init(allocator);
    defer store.deinit();
    try store.setRoot(root);
    try store.put(1, member_uri, std.unicode.utf8ToUtf16LeStringLiteral("extends Label\nvar marker: int\n"));
    try store.setScene(scene_uri,
        "[gd_scene format=3]\n[ext_resource type=\"Script\" path=\"res://caller.gd\" id=\"1_caller\"]\n" ++
            "[ext_resource type=\"Script\" path=\"res://widget.gd\" id=\"2_widget\"]\n[node name=\"Root\" type=\"Control\"]\nscript = ExtResource(\"1_caller\")\n" ++
            "[node name=\"Panel\" type=\"Control\" parent=\".\"]\n[node name=\"My Node\" type=\"Label\" parent=\"Panel\"]\nscript = ExtResource(\"2_widget\")\n[node name=\"Café\" type=\"Label\" parent=\"Panel\"]\nscript = ExtResource(\"2_widget\")\n");
    inline for (.{
        // The whole NodePath literal may contain spaces in a node name.
        .{ "\tget_node(\"Panel/My Node\").marker\n", true },
        .{ "\t$\"Panel/My Node\".marker\n", true },
        // Godot string escapes are decoded before NodePath resolution.
        .{ "\tget_node(\"Panel/Caf\\u00e9\").marker\n", true },
        .{ "\tget_node(\"Panel/My\\\\ Node\").marker\n", false },
        // An unknown GDScript escape must remain conservative.
        .{ "\tget_node(\"Panel/My\\qNode\").marker\n", false },
    }, 0..) |case, index| {
        const godot3 = index == 3 or index == 4;
        store.setGodot3(godot3);
        const text = try std.fmt.allocPrint(allocator, "extends Control\nfunc run():\n{s}", .{case[0]});
        defer allocator.free(text);
        const source = try std.unicode.utf8ToUtf16LeAlloc(allocator, text);
        defer allocator.free(source);
        try store.put(store.revision + 1, caller_uri, source);
        const offset = std.mem.lastIndexOf(u16, source, std.unicode.utf8ToUtf16LeStringLiteral("marker")).?;
        const result = try store.query(store.revision, caller_uri, offset, true, true);
        if (case[1]) {
            try std.testing.expect(result.resolved);
            try std.testing.expectEqualStrings(member_uri, result.locations[0].uri);
        } else {
            try std.testing.expect(!result.resolved);
        }
    }
}
