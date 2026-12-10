//! Frame loop for the analysis sidecar.
//!
//! The loop owns every frame buffer for exactly one iteration. Framing errors
//! end the process because the next frame boundary is unknowable; body errors
//! answer with an error frame and keep reading from the next boundary.

const std = @import("std");
const Allocator = std.mem.Allocator;

const protocol = @import("protocol.zig");
const metrics = @import("metrics.zig");
const symbols = @import("symbol_index.zig");
const documents = @import("document_store.zig");
const workspaces = @import("workspace_index.zig");
const workspace_io = @import("workspace_io.zig");

fn framingDetail(err: protocol.FrameError) []const u8 {
    return switch (err) {
        error.TruncatedHeader => "truncated header",
        error.HeaderTooLong => "header block exceeds the size limit",
        error.MalformedHeader => "malformed header",
        error.MissingContentLength => "missing content length",
        error.InvalidContentLength => "invalid content length",
        error.ConflictingContentLength => "conflicting content length",
        error.BodyTooLarge => "body exceeds the size limit",
        error.TruncatedBody => "truncated body",
        error.ReadFailed => "stdin read failed",
        error.OutOfMemory => "out of memory",
    };
}

fn reportFramingError(allocator: Allocator, writer: *std.Io.Writer, detail: []const u8) std.Io.Writer.Error!void {
    std.debug.print("neo-godot-backend: framing error: {s}\n", .{detail});
    const body = protocol.buildFramingError(allocator, detail) catch {
        std.debug.print("neo-godot-backend: cannot report framing error: out of memory\n", .{});
        return;
    };
    defer allocator.free(body);
    try protocol.writeFrame(writer, body);
}

/// Serves framed requests until shutdown, a framing error or clean stdin EOF.
pub fn run(allocator: Allocator, reader: *std.Io.Reader, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    return runWithStore(allocator, reader, writer, null, null);
}

/// Serves framed requests with an optional workspace symbol store and metrics
/// registry. Passing a store advertises the `symbols` capability and lets
/// `symbols/*` methods mutate and query it; passing a registry advertises
/// `status` and records per-module timings. Passing null for both keeps the
/// stateless stream unchanged.
pub fn runWithStore(
    allocator: Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    store: ?*symbols.Store,
    registry: ?*metrics.Registry,
) std.Io.Writer.Error!void {
    return runWithDocuments(allocator, reader, writer, store, registry, null);
}

pub fn runWithDocuments(
    allocator: Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    store: ?*symbols.Store,
    registry: ?*metrics.Registry,
    document_store: ?*documents.Store,
) std.Io.Writer.Error!void {
    return runWithWorkspace(allocator, reader, writer, store, registry, document_store, null);
}

pub fn runWithWorkspace(
    allocator: Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    store: ?*symbols.Store,
    registry: ?*metrics.Registry,
    document_store: ?*documents.Store,
    workspace_store: ?*workspaces.Store,
) std.Io.Writer.Error!void {
    _ = try runWithWorkspaceStatus(allocator, reader, writer, store, registry, document_store, workspace_store);
}

pub fn runWithWorkspaceStatus(
    allocator: Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    store: ?*symbols.Store,
    registry: ?*metrics.Registry,
    document_store: ?*documents.Store,
    workspace_store: ?*workspaces.Store,
) std.Io.Writer.Error!u8 {
    var session: @import("lsp.zig").Session = .{};
    defer session.deinit();
    while (true) {
        const frame = protocol.readFrame(reader, allocator) catch |err| {
            try reportFramingError(allocator, writer, framingDetail(err));
            return 1;
        };
        const body = frame orelse return if (session.initialized and !session.stopping) 1 else 0;
        defer allocator.free(body);

        // One frame body end to end: framing is excluded, since it is the
        // read-coalescing layer rather than per-request work.
        const timer = metrics.Timer.start(registry);
        defer timer.finish(.request);

        const result = protocol.handleBodyWithSession(allocator, body, store, registry, document_store, workspace_store, &session) catch {
            // `handleBody` reports allocation failures itself once it has the
            // parsed id; this fallback only covers that report failing too.
            const failure = protocol.buildInternalError(allocator, .null) catch {
                std.debug.print("neo-godot-backend: request failed and the error frame could not be built\n", .{});
                return 1;
            };
            defer allocator.free(failure);
            try protocol.writeFrame(writer, failure);
            continue;
        };
        if (result.exit) return if (session.stopping) 0 else 1;
        defer if (result.client_request) |request| allocator.free(request);
        if (result.response) |response| {
            defer allocator.free(response);
            try protocol.writeFrame(writer, response);
        }
        if (result.client_request) |request| try protocol.writeFrame(writer, request);

        if (result.shutdown) return 0;
    }
}

test "run exits quietly on clean eof" {
    var reader = std.Io.Reader.fixed("");
    var storage: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try run(std.testing.allocator, &reader, &writer);
    try std.testing.expectEqual(@as(usize, 0), writer.end);
}

test "run answers health and keeps reading" {
    var reader = std.Io.Reader.fixed(
        "Content-Length: 27\r\n\r\n{\"id\":1,\"method\":\"health\"}\n" ++
            "Content-Length: 27\r\n\r\n{\"id\":2,\"method\":\"health\"}\n",
    );
    var storage: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try run(std.testing.allocator, &reader, &writer);

    var output = std.Io.Reader.fixed(storage[0..writer.end]);
    var frames: usize = 0;
    while (try protocol.readFrame(&output, std.testing.allocator)) |body| {
        std.testing.allocator.free(body);
        frames += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), frames);
}

test "run reports a framing error and stops" {
    var reader = std.Io.Reader.fixed("Content-Length: nope\r\n\r\n");
    var storage: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try run(std.testing.allocator, &reader, &writer);

    var output = std.Io.Reader.fixed(storage[0..writer.end]);
    const body = (try protocol.readFrame(&output, std.testing.allocator)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "-32700") != null);
    try std.testing.expect((try protocol.readFrame(&output, std.testing.allocator)) == null);
}

test "run answers shutdown and stops" {
    var reader = std.Io.Reader.fixed(
        "Content-Length: 29\r\n\r\n{\"id\":3,\"method\":\"shutdown\"}\n" ++
            "Content-Length: 27\r\n\r\n{\"id\":4,\"method\":\"health\"}\n",
    );
    var storage: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try run(std.testing.allocator, &reader, &writer);

    var output = std.Io.Reader.fixed(storage[0..writer.end]);
    const body = (try protocol.readFrame(&output, std.testing.allocator)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"result\":null") != null);
    try std.testing.expect((try protocol.readFrame(&output, std.testing.allocator)) == null);
}

test "run serves the standard LSP lifecycle and exits only after exit notification" {
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    var workspace = workspaces.Store.init(std.testing.allocator);
    defer workspace.deinit();
    const requests = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///server.gd\",\"version\":1,\"text\":\"var answer = 42\\n\"}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/documentSymbol\",\"params\":{\"textDocument\":{\"uri\":\"file:///server.gd\"}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\",\"params\":null}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
    };
    var frames: std.ArrayList(u8) = .empty;
    defer frames.deinit(std.testing.allocator);
    for (requests) |request| {
        const frame = try protocol.buildFrame(std.testing.allocator, request);
        defer std.testing.allocator.free(frame);
        try frames.appendSlice(std.testing.allocator, frame);
    }
    var reader = std.Io.Reader.fixed(frames.items);
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    try runWithWorkspace(std.testing.allocator, &reader, &writer.writer, null, null, &store, &workspace);
    var output = std.Io.Reader.fixed(writer.written());
    var count: usize = 0;
    while (try protocol.readFrame(&output, std.testing.allocator)) |body| {
        defer std.testing.allocator.free(body);
        if (count == 0) try std.testing.expect(std.mem.indexOf(u8, body, "\"textDocumentSync\"") != null);
        if (count == 1) try std.testing.expect(std.mem.indexOf(u8, body, "gdscript/capabilities") != null);
        if (count == 2) try std.testing.expect(std.mem.indexOf(u8, body, "textDocument/publishDiagnostics") != null);
        if (count == 3) try std.testing.expect(std.mem.indexOf(u8, body, "\"name\":\"answer\"") != null);
        if (count == 4) try std.testing.expect(std.mem.indexOf(u8, body, "\"result\":null") != null);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), count);
}

test "run registers watched files when the client supports dynamic registration" {
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    var workspace = workspaces.Store.init(std.testing.allocator);
    defer workspace.deinit();
    const io = std.Io.Threaded.global_single_threaded.io();
    const cwd = std.Io.Dir.cwd();
    const root_path = cwd.realPathFileAlloc(io, "../test_fixtures/uid", std.testing.allocator) catch
        cwd.realPathFileAlloc(io, "test_fixtures/uid", std.testing.allocator) catch return error.SkipZigTest;
    defer std.testing.allocator.free(root_path);
    const root_uri = try workspace_io.fileUri(std.testing.allocator, root_path);
    defer std.testing.allocator.free(root_uri);
    const initialize = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"rootUri\":\"{s}\",\"capabilities\":{{\"workspace\":{{\"didChangeWatchedFiles\":{{\"dynamicRegistration\":true}}}}}}}}}}",
        .{root_uri},
    );
    defer std.testing.allocator.free(initialize);
    const requests = [_][]const u8{
        initialize,
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"neo-godot/watch-files\",\"result\":null}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\",\"params\":null}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
    };
    var frames: std.ArrayList(u8) = .empty;
    defer frames.deinit(std.testing.allocator);
    for (requests) |request| {
        const frame = try protocol.buildFrame(std.testing.allocator, request);
        defer std.testing.allocator.free(frame);
        try frames.appendSlice(std.testing.allocator, frame);
    }
    var reader = std.Io.Reader.fixed(frames.items);
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    try runWithWorkspace(std.testing.allocator, &reader, &writer.writer, null, null, &store, &workspace);
    var output = std.Io.Reader.fixed(writer.written());
    var count: usize = 0;
    while (try protocol.readFrame(&output, std.testing.allocator)) |body| {
        defer std.testing.allocator.free(body);
        if (count == 1) {
            try std.testing.expect(std.mem.indexOf(u8, body, "gdscript/capabilities") != null);
            try std.testing.expect(std.mem.indexOf(u8, body, "client/registerCapability") == null);
        }
        if (count == 2) try std.testing.expect(std.mem.indexOf(u8, body, "client/registerCapability") != null);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), count);
}

test "runWithStore ingests queries and advertises symbols" {
    var store = symbols.Store.init(std.testing.allocator);
    defer store.deinit();

    const ingest = try protocol.buildFrame(
        std.testing.allocator,
        "{\"id\":1,\"method\":\"symbols/ingest\",\"params\":{\"revision\":2,\"files\":[" ++
            "{\"uri\":\"file:///a.gd\",\"symbols\":[" ++
            "{\"name\":\"alpha\",\"start\":0,\"end\":5}," ++
            "{\"name\":\"alphabet\",\"start\":10,\"end\":18}]}]}}",
    );
    defer std.testing.allocator.free(ingest);
    const query = try protocol.buildFrame(
        std.testing.allocator,
        "{\"id\":2,\"method\":\"symbols/query\",\"params\":{\"revision\":2,\"query\":\"alpha\"}}",
    );
    defer std.testing.allocator.free(query);
    const health = try protocol.buildFrame(std.testing.allocator, "{\"id\":3,\"method\":\"health\"}");
    defer std.testing.allocator.free(health);

    const input = try std.mem.concat(std.testing.allocator, u8, &.{ ingest, query, health });
    defer std.testing.allocator.free(input);

    var reader = std.Io.Reader.fixed(input);
    var storage: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try runWithStore(std.testing.allocator, &reader, &writer, &store, null);

    var output = std.Io.Reader.fixed(storage[0..writer.end]);
    const ingest_body = (try protocol.readFrame(&output, std.testing.allocator)) orelse
        return error.TestUnexpectedResult;
    defer std.testing.allocator.free(ingest_body);
    try std.testing.expect(std.mem.indexOf(u8, ingest_body, "\"revision\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, ingest_body, "\"idsBase64\":\"AQAAAAIAAAA=\"") != null);

    const query_body = (try protocol.readFrame(&output, std.testing.allocator)) orelse
        return error.TestUnexpectedResult;
    defer std.testing.allocator.free(query_body);
    try std.testing.expect(std.mem.indexOf(u8, query_body, "\"idsBase64\":\"AQAAAAIAAAA=\"") != null);

    const health_body = (try protocol.readFrame(&output, std.testing.allocator)) orelse
        return error.TestUnexpectedResult;
    defer std.testing.allocator.free(health_body);
    try std.testing.expect(std.mem.indexOf(u8, health_body, "\"capabilities\":[\"lex\",\"parse\",\"symbols\"]") != null);
    try std.testing.expect((try protocol.readFrame(&output, std.testing.allocator)) == null);
}

test "runWithStore counts requests for the status method" {
    var store = symbols.Store.init(std.testing.allocator);
    defer store.deinit();
    const io = std.Io.Threaded.global_single_threaded.io();
    var registry = metrics.Registry.init(io);

    const lex = try protocol.buildFrame(
        std.testing.allocator,
        "{\"id\":1,\"method\":\"lex\",\"params\":{\"sourceBase64\":\"dgBhAHIA\",\"encoding\":\"utf16le\"}}",
    );
    defer std.testing.allocator.free(lex);
    const status = try protocol.buildFrame(std.testing.allocator, "{\"id\":2,\"method\":\"status\"}");
    defer std.testing.allocator.free(status);
    const input = try std.mem.concat(std.testing.allocator, u8, &.{ lex, status });
    defer std.testing.allocator.free(input);

    var reader = std.Io.Reader.fixed(input);
    var storage: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try runWithStore(std.testing.allocator, &reader, &writer, &store, &registry);

    var output = std.Io.Reader.fixed(storage[0..writer.end]);
    const lex_body = (try protocol.readFrame(&output, std.testing.allocator)) orelse
        return error.TestUnexpectedResult;
    std.testing.allocator.free(lex_body);
    const status_body = (try protocol.readFrame(&output, std.testing.allocator)) orelse
        return error.TestUnexpectedResult;
    defer std.testing.allocator.free(status_body);
    try std.testing.expect(std.mem.indexOf(u8, status_body, "\"requests\":1") != null);
    try std.testing.expectEqual(@as(u64, 1), registry.lexer.requests);
    try std.testing.expectEqual(@as(u64, 2), registry.request.requests);
}
