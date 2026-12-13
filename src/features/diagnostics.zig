//! LSP diagnostics: AST parse errors, ZIR checks, and BSP compiler diagnostics.

const std = @import("std");
const Ast = std.zig.Ast;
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

        const offset = tree.errorOffset(parse_err);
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
        const start_char = doc.line_index.utf8ColToUtf16(doc.source, cd.line, cd.column);
        const start_pos: Transport.Position = .{ .line = cd.line, .character = start_char };
        const end_pos: Transport.Position = if (cd.end_line > cd.line or (cd.end_line == cd.line and cd.end_column > cd.column))
            .{ .line = cd.end_line, .character = doc.line_index.utf8ColToUtf16(doc.source, cd.end_line, cd.end_column) }
        else
            .{ .line = cd.line, .character = start_char + 1 };

        var related: ?[]const Transport.DiagnosticRelatedInformation = null;
        if (cd.notes.len > 0) {
            var rel_list: std.ArrayList(Transport.DiagnosticRelatedInformation) = .empty;
            for (cd.notes) |note| {
                const note_doc: ?*const Workspace.Document = if (note.file_path) |np|
                    (if (ws.findByPath(np)) |nid| ws.getDoc(nid) else null)
                else
                    doc;
                const note_uri = if (note.file_path) |np|
                    try Transport.pathToUri(arena, np)
                else
                    doc.uri;
                const n_start_char: u32 = if (note_doc) |nd|
                    nd.line_index.utf8ColToUtf16(nd.source, note.line, note.column)
                else
                    note.column;
                const n_start: Transport.Position = .{ .line = note.line, .character = n_start_char };
                const n_end: Transport.Position = if (note.end_line > note.line or (note.end_line == note.line and note.end_column > note.column))
                    .{
                        .line = note.end_line,
                        .character = if (note_doc) |nd|
                            nd.line_index.utf8ColToUtf16(nd.source, note.end_line, note.end_column)
                        else
                            note.end_column,
                    }
                else
                    .{ .line = note.line, .character = n_start_char + 1 };
                try rel_list.append(arena, .{
                    .location = .{
                        .uri = note_uri,
                        .range = .{ .start = n_start, .end = n_end },
                    },
                    .message = try arena.dupe(u8, note.message),
                });
            }
            related = rel_list.items;
        }

        const bsp_diag: Transport.Diagnostic = .{
            .range = .{
                .start = start_pos,
                .end = end_pos,
            },
            .severity = .@"error",
            .source = "zig.bsp",
            .message = try arena.dupe(u8, cd.message),
            .tags = zirDiagnosticTags(cd.message),
            .relatedInformation = related,
        };

        // Deduplicate against an existing `zls.zir` diagnostic on the same line & message,
        // preferring the richer `zig.bsp` diagnostic (which carries spans & related notes).
        var replaced_zir = false;
        for (out.items) |*existing| {
            if (std.mem.eql(u8, existing.source, "zls.zir") and
                existing.range.start.line == bsp_diag.range.start.line and
                std.mem.eql(u8, existing.message, bsp_diag.message))
            {
                const preserved_tags = existing.tags;
                existing.* = bsp_diag;
                if (existing.tags == null) existing.tags = preserved_tags;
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
