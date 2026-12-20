//! LSP codeAction (quickfixes, refactors, organizeImports, fixAll) and formatting.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const Transport = @import("../Transport.zig");
const Workspace = @import("../Workspace.zig");
const common = @import("common.zig");
const diagnostics_mod = @import("diagnostics.zig");

pub const CodeActionContext = struct {
    diagnostics: []const Transport.Diagnostic = &.{},
    only_kinds: []const []const u8 = &.{},
};

fn makeFileEditsAction(
    arena: Allocator,
    uri: []const u8,
    edits: []const Transport.TextEdit,
    title: []const u8,
    kind: []const u8,
) !Transport.CodeAction {
    const files = try arena.alloc(Transport.FileEdits, 1);
    files[0] = .{ .uri = uri, .edits = edits };
    return .{
        .title = title,
        .kind = kind,
        .edit = .{ .files = files },
    };
}

fn makeSingleEditAction(
    arena: Allocator,
    uri: []const u8,
    edit: Transport.TextEdit,
    title: []const u8,
    kind: []const u8,
    diag: ?Transport.Diagnostic,
    is_preferred: bool,
) !Transport.CodeAction {
    const edits = try arena.alloc(Transport.TextEdit, 1);
    edits[0] = edit;
    var act = try makeFileEditsAction(arena, uri, edits, title, kind);
    act.isPreferred = is_preferred;
    if (diag) |d| {
        const diags = try arena.alloc(Transport.Diagnostic, 1);
        diags[0] = d;
        act.diagnostics = diags;
    }
    return act;
}

fn formatDiscardEdit(arena: Allocator, ins: InsertPoint, name: []const u8) !Transport.TextEdit {
    const new_text = if (ins.inline_insert)
        try arena.print(" _ = {s};", .{name})
    else
        try arena.print("{s}_ = {s};\n", .{ ins.indent, name });
    return .{ .range = .{ .start = ins.pos, .end = ins.pos }, .newText = new_text };
}

pub fn codeAction(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    range: Transport.Range,
    ctx: CodeActionContext,
) ![]Transport.CodeAction {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);

    const want_quickfix = actionKindAllowed(ctx.only_kinds, "quickfix");
    const want_rewrite = actionKindAllowed(ctx.only_kinds, "refactor.rewrite");
    const want_fix_all = actionKindAllowed(ctx.only_kinds, "source.fixAll");
    const want_organize = actionKindAllowed(ctx.only_kinds, "source.organizeImports");

    var actions: std.ArrayList(Transport.CodeAction) = .empty;
    var fix_all_edits: std.ArrayList(Transport.TextEdit) = .empty;

    if (want_quickfix or want_fix_all) {
        // Gather diagnostics overlapping `range` from both client context and live ZIR diagnostics.
        var diags: std.ArrayList(Transport.Diagnostic) = .empty;
        for (ctx.diagnostics) |d| {
            if (rangesOverlap(d.range, range)) try diags.append(arena, d);
        }
        const local_diags = try diagnostics_mod.diagnostics(arena, ws, doc_id, &.{});
        for (local_diags) |d| {
            if (!rangesOverlap(d.range, range)) continue;
            var dup = false;
            for (diags.items) |existing| {
                if (existing.range.start.line == d.range.start.line and
                    existing.range.start.character == d.range.start.character and
                    std.mem.eql(u8, existing.message, d.message))
                {
                    dup = true;
                    break;
                }
            }
            if (!dup) try diags.append(arena, d);
        }

        for (diags.items) |diag| {
            const is_unused_local = std.mem.find(u8, diag.message, "unused local constant") != null or
                std.mem.find(u8, diag.message, "unused local variable") != null;
            const is_unused_param = std.mem.find(u8, diag.message, "unused function parameter") != null;
            const is_unused_capture = std.mem.find(u8, diag.message, "unused capture") != null;

            if (is_unused_local or is_unused_param or is_unused_capture) {
                const start_off = doc.line_index.positionToByteOffset(doc.source, diag.range.start);
                const tok = findIdentTokenNearOffset(tree, start_off) orelse continue;
                const name = tree.tokenSlice(tok);
                if (std.mem.eql(u8, name, "_")) continue;

                const edit: Transport.TextEdit = if (is_unused_local) blk: {
                    const ins = findAfterSemicolonInsertPoint(doc, tree, tok) orelse continue;
                    break :blk try formatDiscardEdit(arena, ins, name);
                } else if (is_unused_param) blk: {
                    const ins = findFnBodyOpenBraceInsertPoint(doc, tree, tok) orelse continue;
                    break :blk try formatDiscardEdit(arena, ins, name);
                } else blk: {
                    // Unused capture: if capture body is a `{ ... }` block, insert `_ = name;`;
                    // for single-expression captures (`if (opt) |x| return 1;`), replace `|x|` / `|*x|` with `|_|`.
                    if (findCaptureBodyOpenBraceInsertPoint(doc, tree, index, tok)) |ins| {
                        break :blk try formatDiscardEdit(arena, ins, name);
                    }
                    const replace_start = if (tok > 0 and tree.tokenTag(tok - 1) == .asterisk)
                        tree.tokenStart(tok - 1)
                    else
                        tree.tokenStart(tok);
                    const replace_end = tree.tokenStart(tok) + @as(u32, @intCast(name.len));
                    break :blk .{ .range = doc.byteRange(replace_start, replace_end), .newText = "_" };
                };

                const title = if (std.mem.eql(u8, edit.newText, "_"))
                    try arena.print("Discard unused capture '{s}' (`|_|`)", .{name})
                else
                    try arena.print("Discard unused '{s}' (`_ = {s};`)", .{ name, name });
                if (want_quickfix) {
                    try actions.append(arena, try makeSingleEditAction(arena, doc.uri, edit, title, "quickfix", diag, true));
                }
                if (want_fix_all) try appendNonOverlappingEdit(arena, &fix_all_edits, edit);
                continue;
            }

            if (std.mem.find(u8, diag.message, "local variable is never mutated") != null) {
                const start_off = doc.line_index.positionToByteOffset(doc.source, diag.range.start);
                const tok = Workspace.findTokenAtOffset(tree, start_off) orelse continue;
                const var_tok: Ast.TokenIndex = if (tree.tokenTag(tok) == .keyword_var)
                    tok
                else if (tok > 0 and tree.tokenTag(tok - 1) == .keyword_var)
                    tok - 1
                else
                    continue;

                const edit: Transport.TextEdit = .{
                    .range = doc.tokenRange(var_tok),
                    .newText = "const",
                };
                if (want_quickfix) {
                    try actions.append(arena, try makeSingleEditAction(arena, doc.uri, edit, "Change 'var' to 'const'", "quickfix", diag, true));
                }
                if (want_fix_all) try appendNonOverlappingEdit(arena, &fix_all_edits, edit);
                continue;
            }

            if (std.mem.find(u8, diag.message, "pointless discard") != null) {
                const del_range = pointlessDiscardDeleteRange(doc, tree, diag.range) orelse continue;
                const edit: Transport.TextEdit = .{
                    .range = del_range,
                    .newText = "",
                };
                if (want_quickfix) {
                    try actions.append(arena, try makeSingleEditAction(arena, doc.uri, edit, "Remove pointless discard", "quickfix", diag, true));
                }
                if (want_fix_all) try appendNonOverlappingEdit(arena, &fix_all_edits, edit);
            }
        }
    }

    // Structural refactor/quickfix actions at cursor:
    const cursor_off = doc.line_index.positionToByteOffset(doc.source, range.start);
    if (want_quickfix) {
        if (try buildFillSwitchCasesAction(arena, ws, doc, doc_id, tree, cursor_off)) |sw_act| {
            try actions.append(arena, sw_act);
        }
    }
    if (want_rewrite) {
        if (try buildFillStructFieldsAction(arena, ws, doc, doc_id, tree, cursor_off)) |st_act| {
            try actions.append(arena, st_act);
        }
        if (try buildUnnestQualifiedAction(arena, ws, doc, doc_id, tree, index, cursor_off)) |unnest_act| {
            try actions.append(arena, unnest_act);
        }
    }
    if (want_quickfix) {
        if (try buildCreateMissingMethodAction(arena, ws, doc_id, tree, index, cursor_off)) |stub_act| {
            try actions.append(arena, stub_act);
        }
        try appendAutoImportActions(arena, ws, doc, doc_id, tree, cursor_off, &actions);
    }

    // Source action: `source.organizeImports` (scoped to import block unless explicitly requested in `ctx.only_kinds`, + dedup!).
    if (want_organize) {
        const explicit_organize = requestsActionKind(ctx.only_kinds, "source.organizeImports");
        if (try buildOrganizeImportsAction(arena, doc, tree, range, explicit_organize)) |org_action| {
            try actions.append(arena, org_action);
        }
    }

    // Source action: `source.fixAll` (combines all non-overlapping safe quickfixes in one edit).
    if (want_fix_all and fix_all_edits.items.len > 0) {
        try actions.append(arena, try makeFileEditsAction(arena, doc.uri, fix_all_edits.items, "Fix all auto-fixable issues", "source.fixAll"));
    }

    return actions.items;
}

const BraceCloseInsert = struct {
    edit_range: Transport.Range,
    separate_comma_pos: ?Transport.Position = null,
    inline_comma: bool = false,
};

fn prepareBraceCloseInsert(
    doc: *const Workspace.Document,
    tree: *const Ast,
    insert_offset: u32,
    close_pos: Transport.Position,
    is_single_line: bool,
    need_comma: bool,
) BraceCloseInsert {
    const base_pos: Transport.Position = if (!is_single_line and isOnlyWhitespaceBeforeOnLine(doc, insert_offset))
        .{ .line = close_pos.line, .character = 0 }
    else
        close_pos;
    if (!need_comma) return .{ .edit_range = .{ .start = base_pos, .end = base_pos } };
    if (is_single_line) return .{ .edit_range = .{ .start = base_pos, .end = base_pos }, .inline_comma = true };
    if (prevTokenEndByte(tree, insert_offset)) |prev_end| {
        const end_byte = doc.line_index.positionToByteOffset(doc.source, base_pos);
        if (prev_end <= end_byte and std.mem.trim(u8, doc.source[prev_end..end_byte], " \t\r\n").len == 0) {
            return .{
                .edit_range = .{
                    .start = doc.line_index.byteOffsetToPosition(doc.source, prev_end),
                    .end = base_pos,
                },
                .inline_comma = true,
            };
        }
        return .{
            .edit_range = .{ .start = base_pos, .end = base_pos },
            .separate_comma_pos = doc.line_index.byteOffsetToPosition(doc.source, prev_end),
        };
    }
    return .{ .edit_range = .{ .start = base_pos, .end = base_pos }, .inline_comma = true };
}

fn makeBraceCloseAction(
    arena: Allocator,
    uri: []const u8,
    prep: BraceCloseInsert,
    new_text: []const u8,
    title: []const u8,
    kind: []const u8,
) !Transport.CodeAction {
    const edits = if (prep.separate_comma_pos) |cpos| blk: {
        const pair = try arena.alloc(Transport.TextEdit, 2);
        pair[0] = .{ .range = .{ .start = cpos, .end = cpos }, .newText = "," };
        pair[1] = .{ .range = prep.edit_range, .newText = new_text };
        break :blk pair;
    } else blk: {
        const single = try arena.alloc(Transport.TextEdit, 1);
        single[0] = .{ .range = prep.edit_range, .newText = new_text };
        break :blk single;
    };
    return try makeFileEditsAction(arena, uri, edits, title, kind);
}

fn buildFillSwitchCasesAction(
    arena: Allocator,
    ws: *Workspace,
    doc: *const Workspace.Document,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    cursor_off: u32,
) !?Transport.CodeAction {
    const sw = (try ws.resolveSwitchContext(doc_id, cursor_off)) orelse return null;
    if (sw.has_else) return null;

    const close_pos = doc.line_index.byteOffsetToPosition(doc.source, sw.insert_offset);
    const open_pos = doc.line_index.byteOffsetToPosition(doc.source, sw.lbrace_offset);
    const base_indent = lineIndent(doc, open_pos.line);
    const arm_indent = try arena.print("{s}    ", .{base_indent});
    const is_single_line = open_pos.line == close_pos.line;

    const need_comma = !sw.is_empty and !sw.has_trailing_comma and needsLeadingCommaBefore(tree, sw.insert_offset);
    const prep = prepareBraceCloseInsert(doc, tree, sw.insert_offset, close_pos, is_single_line, need_comma);

    var buf: std.ArrayList(u8) = .empty;
    var missing_count: usize = 0;

    switch (sw.target) {
        .error_set => |eset| {
            var missing_errors: std.ArrayList([]const u8) = .empty;
            for (eset.entries()) |e| {
                if (sw.isTagCovered(e.name)) continue;
                try missing_errors.append(arena, e.name);
            }
            if (missing_errors.items.len == 0) return null;
            missing_count = missing_errors.items.len;

            if (prep.inline_comma) try buf.append(arena, ',');
            if (is_single_line or prep.inline_comma) try buf.append(arena, '\n');
            for (missing_errors.items) |ename| {
                const fmt_name = try common.formatZigIdent(arena, ename);
                try buf.appendSlice(arena, try arena.print("{s}error.{s} => {{}},\n", .{ arm_indent, fmt_name }));
            }
        },
        .@"enum", .tagged_union => |container| {
            const is_tagged_union = (sw.target == .tagged_union);
            const ctree = try ws.ensureAst(container.doc_id);
            const decls = (try ws.ensureIndex(container.doc_id)).scopeDecls(container.scope);

            var missing: std.ArrayList(Workspace.Decl) = .empty;
            for (decls) |d| {
                if (d.kind != .enum_field and d.kind != .container_field) continue;
                if (sw.isTagCovered(d.name)) continue;
                try missing.append(arena, d);
            }
            if (missing.items.len == 0) return null;
            missing_count = missing.items.len;

            if (prep.inline_comma) try buf.append(arena, ',');
            if (is_single_line or prep.inline_comma) try buf.append(arena, '\n');

            for (missing.items) |d| {
                const fmt_name = try common.formatZigIdent(arena, d.name);
                const has_payload = is_tagged_union and hasNonVoidFieldPayload(ctree, d);
                if (has_payload) {
                    try buf.appendSlice(arena, try arena.print("{s}.{s} => |payload| {{ _ = payload; }},\n", .{ arm_indent, fmt_name }));
                } else {
                    try buf.appendSlice(arena, try arena.print("{s}.{s} => {{}},\n", .{ arm_indent, fmt_name }));
                }
            }
        },
    }
    if (is_single_line) try buf.appendSlice(arena, base_indent);

    return try makeBraceCloseAction(
        arena,
        doc.uri,
        prep,
        buf.items,
        try arena.print("Fill missing switch cases ({d})", .{missing_count}),
        "quickfix",
    );
}

fn buildFillStructFieldsAction(
    arena: Allocator,
    ws: *Workspace,
    doc: *const Workspace.Document,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    cursor_off: u32,
) !?Transport.CodeAction {
    const sctx = (try ws.resolveExpectedStructInit(doc_id, cursor_off)) orelse return null;
    const decls = (try ws.ensureIndex(sctx.container.doc_id)).scopeDecls(sctx.container.scope);

    var missing: std.ArrayList(Workspace.Decl) = .empty;
    for (decls) |d| {
        if (d.kind != .container_field) continue;
        if (d.init_node != .none) continue; // only required fields
        if (sctx.isFieldAssigned(d.name)) continue;
        try missing.append(arena, d);
    }
    if (missing.items.len == 0) return null;

    const close_pos = doc.line_index.byteOffsetToPosition(doc.source, sctx.insert_offset);
    const open_pos = doc.line_index.byteOffsetToPosition(doc.source, sctx.lbrace_offset);
    const is_single_line = open_pos.line == close_pos.line;
    const need_comma = !is_single_line and !sctx.is_empty and !sctx.has_trailing_comma and needsLeadingCommaBefore(tree, sctx.insert_offset);
    const prep = prepareBraceCloseInsert(doc, tree, sctx.insert_offset, close_pos, is_single_line, need_comma);

    var buf: std.ArrayList(u8) = .empty;
    if (is_single_line) {
        for (missing.items, 0..) |d, i| {
            if (i == 0) {
                if (!sctx.is_empty and !sctx.has_trailing_comma) {
                    try buf.appendSlice(arena, ", ");
                } else {
                    try buf.append(arena, ' ');
                }
            } else {
                try buf.appendSlice(arena, ", ");
            }
            const fmt_name = try common.formatZigIdent(arena, d.name);
            try buf.appendSlice(arena, try arena.print(".{s} = undefined", .{fmt_name}));
        }
        try buf.append(arena, ' ');
    } else {
        const field_indent = try arena.print("{s}    ", .{lineIndent(doc, open_pos.line)});
        if (prep.inline_comma) try buf.appendSlice(arena, ",\n");
        for (missing.items) |d| {
            const fmt_name = try common.formatZigIdent(arena, d.name);
            try buf.appendSlice(arena, try arena.print("{s}.{s} = undefined,\n", .{ field_indent, fmt_name }));
        }
    }

    return try makeBraceCloseAction(
        arena,
        doc.uri,
        prep,
        buf.items,
        try arena.print("Fill missing struct fields ({d})", .{missing.items.len}),
        "refactor.rewrite",
    );
}

fn hasNonVoidFieldPayload(tree: *const Ast, decl: Workspace.Decl) bool {
    const tn = decl.type_node.unwrap() orelse return false;
    const raw = std.mem.trim(u8, tree.getNodeSource(tn), " \t\r\n");
    return raw.len > 0 and !std.mem.eql(u8, raw, "void");
}

fn lastTokenBeforeOffset(tree: *const Ast, insert_offset: u32) ?Ast.TokenIndex {
    if (insert_offset == 0 or tree.tokens.len == 0) return null;
    var idx = Workspace.findTokenIndexAtOrBefore(tree, insert_offset - 1);
    if (tree.tokenStart(idx) >= insert_offset) return null;
    while (true) {
        const tag = tree.tokenTag(idx);
        if (tag != .eof and tag != .doc_comment and tag != .container_doc_comment) return idx;
        if (idx == 0) return null;
        idx -= 1;
    }
}

fn prevTokenEndByte(tree: *const Ast, insert_offset: u32) ?u32 {
    const prev = lastTokenBeforeOffset(tree, insert_offset) orelse return null;
    return tree.tokenStart(prev) + @as(u32, @intCast(tree.tokenSlice(prev).len));
}

fn needsLeadingCommaBefore(tree: *const Ast, insert_offset: u32) bool {
    const prev = lastTokenBeforeOffset(tree, insert_offset) orelse return false;
    return switch (tree.tokenTag(prev)) {
        .comma, .l_brace => false,
        else => true,
    };
}

fn isOnlyWhitespaceBeforeOnLine(doc: *const Workspace.Document, byte_offset: u32) bool {
    const pos = doc.line_index.byteOffsetToPosition(doc.source, byte_offset);
    if (pos.line >= doc.line_index.line_starts.len) return false;
    const line_start = doc.line_index.line_starts[pos.line];
    const end = @min(byte_offset, @as(u32, @intCast(doc.source.len)));
    if (end < line_start) return false;
    for (doc.source[line_start..end]) |c| {
        if (c != ' ' and c != '\t') return false;
    }
    return true;
}

fn posOrder(a: Transport.Position, b: Transport.Position) std.math.Order {
    if (a.line != b.line) return std.math.order(a.line, b.line);
    return std.math.order(a.character, b.character);
}

fn editsOverlap(a: Transport.Range, b: Transport.Range) bool {
    const a_empty = posOrder(a.start, a.end) == .eq;
    const b_empty = posOrder(b.start, b.end) == .eq;
    if (a_empty and b_empty) return posOrder(a.start, b.start) == .eq;
    if (a_empty) return posOrder(a.start, b.start) != .lt and posOrder(a.start, b.end) != .gt;
    if (b_empty) return posOrder(b.start, a.start) != .lt and posOrder(b.start, a.end) != .gt;
    return posOrder(a.start, b.end) == .lt and posOrder(b.start, a.end) == .lt;
}

fn appendNonOverlappingEdit(
    arena: Allocator,
    list: *std.ArrayList(Transport.TextEdit),
    edit: Transport.TextEdit,
) !void {
    const edit_is_insert = posOrder(edit.range.start, edit.range.end) == .eq;
    for (list.items) |*existing| {
        const existing_is_insert = posOrder(existing.range.start, existing.range.end) == .eq;
        if (edit_is_insert and existing_is_insert and posOrder(existing.range.start, edit.range.start) == .eq) {
            // Merge multiple inserts at the exact same position (e.g. multiple unused params in one fn).
            if (std.mem.find(u8, existing.newText, edit.newText) == null) {
                existing.newText = try arena.print("{s}{s}", .{ existing.newText, edit.newText });
            }
            return;
        }
        if (editsOverlap(existing.range, edit.range)) return;
    }
    try list.append(arena, edit);
}

fn pointlessDiscardDeleteRange(
    doc: *const Workspace.Document,
    tree: *const Ast,
    diag_range: Transport.Range,
) ?Transport.Range {
    const line_count = doc.line_index.lineCount();
    if (diag_range.start.line >= line_count) return null;

    // Locate the `_ = expr;` token span starting at/near `diag_range.start` (handles `_`, `=`, or `x` on another line).
    const start_off = doc.line_index.positionToByteOffset(doc.source, diag_range.start);
    const base_tok = Workspace.findTokenAtOffset(tree, start_off) orelse return null;
    var underscore_tok: ?Ast.TokenIndex = null;
    if (tree.tokenTag(base_tok) == .identifier and std.mem.eql(u8, tree.tokenSlice(base_tok), "_")) {
        underscore_tok = base_tok;
    } else if (base_tok > 0 and tree.tokenTag(base_tok - 1) == .identifier and std.mem.eql(u8, tree.tokenSlice(base_tok - 1), "_")) {
        underscore_tok = base_tok - 1;
    } else if (base_tok >= 2 and tree.tokenTag(base_tok - 1) == .equal and
        tree.tokenTag(base_tok - 2) == .identifier and std.mem.eql(u8, tree.tokenSlice(base_tok - 2), "_"))
    {
        underscore_tok = base_tok - 2;
    }
    const utok = underscore_tok orelse return null;

    const st = findBalancedSemicolon(tree, utok) orelse return null;

    const stmt_start = tree.tokenStart(utok);
    const stmt_end = tree.tokenStart(st) + 1;
    const stmt_start_line = doc.line_index.byteOffsetToPosition(doc.source, stmt_start).line;
    const stmt_end_line = doc.line_index.byteOffsetToPosition(doc.source, tree.tokenStart(st)).line;
    const s_line_start = doc.line_index.line_starts[stmt_start_line];
    const e_line_end: u32 = if (stmt_end_line + 1 < line_count)
        doc.line_index.line_starts[stmt_end_line + 1]
    else
        @intCast(doc.source.len);

    const only_ws_before = stmt_start >= s_line_start and
        std.mem.trim(u8, doc.source[s_line_start..stmt_start], " \t").len == 0;
    const after_slice = if (stmt_end <= e_line_end) doc.source[stmt_end..e_line_end] else "";
    const only_ws_after = std.mem.trim(u8, after_slice, " \t\r\n").len == 0;
    if (only_ws_before and only_ws_after) {
        if (stmt_end_line + 1 < line_count) {
            return .{
                .start = .{ .line = stmt_start_line, .character = 0 },
                .end = .{ .line = stmt_end_line + 1, .character = 0 },
            };
        }
        return .{
            .start = .{ .line = stmt_start_line, .character = 0 },
            .end = doc.line_index.byteOffsetToPosition(doc.source, @intCast(doc.source.len)),
        };
    }
    // Statement shares a line with other code: delete only the statement span (never touch sibling statements).
    var del_start = stmt_start;
    if (!only_ws_before and del_start > s_line_start and doc.source[del_start - 1] == ' ') {
        del_start -= 1;
    }
    return doc.byteRange(del_start, stmt_end);
}

const ImportDeclItem = struct {
    start_line: u32,
    end_line: u32,
    specifier: []const u8,
    text: []const u8,
    decl_text: []const u8,
    tier: u8,

    fn lessThan(_: void, a: ImportDeclItem, b: ImportDeclItem) bool {
        if (a.tier != b.tier) return a.tier < b.tier;
        return std.mem.order(u8, a.specifier, b.specifier) == .lt;
    }
};

fn importSortTier(spec: []const u8) u8 {
    if (std.mem.eql(u8, spec, "std")) return 0;
    if (std.mem.eql(u8, spec, "builtin")) return 1;
    if (std.mem.endsWith(u8, spec, ".zig") or std.mem.endsWith(u8, spec, ".zon")) return 3;
    return 2;
}

fn requestsActionKind(only_kinds: []const []const u8, target: []const u8) bool {
    for (only_kinds) |k| {
        if (k.len == 0) continue;
        if (std.mem.eql(u8, k, target)) return true;
        if (std.mem.startsWith(u8, target, k) and target.len > k.len and target[k.len] == '.') return true;
    }
    return false;
}

fn actionKindAllowed(only_kinds: []const []const u8, target: []const u8) bool {
    if (only_kinds.len == 0) return true;
    return requestsActionKind(only_kinds, target);
}

/// `#3294`: Unnest qualified identifier (`std.mem.Allocator` -> `const Allocator = std.mem.Allocator;`).
fn buildUnnestQualifiedAction(
    arena: Allocator,
    ws: *Workspace,
    doc: *const Workspace.Document,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    cursor_off: u32,
) !?Transport.CodeAction {
    if (tree.mode != .zig) return null;
    const tok = Workspace.findTokenAtOffset(tree, cursor_off) orelse return null;
    if (tree.tokenTag(tok) != .identifier) return null;
    if (tok < 2 or tree.tokenTag(tok - 1) != .period) return null;

    // Only trigger on the final segment of a qualified type/namespace chain (not a field before `.`, not a method call `(`).
    const next_tag: ?std.zig.Token.Tag = if (tok + 1 < tree.tokens.len) tree.tokenTag(tok + 1) else null;
    if (next_tag == .period or next_tag == .l_paren) return null;

    const recv_kind = (try ws.classifyDotReceiver(doc_id, tok - 1)).kind;
    if (recv_kind != .namespace_or_type) return null;

    // Walk backward across `ident . ident . ...` to locate the start of the full qualified chain.
    var first_chain_tok: Ast.TokenIndex = tok;
    while (first_chain_tok >= 2 and
        tree.tokenTag(first_chain_tok - 1) == .period and
        tree.tokenTag(first_chain_tok - 2) == .identifier)
    {
        first_chain_tok -= 2;
    }
    if (first_chain_tok == tok) return null;

    const chain_start = tree.tokenStart(first_chain_tok);
    const leaf_name = tree.tokenSlice(tok);
    const leaf_norm = Workspace.stripQuotedIdent(leaf_name);
    if (std.zig.primitives.isPrimitive(leaf_norm)) return null;
    const chain_end = tree.tokenStart(tok) + @as(u32, @intCast(leaf_name.len));
    if (chain_end <= chain_start or chain_end > doc.source.len) return null;
    const full_chain = doc.source[chain_start..chain_end];
    const root_name = Workspace.stripQuotedIdent(tree.tokenSlice(first_chain_tok));

    // Don't offer unnest if cursor is already inside `const <leaf_name> = <full_chain>;`.
    if (first_chain_tok >= 3 and
        tree.tokenTag(first_chain_tok - 1) == .equal and
        tree.tokenTag(first_chain_tok - 2) == .identifier and
        std.mem.eql(u8, Workspace.stripQuotedIdent(tree.tokenSlice(first_chain_tok - 2)), leaf_norm))
    {
        return null;
    }

    // Reject unnesting if the cursor's own enclosing scope shadows `leaf_name` with a local decl.
    const cursor_scope = Workspace.findScopeAt(index, chain_start);
    const cursor_root_decl = Workspace.lookupInScopeChain(index, cursor_scope, root_name);
    if (Workspace.lookupInScopeChain(index, cursor_scope, leaf_norm)) |shadow_idx| {
        if (index.decls[@backingInt(shadow_idx)].scope != .root) return null;
    }

    // Check if `leaf_name` is already bound in root scope (avoid shadowing a different decl!).
    var need_alias_insert = true;
    var existing_alias_span: ?Workspace.ByteSpan = null;
    if (Workspace.lookupMember(index, .root, leaf_norm)) |existing_didx| {
        const existing_decl = index.decls[@backingInt(existing_didx)];
        const init_n = existing_decl.init_node.unwrap() orelse return null;
        const init_src = std.mem.trim(u8, tree.getNodeSource(init_n), " \t\r\n");
        if (!std.mem.eql(u8, init_src, full_chain)) return null;
        need_alias_insert = false;
        const decl_first = tree.firstToken(existing_decl.node);
        const decl_last = tree.lastToken(existing_decl.node);
        existing_alias_span = .{
            .start = tree.tokenStart(decl_first),
            .end = tree.tokenStart(decl_last) + @as(u32, @intCast(tree.tokenSlice(decl_last).len)),
        };
    }

    var edits: std.ArrayList(Transport.TextEdit) = .empty;
    if (need_alias_insert) {
        const ins_pos = common.findTopImportInsertPos(doc, tree);
        const nl = detectLineEnding(doc.source);
        const prefix_nl: []const u8 = if (needsLeadingNewlineAtPos(doc, ins_pos)) nl else "";
        try edits.append(arena, .{
            .range = .{ .start = ins_pos, .end = ins_pos },
            .newText = try arena.print("{s}const {s} = {s};{s}", .{ prefix_nl, leaf_name, full_chain, nl }),
        });
    }

    // Replace all exact AST token-chain occurrences of `first_chain_tok..tok` in this document
    // (never touches string literals or `//` comments!).
    const seg_count: usize = (@as(usize, tok) - @as(usize, first_chain_tok)) / 2 + 1;
    const chain_tok_len: usize = seg_count * 2 - 1;
    var ti: usize = 0;
    while (ti + chain_tok_len <= tree.tokens.len) {
        if (tree.tokenTag(@intCast(ti)) != .identifier) {
            ti += 1;
            continue;
        }
        if (ti > 0 and tree.tokenTag(@intCast(ti - 1)) == .period) {
            ti += 1;
            continue;
        }
        const end_ti = ti + chain_tok_len - 1;
        if (end_ti + 1 < tree.tokens.len and tree.tokenTag(@intCast(end_ti + 1)) == .period) {
            ti += 1;
            continue;
        }

        var matched = true;
        var k: usize = 0;
        while (k < chain_tok_len) : (k += 1) {
            const cand_tok: Ast.TokenIndex = @intCast(ti + k);
            const ref_tok: Ast.TokenIndex = first_chain_tok + @as(Ast.TokenIndex, @intCast(k));
            if ((k & 1) == 1) {
                if (tree.tokenTag(cand_tok) != .period) {
                    matched = false;
                    break;
                }
            } else {
                if (tree.tokenTag(cand_tok) != .identifier or
                    !std.mem.eql(u8, tree.tokenSlice(cand_tok), tree.tokenSlice(ref_tok)))
                {
                    matched = false;
                    break;
                }
            }
        }
        if (!matched) {
            ti += 1;
            continue;
        }

        const start_byte = tree.tokenStart(@intCast(ti));
        // Skip replacing occurrences inside scopes where a local/param shadows `leaf_name` or `root_name`.
        const occ_scope = Workspace.findScopeAt(index, start_byte);
        if (Workspace.lookupInScopeChain(index, occ_scope, leaf_norm)) |shadow_idx| {
            if (index.decls[@backingInt(shadow_idx)].scope != .root) {
                ti = end_ti + 1;
                continue;
            }
        }
        if (Workspace.lookupInScopeChain(index, occ_scope, root_name) != cursor_root_decl) {
            ti = end_ti + 1;
            continue;
        }
        const end_tok: Ast.TokenIndex = @intCast(end_ti);
        const end_byte = tree.tokenStart(end_tok) + @as(u32, @intCast(tree.tokenSlice(end_tok).len));
        if (existing_alias_span) |aspan| {
            if (start_byte >= aspan.start and end_byte <= aspan.end) {
                ti = end_ti + 1;
                continue;
            }
        }
        const match_range = doc.byteRange(start_byte, end_byte);
        try edits.append(arena, .{
            .range = match_range,
            .newText = leaf_name,
        });
        ti = end_ti + 1;
    }
    if (edits.items.len == 0) return null;

    return try makeFileEditsAction(
        arena,
        doc.uri,
        edits.items,
        try arena.print("Unnest '{s}' to const {s} = {s}", .{ leaf_name, leaf_name, full_chain }),
        "refactor.rewrite",
    );
}

/// `#3316`: Create missing method or static function stub on resolved workspace container.
fn buildCreateMissingMethodAction(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    cursor_off: u32,
) !?Transport.CodeAction {
    if (tree.mode != .zig) return null;
    const tok = Workspace.findTokenAtOffset(tree, cursor_off) orelse return null;
    if (tree.tokenTag(tok) != .identifier) return null;
    if (tok < 2 or tree.tokenTag(tok - 1) != .period) return null;
    if (tok + 1 >= tree.tokens.len or tree.tokenTag(tok + 1) != .l_paren) return null;

    // Only trigger when the method/function is genuinely unresolved!
    if ((try ws.resolveSymbolAt(doc_id, tree.tokenStart(tok))) != null) return null;

    const scope = Workspace.findScopeAt(index, tree.tokenStart(tok - 1));
    const recv = try ws.classifyDotReceiver(doc_id, tok - 1);
    const target = recv.target orelse return null;
    if (ws.isStdLibDoc(target.doc_id)) return null;

    const tdoc = ws.getDoc(target.doc_id);
    _ = try ws.ensureAst(target.doc_id);
    const tidx = try ws.ensureIndex(target.doc_id);
    const tscope = tidx.scopes[@backingInt(target.scope)];

    var container_name: []const u8 = "@This()";
    if (Workspace.findDeclOwningScope(tidx, target.scope)) |owner_idx| {
        container_name = try common.formatZigIdent(arena, tidx.decls[@backingInt(owner_idx)].name);
    }

    const is_value_recv = recv.kind == .value;
    const recv_is_const = is_value_recv and try isConstValueReceiver(ws, doc_id, tree, index, scope, tok - 1);
    const fn_name = tree.tokenSlice(tok);

    // Find enclosing call AST node ending its `fn_expr` at `tok` to infer parameter names & types.
    var param_list: std.ArrayList(u8) = .empty;
    var used_pnames: std.StringHashMapUnmanaged(void) = .empty;
    if (is_value_recv) {
        const ptr_prefix: []const u8 = if (recv_is_const) "*const " else "*";
        try param_list.appendSlice(arena, try arena.print("self: {s}{s}", .{ ptr_prefix, container_name }));
        try used_pnames.put(arena, "self", {});
    }

    const lparen_tok = tok + 1;
    for (1..tree.nodes.len) |ni_usize| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni_usize)));
        switch (tree.nodeTag(node)) {
            .call_one, .call_one_comma, .call, .call_comma => {},
            else => continue,
        }
        var cbuf: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&cbuf, node) orelse continue;
        if (call.ast.lparen != lparen_tok) continue;

        for (call.ast.params, 0..) |arg_node, ai| {
            if (param_list.items.len > 0) try param_list.appendSlice(arena, ", ");
            const base_name: []const u8 = switch (tree.nodeTag(arg_node)) {
                .identifier => Workspace.stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(arg_node))),
                .field_access => Workspace.stripQuotedIdent(tree.tokenSlice(tree.nodeData(arg_node).node_and_token[1])),
                else => try arena.print("arg{d}", .{ai}),
            };
            var pname = if (common.isValidZigIdent(base_name)) base_name else try arena.print("arg{d}", .{ai});
            if (used_pnames.contains(pname)) {
                var suffix: usize = 1;
                while (true) : (suffix += 1) {
                    const cand = try arena.print("{s}_{d}", .{ pname, suffix });
                    if (!used_pnames.contains(cand)) {
                        pname = cand;
                        break;
                    }
                }
            }
            try used_pnames.put(arena, pname, {});
            const arg_ty = try ws.resolveExprType(doc_id, scope, arg_node);
            const raw_ty = arg_ty.formatBrief(arena) orelse "anytype";
            const clean_ty: []const u8 = if (std.mem.eql(u8, raw_ty, "comptime_int"))
                "usize"
            else if (std.mem.eql(u8, raw_ty, "comptime_float"))
                "f64"
            else if (std.mem.eql(u8, raw_ty, "container") or std.mem.eql(u8, raw_ty, "fn") or raw_ty.len == 0)
                "anytype"
            else
                raw_ty;
            try param_list.appendSlice(arena, try arena.print("{s}: {s}", .{ pname, clean_ty }));
        }
        break;
    }

    // Insertion point: right before closing `}` of container scope (or end of file for `.root`).
    var insert_pos: Transport.Position = undefined;
    var indent: []const u8 = "";
    const nl = detectLineEnding(tdoc.source);
    var leading_nl: []const u8 = nl;
    if (target.scope == .root) {
        insert_pos = tdoc.line_index.byteOffsetToPosition(tdoc.source, @intCast(tdoc.source.len));
        if (needsLeadingNewlineAtPos(tdoc, insert_pos)) {
            leading_nl = try arena.print("{s}{s}", .{ nl, nl });
        }
    } else {
        const close_byte = if (tscope.end_byte > 0 and tscope.end_byte <= tdoc.source.len and tdoc.source[tscope.end_byte - 1] == '}')
            tscope.end_byte - 1
        else
            tscope.end_byte;
        const close_pos = tdoc.line_index.byteOffsetToPosition(tdoc.source, close_byte);
        const container_indent = lineIndent(tdoc, close_pos.line);
        indent = try arena.print("{s}    ", .{container_indent});
        insert_pos = if (isOnlyWhitespaceBeforeOnLine(tdoc, close_byte))
            .{ .line = close_pos.line, .character = 0 }
        else
            close_pos;
    }

    const stub_text = if (is_value_recv)
        try arena.print("{s}{s}pub fn {s}({s}) void {{{s}{s}    _ = self;{s}{s}}}{s}", .{
            leading_nl, indent, fn_name, param_list.items, nl, indent, nl, indent, nl,
        })
    else
        try arena.print("{s}{s}pub fn {s}({s}) void {{{s}{s}}}{s}", .{
            leading_nl, indent, fn_name, param_list.items, nl, indent, nl,
        });

    return try makeSingleEditAction(
        arena,
        tdoc.uri,
        .{ .range = .{ .start = insert_pos, .end = insert_pos }, .newText = stub_text },
        try arena.print("Create {s} '{s}' on {s}", .{
            if (is_value_recv) "method" else "function",
            fn_name,
            container_name,
        }),
        "quickfix",
        null,
        false,
    );
}

/// `#74`: Auto-import unresolved identifier from `std`, `builtin`, registered BSP modules, or indexed workspace `.zig` files.
fn appendAutoImportActions(
    arena: Allocator,
    ws: *Workspace,
    doc: *const Workspace.Document,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    cursor_off: u32,
    actions: *std.ArrayList(Transport.CodeAction),
) !void {
    if (tree.mode != .zig) return;
    const tok = Workspace.findTokenAtOffset(tree, cursor_off) orelse return;
    if (tree.tokenTag(tok) != .identifier) return;
    if (tok > 0 and tree.tokenTag(tok - 1) == .period) return;

    const name = tree.tokenSlice(tok);
    if (name.len == 0 or std.mem.eql(u8, name, "_") or std.zig.primitives.isPrimitive(name)) return;
    if ((try ws.resolveSymbolAt(doc_id, tree.tokenStart(tok))) != null) return;

    const ins_pos = common.findTopImportInsertPos(doc, tree);
    const ins_range: Transport.Range = .{ .start = ins_pos, .end = ins_pos };
    const nl = detectLineEnding(doc.source);
    const prefix_nl: []const u8 = if (needsLeadingNewlineAtPos(doc, ins_pos)) nl else "";
    var emitted: usize = 0;
    var seen_specs: std.StringHashMapUnmanaged(void) = .empty;

    // 1. Direct `std` / `builtin` import
    if (std.mem.eql(u8, name, "std") or std.mem.eql(u8, name, "builtin")) {
        try actions.append(arena, try makeSingleEditAction(
            arena,
            doc.uri,
            .{
                .range = ins_range,
                .newText = try arena.print("{s}const {s} = @import(\"{s}\");{s}", .{ prefix_nl, name, name, nl }),
            },
            try arena.print("Import '{s}' from '{s}'", .{ name, name }),
            "quickfix",
            null,
            true,
        ));
        return;
    }

    // 2. Direct BSP module name match (scoped or global)
    if (ws.hasNamedImport(doc_id, name)) {
        try seen_specs.put(arena, name, {});
        try actions.append(arena, try makeSingleEditAction(
            arena,
            doc.uri,
            .{
                .range = ins_range,
                .newText = try arena.print("{s}const {s} = @import(\"{s}\");{s}", .{ prefix_nl, name, name, nl }),
            },
            try arena.print("Import '{s}' from '{s}'", .{ name, name }),
            "quickfix",
            null,
            false,
        ));
        emitted += 1;
    }

    // 3. Indexed workspace `.zig` files: file-as-struct match (`Foo.zig` -> `Foo`) or `pub` root decl match.
    for (try common.collectWorkspaceAutoImports(arena, ws, doc_id, name, true, 8)) |m| {
        if (emitted >= 5) break;
        if (seen_specs.contains(m.specifier)) continue;
        try seen_specs.put(arena, m.specifier, {});

        const new_text = if (m.decl_kind == null)
            try arena.print("{s}const {s} = @import(\"{s}\");{s}", .{ prefix_nl, name, m.specifier, nl })
        else
            try arena.print("{s}const {s} = @import(\"{s}\").{s};{s}", .{ prefix_nl, name, m.specifier, name, nl });

        try actions.append(arena, try makeSingleEditAction(
            arena,
            doc.uri,
            .{ .range = ins_range, .newText = new_text },
            try arena.print("Import '{s}' from '{s}'", .{ name, m.specifier }),
            "quickfix",
            null,
            false,
        ));
        emitted += 1;
    }
}

fn buildOrganizeImportsAction(
    arena: Allocator,
    doc: *const Workspace.Document,
    tree: *const Ast,
    request_range: Transport.Range,
    explicit_request: bool,
) !?Transport.CodeAction {
    if (tree.mode != .zig or tree.errors.len != 0) return null;
    const root_decls = tree.rootDecls();
    if (root_decls.len < 2) return null;

    var all_edits: std.ArrayList(Transport.TextEdit) = .empty;
    var group: std.ArrayList(ImportDeclItem) = .empty;
    var cursor_near_imports = false;

    for (root_decls) |decl_node| {
        const maybe_item = extractTopLevelImportDecl(doc, tree, decl_node);
        if (maybe_item) |item| {
            if (group.items.len > 0 and item.start_line > group.items[group.items.len - 1].end_line + 1) {
                if (groupTouchesRange(group.items, request_range)) cursor_near_imports = true;
                try flushImportGroupEdit(arena, doc, &group, &all_edits);
            }
            try group.append(arena, item);
        } else {
            if (group.items.len > 0 and groupTouchesRange(group.items, request_range)) cursor_near_imports = true;
            try flushImportGroupEdit(arena, doc, &group, &all_edits);
        }
    }
    if (group.items.len > 0 and groupTouchesRange(group.items, request_range)) cursor_near_imports = true;
    try flushImportGroupEdit(arena, doc, &group, &all_edits);

    // `#3258`: Only surface `Organize imports` on generic code-action requests when cursor is
    // inside or adjacent to the import block (always surface when explicitly requested via `context.only`).
    if (!explicit_request and !cursor_near_imports) return null;
    if (all_edits.items.len == 0) return null;
    return try makeFileEditsAction(arena, doc.uri, all_edits.items, "Organize imports", "source.organizeImports");
}

fn groupTouchesRange(items: []const ImportDeclItem, range: Transport.Range) bool {
    if (items.len == 0) return false;
    const g_start = items[0].start_line;
    const g_end = items[items.len - 1].end_line;
    // Adjacent within 1 line counts as near the import block.
    const low = if (g_start > 0) g_start - 1 else 0;
    const high = g_end + 1;
    return !(range.end.line < low or range.start.line > high);
}

fn extractTopLevelImportDecl(
    doc: *const Workspace.Document,
    tree: *const Ast,
    node: Ast.Node.Index,
) ?ImportDeclItem {
    switch (tree.nodeTag(node)) {
        .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {},
        else => return null,
    }
    const vd = tree.fullVarDecl(node) orelse return null;
    const init_n = vd.ast.init_node.unwrap() orelse return null;
    const imp = common.extractImportSpecifierUnwrapped(tree, init_n) orelse return null;

    const first_tok = tree.firstToken(node);
    const last_tok = tree.lastToken(node);
    var semi_tok = last_tok;
    if (semi_tok + 1 < tree.tokens.len and tree.tokenTag(semi_tok + 1) == .semicolon) {
        semi_tok += 1;
    }

    const decl_start_byte = tree.tokenStart(first_tok);
    const decl_end_byte = tree.tokenStart(semi_tok) + @as(u32, @intCast(tree.tokenSlice(semi_tok).len));
    var start_line = doc.line_index.byteOffsetToPosition(doc.source, decl_start_byte).line;
    const end_line = doc.line_index.byteOffsetToPosition(doc.source, tree.tokenStart(semi_tok)).line;

    // Guard against multiple declarations sharing the same line (`const a = @import(...); const b = @import(...);`).
    const line_start_byte = doc.line_index.line_starts[start_line];
    const line_end_byte: u32 = if (end_line + 1 < doc.line_index.line_starts.len)
        doc.line_index.line_starts[end_line + 1]
    else
        @intCast(doc.source.len);
    if (std.mem.trim(u8, doc.source[line_start_byte..decl_start_byte], " \t").len != 0) return null;
    if (decl_end_byte < line_end_byte) {
        const trailing = std.mem.trim(u8, doc.source[decl_end_byte..line_end_byte], " \t\r\n");
        if (trailing.len > 0 and !std.mem.startsWith(u8, trailing, "//")) return null;
    }

    // Attach immediately preceding contiguous `///` doc comments (and `//` comments that aren't
    // top-of-file license/copyright banners), NEVER `//!` container docs!
    var cand_line = start_line;
    while (cand_line > 0 and isNonContainerCommentLine(doc, cand_line - 1)) {
        cand_line -= 1;
    }
    if (cand_line < start_line) {
        const first_trimmed = std.mem.trimStart(u8, doc.lineSlice(cand_line), " \t");
        const is_license_banner = cand_line == 0 and !std.mem.startsWith(u8, first_trimmed, "///") and
            (std.ascii.findIgnoreCase(first_trimmed, "copyright") != null or
                std.ascii.findIgnoreCase(first_trimmed, "spdx-license") != null or
                std.ascii.findIgnoreCase(first_trimmed, "licensed under") != null);
        if (!is_license_banner) {
            start_line = cand_line;
        }
    }

    const start_byte = doc.line_index.line_starts[start_line];
    const raw = std.mem.trimEnd(u8, doc.source[start_byte..line_end_byte], "\r\n");
    const decl_only = std.mem.trim(u8, doc.source[decl_start_byte..decl_end_byte], " \t\r\n");

    return .{
        .start_line = start_line,
        .end_line = end_line,
        .specifier = imp.specifier,
        .text = raw,
        .decl_text = decl_only,
        .tier = importSortTier(imp.specifier),
    };
}

fn isNonContainerCommentLine(doc: *const Workspace.Document, line: u32) bool {
    const trimmed = std.mem.trimStart(u8, doc.lineSlice(line), " \t");
    return std.mem.startsWith(u8, trimmed, "//") and !std.mem.startsWith(u8, trimmed, "//!");
}

fn flushImportGroupEdit(
    arena: Allocator,
    doc: *const Workspace.Document,
    group: *std.ArrayList(ImportDeclItem),
    edits: *std.ArrayList(Transport.TextEdit),
) !void {
    defer group.clearRetainingCapacity();
    if (group.items.len < 2) return;

    const sorted = try arena.dupe(ImportDeclItem, group.items);
    std.mem.sort(ImportDeclItem, sorted, {}, ImportDeclItem.lessThan);

    // `#2240`: deduplicate identical import statements ignoring leading comments (preferring the commented copy).
    var deduped: std.ArrayList(ImportDeclItem) = .empty;
    for (sorted) |item| {
        var dup_idx: ?usize = null;
        for (deduped.items, 0..) |prev, pi| {
            if (std.mem.eql(u8, prev.decl_text, item.decl_text)) {
                dup_idx = pi;
                break;
            }
        }
        if (dup_idx) |pi| {
            if (item.text.len > deduped.items[pi].text.len) {
                deduped.items[pi] = item;
            }
        } else {
            try deduped.append(arena, item);
        }
    }

    var changed = deduped.items.len != group.items.len;
    if (!changed) {
        for (group.items, deduped.items) |orig, s| {
            if (!std.mem.eql(u8, orig.text, s.text)) {
                changed = true;
                break;
            }
        }
    }
    if (!changed) return;

    const nl = detectLineEnding(doc.source);
    var buf: std.ArrayList(u8) = .empty;
    for (deduped.items, 0..) |item, i| {
        if (i > 0) try buf.appendSlice(arena, nl);
        try buf.appendSlice(arena, item.text);
    }

    const first_line = group.items[0].start_line;
    const last_line = group.items[group.items.len - 1].end_line;
    const last_line_end_byte: u32 = if (last_line + 1 < doc.line_index.line_starts.len) blk: {
        var e = doc.line_index.line_starts[last_line + 1];
        if (e > 0 and doc.source[e - 1] == '\n') e -= 1;
        if (e > 0 and doc.source[e - 1] == '\r') e -= 1;
        break :blk e;
    } else @intCast(doc.source.len);

    try edits.append(arena, .{
        .range = .{
            .start = .{ .line = first_line, .character = 0 },
            .end = doc.line_index.byteOffsetToPosition(doc.source, last_line_end_byte),
        },
        .newText = buf.items,
    });
}

fn rangesOverlap(a: Transport.Range, b: Transport.Range) bool {
    return posOrder(a.start, b.end) != .gt and posOrder(b.start, a.end) != .gt;
}

fn findIdentTokenNearOffset(tree: *const Ast, byte_offset: u32) ?Ast.TokenIndex {
    const base = Workspace.findTokenAtOffset(tree, byte_offset) orelse return null;
    if (tree.tokenTag(base) == .identifier) return base;
    // ZIR sometimes points at `const`/`var`, `|`, or `*` right before the identifier (including `|*x|`).
    if (base + 1 < tree.tokens.len and tree.tokenTag(base + 1) == .identifier) return base + 1;
    if (base + 2 < tree.tokens.len and tree.tokenTag(base) == .pipe and
        tree.tokenTag(base + 1) == .asterisk and tree.tokenTag(base + 2) == .identifier)
    {
        return base + 2;
    }
    if (base > 0 and tree.tokenTag(base - 1) == .identifier) return base - 1;
    return null;
}

fn detectLineEnding(source: []const u8) []const u8 {
    return if (std.mem.find(u8, source, "\r\n") != null) "\r\n" else "\n";
}

fn needsLeadingNewlineAtPos(doc: *const Workspace.Document, pos: Transport.Position) bool {
    if (doc.source.len == 0) return false;
    const off = doc.line_index.positionToByteOffset(doc.source, pos);
    return off == doc.source.len and doc.source[doc.source.len - 1] != '\n';
}

fn isConstValueReceiver(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    scope: Workspace.ScopeIndex,
    dot_tok: Ast.TokenIndex,
) !bool {
    if (dot_tok == 0) return true;
    const prev = dot_tok - 1;
    if (tree.tokenTag(prev) == .identifier and !(prev > 0 and tree.tokenTag(prev - 1) == .period)) {
        const name = Workspace.stripQuotedIdent(tree.tokenSlice(prev));
        if (Workspace.lookupInScopeChain(index, scope, name)) |didx| {
            const decl = index.decls[@backingInt(didx)];
            const ty = try ws.resolveDeclType(doc_id, didx);
            if (ty.isTopConstPtr()) return true;
            return switch (ty) {
                .modified => |m| if (m.mods_len > 0 and m.top() == .ptr) false else decl.kind != .variable,
                else => decl.kind != .variable,
            };
        }
    }
    return false;
}

fn isBlockNodeTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .block, .block_two, .block_semicolon, .block_two_semicolon => true,
        else => false,
    };
}

fn insertPointAfterBlockLBrace(doc: *const Workspace.Document, tree: *const Ast, lbrace_tok: Ast.TokenIndex) ?InsertPoint {
    if (lbrace_tok >= tree.tokens.len or tree.tokenTag(lbrace_tok) != .l_brace) return null;
    const brace_end_byte = tree.tokenStart(lbrace_tok) + 1;
    if (hasTrailingCodeOnLine(doc.source, brace_end_byte)) {
        return .{
            .pos = doc.tokenRange(lbrace_tok).end,
            .indent = "",
            .inline_insert = true,
        };
    }
    const brace_line = doc.line_index.byteOffsetToPosition(doc.source, tree.tokenStart(lbrace_tok)).line;
    const next_line = brace_line + 1;
    if (next_line < doc.line_index.lineCount()) {
        const body_indent = lineIndent(doc, next_line);
        const indent = if (body_indent.len > 0) body_indent else "    ";
        return .{
            .pos = .{ .line = next_line, .character = 0 },
            .indent = indent,
        };
    }
    return .{
        .pos = doc.tokenRange(lbrace_tok).end,
        .indent = "",
        .inline_insert = true,
    };
}

/// AST-backed body lookup for an unused function parameter: finds the enclosing `.fn_decl`
/// and returns an insert point inside its body block `{`, skipping `error{...}` return types
/// and `struct{...}` parameter types.
fn findFnBodyOpenBraceInsertPoint(
    doc: *const Workspace.Document,
    tree: *const Ast,
    param_tok: Ast.TokenIndex,
) ?InsertPoint {
    for (1..tree.nodes.len) |ni_usize| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni_usize)));
        if (tree.nodeTag(node) != .fn_decl) continue;
        const pair = tree.nodeData(node).node_and_node;
        const proto_first = tree.firstToken(pair[0]);
        const proto_last = tree.lastToken(pair[0]);
        if (param_tok >= proto_first and param_tok <= proto_last) {
            const body_node = pair[1];
            if (!isBlockNodeTag(tree.nodeTag(body_node))) return null;
            return insertPointAfterBlockLBrace(doc, tree, tree.nodeMainToken(body_node));
        }
    }
    return null;
}

/// AST-backed body lookup for an unused capture (`|x|`): returns an insert point inside
/// its `{ ... }` block body, or `null` when the capture body is a single expression (caller replaces `|x|` with `|_|`).
fn findCaptureBodyOpenBraceInsertPoint(
    doc: *const Workspace.Document,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    cap_tok: Ast.TokenIndex,
) ?InsertPoint {
    for (index.decls) |d| {
        if (d.kind == .capture and d.name_token == cap_tok) {
            if (!isBlockNodeTag(tree.nodeTag(d.node))) return null;
            return insertPointAfterBlockLBrace(doc, tree, tree.nodeMainToken(d.node));
        }
    }
    return null;
}

const InsertPoint = struct {
    pos: Transport.Position,
    indent: []const u8,
    inline_insert: bool = false,
};

fn hasTrailingCodeOnLine(source: []const u8, byte_offset: usize) bool {
    var i = byte_offset;
    while (i < source.len and source[i] != '\n') : (i += 1) {
        if (source[i] != ' ' and source[i] != '\t' and source[i] != '\r') return true;
    }
    return false;
}

fn lineIndent(doc: *const Workspace.Document, line: u32) []const u8 {
    const slice = doc.lineSlice(line);
    return slice[0 .. slice.len - std.mem.trimStart(u8, slice, " \t").len];
}

fn findBalancedSemicolon(tree: *const Ast, start_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    var depth: i32 = 0;
    var tok = start_tok;
    while (tok < tree.tokens.len) : (tok += 1) {
        switch (tree.tokenTag(tok)) {
            .l_brace, .l_paren, .l_bracket => depth += 1,
            .r_brace, .r_paren, .r_bracket => if (depth > 0) {
                depth -= 1;
            } else break,
            .semicolon => if (depth == 0) return tok,
            .eof => break,
            else => {},
        }
    }
    return null;
}

fn findAfterSemicolonInsertPoint(doc: *const Workspace.Document, tree: *const Ast, start_tok: Ast.TokenIndex) ?InsertPoint {
    const decl_line = doc.line_index.byteOffsetToPosition(doc.source, tree.tokenStart(start_tok)).line;
    const indent = lineIndent(doc, decl_line);
    const tok = findBalancedSemicolon(tree, start_tok) orelse return null;
    const semi_end_byte = tree.tokenStart(tok) + 1;
    if (hasTrailingCodeOnLine(doc.source, semi_end_byte)) {
        return .{
            .pos = doc.tokenRange(tok).end,
            .indent = "",
            .inline_insert = true,
        };
    }
    const semi_line = doc.line_index.byteOffsetToPosition(doc.source, tree.tokenStart(tok)).line;
    if (semi_line + 1 < doc.line_index.lineCount()) {
        return .{
            .pos = .{ .line = semi_line + 1, .character = 0 },
            .indent = indent,
        };
    }
    const end_pos = doc.line_index.byteOffsetToPosition(doc.source, @intCast(doc.source.len));
    return .{ .pos = end_pos, .indent = indent };
}

// -----------------------------------------------------------------------------
// In-Process Formatting (`zig fmt` via `std.zig.Ast.renderAlloc`)
// -----------------------------------------------------------------------------

pub fn formatting(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
) !?[]Transport.TextEdit {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    if (tree.errors.len != 0) return null;

    const rendered = try tree.renderAlloc(arena);
    if (std.mem.eql(u8, rendered, doc.source)) {
        return &.{};
    }

    const edits = try arena.alloc(Transport.TextEdit, 1);
    edits[0] = .{
        .range = .{
            .start = .{ .line = 0, .character = 0 },
            .end = doc.line_index.byteOffsetToPosition(doc.source, @intCast(doc.source.len)),
        },
        .newText = rendered,
    };
    return edits;
}

fn applyEditsAndCheckParses(
    gpa: Allocator,
    ws: *Workspace,
    uri: []const u8,
    edits: []const Transport.TextEdit,
) ![]u8 {
    // Apply edits via Workspace.applyChanges in reverse document order so earlier offsets stay valid.
    const sorted = try gpa.dupe(Transport.TextEdit, edits);
    defer gpa.free(sorted);
    std.mem.sort(Transport.TextEdit, sorted, {}, struct {
        fn gt(_: void, a: Transport.TextEdit, b: Transport.TextEdit) bool {
            if (a.range.start.line != b.range.start.line) return a.range.start.line > b.range.start.line;
            return a.range.start.character > b.range.start.character;
        }
    }.gt);

    var changes: std.ArrayList(Workspace.TextChange) = .empty;
    defer changes.deinit(gpa);
    for (sorted) |e| {
        try changes.append(gpa, .{ .range = e.range, .text = e.newText });
    }
    const id = (try ws.applyChanges(uri, null, changes.items)).?;
    const doc = ws.getDoc(id);
    const out = try gpa.dupe(u8, doc.source);
    errdefer gpa.free(out);
    const tree = try ws.ensureAst(id);
    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
    return out;
}

test "features.code_action: AST-verified quickfixes, switch/struct fills, CRLF organizeImports, and const create-method" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    // 1. Unused param with `error{ Foo }!void` return type inserts inside fn body, NEVER inside `error{...}`!
    {
        const uri = "file:///tmp/r5_err_ret.zig";
        const src =
            \\pub fn work(a: i32, b: i32) error{Boom}!void {
            \\    return;
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 2, .character = 1 },
        }, .{ .only_kinds = &.{"source.fixAll"} });
        var fix_all_edits: ?[]const Transport.TextEdit = null;
        for (acts) |a| {
            if (a.kind != null and std.mem.eql(u8, a.kind.?, "source.fixAll")) {
                fix_all_edits = a.edit.?.files[0].edits;
            }
        }
        try std.testing.expect(fix_all_edits != null);
        const patched = try applyEditsAndCheckParses(gpa, &ws, uri, fix_all_edits.?);
        defer gpa.free(patched);
        try std.testing.expect(std.mem.find(u8, patched, "error{Boom}!void") != null);
        try std.testing.expect(std.mem.find(u8, patched, "_ = a;") != null);
        try std.testing.expect(std.mem.find(u8, patched, "_ = b;") != null);
    }

    // 2. Unused single-expression capture replaces `|x|` with `|_|` instead of corrupting a later `{`!
    {
        const uri = "file:///tmp/r5_cap.zig";
        const src =
            \\pub fn pick(opt: ?i32) i32 {
            \\    if (opt) |x| return 1;
            \\    return 0;
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 1, .character = 0 },
            .end = .{ .line = 1, .character = 25 },
        }, .{ .only_kinds = &.{"quickfix"} });
        try std.testing.expect(acts.len >= 1);
        const patched = try applyEditsAndCheckParses(gpa, &ws, uri, acts[0].edit.?.files[0].edits);
        defer gpa.free(patched);
        try std.testing.expect(std.mem.find(u8, patched, "if (opt) |_| return 1;") != null);

        const sl_id = try ws.openDocument("file:///tmp/ca_sl.zig", 1, "pub fn f() void { const x = 1; }\n");
        const sl_actions = try codeAction(arena, &ws, sl_id, .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 0, .character = 32 },
        }, .{});
        try std.testing.expect(sl_actions.len >= 1);
        try std.testing.expectEqualStrings(" _ = x;", sl_actions[0].edit.?.files[0].edits[0].newText);
    }

    // 3. Pointless discard on multiline `_\n= x;` and shared line `foo(); _ = x;` never panics or deletes sibling!
    {
        const uri = "file:///tmp/r5_discard.zig";
        const src =
            \\fn foo() void {}
            \\pub fn bar(x: i32) void {
            \\    foo(); _ = x;
            \\    _
            \\    = x;
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 2, .character = 11 },
            .end = .{ .line = 4, .character = 10 },
        }, .{
            .diagnostics = &.{
                .{
                    .range = .{ .start = .{ .line = 2, .character = 11 }, .end = .{ .line = 2, .character = 16 } },
                    .message = "pointless discard of local variable",
                },
                .{
                    .range = .{ .start = .{ .line = 4, .character = 6 }, .end = .{ .line = 4, .character = 7 } },
                    .message = "pointless discard of local variable",
                },
            },
            .only_kinds = &.{"source.fixAll"},
        });
        var edits: ?[]const Transport.TextEdit = null;
        for (acts) |a| {
            if (a.kind != null and std.mem.eql(u8, a.kind.?, "source.fixAll")) edits = a.edit.?.files[0].edits;
        }
        try std.testing.expect(edits != null);
        const patched = try applyEditsAndCheckParses(gpa, &ws, uri, edits.?);
        defer gpa.free(patched);
        try std.testing.expect(std.mem.find(u8, patched, "foo();") != null);
        try std.testing.expect(std.mem.find(u8, patched, "_ = x;") == null);
    }

    // 4. Fill switch cases with `if/else` inside an arm + trailing comment before `}` + `@"error"` keyword tag!
    {
        const uri = "file:///tmp/r5_sw.zig";
        const src =
            \\pub const Kind = enum { a, @"error", b };
            \\pub fn handle(k: Kind, cond: bool) void {
            \\    switch (k) {
            \\        .a => if (cond) {} else {}
            \\        // keep this comment
            \\    }
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 3, .character = 8 },
            .end = .{ .line = 3, .character = 8 },
        }, .{ .only_kinds = &.{"quickfix"} });
        var sw_edits: ?[]const Transport.TextEdit = null;
        for (acts) |a| {
            if (std.mem.startsWith(u8, a.title, "Fill missing switch cases")) {
                sw_edits = a.edit.?.files[0].edits;
            }
        }
        try std.testing.expect(sw_edits != null);
        const patched = try applyEditsAndCheckParses(gpa, &ws, uri, sw_edits.?);
        defer gpa.free(patched);
        try std.testing.expect(std.mem.find(u8, patched, ".@\"error\" => {},") != null);
        try std.testing.expect(std.mem.find(u8, patched, "// keep this comment") != null);
    }

    // 5. Fill struct fields after nested `.inner = .{ .x = 1 }` adds comma after `}` and quotes `@"error"`!
    {
        const uri = "file:///tmp/r5_st.zig";
        const src =
            \\const Inner = struct { x: u32 };
            \\const Outer = struct { inner: Inner, @"error": u8 };
            \\pub fn mk() Outer {
            \\    return .{
            \\        .inner = .{ .x = 1 }
            \\    };
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 4, .character = 8 },
            .end = .{ .line = 4, .character = 8 },
        }, .{ .only_kinds = &.{"refactor.rewrite"} });
        var st_edits: ?[]const Transport.TextEdit = null;
        for (acts) |a| {
            if (std.mem.startsWith(u8, a.title, "Fill missing struct fields")) {
                st_edits = a.edit.?.files[0].edits;
            }
        }
        try std.testing.expect(st_edits != null);
        const patched = try applyEditsAndCheckParses(gpa, &ws, uri, st_edits.?);
        defer gpa.free(patched);
        try std.testing.expect(std.mem.find(u8, patched, ".@\"error\" = undefined") != null);
    }

    // 6. Organize imports preserves CRLF and does not relocate top-of-file `// Copyright` banner.
    {
        const uri = "file:///tmp/r5_org_crlf.zig";
        const src = "// Copyright 2026 Acme\r\nconst b = @import(\"b.zig\");\r\nconst std = @import(\"std\");\r\n";
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 1, .character = 0 },
            .end = .{ .line = 1, .character = 0 },
        }, .{ .only_kinds = &.{"source.organizeImports"} });
        try std.testing.expectEqual(@as(usize, 1), acts.len);
        const patched = try applyEditsAndCheckParses(gpa, &ws, uri, acts[0].edit.?.files[0].edits);
        defer gpa.free(patched);
        try std.testing.expect(std.mem.startsWith(u8, patched, "// Copyright 2026 Acme\r\nconst std = @import(\"std\");\r\nconst b = @import(\"b.zig\");"));
    }

    // 7. Create missing method on `const` receiver emits `self: *const Counter`.
    {
        const uri = "file:///tmp/r5_const_method.zig";
        const src =
            \\pub const Counter = struct { n: u32 };
            \\pub fn read(c: *const Counter) void {
            \\    c.peek();
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 2, .character = 6 },
            .end = .{ .line = 2, .character = 6 },
        }, .{ .only_kinds = &.{"quickfix"} });
        var saw = false;
        for (acts) |a| {
            if (std.mem.eql(u8, a.title, "Create method 'peek' on Counter")) {
                saw = true;
                try std.testing.expect(std.mem.find(u8, a.edit.?.files[0].edits[0].newText, "self: *const Counter") != null);
            }
        }
        try std.testing.expect(saw);
    }
}

test "features.code_action: organizeImports preserves //! doc comments, strict only_kinds boundary, and formatting" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    // 2. organizeImports preserves `//!` container docs & strict `only_kinds` filtering.
    const org_src =
        \\//! Module header doc
        \\const b = @import("b.zig");
        \\const std = @import("std");
        \\pub fn f() void { const dead = 1; }
    ;
    const org_id = try ws.openDocument("file:///tmp/r5_org.zig", 1, org_src);
    const org_only = try codeAction(arena, &ws, org_id, .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 3, .character = 30 },
    }, .{ .only_kinds = &.{"source.organizeImports"} });
    try std.testing.expectEqual(@as(usize, 1), org_only.len);
    try std.testing.expectEqualStrings("source.organizeImports", org_only[0].kind.?);
    // Range must start on line 1 (after `//!`), NOT line 0!
    const org_edit = org_only[0].edit.?.files[0].edits[0];
    try std.testing.expectEqual(@as(u32, 1), org_edit.range.start.line);
    try std.testing.expect(std.mem.find(u8, org_edit.newText, "//!") == null);

    // Non-`.` boundary prefix `"source.fix"` must NOT match `"source.fixAll"`.
    const bad_prefix_acts = try codeAction(arena, &ws, org_id, .{
        .start = .{ .line = 3, .character = 0 },
        .end = .{ .line = 3, .character = 30 },
    }, .{ .only_kinds = &.{"source.fix"} });
    try std.testing.expectEqual(@as(usize, 0), bad_prefix_acts.len);

    // 2. `formatting` returns empty edits on clean code, full replacement on unformatted code, and null on syntax errors.
    {
        var fmt_ws = Workspace.init(gpa, null);
        defer fmt_ws.deinit();
        const clean_id = try fmt_ws.openDocument("file:///tmp/r7_clean.zig", 1, "pub const x = 1;\n");
        try std.testing.expectEqual(@as(usize, 0), (try formatting(arena, &fmt_ws, clean_id)).?.len);

        const messy_id = try fmt_ws.openDocument("file:///tmp/r7_messy.zig", 1, "pub   const  x=1;\n");
        const fmt_edits = (try formatting(arena, &fmt_ws, messy_id)).?;
        try std.testing.expectEqual(@as(usize, 1), fmt_edits.len);
        try std.testing.expectEqualStrings("pub const x = 1;\n", fmt_edits[0].newText);

        const broken_id = try fmt_ws.openDocument("file:///tmp/r7_broken.zig", 1, "pub const x = ;\n");
        try std.testing.expectEqual(@as(?[]Transport.TextEdit, null), try formatting(arena, &fmt_ws, broken_id));
    }
}

test "features.code_action: organizeImports ordering/scoping/dedup and fixAll" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. `source.organizeImports` group order (`std < builtin < pkg < local.zig`) + comment retention + `source.fixAll`.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const org_src =
            \\// local import comment
            \\const local = @import("local.zig");
            \\const pkg = @import("pkg");
            \\const builtin = @import("builtin");
            \\const std = @import("std");
            \\
            \\pub fn f() i32 {
            \\    const unused_a = 1;
            \\    var never_mut = 2;
            \\    return never_mut;
            \\}
        ;
        const org_id = try ws.openDocument("file:///tmp/ca_org.zig", 1, org_src);
        const org_acts = try codeAction(arena, &ws, org_id, .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 10, .character = 1 },
        }, .{});
        var saw_organize = false;
        var saw_fix_all = false;
        for (org_acts) |act| {
            if (act.kind != null and std.mem.eql(u8, act.kind.?, "source.organizeImports")) {
                saw_organize = true;
                const txt = act.edit.?.files[0].edits[0].newText;
                const idx_std = std.mem.find(u8, txt, "\"std\"").?;
                const idx_builtin = std.mem.find(u8, txt, "\"builtin\"").?;
                const idx_pkg = std.mem.find(u8, txt, "\"pkg\"").?;
                const idx_local = std.mem.find(u8, txt, "\"local.zig\"").?;
                try std.testing.expect(idx_std < idx_builtin and idx_builtin < idx_pkg and idx_pkg < idx_local);
                try std.testing.expect(std.mem.find(u8, txt, "// local import comment") != null);
            }
            if (act.kind != null and std.mem.eql(u8, act.kind.?, "source.fixAll")) {
                saw_fix_all = true;
                try std.testing.expect(act.edit.?.files[0].edits.len >= 2);
            }
        }
        try std.testing.expect(saw_organize and saw_fix_all);
    }

    // 3. Scoped far-line suppression + duplicate import removal on explicit `only_kinds`.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const dup_imp_src =
            \\const b = @import("b.zig");
            \\const std = @import("std");
            \\const std = @import("std");
            \\
            \\pub fn work() void {}
            \\pub fn farAway() void {}
            \\pub fn veryFarAway() void {}
        ;
        const dup_id = try ws.openDocument("file:///tmp/ca_dup_imp.zig", 1, dup_imp_src);
        const far_acts = try codeAction(arena, &ws, dup_id, .{
            .start = .{ .line = 6, .character = 0 },
            .end = .{ .line = 6, .character = 1 },
        }, .{});
        for (far_acts) |a| {
            try std.testing.expect(!(a.kind != null and std.mem.eql(u8, a.kind.?, "source.organizeImports")));
        }
        const exp_acts = try codeAction(arena, &ws, dup_id, .{
            .start = .{ .line = 6, .character = 0 },
            .end = .{ .line = 6, .character = 1 },
        }, .{ .only_kinds = &.{"source.organizeImports"} });
        var saw_dedup_org = false;
        for (exp_acts) |a| {
            if (a.kind != null and std.mem.eql(u8, a.kind.?, "source.organizeImports")) {
                saw_dedup_org = true;
                try std.testing.expectEqualStrings("const std = @import(\"std\");\nconst b = @import(\"b.zig\");", a.edit.?.files[0].edits[0].newText);
            }
        }
        try std.testing.expect(saw_dedup_org);
    }
}

test "features.code_action: fill switch cases (union + error set), token-safe unnest, create method/static fn, auto-import" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Fill missing switch cases for tagged union (with payloads) and error set.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const sw_src =
            \\pub const Msg = union(enum) {
            \\    ping: void,
            \\    data: []const u8,
            \\    close: u16,
            \\};
            \\pub fn handle(m: Msg) void {
            \\    switch (m) {
            \\        .ping => {},
            \\    }
            \\}
        ;
        const id = try ws.openDocument("file:///tmp/ca_fill_sw.zig", 1, sw_src);
        const doc = ws.getDoc(id);
        const pos = doc.line_index.byteOffsetToPosition(sw_src, @intCast(std.mem.find(u8, sw_src, ".ping").?));
        const acts = try codeAction(arena, &ws, id, .{ .start = pos, .end = pos }, .{});
        var saw = false;
        for (acts) |act| {
            if (std.mem.find(u8, act.title, "Fill missing switch cases (2)") != null) {
                saw = true;
                const txt = act.edit.?.files[0].edits[0].newText;
                try std.testing.expect(std.mem.find(u8, txt, ".data => |payload|") != null);
                try std.testing.expect(std.mem.find(u8, txt, ".close => |payload|") != null);
            }
        }
        try std.testing.expect(saw);

        const err_src =
            \\pub const NetErr = error{ Timeout, Refused, Reset };
            \\pub fn dial() NetErr!void { return error.Timeout; }
            \\pub fn handle() void {
            \\    dial() catch |err| switch (err) {
            \\        error.Timeout => {},
            \\    };
            \\}
        ;
        const err_id = try ws.openDocument("file:///tmp/ca_fill_err.zig", 1, err_src);
        const err_doc = ws.getDoc(err_id);
        const err_pos = err_doc.line_index.byteOffsetToPosition(err_src, @intCast(std.mem.find(u8, err_src, "error.Timeout =>").?));
        const err_acts = try codeAction(arena, &ws, err_id, .{ .start = err_pos, .end = err_pos }, .{});
        var saw_err = false;
        for (err_acts) |a| {
            if (std.mem.eql(u8, a.title, "Fill missing switch cases (2)")) {
                saw_err = true;
                const txt = a.edit.?.files[0].edits[0].newText;
                try std.testing.expect(std.mem.find(u8, txt, "error.Refused => {},") != null);
                try std.testing.expect(std.mem.find(u8, txt, "error.Reset => {},") != null);
            }
        }
        try std.testing.expect(saw_err);
    }

    // 3. Token-safe Unnest (never touches comments or string literals).
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const src =
            \\const std = @import("std");
            \\// Comment mentioning std.mem.Allocator must stay intact
            \\pub const label = "std.mem.Allocator";
            \\pub fn allocBuf(a: std.mem.Allocator) std.mem.Allocator {
            \\    return a;
            \\}
        ;
        const id = try ws.openDocument("file:///tmp/ca_unnest_safe.zig", 1, src);
        const doc = ws.getDoc(id);
        const pos = doc.line_index.byteOffsetToPosition(src, @intCast(std.mem.find(u8, src, "a: std.mem.Allocator").? + "a: std.mem.".len));
        const acts = try codeAction(arena, &ws, id, .{ .start = pos, .end = pos }, .{});
        var saw = false;
        for (acts) |a| {
            if (std.mem.eql(u8, a.title, "Unnest 'Allocator' to const Allocator = std.mem.Allocator")) {
                saw = true;
                const edits = a.edit.?.files[0].edits;
                try std.testing.expectEqual(@as(usize, 3), edits.len);
                try std.testing.expectEqualStrings("const Allocator = std.mem.Allocator;\n", edits[0].newText);
                try std.testing.expectEqual(@as(u32, 3), edits[1].range.start.line);
                try std.testing.expectEqual(@as(u32, 3), edits[2].range.start.line);
            }
        }
        try std.testing.expect(saw);
    }

    // 4. Create missing method stub & Auto-import missing workspace symbol.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const stub_src =
            \\pub const Counter = struct { n: u32 };
            \\pub fn use(c: *Counter, delta: u32) void {
            \\    c.increment(delta, 10);
            \\    _ = Counter.fromRaw(1);
            \\}
        ;
        const stub_id = try ws.openDocument("file:///tmp/ca_stub.zig", 1, stub_src);
        const stub_doc = ws.getDoc(stub_id);
        const inc_pos = stub_doc.line_index.byteOffsetToPosition(stub_src, @intCast(std.mem.find(u8, stub_src, "c.increment").? + 2));
        const stub_acts = try codeAction(arena, &ws, stub_id, .{ .start = inc_pos, .end = inc_pos }, .{});
        var saw_stub = false;
        for (stub_acts) |a| {
            if (std.mem.eql(u8, a.title, "Create method 'increment' on Counter")) {
                saw_stub = true;
                try std.testing.expect(std.mem.find(u8, a.edit.?.files[0].edits[0].newText, "pub fn increment(self: *Counter, delta: u32, arg1: usize) void") != null);
            }
        }
        try std.testing.expect(saw_stub);

        const raw_pos = stub_doc.line_index.byteOffsetToPosition(stub_src, @intCast(std.mem.find(u8, stub_src, "Counter.fromRaw").? + "Counter.".len));
        const raw_acts = try codeAction(arena, &ws, stub_id, .{ .start = raw_pos, .end = raw_pos }, .{});
        var saw_static = false;
        for (raw_acts) |a| {
            if (std.mem.eql(u8, a.title, "Create function 'fromRaw' on Counter")) {
                try std.testing.expect(std.mem.find(u8, a.edit.?.files[0].edits[0].newText, "self:") == null);
                saw_static = true;
            }
        }
        try std.testing.expect(saw_static);

        _ = try ws.openDocument("file:///tmp/geom.zig", 1, "pub const Vec2 = struct { x: f32, y: f32 };\n");
        const auto_src = "pub fn make(v: Vec2) void { _ = v; _ = std; }\n";
        const auto_id = try ws.openDocument("file:///tmp/ca_auto_imp.zig", 1, auto_src);
        const auto_doc = ws.getDoc(auto_id);
        const vec2_pos = auto_doc.line_index.byteOffsetToPosition(auto_src, @intCast(std.mem.find(u8, auto_src, "Vec2").?));
        const auto_acts = try codeAction(arena, &ws, auto_id, .{ .start = vec2_pos, .end = vec2_pos }, .{});
        var saw_auto = false;
        for (auto_acts) |a| {
            if (std.mem.eql(u8, a.title, "Import 'Vec2' from 'geom.zig'")) {
                saw_auto = true;
                try std.testing.expectEqualStrings("const Vec2 = @import(\"geom.zig\").Vec2;\n", a.edit.?.files[0].edits[0].newText);
            }
        }
        try std.testing.expect(saw_auto);

        const std_pos = auto_doc.line_index.byteOffsetToPosition(auto_src, @intCast(std.mem.find(u8, auto_src, "std;").?));
        const std_acts = try codeAction(arena, &ws, auto_id, .{ .start = std_pos, .end = std_pos }, .{});
        var saw_std = false;
        for (std_acts) |a| {
            if (std.mem.eql(u8, a.title, "Import 'std' from 'std'")) {
                try std.testing.expectEqualStrings("const std = @import(\"std\");\n", a.edit.?.files[0].edits[0].newText);
                saw_std = true;
            }
        }
        try std.testing.expect(saw_std);
    }
}
