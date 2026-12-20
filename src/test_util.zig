//! Shared test-only helpers (zero production footprint; imported only from `test` blocks).
const std = @import("std");
const Io = std.Io;
const build_options = @import("build_options");

/// Gate slow tests that spawn live `zig build` / `zig env` subprocesses or walk the real stdlib/repo.
/// Skipped under `zig build test-unit`; always runs under `zig build test`.
pub fn requireLiveTests() error{SkipZigTest}!void {
    if (!build_options.run_live_tests) return error.SkipZigTest;
}

/// Resolve the real absolute path of a `std.testing.TmpDir` without assuming `.zig-cache/tmp`.
/// Preserves the NUL sentinel returned by `realPathFileAlloc` so `gpa.free` passes the exact slice length.
pub fn tmpDirRealPath(gpa: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir) ![:0]u8 {
    return try tmp.dir.realPathFileAlloc(io, ".", gpa);
}

/// Encode a raw byte slice into the exact corpus format expected by Zig 0.17 `std.testing.Smith.slice`:
/// a 4-byte little-endian `u32` length prefix immediately followed by `raw`.
pub fn smithSliceCorpus(comptime raw: []const u8) []const u8 {
    const encoded = comptime blk: {
        var out: [4 + raw.len]u8 = undefined;
        std.mem.writeInt(u32, out[0..4], @intCast(raw.len), .little);
        @memcpy(out[4..], raw);
        break :blk out;
    };
    return &encoded;
}

/// Result of stripping a single cursor marker (default `<|>`) from a source template.
pub const CursorFixture = struct {
    source: []u8,
    offset: u32,

    pub fn deinit(self: CursorFixture, gpa: std.mem.Allocator) void {
        gpa.free(self.source);
    }
};

/// Strip `marker` (e.g. `"<|>"`) from `marked` and return the clean source + exact byte offset.
pub fn parseCursor(gpa: std.mem.Allocator, marked: []const u8, marker: []const u8) !CursorFixture {
    const idx = std.mem.find(u8, marked, marker) orelse return error.MissingCursorMarker;
    // Ensure uniqueness so callers don't silently drop a second marker.
    if (std.mem.find(u8, marked[idx + marker.len ..], marker) != null) {
        return error.DuplicateCursorMarker;
    }
    const clean = try gpa.alloc(u8, marked.len - marker.len);
    @memcpy(clean[0..idx], marked[0..idx]);
    @memcpy(clean[idx..], marked[idx + marker.len ..]);
    return .{
        .source = clean,
        .offset = @intCast(idx),
    };
}
