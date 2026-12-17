//! Zero-dependency UTF-16 text coordinates and `file://` URI <-> filesystem path conversion.
//!
//! Shared leaf value module imported by `Workspace` and `Transport` so the semantic
//! engine remains strictly decoupled from JSON-RPC framing and LSP wire types.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Position = struct {
    line: u32,
    character: u32,
};

pub const Range = struct {
    start: Position,
    end: Position,
};

pub const UriError = error{
    UnsupportedUriScheme,
    OutOfMemory,
};

/// Converts a `file://` URI into an OS file path (percent-decoded).
/// Rejects non-`file://` schemes (e.g. `untitled:`, `git:`) explicitly with `error.UnsupportedUriScheme`.
/// Caller owns the returned slice.
pub fn uriToPath(gpa: Allocator, uri: []const u8) UriError![]u8 {
    if (!std.mem.startsWith(u8, uri, "file://")) {
        return error.UnsupportedUriScheme;
    }
    var raw = uri["file://".len..];
    if (std.mem.startsWith(u8, raw, "localhost/")) {
        raw = raw["localhost".len..];
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, raw.len);

    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%' and i + 2 < raw.len) {
            if (std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16)) |byte| {
                out.appendAssumeCapacity(byte);
                i += 3;
                continue;
            } else |_| {}
        }
        out.appendAssumeCapacity(raw[i]);
        i += 1;
    }

    // Normalize Windows drive-letter URIs (`file:///C:/foo` -> `C:/foo`).
    if (out.items.len >= 3 and out.items[0] == '/' and
        std.ascii.isAlphabetic(out.items[1]) and out.items[2] == ':')
    {
        std.mem.copyForwards(u8, out.items[0 .. out.items.len - 1], out.items[1..]);
        out.items.len -= 1;
    }

    return out.toOwnedSlice(gpa);
}

/// Converts an absolute OS path into a `file://` URI (percent-encoding reserved bytes).
/// Caller owns the returned slice.
pub fn pathToUri(gpa: Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "file://");
    if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') {
        try out.append(gpa, '/');
    }
    for (path) |ch| {
        const c: u8 = if (ch == '\\') '/' else ch;
        const unreserved = std.ascii.isAlphanumeric(c) or
            c == '/' or c == '-' or c == '_' or c == '.' or c == '~' or c == ':';
        if (unreserved) {
            try out.append(gpa, c);
        } else {
            var buf: [3]u8 = undefined;
            _ = std.fmt.bufPrint(&buf, "%{X:0>2}", .{c}) catch unreachable;
            try out.appendSlice(gpa, &buf);
        }
    }
    return out.toOwnedSlice(gpa);
}
