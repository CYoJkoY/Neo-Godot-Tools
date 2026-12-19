//! Native intra-document binding and reference engine.
//!
//! `src/index/bindings.ts` is the contract for the scope model: a root scope,
//! one scope per class and function, parameters and `var`/`const` locals bound
//! inside function scopes, and identifier tokens resolved through the innermost
//! enclosing scope. Member access (`self.member`, `super.member`, `.member`,
//! `Type.member` and `Type.new().member`) resolves through the class symbols of
//! the same document.
//!
//! The engine is deliberately single-document: cross-file references still need
//! the TypeScript workspace index, so callers treat a native answer as complete
//! only within this file.

const std = @import("std");
const Allocator = std.mem.Allocator;

const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const receiver_expression = @import("receiver_expression.zig");
const documents = @import("document_store.zig");

pub const Reference = struct {
    name: []const u16,
    range: parser.Range,
};

pub const Result = struct {
    resolved: bool,
    references: []const Reference,
};

/// The declaration a binding resolves to, with the token range of its name.
pub const Definition = struct {
    name: []const u16,
    range: parser.Range,
};

pub const DefinitionResult = struct {
    resolved: bool,
    definition: ?Definition,
};

/// The declaration a binding resolves to, with the outline metadata hover shows.
pub const Hover = struct {
    name: []const u16,
    detail: []const u16,
    documentation: []const u16 = &.{},
    kind: []const u8,
    range: parser.Range,
};

pub const HoverResult = struct {
    resolved: bool,
    hover: ?Hover,
};

/// Call signature for the function called at an offset.
pub const Signature = struct {
    label: []const u16,
    parameters: []const []const u16,
    active_parameter: usize,
    return_type: ?[]const u16,
};

pub const SignatureResult = struct {
    resolved: bool,
    signature: ?Signature,
};

/// One completion candidate from the same-document binding engine.
///
/// `detail` and `kind` come from the outline symbol when the binding has one,
/// so the editor shows the same label as hover and document symbols.
pub const Completion = struct {
    name: []const u16,
    detail: []const u16,
    kind: []const u8,
    declaration_offset: ?usize = null,
    declaration_uri: ?[]const u8 = null,
};

pub const CompletionResult = struct {
    resolved: bool,
    completions: []const Completion,
};

const ScopeKind = enum { root, class, function };

const Scope = struct {
    kind: ScopeKind,
    range: parser.Range,
    parent: ?usize,
    children: std.ArrayList(usize) = .empty,
    bindings: std.ArrayList(usize) = .empty,
};

const Binding = struct {
    name: []const u16,
    declaration_offset: usize,
    name_offset: usize,
    scope: usize,
};

const ChainLink = struct {
    name: []const u16,
    call: bool,
};

const LambdaScope = struct {
    range: parser.Range,
    body: ?parser.Range,
    parameters: []const parser.Parameter,
};

const CallFrame = struct {
    name: ?usize,
    open: usize,
};

const newline_units = [_]u16{'\n'};

const keywords = [_][]const u8{
    "and",     "as",     "await",    "breakpoint", "break",  "class_name",
    "class",   "const",  "continue", "elif",       "else",   "enum",
    "extends", "false",  "for",      "func",       "if",     "in",
    "is",      "match",  "not",      "null",       "or",     "pass",
    "preload", "return", "self",     "signal",     "static", "super",
    "true",    "var",    "void",     "while",      "when",
};

fn valueEquals(value: []const u16, ascii: []const u8) bool {
    if (value.len != ascii.len) return false;
    for (value, ascii) |unit, byte| {
        if (unit != byte) return false;
    }
    return true;
}

fn startsWith(value: []const u16, prefix: []const u16) bool {
    if (prefix.len > value.len) return false;
    return std.mem.eql(u16, value[0..prefix.len], prefix);
}

fn isKeyword(value: []const u16) bool {
    for (keywords) |keyword| {
        if (valueEquals(value, keyword)) return true;
    }
    return false;
}

fn contains(range: parser.Range, offset: usize) bool {
    return range.start.offset <= offset and offset <= range.end.offset;
}

fn isContainerKind(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "class") or std.mem.eql(u8, kind, "enum");
}

fn tokenText(source: []const u16, token: lexer.Token) []const u16 {
    return switch (token.kind) {
        .newline => &newline_units,
        .eof => &.{},
        else => blk: {
            const end = @min(token.end, source.len);
            const start = @min(token.start, end);
            break :blk source[start..end];
        },
    };
}

fn appendAscii(list: *std.ArrayList(u16), allocator: Allocator, ascii: []const u8) Allocator.Error!void {
    for (ascii) |byte| try list.append(allocator, byte);
}

fn parameterLabel(allocator: Allocator, parameter: parser.Parameter) Allocator.Error![]const u16 {
    var label: std.ArrayList(u16) = .empty;
    try label.appendSlice(allocator, parameter.name);
    if (parameter.type_name) |type_name| {
        try appendAscii(&label, allocator, ": ");
        try label.appendSlice(allocator, type_name);
    }
    if (parameter.default_value) |default_value| {
        try appendAscii(&label, allocator, " = ");
        try label.appendSlice(allocator, default_value);
    }
    return label.toOwnedSlice(allocator);
}

fn signatureLabel(
    allocator: Allocator,
    name: []const u16,
    parameters: []const []const u16,
    return_type: ?[]const u16,
) Allocator.Error![]const u16 {
    var label: std.ArrayList(u16) = .empty;
    try label.appendSlice(allocator, name);
    try label.append(allocator, '(');
    for (parameters, 0..) |parameter, index| {
        if (index > 0) try appendAscii(&label, allocator, ", ");
        try label.appendSlice(allocator, parameter);
    }
    try label.append(allocator, ')');
    if (return_type) |type_name| {
        try appendAscii(&label, allocator, " -> ");
        try label.appendSlice(allocator, type_name);
    }
    return label.toOwnedSlice(allocator);
}

const DeclarationFrame = struct {
    declarations: []const parser.Declaration,
    index: usize = 0,
};

fn findFunction(declarations: []const parser.Declaration, name_offset: usize) ?parser.Declaration {
    var frames: std.ArrayList(DeclarationFrame) = .empty;
    defer frames.deinit(std.heap.page_allocator);
    frames.append(std.heap.page_allocator, .{ .declarations = declarations }) catch return null;
    while (frames.items.len != 0) {
        const frame = &frames.items[frames.items.len - 1];
        if (frame.index == frame.declarations.len) {
            _ = frames.pop();
            continue;
        }
        const declaration = frame.declarations[frame.index];
        frame.index += 1;
        if (declaration.kind == .function and declaration.name_offset == name_offset) return declaration;
        if (declaration.declarations.len != 0) frames.append(std.heap.page_allocator, .{ .declarations = declaration.declarations }) catch return null;
    }
    return null;
}

fn findDeclaration(declarations: []const parser.Declaration, name_offset: usize) ?parser.Declaration {
    var frames: std.ArrayList(DeclarationFrame) = .empty;
    defer frames.deinit(std.heap.page_allocator);
    frames.append(std.heap.page_allocator, .{ .declarations = declarations }) catch return null;
    while (frames.items.len != 0) {
        const frame = &frames.items[frames.items.len - 1];
        if (frame.index == frame.declarations.len) {
            _ = frames.pop();
            continue;
        }
        const declaration = frame.declarations[frame.index];
        frame.index += 1;
        if (declaration.name_offset != null and declaration.name_offset.? == name_offset) return declaration;
        if (declaration.declarations.len != 0) frames.append(std.heap.page_allocator, .{ .declarations = declaration.declarations }) catch return null;
    }
    return null;
}

fn tokenRange(token: lexer.Token) parser.Range {
    return .{
        .start = .{ .offset = token.start, .line = token.line, .character = token.character },
        .end = .{
            .offset = token.end,
            .line = token.line,
            .character = token.character + token.end - token.start,
        },
    };
}

fn tokenAtStart(tokens: []const lexer.Token, offset: usize) ?usize {
    for (tokens, 0..) |token, index| {
        if (token.start == offset) return index;
    }
    return null;
}

fn tokenIs(token: lexer.Token, source: []const u16, kind: lexer.Kind, ascii: []const u8) bool {
    return token.kind == kind and valueEquals(tokenText(source, token), ascii);
}

fn firstTokenAtOrAfter(tokens: []const lexer.Token, offset: usize) usize {
    var low: usize = 0;
    var high: usize = tokens.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (tokens[middle].start < offset) low = middle + 1 else high = middle;
    }
    return low;
}

fn tokenBefore(tokens: []const lexer.Token, offset: usize) ?usize {
    var low: usize = 0;
    var high: usize = tokens.len;
    var result: ?usize = null;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (tokens[middle].start < offset) {
            result = middle;
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    return result;
}

fn previousSignificant(tokens: []const lexer.Token, source: []const u16, index: isize) ?usize {
    var current = index;
    while (current >= 0) {
        const position: usize = @intCast(current);
        const token = tokens[position];
        if (token.kind == .newline or token.kind == .eof) return null;
        if (token.kind == .punctuation and valueEquals(tokenText(source, token), "\\")) {
            current -= 1;
            continue;
        }
        return position;
    }
    return null;
}

fn matchingOpening(tokens: []const lexer.Token, source: []const u16, close_index: usize) ?usize {
    const closer = tokenText(source, tokens[close_index]);
    const opener: []const u8 = if (valueEquals(closer, ")")) "(" else if (valueEquals(closer, "]")) "[" else "{";
    var depth: isize = 0;
    var index: isize = @intCast(close_index);
    while (index >= 0) : (index -= 1) {
        const token = tokens[@intCast(index)];
        if (token.kind != .punctuation) continue;
        const value = tokenText(source, token);
        if (std.mem.eql(u16, value, closer)) {
            depth += 1;
            continue;
        }
        if (!valueEquals(value, opener)) continue;
        depth -= 1;
        if (depth == 0) return @intCast(index);
    }
    return null;
}

fn closingParen(tokens: []const lexer.Token, source: []const u16, open_index: usize) ?usize {
    var depth: isize = 1;
    var index = open_index + 1;
    while (index < tokens.len) : (index += 1) {
        const token = tokens[index];
        if (token.kind == .eof) return null;
        const value = tokenText(source, token);
        if (valueEquals(value, "(")) depth += 1;
        if (valueEquals(value, ")")) {
            depth -= 1;
            if (depth == 0) return index;
        }
    }
    return null;
}

fn lambdaHeaderColon(tokens: []const lexer.Token, source: []const u16, start: usize) ?usize {
    var depth: isize = 0;
    var index = start;
    while (index < tokens.len) : (index += 1) {
        const token = tokens[index];
        if (token.kind == .eof or token.kind == .newline) return null;
        const value = tokenText(source, token);
        if (valueEquals(value, ":") and depth == 0) return index;
        if (valueEquals(value, "(") or valueEquals(value, "[") or valueEquals(value, "{")) depth += 1;
        if (valueEquals(value, ")") or valueEquals(value, "]") or valueEquals(value, "}")) depth -= 1;
    }
    return null;
}

fn inlineBodyEnd(tokens: []const lexer.Token, source: []const u16, start: usize) usize {
    const line = tokens[start].line;
    var depth: isize = 0;
    var last = start;
    var index = start;
    while (index < tokens.len) : (index += 1) {
        const token = tokens[index];
        if (token.kind == .eof or token.kind == .newline or token.line != line) return last;
        const value = tokenText(source, token);
        if (depth == 0 and (valueEquals(value, ")") or valueEquals(value, "]") or valueEquals(value, "}"))) return last;
        if (depth == 0 and valueEquals(value, ",")) return last;
        if (valueEquals(value, ")") or valueEquals(value, "]") or valueEquals(value, "}")) depth -= 1;
        if (valueEquals(value, "(") or valueEquals(value, "[") or valueEquals(value, "{")) depth += 1;
        last = index;
    }
    return last;
}

fn rangeBetweenTokens(tokens: []const lexer.Token, first: usize, last: usize) parser.Range {
    return .{ .start = tokenRange(tokens[first]).start, .end = tokenRange(tokens[last]).end };
}

fn lambdaBodyRange(tokens: []const lexer.Token, source: []const u16, colon_index: usize, parent_indent: usize) ?parser.Range {
    const colon = tokens[colon_index];
    var cursor = colon_index + 1;
    while (cursor < tokens.len and tokens[cursor].kind == .newline) cursor += 1;
    if (cursor >= tokens.len) return null;
    const first = tokens[cursor];
    if (first.kind == .eof) return null;
    if (first.line == colon.line) return rangeBetweenTokens(tokens, cursor, inlineBodyEnd(tokens, source, cursor));
    if (first.indent <= parent_indent) return null;
    var previous_line = first.line;
    var last = cursor;
    var index = cursor + 1;
    while (index < tokens.len) : (index += 1) {
        const token = tokens[index];
        if (token.kind == .eof) break;
        if (token.kind == .newline) {
            previous_line = token.line;
            continue;
        }
        if (token.line != previous_line and token.indent <= parent_indent) break;
        previous_line = token.line;
        last = index;
    }
    return rangeBetweenTokens(tokens, cursor, last);
}

fn lambdaParameters(tokens: []const lexer.Token, source: []const u16, open_index: usize, close_index: usize, allocator: Allocator) Allocator.Error![]const parser.Parameter {
    var parameters: std.ArrayList(parser.Parameter) = .empty;
    var depth: isize = 0;
    var expects_name = true;
    var index = open_index + 1;
    while (index < close_index) : (index += 1) {
        const token = tokens[index];
        const value = tokenText(source, token);
        if (valueEquals(value, "(") or valueEquals(value, "[") or valueEquals(value, "{")) depth += 1;
        if (valueEquals(value, ")") or valueEquals(value, "]") or valueEquals(value, "}")) depth -= 1;
        if (valueEquals(value, ",") and depth == 0) {
            expects_name = true;
            continue;
        }
        if (!expects_name or depth != 0 or token.kind != .identifier) continue;
        expects_name = false;
        try parameters.append(allocator, .{ .name = tokenText(source, token), .range = tokenRange(token) });
    }
    return parameters.toOwnedSlice(allocator);
}

fn readLambdaScope(tokens: []const lexer.Token, source: []const u16, allocator: Allocator, func_index: usize) Allocator.Error!?LambdaScope {
    if (func_index + 1 >= tokens.len) return null;
    const open = tokens[func_index + 1];
    if (!tokenIs(open, source, .punctuation, "(")) return null;
    const close = closingParen(tokens, source, func_index + 1) orelse return null;
    const colon = lambdaHeaderColon(tokens, source, close + 1) orelse return null;
    const body = lambdaBodyRange(tokens, source, colon, tokens[func_index].indent);
    const end = if (body) |range| range.end.offset else tokenRange(tokens[colon]).end.offset;
    return .{
        .range = .{ .start = tokenRange(tokens[func_index]).start, .end = .{
            .offset = end,
            .line = tokenRange(tokens[colon]).end.line,
            .character = tokenRange(tokens[colon]).end.character,
        } },
        .body = body,
        .parameters = try lambdaParameters(tokens, source, func_index + 1, close, allocator),
    };
}

fn lambdasIn(tokens: []const lexer.Token, source: []const u16, allocator: Allocator, start_offset: usize, end_offset: usize) Allocator.Error![]const LambdaScope {
    var found: std.ArrayList(LambdaScope) = .empty;
    if (firstTokenAtOrAfter(tokens, start_offset) >= tokens.len) return found.toOwnedSlice(allocator);
    var index = firstTokenAtOrAfter(tokens, start_offset);
    while (index < tokens.len) {
        const token = tokens[index];
        if (token.start > end_offset) break;
        if (token.kind == .identifier and valueEquals(tokenText(source, token), "func")) {
            if (try readLambdaScope(tokens, source, allocator, index)) |lambda| {
                try found.append(allocator, lambda);
                index = firstTokenAtOrAfter(tokens, lambda.range.end.offset);
                continue;
            }
        }
        index += 1;
    }
    return found.toOwnedSlice(allocator);
}

pub const BindingSnapshot = struct {
    tokens: []const lexer.Token,
    declarations: []const ?usize,
};

pub fn bindingSnapshot(allocator: Allocator, document: *const documents.Document) Allocator.Error!BindingSnapshot {
    var engine = try Engine.init(allocator, document);
    try engine.build();
    const declarations = try allocator.alloc(?usize, engine.tokens.len);
    for (engine.resolved.items, 0..) |binding, index| {
        declarations[index] = if (binding) |resolved| engine.bindings.items[resolved].name_offset else null;
    }
    return .{ .tokens = engine.tokens, .declarations = declarations };
}

const Engine = struct {
    allocator: Allocator,
    source: []const u16,
    tokens: []const lexer.Token,
    parsed: parser.ParseResult,
    symbols: []const documents.Symbol,
    scopes: std.ArrayList(Scope) = .empty,
    bindings: std.ArrayList(Binding) = .empty,
    resolved: std.ArrayList(?usize) = .empty,

    fn init(
        allocator: Allocator,
        document: *const documents.Document,
    ) Allocator.Error!Engine {
        return .{
            .allocator = allocator,
            .source = document.source,
            .tokens = try lexer.lex(allocator, document.source),
            .parsed = document.parsed,
            .symbols = document.symbols,
        };
    }

    fn build(self: *Engine) Allocator.Error!void {
        const root = try self.createScope(self.parsed.script.range, .root, null);
        try self.addSymbols(root, null);
        try self.visitDeclarations(self.parsed.script.declarations, root);
        try self.resolved.resize(self.allocator, self.tokens.len);
        for (self.resolved.items) |*entry| entry.* = null;
        for (self.tokens, 0..) |token, index| {
            if (token.kind != .identifier) continue;
            const value = tokenText(self.source, token);
            if (isKeyword(value)) continue;
            self.resolved.items[index] = self.resolveToken(index);
        }
    }

    fn createScope(self: *Engine, range: parser.Range, kind: ScopeKind, parent: ?usize) Allocator.Error!usize {
        const index = self.scopes.items.len;
        try self.scopes.append(self.allocator, .{ .kind = kind, .range = range, .parent = parent });
        if (parent) |owner| try self.scopes.items[owner].children.append(self.allocator, index);
        return index;
    }

    fn addBinding(self: *Engine, scope: usize, name: []const u16, declaration_offset: usize, name_offset: usize) Allocator.Error!usize {
        const index = self.bindings.items.len;
        try self.bindings.append(self.allocator, .{
            .name = name,
            .declaration_offset = declaration_offset,
            .name_offset = name_offset,
            .scope = scope,
        });
        try self.scopes.items[scope].bindings.append(self.allocator, index);
        return index;
    }

    fn addSymbols(self: *Engine, scope: usize, class_symbol: ?usize) Allocator.Error!void {
        for (self.symbols, 0..) |symbol, index| {
            const belongs = if (class_symbol) |owner|
                self.belongsToScope(index, owner)
            else
                symbol.parent == null or self.belongsToScope(index, null);
            if (!belongs) continue;
            _ = try self.addBinding(scope, symbol.name, symbol.range.start.offset, symbol.name_offset);
        }
    }

    /// Whether `symbol_index` is declared directly in `owner`, or inside an
    /// enum nested in it. Enum members belong to the scope that owns the enum.
    fn belongsToScope(self: *Engine, symbol_index: usize, owner: ?usize) bool {
        var current = self.symbols[symbol_index].parent;
        while (current) |parent| {
            if (owner) |index| {
                if (parent == index) return true;
            } else if (self.symbols[parent].parent == null and isContainerKind(self.symbols[parent].kind)) {
                return true;
            }
            if (!std.mem.eql(u8, self.symbols[parent].kind, "enum")) return false;
            current = self.symbols[parent].parent;
        }
        return false;
    }

    fn addParameters(self: *Engine, scope: usize, parameters: []const parser.Parameter) Allocator.Error!void {
        for (parameters) |parameter| {
            _ = try self.addBinding(scope, parameter.name, parameter.range.start.offset, parameter.range.start.offset);
        }
    }

    fn addLocalDeclarations(self: *Engine, body: parser.Range, scope: usize, excluded: []const parser.Range) Allocator.Error!void {
        const first = firstTokenAtOrAfter(self.tokens, body.start.offset);
        const from = if (first > 0) first - 1 else 0;
        const to = firstTokenAtOrAfter(self.tokens, body.end.offset + 1);
        var index = from;
        while (index < to) : (index += 1) {
            const token = self.tokens[index];
            if (token.kind != .identifier or index == 0) continue;
            const previous = self.tokens[index - 1];
            if (previous.line != token.line) continue;
            const previous_value = tokenText(self.source, previous);
            if (!valueEquals(previous_value, "var") and !valueEquals(previous_value, "const")) continue;
            if (token.start < body.start.offset or token.end > body.end.offset) continue;
            var skip = false;
            for (excluded) |range| {
                if (contains(range, token.start)) {
                    skip = true;
                    break;
                }
            }
            if (skip) continue;
            _ = try self.addBinding(scope, tokenText(self.source, token), token.start, token.start);
        }
    }

    fn addLambda(self: *Engine, lambda: LambdaScope, parent: usize) Allocator.Error!void {
        const scope = try self.createScope(lambda.range, .function, parent);
        try self.addParameters(scope, lambda.parameters);
        const body = lambda.body orelse return;
        const nested = try lambdasIn(self.tokens, self.source, self.allocator, body.start.offset, body.end.offset);
        var excluded: std.ArrayList(parser.Range) = .empty;
        for (nested) |child| {
            if (child.body) |range| try excluded.append(self.allocator, range);
        }
        try self.addLocalDeclarations(body, scope, excluded.items);
        for (nested) |child| try self.addLambda(child, scope);
    }

    fn addLambdas(self: *Engine, range: parser.Range, parent: usize) Allocator.Error!void {
        const lambdas = try lambdasIn(self.tokens, self.source, self.allocator, range.start.offset, range.end.offset);
        for (lambdas) |lambda| try self.addLambda(lambda, parent);
    }

    fn classSymbolFor(self: *Engine, declaration: parser.Declaration) ?usize {
        for (self.symbols, 0..) |symbol, index| {
            if (!std.mem.eql(u8, symbol.kind, "class")) continue;
            if (symbol.range.start.offset == declaration.range.start.offset) return index;
        }
        return null;
    }

    fn visitDeclarations(self: *Engine, declarations: []const parser.Declaration, parent: usize) Allocator.Error!void {
        const Frame = struct {
            declarations: []const parser.Declaration,
            parent: usize,
            index: usize = 0,
        };
        var frames: std.ArrayList(Frame) = .empty;
        defer frames.deinit(self.allocator);
        try frames.append(self.allocator, .{ .declarations = declarations, .parent = parent });
        while (frames.items.len != 0) {
            const frame = &frames.items[frames.items.len - 1];
            if (frame.index == frame.declarations.len) {
                _ = frames.pop();
                continue;
            }
            const declaration = frame.declarations[frame.index];
            frame.index += 1;
            const owner = frame.parent;
            if (declaration.kind == .class) {
                const class_symbol = self.classSymbolFor(declaration);
                const scope = try self.createScope(declaration.range, .class, owner);
                try self.addSymbols(scope, class_symbol);
                try frames.append(self.allocator, .{ .declarations = declaration.declarations, .parent = scope });
                continue;
            }
            if (declaration.kind == .function) {
                const scope = try self.createScope(declaration.range, .function, owner);
                try self.addParameters(scope, declaration.parameters);
                if (declaration.body_range) |body| {
                    const nested = try lambdasIn(self.tokens, self.source, self.allocator, body.start.offset, body.end.offset);
                    var excluded: std.ArrayList(parser.Range) = .empty;
                    for (nested) |lambda| {
                        if (lambda.body) |range| try excluded.append(self.allocator, range);
                    }
                    try self.addLocalDeclarations(body, scope, excluded.items);
                }
                try self.addLambdas(declaration.range, scope);
                continue;
            }
            try self.addLambdas(declaration.range, owner);
        }
    }

    fn innermostScope(self: *Engine, offset: usize) usize {
        var scope: usize = 0;
        while (true) {
            const child = self.childContaining(self.scopes.items[scope].children.items, offset);
            if (child) |index| {
                scope = index;
                continue;
            }
            return scope;
        }
    }

    fn childContaining(self: *Engine, children: []const usize, offset: usize) ?usize {
        var candidate: ?usize = null;
        for (children) |child| {
            if (self.scopes.items[child].range.start.offset <= offset) candidate = child;
        }
        const index = candidate orelse return null;
        return if (contains(self.scopes.items[index].range, offset)) index else null;
    }

    fn findBinding(self: *Engine, scope: usize, name: []const u16, offset: usize) ?usize {
        var first: ?usize = null;
        var last_before: ?usize = null;
        for (self.scopes.items[scope].bindings.items) |binding_index| {
            const binding = self.bindings.items[binding_index];
            if (!std.mem.eql(u16, binding.name, name)) continue;
            if (!contains(self.scopes.items[binding.scope].range, offset)) continue;
            if (first == null) first = binding_index;
            if (binding.declaration_offset <= offset) last_before = binding_index;
        }
        return last_before orelse first;
    }

    fn resolveBinding(self: *Engine, offset: usize, name: []const u16, allow_function_scopes: bool) ?usize {
        var scope = self.innermostScope(offset);
        while (true) {
            if (allow_function_scopes or self.scopes.items[scope].kind != .function) {
                if (self.findBinding(scope, name, offset)) |binding| return binding;
            }
            scope = self.scopes.items[scope].parent orelse break;
        }
        return null;
    }

    fn resolveToken(self: *Engine, index: usize) ?usize {
        if (receiver_expression.isNodePathSegment(self.source, self.tokens, index)) return null;
        const token = self.tokens[index];
        const value = tokenText(self.source, token);
        if (index > 0 and tokenIs(self.tokens[index - 1], self.source, .punctuation, ".")) {
            return self.memberAfterDot(index);
        }
        return self.resolveBinding(token.start, value, true);
    }

    fn startsStatement(self: *Engine, dot_offset: usize) bool {
        const index = tokenBefore(self.tokens, dot_offset) orelse return true;
        const token = self.tokens[index];
        if (token.kind == .newline or token.kind == .eof) return true;
        if (token.kind != .punctuation) return false;
        const value = tokenText(self.source, token);
        return valueEquals(value, ":") or valueEquals(value, "{");
    }

    fn memberAfterDot(self: *Engine, index: usize) ?usize {
        const token = self.tokens[index];
        const dot = self.tokens[index - 1];
        if (self.startsStatement(dot.start)) {
            const member = self.resolveSuperMember(token.start, tokenText(self.source, token)) orelse return null;
            return self.bindingIndexForSymbol(member);
        }
        const previous_previous = if (index >= 2) tokenText(self.source, self.tokens[index - 2]) else &[_]u16{};
        if (valueEquals(previous_previous, "self")) {
            if (self.resolveBinding(token.start, tokenText(self.source, token), false)) |binding| return binding;
            return self.chainMember(token, dot.start);
        }
        if (valueEquals(previous_previous, "super")) {
            const member = self.resolveSuperMember(token.start, tokenText(self.source, token)) orelse return null;
            return self.bindingIndexForSymbol(member);
        }
        return self.chainMember(token, dot.start);
    }

    fn chainMember(self: *Engine, token: lexer.Token, dot_offset: usize) ?usize {
        const chain = self.parseChainEndingAt(dot_offset) orelse return null;
        const owner = self.chainClass(chain, token.start) orelse return null;
        const member = self.findClassMember(owner, tokenText(self.source, token), &.{}) orelse return null;
        return self.bindingIndexForSymbol(member);
    }

    fn bindingIndexForSymbol(self: *Engine, symbol_index: usize) ?usize {
        const offset = self.symbols[symbol_index].name_offset;
        for (self.bindings.items, 0..) |binding, index| {
            if (binding.name_offset == offset) return index;
        }
        return null;
    }

    fn parseChainEndingAt(self: *Engine, end_offset: usize) ?[]const ChainLink {
        var links: std.ArrayList(ChainLink) = .empty;
        const before = tokenBefore(self.tokens, end_offset) orelse return null;
        var current = previousSignificant(self.tokens, self.source, @intCast(before));
        while (current) |index| {
            const token = self.tokens[index];
            const value = tokenText(self.source, token);
            if (token.kind == .punctuation and valueEquals(value, "]")) return null;
            if (token.kind == .punctuation and valueEquals(value, ")")) {
                const open = matchingOpening(self.tokens, self.source, index) orelse return null;
                const callee = previousSignificant(self.tokens, self.source, @as(isize, @intCast(open)) - 1) orelse return null;
                if (self.tokens[callee].kind != .identifier) return null;
                links.append(self.allocator, .{ .name = tokenText(self.source, self.tokens[callee]), .call = true }) catch return null;
                const after = previousSignificant(self.tokens, self.source, @as(isize, @intCast(callee)) - 1);
                if (after) |position| {
                    if (tokenIs(self.tokens[position], self.source, .punctuation, ".")) {
                        current = previousSignificant(self.tokens, self.source, @as(isize, @intCast(position)) - 1);
                        continue;
                    }
                }
                break;
            }
            if (token.kind == .identifier) {
                links.append(self.allocator, .{ .name = value, .call = false }) catch return null;
                const after = previousSignificant(self.tokens, self.source, @as(isize, @intCast(index)) - 1);
                if (after) |position| {
                    if (tokenIs(self.tokens[position], self.source, .punctuation, ".")) {
                        current = previousSignificant(self.tokens, self.source, @as(isize, @intCast(position)) - 1);
                        continue;
                    }
                }
                break;
            }
            return null;
        }
        if (links.items.len == 0) return null;
        std.mem.reverse(ChainLink, links.items);
        return links.items;
    }

    fn chainClass(self: *Engine, chain: []const ChainLink, offset: usize) ?usize {
        var current: ?usize = null;
        for (chain, 0..) |link, index| {
            current = if (index == 0) self.chainStart(link, offset) else self.chainStep(current, link, offset);
        }
        return current;
    }

    fn chainStart(self: *Engine, link: ChainLink, offset: usize) ?usize {
        const named = self.namedClass(link.name, offset);
        if (named != null or link.call) return named;
        if (valueEquals(link.name, "self")) return self.containingClass(offset);
        return null;
    }

    fn chainStep(self: *Engine, current: ?usize, link: ChainLink, offset: usize) ?usize {
        const owner = current orelse return null;
        if (link.call and valueEquals(link.name, "new")) return owner;
        const member = self.findClassMember(owner, link.name, &.{}) orelse return null;
        if (link.call) return null;
        const type_name = self.symbols[member].name;
        return self.namedClass(type_name, offset);
    }

    fn containingClass(self: *Engine, offset: usize) ?usize {
        var innermost: ?usize = null;
        var script_class: ?usize = null;
        for (self.symbols, 0..) |symbol, index| {
            if (std.mem.eql(u8, symbol.kind, "class_name")) {
                if (symbol.parent == null) script_class = index;
                continue;
            }
            if (!std.mem.eql(u8, symbol.kind, "class")) continue;
            if (!contains(symbol.range, offset)) continue;
            if (innermost == null or symbol.range.start.offset > self.symbols[innermost.?].range.start.offset) innermost = index;
        }
        return innermost orelse script_class;
    }

    fn namedClass(self: *Engine, name: []const u16, offset: usize) ?usize {
        var enclosing: ?usize = null;
        var top_level: ?usize = null;
        var count: usize = 0;
        var only: ?usize = null;
        for (self.symbols, 0..) |symbol, index| {
            if (!isContainerKind(symbol.kind)) continue;
            if (!std.mem.eql(u16, symbol.name, name)) continue;
            count += 1;
            only = index;
            if (contains(symbol.range, offset) and (enclosing == null or symbol.range.start.offset > self.symbols[enclosing.?].range.start.offset)) {
                enclosing = index;
            }
            if (symbol.parent == null and top_level == null) top_level = index;
        }
        if (enclosing) |index| return index;
        if (top_level) |index| return index;
        if (count == 1) return only;
        var class_name_symbol: ?usize = null;
        var class_name_count: usize = 0;
        for (self.symbols, 0..) |symbol, index| {
            if (!std.mem.eql(u8, symbol.kind, "class_name")) continue;
            if (!std.mem.eql(u16, symbol.name, name)) continue;
            class_name_count += 1;
            class_name_symbol = index;
        }
        if (class_name_count == 1) return class_name_symbol;
        return null;
    }

    fn symbolBelongsTo(self: *Engine, symbol_index: usize, class_index: usize) bool {
        var current = self.symbols[symbol_index].parent;
        while (current) |parent| {
            if (parent == class_index) return true;
            current = self.symbols[parent].parent;
        }
        return false;
    }

    fn findClassMember(self: *Engine, class_index: usize, name: []const u16, visited: []const usize) ?usize {
        for (visited) |entry| {
            if (entry == class_index) return null;
        }
        const class_symbol = self.symbols[class_index];
        const is_class_name = std.mem.eql(u8, class_symbol.kind, "class_name");
        for (self.symbols, 0..) |symbol, index| {
            if (!std.mem.eql(u16, symbol.name, name)) continue;
            if (std.mem.eql(u8, symbol.kind, "class_name")) continue;
            const belongs = if (is_class_name) symbol.parent == null else self.symbolBelongsTo(index, class_index);
            if (belongs) return index;
        }
        var extended: std.ArrayList(usize) = .empty;
        extended.appendSlice(self.allocator, visited) catch return null;
        extended.append(self.allocator, class_index) catch return null;
        const reference = self.extendsReference(class_index);
        const normalized = reference orelse return null;
        const base = self.namedClass(normalized, class_symbol.range.start.offset) orelse return null;
        return self.findClassMember(base, name, extended.items);
    }

    fn extendsReference(self: *Engine, class_index: usize) ?[]const u16 {
        const symbol = self.symbols[class_index];
        if (std.mem.eql(u8, symbol.kind, "class_name")) {
            for (self.parsed.script.declarations) |declaration| {
                if (declaration.kind == .extends) return declaration.name;
            }
            return null;
        }
        for (self.parsed.script.declarations) |declaration| {
            if (declaration.kind != .class) continue;
            if (declaration.range.start.offset != symbol.range.start.offset) continue;
            return declaration.extends_name;
        }
        return null;
    }

    fn resolveSuperMember(self: *Engine, offset: usize, name: []const u16) ?usize {
        const containing = self.containingClass(offset);
        const reference = if (containing) |class_index|
            self.extendsReference(class_index)
        else blk: {
            for (self.parsed.script.declarations) |declaration| {
                if (declaration.kind == .extends) break :blk declaration.name;
            }
            break :blk null;
        };
        const normalized = reference orelse return null;
        if (valueEquals(normalized, "res://") or endsWith(normalized, ".gd")) return null;
        const base = self.namedClass(normalized, offset) orelse return null;
        const member = self.findClassMember(base, name, &.{});
        return member;
    }

    fn sameBinding(self: *Engine, left: usize, right: usize) bool {
        const left_binding = self.bindings.items[left];
        const right_binding = self.bindings.items[right];
        if (left == right) return true;
        if (left_binding.name_offset != right_binding.name_offset) return false;
        return std.mem.eql(u16, left_binding.name, right_binding.name);
    }

    fn symbolForBinding(self: *Engine, binding: Binding) ?documents.Symbol {
        for (self.symbols) |symbol| {
            if (symbol.name_offset != binding.name_offset) continue;
            if (!std.mem.eql(u16, symbol.name, binding.name)) continue;
            return symbol;
        }
        return null;
    }

    fn appendCompletion(
        self: *Engine,
        completions: *std.ArrayList(Completion),
        seen: *std.ArrayList([]const u16),
        candidate: Completion,
    ) Allocator.Error!void {
        for (seen.items) |existing| {
            if (std.mem.eql(u16, existing, candidate.name)) return;
        }
        try seen.append(self.allocator, candidate.name);
        var item = candidate;
        if (item.detail.len == 0) item.detail = item.name;
        try completions.append(self.allocator, item);
    }

    /// Members of `class_index` and its declared base classes, filtered by
    /// `prefix` and deduplicated by name. Derived entries win over inherited
    /// ones because the class is visited before its base.
    fn collectMembers(
        self: *Engine,
        class_index: usize,
        prefix: []const u16,
        offset: usize,
        completions: *std.ArrayList(Completion),
        seen: *std.ArrayList([]const u16),
        visited: *std.ArrayList(usize),
    ) Allocator.Error!void {
        for (visited.items) |entry| {
            if (entry == class_index) return;
        }
        try visited.append(self.allocator, class_index);
        const class_symbol = self.symbols[class_index];
        const is_class_name = std.mem.eql(u8, class_symbol.kind, "class_name");
        for (self.symbols, 0..) |symbol, index| {
            if (!startsWith(symbol.name, prefix)) continue;
            if (std.mem.eql(u8, symbol.kind, "class_name")) continue;
            const belongs = if (is_class_name) symbol.parent == null else self.symbolBelongsTo(index, class_index);
            if (!belongs) continue;
            try self.appendCompletion(completions, seen, .{ .name = symbol.name, .detail = symbol.detail, .kind = symbol.kind, .declaration_offset = symbol.name_offset });
        }
        const reference = self.extendsReference(class_index) orelse return;
        if (valueEquals(reference, "res://") or endsWith(reference, ".gd")) return;
        const base = self.namedClass(reference, offset) orelse return;
        try self.collectMembers(base, prefix, offset, completions, seen, visited);
    }

    /// Same-document completion at `offset`.
    ///
    /// After a dot the receiver chain selects a class and its members are
    /// listed; otherwise every binding visible from the innermost scope is
    /// listed in scope order. The result is intentionally a subset of the
    /// TypeScript completion list: workspace symbols and builtins stay with
    /// the host index.
    fn completion(self: *Engine, offset: usize) Allocator.Error!CompletionResult {
        var prefix: []const u16 = &.{};
        var prefix_start = offset;
        for (self.tokens) |token| {
            if (token.kind != .identifier) continue;
            if (token.start <= offset and offset <= token.end) {
                const text = tokenText(self.source, token);
                prefix = text;
                prefix_start = token.start;
                break;
            }
        }
        var completions: std.ArrayList(Completion) = .empty;
        var seen: std.ArrayList([]const u16) = .empty;
        if (tokenBefore(self.tokens, prefix_start)) |before| {
            const previous = self.tokens[before];
            if (tokenIs(previous, self.source, .punctuation, ".")) {
                var owner: ?usize = null;
                const before_dot = if (before > 0)
                    previousSignificant(self.tokens, self.source, @as(isize, @intCast(before)) - 1)
                else
                    null;
                if (before_dot) |index| {
                    const value = tokenText(self.source, self.tokens[index]);
                    if (valueEquals(value, "self")) {
                        owner = self.containingClass(prefix_start);
                    } else if (valueEquals(value, "super")) {
                        const containing = self.containingClass(prefix_start);
                        const reference = if (containing) |class_index|
                            self.extendsReference(class_index)
                        else blk: {
                            for (self.parsed.script.declarations) |declaration| {
                                if (declaration.kind == .extends) break :blk declaration.name;
                            }
                            break :blk null;
                        };
                        if (reference) |name| {
                            if (!valueEquals(name, "res://") and !endsWith(name, ".gd"))
                                owner = self.namedClass(name, prefix_start);
                        }
                    }
                }
                if (owner == null) {
                    if (self.parseChainEndingAt(previous.start)) |chain|
                        owner = self.chainClass(chain, prefix_start);
                }
                if (owner) |class_index| {
                    var visited: std.ArrayList(usize) = .empty;
                    try self.collectMembers(class_index, prefix, prefix_start, &completions, &seen, &visited);
                }
                return .{
                    .resolved = completions.items.len > 0,
                    .completions = try completions.toOwnedSlice(self.allocator),
                };
            }
        }
        var scope = self.innermostScope(offset);
        while (true) {
            for (self.scopes.items[scope].bindings.items) |binding_index| {
                const binding = self.bindings.items[binding_index];
                if (!startsWith(binding.name, prefix)) continue;
                var detail = binding.name;
                var kind: []const u8 = "variable";
                if (self.symbolForBinding(binding)) |symbol| {
                    detail = symbol.detail;
                    kind = symbol.kind;
                }
                try self.appendCompletion(&completions, &seen, .{ .name = binding.name, .detail = detail, .kind = kind, .declaration_offset = binding.name_offset });
            }
            scope = self.scopes.items[scope].parent orelse break;
        }
        return .{
            .resolved = completions.items.len > 0,
            .completions = try completions.toOwnedSlice(self.allocator),
        };
    }

    fn query(self: *Engine, offset: usize, include_declaration: bool) Allocator.Error!Result {
        var word_index: ?usize = null;
        for (self.tokens, 0..) |token, index| {
            if (token.kind != .identifier) continue;
            if (token.start <= offset and offset <= token.end) {
                word_index = index;
                break;
            }
        }
        const index = word_index orelse return .{ .resolved = false, .references = &.{} };
        const token = self.tokens[index];
        const binding = self.resolveBinding(token.start, tokenText(self.source, token), true) orelse
            return .{ .resolved = false, .references = &.{} };
        const name_offset = self.bindings.items[binding].name_offset;
        var references: std.ArrayList(Reference) = .empty;
        for (self.tokens, 0..) |candidate, candidate_index| {
            const resolved = self.resolved.items[candidate_index] orelse continue;
            if (!self.sameBinding(resolved, binding)) continue;
            if (!include_declaration and candidate.start == name_offset) continue;
            try references.append(self.allocator, .{
                .name = tokenText(self.source, candidate),
                .range = tokenRange(candidate),
            });
        }
        return .{ .resolved = true, .references = try references.toOwnedSlice(self.allocator) };
    }

    /// The declaration of the binding under `offset`, if the token resolves.
    fn definition(self: *Engine, offset: usize) DefinitionResult {
        var word_index: ?usize = null;
        for (self.tokens, 0..) |token, index| {
            if (token.kind != .identifier) continue;
            if (token.start <= offset and offset <= token.end) {
                word_index = index;
                break;
            }
        }
        const index = word_index orelse return .{ .resolved = false, .definition = null };
        const binding_index = self.resolved.items[index] orelse
            return .{ .resolved = false, .definition = null };
        const binding = self.bindings.items[binding_index];
        const declaration = tokenAtStart(self.tokens, binding.name_offset) orelse
            return .{ .resolved = false, .definition = null };
        return .{
            .resolved = true,
            .definition = .{ .name = binding.name, .range = tokenRange(self.tokens[declaration]) },
        };
    }

    /// Outline metadata for the declaration of the binding under `offset`.
    fn hover(self: *Engine, offset: usize) HoverResult {
        var word_index: ?usize = null;
        for (self.tokens, 0..) |token, index| {
            if (token.kind != .identifier) continue;
            if (token.start <= offset and offset <= token.end) {
                word_index = index;
                break;
            }
        }
        const index = word_index orelse return .{ .resolved = false, .hover = null };
        const binding_index = self.resolved.items[index] orelse
            return .{ .resolved = false, .hover = null };
        const binding = self.bindings.items[binding_index];
        const declaration = tokenAtStart(self.tokens, binding.name_offset) orelse
            return .{ .resolved = false, .hover = null };
        const documentation = if (findDeclaration(self.parsed.script.declarations, binding.name_offset)) |node| node.documentation else &.{};
        var detail: []const u16 = binding.name;
        var kind: []const u8 = "variable";
        for (self.symbols) |symbol| {
            if (symbol.name_offset != binding.name_offset) continue;
            if (!std.mem.eql(u16, symbol.name, binding.name)) continue;
            detail = symbol.detail;
            kind = symbol.kind;
            break;
        }
        return .{
            .resolved = true,
            .hover = .{
                .name = binding.name,
                .detail = detail,
                .documentation = documentation,
                .kind = kind,
                .range = tokenRange(self.tokens[declaration]),
            },
        };
    }

    /// The innermost open call at `offset` and how many top-level arguments
    /// precede the cursor. Parentheses grouped inside the argument list keep
    /// the outer named call, mirroring the TypeScript call scanner.
    fn callAt(self: *Engine, offset: usize) Allocator.Error!?CallFrame {
        var frames: std.ArrayList(CallFrame) = .empty;
        defer frames.deinit(self.allocator);
        var pending: ?usize = null;
        for (self.tokens, 0..) |token, index| {
            if (token.start >= offset) break;
            switch (token.kind) {
                .identifier => pending = index,
                .newline => {},
                .punctuation => {
                    const text = tokenText(self.source, token);
                    if (valueEquals(text, "(")) {
                        try frames.append(self.allocator, .{ .name = pending, .open = index });
                        pending = null;
                    } else if (valueEquals(text, ")")) {
                        if (frames.items.len > 0) _ = frames.pop();
                        pending = null;
                    } else {
                        pending = null;
                    }
                },
                else => pending = null,
            }
        }
        var index = frames.items.len;
        while (index > 0) {
            index -= 1;
            if (frames.items[index].name != null) return frames.items[index];
        }
        return null;
    }

    fn activeParameter(self: *Engine, open_index: usize, offset: usize) usize {
        var depth: usize = 0;
        var separators: usize = 0;
        var index = open_index + 1;
        while (index < self.tokens.len) : (index += 1) {
            const token = self.tokens[index];
            if (token.start >= offset) break;
            if (token.kind != .punctuation) continue;
            const text = tokenText(self.source, token);
            if (valueEquals(text, "(") or valueEquals(text, "[") or valueEquals(text, "{")) {
                depth += 1;
            } else if (valueEquals(text, ")") or valueEquals(text, "]") or valueEquals(text, "}")) {
                if (depth > 0) depth -= 1;
            } else if (depth == 0 and valueEquals(text, ",")) {
                separators += 1;
            }
        }
        return separators;
    }

    fn signature(self: *Engine, offset: usize) Allocator.Error!SignatureResult {
        const call = (try self.callAt(offset)) orelse return .{ .resolved = false, .signature = null };
        const name_index = call.name orelse return .{ .resolved = false, .signature = null };
        const binding_index = self.resolved.items[name_index] orelse
            return .{ .resolved = false, .signature = null };
        const binding = self.bindings.items[binding_index];
        const result = try declarationSignature(self.allocator, self.parsed.script.declarations, binding.name_offset, self.activeParameter(call.open, offset));
        return .{ .resolved = result != null, .signature = result };
    }
};

fn declarationSignature(allocator: Allocator, declarations: []const parser.Declaration, offset: usize, active_parameter: usize) Allocator.Error!?Signature {
    const declaration = findFunction(declarations, offset) orelse return null;
    const labels = try allocator.alloc([]const u16, declaration.parameters.len);
    for (declaration.parameters, 0..) |parameter, index| labels[index] = try parameterLabel(allocator, parameter);
    return .{
        .label = try signatureLabel(allocator, declaration.name orelse &.{}, labels, declaration.return_type),
        .parameters = labels,
        .active_parameter = if (labels.len == 0) 0 else @min(active_parameter, labels.len - 1),
        .return_type = declaration.return_type,
    };
}

pub fn signatureForDeclaration(allocator: Allocator, document: *const documents.Document, offset: usize, active_parameter: usize) Allocator.Error!?Signature {
    return declarationSignature(allocator, document.parsed.script.declarations, offset, active_parameter);
}

fn endsWith(value: []const u16, ascii: []const u8) bool {
    if (value.len < ascii.len) return false;
    return valueEquals(value[value.len - ascii.len ..], ascii);
}

/// Finds the references of the binding under `offset` in one resident document.
pub fn referencesAt(
    allocator: Allocator,
    document: *const documents.Document,
    offset: usize,
    include_declaration: bool,
) Allocator.Error!Result {
    var engine = try Engine.init(allocator, document);
    defer allocator.free(engine.tokens);
    try engine.build();
    return engine.query(offset, include_declaration);
}

/// Finds the declaration of the binding under `offset` in one resident document.
pub fn definitionAt(
    allocator: Allocator,
    document: *const documents.Document,
    offset: usize,
) Allocator.Error!DefinitionResult {
    var engine = try Engine.init(allocator, document);
    defer allocator.free(engine.tokens);
    try engine.build();
    return engine.definition(offset);
}

/// Finds the declaration outline entry of the binding under `offset`.
pub fn hoverAt(
    allocator: Allocator,
    document: *const documents.Document,
    offset: usize,
) Allocator.Error!HoverResult {
    var engine = try Engine.init(allocator, document);
    defer allocator.free(engine.tokens);
    try engine.build();
    return engine.hover(offset);
}

/// Finds the call signature under `offset` in one resident document.
pub fn signatureAt(
    allocator: Allocator,
    document: *const documents.Document,
    offset: usize,
) Allocator.Error!SignatureResult {
    var engine = try Engine.init(allocator, document);
    defer allocator.free(engine.tokens);
    try engine.build();
    return engine.signature(offset);
}

pub const CallContext = struct { name_offset: usize, active_parameter: usize };

pub fn callContextAt(allocator: Allocator, document: *const documents.Document, offset: usize) Allocator.Error!?CallContext {
    var engine = try Engine.init(allocator, document);
    defer allocator.free(engine.tokens);
    const call = (try engine.callAt(offset)) orelse return null;
    const name = call.name orelse return null;
    return .{ .name_offset = engine.tokens[name].start, .active_parameter = engine.activeParameter(call.open, offset) };
}

/// Lists same-document completion candidates at `offset`.
pub fn completionAt(
    allocator: Allocator,
    document: *const documents.Document,
    offset: usize,
) Allocator.Error!CompletionResult {
    var engine = try Engine.init(allocator, document);
    defer allocator.free(engine.tokens);
    try engine.build();
    return engine.completion(offset);
}

fn parseTestDocument(store: *documents.Store, source: []const u8) !*const documents.Document {
    const units = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, source);
    defer std.testing.allocator.free(units);
    _ = try store.put("file:///test.gd", units, 1);
    return store.get("file:///test.gd", 1);
}

fn expectReferenceOffsets(arena: Allocator, result: Result, expected: []const usize) !void {
    try std.testing.expect(result.resolved);
    try std.testing.expectEqual(expected.len, result.references.len);
    for (expected, result.references) |offset, reference| {
        _ = arena;
        try std.testing.expectEqual(offset, reference.range.start.offset);
    }
}

test "parameter shadows a member and self access stays on the member" {
    const source =
        "class_name Player\n" ++
        "var health: int\n" ++
        "func heal(health: int) -> void:\n" ++
        "\thealth += 1\n" ++
        "\tself.health = health\n";
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, source);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parameter = sourceIndexOf(source, "health += 1");
    const result = try referencesAt(arena.allocator(), document, parameter, true);
    try expectReferenceOffsets(arena.allocator(), result, &.{
        sourceIndexOf(source, "health: int)"),
        parameter,
        sourceIndexOf(source, "= health") + 2,
    });
}

test "same-named locals in separate functions stay independent" {
    const source =
        "func first() -> void:\n" ++
        "\tvar value = 1\n" ++
        "\tvalue += 1\n" ++
        "func second() -> void:\n" ++
        "\tvar value = 2\n" ++
        "\tvalue += 2\n";
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, source);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const first = try referencesAt(arena.allocator(), document, sourceIndexOf(source, "value += 1"), true);
    try expectReferenceOffsets(arena.allocator(), first, &.{
        sourceIndexOf(source, "value = 1"),
        sourceIndexOf(source, "value += 1"),
    });
    const second = try referencesAt(arena.allocator(), document, sourceIndexOf(source, "value += 2"), true);
    try expectReferenceOffsets(arena.allocator(), second, &.{
        sourceIndexOf(source, "value = 2"),
        sourceIndexOf(source, "value += 2"),
    });
}

test "member access through self and a class chain" {
    const source =
        "class Worker:\n" ++
        "\tvar speed := 1\n" ++
        "\tfunc run() -> void:\n" ++
        "\t\tself.speed = 2\n" ++
        "func use() -> void:\n" ++
        "\tWorker.new().run()\n";
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, source);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try referencesAt(arena.allocator(), document, sourceIndexOf(source, "speed = 2"), true);
    try expectReferenceOffsets(arena.allocator(), result, &.{
        sourceIndexOf(source, "speed := 1"),
        sourceIndexOf(source, "speed = 2"),
    });
}

test "super member access resolves base class member" {
    const source =
        "class Base:\n" ++
        "\tvar speed = 1\n" ++
        "class Player extends Base:\n" ++
        "\tfunc run() -> void:\n" ++
        "\t\tsuper.speed = 2\n";
    var store: documents.Store = .init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, source);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try referencesAt(arena.allocator(), document, sourceIndexOf(source, "speed = 2"), true);
    try expectReferenceOffsets(arena.allocator(), result, &.{
        sourceIndexOf(source, "speed = 1"),
        sourceIndexOf(source, "speed = 2"),
    });
}

test "lambda parameters and locals form their own scope" {
    const source =
        "func outer() -> void:\n" ++
        "\tvar value := 1\n" ++
        "\tvar callback := func(value: int):\n" ++
        "\t\treturn value\n" ++
        "\tvalue += 1\n";
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, source);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const inner = try referencesAt(arena.allocator(), document, sourceIndexOf(source, "return value") + "return ".len, true);
    try expectReferenceOffsets(arena.allocator(), inner, &.{
        sourceIndexOf(source, "value: int"),
        sourceIndexOf(source, "return value") + "return ".len,
    });
    const outer = try referencesAt(arena.allocator(), document, sourceIndexOf(source, "value += 1"), true);
    try expectReferenceOffsets(arena.allocator(), outer, &.{
        sourceIndexOf(source, "value := 1"),
        sourceIndexOf(source, "value += 1"),
    });
}

fn expectDefinitionOffset(result: DefinitionResult, expected: usize) !void {
    try std.testing.expect(result.resolved);
    const definition = result.definition orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(expected, definition.range.start.offset);
}

test "definition resolves parameters members and lambdas to their declaration" {
    const source =
        "class_name Player\n" ++
        "var health: int\n" ++
        "func heal(health: int) -> void:\n" ++
        "\thealth += 1\n" ++
        "\tself.health = health\n" ++
        "\tvar callback := func(inner: int):\n" ++
        "\t\treturn inner\n";
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, source);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const parameter = try definitionAt(arena.allocator(), document, sourceIndexOf(source, "health += 1"));
    try expectDefinitionOffset(parameter, sourceIndexOf(source, "health: int)"));

    const member = try definitionAt(arena.allocator(), document, sourceIndexOf(source, "self.health") + "self.".len);
    try expectDefinitionOffset(member, sourceIndexOf(source, "health: int\n"));

    const lambda_parameter = try definitionAt(arena.allocator(), document, sourceIndexOf(source, "return inner") + "return ".len);
    try expectDefinitionOffset(lambda_parameter, sourceIndexOf(source, "inner: int"));
}

test "deeply nested class declarations build without consuming the native stack" {
    const depth = 2048;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(std.testing.allocator);
    for (0..depth) |level| {
        try source.appendNTimes(std.testing.allocator, '\t', level);
        try source.appendSlice(std.testing.allocator, "class Nested:\n");
    }
    try source.appendNTimes(std.testing.allocator, '\t', depth);
    try source.appendSlice(std.testing.allocator, "var leaf: int\n");

    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, source.items);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const definition = try definitionAt(arena.allocator(), document, sourceIndexOf(source.items, "leaf: int"));
    try expectDefinitionOffset(definition, sourceIndexOf(source.items, "leaf: int"));
}

test "hover reports the declaration detail and kind of the resolved binding" {
    const source =
        "class_name Player\n" ++
        "## Health points remaining.\n" ++
        "var health: int\n" ++
        "func heal(health: int) -> void:\n" ++
        "\thealth += 1\n" ++
        "\tself.health = health\n";
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, source);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const parameter = try hoverAt(arena.allocator(), document, sourceIndexOf(source, "health += 1"));
    try std.testing.expect(parameter.resolved);
    const parameter_hover = parameter.hover orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("variable", parameter_hover.kind);
    try std.testing.expectEqual(sourceIndexOf(source, "health: int)"), parameter_hover.range.start.offset);

    const member = try hoverAt(arena.allocator(), document, sourceIndexOf(source, "self.health") + "self.".len);
    try std.testing.expect(member.resolved);
    const member_hover = member.hover orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("variable", member_hover.kind);
    try std.testing.expectEqual(sourceIndexOf(source, "health: int\n"), member_hover.range.start.offset);
    try std.testing.expectEqualStrings("Health points remaining.", try std.unicode.utf16LeToUtf8Alloc(arena.allocator(), member_hover.documentation));
}

test "signature reports parameters and the active argument at the cursor" {
    const source =
        "func heal(amount: int, target: Node = null) -> void:\n" ++
        "\tpass\n" ++
        "func run():\n" ++
        "\theal(1, )\n";
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, source);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try signatureAt(arena.allocator(), document, sourceIndexOf(source, "heal(1, ") + "heal(1, ".len);
    try std.testing.expect(result.resolved);
    const signature = result.signature orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(
        u16,
        std.unicode.utf8ToUtf16LeStringLiteral("heal(amount: int, target: Node = null) -> void"),
        signature.label,
    );
    try std.testing.expectEqual(@as(usize, 1), signature.active_parameter);
    try std.testing.expectEqual(@as(usize, 2), signature.parameters.len);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("target: Node = null"), signature.parameters[1]);
}

test "signature keeps the outer call across grouping parentheses and nested arguments" {
    const source =
        "func outer(values: Array, flag: bool) -> void:\n" ++
        "\tpass\n" ++
        "func inner(first: int, second: int) -> void:\n" ++
        "\tpass\n" ++
        "func run():\n" ++
        "\touter(inner(1, 2), (3 + 4), )\n";
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, source);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const nested = try signatureAt(arena.allocator(), document, sourceIndexOf(source, "inner(1, ") + "inner(1, ".len);
    try std.testing.expect(nested.resolved);
    const nested_signature = nested.signature orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("inner(first: int, second: int) -> void"), nested_signature.label);
    try std.testing.expectEqual(@as(usize, 1), nested_signature.active_parameter);

    const outer = try signatureAt(arena.allocator(), document, sourceIndexOf(source, "(3 + 4), ") + "(3 + 4), ".len);
    try std.testing.expect(outer.resolved);
    const outer_signature = outer.signature orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("outer(values: Array, flag: bool) -> void"), outer_signature.label);
    try std.testing.expectEqual(@as(usize, 1), outer_signature.active_parameter);
}

fn expectCompletion(result: CompletionResult, name: []const u8, kind: []const u8) !void {
    const expected = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, name);
    defer std.testing.allocator.free(expected);
    for (result.completions) |completion| {
        try std.testing.expect(completion.detail.len > 0);
        if (!std.mem.eql(u16, completion.name, expected)) continue;
        try std.testing.expectEqualStrings(kind, completion.kind);
        return;
    }
    return error.TestUnexpectedResult;
}

fn expectNoCompletion(result: CompletionResult, name: []const u8) !void {
    const unexpected = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, name);
    defer std.testing.allocator.free(unexpected);
    for (result.completions) |completion| {
        try std.testing.expect(!std.mem.eql(u16, completion.name, unexpected));
    }
}

test "completion lists scoped bindings and filters by the typed prefix" {
    const source =
        "class_name Player\n" ++
        "var health: int\n" ++
        "func heal(amount: int) -> void:\n" ++
        "\tvar local := amount\n" ++
        "\tself.he\n" ++
        "\tlocal = 1\n";
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, source);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const named_class = try completionAt(arena.allocator(), document, sourceIndexOf(source, "Player"));
    try std.testing.expect(named_class.resolved);
    try expectCompletion(named_class, "Player", "class_name");

    const member = try completionAt(arena.allocator(), document, sourceIndexOf(source, "self.he") + "self.he".len);
    try std.testing.expect(member.resolved);
    try expectCompletion(member, "health", "variable");
    try expectCompletion(member, "heal", "function");

    const local = try completionAt(arena.allocator(), document, sourceIndexOf(source, "local = 1") + "loc".len);
    try std.testing.expect(local.resolved);
    try expectCompletion(local, "local", "variable");
}

test "completion follows super and constructor member chains" {
    const source =
        "class Base:\n" ++
        "\tvar speed := 1\n" ++
        "class Player extends Base:\n" ++
        "\tfunc run() -> void:\n" ++
        "\t\tsuper.sp\n" ++
        "func use() -> void:\n" ++
        "\tPlayer.new().sp\n";
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, source);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const inherited = try completionAt(arena.allocator(), document, sourceIndexOf(source, "super.sp") + "super.sp".len);
    try std.testing.expect(inherited.resolved);
    try expectCompletion(inherited, "speed", "variable");

    const constructed = try completionAt(arena.allocator(), document, sourceIndexOf(source, "Player.new().sp") + "Player.new().sp".len);
    try std.testing.expect(constructed.resolved);
    try expectCompletion(constructed, "speed", "variable");
}

test "completion filters by the whole identifier containing the cursor" {
    const source =
        "func run():\n" ++
        "\tvar value := 1\n" ++
        "\tvar other := 2\n" ++
        "\tval\n";
    var store = documents.Store.init(std.testing.allocator);
    defer store.deinit();
    const document = try parseTestDocument(&store, source);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const token_start = sourceIndexOf(source, "\tval\n") + 1;

    const at_start = try completionAt(arena.allocator(), document, token_start);
    try std.testing.expect(at_start.resolved);
    try expectCompletion(at_start, "value", "variable");
    try expectNoCompletion(at_start, "other");

    const in_middle = try completionAt(arena.allocator(), document, token_start + 1);
    try std.testing.expect(in_middle.resolved);
    try expectCompletion(in_middle, "value", "variable");
    try expectNoCompletion(in_middle, "other");
}

fn sourceIndexOf(source: []const u8, needle: []const u8) usize {
    return std.mem.indexOf(u8, source, needle) orelse std.debug.panic("missing needle: {s}", .{needle});
}
