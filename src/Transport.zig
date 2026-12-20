//! Deep module: JSON-RPC 2.0 over LSP Content-Length framing and wire types.
//!
//! Hides all HTTP-style header parsing, framing limits, JSON encoding/decoding,
//! and LSP wire representations behind a narrow interface over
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
                if (!saw_any_header and in.bufferedLen() == 0) return null;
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

/// Independently verifies `Content-Length: <n>\r\n\r\n<payload>` wire framing
/// and parses the JSON payload without going back through `Transport.readRawMessage`.
fn parseFramedJson(gpa: Allocator, wire: []const u8) !std.json.Parsed(std.json.Value) {
    const prefix = "Content-Length: ";
    try std.testing.expect(std.mem.startsWith(u8, wire, prefix));
    const sep = std.mem.find(u8, wire, "\r\n\r\n") orelse return error.TestExpectedEqual;
    const len_str = wire[prefix.len..sep];
    const declared_len = try std.fmt.parseInt(usize, len_str, 10);
    const payload = wire[sep + 4 ..];
    try std.testing.expectEqual(declared_len, payload.len);
    return try std.json.parseFromSlice(std.json.Value, gpa, payload, .{});
}

test "Transport reads single, multi-frame, lenient headers, zero-length body, and clean EOF" {
    const gpa = std.testing.allocator;

    const stream =
        "Content-Length: 27\r\n" ++
        "Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n" ++
        "\r\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":1}\r\n!" ++
        "\r\n\r\n" ++ // stray blank lines between frames
        "content-length\t:\t 4 \n" ++ // case-insensitive, tabs/spaces, LF-only, shorter than frame 1
        "\n" ++
        "null" ++
        "Content-Length: 0\r\n\r\n" ++ // zero-length payload
        "\r\n\r\n"; // trailing blank lines before clean EOF

    const expected = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1}\r\n!",
        "null",
        "",
    };

    // 1. Stateful reusable-buffer path (`readRawMessage`).
    {
        var in_reader: Reader = .fixed(stream);
        var out_buf: std.Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var transport = Transport.init(gpa, &in_reader, &out_buf.writer);
        defer transport.deinit();

        for (expected) |exp| {
            const msg = (try transport.readRawMessage()) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(exp, msg);
        }
        try std.testing.expectEqual(@as(?[]const u8, null), try transport.readRawMessage());
    }

    // 2. Stateless cross-thread allocating path (`readMessageAlloc`).
    {
        var in_reader: Reader = .fixed(stream);
        for (expected) |exp| {
            const msg = (try Transport.readMessageAlloc(&in_reader, gpa)) orelse return error.TestUnexpectedResult;
            defer gpa.free(msg);
            try std.testing.expectEqualStrings(exp, msg);
        }
        try std.testing.expectEqual(@as(?[]u8, null), try Transport.readMessageAlloc(&in_reader, gpa));
    }
}

test "Transport rejects malformed, oversized, truncated, and failing frames" {
    const gpa = std.testing.allocator;

    const Case = struct {
        input: []const u8,
        expected_err: ReadError,
    };

    var too_many_lines: [(max_header_lines + 1) * 2]u8 = undefined;
    for (0..max_header_lines + 1) |i| {
        @memcpy(too_many_lines[i * 2 ..][0..2], "\r\n");
    }

    const cases = [_]Case{
        // InvalidHeader
        .{ .input = "NotAHeaderLine\r\n\r\n", .expected_err = error.InvalidHeader },
        .{ .input = "Content-Length: abc\r\n\r\n", .expected_err = error.InvalidHeader },
        .{ .input = "Content-Length: -5\r\n\r\n", .expected_err = error.InvalidHeader },
        .{ .input = "Content-Length: 999999999999999999999999999\r\n\r\n", .expected_err = error.InvalidHeader },
        .{ .input = &too_many_lines, .expected_err = error.InvalidHeader },
        // MissingContentLength
        .{ .input = "Content-Type: application/json\r\n\r\n", .expected_err = error.MissingContentLength },
        // MessageTooLarge (max_message_bytes + 1 = 67108865)
        .{ .input = "Content-Length: 67108865\r\n\r\n", .expected_err = error.MessageTooLarge },
        // EndOfStream: truncated first line without newline (must NOT masquerade as clean EOF)
        .{ .input = "Content-Length: 5", .expected_err = error.EndOfStream },
        .{ .input = "garbage", .expected_err = error.EndOfStream },
        .{ .input = "\r\nContent-Length: 5", .expected_err = error.EndOfStream },
        // EndOfStream: truncated mid-headers and truncated body
        .{ .input = "Content-Length: 5\r\nContent-Type: x", .expected_err = error.EndOfStream },
        .{ .input = "Content-Length: 10\r\n\r\nshort", .expected_err = error.EndOfStream },
    };

    for (cases) |c| {
        {
            var in_reader: Reader = .fixed(c.input);
            var out_buf: std.Io.Writer.Allocating = .init(gpa);
            defer out_buf.deinit();
            var transport = Transport.init(gpa, &in_reader, &out_buf.writer);
            defer transport.deinit();
            try std.testing.expectError(c.expected_err, transport.readRawMessage());
        }
        {
            var in_reader: Reader = .fixed(c.input);
            try std.testing.expectError(c.expected_err, Transport.readMessageAlloc(&in_reader, gpa));
        }
    }

    // StreamTooLong: single header line longer than the Reader's internal buffer.
    {
        const long_header = "X-Long-Header: 012345678901234567890123456789\r\n\r\n";
        var base_a: Reader = .fixed(long_header);
        var small_buf_a: [16]u8 = undefined;
        var lim_a = base_a.limited(.unlimited, &small_buf_a);
        var out_buf: std.Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var transport = Transport.init(gpa, &lim_a.interface, &out_buf.writer);
        defer transport.deinit();
        try std.testing.expectError(error.StreamTooLong, transport.readRawMessage());

        var base_b: Reader = .fixed(long_header);
        var small_buf_b: [16]u8 = undefined;
        var lim_b = base_b.limited(.unlimited, &small_buf_b);
        try std.testing.expectError(error.StreamTooLong, Transport.readMessageAlloc(&lim_b.interface, gpa));
    }

    // ReadFailed on header read and mid-body read (also verifies readMessageAlloc frees payload on error).
    {
        var failing_hdr: Reader = .failing;
        var out_buf: std.Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var transport = Transport.init(gpa, &failing_hdr, &out_buf.writer);
        defer transport.deinit();
        try std.testing.expectError(error.ReadFailed, transport.readRawMessage());

        var failing_hdr_alloc: Reader = .failing;
        try std.testing.expectError(error.ReadFailed, Transport.readMessageAlloc(&failing_hdr_alloc, gpa));

        const partial_body = "Content-Length: 10\r\n\r\nshort";
        var fail_body_a: Reader = .{
            .vtable = Reader.failing.vtable,
            .buffer = @constCast(partial_body),
            .seek = 0,
            .end = partial_body.len,
        };
        var t_body = Transport.init(gpa, &fail_body_a, &out_buf.writer);
        defer t_body.deinit();
        try std.testing.expectError(error.ReadFailed, t_body.readRawMessage());

        var fail_body_b: Reader = .{
            .vtable = Reader.failing.vtable,
            .buffer = @constCast(partial_body),
            .seek = 0,
            .end = partial_body.len,
        };
        try std.testing.expectError(error.ReadFailed, Transport.readMessageAlloc(&fail_body_b, gpa));
    }
}

test "Transport writeResponse, writeError, writeNotification, and writeRequest follow JSON-RPC 2.0 framing" {
    const gpa = std.testing.allocator;
    var empty_in: Reader = .fixed("");
    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var transport = Transport.init(gpa, &empty_in, &out_buf.writer);
    defer transport.deinit();

    // 1. writeResponse: integer id, UTF-8 + escaped content, null optional fields omitted.
    try transport.writeResponse(.{ .integer = 42 }, Hover{
        .contents = .{ .value = "**ok** \"你好\"\nline2" },
    });
    {
        var parsed = try parseFramedJson(gpa, out_buf.written());
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings("2.0", obj.get("jsonrpc").?.string);
        try std.testing.expectEqual(@as(i64, 42), obj.get("id").?.integer);
        try std.testing.expect(obj.get("error") == null);
        const res = obj.get("result").?.object;
        try std.testing.expect(res.get("range") == null); // emit_null_optional_fields = false
        const contents = res.get("contents").?.object;
        try std.testing.expectEqualStrings("markdown", contents.get("kind").?.string);
        try std.testing.expectEqualStrings("**ok** \"你好\"\nline2", contents.get("value").?.string);
    }

    // 2. writeResponse: string id + null result.
    out_buf.clearRetainingCapacity();
    try transport.writeResponse(.{ .string = "req-1" }, null);
    {
        var parsed = try parseFramedJson(gpa, out_buf.written());
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings("2.0", obj.get("jsonrpc").?.string);
        try std.testing.expectEqualStrings("req-1", obj.get("id").?.string);
        try std.testing.expect(obj.get("result").? == .null);
    }

    // 3. writeError: null id, integer id, string id, and negative LSP error codes.
    out_buf.clearRetainingCapacity();
    try transport.writeError(null, .parse_error, "Invalid JSON");
    {
        var parsed = try parseFramedJson(gpa, out_buf.written());
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings("2.0", obj.get("jsonrpc").?.string);
        try std.testing.expect(obj.get("id").? == .null);
        try std.testing.expect(obj.get("result") == null);
        const err_obj = obj.get("error").?.object;
        try std.testing.expectEqual(@as(i64, -32700), err_obj.get("code").?.integer);
        try std.testing.expectEqualStrings("Invalid JSON", err_obj.get("message").?.string);
    }

    out_buf.clearRetainingCapacity();
    try transport.writeError(.{ .string = "c-9" }, .request_cancelled, "Cancelled");
    {
        var parsed = try parseFramedJson(gpa, out_buf.written());
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings("c-9", obj.get("id").?.string);
        try std.testing.expectEqual(@as(i64, -32800), obj.get("error").?.object.get("code").?.integer);
    }

    // 4. writeNotification: must NOT include an `id` field.
    out_buf.clearRetainingCapacity();
    try transport.writeNotification("textDocument/publishDiagnostics", PublishDiagnosticsParams{
        .uri = "file:///tmp/a.zig",
        .version = 3,
        .diagnostics = &.{},
    });
    {
        var parsed = try parseFramedJson(gpa, out_buf.written());
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings("2.0", obj.get("jsonrpc").?.string);
        try std.testing.expect(obj.get("id") == null);
        try std.testing.expectEqualStrings("textDocument/publishDiagnostics", obj.get("method").?.string);
        const params = obj.get("params").?.object;
        try std.testing.expectEqualStrings("file:///tmp/a.zig", params.get("uri").?.string);
        try std.testing.expectEqual(@as(i64, 3), params.get("version").?.integer);
        try std.testing.expectEqual(@as(usize, 0), params.get("diagnostics").?.array.items.len);
    }

    // 5. writeRequest + consecutive multi-frame round-trip through Transport.readRawMessage.
    out_buf.clearRetainingCapacity();
    try transport.writeRequest(.{ .integer = 7 }, "workspace/diagnostic/refresh", null);
    try transport.writeNotification("window/logMessage", .{ .type = 3, .message = "ready" });

    var round_in: Reader = .fixed(out_buf.written());
    var dummy_out: std.Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var verify_t = Transport.init(gpa, &round_in, &dummy_out.writer);
    defer verify_t.deinit();

    const frame1 = (try verify_t.readRawMessage()).?;
    {
        var p1 = try std.json.parseFromSlice(std.json.Value, gpa, frame1, .{});
        defer p1.deinit();
        try std.testing.expectEqual(@as(i64, 7), p1.value.object.get("id").?.integer);
        try std.testing.expectEqualStrings("workspace/diagnostic/refresh", p1.value.object.get("method").?.string);
        try std.testing.expect(p1.value.object.get("params").? == .null);
    }
    const frame2 = (try verify_t.readRawMessage()).?;
    {
        var p2 = try std.json.parseFromSlice(std.json.Value, gpa, frame2, .{});
        defer p2.deinit();
        try std.testing.expect(p2.value.object.get("id") == null);
        try std.testing.expectEqualStrings("window/logMessage", p2.value.object.get("method").?.string);
    }
    try std.testing.expectEqual(@as(?[]const u8, null), try verify_t.readRawMessage());
}

test "Transport RequestId.fromJson and custom LSP jsonStringify encodings" {
    const gpa = std.testing.allocator;

    // RequestId.fromJson accepts integer and string; rejects all other JSON value kinds.
    try std.testing.expectEqual(RequestId{ .integer = 99 }, RequestId.fromJson(.{ .integer = 99 }).?);
    try std.testing.expectEqualStrings("abc", RequestId.fromJson(.{ .string = "abc" }).?.string);
    try std.testing.expectEqual(@as(?RequestId, null), RequestId.fromJson(.null));
    try std.testing.expectEqual(@as(?RequestId, null), RequestId.fromJson(.{ .bool = true }));
    try std.testing.expectEqual(@as(?RequestId, null), RequestId.fromJson(.{ .float = 1.5 }));
    try std.testing.expectEqual(@as(?RequestId, null), RequestId.fromJson(.{ .number_string = "99999999999999999999" }));

    var empty_in: Reader = .fixed("");
    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var transport = Transport.init(gpa, &empty_in, &out_buf.writer);
    defer transport.deinit();

    // 1. DocumentDiagnosticReport (.full and .unchanged custom tagged union encoding) + Diagnostic enums.
    const diag_tags = [_]DiagnosticTag{ .unnecessary, .deprecated };
    const diags = [_]Diagnostic{.{
        .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 3 } },
        .severity = .warning,
        .message = "unused",
        .tags = &diag_tags,
    }};
    try transport.writeResponse(.{ .integer = 1 }, DocumentDiagnosticReport{
        .full = .{ .resultId = "rev-5", .items = &diags },
    });
    {
        var parsed = try parseFramedJson(gpa, out_buf.written());
        defer parsed.deinit();
        const res = parsed.value.object.get("result").?.object;
        try std.testing.expectEqualStrings("full", res.get("kind").?.string);
        try std.testing.expectEqualStrings("rev-5", res.get("resultId").?.string);
        const item = res.get("items").?.array.items[0].object;
        try std.testing.expectEqual(@as(i64, 2), item.get("severity").?.integer);
        try std.testing.expectEqual(@as(i64, 1), item.get("tags").?.array.items[0].integer);
        try std.testing.expectEqual(@as(i64, 2), item.get("tags").?.array.items[1].integer);
    }

    out_buf.clearRetainingCapacity();
    try transport.writeResponse(.{ .integer = 2 }, DocumentDiagnosticReport{
        .unchanged = .{ .resultId = "rev-5" },
    });
    {
        var parsed = try parseFramedJson(gpa, out_buf.written());
        defer parsed.deinit();
        const res = parsed.value.object.get("result").?.object;
        try std.testing.expectEqualStrings("unchanged", res.get("kind").?.string);
        try std.testing.expectEqualStrings("rev-5", res.get("resultId").?.string);
        try std.testing.expect(res.get("items") == null);
    }

    // 2. WorkspaceEdit (empty and multi-file custom object map encoding) inside CodeAction.
    out_buf.clearRetainingCapacity();
    try transport.writeResponse(.{ .integer = 3 }, WorkspaceEdit{ .files = &.{} });
    {
        var parsed = try parseFramedJson(gpa, out_buf.written());
        defer parsed.deinit();
        const changes = parsed.value.object.get("result").?.object.get("changes").?.object;
        try std.testing.expectEqual(@as(usize, 0), changes.count());
    }

    out_buf.clearRetainingCapacity();
    const edits_a = [_]TextEdit{.{
        .range = .{ .start = .{ .line = 1, .character = 0 }, .end = .{ .line = 1, .character = 0 } },
        .newText = "    _ = x;\n",
    }};
    const edits_b = [_]TextEdit{.{
        .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 1 } },
        .newText = "b",
    }};
    const files = [_]FileEdits{
        .{ .uri = "file:///tmp/a.zig", .edits = &edits_a },
        .{ .uri = "file:///tmp/b.zig", .edits = &edits_b },
    };
    const actions = [_]CodeAction{.{
        .title = "Discard unused 'x'",
        .kind = "quickfix",
        .isPreferred = true,
        .edit = .{ .files = &files },
    }};
    try transport.writeResponse(.{ .string = "req-ca" }, &actions);
    {
        var parsed = try parseFramedJson(gpa, out_buf.written());
        defer parsed.deinit();
        const action = parsed.value.object.get("result").?.array.items[0].object;
        try std.testing.expectEqual(true, action.get("isPreferred").?.bool);
        try std.testing.expect(action.get("diagnostics") == null);
        const changes = action.get("edit").?.object.get("changes").?.object;
        try std.testing.expectEqual(@as(usize, 2), changes.count());
        try std.testing.expectEqualStrings("    _ = x;\n", changes.get("file:///tmp/a.zig").?.array.items[0].object.get("newText").?.string);
        try std.testing.expectEqualStrings("b", changes.get("file:///tmp/b.zig").?.array.items[0].object.get("newText").?.string);
    }

    // 3. InlayHintLabel (string vs clickable parts) + InlayHintKind, DocumentHighlightKind, CompletionItemKind, SymbolKind.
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
        .{ .position = .{ .line = 2, .character = 10 }, .label = .{ .parts = &parts }, .kind = .type },
        .{ .position = .{ .line = 3, .character = 12 }, .label = .{ .string = "count: " }, .kind = .parameter, .paddingRight = true },
    };
    try transport.writeResponse(.{ .integer = 4 }, &hints);
    {
        var parsed = try parseFramedJson(gpa, out_buf.written());
        defer parsed.deinit();
        const arr = parsed.value.object.get("result").?.array.items;
        try std.testing.expectEqual(@as(i64, 1), arr[0].object.get("kind").?.integer);
        const label_parts = arr[0].object.get("label").?.array.items;
        try std.testing.expectEqualStrings("User", label_parts[1].object.get("value").?.string);
        try std.testing.expectEqualStrings("file:///tmp/user.zig", label_parts[1].object.get("location").?.object.get("uri").?.string);

        try std.testing.expectEqual(@as(i64, 2), arr[1].object.get("kind").?.integer);
        try std.testing.expectEqualStrings("count: ", arr[1].object.get("label").?.string);
        try std.testing.expectEqual(true, arr[1].object.get("paddingRight").?.bool);
    }

    out_buf.clearRetainingCapacity();
    try transport.writeResponse(.{ .integer = 5 }, .{
        .highlight = DocumentHighlight{
            .range = .{ .start = .{ .line = 1, .character = 4 }, .end = .{ .line = 1, .character = 7 } },
            .kind = .write,
        },
        .completion_kind = CompletionItemKind.@"struct",
        .symbol_kind = SymbolKind.function,
    });
    {
        var parsed = try parseFramedJson(gpa, out_buf.written());
        defer parsed.deinit();
        const res = parsed.value.object.get("result").?.object;
        try std.testing.expectEqual(@as(i64, 3), res.get("highlight").?.object.get("kind").?.integer);
        try std.testing.expectEqual(@as(i64, 22), res.get("completion_kind").?.integer);
        try std.testing.expectEqual(@as(i64, 12), res.get("symbol_kind").?.integer);
    }

    // 4. Recursive SelectionRange pointer chain.
    out_buf.clearRetainingCapacity();
    const outer_sr: SelectionRange = .{
        .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 5, .character = 1 } },
    };
    const inner_sr: SelectionRange = .{
        .range = .{ .start = .{ .line = 1, .character = 4 }, .end = .{ .line = 1, .character = 9 } },
        .parent = &outer_sr,
    };
    try transport.writeResponse(.{ .integer = 6 }, &[_]SelectionRange{inner_sr});
    {
        var parsed = try parseFramedJson(gpa, out_buf.written());
        defer parsed.deinit();
        const inner = parsed.value.object.get("result").?.array.items[0].object;
        const parent = inner.get("parent").?.object;
        try std.testing.expectEqual(@as(i64, 5), parent.get("range").?.object.get("end").?.object.get("line").?.integer);
        try std.testing.expect(parent.get("parent") == null);
    }
}

test "Transport shrinks oversized reusable read and scratch buffers" {
    const gpa = std.testing.allocator;
    const big_len = scratch_shrink_threshold + 64;

    const big_payload = try gpa.alloc(u8, big_len);
    defer gpa.free(big_payload);
    @memset(big_payload, 'x');

    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(gpa);
    try stream.print(gpa, "Content-Length: {d}\r\n\r\n", .{big_len});
    try stream.appendSlice(gpa, big_payload);
    try stream.appendSlice(gpa, "Content-Length: 2\r\n\r\n{}");

    var in_reader: Reader = .fixed(stream.items);
    var out_buf: std.Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var transport = Transport.init(gpa, &in_reader, &out_buf.writer);
    defer transport.deinit();

    const first = (try transport.readRawMessage()).?;
    try std.testing.expectEqual(big_len, first.len);
    try std.testing.expect(transport.read_buf.capacity > scratch_shrink_threshold);

    const second = (try transport.readRawMessage()).?;
    try std.testing.expectEqualStrings("{}", second);
    try std.testing.expect(transport.read_buf.capacity <= scratch_shrink_threshold);

    try transport.writeResponse(.{ .integer = 1 }, big_payload);
    try std.testing.expectEqual(@as(usize, 0), transport.scratch.writer.buffer.len);
}

test "R1: fuzz Transport framing resilience and readRawMessage/readMessageAlloc equivalence" {
    const Context = struct {
        fn testOne(_: @This(), smith: *std.testing.Smith) anyerror!void {
            var buf: [256]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            const gpa = std.testing.allocator;

            var in_a: Reader = .fixed(input);
            var out_buf: std.Io.Writer.Allocating = .init(gpa);
            defer out_buf.deinit();
            var t = Transport.init(gpa, &in_a, &out_buf.writer);
            defer t.deinit();

            var in_b: Reader = .fixed(input);

            while (true) {
                const res_a = t.readRawMessage();
                const res_b = Transport.readMessageAlloc(&in_b, gpa);

                if (res_a) |opt_a| {
                    const opt_b = try res_b;
                    if (opt_a) |msg_a| {
                        const msg_b = opt_b orelse return error.TestUnexpectedResult;
                        defer gpa.free(msg_b);
                        try std.testing.expect(msg_a.len <= input.len);
                        try std.testing.expectEqualStrings(msg_a, msg_b);
                    } else {
                        try std.testing.expectEqual(@as(?[]u8, null), opt_b);
                        break;
                    }
                } else |err_a| {
                    try std.testing.expectError(err_a, res_b);
                    break;
                }
            }
        }
    };
    try std.testing.fuzz(Context{}, Context.testOne, .{
        .corpus = &.{
            "",
            "\r\n\r\n",
            "Content-Length: 2\r\n\r\n{}",
            "Content-Length: 2\r\n\r\n{}Content-Length: 4\r\n\r\nnull",
            "content-length: 0\n\n",
            "Content-Length: 5",
            "Content-Length: 10\r\n\r\nshort",
            "Content-Type: application/json\r\n\r\n",
            "Content-Length: 67108865\r\n\r\n",
            "BadHeader\r\n\r\n",
        },
    });
}
