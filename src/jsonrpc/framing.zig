//! Byte-stream framing adapters over `std.Io.Reader` / `std.Io.Writer`.
//!
//! - `ContentLength`: `Content-Length: <n>\r\n\r\n<payload>` framing.
//! - `Newline`: `\n`-delimited framing (NDJSON).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

/// `Content-Length` header framing.
pub const ContentLength = struct {
    pub const Options = struct {
        /// Maximum payload size in bytes.
        max_message_bytes: usize = 64 * 1024 * 1024,
        /// Maximum header lines (including leading blank lines) per frame.
        max_header_lines: usize = 64,
        /// Reusable buffer capacity above which it shrinks back on small reads (`0` disables).
        shrink_threshold: usize = 1024 * 1024,
    };

    pub const ReadError = error{
        InvalidHeader,
        MissingContentLength,
        MessageTooLarge,
        ReadFailed,
        StreamTooLong,
        EndOfStream,
        OutOfMemory,
    };

    /// Reads headers and returns the payload length, or `null` on clean EOF.
    pub fn readHeaderLength(in: *Reader, options: Options) ReadError!?usize {
        var content_length: ?usize = null;
        var saw_any_header = false;
        var lines_read: usize = 0;

        while (true) {
            lines_read += 1;
            if (lines_read > options.max_header_lines) return error.InvalidHeader;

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
                if (parsed > options.max_message_bytes) return error.MessageTooLarge;
                content_length = parsed;
            }
        }

        return content_length orelse return error.MissingContentLength;
    }

    /// Reads the next payload into `buf`. Returned slice aliases `buf.items`.
    /// Returns `null` on clean EOF.
    pub fn readMessageInto(
        in: *Reader,
        gpa: Allocator,
        buf: *std.ArrayList(u8),
        options: Options,
    ) ReadError!?[]const u8 {
        const len = (try readHeaderLength(in, options)) orelse return null;
        if (options.shrink_threshold > 0 and
            buf.capacity > options.shrink_threshold and
            len <= options.shrink_threshold / 4)
        {
            buf.clearAndFree(gpa);
        }
        try buf.resize(gpa, len);
        in.readSliceAll(buf.items) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            error.ReadFailed => return error.ReadFailed,
        };
        return buf.items;
    }

    /// Reads the next payload into caller-owned memory. Returns `null` on clean EOF.
    pub fn readMessageAlloc(in: *Reader, gpa: Allocator, options: Options) ReadError!?[]u8 {
        const len = (try readHeaderLength(in, options)) orelse return null;
        const payload = try gpa.alloc(u8, len);
        errdefer gpa.free(payload);
        in.readSliceAll(payload) catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            error.ReadFailed => return error.ReadFailed,
        };
        return payload;
    }

    /// Writes `payload` with `Content-Length` framing and flushes `out`.
    pub fn writeMessage(out: *Writer, payload: []const u8) Writer.Error!void {
        try out.print("Content-Length: {d}\r\n\r\n", .{payload.len});
        try out.writeAll(payload);
        try out.flush();
    }
};

/// `\n`-delimited framing (NDJSON).
pub const Newline = struct {
    pub const Options = struct {
        /// Maximum payload size in bytes (excluding trailing `\r\n` / `\n`).
        max_message_bytes: usize = 64 * 1024 * 1024,
        /// Reusable buffer capacity above which it shrinks back (`0` disables).
        shrink_threshold: usize = 1024 * 1024,
    };

    pub const ReadError = error{
        MessageTooLarge,
        ReadFailed,
        OutOfMemory,
    };

    pub const WriteError = error{
        /// Payload contains `\r` or `\n`.
        InvalidPayload,
    } || Writer.Error;

    /// Reads the next non-empty line into `buf` (stripping trailing `\r\n` or `\n`).
    /// Skips blank lines and returns `null` on clean EOF.
    pub fn readMessageInto(
        in: *Reader,
        gpa: Allocator,
        buf: *std.ArrayList(u8),
        options: Options,
    ) ReadError!?[]const u8 {
        if (options.shrink_threshold > 0 and buf.capacity > options.shrink_threshold) {
            buf.clearAndFree(gpa);
        }
        // Allow 1 extra byte before stripping an optional trailing `\r`.
        const raw_limit = std.math.add(usize, options.max_message_bytes, 1) catch std.math.maxInt(usize);

        while (true) {
            buf.clearRetainingCapacity();
            var hit_eof = false;

            while (true) {
                const chunk = in.peekGreedy(1) catch |err| switch (err) {
                    error.EndOfStream => {
                        hit_eof = true;
                        break;
                    },
                    error.ReadFailed => return error.ReadFailed,
                };

                if (std.mem.findScalar(u8, chunk, '\n')) |nl_idx| {
                    const seg = chunk[0..nl_idx];
                    if (seg.len > raw_limit - buf.items.len) {
                        in.toss(nl_idx + 1);
                        return error.MessageTooLarge;
                    }
                    try buf.appendSlice(gpa, seg);
                    in.toss(nl_idx + 1);
                    break;
                }

                if (chunk.len > raw_limit - buf.items.len) {
                    in.toss(chunk.len);
                    return error.MessageTooLarge;
                }
                try buf.appendSlice(gpa, chunk);
                in.toss(chunk.len);
            }

            if (buf.items.len > 0 and buf.items[buf.items.len - 1] == '\r') {
                buf.items.len -= 1;
            }
            if (buf.items.len > options.max_message_bytes) {
                return error.MessageTooLarge;
            }
            if (buf.items.len == 0) {
                if (hit_eof) return null;
                continue; // skip empty lines between frames
            }
            return buf.items;
        }
    }

    /// Reads the next non-empty line into caller-owned memory. Returns `null` on clean EOF.
    pub fn readMessageAlloc(in: *Reader, gpa: Allocator, options: Options) ReadError!?[]u8 {
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(gpa);
        const msg = (try readMessageInto(in, gpa, &list, .{
            .max_message_bytes = options.max_message_bytes,
            .shrink_threshold = 0,
        })) orelse {
            list.deinit(gpa);
            return null;
        };
        _ = msg;
        return try list.toOwnedSlice(gpa);
    }

    /// Writes `payload` followed by `\n` and flushes `out`. Rejects embedded `\r`/`\n`.
    pub fn writeMessage(out: *Writer, payload: []const u8) WriteError!void {
        if (std.mem.findAny(u8, payload, "\r\n") != null) return error.InvalidPayload;
        try out.writeAll(payload);
        try out.writeByte('\n');
        try out.flush();
    }
};

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "ContentLength reads single, multi-frame, lenient headers, zero-length body, and clean EOF" {
    const gpa = std.testing.allocator;

    const stream =
        "Content-Length: 27\r\n" ++
        "Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n" ++
        "\r\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":1}\r\n!" ++
        "\r\n\r\n" ++
        "content-length\t:\t 4 \n" ++
        "\n" ++
        "null" ++
        "Content-Length: 0\r\n\r\n" ++
        "\r\n\r\n";

    const expected = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1}\r\n!",
        "null",
        "",
    };

    // 1. Reusable-buffer path (`readMessageInto`).
    {
        var in_reader: Reader = .fixed(stream);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        for (expected) |exp| {
            const msg = (try ContentLength.readMessageInto(&in_reader, gpa, &buf, .{})) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(exp, msg);
        }
        try std.testing.expectEqual(@as(?[]const u8, null), try ContentLength.readMessageInto(&in_reader, gpa, &buf, .{}));
    }

    // 2. Stateless allocating path (`readMessageAlloc`).
    {
        var in_reader: Reader = .fixed(stream);
        for (expected) |exp| {
            const msg = (try ContentLength.readMessageAlloc(&in_reader, gpa, .{})) orelse return error.TestUnexpectedResult;
            defer gpa.free(msg);
            try std.testing.expectEqualStrings(exp, msg);
        }
        try std.testing.expectEqual(@as(?[]u8, null), try ContentLength.readMessageAlloc(&in_reader, gpa, .{}));
    }
}

test "ContentLength rejects malformed, oversized, truncated, and failing frames" {
    const gpa = std.testing.allocator;
    const default_opts: ContentLength.Options = .{};

    const Case = struct {
        input: []const u8,
        expected_err: ContentLength.ReadError,
    };

    var too_many_lines: [(default_opts.max_header_lines + 1) * 2]u8 = undefined;
    for (0..default_opts.max_header_lines + 1) |i| {
        @memcpy(too_many_lines[i * 2 ..][0..2], "\r\n");
    }

    const cases = [_]Case{
        .{ .input = "NotAHeaderLine\r\n\r\n", .expected_err = error.InvalidHeader },
        .{ .input = "Content-Length: abc\r\n\r\n", .expected_err = error.InvalidHeader },
        .{ .input = "Content-Length: -5\r\n\r\n", .expected_err = error.InvalidHeader },
        .{ .input = "Content-Length: 999999999999999999999999999\r\n\r\n", .expected_err = error.InvalidHeader },
        .{ .input = &too_many_lines, .expected_err = error.InvalidHeader },
        .{ .input = "Content-Type: application/json\r\n\r\n", .expected_err = error.MissingContentLength },
        .{ .input = "Content-Length: 67108865\r\n\r\n", .expected_err = error.MessageTooLarge },
        .{ .input = "Content-Length: 5", .expected_err = error.EndOfStream },
        .{ .input = "garbage", .expected_err = error.EndOfStream },
        .{ .input = "\r\nContent-Length: 5", .expected_err = error.EndOfStream },
        .{ .input = "Content-Length: 5\r\nContent-Type: x", .expected_err = error.EndOfStream },
        .{ .input = "Content-Length: 10\r\n\r\nshort", .expected_err = error.EndOfStream },
    };

    for (cases) |c| {
        var r_into: Reader = .fixed(c.input);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        try std.testing.expectError(c.expected_err, ContentLength.readMessageInto(&r_into, gpa, &buf, default_opts));

        var r_alloc: Reader = .fixed(c.input);
        try std.testing.expectError(c.expected_err, ContentLength.readMessageAlloc(&r_alloc, gpa, default_opts));
    }
}

test "ContentLength writeMessage round-trips with readMessageAlloc" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    try ContentLength.writeMessage(&out.writer, "{\"ok\":1}");
    try ContentLength.writeMessage(&out.writer, "[]");
    try std.testing.expectEqualStrings(
        "Content-Length: 8\r\n\r\n{\"ok\":1}Content-Length: 2\r\n\r\n[]",
        out.written(),
    );

    var r: Reader = .fixed(out.written());
    const m1 = (try ContentLength.readMessageAlloc(&r, gpa, .{})).?;
    defer gpa.free(m1);
    try std.testing.expectEqualStrings("{\"ok\":1}", m1);
    const m2 = (try ContentLength.readMessageAlloc(&r, gpa, .{})).?;
    defer gpa.free(m2);
    try std.testing.expectEqualStrings("[]", m2);
    try std.testing.expectEqual(@as(?[]u8, null), try ContentLength.readMessageAlloc(&r, gpa, .{}));
}

test "Newline framing reads LF/CRLF, skips blank lines, handles 1-byte chunks, size limits, and write validation" {
    const gpa = std.testing.allocator;

    const ChunkedReader = struct {
        data: []const u8,
        pos: usize = 0,
        reader: Reader,

        fn streamFn(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
            const self: *@This() = @fieldParentPtr("reader", r);
            if (self.pos >= self.data.len) return error.EndOfStream;
            const n = limit.minInt(1);
            try w.writeAll(self.data[self.pos .. self.pos + n]);
            self.pos += n;
            return n;
        }
    };

    const stream = "\n\r\n{\"id\":1}\r\n{\"id\":2}\n\n{\"id\":3}";
    var rbuf: [2]u8 = undefined;
    var chunked: ChunkedReader = .{
        .data = stream,
        .reader = .{
            .vtable = &.{ .stream = ChunkedReader.streamFn },
            .buffer = &rbuf,
            .seek = 0,
            .end = 0,
        },
    };

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try std.testing.expectEqualStrings("{\"id\":1}", (try Newline.readMessageInto(&chunked.reader, gpa, &buf, .{})).?);
    try std.testing.expectEqualStrings("{\"id\":2}", (try Newline.readMessageInto(&chunked.reader, gpa, &buf, .{})).?);
    try std.testing.expectEqualStrings("{\"id\":3}", (try Newline.readMessageInto(&chunked.reader, gpa, &buf, .{})).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try Newline.readMessageInto(&chunked.reader, gpa, &buf, .{}));

    // Exact max_message_bytes (with CRLF) succeeds; +1 byte fails with MessageTooLarge.
    {
        var ok_r: Reader = .fixed("12345\r\n");
        const ok_msg = (try Newline.readMessageAlloc(&ok_r, gpa, .{ .max_message_bytes = 5 })).?;
        defer gpa.free(ok_msg);
        try std.testing.expectEqualStrings("12345", ok_msg);

        var big_r: Reader = .fixed("123456\n");
        try std.testing.expectError(error.MessageTooLarge, Newline.readMessageAlloc(&big_r, gpa, .{ .max_message_bytes = 5 }));
    }

    // Write validation rejects embedded CR/LF and writes clean `\n`-terminated frames.
    {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try std.testing.expectError(error.InvalidPayload, Newline.writeMessage(&out.writer, "a\nb"));
        try std.testing.expectError(error.InvalidPayload, Newline.writeMessage(&out.writer, "a\rb"));
        try Newline.writeMessage(&out.writer, "{\"jsonrpc\":\"2.0\",\"method\":\"ping\"}");
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"ping\"}\n", out.written());

        var r: Reader = .fixed(out.written());
        const m = (try Newline.readMessageAlloc(&r, gpa, .{})).?;
        defer gpa.free(m);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"ping\"}", m);
    }
}
