//! Deep module: JSON-RPC 2.0 over LSP Content-Length framing and wire types.
//!
//! Hides all HTTP-style header parsing, framing limits, JSON encoding/decoding,
//! and LSP wire representations behind a narrow 4-operation interface over
//! `std.Io.Reader` / `std.Io.Writer` (works identically on stdio and in-memory).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const uri_mod = @import("uri.zig");

const Transport = @This();

/// Hard cap to prevent OOM from corrupted or hostile Content-Length headers (64 MiB).
const max_message_bytes: usize = 64 * 1024 * 1024;
/// Maximum HTTP header lines (including stray blank lines) tolerated per frame.
const max_header_lines: usize = 64;
/// High-water mark above which reusable read/write buffers shrink back to avoid permanent pinning.
const scratch_shrink_threshold: usize = 1024 * 1024;

gpa: Allocator,
in: *Reader,
out: *Writer,
/// Reusable serialization buffer to eliminate per-response heap churn.
scratch: std.Io.Writer.Allocating,
/// Reusable read payload buffer to eliminate per-request heap churn in synchronous loops.
read_buf: std.ArrayList(u8) = .empty,

pub fn init(gpa: Allocator, in: *Reader, out: *Writer) Transport {
    return .{
        .gpa = gpa,
        .in = in,
        .out = out,
        .scratch = .init(gpa),
    };
}

pub fn deinit(self: *Transport) void {
    self.scratch.deinit();
    self.read_buf.deinit(self.gpa);
}

pub const ReadError = error{
    InvalidHeader,
    MissingContentLength,
    MessageTooLarge,
    ReadFailed,
    StreamTooLong,
    EndOfStream,
    OutOfMemory,
};

fn readContentLength(in: *Reader) ReadError!?usize {
    var content_length: ?usize = null;
    var saw_any_header = false;
    var lines_read: usize = 0;

    while (true) {
        lines_read += 1;
        if (lines_read > max_header_lines) return error.InvalidHeader;

        const line = in.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => {
                if (!saw_any_header) return null;
                return error.EndOfStream;
            },
            error.StreamTooLong => return error.StreamTooLong,
            error.ReadFailed => return error.ReadFailed,
        };

        const trimmed = std.mem.trimEnd(u8, line, "\r\n");
        if (trimmed.len == 0) {
            if (!saw_any_header) continue; // tolerate stray blank lines between frames
            break;
        }
        saw_any_header = true;

        const colon = std.mem.findScalar(u8, trimmed, ':') orelse return error.InvalidHeader;
        const name = std.mem.trim(u8, trimmed[0..colon], " \t");
        const value = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");

        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
            const parsed = std.fmt.parseInt(usize, value, 10) catch return error.InvalidHeader;
            if (parsed > max_message_bytes) return error.MessageTooLarge;
            content_length = parsed;
        }
    }

    return content_length orelse return error.MissingContentLength;
}

/// Reads the next framed LSP JSON payload into `self.read_buf` (zero per-message heap churn).
/// Returned slice is valid until the next `readRawMessage()` or `deinit()`.
/// Returns `null` on clean EOF before any header bytes are read.
pub fn readRawMessage(self: *Transport) ReadError!?[]const u8 {
    const len = (try readContentLength(self.in)) orelse return null;
    if (self.read_buf.capacity > scratch_shrink_threshold and len <= scratch_shrink_threshold / 4) {
        self.read_buf.clearAndFree(self.gpa);
    }
    try self.read_buf.resize(self.gpa, len);
    self.in.readSliceAll(self.read_buf.items) catch |err| switch (err) {
        error.EndOfStream => return error.EndOfStream,
        error.ReadFailed => return error.ReadFailed,
    };
    return self.read_buf.items;
}

/// Reads the next framed LSP JSON payload into caller-owned `gpa` memory (for cross-thread handoff).
pub fn readMessageAlloc(in: *Reader, gpa: Allocator) ReadError!?[]u8 {
    const len = (try readContentLength(in)) orelse return null;
    const payload = try gpa.alloc(u8, len);
    errdefer gpa.free(payload);
    in.readSliceAll(payload) catch |err| switch (err) {
        error.EndOfStream => return error.EndOfStream,
        error.ReadFailed => return error.ReadFailed,
    };
    return payload;
}

fn finishScratchWrite(self: *Transport) Writer.Error!void {
    try self.writeRawMessage(self.scratch.written());
    if (self.scratch.writer.buffer.len > scratch_shrink_threshold) {
        self.scratch.deinit();
        self.scratch = .init(self.gpa);
    }
}

/// Writes a pre-serialized JSON payload with LSP `Content-Length` framing.
fn writeRawMessage(self: *Transport, payload: []const u8) Writer.Error!void {
    try self.out.print("Content-Length: {d}\r\n\r\n", .{payload.len});
    try self.out.writeAll(payload);
    try self.out.flush();
}

/// Serializes and sends a JSON-RPC 2.0 success response.
pub fn writeResponse(self: *Transport, id: RequestId, result: anytype) !void {
    self.scratch.clearRetainingCapacity();
    var jw: std.json.Stringify = .{
        .writer = &self.scratch.writer,
        .options = .{ .emit_null_optional_fields = false },
    };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try jw.objectField("id");
    try writeRequestId(&jw, id);
    try jw.objectField("result");
    try jw.write(result);
    try jw.endObject();
    try self.finishScratchWrite();
}

/// Serializes and sends a JSON-RPC 2.0 error response.
pub fn writeError(self: *Transport, id: ?RequestId, code: ErrorCode, message: []const u8) !void {
    self.scratch.clearRetainingCapacity();
    var jw: std.json.Stringify = .{
        .writer = &self.scratch.writer,
        .options = .{ .emit_null_optional_fields = false },
    };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try jw.objectField("id");
    if (id) |req_id| {
        try writeRequestId(&jw, req_id);
    } else {
        try jw.write(null);
    }
    try jw.objectField("error");
    try jw.beginObject();
    try jw.objectField("code");
    try jw.write(@backingInt(code));
    try jw.objectField("message");
    try jw.write(message);
    try jw.endObject();
    try jw.endObject();
    try self.finishScratchWrite();
}

/// Serializes and sends a JSON-RPC 2.0 server notification.
pub fn writeNotification(self: *Transport, method: []const u8, params: anytype) !void {
    self.scratch.clearRetainingCapacity();
    var jw: std.json.Stringify = .{
        .writer = &self.scratch.writer,
        .options = .{ .emit_null_optional_fields = false },
    };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try jw.objectField("method");
    try jw.write(method);
    try jw.objectField("params");
    try jw.write(params);
    try jw.endObject();
    try self.finishScratchWrite();
}

/// Serializes and sends a JSON-RPC 2.0 server-to-client request (e.g. `workspace/diagnostic/refresh`).
pub fn writeRequest(self: *Transport, id: RequestId, method: []const u8, params: anytype) !void {
    self.scratch.clearRetainingCapacity();
    var jw: std.json.Stringify = .{
        .writer = &self.scratch.writer,
        .options = .{ .emit_null_optional_fields = false },
    };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try jw.objectField("id");
    try writeRequestId(&jw, id);
    try jw.objectField("method");
    try jw.write(method);
    try jw.objectField("params");
    try jw.write(params);
    try jw.endObject();
    try self.finishScratchWrite();
}

fn writeRequestId(jw: *std.json.Stringify, id: RequestId) !void {
    switch (id) {
        .integer => |n| try jw.write(n),
        .string => |s| try jw.write(s),
    }
}

// -----------------------------------------------------------------------------
// LSP / JSON-RPC 2.0 Wire Types
// -----------------------------------------------------------------------------

pub const RequestId = union(enum) {
    integer: i64,
    string: []const u8,

    pub fn fromJson(value: std.json.Value) ?RequestId {
        return switch (value) {
            .integer => |n| .{ .integer = n },
            .string => |s| .{ .string = s },
            else => null,
        };
    }
};

pub const ErrorCode = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    internal_error = -32603,
    server_not_initialized = -32002,
    request_cancelled = -32800,
    content_modified = -32801,
};

pub const Position = uri_mod.Position;
pub const Range = uri_mod.Range;

pub const Location = struct {
    uri: []const u8,
    range: Range,
};

pub const DiagnosticSeverity = enum(u8) {
    @"error" = 1,
    warning = 2,
    information = 3,
    hint = 4,

    pub fn jsonStringify(self: DiagnosticSeverity, jw: anytype) !void {
        try jw.write(@backingInt(self));
    }
};

pub const DiagnosticTag = enum(u8) {
    unnecessary = 1,
    deprecated = 2,

    pub fn jsonStringify(self: DiagnosticTag, jw: anytype) !void {
        try jw.write(@backingInt(self));
    }
};

pub const DiagnosticRelatedInformation = struct {
    location: Location,
    message: []const u8,
};

pub const Diagnostic = struct {
    range: Range,
    severity: DiagnosticSeverity = .@"error",
    code: ?[]const u8 = null,
    source: []const u8 = "zls",
    message: []const u8,
    tags: ?[]const DiagnosticTag = null,
    relatedInformation: ?[]const DiagnosticRelatedInformation = null,
};

pub const PublishDiagnosticsParams = struct {
    uri: []const u8,
    version: ?i64 = null,
    diagnostics: []const Diagnostic,
};

pub const MarkupContent = struct {
    kind: []const u8 = "markdown",
    value: []const u8,
};

pub const Hover = struct {
    contents: MarkupContent,
    range: ?Range = null,
};

pub const CompletionItemKind = enum(u8) {
    text = 1,
    method = 2,
    function = 3,
    constructor = 4,
    field = 5,
    variable = 6,
    class = 7,
    interface = 8,
    module = 9,
    property = 10,
    unit = 11,
    value = 12,
    @"enum" = 13,
    keyword = 14,
    snippet = 15,
    color = 16,
    file = 17,
    reference = 18,
    folder = 19,
    enum_member = 20,
    constant = 21,
    @"struct" = 22,
    event = 23,
    operator = 24,
    type_parameter = 25,

    pub fn jsonStringify(self: CompletionItemKind, jw: anytype) !void {
        try jw.write(@backingInt(self));
    }
};

pub const CompletionResolveData = struct {
    docId: u32,
    declIndex: u32,
    docRevision: u64 = 0,
};

pub const CompletionItem = struct {
    label: []const u8,
    kind: CompletionItemKind,
    detail: ?[]const u8 = null,
    documentation: ?MarkupContent = null,
    sortText: ?[]const u8 = null,
    filterText: ?[]const u8 = null,
    insertText: ?[]const u8 = null,
    insertTextFormat: ?u8 = null,
    textEdit: ?TextEdit = null,
    additionalTextEdits: ?[]const TextEdit = null,
    data: ?CompletionResolveData = null,
};

pub const CompletionList = struct {
    isIncomplete: bool = false,
    items: []const CompletionItem,
};

pub const DocumentDiagnosticReport = union(enum) {
    full: struct {
        resultId: []const u8,
        items: []const Diagnostic,
    },
    unchanged: struct {
        resultId: []const u8,
    },

    pub fn jsonStringify(self: DocumentDiagnosticReport, jw: anytype) !void {
        try jw.beginObject();
        switch (self) {
            .full => |f| {
                try jw.objectField("kind");
                try jw.write("full");
                try jw.objectField("resultId");
                try jw.write(f.resultId);
                try jw.objectField("items");
                try jw.write(f.items);
            },
            .unchanged => |u| {
                try jw.objectField("kind");
                try jw.write("unchanged");
                try jw.objectField("resultId");
                try jw.write(u.resultId);
            },
        }
        try jw.endObject();
    }
};

pub const ParameterInformation = struct {
    label: []const u8,
    documentation: ?MarkupContent = null,
};

pub const SignatureInformation = struct {
    label: []const u8,
    documentation: ?MarkupContent = null,
    parameters: ?[]const ParameterInformation = null,
    activeParameter: ?u32 = null,
};

pub const SignatureHelp = struct {
    signatures: []const SignatureInformation,
    activeSignature: ?u32 = 0,
    activeParameter: ?u32 = 0,
};

pub const InlayHintKind = enum(u8) {
    type = 1,
    parameter = 2,

    pub fn jsonStringify(self: InlayHintKind, jw: anytype) !void {
        try jw.write(@backingInt(self));
    }
};

pub const InlayHintLabelPart = struct {
    value: []const u8,
    tooltip: ?[]const u8 = null,
    location: ?Location = null,
};

pub const InlayHintLabel = union(enum) {
    string: []const u8,
    parts: []const InlayHintLabelPart,

    pub fn jsonStringify(self: InlayHintLabel, jw: anytype) !void {
        switch (self) {
            .string => |s| try jw.write(s),
            .parts => |p| try jw.write(p),
        }
    }
};

pub const InlayHint = struct {
    position: Position,
    label: InlayHintLabel,
    kind: ?InlayHintKind = null,
    paddingLeft: ?bool = null,
    paddingRight: ?bool = null,
};

pub const PrepareRenameResult = struct {
    range: Range,
    placeholder: []const u8,
};

pub const DocumentHighlightKind = enum(u8) {
    text = 1,
    read = 2,
    write = 3,

    pub fn jsonStringify(self: DocumentHighlightKind, jw: anytype) !void {
        try jw.write(@backingInt(self));
    }
};

pub const DocumentHighlight = struct {
    range: Range,
    kind: ?DocumentHighlightKind = null,
};

pub const FoldingRange = struct {
    startLine: u32,
    startCharacter: ?u32 = null,
    endLine: u32,
    endCharacter: ?u32 = null,
    kind: ?[]const u8 = null,
};

pub const SymbolKind = enum(u8) {
    file = 1,
    module = 2,
    namespace = 3,
    package = 4,
    class = 5,
    method = 6,
    property = 7,
    field = 8,
    constructor = 9,
    @"enum" = 10,
    interface = 11,
    function = 12,
    variable = 13,
    constant = 14,
    string = 15,
    number = 16,
    boolean = 17,
    array = 18,
    object = 19,
    key = 20,
    null_kind = 21,
    enum_member = 22,
    @"struct" = 23,
    event = 24,
    operator = 25,
    type_parameter = 26,

    pub fn jsonStringify(self: SymbolKind, jw: anytype) !void {
        try jw.write(@backingInt(self));
    }
};

pub const DocumentSymbol = struct {
    name: []const u8,
    detail: ?[]const u8 = null,
    kind: SymbolKind,
    range: Range,
    selectionRange: Range,
    children: ?[]const DocumentSymbol = null,
};

pub const SymbolInformation = struct {
    name: []const u8,
    kind: SymbolKind,
    location: Location,
    containerName: ?[]const u8 = null,
};

pub const TextEdit = struct {
    range: Range,
    newText: []const u8,
};

pub const FileEdits = struct {
    uri: []const u8,
    edits: []const TextEdit,
};

pub const WorkspaceEdit = struct {
    files: []const FileEdits,

    pub fn jsonStringify(self: WorkspaceEdit, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("changes");
        try jw.beginObject();
        for (self.files) |f| {
            try jw.objectField(f.uri);
            try jw.write(f.edits);
        }
        try jw.endObject();
        try jw.endObject();
    }
};

pub const CodeAction = struct {
    title: []const u8,
    kind: ?[]const u8 = null,
    diagnostics: ?[]const Diagnostic = null,
    isPreferred: ?bool = null,
    edit: ?WorkspaceEdit = null,
};

pub const SelectionRange = struct {
    range: Range,
    parent: ?*const SelectionRange = null,
};

pub const DocumentLink = struct {
    range: Range,
    target: ?[]const u8 = null,
    tooltip: ?[]const u8 = null,
};

pub const Command = struct {
    title: []const u8,
    command: []const u8,
    arguments: ?[]const []const u8 = null,
};

pub const CodeLens = struct {
    range: Range,
    command: ?Command = null,
};

pub const CallHierarchyItem = struct {
    name: []const u8,
    kind: SymbolKind,
    detail: ?[]const u8 = null,
    uri: []const u8,
    range: Range,
    selectionRange: Range,
};

pub const CallHierarchyIncomingCall = struct {
    from: CallHierarchyItem,
    fromRanges: []const Range,
};

pub const CallHierarchyOutgoingCall = struct {
    to: CallHierarchyItem,
    fromRanges: []const Range,
};

pub const SemanticTokens = struct {
    data: []const u32,
};

/// Canonical semantic token legend indices shared by Server capabilities and Features.
pub const semantic_token_types = [_][]const u8{
    "namespace",
    "type",
    "struct",
    "enum",
    "enumMember",
    "function",
    "method",
    "parameter",
    "variable",
    "property",
    "keyword",
    "number",
    "string",
    "operator",
    "builtin",
};

pub const SemanticTokenType = enum(u32) {
    namespace = 0,
    type = 1,
    @"struct" = 2,
    @"enum" = 3,
    enum_member = 4,
    function = 5,
    method = 6,
    parameter = 7,
    variable = 8,
    property = 9,
    keyword = 10,
    number = 11,
    string = 12,
    operator = 13,
    builtin = 14,
};

/// Standard LSP semantic token modifiers shared by Server capabilities and Features.
pub const semantic_token_modifiers = [_][]const u8{
    "declaration",
    "readonly",
    "static",
    "defaultLibrary",
};

pub const SemanticTokenModifier = enum(u5) {
    declaration = 0,
    readonly = 1,
    static = 2,
    default_library = 3,

    pub fn bit(self: SemanticTokenModifier) u32 {
        return @as(u32, 1) << @backingInt(self);
    }
};

comptime {
    if (semantic_token_types.len != @typeInfo(SemanticTokenType).@"enum".field_names.len) {
        @compileError("semantic_token_types legend length must match SemanticTokenType enum");
    }
    if (semantic_token_modifiers.len != @typeInfo(SemanticTokenModifier).@"enum".field_names.len) {
        @compileError("semantic_token_modifiers legend length must match SemanticTokenModifier enum");
    }
}

pub const UriError = uri_mod.UriError;
pub const uriToPath = uri_mod.uriToPath;
pub const pathToUri = uri_mod.pathToUri;

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "Transport round-trip framing and JSON-RPC responses" {
    const gpa = std.testing.allocator;

    const frame = "Content-Length: 27\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":1}\r\n!";
    var in_reader: Reader = .fixed(frame);
    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var transport = Transport.init(gpa, &in_reader, &out_buf.writer);
    defer transport.deinit();

    const msg = (try transport.readRawMessage()).?;
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1}\r\n!", msg);

    // Clean EOF returns null
    try std.testing.expectEqual(@as(?[]const u8, null), try transport.readRawMessage());

    // Write a structured response and verify it parses cleanly back through Transport
    try transport.writeResponse(.{ .integer = 42 }, Hover{
        .contents = .{ .value = "**ok**" },
    });

    var resp_reader: Reader = .fixed(out_buf.written());
    var dummy_out: std.Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var verify_t = Transport.init(gpa, &resp_reader, &dummy_out.writer);
    defer verify_t.deinit();

    const resp_json = (try verify_t.readRawMessage()).?;
    try std.testing.expect(std.mem.find(u8, resp_json, "\"id\":42") != null);
    try std.testing.expect(std.mem.find(u8, resp_json, "**ok**") != null);
}

test "URI path conversion preserves percent encoding and rejects non-file schemes" {
    const gpa = std.testing.allocator;
    const path = try uriToPath(gpa, "file:///Users/gdc/my%20project/src/main.zig");
    defer gpa.free(path);
    try std.testing.expectEqualStrings("/Users/gdc/my project/src/main.zig", path);

    const localhost_path = try uriToPath(gpa, "file://localhost/Users/gdc/a.zig");
    defer gpa.free(localhost_path);
    try std.testing.expectEqualStrings("/Users/gdc/a.zig", localhost_path);

    try std.testing.expectError(error.UnsupportedUriScheme, uriToPath(gpa, "untitled:Untitled-1"));
    try std.testing.expectError(error.UnsupportedUriScheme, uriToPath(gpa, "git:/src/main.zig"));

    const uri = try pathToUri(gpa, path);
    defer gpa.free(uri);
    try std.testing.expectEqualStrings("file:///Users/gdc/my%20project/src/main.zig", uri);
}

test "Transport serializes WorkspaceEdit, CodeAction, InlayHint, DocumentHighlight, and SignatureHelp" {
    const gpa = std.testing.allocator;
    var empty_in: Reader = .fixed("");
    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var transport = Transport.init(gpa, &empty_in, &out_buf.writer);
    defer transport.deinit();

    const edits = [_]TextEdit{.{
        .range = .{
            .start = .{ .line = 1, .character = 0 },
            .end = .{ .line = 1, .character = 0 },
        },
        .newText = "    _ = x;\n",
    }};
    const files = [_]FileEdits{.{
        .uri = "file:///tmp/a.zig",
        .edits = &edits,
    }};
    const actions = [_]CodeAction{.{
        .title = "Discard unused 'x'",
        .kind = "quickfix",
        .isPreferred = true,
        .edit = .{ .files = &files },
    }};
    try transport.writeResponse(.{ .string = "req-1" }, &actions);
    try std.testing.expect(std.mem.find(u8, out_buf.written(), "\"changes\":{\"file:///tmp/a.zig\"") != null);
    try std.testing.expect(std.mem.find(u8, out_buf.written(), "\"isPreferred\":true") != null);

    // Verify recursive SelectionRange & CallHierarchy serialization
    out_buf.clearRetainingCapacity();
    const outer_sr: SelectionRange = .{
        .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 5, .character = 1 } },
    };
    const inner_sr: SelectionRange = .{
        .range = .{ .start = .{ .line = 1, .character = 4 }, .end = .{ .line = 1, .character = 9 } },
        .parent = &outer_sr,
    };
    try transport.writeResponse(.{ .integer = 7 }, &[_]SelectionRange{inner_sr});
    try std.testing.expect(std.mem.find(u8, out_buf.written(), "\"parent\":{\"range\":") != null);

    // Verify InlayHint (both string & clickable parts), DocumentHighlight, SignatureHelp, and CallHierarchyItem
    out_buf.clearRetainingCapacity();
    const parts = [_]InlayHintLabelPart{
        .{ .value = ": " },
        .{
            .value = "User",
            .location = .{
                .uri = "file:///tmp/user.zig",
                .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 4 } },
            },
        },
    };
    const hints = [_]InlayHint{
        .{
            .position = .{ .line = 2, .character = 10 },
            .label = .{ .parts = &parts },
            .kind = .type,
        },
        .{
            .position = .{ .line = 3, .character = 12 },
            .label = .{ .string = "count: " },
            .kind = .parameter,
            .paddingRight = true,
        },
    };
    try transport.writeResponse(.{ .integer = 8 }, &hints);
    try std.testing.expect(std.mem.find(u8, out_buf.written(), "\"kind\":1") != null);
    try std.testing.expect(std.mem.find(u8, out_buf.written(), "\"kind\":2") != null);
    try std.testing.expect(std.mem.find(u8, out_buf.written(), "\"value\":\"User\"") != null);
    try std.testing.expect(std.mem.find(u8, out_buf.written(), "\"label\":\"count: \"") != null);

    out_buf.clearRetainingCapacity();
    const highlights = [_]DocumentHighlight{
        .{
            .range = .{ .start = .{ .line = 1, .character = 4 }, .end = .{ .line = 1, .character = 7 } },
            .kind = .write,
        },
    };
    try transport.writeResponse(.{ .integer = 9 }, &highlights);
    try std.testing.expect(std.mem.find(u8, out_buf.written(), "\"kind\":3") != null);

    out_buf.clearRetainingCapacity();
    const params_info = [_]ParameterInformation{
        .{ .label = "a: i32" },
        .{ .label = "b: i32", .documentation = .{ .value = "second arg" } },
    };
    const sigs = [_]SignatureInformation{.{
        .label = "fn add(a: i32, b: i32) i32",
        .parameters = &params_info,
        .activeParameter = 1,
    }};
    const sig_help: SignatureHelp = .{
        .signatures = &sigs,
        .activeSignature = 0,
        .activeParameter = 1,
    };
    try transport.writeResponse(.{ .integer = 10 }, sig_help);
    try std.testing.expect(std.mem.find(u8, out_buf.written(), "\"activeParameter\":1") != null);
    try std.testing.expect(std.mem.find(u8, out_buf.written(), "\"parameters\":[{\"label\":\"a: i32\"}") != null);

    out_buf.clearRetainingCapacity();
    const ch_items = [_]CallHierarchyItem{.{
        .name = "dispatch",
        .kind = .function,
        .uri = "file:///tmp/server.zig",
        .range = .{ .start = .{ .line = 10, .character = 0 }, .end = .{ .line = 20, .character = 1 } },
        .selectionRange = .{ .start = .{ .line = 10, .character = 3 }, .end = .{ .line = 10, .character = 11 } },
    }};
    try transport.writeResponse(.{ .integer = 11 }, &ch_items);
    try std.testing.expect(std.mem.find(u8, out_buf.written(), "\"name\":\"dispatch\"") != null);
    try std.testing.expect(std.mem.find(u8, out_buf.written(), "\"kind\":12") != null);
}

test "R1: fuzz Transport.readRawMessage framing resilience" {
    const Context = struct {
        fn testOne(_: @This(), smith: *std.testing.Smith) anyerror!void {
            var buf: [256]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            const gpa = std.testing.allocator;
            var in_reader: Reader = .fixed(input);
            var out_buf: std.Io.Writer.Allocating = .init(gpa);
            defer out_buf.deinit();
            var t = Transport.init(gpa, &in_reader, &out_buf.writer);
            defer t.deinit();
            if (t.readRawMessage()) |_| {} else |_| {}
        }
    };
    try std.testing.fuzz(Context{}, Context.testOne, .{});
}
