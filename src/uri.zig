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

/// Returns true iff `file_path` equals `dir_path` or resides beneath `dir_path` on a path-separator boundary.
pub fn isPathUnderDir(file_path: []const u8, dir_path: []const u8) bool {
    if (dir_path.len == 0 or file_path.len < dir_path.len) return false;
    if (!std.mem.startsWith(u8, file_path, dir_path)) return false;
    if (file_path.len == dir_path.len) return true;
    if (dir_path[dir_path.len - 1] == std.Io.Dir.path.sep) return true;
    return file_path[dir_path.len] == std.Io.Dir.path.sep;
}

test "uriToPath and pathToUri preserve percent encoding and reject non-file schemes" {
    const gpa = std.testing.allocator;

    const path = try uriToPath(gpa, "file:///workspace/my%20project/src/main.zig");
    defer gpa.free(path);
    try std.testing.expectEqualStrings("/workspace/my project/src/main.zig", path);

    const localhost_path = try uriToPath(gpa, "file://localhost/workspace/a.zig");
    defer gpa.free(localhost_path);
    try std.testing.expectEqualStrings("/workspace/a.zig", localhost_path);

    try std.testing.expectError(error.UnsupportedUriScheme, uriToPath(gpa, "untitled:Untitled-1"));
    try std.testing.expectError(error.UnsupportedUriScheme, uriToPath(gpa, "FILE:///workspace/a.zig"));
    try std.testing.expectError(error.UnsupportedUriScheme, uriToPath(gpa, ""));

    try std.testing.expect(isPathUnderDir("/a/b/c.zig", "/a/b"));
    try std.testing.expect(isPathUnderDir("/a/b", "/a/b"));
    try std.testing.expect(!isPathUnderDir("/a/b2/c.zig", "/a/b"));
    try std.testing.expect(!isPathUnderDir("", "/a/b"));
    try std.testing.expect(!isPathUnderDir("/a/b", ""));

    const uri = try pathToUri(gpa, path);
    defer gpa.free(uri);
    try std.testing.expectEqualStrings("file:///workspace/my%20project/src/main.zig", uri);

    // Reserved characters and multi-byte UTF-8 round-trip cleanly.
    const special_path = "/tmp/100% #1?项目/main.zig";
    const special_uri = try pathToUri(gpa, special_path);
    defer gpa.free(special_uri);
    try std.testing.expectEqualStrings("file:///tmp/100%25%20%231%3F%E9%A1%B9%E7%9B%AE/main.zig", special_uri);

    const special_decoded = try uriToPath(gpa, special_uri);
    defer gpa.free(special_decoded);
    try std.testing.expectEqualStrings(special_path, special_decoded);
}

test "uriToPath and pathToUri handle Windows drive letters, lowercase hex, root/empty, and malformed escapes" {
    const gpa = std.testing.allocator;

    const win_path = try uriToPath(gpa, "file:///C:/Users/my%20repo/main.zig");
    defer gpa.free(win_path);
    try std.testing.expectEqualStrings("C:/Users/my repo/main.zig", win_path);

    const encoded_colon = try uriToPath(gpa, "file:///c%3a/foo/bar.zig");
    defer gpa.free(encoded_colon);
    try std.testing.expectEqualStrings("c:/foo/bar.zig", encoded_colon);

    // Exact 3-byte drive root `file:///C:` normalizes to `C:`, while non-alpha `1:` does not.
    const drive_root = try uriToPath(gpa, "file:///C:");
    defer gpa.free(drive_root);
    try std.testing.expectEqualStrings("C:", drive_root);

    const non_alpha_drive = try uriToPath(gpa, "file:///1:/foo.zig");
    defer gpa.free(non_alpha_drive);
    try std.testing.expectEqualStrings("/1:/foo.zig", non_alpha_drive);

    // Lowercase percent-encoded UTF-8 decodes properly.
    const lower_utf8 = try uriToPath(gpa, "file:///tmp/caf%c3%a9.zig");
    defer gpa.free(lower_utf8);
    try std.testing.expectEqualStrings("/tmp/café.zig", lower_utf8);

    // Root and empty edge cases.
    const posix_root = try uriToPath(gpa, "file:///");
    defer gpa.free(posix_root);
    try std.testing.expectEqualStrings("/", posix_root);

    const empty_file = try uriToPath(gpa, "file://");
    defer gpa.free(empty_file);
    try std.testing.expectEqualStrings("", empty_file);

    const empty_uri = try pathToUri(gpa, "");
    defer gpa.free(empty_uri);
    try std.testing.expectEqualStrings("file://", empty_uri);

    const win_uri = try pathToUri(gpa, "C:\\Users\\my repo\\main.zig");
    defer gpa.free(win_uri);
    try std.testing.expectEqualStrings("file:///C:/Users/my%20repo/main.zig", win_uri);

    // Malformed or truncated percent sequences are preserved literally without panicking.
    const malformed = try uriToPath(gpa, "file:///tmp/a%ZZb%2/end%");
    defer gpa.free(malformed);
    try std.testing.expectEqualStrings("/tmp/a%ZZb%2/end%", malformed);
}
