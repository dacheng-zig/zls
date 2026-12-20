//! LSP diagnostics: AST parse errors, ZIR checks, and BSP compiler diagnostics.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Transport = @import("../Transport.zig");
const Workspace = @import("../Workspace.zig");
const BuildHost = @import("../BuildHost.zig");

// -----------------------------------------------------------------------------
// Diagnostics: AST Parse + Instant Zig 0.17 ZIR AstGen + BSP Compiler Errors
// -----------------------------------------------------------------------------

const unnecessary_diag_tags = [_]Transport.DiagnosticTag{.unnecessary};

fn zirDiagnosticTags(msg: []const u8) ?[]const Transport.DiagnosticTag {
    if (std.mem.find(u8, msg, "unused local ") != null or
        std.mem.find(u8, msg, "unused function parameter") != null or
        std.mem.find(u8, msg, "unused capture") != null or
        std.mem.find(u8, msg, "pointless discard") != null)
    {
        return &unnecessary_diag_tags;
    }
    return null;
}

fn compilerSpanToRange(
    doc: ?*const Workspace.Document,
    line: u32,
    col: u32,
    end_line: u32,
    end_col: u32,
) Transport.Range {
    const start_char: u32 = if (doc) |d| d.line_index.utf8ColToUtf16(d.source, line, col) else col;
    const end_pos: Transport.Position = if (end_line > line or (end_line == line and end_col > col))
        .{
            .line = end_line,
            .character = if (doc) |d| d.line_index.utf8ColToUtf16(d.source, end_line, end_col) else end_col,
        }
    else
        .{ .line = line, .character = start_char + 1 };
    return .{
        .start = .{ .line = line, .character = start_char },
        .end = end_pos,
    };
}

/// Converts a Zig 0.17 BSP `CompilerDiagnostic` (0-based UTF-8 byte columns + related notes)
/// into an LSP 3.17 `Transport.Diagnostic` (UTF-16 columns).
pub fn compilerDiagToLsp(
    arena: Allocator,
    ws: *const Workspace,
    target_doc: ?*const Workspace.Document,
    target_uri: []const u8,
    cd: BuildHost.CompilerDiagnostic,
) !Transport.Diagnostic {
    var related: ?[]const Transport.DiagnosticRelatedInformation = null;
    if (cd.notes.len > 0) {
        var rel_list: std.ArrayList(Transport.DiagnosticRelatedInformation) = .empty;
        for (cd.notes) |note| {
            const note_doc: ?*const Workspace.Document = if (note.file_path) |np|
                (if (ws.findByPath(np)) |nid| ws.getDoc(nid) else null)
            else
                target_doc;
            const note_uri = if (note.file_path) |np|
                try Transport.pathToUri(arena, np)
            else
                target_uri;
            try rel_list.append(arena, .{
                .location = .{
                    .uri = note_uri,
                    .range = compilerSpanToRange(note_doc, note.line, note.column, note.end_line, note.end_column),
                },
                .message = try arena.dupe(u8, note.message),
            });
        }
        related = rel_list.items;
    }

    return .{
        .range = compilerSpanToRange(target_doc, cd.line, cd.column, cd.end_line, cd.end_column),
        .severity = .@"error",
        .source = "zig.bsp",
        .message = try arena.dupe(u8, cd.message),
        .tags = zirDiagnosticTags(cd.message),
        .relatedInformation = related,
    };
}

pub fn diagnostics(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    compiler_diags: []const BuildHost.CompilerDiagnostic,
) ![]Transport.Diagnostic {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);

    var out: std.ArrayList(Transport.Diagnostic) = .empty;

    // 1. Real-time AST syntax errors.
    for (tree.errors) |parse_err| {
        if (parse_err.is_note) continue;
        var msg_buf: std.Io.Writer.Allocating = .init(arena);
        try tree.renderError(parse_err, &msg_buf.writer);

        const offset = @min(
            tree.tokenStart(parse_err.token) +| tree.errorOffset(parse_err),
            @as(u32, @intCast(doc.source.len)),
        );
        const cp_len: u32 = if (offset < doc.source.len)
            @intCast(std.unicode.utf8ByteSequenceLength(doc.source[offset]) catch 1)
        else
            0;
        const end_offset = @min(offset +| cp_len, @as(u32, @intCast(doc.source.len)));
        try out.append(arena, .{
            .range = doc.byteRange(offset, end_offset),
            .severity = .@"error",
            .source = "zls.ast",
            .message = msg_buf.written(),
        });
    }

    // 2. Instant Zig 0.17 ZIR (AstGen) semantic lowering diagnostics (zero subprocess!).
    if (tree.errors.len == 0) {
        const zir_diags = try ws.collectZirDiagnostics(arena, doc_id);
        for (zir_diags) |zd| {
            try out.append(arena, .{
                .range = zd.range,
                .severity = .@"error",
                .source = "zls.zir",
                .message = zd.message,
                .tags = zirDiagnosticTags(zd.message),
            });
        }
    }

    // 3. Ground-truth compiler diagnostics from Zig 0.17 BSP `ErrorBundle` (exact spans + related notes).
    // Convert Zig's 0-based UTF-8 byte columns to LSP UTF-16 columns and deduplicate against ZIR diagnostics.
    for (compiler_diags) |cd| {
        if (!std.mem.eql(u8, cd.file_path, doc.path)) continue;
        const bsp_diag = try compilerDiagToLsp(arena, ws, doc, doc.uri, cd);

        // Deduplicate against an existing `zls.zir` diagnostic on the same line & message,
        // preferring the richer `zig.bsp` diagnostic (which carries spans & related notes).
        var replaced_zir = false;
        for (out.items) |*existing| {
            if (std.mem.eql(u8, existing.source, "zls.zir") and
                existing.range.start.line == bsp_diag.range.start.line and
                std.mem.eql(u8, existing.message, bsp_diag.message))
            {
                existing.* = bsp_diag;
                replaced_zir = true;
                break;
            }
        }
        if (!replaced_zir) {
            try out.append(arena, bsp_diag);
        }
    }

    return out.items;
}

test "features.diagnostics: AST syntax errors with UTF-8 offsets and BSP notes (null and external file)" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    // 1. AST parse error after a 4-byte UTF-8 emoji (`🚀`, 2 UTF-16 code units) emits `zls.ast` with exact UTF-16 column.
    // Line 1: `const bad = "🚀" + ;` -> `"const bad = \""` (13) + `🚀` (2 UTF-16) + `"\" + "` (4) = col 19 at `;`.
    const bad_src = "const ok: u32 = 1;\nconst bad = \"🚀\" + ;\n";
    const bad_id = try ws.openDocument("file:///tmp/diag_ast.zig", 1, bad_src);
    const ast_diags = try diagnostics(arena, &ws, bad_id, &.{});
    var saw_ast = false;
    for (ast_diags) |d| {
        if (std.mem.eql(u8, d.source, "zls.ast")) {
            saw_ast = true;
            try std.testing.expectEqual(Transport.DiagnosticSeverity.@"error", d.severity);
            try std.testing.expectEqual(@as(u32, 1), d.range.start.line);
            try std.testing.expectEqual(@as(u32, 19), d.range.start.character);
        }
    }
    try std.testing.expect(saw_ast);

    // 2. BSP diagnostic notes with `file_path == null` (falls back to diag file) and unopened external file path.
    const ok_id = try ws.openDocument("file:///tmp/diag_bsp.zig", 1, "pub const x: u32 = 1;\n");
    var ext_path = "/tmp/unopened_other.zig".*;
    var note_ext_msg = "defined in external file".*;
    var note_null_msg = "general compiler note".*;
    var main_path = "/tmp/diag_bsp.zig".*;
    var diag_msg = "type mismatch".*;
    var notes = [_]BuildHost.DiagnosticNote{
        .{ .file_path = null, .line = 0, .column = 0, .message = &note_null_msg },
        .{ .file_path = &ext_path, .line = 4, .column = 2, .message = &note_ext_msg },
    };
    const bsp = [_]BuildHost.CompilerDiagnostic{.{
        .file_path = &main_path,
        .line = 0,
        .column = 4,
        .end_line = 0,
        .end_column = 10,
        .message = &diag_msg,
        .notes = &notes,
    }};
    const out = try diagnostics(arena, &ws, ok_id, &bsp);
    try std.testing.expectEqual(@as(usize, 1), out.len);
    try std.testing.expectEqual(@as(u32, 10), out[0].range.end.character);
    const rel = out[0].relatedInformation.?;
    try std.testing.expectEqual(@as(usize, 2), rel.len);
    try std.testing.expectEqualStrings("file:///tmp/diag_bsp.zig", rel[0].location.uri);
    try std.testing.expectEqualStrings("general compiler note", rel[0].message);
    try std.testing.expectEqualStrings("file:///tmp/unopened_other.zig", rel[1].location.uri);
    try std.testing.expectEqual(@as(u32, 4), rel[1].location.range.start.line);
}

test "features.diagnostics: UTF-8 byte column to UTF-16 conversion, ZIR+BSP deduplication, and DiagnosticTag.unnecessary" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const utf_src = "pub fn f() void { // 🚀\n    const dead = 1;\n}\n";
    const utf_id = try ws.openDocument("file:///tmp/r5_utf.zig", 1, utf_src);
    const utf_doc = ws.getDoc(utf_id);

    // ZIR alone tags unused local with DiagnosticTag.unnecessary.
    const zir_only = try diagnostics(arena, &ws, utf_id, &.{});
    try std.testing.expect(zir_only.len >= 1);
    try std.testing.expectEqual(Transport.DiagnosticTag.unnecessary, zir_only[0].tags.?[0]);

    // Line 0: `pub fn f() void { // 🚀` — 🚀 is 4 UTF-8 bytes at byte col 21..25, 2 UTF-16 units -> end col 23.
    const fake_bsp = [_]BuildHost.CompilerDiagnostic{
        .{
            .file_path = utf_doc.path,
            .line = 0,
            .column = 25,
            .end_line = 0,
            .end_column = 25,
            .message = try arena.dupe(u8, "utf16 check"),
        },
        .{
            .file_path = utf_doc.path,
            .line = 1,
            .column = 10,
            .message = try arena.dupe(u8, "unused local constant"),
        },
    };
    const diags = try diagnostics(arena, &ws, utf_id, &fake_bsp);
    var saw_utf16_col23 = false;
    var unused_count: usize = 0;
    for (diags) |d| {
        if (std.mem.eql(u8, d.message, "utf16 check")) {
            try std.testing.expectEqual(@as(u32, 23), d.range.start.character);
            saw_utf16_col23 = true;
        }
        if (std.mem.eql(u8, d.message, "unused local constant")) {
            try std.testing.expectEqual(Transport.DiagnosticTag.unnecessary, d.tags.?[0]);
            unused_count += 1;
        }
    }
    try std.testing.expect(saw_utf16_col23);
    try std.testing.expectEqual(@as(usize, 1), unused_count);
}
