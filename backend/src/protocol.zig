//! Content-Length framing and JSON-RPC 2.0 dispatch for the analysis sidecar.
//!
//! Frame boundaries are the only synchronisation point. Once a request body
//! has been read the connection can continue after a malformed body, because
//! the next frame starts at a known byte. Framing errors are different: the
//! rest of the stream cannot be located, so the server reports one error and
//! exits.

const std = @import("std");
const Allocator = std.mem.Allocator;

const lexer = @import("lexer.zig");
const metrics = @import("metrics.zig");
const parser = @import("parser.zig");
const symbols = @import("symbol_index.zig");
const documents = @import("document_store.zig");
const workspaces = @import("workspace_index.zig");
const lsp = @import("lsp.zig");
const workspace_io = @import("workspace_io.zig");

const reference_engine = @import("references.zig");
const rename_engine = @import("rename.zig");
pub const backend_version = "0.3.0";
pub const zig_version = "0.17.0";
pub const protocol_version: i64 = 1;

const symbol_method_prefix = "symbols/";

pub const max_body_bytes: usize = 16 * 1024 * 1024;
pub const max_header_bytes: usize = 8 * 1024;

pub const FrameError = error{
    TruncatedHeader,
    HeaderTooLong,
    MalformedHeader,
    MissingContentLength,
    InvalidContentLength,
    ConflictingContentLength,
    BodyTooLarge,
    TruncatedBody,
    ReadFailed,
    OutOfMemory,
};

const HeaderReadError = error{ TruncatedHeader, HeaderTooLong, ReadFailed };

/// Errors from building a response in memory. The allocating JSON writer
/// reports allocation failure as `WriteFailed`, so callers map that name onto
/// `OutOfMemory` at the public boundary instead of exposing a writer detail.
pub const BuilderError = std.json.Stringify.Error || Allocator.Error;

fn mapBuilderError(err: BuilderError) Allocator.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WriteFailed => error.OutOfMemory,
    };
}

/// Reads one header line without its LF terminator. A trailing CR is removed.
/// Returns null when the stream ends cleanly before the first byte.
fn readHeaderLine(reader: *std.Io.Reader, buffer: []u8) HeaderReadError!?[]const u8 {
    var length: usize = 0;
    while (true) {
        const byte = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => {
                if (length == 0) return null;
                return error.TruncatedHeader;
            },
            error.ReadFailed => return error.ReadFailed,
        };
        if (byte == '\n') break;
        if (length == buffer.len) return error.HeaderTooLong;
        buffer[length] = byte;
        length += 1;
    }
    if (length > 0 and buffer[length - 1] == '\r') length -= 1;
    return buffer[0..length];
}

fn trimAsciiOws(value: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = value.len;
    while (start < end and (value[start] == ' ' or value[start] == '\t')) start += 1;
    while (end > start and (value[end - 1] == ' ' or value[end - 1] == '\t')) end -= 1;
    return value[start..end];
}

fn parseContentLength(value: []const u8) FrameError!usize {
    const trimmed = trimAsciiOws(value);
    if (trimmed.len == 0) return error.InvalidContentLength;
    var result: usize = 0;
    for (trimmed) |byte| {
        if (byte < '0' or byte > '9') return error.InvalidContentLength;
        result = std.math.mul(usize, result, 10) catch return error.InvalidContentLength;
        result = std.math.add(usize, result, byte - '0') catch return error.InvalidContentLength;
    }
    return result;
}

fn eqlIgnoreCase(left: []const u8, right: []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| {
        const lower_a = if (a >= 'A' and a <= 'Z') a + 32 else a;
        const lower_b = if (b >= 'A' and b <= 'Z') b + 32 else b;
        if (lower_a != lower_b) return false;
    }
    return true;
}

/// Reads the next framed body. Returns null on a clean EOF at a frame boundary.
/// The caller owns the returned slice.
pub fn readFrame(reader: *std.Io.Reader, allocator: Allocator) FrameError!?[]u8 {
    var header_buffer: [max_header_bytes]u8 = undefined;
    var header_bytes: usize = 0;
    var content_length: ?usize = null;
    var saw_header = false;

    while (true) {
        const line = (try readHeaderLine(reader, &header_buffer)) orelse {
            if (!saw_header) return null;
            return error.TruncatedHeader;
        };
        saw_header = true;

        header_bytes += line.len + 2;
        if (header_bytes > max_header_bytes) return error.HeaderTooLong;

        if (line.len == 0) break;

        const colon = std.mem.findScalar(u8, line, ':') orelse return error.MalformedHeader;
        const name = line[0..colon];
        const value = line[colon + 1 ..];
        if (eqlIgnoreCase(name, "content-length")) {
            const parsed = try parseContentLength(value);
            if (content_length) |previous| {
                if (previous != parsed) return error.ConflictingContentLength;
            }
            content_length = parsed;
        }
    }

    const body_length = content_length orelse return error.MissingContentLength;
    if (body_length > max_body_bytes) return error.BodyTooLarge;

    const body = allocator.alloc(u8, body_length) catch return error.OutOfMemory;
    errdefer allocator.free(body);
    reader.readSliceAll(body) catch |err| switch (err) {
        error.EndOfStream => return error.TruncatedBody,
        error.ReadFailed => return error.ReadFailed,
    };
    return body;
}

pub fn writeFrame(writer: *std.Io.Writer, body: []const u8) std.Io.Writer.Error!void {
    try writer.print("Content-Length: {d}\r\n\r\n", .{body.len});
    try writer.writeAll(body);
    try writer.flush();
}

pub const RequestId = union(enum) {
    null,
    string: []const u8,
    number: []const u8,
};

pub const Result = struct {
    /// Owned response or notification body.
    response: ?[]u8,
    client_request: ?[]u8 = null,
    shutdown: bool = false,
    exit: bool = false,
};

fn applyLspChanges(arena: Allocator, source: []const u16, changes: std.json.Array) Allocator.Error!?[]u16 {
    var current: std.ArrayList(u16) = .empty;
    try current.appendSlice(arena, source);
    for (changes.items) |change_value| {
        const change = switch (change_value) {
            .object => |value| value,
            else => return null,
        };
        const text = readStringField(change, "text") orelse return null;
        const replacement = std.unicode.utf8ToUtf16LeAlloc(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => return null,
        };
        const range_value = change.get("range") orelse {
            current.clearRetainingCapacity();
            try current.appendSlice(arena, replacement);
            continue;
        };
        const range = switch (range_value) {
            .object => |value| value,
            else => return null,
        };
        const start = lsp.positionFromValue(range.get("start") orelse return null) orelse return null;
        const end = lsp.positionFromValue(range.get("end") orelse return null) orelse return null;
        const start_offset = lsp.offsetAt(current.items, start.line, start.character) orelse return null;
        const end_offset = lsp.offsetAt(current.items, end.line, end.character) orelse return null;
        if (start_offset > end_offset) return null;
        var edited: std.ArrayList(u16) = .empty;
        try edited.appendSlice(arena, current.items[0..start_offset]);
        try edited.appendSlice(arena, replacement);
        try edited.appendSlice(arena, current.items[end_offset..]);
        current = edited;
    }
    return try current.toOwnedSlice(arena);
}

fn syncWorkspaceDocument(document_store: *documents.Store, workspace_store: ?*workspaces.Store, uri: []const u8) void {
    const workspace = workspace_store orelse return;
    const document = document_store.documents.getPtr(uri) orelse return;
    const revision = workspace.revision + 1;
    workspace.put(revision, uri, document.source) catch {
        workspace.remove(revision, uri) catch {};
    };
}

fn handleLspNotification(
    arena: Allocator,
    method: []const u8,
    params_value: ?std.json.Value,
    document_store: ?*documents.Store,
    workspace_store: ?*workspaces.Store,
) ?[]const u8 {
    const active = document_store orelse return null;
    const params = switch (params_value orelse return null) {
        .object => |value| value,
        else => return null,
    };
    const text_document = readObjectField(params, "textDocument") orelse return null;
    const uri = readStringField(text_document, "uri") orelse return null;
    if (std.mem.indexOfScalar(u8, uri, '#') != null) return null;
    if (std.mem.eql(u8, method, "textDocument/didOpen")) {
        const version = lsp.documentVersion(text_document.get("version") orelse return null) orelse return null;
        const text = readStringField(text_document, "text") orelse return null;
        if (active.documents.contains(uri)) return null;
        const source = std.unicode.utf8ToUtf16LeAlloc(arena, text) catch return null;
        _ = active.put(uri, source, version) catch return null;
        syncWorkspaceDocument(active, workspace_store, uri);
        return uri;
    }
    if (std.mem.eql(u8, method, "textDocument/didChange")) {
        const version = lsp.documentVersion(text_document.get("version") orelse return null) orelse return null;
        const current = active.documents.getPtr(uri) orelse return null;
        if (version <= current.version) return null;
        const changes = readArrayField(params, "contentChanges") orelse return null;
        const source = applyLspChanges(arena, current.source, changes) catch return null;
        const updated = source orelse return null;
        _ = active.put(uri, updated, version) catch return null;
        syncWorkspaceDocument(active, workspace_store, uri);
        return uri;
    }
    if (std.mem.eql(u8, method, "textDocument/didClose")) {
        active.close(uri);
        if (workspace_store) |workspace| {
            workspace.remove(workspace.revision + 1, uri) catch {};
        }
        return uri;
    }
    if (std.mem.eql(u8, method, "textDocument/didSave")) return uri;
    return null;
}

fn refreshWorkspaceFile(io: std.Io, allocator: Allocator, arena: Allocator, root: []const u8, uri: []const u8, deleted: bool, workspace: *workspaces.Store, mirrored_scripts: bool) void {
    if (workspace_io.isProjectFile(arena, root, uri) catch false) {
        if (deleted) {
            workspace.setProject("") catch {};
        } else {
            workspace_io.loadProject(io, allocator, root, workspace) catch |err| {
                std.debug.print("neo-godot-backend: project metadata refresh failed: {s}\n", .{@errorName(err)});
            };
        }
        return;
    }
    if (workspace_io.uidScriptUri(arena, root, uri)) |script_uri| {
        if (deleted) {
            workspace.removeResourceUid(script_uri);
        } else {
            workspace_io.loadScriptUid(io, allocator, root, script_uri, workspace) catch {
                workspace.removeResourceUid(script_uri);
            };
        }
        return;
    } else |_| {}
    if (workspace_io.relativeScene(arena, root, uri)) |_| {
        if (!deleted) {
            if (workspace_io.loadScene(io, allocator, root, uri, workspace)) |_| return else |err| {
                std.debug.print("neo-godot-backend: scene metadata refresh failed: {s}\n", .{@errorName(err)});
            }
        }
        workspace.removeScene(uri);
        return;
    } else |_| {}
    if (workspace_io.relativeResource(arena, root, uri)) |_| {
        if (!deleted) {
            if (workspace_io.loadResource(io, allocator, root, uri, workspace)) |_| return else |_| {}
        }
        workspace.removeResource(uri);
        return;
    } else |_| {}
    _ = workspace_io.relativeScript(arena, root, uri) catch return;
    if (deleted) {
        workspace.removeResourceUid(uri);
    } else {
        workspace_io.loadScriptUid(io, allocator, root, uri, workspace) catch {
            workspace.removeResourceUid(uri);
        };
    }
    if (mirrored_scripts) return;
    if (!deleted) {
        if (workspace_io.load(io, allocator, root, uri, workspace)) |_| return else |_| {}
    }
    if (workspace.files.contains(uri)) workspace.remove(workspace.revision + 1, uri) catch {};
}

fn handleWorkspaceNotification(io: std.Io, allocator: Allocator, arena: Allocator, method: []const u8, params: std.json.ObjectMap, root: []const u8, active: *documents.Store, workspace: *workspaces.Store, mirrored_scripts: bool) void {
    const is_delete = std.mem.eql(u8, method, "workspace/didDeleteFiles");
    if (!is_delete and !std.mem.eql(u8, method, "workspace/didChangeWatchedFiles")) return;
    const events = readArrayField(params, if (is_delete) "files" else "changes") orelse return;
    for (events.items) |event| {
        if (event != .object) continue;
        const uri = readStringField(event.object, "uri") orelse continue;
        if (active.documents.contains(uri)) continue;
        const kind = if (is_delete) 3 else readUnsignedField(event.object, "type") orelse continue;
        if (kind >= 1 and kind <= 3) refreshWorkspaceFile(io, allocator, arena, root, uri, kind == 3, workspace, mirrored_scripts);
    }
}

fn writeId(stringify: *std.json.Stringify, id: RequestId) std.json.Stringify.Error!void {
    switch (id) {
        .null => try stringify.write(null),
        .string => |value| try stringify.write(value),
        .number => |value| {
            try stringify.beginWriteRaw();
            try stringify.writer.writeAll(value);
            stringify.endWriteRaw();
        },
    }
}

const ErrorCode = enum(i32) {
    parse = -32700,
    invalid_request = -32600,
    unknown_method = -32601,
    invalid_params = -32602,
    internal = -32603,
    request_cancelled = -32800,
    not_initialized = -32002,
};

fn errorMessage(code: ErrorCode) []const u8 {
    return switch (code) {
        .parse => "parse error",
        .invalid_request => "invalid request",
        .unknown_method => "unknown method",
        .invalid_params => "invalid params",
        .internal => "internal error",
        .request_cancelled => "request cancelled",
        .not_initialized => "server not initialized",
    };
}

fn buildError(allocator: Allocator, id: RequestId, code: ErrorCode, detail: []const u8) BuilderError![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try writeId(&stringify, id);
    try stringify.objectField("error");
    try stringify.beginObject();
    try stringify.objectField("code");
    try stringify.print("{d}", .{@backingInt(code)});
    try stringify.objectField("message");
    try stringify.write(errorMessage(code));
    try stringify.objectField("data");
    try stringify.beginObject();
    try stringify.objectField("detail");
    try stringify.write(detail);
    try stringify.endObject();
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

pub fn buildFramingError(allocator: Allocator, detail: []const u8) Allocator.Error![]u8 {
    return buildError(allocator, .null, .parse, detail) catch |err| mapBuilderError(err);
}

/// Reports an allocation failure that happened while handling a request. The
/// caller passes the id parsed before the failure so the client can match the
/// error to the pending request. Callers that only have the raw body use
/// `.null`, which the client treats as unattributed.
pub fn buildInternalError(allocator: Allocator, id: RequestId) Allocator.Error![]u8 {
    return buildError(allocator, id, .internal, "allocation failure") catch |err| mapBuilderError(err);
}

fn buildHealth(allocator: Allocator, id: RequestId, has_store: bool, has_metrics: bool, has_documents: bool, has_workspace: bool) BuilderError![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try writeId(&stringify, id);
    try stringify.objectField("result");
    try stringify.beginObject();
    try stringify.objectField("protocolVersion");
    try stringify.print("{d}", .{protocol_version});
    try stringify.objectField("backendVersion");
    try stringify.write(backend_version);
    try stringify.objectField("zigVersion");
    try stringify.write(zig_version);
    try stringify.objectField("capabilities");
    try stringify.beginArray();
    try stringify.write("lex");
    try stringify.write("parse");
    if (has_store) try stringify.write("symbols");
    if (has_metrics) try stringify.write("status");
    if (has_documents) try stringify.write("documents");
    if (has_documents) try stringify.write("declarations");
    if (has_documents) try stringify.write("references");
    if (has_workspace) try stringify.write("workspace");
    if (has_workspace and has_documents) try stringify.write("workspaceMetadata");
    if (has_documents) try stringify.write("highlights");
    if (has_documents) try stringify.write("definition");
    if (has_documents) try stringify.write("hover");
    if (has_documents) try stringify.write("signatureHelp");
    if (has_documents) try stringify.write("completion");
    if (has_documents) try stringify.write("rename");
    if (has_documents) try stringify.write("foldingRange");
    try stringify.endArray();
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

/// Self-report of the running sidecar: which modules are native, how many
/// requests each served, and the mean and peak latency measured with the
/// monotonic awake clock. The dashboard renders exactly these fields.
fn buildStatusResult(allocator: Allocator, id: RequestId, registry: *metrics.Registry) BuilderError![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("backendVersion");
    try stringify.write(backend_version);
    try stringify.objectField("zigVersion");
    try stringify.write(zig_version);
    try stringify.objectField("protocolVersion");
    try stringify.print("{d}", .{protocol_version});
    try stringify.objectField("uptimeMs");
    try stringify.print("{d}", .{registry.uptimeMilliseconds()});
    try stringify.objectField("scratch");
    try stringify.beginObject();
    try stringify.objectField("lastBytes");
    try stringify.print("{d}", .{registry.scratch_last});
    try stringify.objectField("peakBytes");
    try stringify.print("{d}", .{registry.scratch_peak});
    try stringify.endObject();
    try stringify.objectField("modules");
    try stringify.beginArray();
    for (metrics.Module.order) |module| {
        const counter = registry.counter(module);
        try stringify.beginObject();
        try stringify.objectField("name");
        try stringify.write(@tagName(module));
        try stringify.objectField("label");
        try stringify.write(module.label());
        try stringify.objectField("driver");
        try stringify.write(module.driver());
        try stringify.objectField("requests");
        try stringify.print("{d}", .{counter.requests});
        try stringify.objectField("meanMicros");
        try stringify.print("{d}", .{counter.meanMicros()});
        try stringify.objectField("maxMicros");
        try stringify.print("{d}", .{counter.max_ns / 1000});
        try stringify.endObject();
    }
    try stringify.endArray();
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

fn buildNullResult(allocator: Allocator, id: RequestId) BuilderError![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try writeId(&stringify, id);
    try stringify.objectField("result");
    try stringify.write(null);
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

const DecodedSource = struct {
    utf16le: []const u8,
    units: []const u16,
};

fn decodeSource(arena: Allocator, encoded: []const u8) !DecodedSource {
    const byte_length = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch return error.InvalidBase64;
    if (byte_length % 2 != 0) return error.OddByteCount;
    const bytes = try arena.alloc(u8, byte_length);
    std.base64.standard.Decoder.decode(bytes, encoded) catch return error.InvalidBase64;
    const unit_count = byte_length / 2;
    const units = try arena.alloc(u16, unit_count);
    for (0..unit_count) |index| {
        units[index] = std.mem.readInt(u16, bytes[index * 2 ..][0..2], .little);
    }
    return .{ .utf16le = bytes, .units = units };
}

fn buildLexResult(allocator: Allocator, id: RequestId, params: std.json.Value, arena: Allocator) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const encoded_value = object.get("sourceBase64") orelse
        return buildError(allocator, id, .invalid_params, "missing sourceBase64");
    const encoded = switch (encoded_value) {
        .string => |value| value,
        else => return buildError(allocator, id, .invalid_params, "sourceBase64 must be a string"),
    };
    const encoding_value = object.get("encoding") orelse
        return buildError(allocator, id, .invalid_params, "missing encoding");
    const encoding = switch (encoding_value) {
        .string => |value| value,
        else => return buildError(allocator, id, .invalid_params, "encoding must be a string"),
    };
    if (!std.mem.eql(u8, encoding, "utf16le")) {
        return buildError(allocator, id, .invalid_params, "unknown encoding");
    }

    const decoded = decodeSource(arena, encoded) catch |err| switch (err) {
        error.InvalidBase64 => return buildError(allocator, id, .invalid_params, "invalid base64"),
        error.OddByteCount => return buildError(allocator, id, .invalid_params, "odd byte count"),
        error.OutOfMemory => return error.OutOfMemory,
    };

    const tokens = try lexer.lex(arena, decoded.units);

    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try writeId(&stringify, id);
    try stringify.objectField("result");
    try stringify.beginObject();
    try stringify.objectField("tokens");
    try stringify.beginArray();
    for (tokens) |token| {
        const value = lexer.valueBytes(token, decoded.utf16le);
        const encoded_length = std.base64.standard.Encoder.calcSize(value.len);
        const value_buffer = try arena.alloc(u8, encoded_length);
        const encoded_value_bytes = std.base64.standard.Encoder.encode(value_buffer, value);
        try stringify.beginObject();
        try stringify.objectField("kind");
        try stringify.write(token.kind.name());
        try stringify.objectField("valueBase64");
        try stringify.write(encoded_value_bytes);
        try stringify.objectField("start");
        try stringify.print("{d}", .{token.start});
        try stringify.objectField("end");
        try stringify.print("{d}", .{token.end});
        try stringify.objectField("line");
        try stringify.print("{d}", .{token.line});
        try stringify.objectField("character");
        try stringify.print("{d}", .{token.character});
        try stringify.objectField("indent");
        try stringify.print("{d}", .{token.indent});
        try stringify.endObject();
    }
    try stringify.endArray();
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

/// String table for the `parse` response. AST string fields travel as indices
/// over the request's UTF-16 units, which keeps the payload lossless for lone
/// surrogates without repeating the source encoding rules in every field.
const StringTable = struct {
    allocator: Allocator,
    items: std.ArrayList([]const u16) = .empty,

    fn add(self: *StringTable, value: []const u16) BuilderError!usize {
        const index = self.items.items.len;
        try self.items.append(self.allocator, value);
        return index;
    }

    fn addMessage(self: *StringTable, message: []const u8) BuilderError!usize {
        if (message.len == 0) return self.add(&.{});
        const units = try self.allocator.alloc(u16, message.len);
        for (message, 0..) |byte, index| units[index] = byte;
        return self.add(units);
    }
};

fn writePosition(stringify: *std.json.Stringify, position: parser.Position) BuilderError!void {
    try stringify.beginObject();
    try stringify.objectField("offset");
    try stringify.print("{d}", .{position.offset});
    try stringify.objectField("line");
    try stringify.print("{d}", .{position.line});
    try stringify.objectField("character");
    try stringify.print("{d}", .{position.character});
    try stringify.endObject();
}

fn writeRange(stringify: *std.json.Stringify, range: parser.Range) BuilderError!void {
    try stringify.beginObject();
    try stringify.objectField("start");
    try writePosition(stringify, range.start);
    try stringify.objectField("end");
    try writePosition(stringify, range.end);
    try stringify.endObject();
}

fn writeIndex(stringify: *std.json.Stringify, index: usize) BuilderError!void {
    try stringify.print("{d}", .{index});
}

fn writeOptionalString(
    stringify: *std.json.Stringify,
    table: *StringTable,
    field: []const u8,
    value: ?[]const u16,
) BuilderError!void {
    try stringify.objectField(field);
    if (value) |text| {
        try writeIndex(stringify, try table.add(text));
    } else {
        try stringify.write(null);
    }
}

fn writeParameters(
    stringify: *std.json.Stringify,
    table: *StringTable,
    parameters: []const parser.Parameter,
) BuilderError!void {
    try stringify.beginArray();
    for (parameters) |parameter| {
        try stringify.beginObject();
        try writeOptionalString(stringify, table, "name", parameter.name);
        try writeOptionalString(stringify, table, "type", parameter.type_name);
        try writeOptionalString(stringify, table, "defaultValue", parameter.default_value);
        try stringify.objectField("range");
        try writeRange(stringify, parameter.range);
        try stringify.endObject();
    }
    try stringify.endArray();
}

fn writeDeclarations(
    stringify: *std.json.Stringify,
    table: *StringTable,
    declarations: []const parser.Declaration,
) BuilderError!void {
    const Frame = struct {
        declarations: []const parser.Declaration,
        index: usize = 0,
        closing_range: ?parser.Range = null,
    };
    var frames: std.ArrayList(Frame) = .empty;
    defer frames.deinit(table.allocator);
    try frames.append(table.allocator, .{ .declarations = declarations });
    try stringify.beginWriteRaw();
    try stringify.writer.writeAll("[");
    while (frames.items.len > 0) {
        const frame = &frames.items[frames.items.len - 1];
        if (frame.index == frame.declarations.len) {
            try stringify.writer.writeAll("]");
            if (frame.closing_range) |range| {
                try stringify.writer.writeAll(",\"range\":");
                var tail: std.json.Stringify = .{ .writer = stringify.writer };
                try writeRange(&tail, range);
                try stringify.writer.writeAll("}");
            }
            _ = frames.pop();
            continue;
        }
        if (frame.index > 0) try stringify.writer.writeAll(",");
        const declaration = frame.declarations[frame.index];
        frame.index += 1;
        var item: std.json.Stringify = .{ .writer = stringify.writer };
        try writeDeclaration(&item, table, declaration);
        if (declaration.kind == .class) {
            try stringify.writer.writeAll("[");
            try frames.append(table.allocator, .{
                .declarations = declaration.declarations,
                .closing_range = declaration.range,
            });
        }
    }
    stringify.endWriteRaw();
}

fn writeDeclaration(
    stringify: *std.json.Stringify,
    table: *StringTable,
    declaration: parser.Declaration,
) BuilderError!void {
    try stringify.beginObject();
    try stringify.objectField("kind");
    try stringify.write(declaration.kind.wireName());
    if (declaration.annotation_start_line) |line| {
        try stringify.objectField("annotationStartLine");
        try stringify.print("{d}", .{line});
    }
    switch (declaration.kind) {
        .script => {},
        .class => {
            try writeOptionalString(stringify, table, "name", declaration.name);
            try writeOptionalString(stringify, table, "extendsName", declaration.extends_name);
        },
        .class_name, .signal, .constant, .variable, .function => {
            try writeOptionalString(stringify, table, "name", declaration.name);
        },
        .extends => {
            try writeOptionalString(stringify, table, "name", declaration.name);
        },
        .enum_decl => {
            try writeOptionalString(stringify, table, "name", declaration.name);
            try stringify.objectField("members");
            try stringify.beginArray();
            for (declaration.members) |member| {
                try stringify.beginObject();
                try writeOptionalString(stringify, table, "name", member.name);
                try writeOptionalString(stringify, table, "value", member.value);
                try stringify.objectField("range");
                try writeRange(stringify, member.range);
                try stringify.endObject();
            }
            try stringify.endArray();
        },
    }
    if (declaration.kind != .extends) {
        try stringify.objectField("nameOffset");
        if (declaration.name_offset) |offset| {
            try stringify.print("{d}", .{offset});
        } else {
            try stringify.write(null);
        }
    }
    switch (declaration.kind) {
        .constant => {
            try writeOptionalString(stringify, table, "type", declaration.type_name);
            try writeOptionalString(stringify, table, "value", declaration.value);
        },
        .variable => {
            try writeOptionalString(stringify, table, "type", declaration.type_name);
            try writeOptionalString(stringify, table, "value", declaration.value);
            try stringify.objectField("static");
            try stringify.write(declaration.is_static);
        },
        .function => {
            try stringify.objectField("parameters");
            try writeParameters(stringify, table, declaration.parameters);
            try writeOptionalString(stringify, table, "returnType", declaration.return_type);
            try stringify.objectField("static");
            try stringify.write(declaration.is_static);
            try stringify.objectField("indent");
            try stringify.print("{d}", .{declaration.indent});
            try stringify.objectField("bodyRange");
            if (declaration.body_range) |body| {
                try writeRange(stringify, body);
            } else {
                try stringify.write(null);
            }
        },
        .signal => {
            try stringify.objectField("parameters");
            try writeParameters(stringify, table, declaration.parameters);
        },
        .class => {
            try stringify.objectField("declarations");
            try stringify.beginWriteRaw();
            return;
        },
        else => {},
    }
    try stringify.objectField("range");
    try writeRange(stringify, declaration.range);
    try stringify.endObject();
}

fn buildParseResult(allocator: Allocator, id: RequestId, params: std.json.Value, arena: Allocator) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const encoded_value = object.get("sourceBase64") orelse
        return buildError(allocator, id, .invalid_params, "missing sourceBase64");
    const encoded = switch (encoded_value) {
        .string => |value| value,
        else => return buildError(allocator, id, .invalid_params, "sourceBase64 must be a string"),
    };
    const encoding_value = object.get("encoding") orelse
        return buildError(allocator, id, .invalid_params, "missing encoding");
    const encoding = switch (encoding_value) {
        .string => |value| value,
        else => return buildError(allocator, id, .invalid_params, "encoding must be a string"),
    };
    if (!std.mem.eql(u8, encoding, "utf16le")) {
        return buildError(allocator, id, .invalid_params, "unknown encoding");
    }

    const decoded = decodeSource(arena, encoded) catch |err| switch (err) {
        error.InvalidBase64 => return buildError(allocator, id, .invalid_params, "invalid base64"),
        error.OddByteCount => return buildError(allocator, id, .invalid_params, "odd byte count"),
        error.OutOfMemory => return error.OutOfMemory,
    };

    const parsed = parser.parse(arena, decoded.units) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NestingTooDeep => return buildError(
            allocator,
            id,
            .invalid_params,
            "class nesting exceeds the parser limit",
        ),
    };

    var table = StringTable{ .allocator = arena };
    defer table.items.deinit(arena);

    // The AST is serialised first so every string index is known before the
    // table is written. Diagnostics intern their messages in the same pass.
    var ast_allocating: std.Io.Writer.Allocating = .init(arena);
    defer ast_allocating.deinit();
    var ast_stringify: std.json.Stringify = .{ .writer = &ast_allocating.writer };
    try writeAST(&ast_stringify, &table, parsed);
    const diagnostic_base = table.items.items.len;
    for (parsed.diagnostics) |diagnostic| _ = try table.addMessage(diagnostic.message);

    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };

    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try writeId(&stringify, id);
    try stringify.objectField("result");
    try stringify.beginObject();
    try stringify.objectField("strings");
    try stringify.beginArray();
    for (table.items.items) |entry| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(arena);
        try bytes.ensureTotalCapacity(arena, entry.len * 2);
        for (entry) |unit| {
            try bytes.append(arena, @truncate(unit));
            try bytes.append(arena, @truncate(unit >> 8));
        }
        const encoded_length = std.base64.standard.Encoder.calcSize(bytes.items.len);
        const value_buffer = try arena.alloc(u8, encoded_length);
        try stringify.write(std.base64.standard.Encoder.encode(value_buffer, bytes.items));
    }
    try stringify.endArray();
    try stringify.objectField("ast");
    try stringify.beginWriteRaw();
    try stringify.writer.writeAll(ast_allocating.written());
    stringify.endWriteRaw();
    try stringify.objectField("diagnostics");
    try stringify.beginArray();
    for (parsed.diagnostics, 0..) |diagnostic, index| {
        try stringify.beginObject();
        try stringify.objectField("message");
        try writeIndex(&stringify, diagnostic_base + index);
        try stringify.objectField("severity");
        try stringify.write("error");
        try stringify.objectField("range");
        try writeRange(&stringify, diagnostic.range);
        try stringify.endObject();
    }
    try stringify.endArray();
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

fn writeAST(stringify: *std.json.Stringify, table: *StringTable, parsed: parser.ParseResult) BuilderError!void {
    try stringify.beginObject();
    try stringify.objectField("kind");
    try stringify.write("script");
    try stringify.objectField("range");
    try writeRange(stringify, parsed.script.range);
    try stringify.objectField("declarations");
    try writeDeclarations(stringify, table, parsed.script.declarations);
    try stringify.endObject();
}

const ParsedId = union(enum) { missing: void, invalid: void, present: RequestId };

fn writeEnvelopeStart(stringify: *std.json.Stringify, id: RequestId) BuilderError!void {
    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try writeId(stringify, id);
    try stringify.objectField("result");
}

fn readObjectField(object: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .object => |map| map,
        else => null,
    };
}

fn readArrayField(object: std.json.ObjectMap, key: []const u8) ?std.json.Array {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .array => |list| list,
        else => null,
    };
}

fn readStringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

/// Reads a non-negative integer that arrived either as a parsed integer or as a
/// number string, because the body parser disables number parsing.
fn readUnsignedField(object: std.json.ObjectMap, key: []const u8) ?u64 {
    const value = object.get(key) orelse return null;
    const digits = switch (value) {
        .integer => |number| return if (number >= 0) @intCast(number) else null,
        .number_string => |text| text,
        else => return null,
    };
    if (digits.len == 0) return null;
    var result: u64 = 0;
    for (digits) |byte| {
        if (byte < '0' or byte > '9') return null;
        result = std.math.mul(u64, result, 10) catch return null;
        result = std.math.add(u64, result, byte - '0') catch return null;
    }
    return result;
}

fn readRevision(object: std.json.ObjectMap) ?i64 {
    const value = readUnsignedField(object, "revision") orelse return null;
    return std.math.cast(i64, value);
}

fn buildRevisionResult(allocator: Allocator, id: RequestId, revision: i64) BuilderError![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("revision");
    try stringify.print("{d}", .{revision});
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

const IngestParseError = error{ InvalidParams, OutOfMemory };

fn buildDigestResult(allocator: Allocator, id: RequestId, digest: symbols.Digest) BuilderError![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("revision");
    try stringify.print("{d}", .{digest.revision});
    try stringify.objectField("files");
    try stringify.print("{d}", .{digest.files});
    try stringify.objectField("symbols");
    try stringify.print("{d}", .{digest.symbols});
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

const IngestParams = struct {
    revision: i64,
    files: []symbols.FileInput,
};

fn parseSymbolInput(value: std.json.Value) IngestParseError!symbols.SymbolInput {
    const object = switch (value) {
        .object => |map| map,
        else => return error.InvalidParams,
    };
    const name = readStringField(object, "name") orelse return error.InvalidParams;
    const start = readUnsignedField(object, "start") orelse return error.InvalidParams;
    const end = readUnsignedField(object, "end") orelse return error.InvalidParams;
    if (end < start) return error.InvalidParams;
    return .{ .name = name, .start = start, .end = end };
}

fn parseIngestParams(arena: Allocator, params: std.json.Value) IngestParseError!IngestParams {
    const object = switch (params) {
        .object => |map| map,
        else => return error.InvalidParams,
    };
    const revision = readRevision(object) orelse return error.InvalidParams;
    const encoded_files = readArrayField(object, "files") orelse return error.InvalidParams;
    const files = try arena.alloc(symbols.FileInput, encoded_files.items.len);
    for (encoded_files.items, 0..) |entry, file_index| {
        const file_object = switch (entry) {
            .object => |map| map,
            else => return error.InvalidParams,
        };
        const uri = readStringField(file_object, "uri") orelse return error.InvalidParams;
        const encoded_symbols = readArrayField(file_object, "symbols") orelse return error.InvalidParams;
        const file_symbols = try arena.alloc(symbols.SymbolInput, encoded_symbols.items.len);
        for (encoded_symbols.items, 0..) |symbol, symbol_index| {
            file_symbols[symbol_index] = try parseSymbolInput(symbol);
        }
        files[file_index] = .{ .uri = uri, .symbols = file_symbols };
    }
    return .{ .revision = revision, .files = files };
}

fn encodeIds(arena: Allocator, ids: []const u32) error{OutOfMemory}![]const u8 {
    if (ids.len == 0) return "";
    const bytes = try arena.alloc(u8, ids.len * 4);
    for (ids, 0..) |id, index| std.mem.writeInt(u32, bytes[index * 4 ..][0..4], id, .little);
    const encoded_length = std.base64.standard.Encoder.calcSize(bytes.len);
    const encoded = try arena.alloc(u8, encoded_length);
    return std.base64.standard.Encoder.encode(encoded, bytes);
}

fn storeErrorDetail(err: symbols.StoreError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.InvalidInput => "symbol names and uris must be printable ascii",
        error.RevisionMismatch => "stale revision",
    };
}

fn buildIngestResult(
    allocator: Allocator,
    id: RequestId,
    params: std.json.Value,
    arena: Allocator,
    store: *symbols.Store,
) BuilderError![]u8 {
    const parsed = parseIngestParams(arena, params) catch |err| switch (err) {
        error.InvalidParams => return buildError(allocator, id, .invalid_params, "malformed ingest params"),
        error.OutOfMemory => return error.OutOfMemory,
    };
    store.ingest(parsed.revision, parsed.files) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return buildError(allocator, id, .invalid_params, storeErrorDetail(err));
    };

    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("revision");
    try stringify.print("{d}", .{store.currentRevision()});
    try stringify.objectField("files");
    try stringify.beginArray();
    for (parsed.files) |file| {
        try stringify.beginObject();
        try stringify.objectField("uri");
        try stringify.write(file.uri);
        try stringify.objectField("idsBase64");
        try stringify.write(encodeIds(arena, store.fileIds(file.uri) orelse &.{}) catch return error.OutOfMemory);
        try stringify.endObject();
    }
    try stringify.endArray();
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

fn buildRemoveResult(
    allocator: Allocator,
    id: RequestId,
    params: std.json.Value,
    store: *symbols.Store,
) BuilderError![]u8 {
    const object = switch (params) {
        .object => |map| map,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const revision = readRevision(object) orelse
        return buildError(allocator, id, .invalid_params, "missing revision");
    const uri = readStringField(object, "uri") orelse
        return buildError(allocator, id, .invalid_params, "missing uri");
    store.remove(revision, uri) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return buildError(allocator, id, .invalid_params, storeErrorDetail(err));
    };
    return buildRevisionResult(allocator, id, store.currentRevision());
}

fn buildQueryResult(
    allocator: Allocator,
    id: RequestId,
    params: std.json.Value,
    arena: Allocator,
    store: *symbols.Store,
) BuilderError![]u8 {
    const object = switch (params) {
        .object => |map| map,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const revision = readRevision(object) orelse
        return buildError(allocator, id, .invalid_params, "missing revision");
    const needle = readStringField(object, "query") orelse
        return buildError(allocator, id, .invalid_params, "missing query");

    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(allocator);
    store.query(allocator, revision, needle, &ids) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return buildError(allocator, id, .invalid_params, storeErrorDetail(err));
    };
    const encoded = encodeIds(arena, ids.items) catch return error.OutOfMemory;

    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("revision");
    try stringify.print("{d}", .{store.currentRevision()});
    try stringify.objectField("idsBase64");
    try stringify.write(encoded);
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

fn buildClearResult(
    allocator: Allocator,
    id: RequestId,
    params: std.json.Value,
    store: *symbols.Store,
) BuilderError![]u8 {
    const object = switch (params) {
        .object => |map| map,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const revision = readRevision(object) orelse
        return buildError(allocator, id, .invalid_params, "missing revision");
    store.clear(revision) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return buildError(allocator, id, .invalid_params, storeErrorDetail(err));
    };
    return buildRevisionResult(allocator, id, store.currentRevision());
}

/// Bodies are parsed with `parse_numbers = false`, so JSON numbers arrive as
/// arena-owned `number_string` slices and can be echoed without re-formatting.
fn parseId(object: std.json.ObjectMap) ParsedId {
    const value = object.get("id") orelse return .missing;
    return switch (value) {
        .string => |text| .{ .present = .{ .string = text } },
        .number_string => |text| .{ .present = .{ .number = text } },
        else => .invalid,
    };
}

fn cancelledId(id: RequestId) ?[]const u8 {
    return switch (id) {
        .null => null,
        .string => |text| text,
        .number => |text| text,
    };
}

fn writeUtf16(stringify: *std.json.Stringify, arena: Allocator, text: []const u16) BuilderError!void {
    const bytes = try arena.alloc(u8, text.len * 2);
    for (text, 0..) |unit, index| std.mem.writeInt(u16, bytes[index * 2 ..][0..2], unit, .little);
    const encoded = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
    try stringify.write(std.base64.standard.Encoder.encode(encoded, bytes));
}

fn synchronizeDocument(arena: Allocator, object: std.json.ObjectMap, store: *documents.Store, uri: []const u8, version: u64) !*const documents.Document {
    if (object.contains("sourceBase64") and object.contains("edit")) return error.InvalidParams;
    if (object.contains("sourceBase64") or object.contains("edit")) {
        const encoding = readStringField(object, "encoding") orelse return error.InvalidParams;
        if (!std.mem.eql(u8, encoding, "utf16le")) return error.InvalidParams;
    }
    if (object.contains("sourceBase64")) {
        const encoded = readStringField(object, "sourceBase64") orelse return error.InvalidParams;
        const decoded = try decodeSource(arena, encoded);
        return store.put(uri, decoded.units, version);
    }
    if (object.contains("edit")) {
        const edit = readObjectField(object, "edit") orelse return error.InvalidParams;
        const base = readUnsignedField(object, "baseVersion") orelse return error.InvalidParams;
        const start = std.math.cast(usize, readUnsignedField(edit, "start") orelse return error.InvalidParams) orelse return error.InvalidParams;
        const end = std.math.cast(usize, readUnsignedField(edit, "end") orelse return error.InvalidParams) orelse return error.InvalidParams;
        const encoded = readStringField(edit, "textBase64") orelse return error.InvalidParams;
        const decoded = try decodeSource(arena, encoded);
        return store.edit(uri, version, base, start, end, decoded.units);
    }
    return store.get(uri, version);
}

fn buildDocumentResult(allocator: Allocator, id: RequestId, params: std.json.Value, arena: Allocator, store: *documents.Store, close: bool) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const uri = readStringField(object, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
    if (close) {
        store.close(uri);
        return buildNullResult(allocator, id);
    }
    const version = readUnsignedField(object, "version") orelse return buildError(allocator, id, .invalid_params, "missing version");
    const document = synchronizeDocument(arena, object, store, uri, version) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("version");
    try stringify.write(document.version);
    const use_changes = document.changes != null and document.changes.?.len * 2 <= document.symbols.len and document.base_version != null and
        readUnsignedField(object, "baseVersion") == document.base_version;
    if (use_changes) {
        try stringify.objectField("baseVersion");
        try stringify.write(document.base_version.?);
    }
    try stringify.objectField(if (use_changes) "changes" else "symbols");
    try stringify.beginArray();
    if (use_changes) {
        for (document.changes.?) |index| {
            try stringify.beginObject();
            try stringify.objectField("index");
            try stringify.write(index);
            try stringify.objectField("symbol");
            try writeDocumentSymbol(&stringify, arena, document.symbols[index]);
            try stringify.endObject();
        }
    } else {
        for (document.symbols) |symbol| try writeDocumentSymbol(&stringify, arena, symbol);
    }
    try stringify.endArray();
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

fn writeDocumentSymbol(stringify: *std.json.Stringify, arena: Allocator, symbol: documents.Symbol) BuilderError!void {
    try stringify.beginObject();
    try stringify.objectField("nameBase64");
    try writeUtf16(stringify, arena, symbol.name);
    try stringify.objectField("detailBase64");
    try writeUtf16(stringify, arena, symbol.detail);
    try stringify.objectField("kind");
    try stringify.write(symbol.kind);
    try stringify.objectField("range");
    try writeRange(stringify, symbol.range);
    try stringify.objectField("nameOffset");
    try stringify.write(symbol.name_offset);
    try stringify.objectField("parent");
    try stringify.write(symbol.parent);
    try stringify.endObject();
}

fn buildDeclarationResult(allocator: Allocator, id: RequestId, params: std.json.Value, arena: Allocator, store: *documents.Store) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const uri = readStringField(object, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
    const version = readUnsignedField(object, "version") orelse return buildError(allocator, id, .invalid_params, "missing version");
    const parent_value = object.get("parent") orelse return buildError(allocator, id, .invalid_params, "missing parent");
    const parent = switch (parent_value) {
        .null => null,
        else => std.math.cast(usize, readUnsignedField(object, "parent") orelse
            return buildError(allocator, id, .invalid_params, "invalid parent")) orelse
            return buildError(allocator, id, .invalid_params, "invalid parent"),
    };
    const name = if (object.contains("nameBase64")) name: {
        const encoded = readStringField(object, "nameBase64") orelse return buildError(allocator, id, .invalid_params, "invalid nameBase64");
        const decoded = decodeSource(arena, encoded) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return buildError(allocator, id, .invalid_params, "invalid nameBase64"),
        };
        break :name decoded.units;
    } else null;
    const indices = store.queryDeclarations(uri, version, parent, name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("version");
    try stringify.write(version);
    try stringify.objectField("indices");
    try stringify.beginArray();
    for (indices) |index| try stringify.write(index);
    try stringify.endArray();
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

fn buildReferenceResult(allocator: Allocator, id: RequestId, params: std.json.Value, arena: Allocator, store: *documents.Store) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const uri = readStringField(object, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
    const version = readUnsignedField(object, "version") orelse return buildError(allocator, id, .invalid_params, "missing version");
    const offset = std.math.cast(usize, readUnsignedField(object, "offset") orelse
        return buildError(allocator, id, .invalid_params, "missing offset")) orelse
        return buildError(allocator, id, .invalid_params, "invalid offset");
    const include_value = object.get("includeDeclaration") orelse
        return buildError(allocator, id, .invalid_params, "missing includeDeclaration");
    const include_declaration = switch (include_value) {
        .bool => |value| value,
        else => return buildError(allocator, id, .invalid_params, "invalid includeDeclaration"),
    };
    const document = store.get(uri, version) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    const result = reference_engine.referencesAt(arena, document, offset, include_declaration) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("version");
    try stringify.write(version);
    try stringify.objectField("resolved");
    try stringify.write(result.resolved);
    try stringify.objectField("references");
    try stringify.beginArray();
    for (result.references) |reference| {
        try stringify.beginObject();
        try stringify.objectField("nameBase64");
        try writeUtf16(&stringify, arena, reference.name);
        try stringify.objectField("range");
        try writeRange(&stringify, reference.range);
        try stringify.endObject();
    }
    try stringify.endArray();
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

/// Occurrences of the binding under `offset` for editor highlighting.
///
/// Highlights are the same-document reference set including the declaration;
/// the editor contract only needs ranges, so names and kinds are not repeated.
fn buildHighlightResult(allocator: Allocator, id: RequestId, params: std.json.Value, arena: Allocator, store: *documents.Store) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const uri = readStringField(object, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
    const version = readUnsignedField(object, "version") orelse return buildError(allocator, id, .invalid_params, "missing version");
    const offset = std.math.cast(usize, readUnsignedField(object, "offset") orelse
        return buildError(allocator, id, .invalid_params, "missing offset")) orelse
        return buildError(allocator, id, .invalid_params, "invalid offset");
    const document = store.get(uri, version) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    const result = reference_engine.referencesAt(arena, document, offset, true) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("version");
    try stringify.write(version);
    try stringify.objectField("resolved");
    try stringify.write(result.resolved);
    try stringify.objectField("highlights");
    try stringify.beginArray();
    for (result.references) |reference| {
        try stringify.beginObject();
        try stringify.objectField("range");
        try writeRange(&stringify, reference.range);
        try stringify.endObject();
    }
    try stringify.endArray();
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

fn buildFoldingResult(allocator: Allocator, id: RequestId, params: std.json.Value, store: *documents.Store) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const uri = readStringField(object, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
    const version = readUnsignedField(object, "version") orelse return buildError(allocator, id, .invalid_params, "missing version");
    const document = store.get(uri, version) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("version");
    try stringify.write(version);
    try stringify.objectField("ranges");
    try lsp.foldingRanges(&stringify, document.symbols);
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

/// Rename edits for the binding under `offset`: declaration plus every
/// in-document reference, each carrying the requested replacement name.
fn buildRenameResult(allocator: Allocator, id: RequestId, params: std.json.Value, arena: Allocator, store: *documents.Store, generation: lsp.GodotGeneration) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const uri = readStringField(object, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
    const version = readUnsignedField(object, "version") orelse return buildError(allocator, id, .invalid_params, "missing version");
    const offset = std.math.cast(usize, readUnsignedField(object, "offset") orelse
        return buildError(allocator, id, .invalid_params, "missing offset")) orelse
        return buildError(allocator, id, .invalid_params, "invalid offset");
    const new_name_text = readStringField(object, "newName") orelse
        return buildError(allocator, id, .invalid_params, "missing newName");
    if (!rename_engine.isValidIdentifier(new_name_text, generation))
        return buildError(allocator, id, .invalid_params, "invalid newName");
    const document = store.get(uri, version) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    const new_name = std.unicode.utf8ToUtf16LeAlloc(arena, new_name_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUtf8 => return buildError(allocator, id, .invalid_params, "invalid newName"),
    };
    const result = rename_engine.renameAt(arena, document, offset, new_name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    defer allocating.deinit();
    var stringify = std.json.Stringify{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("version");
    try stringify.write(version);
    try stringify.objectField("resolved");
    try stringify.write(result.resolved);
    try stringify.objectField("edits");
    try stringify.beginArray();
    for (result.edits) |edit| {
        try stringify.beginObject();
        try stringify.objectField("newNameBase64");
        try writeUtf16(&stringify, arena, edit.new_name);
        try stringify.objectField("range");
        try writeRange(&stringify, edit.range);
        try stringify.endObject();
    }
    try stringify.endArray();
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

/// The declaration of the binding under `offset`, or `null` when the token
/// does not resolve to a local binding.
fn buildDefinitionResult(allocator: Allocator, id: RequestId, params: std.json.Value, arena: Allocator, store: *documents.Store) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const uri = readStringField(object, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
    const version = readUnsignedField(object, "version") orelse return buildError(allocator, id, .invalid_params, "missing version");
    const offset = std.math.cast(usize, readUnsignedField(object, "offset") orelse
        return buildError(allocator, id, .invalid_params, "missing offset")) orelse
        return buildError(allocator, id, .invalid_params, "invalid offset");
    const document = store.get(uri, version) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    const result = reference_engine.definitionAt(arena, document, offset) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("version");
    try stringify.write(version);
    try stringify.objectField("resolved");
    try stringify.write(result.resolved);
    try stringify.objectField("definition");
    if (result.definition) |definition| {
        try stringify.beginObject();
        try stringify.objectField("nameBase64");
        try writeUtf16(&stringify, arena, definition.name);
        try stringify.objectField("range");
        try writeRange(&stringify, definition.range);
        try stringify.endObject();
    } else {
        try stringify.write(null);
    }
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

fn buildWorkspacePutResult(allocator: Allocator, id: RequestId, params: std.json.Value, arena: Allocator, store: *workspaces.Store) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const revision = readUnsignedField(object, "revision") orelse
        return buildError(allocator, id, .invalid_params, "missing revision");
    const uri = readStringField(object, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
    const encoded_value = object.get("sourceBase64") orelse
        return buildError(allocator, id, .invalid_params, "missing sourceBase64");
    const encoded = switch (encoded_value) {
        .string => |value| value,
        else => return buildError(allocator, id, .invalid_params, "sourceBase64 must be a string"),
    };
    const encoding_value = object.get("encoding") orelse
        return buildError(allocator, id, .invalid_params, "missing encoding");
    const encoding = switch (encoding_value) {
        .string => |value| value,
        else => return buildError(allocator, id, .invalid_params, "encoding must be a string"),
    };
    if (!std.mem.eql(u8, encoding, "utf16le")) {
        return buildError(allocator, id, .invalid_params, "unknown encoding");
    }
    const decoded = decodeSource(arena, encoded) catch |err| switch (err) {
        error.InvalidBase64 => return buildError(allocator, id, .invalid_params, "invalid base64"),
        error.OddByteCount => return buildError(allocator, id, .invalid_params, "odd byte count"),
        error.OutOfMemory => return error.OutOfMemory,
    };
    store.put(revision, uri, decoded.units) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    return buildRevisionResult(allocator, id, @intCast(revision));
}

fn buildWorkspaceBatchResult(allocator: Allocator, id: RequestId, params: std.json.Value, arena: Allocator, workspace_store: *workspaces.Store) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const first_revision = readUnsignedField(object, "revision") orelse
        return buildError(allocator, id, .invalid_params, "missing revision");
    const files_value = object.get("files") orelse return buildError(allocator, id, .invalid_params, "missing files");
    const files = switch (files_value) {
        .array => |value| value.items,
        else => return buildError(allocator, id, .invalid_params, "files must be an array"),
    };
    if (files.len > 0 and files.len - 1 > std.math.maxInt(u64) - first_revision) {
        return buildError(allocator, id, .invalid_params, "workspace batch revision range overflows");
    }
    var decoded_files: std.ArrayList(struct { uri: []const u8, source: []const u16 }) = .empty;
    defer decoded_files.deinit(arena);
    var seen = std.StringHashMap(void).init(arena);
    for (files) |entry| {
        const file = switch (entry) {
            .object => |value| value,
            else => return buildError(allocator, id, .invalid_params, "workspace file must be an object"),
        };
        const uri = readStringField(file, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
        if (seen.contains(uri)) return buildError(allocator, id, .invalid_params, "duplicate uri");
        try seen.put(uri, {});
        const encoded = readStringField(file, "sourceBase64") orelse return buildError(allocator, id, .invalid_params, "missing sourceBase64");
        if (!std.mem.eql(u8, readStringField(file, "encoding") orelse "", "utf16le")) {
            return buildError(allocator, id, .invalid_params, "unknown encoding");
        }
        const source = decodeSource(arena, encoded) catch |err| switch (err) {
            error.InvalidBase64 => return buildError(allocator, id, .invalid_params, "invalid base64"),
            error.OddByteCount => return buildError(allocator, id, .invalid_params, "odd byte count"),
            error.OutOfMemory => return error.OutOfMemory,
        };
        try decoded_files.append(arena, .{ .uri = uri, .source = source.units });
    }
    if (files.len > 0 and first_revision <= workspace_store.revision) {
        return buildError(allocator, id, .invalid_params, "RevisionMismatch");
    }
    for (decoded_files.items, 0..) |file, index| {
        workspace_store.put(first_revision + index, file.uri, file.source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return buildError(allocator, id, .invalid_params, @errorName(err)),
        };
    }
    const last_revision = if (files.len == 0) first_revision else first_revision + files.len - 1;
    return buildRevisionResult(allocator, id, @intCast(last_revision));
}

fn buildWorkspaceRemoveResult(allocator: Allocator, id: RequestId, params: std.json.Value, store: *workspaces.Store) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const revision = readUnsignedField(object, "revision") orelse
        return buildError(allocator, id, .invalid_params, "missing revision");
    const uri = readStringField(object, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
    store.remove(revision, uri) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    return buildRevisionResult(allocator, id, @intCast(revision));
}

fn buildWorkspaceClearResult(allocator: Allocator, id: RequestId, params: std.json.Value, store: *workspaces.Store) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const revision = readUnsignedField(object, "revision") orelse
        return buildError(allocator, id, .invalid_params, "missing revision");
    store.clear(revision) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    return buildRevisionResult(allocator, id, @intCast(revision));
}

/// Cross-file definition or reference query answered by the workspace index.
/// `definitions` selects the mode; locations carry their own uri because hits
/// may live in files other than the query file.
fn buildWorkspaceQueryResult(allocator: Allocator, id: RequestId, params: std.json.Value, store: *workspaces.Store, method: []const u8, generation: lsp.GodotGeneration) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const revision = readUnsignedField(object, "revision") orelse
        return buildError(allocator, id, .invalid_params, "missing revision");
    const uri = readStringField(object, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
    const offset = std.math.cast(usize, readUnsignedField(object, "offset") orelse
        return buildError(allocator, id, .invalid_params, "missing offset")) orelse
        return buildError(allocator, id, .invalid_params, "invalid offset");
    const definitions = std.mem.endsWith(u8, method, "/definition");
    const renaming = std.mem.endsWith(u8, method, "/rename");
    const include_declaration = if (definitions or renaming) true else blk: {
        const value = object.get("includeDeclaration") orelse break :blk false;
        break :blk switch (value) {
            .bool => |flag| flag,
            else => return buildError(allocator, id, .invalid_params, "invalid includeDeclaration"),
        };
    };
    if (renaming) {
        const name = readStringField(object, "newName") orelse
            return buildError(allocator, id, .invalid_params, "missing newName");
        if (!rename_engine.isValidIdentifier(name, generation))
            return buildError(allocator, id, .invalid_params, "newName is not a GDScript identifier");
    }
    const result = store.query(revision, uri, offset, definitions, include_declaration) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("revision");
    try stringify.print("{d}", .{revision});
    try stringify.objectField("resolved");
    try stringify.write(result.resolved);
    try stringify.objectField("locations");
    try stringify.beginArray();
    for (result.locations) |location| {
        try stringify.beginObject();
        try stringify.objectField("uri");
        try stringify.write(location.uri);
        try stringify.objectField("range");
        try writeRange(&stringify, location.range);
        try stringify.endObject();
    }
    try stringify.endArray();
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

/// Outline metadata for the declaration of the binding under `offset`, or
/// `null` when the token does not resolve to a local binding.
fn buildHoverResult(allocator: Allocator, id: RequestId, params: std.json.Value, arena: Allocator, store: *documents.Store) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const uri = readStringField(object, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
    const version = readUnsignedField(object, "version") orelse return buildError(allocator, id, .invalid_params, "missing version");
    const offset = std.math.cast(usize, readUnsignedField(object, "offset") orelse
        return buildError(allocator, id, .invalid_params, "missing offset")) orelse
        return buildError(allocator, id, .invalid_params, "invalid offset");
    const document = store.get(uri, version) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    const result = reference_engine.hoverAt(arena, document, offset) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("version");
    try stringify.write(version);
    try stringify.objectField("resolved");
    try stringify.write(result.resolved);
    try stringify.objectField("hover");
    if (result.hover) |hover| {
        try stringify.beginObject();
        try stringify.objectField("nameBase64");
        try writeUtf16(&stringify, arena, hover.name);
        try stringify.objectField("detailBase64");
        try writeUtf16(&stringify, arena, hover.detail);
        try stringify.objectField("documentationBase64");
        try writeUtf16(&stringify, arena, hover.documentation);
        try stringify.objectField("kind");
        try stringify.write(hover.kind);
        try stringify.objectField("range");
        try writeRange(&stringify, hover.range);
        try stringify.endObject();
    } else {
        try stringify.write(null);
    }
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

/// The call signature under `offset`, or `null` when the offset is not inside
/// a call whose callee resolves to a local function declaration.
fn buildSignatureHelpResult(allocator: Allocator, id: RequestId, params: std.json.Value, arena: Allocator, store: *documents.Store) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const uri = readStringField(object, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
    const version = readUnsignedField(object, "version") orelse return buildError(allocator, id, .invalid_params, "missing version");
    const offset = std.math.cast(usize, readUnsignedField(object, "offset") orelse
        return buildError(allocator, id, .invalid_params, "missing offset")) orelse
        return buildError(allocator, id, .invalid_params, "invalid offset");
    const document = store.get(uri, version) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    const result = reference_engine.signatureAt(arena, document, offset) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("version");
    try stringify.write(version);
    try stringify.objectField("resolved");
    try stringify.write(result.resolved);
    try stringify.objectField("signature");
    if (result.signature) |signature| {
        try stringify.beginObject();
        try stringify.objectField("labelBase64");
        try writeUtf16(&stringify, arena, signature.label);
        try stringify.objectField("parameters");
        try stringify.beginArray();
        for (signature.parameters) |parameter| try writeUtf16(&stringify, arena, parameter);
        try stringify.endArray();
        try stringify.objectField("activeParameter");
        try stringify.write(signature.active_parameter);
        try stringify.objectField("returnTypeBase64");
        if (signature.return_type) |return_type| {
            try writeUtf16(&stringify, arena, return_type);
        } else {
            try stringify.write(null);
        }
        try stringify.endObject();
    } else {
        try stringify.write(null);
    }
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

/// Same-document completion candidates at `offset`.
///
/// The native engine deliberately returns only bindings and class members it
/// can prove from this document. Workspace symbols and builtins stay with the
/// host index, which merges them into the editor list.
fn buildCompletionResult(allocator: Allocator, id: RequestId, params: std.json.Value, arena: Allocator, store: *documents.Store) BuilderError![]u8 {
    const object = switch (params) {
        .object => |value| value,
        else => return buildError(allocator, id, .invalid_params, "params must be an object"),
    };
    const uri = readStringField(object, "uri") orelse return buildError(allocator, id, .invalid_params, "missing uri");
    const version = readUnsignedField(object, "version") orelse return buildError(allocator, id, .invalid_params, "missing version");
    const offset = std.math.cast(usize, readUnsignedField(object, "offset") orelse
        return buildError(allocator, id, .invalid_params, "missing offset")) orelse
        return buildError(allocator, id, .invalid_params, "invalid offset");
    const document = store.get(uri, version) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return buildError(allocator, id, .invalid_params, @errorName(err)),
    };
    const result = reference_engine.completionAt(arena, document, offset) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    var stringify: std.json.Stringify = .{ .writer = &allocating.writer };
    try writeEnvelopeStart(&stringify, id);
    try stringify.beginObject();
    try stringify.objectField("version");
    try stringify.write(version);
    try stringify.objectField("resolved");
    try stringify.write(result.resolved);
    try stringify.objectField("completions");
    try stringify.beginArray();
    for (result.completions) |completion| {
        try stringify.beginObject();
        try stringify.objectField("nameBase64");
        try writeUtf16(&stringify, arena, completion.name);
        try stringify.objectField("detailBase64");
        try writeUtf16(&stringify, arena, completion.detail);
        try stringify.objectField("kind");
        try stringify.write(completion.kind);
        try stringify.endObject();
    }
    try stringify.endArray();
    try stringify.endObject();
    try stringify.endObject();
    return allocating.toOwnedSlice();
}

fn supportsFileWatchRegistration(params: std.json.ObjectMap) bool {
    const capabilities = readObjectField(params, "capabilities") orelse return false;
    const workspace = readObjectField(capabilities, "workspace") orelse return false;
    const watched_files = readObjectField(workspace, "didChangeWatchedFiles") orelse return false;
    const dynamic = watched_files.get("dynamicRegistration") orelse return false;
    return dynamic == .bool and dynamic.bool;
}

fn handleObject(
    allocator: Allocator,
    object: std.json.ObjectMap,
    arena: Allocator,
    store: ?*symbols.Store,
    registry: ?*metrics.Registry,
    document_store: ?*documents.Store,
    workspace_store: ?*workspaces.Store,
    session: *lsp.Session,
) BuilderError!Result {
    const parsed_id = parseId(object);
    const id = switch (parsed_id) {
        .missing => null,
        .invalid => return .{ .response = try buildError(allocator, .null, .invalid_request, "id must be a string or number") },
        .present => |value| value,
    };

    const is_notification = id == null;
    const request_id = id orelse RequestId.null;

    const method_value = object.get("method") orelse {
        const version = readStringField(object, "jsonrpc") orelse "";
        const watch_response = if (object.get("id")) |response_id| switch (response_id) {
            .string => |text| std.mem.eql(u8, text, "neo-godot/watch-files"),
            else => false,
        } else false;
        if (watch_response and session.pending_watch_registration and
            object.contains("result") != object.contains("error") and std.mem.eql(u8, version, "2.0"))
        {
            session.pending_watch_registration = false;
            return .{ .response = null };
        }
        if (is_notification) return .{ .response = null };
        return .{ .response = try buildError(allocator, request_id, .invalid_request, "missing method") };
    };
    const method = switch (method_value) {
        .string => |value| value,
        else => {
            if (is_notification) return .{ .response = null };
            return .{ .response = try buildError(allocator, request_id, .invalid_request, "method must be a string") };
        },
    };

    if (std.mem.eql(u8, method, "$/cancelRequest") and is_notification) {
        if (readObjectField(object, "params")) |params| {
            switch (params.get("id") orelse std.json.Value{ .null = {} }) {
                .string => |value| session.cancel(value),
                .number_string => |value| session.cancel(value),
                else => {},
            }
        }
        return .{ .response = null };
    }
    if (cancelledId(request_id)) |cancelled_id| {
        if (session.takeCancelled(cancelled_id)) return .{ .response = try buildError(allocator, request_id, .request_cancelled, "request was cancelled") };
    }

    if (object.get("jsonrpc")) |version_value| {
        const valid = switch (version_value) {
            .string => |value| std.mem.eql(u8, value, "2.0"),
            else => false,
        };
        if (!valid) {
            if (is_notification) return .{ .response = null };
            return .{ .response = try buildError(allocator, request_id, .invalid_request, "jsonrpc must be 2.0") };
        }
    }

    if (std.mem.eql(u8, method, "initialize")) {
        if (id == null) return .{ .response = null };
        if (session.initialized) return .{ .response = try buildError(allocator, request_id, .invalid_request, "already initialized") };
        const params = readObjectField(object, "params") orelse return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing initialize params") };
        session.generation = lsp.generationFromOptions(params.get("initializationOptions"));
        if (readObjectField(params, "initializationOptions")) |options| {
            if (readStringField(options, "workspaceMode")) |mode| {
                session.mirrored_scripts = std.mem.eql(u8, mode, "mirror");
            }
        }
        if (workspace_store) |index| index.setGodot3(session.generation == .godot3);
        var root_uri = readStringField(params, "rootUri");
        if (root_uri == null) {
            if (readArrayField(params, "workspaceFolders")) |folders| {
                if (folders.items.len > 0) {
                    if (folders.items[0] == .object) root_uri = readStringField(folders.items[0].object, "uri");
                }
            }
        }
        const owned_root = if (root_uri) |uri| root: {
            _ = workspace_io.filePath(arena, uri) catch return .{ .response = try buildError(allocator, request_id, .invalid_params, "rootUri must be an absolute local file URI") };
            break :root try allocator.dupe(u8, uri);
        } else null;
        errdefer if (owned_root) |uri| allocator.free(uri);
        if (owned_root) |uri| if (workspace_store) |index| try index.setRoot(uri);
        const response = lsp.initializeResult(allocator, switch (id.?) {
            .null => .null,
            .string => |value| .{ .string = value },
            .number => |value| .{ .number_string = value },
        }, session.generation) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            else => unreachable,
        };
        session.root_uri = owned_root;
        session.allocator = allocator;
        session.initialized = true;
        session.watch_files = owned_root != null and workspace_store != null and document_store != null and supportsFileWatchRegistration(params);
        return .{ .response = response };
    }

    if (std.mem.eql(u8, method, "exit") and is_notification) return .{ .response = null, .exit = true };
    if (session.stopping) {
        if (is_notification) return .{ .response = null };
        return .{ .response = try buildError(allocator, request_id, .invalid_request, "server is shutting down") };
    }
    if (std.mem.eql(u8, method, "initialized") and is_notification) {
        if (!session.initialized or session.workspace_ready) return .{ .response = null };
        const response = lsp.godotCapabilities(allocator, session) catch return error.OutOfMemory;
        errdefer allocator.free(response);
        const client_request = if (session.watch_files)
            lsp.registerFileWatchers(allocator, session.generation) catch return error.OutOfMemory
        else
            null;
        session.pending_watch_registration = client_request != null;
        const output: Result = .{ .response = response, .client_request = client_request };
        session.workspace_ready = true;
        if (session.root_uri != null and workspace_store != null and document_store != null) {
            const io = if (registry) |active| active.io else std.Io.Threaded.global_single_threaded.io();
            const result = workspace_io.scan(io, allocator, session.root_uri.?, workspace_store.?, document_store.?, session.mirrored_scripts) catch |err| {
                std.debug.print("neo-godot-backend: workspace scan failed: {s}\n", .{@errorName(err)});
                return output;
            };
            if (result.skipped != 0) std.debug.print("neo-godot-backend: workspace scan indexed {d} scripts, skipped {d} entries\n", .{ result.indexed, result.skipped });
        }
        return output;
    }
    if (std.mem.eql(u8, method, "shutdown")) {
        if (id == null) return .{ .response = null };
        session.stopping = session.initialized;
        return .{ .response = try buildNullResult(allocator, request_id), .shutdown = !session.initialized };
    }

    const standard_method = std.mem.startsWith(u8, method, "textDocument/") or std.mem.startsWith(u8, method, "completionItem/") or std.mem.eql(u8, method, "workspace/symbol") or std.mem.eql(u8, method, "gdscript/embeddedScript");
    if (standard_method and !session.initialized) {
        if (is_notification) return .{ .response = null };
        return .{ .response = try buildError(allocator, request_id, .not_initialized, "initialize is required") };
    }
    if (is_notification) {
        if (std.mem.startsWith(u8, method, "textDocument/")) {
            if (handleLspNotification(arena, method, object.get("params"), document_store, workspace_store)) |uri| {
                const document = if (document_store) |active| active.documents.getPtr(uri) else null;
                if (document == null and workspace_store != null and session.root_uri != null) {
                    const io = if (registry) |active| active.io else std.Io.Threaded.global_single_threaded.io();
                    refreshWorkspaceFile(io, allocator, arena, session.root_uri.?, uri, false, workspace_store.?, session.mirrored_scripts);
                }
                return .{ .response = lsp.diagnostics(allocator, arena, .{ .uri = uri, .document = document, .generation = session.generation }) catch return error.OutOfMemory };
            }
        } else if (session.workspace_ready and document_store != null and workspace_store != null and session.root_uri != null) {
            if (readObjectField(object, "params")) |params| {
                const io = if (registry) |active| active.io else std.Io.Threaded.global_single_threaded.io();
                handleWorkspaceNotification(io, allocator, arena, method, params, session.root_uri.?, document_store.?, workspace_store.?, session.mirrored_scripts);
            }
        }
        return .{ .response = null };
    }
    if (standard_method) {
        const active = document_store orelse return .{ .response = try buildError(allocator, request_id, .internal, "document store unavailable") };
        const params = object.get("params") orelse return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const io = if (registry) |active_registry| active_registry.io else std.Io.Threaded.global_single_threaded.io();
        return .{ .response = lsp.request(io, allocator, arena, object.get("id").?, method, params, active, workspace_store, session) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            error.InvalidParams => try buildError(allocator, request_id, .invalid_params, "invalid LSP params or missing document"),
            error.UnknownMethod => try buildError(allocator, request_id, .unknown_method, "unsupported LSP method"),
        } };
    }

    if (std.mem.eql(u8, method, "health")) {
        return .{ .response = try buildHealth(allocator, request_id, store != null, registry != null, document_store != null, workspace_store != null) };
    }
    if (std.mem.eql(u8, method, "workspace/updateBatch")) {
        const active = workspace_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "workspace index is unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        return .{ .response = try buildWorkspaceBatchResult(allocator, request_id, params, arena, active) };
    }
    if (std.mem.eql(u8, method, "workspace/update")) {
        const active = workspace_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "workspace index is unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.parser);
        return .{ .response = try buildWorkspacePutResult(allocator, request_id, params, arena, active) };
    }
    if (std.mem.eql(u8, method, "workspace/remove")) {
        const active = workspace_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "workspace index is unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        return .{ .response = try buildWorkspaceRemoveResult(allocator, request_id, params, active) };
    }
    if (std.mem.eql(u8, method, "workspace/clear")) {
        const active = workspace_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "workspace index is unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        return .{ .response = try buildWorkspaceClearResult(allocator, request_id, params, active) };
    }
    if (std.mem.eql(u8, method, "workspace/definition") or std.mem.eql(u8, method, "workspace/references") or std.mem.eql(u8, method, "workspace/rename")) {
        const active = workspace_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "workspace index is unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.symbols);
        return .{ .response = try buildWorkspaceQueryResult(allocator, request_id, params, active, method, session.generation) };
    }
    if (std.mem.eql(u8, method, "documents/declarations")) {
        const active = document_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "documents are unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.symbols);
        return .{ .response = try buildDeclarationResult(allocator, request_id, params, arena, active) };
    }
    if (std.mem.eql(u8, method, "documents/references")) {
        const active = document_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "documents are unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.symbols);
        return .{ .response = try buildReferenceResult(allocator, request_id, params, arena, active) };
    }
    if (std.mem.eql(u8, method, "documents/highlights")) {
        const active = document_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "documents are unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.symbols);
        return .{ .response = try buildHighlightResult(allocator, request_id, params, arena, active) };
    }
    if (std.mem.eql(u8, method, "documents/definition")) {
        const active = document_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "documents are unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.symbols);
        return .{ .response = try buildDefinitionResult(allocator, request_id, params, arena, active) };
    }
    if (std.mem.eql(u8, method, "documents/hover")) {
        const active = document_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "documents are unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.symbols);
        return .{ .response = try buildHoverResult(allocator, request_id, params, arena, active) };
    }
    if (std.mem.eql(u8, method, "documents/signatureHelp")) {
        const active = document_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "documents are unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.symbols);
        return .{ .response = try buildSignatureHelpResult(allocator, request_id, params, arena, active) };
    }
    if (std.mem.eql(u8, method, "documents/completion")) {
        const active = document_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "documents are unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.symbols);
        return .{ .response = try buildCompletionResult(allocator, request_id, params, arena, active) };
    }
    if (std.mem.eql(u8, method, "documents/rename")) {
        const active = document_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "documents are unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.symbols);
        return .{ .response = try buildRenameResult(allocator, request_id, params, arena, active, session.generation) };
    }
    if (std.mem.eql(u8, method, "documents/foldingRange")) {
        const active = document_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "documents are unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.symbols);
        return .{ .response = try buildFoldingResult(allocator, request_id, params, active) };
    }
    if (std.mem.eql(u8, method, "documents/symbols") or std.mem.eql(u8, method, "documents/close")) {
        const active = document_store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "documents are unavailable") };
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.parser);
        return .{ .response = try buildDocumentResult(allocator, request_id, params, arena, active, std.mem.endsWith(u8, method, "/close")) };
    }
    if (std.mem.eql(u8, method, "status")) {
        const active_registry = registry orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "status is unavailable") };
        return .{ .response = try buildStatusResult(allocator, request_id, active_registry) };
    }
    if (std.mem.eql(u8, method, "lex")) {
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.lexer);
        return .{ .response = try buildLexResult(allocator, request_id, params, arena) };
    }
    if (std.mem.eql(u8, method, "parse")) {
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.parser);
        return .{ .response = try buildParseResult(allocator, request_id, params, arena) };
    }
    if (std.mem.startsWith(u8, method, symbol_method_prefix)) {
        const active_store = store orelse
            return .{ .response = try buildError(allocator, request_id, .unknown_method, "symbols are unavailable") };
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.symbols);
        const method_name = method[symbol_method_prefix.len..];
        if (std.mem.eql(u8, method_name, "digest")) {
            return .{ .response = try buildDigestResult(allocator, request_id, active_store.digest()) };
        }
        const params = object.get("params") orelse
            return .{ .response = try buildError(allocator, request_id, .invalid_params, "missing params") };
        if (std.mem.eql(u8, method_name, "ingest")) {
            return .{ .response = try buildIngestResult(allocator, request_id, params, arena, active_store) };
        }
        if (std.mem.eql(u8, method_name, "remove")) {
            return .{ .response = try buildRemoveResult(allocator, request_id, params, active_store) };
        }
        if (std.mem.eql(u8, method_name, "query")) {
            return .{ .response = try buildQueryResult(allocator, request_id, params, arena, active_store) };
        }
        if (std.mem.eql(u8, method_name, "clear")) {
            return .{ .response = try buildClearResult(allocator, request_id, params, active_store) };
        }
        return .{ .response = try buildError(allocator, request_id, .unknown_method, "unknown method") };
    }
    return .{ .response = try buildError(allocator, request_id, .unknown_method, "unknown method") };
}

test "Godot capabilities are emitted once after initialized and never before initialize" {
    var session: lsp.Session = .{};
    defer session.deinit();
    const notification = "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}";
    const premature = try handleBodyWithSession(std.testing.allocator, notification, null, null, null, null, &session);
    try std.testing.expect(premature.response == null);
    try std.testing.expect(!session.workspace_ready);
    session.initialized = true;
    const first = try handleBodyWithSession(std.testing.allocator, notification, null, null, null, null, &session);
    defer std.testing.allocator.free(first.response.?);
    try std.testing.expect(session.workspace_ready);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, first.response.?, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("gdscript/capabilities", parsed.value.object.get("method").?.string);
    const duplicate = try handleBodyWithSession(std.testing.allocator, notification, null, null, null, null, &session);
    try std.testing.expect(duplicate.response == null);
}

test "file watch registration follows the client capability and the workspace root" {
    for ([_]bool{ false, true }) |dynamic| {
        var session: lsp.Session = .{};
        defer session.deinit();
        var store = documents.Store.init(std.testing.allocator);
        defer store.deinit();
        var workspace = workspaces.Store.init(std.testing.allocator);
        defer workspace.deinit();
        const io = std.Io.Threaded.global_single_threaded.io();
        const cwd = std.Io.Dir.cwd();
        const root_path = cwd.realPathFileAlloc(io, "../test_fixtures/uid", std.testing.allocator) catch
            cwd.realPathFileAlloc(io, "test_fixtures/uid", std.testing.allocator) catch return error.SkipZigTest;
        defer std.testing.allocator.free(root_path);
        const root = try workspace_io.fileUri(std.testing.allocator, root_path);
        defer std.testing.allocator.free(root);
        const initialize = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"rootUri\":\"{s}\",\"capabilities\":{{\"workspace\":{{\"didChangeWatchedFiles\":{{\"dynamicRegistration\":{}}}}}}}}}}}",
            .{ root, dynamic },
        );
        defer std.testing.allocator.free(initialize);
        const initialized = try handleBodyWithSession(std.testing.allocator, initialize, null, null, &store, &workspace, &session);
        defer std.testing.allocator.free(initialized.response.?);
        const notification = try handleBodyWithSession(
            std.testing.allocator,
            "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
            null,
            null,
            &store,
            &workspace,
            &session,
        );
        defer std.testing.allocator.free(notification.response.?);
        defer if (notification.client_request) |request| std.testing.allocator.free(request);
        try std.testing.expect((notification.client_request != null) == dynamic);
        if (notification.client_request) |request| {
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, request, .{});
            defer parsed.deinit();
            const registration = parsed.value.object.get("params").?.object.get("registrations").?.array.items[0].object;
            try std.testing.expectEqualStrings("workspace/didChangeWatchedFiles", registration.get("method").?.string);
        }
    }
}

test "file watch registration responses are consumed only when requested" {
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    var workspace = workspaces.Store.init(std.testing.allocator);
    defer workspace.deinit();
    var session: lsp.Session = .{};
    defer session.deinit();
    const io = std.Io.Threaded.global_single_threaded.io();
    const cwd = std.Io.Dir.cwd();
    const root_path = cwd.realPathFileAlloc(io, "../test_fixtures/uid", std.testing.allocator) catch
        cwd.realPathFileAlloc(io, "test_fixtures/uid", std.testing.allocator) catch return error.SkipZigTest;
    defer std.testing.allocator.free(root_path);
    const root = try workspace_io.fileUri(std.testing.allocator, root_path);
    defer std.testing.allocator.free(root);
    const initialize = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"rootUri\":\"{s}\",\"capabilities\":{{\"workspace\":{{\"didChangeWatchedFiles\":{{\"dynamicRegistration\":true}}}}}}}}}}",
        .{root},
    );
    defer std.testing.allocator.free(initialize);
    const initialized = try handleBodyWithSession(std.testing.allocator, initialize, null, null, &store, &workspace, &session);
    defer std.testing.allocator.free(initialized.response.?);
    const registration = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        null,
        null,
        &store,
        &workspace,
        &session,
    );
    defer std.testing.allocator.free(registration.response.?);
    defer if (registration.client_request) |request| std.testing.allocator.free(request);
    try std.testing.expect(registration.client_request != null);
    try std.testing.expect(session.pending_watch_registration);

    const other = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":null}",
        null,
        null,
        &store,
        &workspace,
        &session,
    );
    defer std.testing.allocator.free(other.response.?);
    try std.testing.expect(std.mem.indexOf(u8, other.response.?, "-32600") != null);
    try std.testing.expect(session.pending_watch_registration);

    const malformed = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":\"neo-godot/watch-files\"}",
        null,
        null,
        &store,
        &workspace,
        &session,
    );
    defer std.testing.allocator.free(malformed.response.?);
    try std.testing.expect(session.pending_watch_registration);

    const accepted = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":\"neo-godot/watch-files\",\"result\":null}",
        null,
        null,
        &store,
        &workspace,
        &session,
    );
    try std.testing.expect(accepted.response == null);
    try std.testing.expect(!session.pending_watch_registration);
}

test "file watch registration is skipped without a root or a supporting client" {
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    var workspace = workspaces.Store.init(std.testing.allocator);
    defer workspace.deinit();
    var session: lsp.Session = .{};
    defer session.deinit();
    const initialized = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"capabilities\":{\"workspace\":{\"didChangeWatchedFiles\":{\"dynamicRegistration\":true}}}}}",
        null,
        null,
        &store,
        &workspace,
        &session,
    );
    defer std.testing.allocator.free(initialized.response.?);
    const registration = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        null,
        null,
        &store,
        &workspace,
        &session,
    );
    defer std.testing.allocator.free(registration.response.?);
    try std.testing.expect(registration.client_request == null);
    try std.testing.expect(!session.pending_watch_registration);
}

test "standard LSP lifecycle and document synchronization coexist with private methods" {
    var session: lsp.Session = .{};
    defer session.deinit();
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    var workspace = workspaces.Store.init(std.testing.allocator);
    defer workspace.deinit();

    const initialize = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"initializationOptions\":{\"godotVersion\":\"3.6.2\"}}}",
        null,
        null,
        &store,
        &workspace,
        &session,
    );
    defer std.testing.allocator.free(initialize.response.?);
    try std.testing.expect(std.mem.indexOf(u8, initialize.response.?, "\"positionEncoding\":\"utf-16\"") != null);
    try std.testing.expectEqual(lsp.GodotGeneration.godot3, session.generation);

    const opened = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///lsp.gd\",\"languageId\":\"gdscript\",\"version\":1,\"text\":\"var alpha = 1\\n\"}}}",
        null,
        null,
        &store,
        &workspace,
        &session,
    );
    defer std.testing.allocator.free(opened.response.?);
    try std.testing.expect(std.mem.indexOf(u8, opened.response.?, "publishDiagnostics") != null);
    try std.testing.expectEqual(@as(usize, 1), workspace.files.count());
    try std.testing.expectEqual(@as(usize, 1), (try store.get("file:///lsp.gd", 2147483649)).symbols.len);

    const changed = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///lsp.gd\",\"version\":2},\"contentChanges\":[{\"range\":{\"start\":{\"line\":0,\"character\":4},\"end\":{\"line\":0,\"character\":9}},\"text\":\"beta\"}]}}",
        null,
        null,
        &store,
        &workspace,
        &session,
    );
    defer std.testing.allocator.free(changed.response.?);
    const updated = try store.get("file:///lsp.gd", 2147483650);
    try std.testing.expect(std.mem.eql(u16, updated.source, std.unicode.utf8ToUtf16LeStringLiteral("var beta = 1\n")));

    const closed = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didClose\",\"params\":{\"textDocument\":{\"uri\":\"file:///lsp.gd\"}}}",
        null,
        null,
        &store,
        &workspace,
        &session,
    );
    defer std.testing.allocator.free(closed.response.?);
    try std.testing.expectError(error.MissingDocument, store.get("file:///lsp.gd", 2));
    try std.testing.expectEqual(@as(usize, 0), workspace.files.count());
}

test "standard LSP definition and symbols return protocol-native locations" {
    var session: lsp.Session = .{};
    defer session.deinit();
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    var workspace = workspaces.Store.init(std.testing.allocator);
    defer workspace.deinit();
    const init_result = try handleBodyWithSession(std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}", null, null, &store, &workspace, &session);
    defer std.testing.allocator.free(init_result.response.?);
    const opened = try handleBodyWithSession(std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///query.gd\",\"version\":1,\"text\":\"var alpha = 1\\nfunc run():\\n\\talpha = 2\\n\"}}}", null, null, &store, &workspace, &session);
    defer std.testing.allocator.free(opened.response.?);
    const definition = try handleBodyWithSession(std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/definition\",\"params\":{\"textDocument\":{\"uri\":\"file:///query.gd\"},\"position\":{\"line\":2,\"character\":2}}}", null, null, &store, &workspace, &session);
    defer std.testing.allocator.free(definition.response.?);
    try std.testing.expect(std.mem.indexOf(u8, definition.response.?, "\"uri\":\"file:///query.gd\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, definition.response.?, "\"offset\"") == null);
    const symbols_result = try handleBodyWithSession(std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/documentSymbol\",\"params\":{\"textDocument\":{\"uri\":\"file:///query.gd\"}}}", null, null, &store, &workspace, &session);
    defer std.testing.allocator.free(symbols_result.response.?);
    try std.testing.expect(std.mem.indexOf(u8, symbols_result.response.?, "\"name\":\"alpha\"") != null);
}

fn handleBodyInner(
    allocator: Allocator,
    body: []const u8,
    arena: Allocator,
    id_out: *?RequestId,
    store: ?*symbols.Store,
    registry: ?*metrics.Registry,
    document_store: ?*documents.Store,
    workspace_store: ?*workspaces.Store,
    session: *lsp.Session,
) BuilderError!Result {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{
        .parse_numbers = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .response = try buildError(allocator, .null, .parse, "body is not valid JSON") },
    };

    switch (parsed) {
        .object => |object| {
            id_out.* = switch (parseId(object)) {
                .present => |value| value,
                .missing, .invalid => null,
            };
            return handleObject(allocator, object, arena, store, registry, document_store, workspace_store, session);
        },
        else => return .{ .response = try buildError(allocator, .null, .invalid_request, "request must be an object") },
    }
}

/// Handles one frame body. Parse failures produce a `-32700` response and keep
/// the connection usable because the frame boundary is already known.
pub fn handleBody(allocator: Allocator, body: []const u8) Allocator.Error!Result {
    return handleBodyWithStore(allocator, body, null, null);
}

/// Handles one frame body with an optional workspace symbol store and an
/// optional metrics registry. Without a registry every counter stays zero and
/// the response stream is byte identical to the stateless form.
pub fn handleBodyWithStore(
    allocator: Allocator,
    body: []const u8,
    store: ?*symbols.Store,
    registry: ?*metrics.Registry,
) Allocator.Error!Result {
    return handleBodyWithDocuments(allocator, body, store, registry, null);
}

pub fn handleBodyWithDocuments(
    allocator: Allocator,
    body: []const u8,
    store: ?*symbols.Store,
    registry: ?*metrics.Registry,
    document_store: ?*documents.Store,
) Allocator.Error!Result {
    return handleBodyWithWorkspace(allocator, body, store, registry, document_store, null);
}

pub fn handleBodyWithWorkspace(
    allocator: Allocator,
    body: []const u8,
    store: ?*symbols.Store,
    registry: ?*metrics.Registry,
    document_store: ?*documents.Store,
    workspace_store: ?*workspaces.Store,
) Allocator.Error!Result {
    var session: lsp.Session = .{};
    defer session.deinit();
    return handleBodyWithSession(allocator, body, store, registry, document_store, workspace_store, &session);
}

pub fn handleBodyWithSession(
    allocator: Allocator,
    body: []const u8,
    store: ?*symbols.Store,
    registry: ?*metrics.Registry,
    document_store: ?*documents.Store,
    workspace_store: ?*workspaces.Store,
    session: *lsp.Session,
) Allocator.Error!Result {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var request_id: ?RequestId = null;
    const result = handleBodyInner(allocator, body, arena_state.allocator(), &request_id, store, registry, document_store, workspace_store, session) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => {
            const id = request_id orelse RequestId.null;
            const failure = buildInternalError(allocator, id) catch |build_err| return mapBuilderError(build_err);
            return .{ .response = failure };
        },
    };
    // Capacity, not usage: the arena keeps its committed blocks until the next
    // reset, so the figure answers "how much did one request retain".
    if (registry) |active| active.recordScratch(arena_state.queryCapacity());
    return result;
}

pub fn buildFrame(allocator: Allocator, body: []const u8) Allocator.Error![]u8 {
    var allocating: std.Io.Writer.Allocating = try std.Io.Writer.Allocating.initCapacity(allocator, body.len + 64);
    errdefer allocating.deinit();
    const writer = &allocating.writer;
    writer.print("Content-Length: {d}\r\n\r\n", .{body.len}) catch return error.OutOfMemory;
    writer.writeAll(body) catch return error.OutOfMemory;
    return allocating.toOwnedSlice();
}

test "resident document protocol queries edits and rejects invalid revisions" {
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("file:///test.gd", std.unicode.utf8ToUtf16LeStringLiteral("var a = 1\nvar c = 2\n"), 1);
    const requests = [_][]const u8{
        "{\"id\":1,\"method\":\"documents/symbols\",\"params\":{\"uri\":\"file:///test.gd\",\"version\":1}}",
        "{\"id\":2,\"method\":\"documents/symbols\",\"params\":{\"uri\":\"file:///test.gd\",\"version\":2,\"baseVersion\":1,\"encoding\":\"utf16le\",\"edit\":{\"start\":4,\"end\":5,\"textBase64\":\"YgA=\"}}}",
        "{\"id\":3,\"method\":\"documents/symbols\",\"params\":{\"uri\":\"file:///test.gd\",\"version\":1}}",
        "{\"id\":4,\"method\":\"documents/symbols\",\"params\":{\"uri\":\"file:///test.gd\",\"version\":3,\"baseVersion\":2,\"encoding\":\"utf16le\",\"edit\":{\"start\":999,\"end\":1000,\"textBase64\":\"\"}}}",
        "{\"id\":5,\"method\":\"documents/close\",\"params\":{\"uri\":\"file:///test.gd\"}}",
    };
    for (requests, 0..) |request, index| {
        const result = try handleBodyWithDocuments(std.testing.allocator, request, null, null, &store);
        const response = result.response orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
        defer parsed.deinit();
        if (index == 2 or index == 3) {
            try std.testing.expectEqual(@as(i64, -32602), parsed.value.object.get("error").?.object.get("code").?.integer);
            try std.testing.expectEqual(@as(u64, 2), (try store.get("file:///test.gd", 2)).version);
        } else if (index == 0) {
            try std.testing.expect(parsed.value.object.get("result").?.object.get("symbols").?.array.items.len == 2);
        } else if (index == 1) {
            try std.testing.expect(parsed.value.object.get("result").?.object.get("changes").?.array.items.len == 1);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), store.documents.count());
}
test "declaration query protocol validates revisions containers and names" {
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("file:///query.gd", std.unicode.utf8ToUtf16LeStringLiteral("var a = 1\nvar b = 2\nclass Box:\n\tvar a = 3\n"), 1);
    const requests = [_][]const u8{
        "{\"id\":1,\"method\":\"documents/declarations\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"parent\":null,\"nameBase64\":\"YQA=\"}}",
        "{\"id\":2,\"method\":\"documents/declarations\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"parent\":null,\"nameBase64\":\"YwA=\"}}",
        "{\"id\":3,\"method\":\"documents/declarations\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"parent\":99}}",
        "{\"id\":4,\"method\":\"documents/declarations\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"parent\":0}}",
        "{\"id\":5,\"method\":\"documents/declarations\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":2,\"parent\":null}}",
        "{\"id\":6,\"method\":\"documents/declarations\",\"params\":{\"uri\":\"file:///missing.gd\",\"version\":1,\"parent\":null}}",
        "{\"id\":7,\"method\":\"documents/declarations\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"parent\":null,\"nameBase64\":\"%%%\"}}",
    };
    for (requests, 0..) |request, index| {
        const result = try handleBodyWithDocuments(std.testing.allocator, request, null, null, &store);
        const response = result.response orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
        defer parsed.deinit();
        if (index < 2) {
            const indices = parsed.value.object.get("result").?.object.get("indices").?.array.items;
            if (index == 0) {
                try std.testing.expectEqual(@as(usize, 1), indices.len);
                try std.testing.expectEqual(@as(i64, 0), indices[0].integer);
            } else try std.testing.expectEqual(@as(usize, 0), indices.len);
            try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("result").?.object.get("version").?.integer);
        } else try std.testing.expectEqual(@as(i64, -32602), parsed.value.object.get("error").?.object.get("code").?.integer);
    }
}
test "declaration query rejects malformed params and advertises availability" {
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("uri", std.unicode.utf8ToUtf16LeStringLiteral("class Box:\n\tvar a = 1\n"), 1);
    const invalid = [_][]const u8{
        "null",
        "[]",
        "{}",
        "{\"uri\":\"uri\",\"version\":1}",
        "{\"uri\":\"uri\",\"version\":1,\"parent\":-1}",
        "{\"uri\":\"uri\",\"version\":1,\"parent\":0.5}",
        "{\"uri\":\"uri\",\"version\":1,\"parent\":\"0\"}",
        "{\"uri\":\"uri\",\"version\":1,\"parent\":false}",
        "{\"uri\":\"uri\",\"version\":-1,\"parent\":null}",
        "{\"uri\":\"uri\",\"version\":1,\"parent\":null,\"nameBase64\":null}",
        "{\"uri\":\"uri\",\"version\":1,\"parent\":null,\"nameBase64\":\"YQ==\"}",
    };
    for (invalid) |params| {
        const request = try std.fmt.allocPrint(std.testing.allocator, "{{\"id\":1,\"method\":\"documents/declarations\",\"params\":{s}}}", .{params});
        defer std.testing.allocator.free(request);
        const result = try handleBodyWithDocuments(std.testing.allocator, request, null, null, &store);
        defer if (result.response) |response| std.testing.allocator.free(response);
        try std.testing.expect(std.mem.indexOf(u8, result.response.?, "-32602") != null);
    }
    const query = "{\"id\":1,\"method\":\"documents/declarations\",\"params\":{\"uri\":\"uri\",\"version\":1,\"parent\":0}}";
    const result = try handleBodyWithDocuments(std.testing.allocator, query, null, null, &store);
    defer if (result.response) |response| std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, result.response.?, "\"indices\":[1]") != null);
    const unavailable = try handleBody(std.testing.allocator, query);
    defer if (unavailable.response) |response| std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, unavailable.response.?, "-32601") != null);
    const health = try handleBodyWithDocuments(std.testing.allocator, "{\"id\":2,\"method\":\"health\"}", null, null, &store);
    defer if (health.response) |response| std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, health.response.?, "\"declarations\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, health.response.?, "\"foldingRange\"") != null);
    const old_health = try handleBody(std.testing.allocator, "{\"id\":3,\"method\":\"health\"}");
    defer if (old_health.response) |response| std.testing.allocator.free(response);
    try std.testing.expect(std.mem.indexOf(u8, old_health.response.?, "\"declarations\"") == null);
}

test "health request round trip" {
    const body_response = try handleBody(std.testing.allocator, "{\"id\":1,\"method\":\"health\"}");
    defer if (body_response.response) |body| std.testing.allocator.free(body);
    try std.testing.expect(body_response.response != null);
    try std.testing.expect(!body_response.shutdown);
}

test "framing rejects trailing json values" {
    const result = try handleBody(std.testing.allocator, "{} {}");
    defer if (result.response) |body| std.testing.allocator.free(body);
    const body = result.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, body, "-32700") != null);
}

test "notification has no response" {
    const result = try handleBody(std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"health\"}");
    try std.testing.expect(result.response == null);
}

test "parse error keeps id null" {
    const result = try handleBody(std.testing.allocator, "not json");
    defer if (result.response) |body| std.testing.allocator.free(body);
    const body = result.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, body, "-32700") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"id\":null") != null);
}

test "unknown method is -32601" {
    const result = try handleBody(std.testing.allocator, "{\"id\":7,\"method\":\"nope\"}");
    defer if (result.response) |body| std.testing.allocator.free(body);
    const body = result.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, body, "-32601") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"id\":7") != null);
}

test "lex round trip" {
    const result = try handleBody(std.testing.allocator, "{\"id\":\"a\",\"method\":\"lex\",\"params\":{\"sourceBase64\":\"dgBhAHIA\",\"encoding\":\"utf16le\"}}");
    defer if (result.response) |body| std.testing.allocator.free(body);
    const body = result.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, body, "identifier") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"id\":\"a\"") != null);
}

fn expectFrameOk(reader: *std.Io.Reader, expected_body: []const u8) !void {
    const body = (try readFrame(reader, std.testing.allocator)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings(expected_body, body);
}

fn expectFrameError(reader: *std.Io.Reader, expected: FrameError) !void {
    try std.testing.expectError(expected, readFrame(reader, std.testing.allocator));
}

test "frames accept crlf, lf and mixed line endings" {
    var reader = std.Io.Reader.fixed(
        "Content-Length: 2\r\n\r\n{}" ++
            "Content-Length: 2\n\n[]" ++
            "CONTENT-LENGTH: 2\r\n\r\n{}",
    );
    try expectFrameOk(&reader, "{}");
    try expectFrameOk(&reader, "[]");
    try expectFrameOk(&reader, "{}");
    try std.testing.expect((try readFrame(&reader, std.testing.allocator)) == null);
}

test "frames ignore unknown headers and accept equal duplicates" {
    var reader = std.Io.Reader.fixed(
        "Content-Type: application/json\r\n" ++
            "Content-Length: 2\r\n" ++
            "content-length:  2 \r\n" ++
            "\r\n{}",
    );
    try expectFrameOk(&reader, "{}");
}

test "frames reject conflicting duplicate content length" {
    var reader = std.Io.Reader.fixed("Content-Length: 2\r\nContent-Length: 3\r\n\r\n{}");
    try expectFrameError(&reader, error.ConflictingContentLength);
}

test "frames reject missing and invalid content length" {
    var missing = std.Io.Reader.fixed("Content-Type: application/json\r\n\r\n");
    try expectFrameError(&missing, error.MissingContentLength);

    var text = std.Io.Reader.fixed("Content-Length: two\r\n\r\n");
    try expectFrameError(&text, error.InvalidContentLength);

    var empty = std.Io.Reader.fixed("Content-Length:\r\n\r\n");
    try expectFrameError(&empty, error.InvalidContentLength);

    var negative = std.Io.Reader.fixed("Content-Length: -1\r\n\r\n");
    try expectFrameError(&negative, error.InvalidContentLength);
}

test "frames reject oversized bodies before allocating" {
    var reader = std.Io.Reader.fixed("Content-Length: 16777217\r\n\r\n");
    try expectFrameError(&reader, error.BodyTooLarge);
}

test "frames accept the exact body limit" {
    const header = std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{max_body_bytes});
    var reader = std.Io.Reader.fixed(header);
    try expectFrameError(&reader, error.TruncatedBody);
}

test "frames report truncated headers and bodies" {
    var header = std.Io.Reader.fixed("Content-Length: 2\r\n");
    try expectFrameError(&header, error.TruncatedHeader);

    var body = std.Io.Reader.fixed("Content-Length: 4\r\n\r\n{}");
    try expectFrameError(&body, error.TruncatedBody);
}

test "frames report malformed headers" {
    var no_colon = std.Io.Reader.fixed("Content-Length 2\r\n\r\n");
    try expectFrameError(&no_colon, error.MalformedHeader);
}

test "frames reject header blocks over the limit" {
    var buffer: [max_header_bytes + 16]u8 = undefined;
    @memset(&buffer, 'x');
    var reader = std.Io.Reader.fixed(&buffer);
    try expectFrameError(&reader, error.HeaderTooLong);
}

test "clean eof at a frame boundary returns null" {
    var reader = std.Io.Reader.fixed("");
    try std.testing.expect((try readFrame(&reader, std.testing.allocator)) == null);
}

test "buildFrame emits crlf and a byte exact body" {
    const frame = try buildFrame(std.testing.allocator, "{\"id\":1}");
    defer std.testing.allocator.free(frame);
    try std.testing.expectEqualStrings("Content-Length: 8\r\n\r\n{\"id\":1}", frame);

    var reader = std.Io.Reader.fixed(frame);
    try expectFrameOk(&reader, "{\"id\":1}");
}

test "buildFrame counts multi byte bodies in bytes" {
    const frame = try buildFrame(std.testing.allocator, "\xe4\xbd\xa0\xe5\xa5\xbd");
    defer std.testing.allocator.free(frame);
    try std.testing.expect(std.mem.startsWith(u8, frame, "Content-Length: 6\r\n\r\n"));
}

test "writeFrame emits a parseable frame" {
    var storage: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writeFrame(&writer, "{}");
    var reader = std.Io.Reader.fixed(storage[0..writer.end]);
    try expectFrameOk(&reader, "{}");
}

test "framing error body uses null id and parse code" {
    const body = try buildFramingError(std.testing.allocator, "missing content length");
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "-32700") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"id\":null") != null);
}

test "internal error echoes the request id" {
    const body = try buildInternalError(std.testing.allocator, .{ .string = "req-1" });
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "-32603") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"id\":\"req-1\"") != null);
}

fn symbolResponse(store: *symbols.Store, body: []const u8) ![]u8 {
    const result = try handleBodyWithStore(std.testing.allocator, body, store, null);
    return result.response orelse error.TestUnexpectedResult;
}

const ingest_fixture =
    "{\"id\":1,\"method\":\"symbols/ingest\",\"params\":{\"revision\":3,\"files\":[" ++
    "{\"uri\":\"file:///b.gd\",\"symbols\":[{\"name\":\"script_2\",\"start\":20,\"end\":28}]}," ++
    "{\"uri\":\"file:///a.gd\",\"symbols\":[{\"name\":\"script_10\",\"start\":10,\"end\":19}," ++
    "{\"name\":\"getValue\",\"start\":30,\"end\":38}]}]}}";

test "symbols ingest returns ids in input order and queries in workspace order" {
    var store = symbols.Store.init(std.testing.allocator);
    defer store.deinit();

    const ingest = try symbolResponse(&store, ingest_fixture);
    defer std.testing.allocator.free(ingest);
    try std.testing.expect(std.mem.indexOf(u8, ingest, "\"revision\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, ingest, "\"uri\":\"file:///b.gd\",\"idsBase64\":\"AQAAAA==\"") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, ingest, "\"uri\":\"file:///a.gd\",\"idsBase64\":\"AgAAAAMAAAA=\"") != null,
    );

    const query = try symbolResponse(
        &store,
        "{\"id\":2,\"method\":\"symbols/query\",\"params\":{\"revision\":3,\"query\":\"script\"}}",
    );
    defer std.testing.allocator.free(query);
    try std.testing.expect(std.mem.indexOf(u8, query, "\"idsBase64\":\"AgAAAAEAAAA=\"") != null);

    const empty = try symbolResponse(
        &store,
        "{\"id\":3,\"method\":\"symbols/query\",\"params\":{\"revision\":3,\"query\":\"\"}}",
    );
    defer std.testing.allocator.free(empty);
    // Workspace order is getValue (3), script_10 (2), script_2 (1).
    try std.testing.expect(std.mem.indexOf(u8, empty, "\"idsBase64\":\"AwAAAAIAAAABAAAA\"") != null);
}

test "symbols digest remove and clear track the store" {
    var store = symbols.Store.init(std.testing.allocator);
    defer store.deinit();

    const ingest = try symbolResponse(&store, ingest_fixture);
    std.testing.allocator.free(ingest);

    const digest = try symbolResponse(&store, "{\"id\":4,\"method\":\"symbols/digest\"}");
    defer std.testing.allocator.free(digest);
    try std.testing.expect(std.mem.indexOf(u8, digest, "\"revision\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, digest, "\"files\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, digest, "\"symbols\":3") != null);

    const removed = try symbolResponse(
        &store,
        "{\"id\":5,\"method\":\"symbols/remove\",\"params\":{\"revision\":4,\"uri\":\"file:///b.gd\"}}",
    );
    defer std.testing.allocator.free(removed);
    try std.testing.expect(std.mem.indexOf(u8, removed, "\"revision\":4") != null);
    const after_remove = try symbolResponse(&store, "{\"id\":6,\"method\":\"symbols/digest\"}");
    defer std.testing.allocator.free(after_remove);
    try std.testing.expect(std.mem.indexOf(u8, after_remove, "\"files\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, after_remove, "\"symbols\":2") != null);

    const cleared = try symbolResponse(
        &store,
        "{\"id\":7,\"method\":\"symbols/clear\",\"params\":{\"revision\":5}}",
    );
    defer std.testing.allocator.free(cleared);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "\"revision\":5") != null);
    const after_clear = try symbolResponse(&store, "{\"id\":8,\"method\":\"symbols/digest\"}");
    defer std.testing.allocator.free(after_clear);
    try std.testing.expect(std.mem.indexOf(u8, after_clear, "\"files\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, after_clear, "\"symbols\":0") != null);
}

test "symbols rejects stale revisions malformed params and non ascii input" {
    var store = symbols.Store.init(std.testing.allocator);
    defer store.deinit();

    const ingest = try symbolResponse(&store, ingest_fixture);
    std.testing.allocator.free(ingest);

    const stale = try symbolResponse(
        &store,
        "{\"id\":9,\"method\":\"symbols/query\",\"params\":{\"revision\":2,\"query\":\"a\"}}",
    );
    defer std.testing.allocator.free(stale);
    try std.testing.expect(std.mem.indexOf(u8, stale, "-32602") != null);
    try std.testing.expect(std.mem.indexOf(u8, stale, "stale revision") != null);

    const malformed = try symbolResponse(
        &store,
        "{\"id\":10,\"method\":\"symbols/ingest\",\"params\":{\"revision\":3}}",
    );
    defer std.testing.allocator.free(malformed);
    try std.testing.expect(std.mem.indexOf(u8, malformed, "malformed ingest params") != null);

    const non_ascii = try symbolResponse(
        &store,
        "{\"id\":11,\"method\":\"symbols/ingest\",\"params\":{\"revision\":4,\"files\":[" ++
            "{\"uri\":\"file:///c.gd\",\"symbols\":[{\"name\":\"\xe4\xbd\xa0\",\"start\":0,\"end\":1}]}]}}",
    );
    defer std.testing.allocator.free(non_ascii);
    try std.testing.expect(std.mem.indexOf(u8, non_ascii, "-32602") != null);
    try std.testing.expect(std.mem.indexOf(u8, non_ascii, "printable ascii") != null);
}

test "symbols methods are unavailable without a store" {
    const result = try handleBody(
        std.testing.allocator,
        "{\"id\":12,\"method\":\"symbols/query\",\"params\":{\"revision\":0,\"query\":\"a\"}}",
    );
    defer if (result.response) |body| std.testing.allocator.free(body);
    const body = result.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, body, "-32601") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "symbols are unavailable") != null);
}

test "health advertises symbols only with a store" {
    var store = symbols.Store.init(std.testing.allocator);
    defer store.deinit();

    const stateless = try handleBody(std.testing.allocator, "{\"id\":13,\"method\":\"health\"}");
    defer if (stateless.response) |body| std.testing.allocator.free(body);
    const stateless_body = stateless.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, stateless_body, "\"capabilities\":[\"lex\",\"parse\"]") != null);

    const with_store = try handleBodyWithStore(
        std.testing.allocator,
        "{\"id\":14,\"method\":\"health\"}",
        &store,
        null,
    );
    defer if (with_store.response) |body| std.testing.allocator.free(body);
    const with_store_body = with_store.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, with_store_body, "\"capabilities\":[\"lex\",\"parse\",\"symbols\"]") != null);
}

test "status is unknown without a registry" {
    const result = try handleBody(std.testing.allocator, "{\"id\":16,\"method\":\"status\"}");
    defer if (result.response) |body| std.testing.allocator.free(body);
    const body = result.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, body, "-32601") != null);
}

test "status reports versions modules and scratch" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var registry = metrics.Registry.init(io);
    const result = try handleBodyWithStore(
        std.testing.allocator,
        "{\"id\":17,\"method\":\"status\"}",
        null,
        &registry,
    );
    defer if (result.response) |body| std.testing.allocator.free(body);
    const body = result.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, body, "\"backendVersion\":\"" ++ backend_version ++ "\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"zigVersion\":\"" ++ zig_version ++ "\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"protocolVersion\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"uptimeMs\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"scratch\":{\"lastBytes\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"name\":\"lexer\",\"label\":\"Lexer\",\"driver\":\"zig\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"name\":\"symbols\",\"label\":\"Symbol Index\"") != null);
    // The status request itself is counted before the response is built.
    try std.testing.expect(registry.request.requests == 0);
}

test "health advertises status only with a registry" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var registry = metrics.Registry.init(io);
    const result = try handleBodyWithStore(
        std.testing.allocator,
        "{\"id\":18,\"method\":\"health\"}",
        null,
        &registry,
    );
    defer if (result.response) |body| std.testing.allocator.free(body);
    const body = result.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, body, "\"capabilities\":[\"lex\",\"parse\",\"status\"]") != null);
}

test "lex counts one request when a registry is present" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var registry = metrics.Registry.init(io);
    const result = try handleBodyWithStore(
        std.testing.allocator,
        "{\"id\":19,\"method\":\"lex\",\"params\":{\"sourceBase64\":\"dgBhAHIA\",\"encoding\":\"utf16le\"}}",
        null,
        &registry,
    );
    defer if (result.response) |body| std.testing.allocator.free(body);
    try std.testing.expect(result.response != null);
    try std.testing.expectEqual(@as(u64, 1), registry.lexer.requests);
    try std.testing.expectEqual(@as(u64, 0), registry.parser.requests);
    try std.testing.expect(registry.scratch_last > 0);
}

test "parse round trip uses a string table" {
    const result = try handleBody(
        std.testing.allocator,
        "{\"id\":15,\"method\":\"parse\",\"params\":{\"sourceBase64\":\"YwBsAGEAcwBzAF8AbgBhAG0AZQAgAFAAbABhAHkAZQByAAoAdgBhAHIAIABoAGUAYQBsAHQAaAAgAD0AIAAxAAoA\",\"encoding\":\"utf16le\"}}",
    );
    defer if (result.response) |body| std.testing.allocator.free(body);
    const body = result.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, body, "\"kind\":\"script\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"kind\":\"class_name\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"kind\":\"variable\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"strings\":[\"UABsAGEAeQBlAHIA\",\"aABlAGEAbAB0AGgA\",\"MQA=\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"diagnostics\":[]") != null);
}

test "parse rejects an unknown encoding" {
    const result = try handleBody(
        std.testing.allocator,
        "{\"id\":16,\"method\":\"parse\",\"params\":{\"sourceBase64\":\"\",\"encoding\":\"utf8\"}}",
    );
    defer if (result.response) |body| std.testing.allocator.free(body);
    const body = result.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, body, "-32602") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "unknown encoding") != null);
}

/// Builds a `parse` request whose source is `depth` nested classes with a
/// variable leaf. The generated source is ASCII, so each byte can be widened
/// to UTF-16LE explicitly without relying on the host endianness.
fn nestedClassParseBody(allocator: Allocator, id: usize, depth: usize) ![]u8 {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    var level: usize = 0;
    while (level < depth) : (level += 1) {
        try source.appendNTimes(allocator, '\t', level);
        try source.appendSlice(allocator, "class A:\n");
    }
    try source.appendNTimes(allocator, '\t', depth);
    try source.appendSlice(allocator, "var leaf = 1\n");

    const units = try allocator.alloc(u8, source.items.len * 2);
    defer allocator.free(units);
    for (source.items, 0..) |byte, index| {
        units[index * 2] = byte;
        units[index * 2 + 1] = 0;
    }

    const encoded_length = std.base64.standard.Encoder.calcSize(units.len);
    const encoded = try allocator.alloc(u8, encoded_length);
    defer allocator.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, units);
    return std.fmt.allocPrint(
        allocator,
        "{{\"id\":{d},\"method\":\"parse\",\"params\":{{\"sourceBase64\":\"{s}\",\"encoding\":\"utf16le\"}}}}",
        .{ id, encoded },
    );
}

test "parse serialises nested classes up to the parser limit" {
    const depth = parser.max_class_nesting;
    const request = try nestedClassParseBody(std.testing.allocator, 17, depth);
    defer std.testing.allocator.free(request);
    const result = try handleBody(std.testing.allocator, request);
    defer if (result.response) |body| std.testing.allocator.free(body);
    const body = result.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, body, "\"id\":17") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "-32602") == null);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const response = parsed.value.object;
    const result_object = response.get("result").?.object;
    const ast = result_object.get("ast").?.object;
    var declarations = ast.get("declarations").?.array;
    var classes: usize = 0;
    while (declarations.items.len > 0) {
        const first = declarations.items[0].object;
        if (!std.mem.eql(u8, first.get("kind").?.string, "class")) break;
        classes += 1;
        declarations = first.get("declarations").?.array;
    }
    try std.testing.expectEqual(depth, classes);
    try std.testing.expectEqualStrings("variable", declarations.items[0].object.get("kind").?.string);
}

test "parse rejects nesting past the parser limit and keeps serving" {
    const request = try nestedClassParseBody(std.testing.allocator, 18, parser.max_class_nesting + 1);
    defer std.testing.allocator.free(request);
    const result = try handleBody(std.testing.allocator, request);
    defer if (result.response) |body| std.testing.allocator.free(body);
    const body = result.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, body, "-32602") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "class nesting exceeds the parser limit") != null);

    const follow_up_request = try nestedClassParseBody(std.testing.allocator, 19, 0);
    defer std.testing.allocator.free(follow_up_request);
    const follow_up = try handleBody(std.testing.allocator, follow_up_request);
    defer if (follow_up.response) |next| std.testing.allocator.free(next);
    const next = follow_up.response orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, next, "\"kind\":\"variable\"") != null);
}

test "reference query protocol validates revisions offsets declarations" {
    var store: documents.Store = .init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("file:///query.gd", std.unicode.utf8ToUtf16LeStringLiteral("var a = 1\nprint(a)\n"), 1);

    const requests = [_][]const u8{
        "{\"id\":1,\"method\":\"documents/references\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":16,\"includeDeclaration\":true}}",
        "{\"id\":2,\"method\":\"documents/references\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":16,\"includeDeclaration\":false}}",
        "{\"id\":3,\"method\":\"documents/references\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":2,\"offset\":16,\"includeDeclaration\":true}}",
        "{\"id\":4,\"method\":\"documents/references\",\"params\":{\"uri\":\"file:///missing.gd\",\"version\":1,\"offset\":16,\"includeDeclaration\":true}}",
        "{\"id\":5,\"method\":\"documents/references\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":-1,\"includeDeclaration\":true}}",
        "{\"id\":6,\"method\":\"documents/references\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":16}}",
        "{\"id\":7,\"method\":\"documents/references\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":16,\"includeDeclaration\":1}}",
    };
    for (requests, 0..) |request, index| {
        const result = try handleBodyWithDocuments(std.testing.allocator, request, null, null, &store);
        const response = result.response orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
        defer parsed.deinit();
        if (index < 2) {
            const result_object = parsed.value.object.get("result").?.object;
            try std.testing.expectEqual(@as(i64, 1), result_object.get("version").?.integer);
            try std.testing.expect(result_object.get("resolved").?.bool);
            const references = result_object.get("references").?.array;
            try std.testing.expectEqual(@as(usize, if (index == 0) 2 else 1), references.items.len);
        } else {
            try std.testing.expectEqual(@as(i64, -32602), parsed.value.object.get("error").?.object.get("code").?.integer);
        }
    }
}

test "rename query protocol validates revisions offsets names" {
    var store: documents.Store = .init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("file:///query.gd", std.unicode.utf8ToUtf16LeStringLiteral("var a = 1\nprint(a)\n"), 1);

    const requests = [_][]const u8{
        "{\"id\":1,\"method\":\"documents/rename\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":16,\"newName\":\"b\"}}",
        "{\"id\":2,\"method\":\"documents/rename\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":16,\"newName\":\"2b\"}}",
        "{\"id\":3,\"method\":\"documents/rename\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":2,\"offset\":16,\"newName\":\"b\"}}",
        "{\"id\":4,\"method\":\"documents/rename\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":-1,\"newName\":\"b\"}}",
        "{\"id\":5,\"method\":\"documents/rename\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":16}}",
    };
    for (requests, 0..) |request, index| {
        const result = try handleBodyWithDocuments(std.testing.allocator, request, null, null, &store);
        const response = result.response orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
        defer parsed.deinit();
        if (index == 0) {
            const result_object = parsed.value.object.get("result").?.object;
            try std.testing.expectEqual(@as(i64, 1), result_object.get("version").?.integer);
            try std.testing.expect(result_object.get("resolved").?.bool);
            try std.testing.expectEqual(@as(usize, 2), result_object.get("edits").?.array.items.len);
        } else {
            try std.testing.expectEqual(@as(i64, -32602), parsed.value.object.get("error").?.object.get("code").?.integer);
        }
    }
}

test "highlight query protocol validates revisions offsets" {
    var store: documents.Store = .init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("file:///query.gd", std.unicode.utf8ToUtf16LeStringLiteral("var a = 1\nprint(a)\n"), 1);

    const requests = [_][]const u8{
        "{\"id\":1,\"method\":\"documents/highlights\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":16}}",
        "{\"id\":2,\"method\":\"documents/highlights\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":2,\"offset\":16}}",
        "{\"id\":3,\"method\":\"documents/highlights\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":-1}}",
        "{\"id\":4,\"method\":\"documents/highlights\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1}}",
    };
    for (requests, 0..) |request, index| {
        const result = try handleBodyWithDocuments(std.testing.allocator, request, null, null, &store);
        const response = result.response orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
        defer parsed.deinit();
        if (index == 0) {
            const result_object = parsed.value.object.get("result").?.object;
            try std.testing.expectEqual(@as(i64, 1), result_object.get("version").?.integer);
            try std.testing.expect(result_object.get("resolved").?.bool);
            const highlights = result_object.get("highlights").?.array;
            try std.testing.expectEqual(@as(usize, 2), highlights.items.len);
        } else {
            try std.testing.expectEqual(@as(i64, -32602), parsed.value.object.get("error").?.object.get("code").?.integer);
        }
    }
}

test "folding query protocol returns outline regions and validates revisions" {
    var store: documents.Store = .init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("file:///folding.gd", std.unicode.utf8ToUtf16LeStringLiteral("func run():\n\tvar a = 1\n\tprint(a)\n"), 1);

    const requests = [_][]const u8{
        "{\"id\":1,\"method\":\"documents/foldingRange\",\"params\":{\"uri\":\"file:///folding.gd\",\"version\":1}}",
        "{\"id\":2,\"method\":\"documents/foldingRange\",\"params\":{\"uri\":\"file:///folding.gd\",\"version\":2}}",
        "{\"id\":3,\"method\":\"documents/foldingRange\",\"params\":{\"uri\":\"file:///folding.gd\"}}",
    };
    for (requests, 0..) |request, index| {
        const result = try handleBodyWithDocuments(std.testing.allocator, request, null, null, &store);
        const response = result.response orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
        defer parsed.deinit();
        if (index == 0) {
            const result_object = parsed.value.object.get("result").?.object;
            try std.testing.expectEqual(@as(i64, 1), result_object.get("version").?.integer);
            const ranges = result_object.get("ranges").?.array;
            try std.testing.expectEqual(@as(usize, 1), ranges.items.len);
            try std.testing.expectEqual(@as(i64, 0), ranges.items[0].object.get("startLine").?.integer);
            try std.testing.expectEqual(@as(i64, 2), ranges.items[0].object.get("endLine").?.integer);
        } else {
            try std.testing.expectEqual(@as(i64, -32602), parsed.value.object.get("error").?.object.get("code").?.integer);
        }
    }
}

test "definition query protocol resolves declarations and validates revisions offsets" {
    var store: documents.Store = .init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("file:///query.gd", std.unicode.utf8ToUtf16LeStringLiteral("var a = 1\nprint(a)\n"), 1);

    const requests = [_][]const u8{
        "{\"id\":1,\"method\":\"documents/definition\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":16}}",
        "{\"id\":2,\"method\":\"documents/definition\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":0}}",
        "{\"id\":3,\"method\":\"documents/definition\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":2,\"offset\":16}}",
        "{\"id\":4,\"method\":\"documents/definition\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":-1}}",
        "{\"id\":5,\"method\":\"documents/definition\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1}}",
    };
    for (requests, 0..) |request, index| {
        const result = try handleBodyWithDocuments(std.testing.allocator, request, null, null, &store);
        const response = result.response orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
        defer parsed.deinit();
        if (index == 0) {
            const result_object = parsed.value.object.get("result").?.object;
            try std.testing.expectEqual(@as(i64, 1), result_object.get("version").?.integer);
            try std.testing.expect(result_object.get("resolved").?.bool);
            const definition = result_object.get("definition").?.object;
            try std.testing.expectEqual(@as(i64, 4), definition.get("range").?.object.get("start").?.object.get("offset").?.integer);
        } else if (index == 1) {
            const result_object = parsed.value.object.get("result").?.object;
            try std.testing.expect(!result_object.get("resolved").?.bool);
            try std.testing.expect(result_object.get("definition").? == .null);
        } else {
            try std.testing.expectEqual(@as(i64, -32602), parsed.value.object.get("error").?.object.get("code").?.integer);
        }
    }
}

test "hover query protocol resolves declaration metadata and validates revisions offsets" {
    var store: documents.Store = .init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("file:///query.gd", std.unicode.utf8ToUtf16LeStringLiteral("var a = 1\nprint(a)\n"), 1);

    const requests = [_][]const u8{
        "{\"id\":1,\"method\":\"documents/hover\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":16}}",
        "{\"id\":2,\"method\":\"documents/hover\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":0}}",
        "{\"id\":3,\"method\":\"documents/hover\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":2,\"offset\":16}}",
        "{\"id\":4,\"method\":\"documents/hover\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":-1}}",
        "{\"id\":5,\"method\":\"documents/hover\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1}}",
    };
    for (requests, 0..) |request, index| {
        const result = try handleBodyWithDocuments(std.testing.allocator, request, null, null, &store);
        const response = result.response orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
        defer parsed.deinit();
        if (index == 0) {
            const result_object = parsed.value.object.get("result").?.object;
            try std.testing.expectEqual(@as(i64, 1), result_object.get("version").?.integer);
            try std.testing.expect(result_object.get("resolved").?.bool);
            const hover = result_object.get("hover").?.object;
            try std.testing.expectEqual(@as(i64, 4), hover.get("range").?.object.get("start").?.object.get("offset").?.integer);
            try std.testing.expectEqualStrings("variable", hover.get("kind").?.string);
        } else if (index == 1) {
            const result_object = parsed.value.object.get("result").?.object;
            try std.testing.expect(!result_object.get("resolved").?.bool);
            try std.testing.expect(result_object.get("hover").? == .null);
        } else {
            try std.testing.expectEqual(@as(i64, -32602), parsed.value.object.get("error").?.object.get("code").?.integer);
        }
    }
}

test "completion query protocol validates revisions offsets" {
    var store: documents.Store = .init(std.testing.allocator);
    defer store.deinit();
    _ = try store.put("file:///query.gd", std.unicode.utf8ToUtf16LeStringLiteral("var a = 1\nprint(a)\n"), 1);

    const requests = [_][]const u8{
        "{\"id\":1,\"method\":\"documents/completion\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":16}}",
        "{\"id\":2,\"method\":\"documents/completion\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":2,\"offset\":16}}",
        "{\"id\":3,\"method\":\"documents/completion\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1,\"offset\":-1}}",
        "{\"id\":4,\"method\":\"documents/completion\",\"params\":{\"uri\":\"file:///query.gd\",\"version\":1}}",
    };
    for (requests, 0..) |request, index| {
        const result = try handleBodyWithDocuments(std.testing.allocator, request, null, null, &store);
        const response = result.response orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
        defer parsed.deinit();
        if (index == 0) {
            const result_object = parsed.value.object.get("result").?.object;
            try std.testing.expectEqual(@as(i64, 1), result_object.get("version").?.integer);
            try std.testing.expect(result_object.get("resolved").?.bool);
            try std.testing.expect(result_object.get("completions").?.array.items.len > 0);
        } else {
            try std.testing.expectEqual(@as(i64, -32602), parsed.value.object.get("error").?.object.get("code").?.integer);
        }
    }
}

test "workspace index protocol serves cross-file definition and references" {
    var workspace: workspaces.Store = .init(std.testing.allocator);
    defer workspace.deinit();

    const updates = [_][]const u8{
        "{\"id\":1,\"method\":\"workspace/update\",\"params\":{\"revision\":1,\"uri\":\"file:///base.gd\",\"encoding\":\"utf16le\",\"sourceBase64\":\"YwBsAGEAcwBzAF8AbgBhAG0AZQAgAEIAYQBzAGUACgB2AGEAcgAgAHMAcABlAGUAZAA6ACAAaQBuAHQACgA=\"}}",
        "{\"id\":2,\"method\":\"workspace/update\",\"params\":{\"revision\":2,\"uri\":\"file:///child.gd\",\"encoding\":\"utf16le\",\"sourceBase64\":\"YwBsAGEAcwBzAF8AbgBhAG0AZQAgAEMAaABpAGwAZAAKAGUAeAB0AGUAbgBkAHMAIABCAGEAcwBlAAoAZgB1AG4AYwAgAHIAdQBuACgAKQA6AAoACQBzAHAAZQBlAGQAIAA9ACAAMgAKAA==\"}}",
        "{\"id\":3,\"method\":\"workspace/update\",\"params\":{\"revision\":3,\"uri\":\"file:///caller.gd\",\"encoding\":\"utf16le\",\"sourceBase64\":\"ZgB1AG4AYwAgAHIAdQBuACgAcABsAGEAeQBlAHIAOgAgAEIAYQBzAGUAKQA6AAoACQBwAGwAYQB5AGUAcgAuAHMAcABlAGUAZAAgAD0AIAAxAAoA\"}}",
    };
    for (updates) |request| {
        const result = try handleBodyWithWorkspace(std.testing.allocator, request, null, null, null, &workspace);
        const response = result.response orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("result") != null);
    }

    // `player.speed` in caller.gd resolves through the typed parameter to the
    // declaration in base.gd, which also has the inherited write in child.gd.
    const definition = try handleBodyWithWorkspace(
        std.testing.allocator,
        "{\"id\":4,\"method\":\"workspace/definition\",\"params\":{\"revision\":3,\"uri\":\"file:///caller.gd\",\"offset\":32}}",
        null,
        null,
        null,
        &workspace,
    );
    const definition_response = definition.response orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(definition_response);
    const parsed_definition = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, definition_response, .{});
    defer parsed_definition.deinit();
    const definition_object = parsed_definition.value.object.get("result").?.object;
    try std.testing.expect(definition_object.get("resolved").?.bool);
    const definition_locations = definition_object.get("locations").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), definition_locations.len);
    try std.testing.expectEqualStrings("file:///base.gd", definition_locations[0].object.get("uri").?.string);
    try std.testing.expectEqual(@as(i64, 20), definition_locations[0].object.get("range").?.object.get("start").?.object.get("offset").?.integer);

    const references = try handleBodyWithWorkspace(
        std.testing.allocator,
        "{\"id\":5,\"method\":\"workspace/references\",\"params\":{\"revision\":3,\"uri\":\"file:///base.gd\",\"offset\":20,\"includeDeclaration\":false}}",
        null,
        null,
        null,
        &workspace,
    );
    const references_response = references.response orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(references_response);
    const parsed_references = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, references_response, .{});
    defer parsed_references.deinit();
    const references_object = parsed_references.value.object.get("result").?.object;
    const reference_locations = references_object.get("locations").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), reference_locations.len);
    try std.testing.expectEqualStrings("file:///caller.gd", reference_locations[0].object.get("uri").?.string);
    try std.testing.expectEqualStrings("file:///child.gd", reference_locations[1].object.get("uri").?.string);

    // A stale revision is rejected instead of answering from a newer index.
    const stale = try handleBodyWithWorkspace(
        std.testing.allocator,
        "{\"id\":6,\"method\":\"workspace/definition\",\"params\":{\"revision\":2,\"uri\":\"file:///caller.gd\",\"offset\":32}}",
        null,
        null,
        null,
        &workspace,
    );
    const stale_response = stale.response orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(stale_response);
    const parsed_stale = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, stale_response, .{});
    defer parsed_stale.deinit();
    try std.testing.expectEqual(@as(i64, -32602), parsed_stale.value.object.get("error").?.object.get("code").?.integer);
}

fn workspaceResponse(workspace: *workspaces.Store, body: []const u8) !std.json.Parsed(std.json.Value) {
    const result = try handleBodyWithWorkspace(std.testing.allocator, body, null, null, null, workspace);
    const response = result.response orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(response);
    return std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
}

fn expectRevision(parsed: std.json.Parsed(std.json.Value), expected: i64) !void {
    try std.testing.expectEqual(expected, parsed.value.object.get("result").?.object.get("revision").?.integer);
}

fn expectWorkspaceError(parsed: std.json.Parsed(std.json.Value), message: []const u8) !void {
    const error_object = parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32602), error_object.get("code").?.integer);
    const detail = error_object.get("data").?.object.get("detail").?.string;
    try std.testing.expect(std.mem.indexOf(u8, detail, message) != null);
}

test "workspace batch update accepts files under one revision range" {
    var workspace: workspaces.Store = .init(std.testing.allocator);
    defer workspace.deinit();

    const batch = try workspaceResponse(
        &workspace,
        "{\"id\":1,\"method\":\"workspace/updateBatch\",\"params\":{\"revision\":1,\"files\":[" ++
            "{\"uri\":\"file:///a.gd\",\"encoding\":\"utf16le\",\"sourceBase64\":\"dgBhAHIAIABhACAAPQAgADEACgA=\"}," ++
            "{\"uri\":\"file:///b.gd\",\"encoding\":\"utf16le\",\"sourceBase64\":\"dgBhAHIAIABiACAAPQAgADIACgA=\"}]}}",
    );
    defer batch.deinit();
    try expectRevision(batch, 2);

    // Two files entered the index at revisions 1 and 2, so a query at the
    // returned revision sees both while a stale revision is rejected.
    const query = try workspaceResponse(
        &workspace,
        "{\"id\":2,\"method\":\"workspace/definition\",\"params\":{\"revision\":2,\"uri\":\"file:///b.gd\",\"offset\":5}}",
    );
    defer query.deinit();
    try std.testing.expect(query.value.object.get("result").?.object.get("resolved").?.bool);

    const stale = try workspaceResponse(
        &workspace,
        "{\"id\":3,\"method\":\"workspace/updateBatch\",\"params\":{\"revision\":2,\"files\":[" ++
            "{\"uri\":\"file:///c.gd\",\"encoding\":\"utf16le\",\"sourceBase64\":\"dgBhAHIAIABjACAAPQAgADMACgA=\"}]}}",
    );
    defer stale.deinit();
    try expectWorkspaceError(stale, "RevisionMismatch");
}

test "workspace batch update rejects malformed input without partial writes" {
    var workspace: workspaces.Store = .init(std.testing.allocator);
    defer workspace.deinit();

    const requests = [_][]const u8{
        // Second entry has invalid base64; the first entry must not be stored.
        "{\"id\":1,\"method\":\"workspace/updateBatch\",\"params\":{\"revision\":5,\"files\":[" ++
            "{\"uri\":\"file:///a.gd\",\"encoding\":\"utf16le\",\"sourceBase64\":\"dgBhAHIAIABhACAAPQAgADEACgA=\"}," ++
            "{\"uri\":\"file:///b.gd\",\"encoding\":\"utf16le\",\"sourceBase64\":\"!!!\"}]}}",
        // Duplicate uri within one batch.
        "{\"id\":2,\"method\":\"workspace/updateBatch\",\"params\":{\"revision\":5,\"files\":[" ++
            "{\"uri\":\"file:///a.gd\",\"encoding\":\"utf16le\",\"sourceBase64\":\"dgBhAHIAIABhACAAPQAgADEACgA=\"}," ++
            "{\"uri\":\"file:///a.gd\",\"encoding\":\"utf16le\",\"sourceBase64\":\"dgBhAHIAIABhACAAPQAgADEACgA=\"}]}}",
        // Unsupported encoding.
        "{\"id\":3,\"method\":\"workspace/updateBatch\",\"params\":{\"revision\":5,\"files\":[" ++
            "{\"uri\":\"file:///a.gd\",\"encoding\":\"utf8\",\"sourceBase64\":\"dgBhAHIAIABhACAAPQAgADEACgA=\"}]}}",
    };
    const messages = [_][]const u8{ "invalid base64", "duplicate uri", "unknown encoding" };
    for (requests, messages) |request, message| {
        const parsed = try workspaceResponse(&workspace, request);
        defer parsed.deinit();
        try expectWorkspaceError(parsed, message);
    }

    // The rejected batch left the store untouched, so revision 5 is still
    // acceptable for a valid update.
    const valid = try workspaceResponse(
        &workspace,
        "{\"id\":4,\"method\":\"workspace/updateBatch\",\"params\":{\"revision\":5,\"files\":[" ++
            "{\"uri\":\"file:///a.gd\",\"encoding\":\"utf16le\",\"sourceBase64\":\"dgBhAHIAIABhACAAPQAgADEACgA=\"}]}}",
    );
    defer valid.deinit();
    try expectRevision(valid, 5);
}

test "workspace batch update with no files is a no-op" {
    var workspace: workspaces.Store = .init(std.testing.allocator);
    defer workspace.deinit();

    const empty = try workspaceResponse(
        &workspace,
        "{\"id\":1,\"method\":\"workspace/updateBatch\",\"params\":{\"revision\":0,\"files\":[]}}",
    );
    defer empty.deinit();
    try expectRevision(empty, 0);
}

test "$/cancelRequest answers a pending request with request cancelled" {
    var session: lsp.Session = .{};
    session.allocator = std.testing.allocator;
    defer session.deinit();

    const cancel = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":7}}",
        null,
        null,
        null,
        null,
        &session,
    );
    try std.testing.expect(cancel.response == null);

    const request = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"health\"}",
        null,
        null,
        null,
        null,
        &session,
    );
    defer std.testing.allocator.free(request.response.?);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, request.response.?, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, -32800), parsed.value.object.get("error").?.object.get("code").?.integer);

    const retry = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"health\"}",
        null,
        null,
        null,
        null,
        &session,
    );
    defer std.testing.allocator.free(retry.response.?);
    try std.testing.expect(std.mem.indexOf(u8, retry.response.?, "\"error\"") == null);
}

test "$/cancelRequest for an unknown id or before initialize is a no-op" {
    var session: lsp.Session = .{};
    defer session.deinit();

    const early = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":1}}",
        null,
        null,
        null,
        null,
        &session,
    );
    try std.testing.expect(early.response == null);
    try std.testing.expectEqual(@as(usize, 0), session.cancelled.items.len);

    session.allocator = std.testing.allocator;
    const unknown = try handleBodyWithSession(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":\"missing\"}}",
        null,
        null,
        null,
        null,
        &session,
    );
    try std.testing.expect(unknown.response == null);
    try std.testing.expect(!session.takeCancelled("other"));
    try std.testing.expect(session.takeCancelled("missing"));
}
