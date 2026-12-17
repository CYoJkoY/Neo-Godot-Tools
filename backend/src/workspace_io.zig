const std = @import("std");
const builtin = @import("builtin");
const workspaces = @import("workspace_index.zig");
const documents = @import("document_store.zig");
const resource_uid = @import("resource_uid.zig");
const Allocator = std.mem.Allocator;

pub fn filePath(arena: Allocator, text: []const u8) ![]const u8 {
    const uri = std.Uri.parse(text) catch return error.InvalidUri;
    if (!std.mem.eql(u8, uri.scheme, "file") or uri.query != null or uri.fragment != null) return error.InvalidUri;
    if (uri.host) |host| {
        const name = try host.toRawMaybeAlloc(arena);
        if (name.len != 0 and !std.mem.eql(u8, name, "localhost")) return error.InvalidUri;
    }
    var path = try uri.path.toRawMaybeAlloc(arena);
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidUri;
    if (builtin.os.tag == .windows and path.len >= 3 and path[0] == '/' and path[2] == ':') path = path[1..];
    if (!std.fs.path.isAbsolute(path)) return error.InvalidUri;
    var components = std.mem.tokenizeAny(u8, path, "/\\");
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return error.InvalidUri;
    }
    return path;
}

pub fn fileUri(allocator: Allocator, path: []const u8) ![]u8 {
    const normalized = try allocator.dupe(u8, path);
    defer allocator.free(normalized);
    for (normalized) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    const uri_path = if (std.mem.startsWith(u8, normalized, "/")) try allocator.dupe(u8, normalized) else try allocator.print("/{s}", .{normalized});
    defer allocator.free(uri_path);
    const uri: std.Uri = .{ .scheme = "file", .host = .{ .raw = "" }, .path = .{ .raw = uri_path } };
    return allocator.print("{f}", .{uri});
}

pub fn relativeScript(arena: Allocator, root_uri: []const u8, uri: []const u8) ![]const u8 {
    return relativeIndexedFile(arena, root_uri, uri, ".gd");
}

pub fn relativeScene(arena: Allocator, root_uri: []const u8, uri: []const u8) ![]const u8 {
    const extension: []const u8 = if (std.mem.endsWith(u8, uri, ".scn")) ".scn" else if (std.mem.endsWith(u8, uri, ".escn")) ".escn" else ".tscn";
    return relativeIndexedFile(arena, root_uri, uri, extension);
}

pub fn relativeResource(arena: Allocator, root_uri: []const u8, uri: []const u8) ![]const u8 {
    const extension: ?[]const u8 = if (std.mem.endsWith(u8, uri, ".tres")) ".tres" else if (std.mem.endsWith(u8, uri, ".res")) ".res" else null;
    return relativeIndexedFile(arena, root_uri, uri, extension orelse return error.InvalidUri);
}

pub fn uidScriptUri(arena: Allocator, root_uri: []const u8, uri: []const u8) ![]const u8 {
    const relative = try relativeIndexedFile(arena, root_uri, uri, ".gd.uid");
    const root = try filePath(arena, root_uri);
    return fileUri(arena, try std.fs.path.join(arena, &.{ root, relative[0 .. relative.len - 4] }));
}

fn relativeIndexedFile(arena: Allocator, root_uri: []const u8, uri: []const u8, extension: []const u8) ![]const u8 {
    const root = std.mem.trimEnd(u8, try filePath(arena, root_uri), "/");
    const path = try filePath(arena, uri);
    if (path.len <= root.len or path[root.len] != '/' or !std.mem.endsWith(u8, path, extension)) return error.InvalidUri;
    const prefix = path[0..root.len];
    const inside = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(prefix, root) else std.mem.eql(u8, prefix, root);
    const relative = path[root.len + 1 ..];
    if (!inside or std.mem.indexOfAny(u8, relative, "\\:") != null or relative.len == 0) return error.InvalidUri;
    var parts = std.mem.splitScalar(u8, relative, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.' or std.mem.eql(u8, part, "node_modules")) return error.InvalidUri;
        if (builtin.os.tag == .windows and (part[part.len - 1] == '.' or part[part.len - 1] == ' ')) return error.InvalidUri;
    }
    return relative;
}

fn openRootFile(io: std.Io, root: []const u8, relative: []const u8) !std.Io.File {
    var dir = try std.Io.Dir.openDirAbsolute(io, root, .{});
    defer dir.close(io);
    var directories = std.mem.splitScalar(u8, relative, '/');
    var basename = directories.next().?;
    while (directories.next()) |next| {
        const child = try dir.openDir(io, basename, .{ .follow_symlinks = false });
        dir.close(io);
        dir = child;
        basename = next;
    }
    return dir.openFile(io, basename, .{ .follow_symlinks = false });
}

/// Reads a contained file to its end. The read budget is the size the file
/// reported, so memory grows with the file instead of stopping at a fixed
/// ceiling; a file that grows between the stat and the read is rejected
/// rather than silently truncated.
fn readContainedFile(io: std.Io, file: std.Io.File, allocator: Allocator, buffer: []u8) ![]u8 {
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.InvalidFile;
    var reader = file.reader(io, buffer);
    return reader.interface.allocRemaining(allocator, .limited64(stat.size));
}

pub fn resourcePath(arena: Allocator, root_uri: []const u8, document_uri: []const u8, literal: []const u8) ![]const u8 {
    const root = try filePath(arena, root_uri);
    const resource = std.mem.startsWith(u8, literal, "res://");
    const relative = if (resource) literal[6..] else literal;
    if (relative.len == 0 or std.fs.path.isAbsolute(relative) or std.mem.indexOfAny(u8, relative, ":\\\r\n\x00") != null) return error.InvalidUri;
    const base = if (resource) root else std.fs.path.dirname(try filePath(arena, document_uri)) orelse return error.InvalidUri;
    const absolute = try std.fs.path.resolve(arena, &.{ base, relative });
    for (absolute) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    const normalized_root = try std.fs.path.resolve(arena, &.{root});
    for (normalized_root) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    const boundary = std.mem.trimEnd(u8, normalized_root, "/");
    if (absolute.len <= boundary.len or absolute[boundary.len] != '/') return error.InvalidUri;
    const prefix = absolute[0..boundary.len];
    const inside = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(prefix, boundary) else std.mem.eql(u8, prefix, boundary);
    if (!inside) return error.InvalidUri;
    return absolute[boundary.len + 1 ..];
}

pub fn resourceUri(io: std.Io, arena: Allocator, root_uri: []const u8, document_uri: []const u8, literal: []const u8) ![]const u8 {
    const relative = try resourcePath(arena, root_uri, document_uri, literal);
    const root = try filePath(arena, root_uri);
    const file = try openRootFile(io, root, relative);
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidFile;
    return fileUri(arena, try std.fs.path.join(arena, &.{ root, relative }));
}

/// Like `resourceUri`, for a document-link literal. Matches each generation's
/// `update_document_links`: a `res://` path is relative to the project root,
/// Godot 4 simplifies a relative path against the document's directory first,
/// and Godot 3 uses a relative path as written unless it names no existing
/// file, in which case it retries it under the document's directory. Every
/// candidate must stay inside the project root.
pub fn linkedResourceUri(io: std.Io, arena: Allocator, root_uri: []const u8, document_uri: []const u8, literal: []const u8, godot3: bool) ![]const u8 {
    if (std.mem.startsWith(u8, literal, "res://")) return resourceUri(io, arena, root_uri, document_uri, literal);
    const base = std.fs.path.dirname(try filePath(arena, document_uri)) orelse return error.InvalidUri;
    if (godot3) if (try existingResourcePath(io, arena, root_uri, literal)) |absolute| return fileUri(arena, absolute);
    // Godot 4 simplifies the joined path; Godot 3's fallback is the same join.
    const candidate = try std.fs.path.resolve(arena, &.{ base, literal });
    const relative = try projectRelative(arena, root_uri, candidate);
    return resourceUri(io, arena, root_uri, document_uri, try std.fmt.allocPrint(arena, "res://{s}", .{relative}));
}

/// Returns the absolute path of `literal` when it names an existing file
/// directly inside the project root, matching Godot 3's first lookup.
fn existingResourcePath(io: std.Io, arena: Allocator, root_uri: []const u8, literal: []const u8) !?[]const u8 {
    if (literal.len == 0 or std.fs.path.isAbsolute(literal) or std.mem.indexOfAny(u8, literal, ":\\\r\n\x00") != null) return null;
    const root = try filePath(arena, root_uri);
    const absolute = try std.fs.path.resolve(arena, &.{ root, literal });
    _ = projectRelative(arena, root_uri, absolute) catch return null;
    const file = openRootFile(io, root, literal) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.BadPathName => return null,
        else => return err,
    };
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return null;
    return absolute;
}

fn projectRelative(arena: Allocator, root_uri: []const u8, absolute: []const u8) ![]const u8 {
    const normalized = try arena.dupe(u8, absolute);
    for (normalized) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    const root = std.mem.trimEnd(u8, try filePath(arena, root_uri), "/");
    if (normalized.len <= root.len + 1 or normalized[root.len] != '/') return error.InvalidUri;
    const prefix = normalized[0..root.len];
    const inside = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(prefix, root) else std.mem.eql(u8, prefix, root);
    if (!inside) return error.InvalidUri;
    return normalized[root.len + 1 ..];
}

pub fn existingResourceUri(io: std.Io, arena: Allocator, root_uri: []const u8, uri: []const u8) ![]const u8 {
    const relative = try relativeIndexedFile(arena, root_uri, uri, "");
    const root = try filePath(arena, root_uri);
    const file = try openRootFile(io, root, relative);
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidFile;
    return fileUri(arena, try std.fs.path.join(arena, &.{ root, relative }));
}

pub fn loadScriptUid(io: std.Io, allocator: Allocator, root_uri: []const u8, uri: []const u8, index: *workspaces.Store) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const relative = try relativeScript(arena.allocator(), root_uri, uri);
    const root = try filePath(arena.allocator(), root_uri);
    const script = try openRootFile(io, root, relative);
    defer script.close(io);
    if ((try script.stat(io)).kind != .file) return error.InvalidFile;
    const file = openRootFile(io, root, try arena.allocator().print("{s}.uid", .{relative})) catch |err| switch (err) {
        error.FileNotFound => return index.setResourceUid(uri, null),
        else => return err,
    };
    defer file.close(io);
    var buffer: [256]u8 = undefined;
    const bytes = try readContainedFile(io, file, arena.allocator(), &buffer);
    const line = bytes[0 .. std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len];
    try index.setResourceUid(uri, resource_uid.parse(std.mem.trimEnd(u8, line, "\r")));
}

pub fn load(io: std.Io, allocator: Allocator, root_uri: []const u8, uri: []const u8, index: *workspaces.Store) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const relative = try relativeScript(arena.allocator(), root_uri, uri);
    const root = try filePath(arena.allocator(), root_uri);
    const file = try openRootFile(io, root, relative);
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    const bytes = try readContainedFile(io, file, arena.allocator(), &buffer);
    const source = try std.unicode.utf8ToUtf16LeAlloc(arena.allocator(), bytes);
    try index.put(index.revision + 1, uri, source);
}

pub fn loadScene(io: std.Io, allocator: Allocator, root_uri: []const u8, uri: []const u8, index: *workspaces.Store) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const relative = try relativeScene(arena.allocator(), root_uri, uri);
    const root = try filePath(arena.allocator(), root_uri);
    const file = try openRootFile(io, root, relative);
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    const bytes = try readContainedFile(io, file, arena.allocator(), &buffer);
    if (std.mem.endsWith(u8, uri, ".scn")) {
        try index.setSceneBinary(uri, bytes);
    } else {
        try index.setScene(uri, bytes);
    }
}

pub fn loadResource(io: std.Io, allocator: Allocator, root_uri: []const u8, uri: []const u8, index: *workspaces.Store) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const relative = try relativeResource(arena.allocator(), root_uri, uri);
    const root = try filePath(arena.allocator(), root_uri);
    const file = try openRootFile(io, root, relative);
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    const bytes = try readContainedFile(io, file, arena.allocator(), &buffer);
    const info = if (std.mem.endsWith(u8, uri, ".res"))
        try @import("scene_binary.zig").readResourceHeader(arena.allocator(), bytes)
    else
        try @import("scene_metadata.zig").readResourceHeader(arena.allocator(), bytes);
    try index.setResource(uri, info);
}

pub fn isProjectFile(arena: Allocator, root_uri: []const u8, uri: []const u8) !bool {
    const root = try filePath(arena, root_uri);
    const path = try filePath(arena, uri);
    const expected = try std.fs.path.join(arena, &.{ root, "project.godot" });
    for (expected) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    return if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(path, expected) else std.mem.eql(u8, path, expected);
}

pub fn loadProject(io: std.Io, allocator: Allocator, root_uri: []const u8, index: *workspaces.Store) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const root = try filePath(arena.allocator(), root_uri);
    const file = openRootFile(io, root, "project.godot") catch |err| switch (err) {
        error.FileNotFound => return index.setProject(""),
        else => return err,
    };
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    const bytes = try readContainedFile(io, file, arena.allocator(), &buffer);
    try index.setProject(bytes);
}

pub const ScanResult = struct { indexed: usize = 0, skipped: usize = 0 };

pub fn scan(io: std.Io, allocator: Allocator, root_uri: []const u8, index: *workspaces.Store, opened: *documents.Store, mirrored_scripts: bool) !ScanResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var result: ScanResult = .{};
    loadProject(io, allocator, root_uri, index) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        result.skipped += 1;
    };
    const path = try filePath(arena.allocator(), root_uri);
    var root = try std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    defer root.close(io);
    var walker = try root.walkSelectively(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (entry.basename.len > 0 and entry.basename[0] == '.') continue;
            if (std.mem.eql(u8, entry.basename, "node_modules")) continue;
            if (hasGdIgnore(io, path, entry.path)) continue;
            walker.enter(io, entry) catch {
                result.skipped += 1;
            };
        } else if (entry.kind == .file and (std.mem.endsWith(u8, entry.basename, ".gd") or @import("scene_metadata.zig").isScenePath(entry.basename) or @import("scene_metadata.zig").isResourcePath(entry.basename))) {
            const absolute = try std.fs.path.join(allocator, &.{ path, entry.path });
            defer allocator.free(absolute);
            const uri = try fileUri(allocator, absolute);
            defer allocator.free(uri);
            if (@import("scene_metadata.zig").isScenePath(entry.basename)) {
                loadScene(io, allocator, root_uri, uri, index) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    result.skipped += 1;
                };
                continue;
            }
            if (@import("scene_metadata.zig").isResourcePath(entry.basename)) {
                loadResource(io, allocator, root_uri, uri, index) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    result.skipped += 1;
                };
                continue;
            }
            loadScriptUid(io, allocator, root_uri, uri, index) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                index.removeResourceUid(uri);
                result.skipped += 1;
            };
            if (mirrored_scripts or opened.documents.contains(uri)) continue;
            load(io, allocator, root_uri, uri, index) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                result.skipped += 1;
                continue;
            };
            result.indexed += 1;
        }
    }
    return result;
}

fn hasGdIgnore(io: std.Io, root: []const u8, relative: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, root, .{}) catch return false;
    defer dir.close(io);
    var directories = std.mem.splitScalar(u8, relative, '/');
    while (directories.next()) |component| {
        const child = dir.openDir(io, component, .{ .follow_symlinks = false }) catch return false;
        dir.close(io);
        dir = child;
    }
    const file = dir.openFile(io, ".gdignore", .{ .follow_symlinks = false }) catch return false;
    file.close(io);
    return true;
}

test "file URI conversion preserves Unicode spaces and Windows drive separators" {
    const path = if (builtin.os.tag == .windows) "E:\\工作 区\\a.gd" else "/工作 区/a.gd";
    const uri = try fileUri(std.testing.allocator, path);
    defer std.testing.allocator.free(uri);
    try std.testing.expect(std.mem.startsWith(u8, uri, "file:///"));
    try std.testing.expect(std.mem.indexOf(u8, uri, "%20") != null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const decoded = try filePath(arena.allocator(), uri);
    const normalized = try arena.allocator().dupe(u8, path);
    for (normalized) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    try std.testing.expectEqualStrings(normalized, decoded);
    try std.testing.expectError(error.InvalidUri, filePath(arena.allocator(), "https://example.com/a.gd"));
}

test "workspace file refresh enforces root boundaries after URI decoding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = if (builtin.os.tag == .windows) "file:///E:/project" else "file:///project";
    const valid = try allocator.print("{s}/scripts/actor%20one.gd", .{root});
    try std.testing.expectEqualStrings("scripts/actor one.gd", try relativeScript(allocator, root, valid));
    for ([_][]const u8{
        "-other/actor.gd",  "/../secret.gd",          "/%2e%2e/secret.gd",  "/scripts%2f..%2fsecret.gd",
        "/.godot/cache.gd", "/node_modules/addon.gd", "/actor.gd?query",    "/actor.gd#fragment",
        "/scene.tscn",      "/scripts%5csecret.gd",   "/scripts//actor.gd", "/nul%00.gd",
    }) |suffix| {
        const invalid = try allocator.print("{s}{s}", .{ root, suffix });
        try std.testing.expectError(error.InvalidUri, relativeScript(allocator, root, invalid));
    }
}

test "scene URI scan enforces root boundaries and excludes hidden paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = if (builtin.os.tag == .windows) "file:///E:/project" else "file:///project";
    try std.testing.expectEqualStrings("scenes/main.tscn", try relativeScene(allocator, root, try allocator.print("{s}/scenes/main.tscn", .{root})));
    // Godot 3 exports text scenes as `.escn`; it is indexed like `.tscn`.
    try std.testing.expectEqualStrings("scenes/exported.escn", try relativeScene(allocator, root, try allocator.print("{s}/scenes/exported.escn", .{root})));
    for ([_][]const u8{ "/../escape.tscn", "/.godot/cache.tscn", "/scenes%2f..%2fescape.tscn", "/main.tscn.bak" }) |suffix| {
        try std.testing.expectError(error.InvalidUri, relativeScene(allocator, root, try allocator.print("{s}{s}", .{ root, suffix })));
    }
}

test "workspace scan indexes escn text scenes as scenes" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "scenes");
    try tmp.dir.writeFile(io, .{ .sub_path = "scenes/actor.gd", .data = "extends Node\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "scenes/main.escn", .data =
        "[gd_scene format=2]\n" ++
        "[ext_resource type=\"Script\" path=\"res://scenes/actor.gd\" id=1]\n" ++
        "[node name=\"Root\" type=\"Node\"]\n" ++
        "script = ExtResource(1)\n" });
    const absolute = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(absolute);
    var root_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer root_arena.deinit();
    const root = try fileUri(root_arena.allocator(), absolute);
    var index = @import("workspace_index.zig").Store.init(std.testing.allocator);
    defer index.deinit();
    try index.setRoot(root);
    var opened = documents.Store.init(std.testing.allocator);
    defer opened.deinit();
    _ = try scan(io, std.testing.allocator, root, &index, &opened, false);
    var scene_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scene_arena.deinit();
    const scene_uri = try root_arena.allocator().print("{s}/scenes/main.escn", .{root});
    try std.testing.expect(index.scenes.contains(scene_uri));
}

test "resource links resolve relative paths and res paths inside the project" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = if (builtin.os.tag == .windows) "file:///E:/project" else "file:///project";
    const document = try allocator.print("{s}/scripts/actor.gd", .{root});
    try std.testing.expectEqualStrings("art/sprite.png", try resourcePath(allocator, root, document, "../art/sprite.png"));
    try std.testing.expectEqualStrings("art/sprite.png", try resourcePath(allocator, root, document, "res://art/sprite.png"));
    for ([_][]const u8{ "../../escape.gd", "res://../escape.gd", "user://save.gd", "/outside.gd", "https://example.com/a.gd" }) |literal| {
        try std.testing.expectError(error.InvalidUri, resourcePath(allocator, root, document, literal));
    }
}

test "project metadata notifications only match the configured root file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = if (builtin.os.tag == .windows) "file:///E:/project" else "file:///project";
    try std.testing.expect(try isProjectFile(allocator, root, try allocator.print("{s}/project.godot", .{root})));
    try std.testing.expect(try isProjectFile(allocator, root, try allocator.print("{s}/%70roject.godot", .{root})));
    for ([_][]const u8{ "/nested/project.godot", "-other/project.godot", "/project.godot.bak" }) |suffix| {
        try std.testing.expect(!try isProjectFile(allocator, root, try allocator.print("{s}{s}", .{ root, suffix })));
    }
}

test "document links match each generation's relative path lookup" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "scripts");
    try tmp.dir.createDirPath(io, "art");
    try tmp.dir.createDirPath(io, "shared");
    try tmp.dir.writeFile(io, .{ .sub_path = "root_only.png", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "scripts/local.png", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "art/sprite.png", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/both.png", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "scripts/both.png", .data = "" });
    const absolute = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(absolute);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try fileUri(allocator, absolute);
    const document = try allocator.print("{s}/scripts/actor.gd", .{root});

    // Both generations resolve `res://` against the project root.
    const resource = try allocator.print("{s}/art/sprite.png", .{root});
    try std.testing.expectEqualStrings(resource, try linkedResourceUri(io, allocator, root, document, "res://art/sprite.png", true));
    try std.testing.expectEqualStrings(resource, try linkedResourceUri(io, allocator, root, document, "res://art/sprite.png", false));

    // Godot 3 prefers a root-relative match, then falls back to the script directory.
    const root_only = try allocator.print("{s}/root_only.png", .{root});
    try std.testing.expectEqualStrings(root_only, try linkedResourceUri(io, allocator, root, document, "root_only.png", true));
    const local = try allocator.print("{s}/scripts/local.png", .{root});
    try std.testing.expectEqualStrings(local, try linkedResourceUri(io, allocator, root, document, "local.png", true));
    const script_both = try allocator.print("{s}/scripts/both.png", .{root});
    try std.testing.expectEqualStrings(script_both, try linkedResourceUri(io, allocator, root, document, "both.png", true));

    // Godot 4 joins the directory first, so the script-local file wins and `..` is simplified.
    try std.testing.expectEqualStrings(script_both, try linkedResourceUri(io, allocator, root, document, "both.png", false));
    try std.testing.expectEqualStrings(resource, try linkedResourceUri(io, allocator, root, document, "../art/sprite.png", false));
    try std.testing.expectEqualStrings(resource, try linkedResourceUri(io, allocator, root, document, "./../art/./sprite.png", false));

    // Missing files and paths escaping the project produce no link.
    try std.testing.expectError(error.FileNotFound, linkedResourceUri(io, allocator, root, document, "missing.png", true));
    try std.testing.expectError(error.FileNotFound, linkedResourceUri(io, allocator, root, document, "missing.png", false));
    try std.testing.expectError(error.InvalidUri, linkedResourceUri(io, allocator, root, document, "../../escape.png", false));
}

test "contained file loading grows with the file instead of a fixed byte ceiling" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const absolute = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(absolute);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try fileUri(allocator, absolute);

    // One byte past the old 16 MiB script ceiling stays indexable.
    const large = try allocator.alloc(u8, 16 * 1024 * 1024 + 1);
    @memset(large, 'a');
    large[large.len - 1] = '\n';
    try tmp.dir.writeFile(io, .{ .sub_path = "large.gd", .data = large });
    var index = workspaces.Store.init(std.testing.allocator);
    defer index.deinit();
    try index.setRoot(root);
    try load(io, std.testing.allocator, root, try allocator.print("{s}/large.gd", .{root}), &index);
    try std.testing.expectEqual(@as(u64, 1), index.revision);

    // Project settings are no longer capped at 4 MiB either.
    const project = try allocator.alloc(u8, 4 * 1024 * 1024 + 1);
    @memset(project, ';');
    project[project.len - 1] = '\n';
    try tmp.dir.writeFile(io, .{ .sub_path = "project.godot", .data = project });
    try loadProject(io, std.testing.allocator, root, &index);

    // The `.uid` sidecar is no longer capped at its old 4 KiB read either.
    const uid = try allocator.alloc(u8, 8192);
    @memset(uid, 'a');
    uid[0..6].* = "uid://".*;
    uid[uid.len - 1] = '\n';
    try tmp.dir.writeFile(io, .{ .sub_path = "sidecar.gd.uid", .data = uid });
    try tmp.dir.writeFile(io, .{ .sub_path = "sidecar.gd", .data = "extends Node\n" });
    try loadScriptUid(io, std.testing.allocator, root, try allocator.print("{s}/sidecar.gd", .{root}), &index);
}
