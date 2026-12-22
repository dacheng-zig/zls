//! JSON-RPC 2.0 wire types, error codes, parsing, and payload serialization.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const version = "2.0";

pub const default_stringify_options: std.json.Stringify.Options = .{
    .emit_null_optional_fields = false,
};

/// Non-null request/response identifier. Use `?RequestId` when JSON `null` is allowed.
pub const RequestId = union(enum) {
    integer: i64,
    string: []const u8,

    /// Extracts an integer or string `RequestId`; returns `null` for JSON `null` and other kinds.
    pub fn fromJson(value: std.json.Value) ?RequestId {
        return switch (value) {
            .integer => |n| .{ .integer = n },
            .string => |s| .{ .string = s },
            else => null,
        };
    }

    pub fn eql(a: RequestId, b: RequestId) bool {
        return switch (a) {
            .integer => |an| switch (b) {
                .integer => |bn| an == bn,
                .string => false,
            },
            .string => |as| switch (b) {
                .integer => false,
                .string => |bs| std.mem.eql(u8, as, bs),
            },
        };
    }

    pub fn jsonStringify(self: RequestId, jw: anytype) !void {
        switch (self) {
            .integer => |n| try jw.write(n),
            .string => |s| try jw.write(s),
        }
    }
};

/// JSON-RPC 2.0 error code (non-exhaustive to allow server and application codes).
pub const ErrorCode = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    internal_error = -32603,
    _,

    pub const server_error_min: i32 = -32099;
    pub const server_error_max: i32 = -32000;
    pub const reserved_min: i32 = -32768;
    pub const reserved_max: i32 = -32000;

    pub fn fromInt(code: i32) ErrorCode {
        return @fromBackingInt(code);
    }

    pub fn toInt(self: ErrorCode) i32 {
        return @backingInt(self);
    }

    pub fn isServerError(self: ErrorCode) bool {
        const c = self.toInt();
        return c >= server_error_min and c <= server_error_max;
    }

    pub fn isReserved(self: ErrorCode) bool {
        const c = self.toInt();
        return c >= reserved_min and c <= reserved_max;
    }

    pub fn jsonStringify(self: ErrorCode, jw: anytype) !void {
        try jw.write(self.toInt());
    }
};

pub const ErrorObject = struct {
    code: ErrorCode,
    message: []const u8,
    data: ?std.json.Value = null,
};

/// Request object (`id` member present; `id == null` means explicit `"id": null`).
pub const Request = struct {
    id: ?RequestId,
    method: []const u8,
    params: ?std.json.Value = null,
};

/// Notification object (`id` member omitted; must not receive a response).
pub const Notification = struct {
    method: []const u8,
    params: ?std.json.Value = null,
};

pub const SuccessResponse = struct {
    id: ?RequestId,
    result: std.json.Value,
};

pub const ErrorResponse = struct {
    id: ?RequestId,
    @"error": ErrorObject,
};

pub const Message = union(enum) {
    request: Request,
    notification: Notification,
    response: SuccessResponse,
    err_response: ErrorResponse,
};

pub const ItemOutcome = union(enum) {
    message: Message,
    invalid: ErrorResponse,
};

pub const Incoming = union(enum) {
    single: Message,
    /// Non-empty batch; if every item is a notification, no response may be sent.
    batch: []ItemOutcome,
    /// Top-level parse error (`-32700`) or invalid request (`-32600`, including empty `[]`).
    invalid: ErrorResponse,
};

pub const ParseOptions = struct {
    /// Allow `"params": null` in addition to array/object (non-strict extension).
    allow_null_params: bool = false,
};

/// Parses and validates a raw JSON-RPC 2.0 payload (single message or batch) into `arena`.
/// Protocol/syntax failures return `.invalid`; only allocation failure returns an error.
pub fn parseIncoming(
    arena: Allocator,
    payload: []const u8,
    options: ParseOptions,
) Allocator.Error!Incoming {
    const val = std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{
            .invalid = makeErrorResponse(null, .parse_error, "Parse error"),
        },
    };

    return switch (val) {
        .object => |obj| switch (classifyObject(obj, options)) {
            .message => |msg| .{ .single = msg },
            .invalid => |err_resp| .{ .invalid = err_resp },
        },
        .array => |arr| {
            // Spec §6: An empty array `[]` is an Invalid Request and yields a single error object.
            if (arr.items.len == 0) {
                return .{
                    .invalid = makeErrorResponse(null, .invalid_request, "Invalid Request"),
                };
            }
            const outcomes = try arena.alloc(ItemOutcome, arr.items.len);
            for (arr.items, 0..) |item, i| {
                outcomes[i] = switch (item) {
                    .object => |obj| classifyObject(obj, options),
                    else => .{ .invalid = makeErrorResponse(null, .invalid_request, "Invalid Request") },
                };
            }
            return .{ .batch = outcomes };
        },
        else => .{
            .invalid = makeErrorResponse(null, .invalid_request, "Invalid Request"),
        },
    };
}

/// Validates a pre-parsed JSON object against the JSON-RPC 2.0 specification.
pub fn classifyObject(obj: std.json.ObjectMap, options: ParseOptions) ItemOutcome {
    var has_id = false;
    var parsed_id: ?RequestId = null;
    if (obj.get("id")) |id_v| {
        has_id = true;
        switch (id_v) {
            .integer => |n| parsed_id = .{ .integer = n },
            .string => |s| parsed_id = .{ .string = s },
            .null => parsed_id = null,
            else => return .{
                .invalid = makeErrorResponse(null, .invalid_request, "Invalid Request"),
            },
        }
    }

    const version_v = obj.get("jsonrpc") orelse {
        return .{ .invalid = makeErrorResponse(parsed_id, .invalid_request, "Invalid Request") };
    };
    if (version_v != .string or !std.mem.eql(u8, version_v.string, version)) {
        return .{ .invalid = makeErrorResponse(parsed_id, .invalid_request, "Invalid Request") };
    }

    const method_v = obj.get("method");
    const result_v = obj.get("result");
    const error_v = obj.get("error");

    if (method_v) |mv| {
        // Request or Notification cannot carry response members.
        if (result_v != null or error_v != null) {
            return .{ .invalid = makeErrorResponse(parsed_id, .invalid_request, "Invalid Request") };
        }
        if (mv != .string) {
            return .{ .invalid = makeErrorResponse(parsed_id, .invalid_request, "Invalid Request") };
        }
        const params_v = obj.get("params");
        if (params_v) |pv| {
            const valid_params = switch (pv) {
                .array, .object => true,
                .null => options.allow_null_params,
                else => false,
            };
            if (!valid_params) {
                return .{ .invalid = makeErrorResponse(parsed_id, .invalid_request, "Invalid Request") };
            }
        }
        if (has_id) {
            return .{ .message = .{ .request = .{
                .id = parsed_id,
                .method = mv.string,
                .params = params_v,
            } } };
        }
        return .{ .message = .{ .notification = .{
            .method = mv.string,
            .params = params_v,
        } } };
    }

    // Response object: must have `id`, and strictly one of `result` or `error`.
    if (!has_id) {
        return .{ .invalid = makeErrorResponse(null, .invalid_request, "Invalid Request") };
    }
    if ((result_v != null) == (error_v != null)) {
        return .{ .invalid = makeErrorResponse(parsed_id, .invalid_request, "Invalid Request") };
    }

    if (result_v) |rv| {
        return .{ .message = .{ .response = .{
            .id = parsed_id,
            .result = rv,
        } } };
    }

    const ev = error_v.?;
    if (ev != .object) {
        return .{ .invalid = makeErrorResponse(parsed_id, .invalid_request, "Invalid Request") };
    }
    const code_v = ev.object.get("code") orelse {
        return .{ .invalid = makeErrorResponse(parsed_id, .invalid_request, "Invalid Request") };
    };
    const msg_v = ev.object.get("message") orelse {
        return .{ .invalid = makeErrorResponse(parsed_id, .invalid_request, "Invalid Request") };
    };
    if (code_v != .integer or msg_v != .string) {
        return .{ .invalid = makeErrorResponse(parsed_id, .invalid_request, "Invalid Request") };
    }
    if (code_v.integer < std.math.minInt(i32) or code_v.integer > std.math.maxInt(i32)) {
        return .{ .invalid = makeErrorResponse(parsed_id, .invalid_request, "Invalid Request") };
    }
    return .{ .message = .{ .err_response = .{
        .id = parsed_id,
        .@"error" = .{
            .code = ErrorCode.fromInt(@intCast(code_v.integer)),
            .message = msg_v.string,
            .data = ev.object.get("data"),
        },
    } } };
}

fn makeErrorResponse(id: ?RequestId, code: ErrorCode, message: []const u8) ErrorResponse {
    return .{
        .id = id,
        .@"error" = .{
            .code = code,
            .message = message,
        },
    };
}

// -----------------------------------------------------------------------------
// Payload Serialization
// -----------------------------------------------------------------------------

fn beginMessage(writer: *Writer, options: std.json.Stringify.Options) Writer.Error!std.json.Stringify {
    var jw: std.json.Stringify = .{
        .writer = writer,
        .options = options,
    };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write(version);
    return jw;
}

/// Writes a success response payload.
pub fn writeResponse(
    writer: *Writer,
    id: ?RequestId,
    result: anytype,
    options: std.json.Stringify.Options,
) !void {
    var jw = try beginMessage(writer, options);
    try jw.objectField("id");
    if (id) |req_id| try jw.write(req_id) else try jw.write(null);
    try jw.objectField("result");
    try jw.write(result);
    try jw.endObject();
}

/// Writes an error response payload without a `data` field.
pub fn writeError(
    writer: *Writer,
    id: ?RequestId,
    code: ErrorCode,
    message: []const u8,
    options: std.json.Stringify.Options,
) Writer.Error!void {
    var jw = try beginMessage(writer, options);
    try jw.objectField("id");
    if (id) |req_id| try jw.write(req_id) else try jw.write(null);
    try jw.objectField("error");
    try jw.beginObject();
    try jw.objectField("code");
    try jw.write(code.toInt());
    try jw.objectField("message");
    try jw.write(message);
    try jw.endObject();
    try jw.endObject();
}

/// Writes an error response payload with a `data` field.
pub fn writeErrorWithData(
    writer: *Writer,
    id: ?RequestId,
    code: ErrorCode,
    message: []const u8,
    data: anytype,
    options: std.json.Stringify.Options,
) !void {
    var jw = try beginMessage(writer, options);
    try jw.objectField("id");
    if (id) |req_id| try jw.write(req_id) else try jw.write(null);
    try jw.objectField("error");
    try jw.beginObject();
    try jw.objectField("code");
    try jw.write(code.toInt());
    try jw.objectField("message");
    try jw.write(message);
    try jw.objectField("data");
    try jw.write(data);
    try jw.endObject();
    try jw.endObject();
}

/// Writes a notification payload (no `id`). Pass `{}` (`void`) to omit `params`.
pub fn writeNotification(
    writer: *Writer,
    method: []const u8,
    params: anytype,
    options: std.json.Stringify.Options,
) !void {
    var jw = try beginMessage(writer, options);
    try jw.objectField("method");
    try jw.write(method);
    if (@TypeOf(params) != void) {
        try jw.objectField("params");
        try jw.write(params);
    }
    try jw.endObject();
}

/// Writes a request payload. Pass `{}` (`void`) to omit `params`.
pub fn writeRequest(
    writer: *Writer,
    id: RequestId,
    method: []const u8,
    params: anytype,
    options: std.json.Stringify.Options,
) !void {
    var jw = try beginMessage(writer, options);
    try jw.objectField("id");
    try jw.write(id);
    try jw.objectField("method");
    try jw.write(method);
    if (@TypeOf(params) != void) {
        try jw.objectField("params");
        try jw.write(params);
    }
    try jw.endObject();
}

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "protocol RequestId.fromJson, eql, and ErrorCode helpers" {
    try std.testing.expectEqual(RequestId{ .integer = 99 }, RequestId.fromJson(.{ .integer = 99 }).?);
    try std.testing.expectEqualStrings("abc", RequestId.fromJson(.{ .string = "abc" }).?.string);
    try std.testing.expectEqual(@as(?RequestId, null), RequestId.fromJson(.null));
    try std.testing.expectEqual(@as(?RequestId, null), RequestId.fromJson(.{ .bool = true }));
    try std.testing.expectEqual(@as(?RequestId, null), RequestId.fromJson(.{ .float = 1.5 }));
    try std.testing.expectEqual(@as(?RequestId, null), RequestId.fromJson(.{ .number_string = "99999999999999999999" }));

    try std.testing.expect(RequestId.eql(.{ .integer = 7 }, .{ .integer = 7 }));
    try std.testing.expect(!RequestId.eql(.{ .integer = 7 }, .{ .integer = 8 }));
    try std.testing.expect(RequestId.eql(.{ .string = "a" }, .{ .string = "a" }));
    try std.testing.expect(!RequestId.eql(.{ .string = "7" }, .{ .integer = 7 }));

    try std.testing.expectEqual(@as(i32, -32700), ErrorCode.parse_error.toInt());
    try std.testing.expect(ErrorCode.fromInt(-32002).isServerError());
    try std.testing.expect(ErrorCode.fromInt(-32002).isReserved());
    try std.testing.expect(!ErrorCode.fromInt(-32800).isServerError());
    try std.testing.expect(!ErrorCode.fromInt(-32800).isReserved());
    try std.testing.expect(!ErrorCode.fromInt(1001).isReserved());
}

test "protocol parseIncoming distinguishes request, explicit null id, notification, and responses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Standard request with positional params.
    {
        const inc = try parseIncoming(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"subtract\",\"params\":[42,23]}", .{});
        const req = inc.single.request;
        try std.testing.expectEqual(RequestId{ .integer = 1 }, req.id.?);
        try std.testing.expectEqualStrings("subtract", req.method);
        try std.testing.expectEqual(@as(usize, 2), req.params.?.array.items.len);
    }

    // 2. Explicit `"id": null` is still a Request (not a Notification).
    {
        const inc = try parseIncoming(arena, "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}", .{});
        const req = inc.single.request;
        try std.testing.expectEqual(@as(?RequestId, null), req.id);
        try std.testing.expectEqualStrings("ping", req.method);
        try std.testing.expectEqual(@as(?std.json.Value, null), req.params);
    }

    // 3. Omitted `id` is a Notification.
    {
        const inc = try parseIncoming(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"update\",\"params\":{\"v\":2}}", .{});
        const note = inc.single.notification;
        try std.testing.expectEqualStrings("update", note.method);
        try std.testing.expectEqual(@as(i64, 2), note.params.?.object.get("v").?.integer);
    }

    // 4. Success response (including `"result": null`).
    {
        const inc = try parseIncoming(arena, "{\"jsonrpc\":\"2.0\",\"id\":\"r-1\",\"result\":null}", .{});
        const resp = inc.single.response;
        try std.testing.expectEqualStrings("r-1", resp.id.?.string);
        try std.testing.expect(resp.result == .null);
    }

    // 5. Error response with data and custom code.
    {
        const inc = try parseIncoming(
            arena,
            "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32002,\"message\":\"Not ready\",\"data\":{\"retry\":true}}}",
            .{},
        );
        const er = inc.single.err_response;
        try std.testing.expectEqual(RequestId{ .integer = 9 }, er.id.?);
        try std.testing.expectEqual(ErrorCode.fromInt(-32002), er.@"error".code);
        try std.testing.expectEqualStrings("Not ready", er.@"error".message);
        try std.testing.expectEqual(true, er.@"error".data.?.object.get("retry").?.bool);
    }

    // 6. Strict vs allow_null_params for `"params": null`.
    {
        const raw = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"shutdown\",\"params\":null}";
        const strict = try parseIncoming(arena, raw, .{});
        try std.testing.expectEqual(ErrorCode.invalid_request, strict.invalid.@"error".code);
        try std.testing.expectEqual(RequestId{ .integer = 5 }, strict.invalid.id.?);

        const lenient = try parseIncoming(arena, raw, .{ .allow_null_params = true });
        try std.testing.expectEqualStrings("shutdown", lenient.single.request.method);
        try std.testing.expect(lenient.single.request.params.? == .null);
    }
}

test "protocol parseIncoming enforces JSON-RPC 2.0 error and batch edge cases" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Malformed JSON -> -32700 Parse error with id: null.
    {
        const inc = try parseIncoming(arena, "{\"jsonrpc\":\"2.0\",", .{});
        try std.testing.expectEqual(ErrorCode.parse_error, inc.invalid.@"error".code);
        try std.testing.expectEqual(@as(?RequestId, null), inc.invalid.id);
    }

    // Empty batch `[]` -> single -32600 Invalid Request (NOT an empty batch).
    {
        const inc = try parseIncoming(arena, "[]", .{});
        try std.testing.expectEqual(ErrorCode.invalid_request, inc.invalid.@"error".code);
        try std.testing.expectEqual(@as(?RequestId, null), inc.invalid.id);
    }

    // Primitive params, wrong jsonrpc version, invalid id type, both result & error, missing result/error.
    const invalid_cases = [_][]const u8{
        "123",
        "\"hello\"",
        "{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"a\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"a\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"a\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":123}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"a\",\"params\":42}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"a\",\"result\":1}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":1,\"error\":{\"code\":-32600,\"message\":\"x\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"result\":1}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":\"bad\",\"message\":\"x\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32600}}",
    };
    for (invalid_cases) |raw| {
        const inc = try parseIncoming(arena, raw, .{});
        try std.testing.expectEqual(ErrorCode.invalid_request, inc.invalid.@"error".code);
    }

    // Mixed batch: valid request, notification, invalid primitive element, invalid object.
    {
        const batch_raw =
            "[" ++
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"sum\",\"params\":[1,2]}," ++
            "{\"jsonrpc\":\"2.0\",\"method\":\"notify\"}," ++
            "42," ++
            "{\"jsonrpc\":\"2.0\",\"id\":\"bad-2\",\"method\":99}" ++
            "]";
        const inc = try parseIncoming(arena, batch_raw, .{});
        const items = inc.batch;
        try std.testing.expectEqual(@as(usize, 4), items.len);
        try std.testing.expectEqualStrings("sum", items[0].message.request.method);
        try std.testing.expectEqualStrings("notify", items[1].message.notification.method);
        try std.testing.expectEqual(ErrorCode.invalid_request, items[2].invalid.@"error".code);
        try std.testing.expectEqual(@as(?RequestId, null), items[2].invalid.id);
        try std.testing.expectEqual(ErrorCode.invalid_request, items[3].invalid.@"error".code);
        try std.testing.expectEqualStrings("bad-2", items[3].invalid.id.?.string);
    }
}

test "protocol writeResponse, writeError, writeErrorWithData, writeNotification, and writeRequest round-trip" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    // 1. writeResponse
    try writeResponse(&out.writer, .{ .integer = 42 }, .{ .ok = true, .opt = @as(?u32, null) }, default_stringify_options);
    {
        const inc = try parseIncoming(arena, out.written(), .{});
        const resp = inc.single.response;
        try std.testing.expectEqual(RequestId{ .integer = 42 }, resp.id.?);
        try std.testing.expectEqual(true, resp.result.object.get("ok").?.bool);
        try std.testing.expect(resp.result.object.get("opt") == null);
    }

    // 2. writeError (null id)
    out.clearRetainingCapacity();
    try writeError(&out.writer, null, .parse_error, "Invalid JSON", default_stringify_options);
    {
        const inc = try parseIncoming(arena, out.written(), .{});
        const er = inc.single.err_response;
        try std.testing.expectEqual(@as(?RequestId, null), er.id);
        try std.testing.expectEqual(ErrorCode.parse_error, er.@"error".code);
        try std.testing.expectEqualStrings("Invalid JSON", er.@"error".message);
        try std.testing.expectEqual(@as(?std.json.Value, null), er.@"error".data);
    }

    // 3. writeErrorWithData
    out.clearRetainingCapacity();
    try writeErrorWithData(&out.writer, .{ .string = "e1" }, ErrorCode.fromInt(-32800), "Cancelled", .{ .reason = "user" }, default_stringify_options);
    {
        const inc = try parseIncoming(arena, out.written(), .{});
        const er = inc.single.err_response;
        try std.testing.expectEqualStrings("e1", er.id.?.string);
        try std.testing.expectEqual(ErrorCode.fromInt(-32800), er.@"error".code);
        try std.testing.expectEqualStrings("user", er.@"error".data.?.object.get("reason").?.string);
    }

    // 4. writeNotification (with params vs omitted via void `{}`)
    out.clearRetainingCapacity();
    try writeNotification(&out.writer, "ping/tick", {}, default_stringify_options);
    {
        const inc = try parseIncoming(arena, out.written(), .{});
        try std.testing.expectEqualStrings("ping/tick", inc.single.notification.method);
        try std.testing.expectEqual(@as(?std.json.Value, null), inc.single.notification.params);
    }

    // 5. writeRequest (with params and with void `{}`)
    out.clearRetainingCapacity();
    try writeRequest(&out.writer, .{ .integer = 7 }, "math/add", .{ 1, 2 }, default_stringify_options);
    {
        const inc = try parseIncoming(arena, out.written(), .{});
        try std.testing.expectEqual(RequestId{ .integer = 7 }, inc.single.request.id.?);
        try std.testing.expectEqualStrings("math/add", inc.single.request.method);
        try std.testing.expectEqual(@as(usize, 2), inc.single.request.params.?.array.items.len);
    }
}
