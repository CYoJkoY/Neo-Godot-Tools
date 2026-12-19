//! Test root for the backend build. Importing each module makes its test
//! blocks reachable, which lifts them out of lazy analysis.

test {
    _ = @import("completion_items.zig");
    _ = @import("language_completions.zig");
    _ = @import("annotation_arguments.zig");
    _ = @import("control_flow.zig");
    _ = @import("container_literal.zig");
    _ = @import("return_diagnostics.zig");
    _ = @import("type_diagnostics.zig");
    _ = @import("scalar_expression.zig");
    _ = @import("workspace_index.zig");
    _ = @import("formatter.zig");
    _ = @import("format_expression.zig");
    _ = @import("generation_diagnostics.zig");
    _ = @import("document_store.zig");
    _ = @import("lexer.zig");
    _ = @import("lsp.zig");
    _ = @import("metrics.zig");
    _ = @import("parser.zig");
    _ = @import("protocol.zig");
    _ = @import("references.zig");
    _ = @import("receiver_expression.zig");
    _ = @import("rename.zig");
    _ = @import("resource_uid.zig");
    _ = @import("scene_metadata.zig");
    _ = @import("scene_binary.zig");
    _ = @import("server.zig");
    _ = @import("symbol_index.zig");
}
