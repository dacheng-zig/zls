//! LSP navigation, symbols, references, rename, folding, selection, links, codeLens, and callHierarchy.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const Transport = @import("../Transport.zig");
const Workspace = @import("../Workspace.zig");
const common = @import("common.zig");

// -----------------------------------------------------------------------------
// Go to Definition & Type Definition
// -----------------------------------------------------------------------------

pub fn definition(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) !?Transport.Location {
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return null;
    return try common.cursorTargetToLocation(ws, target);
}

pub fn typeDefinition(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) !?Transport.Location {
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    const target = (try ws.resolveTypeDefinitionAt(doc_id, offset)) orelse return null;
    return try common.cursorTargetToLocation(ws, target);
}

// -----------------------------------------------------------------------------
// Document Symbols & Workspace Symbols
// -----------------------------------------------------------------------------

pub fn documentSymbols(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
) ![]Transport.DocumentSymbol {
    const doc = ws.getDoc(doc_id);
    _ = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    return try collectScopeSymbols(arena, doc, index, .root);
}

fn declKindToSymbolKind(kind: Workspace.DeclKind) Transport.SymbolKind {
    return switch (kind) {
        .function => .function,
        .constant => .constant,
        .variable, .parameter, .capture => .variable,
        .container_field => .field,
        .enum_field => .enum_member,
        .type_struct => .@"struct",
        .type_enum => .@"enum",
        .type_union => .interface,
        .type_opaque => .class,
        .import_alias => .namespace,
        .test_block => .event,
    };
}

fn collectScopeSymbols(
    arena: Allocator,
    doc: *const Workspace.Document,
    index: *const Workspace.DocumentIndex,
    scope_idx: Workspace.ScopeIndex,
) Allocator.Error![]Transport.DocumentSymbol {
    var out: std.ArrayList(Transport.DocumentSymbol) = .empty;
    for (index.scopeDecls(scope_idx)) |decl| {
        const children: ?[]const Transport.DocumentSymbol = switch (decl.kind) {
            .type_struct, .type_enum, .type_union, .type_opaque, .container_field => if (decl.body_scope.unwrap()) |bs|
                try collectScopeSymbols(arena, doc, index, bs)
            else
                null,
            else => null,
        };
        const sel_range = doc.tokenRange(decl.name_token);
        const raw_range = doc.nodeRange(decl.node);
        // Ensure `range` always encloses `selectionRange` (required by LSP, especially for `.zon` fields).
        const range: Transport.Range = .{
            .start = minPos(raw_range.start, sel_range.start),
            .end = maxPos(raw_range.end, sel_range.end),
        };
        try out.append(arena, .{
            .name = decl.name,
            .kind = declKindToSymbolKind(decl.kind),
            .range = range,
            .selectionRange = sel_range,
            .children = if (children) |ch| (if (ch.len > 0) ch else null) else null,
        });
    }
    return out.items;
}

fn minPos(a: Transport.Position, b: Transport.Position) Transport.Position {
    if (a.line < b.line or (a.line == b.line and a.character <= b.character)) return a;
    return b;
}

fn maxPos(a: Transport.Position, b: Transport.Position) Transport.Position {
    if (a.line > b.line or (a.line == b.line and a.character >= b.character)) return a;
    return b;
}

/// Case- and underscore-insensitive workspace symbol search across loaded documents.
/// Ranks matches (Exact > Prefix > Subsequence), skips function-local variables, and caps cold AST parsing.
pub fn workspaceSymbols(
    arena: Allocator,
    ws: *Workspace,
    query: []const u8,
) ![]Transport.SymbolInformation {
    const RankedSym = struct {
        rank: u8,
        info: Transport.SymbolInformation,
        fn lessThan(_: void, a: @This(), b: @This()) bool {
            if (a.rank != b.rank) return a.rank < b.rank;
            return a.info.name.len < b.info.name.len;
        }
    };
    var ranked: std.ArrayList(RankedSym) = .empty;
    var cold_budget: usize = 8;

    // Pass 1: user workspace documents first; Pass 2: stdlib documents only if under cap.
    const doc_count = ws.docCount();
    for (0..2) |pass| {
        const want_std = (pass == 1);
        for (0..doc_count) |di| {
            const id = ws.docIdAt(di);
            if (ws.isStdLibDoc(id) != want_std) continue;
            const doc = ws.getDoc(id);
            if (doc.is_deleted) continue;
            if (doc.index == null) {
                if (want_std or cold_budget == 0) continue;
                cold_budget -= 1;
            }
            const index = try ws.ensureIndex(doc.id);
            for (index.decls) |decl| {
                if (decl.kind == .parameter or decl.kind == .capture) continue;
                const sc_kind = index.scopes[@backingInt(decl.scope)].kind;
                // Exclude function/block/test-local declarations from global workspace symbols.
                if (sc_kind == .function or sc_kind == .block or sc_kind == .test_decl) continue;
                const match_rank = fuzzyMatchRankIgnoreUnderscore(decl.name, query) orelse continue;
                const rank: u8 = match_rank + (if (want_std) @as(u8, 4) else 0);
                try ranked.append(arena, .{
                    .rank = rank,
                    .info = .{
                        .name = decl.name,
                        .kind = declKindToSymbolKind(decl.kind),
                        .location = .{
                            .uri = doc.uri,
                            .range = doc.tokenRange(decl.name_token),
                        },
                    },
                });
                if (ranked.items.len >= 1000) break;
            }
            if (ranked.items.len >= 1000) break;
        }
        if (ranked.items.len >= 200 and pass == 0) break;
    }

    std.mem.sort(RankedSym, ranked.items, {}, RankedSym.lessThan);
    const keep = @min(ranked.items.len, 200);
    const out = try arena.alloc(Transport.SymbolInformation, keep);
    for (0..keep) |i| out[i] = ranked.items[i].info;
    return out;
}

fn fuzzyMatchRankIgnoreUnderscore(haystack: []const u8, needle: []const u8) ?u8 {
    if (needle.len == 0) return 2;
    if (std.ascii.eqlIgnoreCase(haystack, needle)) return 0;
    if (haystack.len >= needle.len and std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle)) return 1;
    var ni: usize = 0;
    for (haystack) |hc| {
        if (hc == '_') continue;
        while (ni < needle.len and needle[ni] == '_') ni += 1;
        if (ni >= needle.len) return 2;
        if (std.ascii.toLower(hc) == std.ascii.toLower(needle[ni])) {
            ni += 1;
        }
    }
    while (ni < needle.len and needle[ni] == '_') ni += 1;
    return if (ni == needle.len) 2 else null;
}

/// Word-boundary substring pre-filter: avoids parsing unrelated files when searching for short names (`id`, `in`).
fn containsIdentifierWord(source: []const u8, name: []const u8) bool {
    if (name.len == 0 or name.len > source.len) return false;
    var start: usize = 0;
    while (std.mem.findPos(u8, source, start, name)) |pos| {
        const left_ok = pos == 0 or !common.isIdentChar(source[pos - 1]);
        const end = pos + name.len;
        const right_ok = end == source.len or !common.isIdentChar(source[end]);
        if (left_ok and right_ok) return true;
        start = pos + 1;
    }
    return false;
}

fn canDocReferenceDecl(
    ws: *const Workspace,
    scan_doc: *const Workspace.Document,
    sym: Workspace.SymbolRef,
    target_decl: Workspace.Decl,
    target_in_std: bool,
) bool {
    if (scan_doc.is_deleted) return false;
    if (!target_decl.is_pub and scan_doc.id != sym.doc_id) return false;
    if (!target_in_std and ws.isStdLibDoc(scan_doc.id)) return false;
    return containsIdentifierWord(scan_doc.source, target_decl.name);
}

fn tokenResolvesToDecl(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    ti: Ast.TokenIndex,
    target_name: []const u8,
    sym: Workspace.SymbolRef,
) !bool {
    if (tree.tokenTag(ti) != .identifier) return false;
    if (!std.mem.eql(u8, Workspace.stripQuotedIdent(tree.tokenSlice(ti)), target_name)) return false;
    const resolved = (try ws.resolveSymbolAtToken(doc_id, ti)) orelse return false;
    return switch (resolved) {
        .decl => |rsym| rsym.doc_id == sym.doc_id and rsym.decl_index == sym.decl_index,
        .file_root => false,
    };
}

// -----------------------------------------------------------------------------
// References & Safe Rename
// -----------------------------------------------------------------------------

pub fn references(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
    include_declaration: bool,
) ![]Transport.Location {
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);
    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return &.{};
    const sym = switch (target) {
        .decl => |s| s,
        .file_root => return &.{},
    };

    const tidx = try ws.ensureIndex(sym.doc_id);
    const target_decl = tidx.decls[@backingInt(sym.decl_index)];
    var out: std.ArrayList(Transport.Location) = .empty;

    const target_in_std = ws.isStdLibDoc(sym.doc_id);
    const initial_doc_count = ws.docCount();
    for (0..initial_doc_count) |doc_idx| {
        const scan_doc = ws.getDoc(ws.docIdAt(doc_idx));
        if (!canDocReferenceDecl(ws, scan_doc, sym, target_decl, target_in_std)) continue;

        const tree = try ws.ensureAst(scan_doc.id);
        for (0..tree.tokens.len) |ti_usize| {
            const ti: Ast.TokenIndex = @intCast(ti_usize);
            if (!include_declaration and scan_doc.id == sym.doc_id and ti == target_decl.name_token) continue;
            if (try tokenResolvesToDecl(ws, scan_doc.id, tree, ti, target_decl.name, sym)) {
                try out.append(arena, .{
                    .uri = scan_doc.uri,
                    .range = scan_doc.tokenRange(ti),
                });
            }
        }
    }

    return out.items;
}

pub fn prepareRename(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) !?Transport.PrepareRenameResult {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    const tok = Workspace.findTokenAtOffset(tree, offset) orelse return null;
    if (tree.tokenTag(tok) != .identifier) return null;

    const raw_name = tree.tokenSlice(tok);
    const norm_name = Workspace.stripQuotedIdent(raw_name);
    if (std.mem.eql(u8, norm_name, "_") or (raw_name.len == norm_name.len and std.zig.primitives.isPrimitive(norm_name))) return null;

    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return null;
    switch (target) {
        .decl => |sym| {
            if (ws.isStdLibDoc(sym.doc_id)) return null;
        },
        .file_root => return null,
    }

    return .{
        .range = doc.tokenRange(tok),
        .placeholder = try arena.dupe(u8, raw_name),
    };
}

pub fn rename(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
    new_name: []const u8,
) !?[]Transport.FileEdits {
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);
    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return null;
    const sym = switch (target) {
        .decl => |s| blk: {
            if (ws.isStdLibDoc(s.doc_id)) return null;
            break :blk s;
        },
        .file_root => return null,
    };

    const tidx = try ws.ensureIndex(sym.doc_id);
    const target_decl = tidx.decls[@backingInt(sym.decl_index)];
    const is_field_or_variant = target_decl.kind == .container_field or target_decl.kind == .enum_field;

    const formatted_new: []const u8 = if (common.isValidZigIdent(new_name))
        new_name
    else if (is_field_or_variant and common.isAutoQuotableKeywordIdent(new_name))
        try common.formatZigIdent(arena, new_name)
    else
        return null;

    const clean_new = Workspace.stripQuotedIdent(formatted_new);
    if (clean_new.len == 0 or std.mem.eql(u8, clean_new, "_")) return null;
    if (std.mem.eql(u8, formatted_new, clean_new) and std.zig.primitives.isPrimitive(clean_new)) return null;

    // Collision check 1: reject duplicate declaration in the owning scope.
    if (!std.mem.eql(u8, clean_new, target_decl.name)) {
        if (Workspace.lookupMember(tidx, target_decl.scope, clean_new)) |existing_idx| {
            if (existing_idx != sym.decl_index) return null;
        }
    }

    const locs = try references(arena, ws, doc_id, pos, true);
    if (locs.len == 0) return null;

    // Collision check 2: for lexical symbols, reject if `clean_new` is shadowed at any unqualified reference site.
    if (!is_field_or_variant and !std.mem.eql(u8, clean_new, target_decl.name)) {
        for (locs) |loc| {
            const rdoc_id = ws.findByUri(loc.uri) orelse continue;
            const rdoc = ws.getDoc(rdoc_id);
            const rtree = try ws.ensureAst(rdoc_id);
            const ridx = try ws.ensureIndex(rdoc_id);
            const roff = rdoc.line_index.positionToByteOffset(rdoc.source, loc.range.start);
            const rtok = Workspace.findTokenAtOffset(rtree, roff) orelse continue;
            if (rtok > 0 and rtree.tokenTag(rtok - 1) == .period) continue;
            const rscope = Workspace.findScopeAt(ridx, roff);
            if (Workspace.lookupInScopeChain(ridx, rscope, clean_new)) |shadow_idx| {
                if (!(rdoc_id == sym.doc_id and shadow_idx == sym.decl_index)) {
                    return null;
                }
            }
        }
    }

    var by_uri: std.StringArrayHashMapUnmanaged(std.ArrayList(Transport.TextEdit)) = .empty;
    for (locs) |loc| {
        const gop = try by_uri.getOrPut(arena, loc.uri);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(arena, .{
            .range = loc.range,
            .newText = formatted_new,
        });
    }

    var files: std.ArrayList(Transport.FileEdits) = .empty;
    var it = by_uri.iterator();
    while (it.next()) |entry| {
        try files.append(arena, .{
            .uri = entry.key_ptr.*,
            .edits = entry.value_ptr.items,
        });
    }
    return files.items;
}

// -----------------------------------------------------------------------------
// Document Highlights, Folding Ranges, and ZIR-Powered Code Actions
// -----------------------------------------------------------------------------

pub fn documentHighlight(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) ![]Transport.DocumentHighlight {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return &.{};
    const sym = switch (target) {
        .decl => |s| s,
        .file_root => return &.{},
    };

    const tidx = try ws.ensureIndex(sym.doc_id);
    const target_decl = tidx.decls[@backingInt(sym.decl_index)];
    const target_name = target_decl.name;

    var out: std.ArrayList(Transport.DocumentHighlight) = .empty;
    for (0..tree.tokens.len) |ti_usize| {
        const ti: Ast.TokenIndex = @intCast(ti_usize);
        if (try tokenResolvesToDecl(ws, doc_id, tree, ti, target_name, sym)) {
            const is_write = (doc_id == sym.doc_id and ti == target_decl.name_token) or
                isFollowedByAssignment(tree, ti);
            try out.append(arena, .{
                .range = doc.tokenRange(ti),
                .kind = if (is_write) .write else .read,
            });
        }
    }
    return out.items;
}

fn isFollowedByAssignment(tree: *const Ast, tok: Ast.TokenIndex) bool {
    const next = tok + 1;
    if (next >= tree.tokens.len) return false;
    return switch (tree.tokenTag(next)) {
        .equal,
        .plus_equal,
        .minus_equal,
        .asterisk_equal,
        .slash_equal,
        .percent_equal,
        .ampersand_equal,
        .pipe_equal,
        .caret_equal,
        .angle_bracket_angle_bracket_left_equal,
        .angle_bracket_angle_bracket_left_pipe_equal,
        .angle_bracket_angle_bracket_right_equal,
        .plus_percent_equal,
        .minus_percent_equal,
        .asterisk_percent_equal,
        .plus_pipe_equal,
        .minus_pipe_equal,
        .asterisk_pipe_equal,
        => true,
        else => false,
    };
}

pub fn foldingRange(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
) ![]Transport.FoldingRange {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);

    var out: std.ArrayList(Transport.FoldingRange) = .empty;
    var seen_spans: std.AutoHashMapUnmanaged(u64, void) = .empty;

    // 1. Structural AST folds (containers, functions, tests, blocks, switches, multi-line inits).
    for (1..tree.nodes.len) |ni_usize| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni_usize)));
        const tag = tree.nodeTag(node);
        const foldable = Workspace.isContainerDeclTag(tag) or switch (tag) {
            .fn_decl,
            .test_decl,
            .block,
            .block_semicolon,
            .block_two,
            .block_two_semicolon,
            .@"switch",
            .switch_comma,
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .struct_init,
            .struct_init_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .array_init_one,
            .array_init_one_comma,
            .array_init_dot_two,
            .array_init_dot_two_comma,
            .array_init,
            .array_init_comma,
            .array_init_dot,
            .array_init_dot_comma,
            => true,
            else => false,
        };
        if (!foldable) continue;

        const r = doc.nodeRange(node);
        if (r.end.line <= r.start.line) continue;

        const key: u64 = (@as(u64, r.start.line) << 32) | @as(u64, r.end.line);
        if (seen_spans.contains(key)) continue;
        try seen_spans.put(arena, key, {});
        try out.append(arena, .{
            .startLine = r.start.line,
            .endLine = r.end.line,
        });
    }

    // 2. Contiguous comment blocks (`//`, `///`, `//!`).
    const line_count = doc.line_index.lineCount();
    var line: u32 = 0;
    while (line < line_count) {
        if (isCommentLine(doc, line)) {
            const run_start = line;
            while (line + 1 < line_count and isCommentLine(doc, line + 1)) {
                line += 1;
            }
            if (line > run_start) {
                try out.append(arena, .{
                    .startLine = run_start,
                    .endLine = line,
                    .kind = "comment",
                });
            }
        }
        line += 1;
    }

    return out.items;
}

fn isCommentLine(doc: *const Workspace.Document, line: u32) bool {
    const trimmed = std.mem.trimStart(u8, doc.lineSlice(line), " \t");
    return std.mem.startsWith(u8, trimmed, "//");
}

// -----------------------------------------------------------------------------
// Selection Range (AST-Guided Smart Expand / Shrink Selection)
// -----------------------------------------------------------------------------

fn byteSpanLessThan(_: void, a: Workspace.ByteSpan, b: Workspace.ByteSpan) bool {
    const alen = a.end - a.start;
    const blen = b.end - b.start;
    if (alen != blen) return alen < blen;
    return a.start > b.start;
}

pub fn selectionRange(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    positions: []const Transport.Position,
) ![]Transport.SelectionRange {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);

    const out = try arena.alloc(Transport.SelectionRange, positions.len);
    const doc_len: u32 = @intCast(doc.source.len);
    const starts = tree.tokens.items(.start);

    for (positions, 0..) |pos, pi| {
        const offset = doc.line_index.positionToByteOffset(doc.source, pos);
        var spans: std.ArrayList(Workspace.ByteSpan) = .empty;

        // 1. Innermost token covering `offset`.
        if (Workspace.findTokenAtOffset(tree, offset)) |tok| {
            const ts = tree.tokenStart(tok);
            const te = ts + @as(u32, @intCast(tree.tokenSlice(tok).len));
            if (te > ts) try spans.append(arena, .{ .start = ts, .end = te });
        }

        // 2. Scope chain (block -> fn -> container -> file_root) in O(depth).
        const inner_scope = Workspace.findScopeAt(index, offset);
        var bound_start: u32 = 0;
        var bound_end: u32 = doc_len;
        var found_fn_bound = false;
        var cur: ?Workspace.ScopeIndex = inner_scope;
        while (cur) |sidx| {
            const s = index.scopes[@backingInt(sidx)];
            if (s.end_byte > s.start_byte) {
                try spans.append(arena, .{ .start = s.start_byte, .end = s.end_byte });
            }
            if (!found_fn_bound and (s.kind == .function or s.kind == .test_decl)) {
                bound_start = s.start_byte;
                bound_end = s.end_byte;
                found_fn_bound = true;
            }
            cur = s.parent.unwrap();
        }

        // 3. Enclosing AST expressions/statements within the enclosing fn/test (or file) bound.
        for (1..tree.nodes.len) |ni_usize| {
            const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni_usize)));
            const main_tok = tree.nodeMainToken(node);
            if (main_tok >= starts.len) continue;
            const main_byte = starts[main_tok];
            if (main_byte < bound_start or main_byte > bound_end) continue;

            const ft = tree.firstToken(node);
            const ns = starts[ft];
            if (ns > offset) continue;
            const lt = tree.lastToken(node);
            const ne = starts[lt] + @as(u32, @intCast(tree.tokenSlice(lt).len));
            if (ne < offset or ne <= ns) continue;
            try spans.append(arena, .{ .start = ns, .end = ne });
        }

        // Always include full document root as outermost fallback.
        try spans.append(arena, .{ .start = 0, .end = doc_len });

        std.mem.sort(Workspace.ByteSpan, spans.items, {}, byteSpanLessThan);

        // Filter to a strictly nested chain (each outer strictly contains its inner).
        var chain: std.ArrayList(Workspace.ByteSpan) = .empty;
        for (spans.items) |sp| {
            if (chain.items.len == 0) {
                try chain.append(arena, sp);
            } else {
                const prev = chain.items[chain.items.len - 1];
                if (sp.start <= prev.start and sp.end >= prev.end and (sp.start < prev.start or sp.end > prev.end)) {
                    try chain.append(arena, sp);
                }
            }
        }

        // Build linked SelectionRange from outermost down to innermost.
        var parent_ptr: ?*const Transport.SelectionRange = null;
        var ci: usize = chain.items.len;
        while (ci > 1) {
            ci -= 1;
            const node_ptr = try arena.create(Transport.SelectionRange);
            node_ptr.* = .{
                .range = doc.byteRange(chain.items[ci].start, chain.items[ci].end),
                .parent = parent_ptr,
            };
            parent_ptr = node_ptr;
        }
        const innermost = chain.items[0];
        out[pi] = .{
            .range = doc.byteRange(innermost.start, innermost.end),
            .parent = parent_ptr,
        };
    }

    return out;
}

// -----------------------------------------------------------------------------
// Document Links (`@embedFile("...")` & `.zon` `.path`)
// Note: `@import("...")` navigation is handled by `definition` so editors do
// not render permanent underlines on every import string.
// -----------------------------------------------------------------------------

fn unquoteStringToken(tree: *const Ast, str_tok: Ast.TokenIndex) ?[]const u8 {
    const raw = tree.tokenSlice(str_tok);
    if (raw.len < 3 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
    return raw[1 .. raw.len - 1];
}

fn appendResolvedDocLink(
    arena: Allocator,
    doc: *const Workspace.Document,
    tree: *const Ast,
    str_tok: Ast.TokenIndex,
    resolved_path: []const u8,
    label: []const u8,
    out: *std.ArrayList(Transport.DocumentLink),
) !void {
    const tok_start = tree.tokenStart(str_tok);
    const raw_len: u32 = @intCast(tree.tokenSlice(str_tok).len);
    try out.append(arena, .{
        .range = doc.byteRange(tok_start + 1, tok_start + raw_len - 1),
        .target = try Transport.pathToUri(arena, resolved_path),
        .tooltip = try arena.print("Open {s}", .{label}),
    });
}

pub fn documentLink(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
) ![]Transport.DocumentLink {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    var out: std.ArrayList(Transport.DocumentLink) = .empty;

    if (tree.mode == .zon) {
        // Clickable `.path = "../dep"` links in `build.zig.zon`.
        var ti: usize = 0;
        while (ti + 3 < tree.tokens.len) : (ti += 1) {
            const tok: Ast.TokenIndex = @intCast(ti);
            if (tree.tokenTag(tok) == .period and
                tree.tokenTag(tok + 1) == .identifier and
                std.mem.eql(u8, Workspace.stripQuotedIdent(tree.tokenSlice(tok + 1)), "path") and
                tree.tokenTag(tok + 2) == .equal and
                tree.tokenTag(tok + 3) == .string_literal)
            {
                const str_tok = tok + 3;
                const rel = unquoteStringToken(tree, str_tok) orelse continue;
                const dep_build = try arena.print("{s}/build.zig", .{rel});
                const resolved = (try ws.resolveImportPath(arena, doc_id, dep_build, true)) orelse
                    (try ws.resolveImportPath(arena, doc_id, rel, true)) orelse continue;
                try appendResolvedDocLink(arena, doc, tree, str_tok, resolved, rel, &out);
            }
        }
        return out.items;
    }

    if (tree.mode != .zig) return &.{};

    for (1..tree.nodes.len) |ni_usize| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni_usize)));
        switch (tree.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma => {},
            else => continue,
        }
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@embedFile")) continue;

        const arg0 = tree.nodeData(node).opt_node_and_opt_node[0].unwrap() orelse continue;
        if (tree.nodeTag(arg0) != .string_literal) continue;
        const str_tok = tree.nodeMainToken(arg0);
        const spec = unquoteStringToken(tree, str_tok) orelse continue;

        // Pure path resolution — zero disk file loading or workspace mutation on `documentLink`!
        const resolved = (try ws.resolveImportPath(arena, doc_id, spec, true)) orelse continue;
        try appendResolvedDocLink(arena, doc, tree, str_tok, resolved, spec, &out);
    }

    return out.items;
}

// -----------------------------------------------------------------------------
// CodeLens (Runnable `test "..."` Lenses via Zig 0.17 BSP)
// -----------------------------------------------------------------------------

pub fn codeLens(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
) ![]Transport.CodeLens {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);

    var out: std.ArrayList(Transport.CodeLens) = .empty;
    for (index.decls) |decl| {
        if (decl.kind != .test_block) continue;
        const has_explicit_name = tree.nodeTag(decl.node) == .test_decl and
            tree.nodeData(decl.node).opt_token_and_node[0] != .none;
        const args: []const []const u8 = if (has_explicit_name) blk: {
            const a = try arena.alloc([]const u8, 2);
            a[0] = doc.uri;
            a[1] = decl.name;
            break :blk a;
        } else blk: {
            const a = try arena.alloc([]const u8, 1);
            a[0] = doc.uri;
            break :blk a;
        };
        try out.append(arena, .{
            .range = doc.tokenRange(decl.name_token),
            .command = .{
                .title = "▶ Run Test (BSP)",
                .command = "zls.runTest",
                .arguments = args,
            },
        });
    }
    return out.items;
}

// -----------------------------------------------------------------------------
// Call Hierarchy (`prepareCallHierarchy`, `incomingCalls`, `outgoingCalls`)
// -----------------------------------------------------------------------------

pub fn prepareCallHierarchy(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) ![]Transport.CallHierarchyItem {
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    const sym = (try resolveCallableSymbolAt(ws, doc_id, offset)) orelse return &.{};
    const item = (try declToCallHierarchyItem(arena, ws, sym)) orelse return &.{};
    const out = try arena.alloc(Transport.CallHierarchyItem, 1);
    out[0] = item;
    return out;
}

pub fn incomingCalls(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    item_pos: Transport.Position,
) ![]Transport.CallHierarchyIncomingCall {
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, item_pos);

    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return &.{};
    const sym = switch (target) {
        .decl => |s| s,
        .file_root => return &.{},
    };

    const tidx = try ws.ensureIndex(sym.doc_id);
    const target_decl = tidx.decls[@backingInt(sym.decl_index)];
    if (target_decl.kind != .function) return &.{};

    var by_caller: std.AutoArrayHashMapUnmanaged(Workspace.SymbolRef, std.ArrayList(Transport.Range)) = .empty;

    const target_in_std = ws.isStdLibDoc(sym.doc_id);
    const initial_doc_count = ws.docCount();
    for (0..initial_doc_count) |doc_idx| {
        const scan_doc = ws.getDoc(ws.docIdAt(doc_idx));
        if (!canDocReferenceDecl(ws, scan_doc, sym, target_decl, target_in_std)) continue;
        const tree = try ws.ensureAst(scan_doc.id);
        const sidx = try ws.ensureIndex(scan_doc.id);

        for (0..tree.tokens.len) |ti_usize| {
            const ti: Ast.TokenIndex = @intCast(ti_usize);
            if (ti + 1 >= tree.tokens.len or tree.tokenTag(ti + 1) != .l_paren) continue;
            if (scan_doc.id == sym.doc_id and ti == target_decl.name_token) continue;
            if (!try tokenResolvesToDecl(ws, scan_doc.id, tree, ti, target_decl.name, sym)) continue;

            const caller_decl = findEnclosingCallableDecl(sidx, tree.tokenStart(ti)) orelse continue;
            const caller_ref: Workspace.SymbolRef = .{ .doc_id = scan_doc.id, .decl_index = caller_decl };
            const gop = try by_caller.getOrPut(arena, caller_ref);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(arena, scan_doc.tokenRange(ti));
        }
    }

    var out: std.ArrayList(Transport.CallHierarchyIncomingCall) = .empty;
    var it = by_caller.iterator();
    while (it.next()) |entry| {
        const from_item = (try declToCallHierarchyItem(arena, ws, entry.key_ptr.*)) orelse continue;
        try out.append(arena, .{
            .from = from_item,
            .fromRanges = entry.value_ptr.items,
        });
    }
    return out.items;
}

pub fn outgoingCalls(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    item_pos: Transport.Position,
) ![]Transport.CallHierarchyOutgoingCall {
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, item_pos);

    const sym = (try resolveCallableSymbolAt(ws, doc_id, offset)) orelse return &.{};

    const sdoc = ws.getDoc(sym.doc_id);
    const tree = try ws.ensureAst(sym.doc_id);
    const index = try ws.ensureIndex(sym.doc_id);
    const decl = index.decls[@backingInt(sym.decl_index)];
    if (decl.kind != .function and decl.kind != .test_block) return &.{};

    const body_node = decl.init_node.unwrap() orelse blk: {
        const bs = decl.body_scope.unwrap() orelse return &.{};
        break :blk index.scopes[@backingInt(bs)].node.unwrap() orelse return &.{};
    };

    const first_tok = tree.firstToken(body_node);
    const last_tok = tree.lastToken(body_node);

    var by_callee: std.AutoArrayHashMapUnmanaged(Workspace.SymbolRef, std.ArrayList(Transport.Range)) = .empty;

    var ti: Ast.TokenIndex = first_tok;
    while (ti <= last_tok and ti + 1 < tree.tokens.len) : (ti += 1) {
        if (tree.tokenTag(ti) != .identifier) continue;
        if (tree.tokenTag(ti + 1) != .l_paren) continue;
        if (ti == decl.name_token) continue;

        const tok_start = tree.tokenStart(ti);
        // Exclude calls made inside nested `fn` / `test` declarations.
        if (findEnclosingCallableDecl(index, tok_start) != sym.decl_index) continue;
        const resolved = (try ws.resolveSymbolAtToken(sym.doc_id, ti)) orelse continue;
        const callee_sym_raw = switch (resolved) {
            .decl => |cs| cs,
            .file_root => continue,
        };
        const callee_sym: Workspace.SymbolRef = .{
            .doc_id = callee_sym_raw.doc_id,
            .decl_index = callee_sym_raw.decl_index,
        };
        const cidx = try ws.ensureIndex(callee_sym.doc_id);
        if (cidx.decls[@backingInt(callee_sym.decl_index)].kind != .function) continue;

        const gop = try by_callee.getOrPut(arena, callee_sym);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(arena, sdoc.tokenRange(ti));
    }

    var out: std.ArrayList(Transport.CallHierarchyOutgoingCall) = .empty;
    var it = by_callee.iterator();
    while (it.next()) |entry| {
        const to_item = (try declToCallHierarchyItem(arena, ws, entry.key_ptr.*)) orelse continue;
        try out.append(arena, .{
            .to = to_item,
            .fromRanges = entry.value_ptr.items,
        });
    }
    return out.items;
}

fn resolveCallableSymbolAt(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    byte_offset: u32,
) !?Workspace.SymbolRef {
    // Match `test`, `test "..."`, and decltest `test Foo` headers directly before lexical lookup,
    // since `test Foo` resolves lexically to `Foo` (often a struct/const rather than a callable).
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    if (Workspace.findTokenAtOffset(tree, byte_offset)) |tok| {
        for (index.decls, 0..) |d, di| {
            if (d.kind != .test_block) continue;
            if (tok == d.name_token or tok == tree.firstToken(d.node)) {
                return .{
                    .doc_id = doc_id,
                    .decl_index = @fromBackingInt(@as(u32, @intCast(di))),
                };
            }
        }
    }
    if (try ws.resolveSymbolAt(doc_id, byte_offset)) |target| {
        if (target == .decl) return target.decl;
    }
    return null;
}

fn declToCallHierarchyItem(
    arena: Allocator,
    ws: *Workspace,
    sym: Workspace.SymbolRef,
) !?Transport.CallHierarchyItem {
    const tdoc = ws.getDoc(sym.doc_id);
    const ttree = try ws.ensureAst(sym.doc_id);
    const tidx = try ws.ensureIndex(sym.doc_id);
    const decl = tidx.decls[@backingInt(sym.decl_index)];
    if (decl.kind != .function and decl.kind != .test_block) return null;

    return .{
        .name = decl.name,
        .kind = if (decl.kind == .function) .function else .event,
        .detail = try common.formatDeclSignature(arena, ttree, decl),
        .uri = tdoc.uri,
        .range = tdoc.nodeRange(decl.node),
        .selectionRange = tdoc.tokenRange(decl.name_token),
    };
}

fn findEnclosingCallableDecl(index: *const Workspace.DocumentIndex, byte_offset: u32) ?Workspace.DeclIndex {
    var cur: ?Workspace.ScopeIndex = Workspace.findScopeAt(index, byte_offset);
    while (cur) |sidx| {
        const s = index.scopes[@backingInt(sidx)];
        if (s.kind == .function or s.kind == .test_decl) {
            if (Workspace.findDeclOwningScope(index, sidx)) |didx| return didx;
        }
        cur = s.parent.unwrap();
    }
    return null;
}

test "features.navigation: Zig documentSymbols hierarchy, references exclude decl, cross-file incomingCalls, multi-cursor selectionRange" {
    const test_util = @import("../test_util.zig");
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const lib_fixture = try test_util.parseCursor(gpa,
        \\pub const Config = struct {
        \\    port: u16,
        \\    pub fn init(p: u16) Config {
        \\        return .{ .port = p };
        \\    }
        \\};
        \\pub fn <|>compute(c: Config) u16 {
        \\    return c.port;
        \\}
    , "<|>");
    defer lib_fixture.deinit(gpa);

    const app_src =
        \\const lib = @import("lib.zig");
        \\pub fn run() u16 {
        \\    const cfg = lib.Config.init(8080);
        \\    return lib.compute(cfg);
        \\}
    ;
    const lib_id = try ws.openDocument("file:///tmp/nav_pkg/lib.zig", 1, lib_fixture.source);
    const app_id = try ws.openDocument("file:///tmp/nav_pkg/app.zig", 1, app_src);

    // 1. Ordinary `.zig` documentSymbols returns nested struct -> field/method + top-level function.
    const syms = try documentSymbols(arena, &ws, lib_id);
    try std.testing.expectEqual(@as(usize, 2), syms.len);
    try std.testing.expectEqualStrings("Config", syms[0].name);
    try std.testing.expectEqual(Transport.SymbolKind.@"struct", syms[0].kind);
    const children = syms[0].children.?;
    try std.testing.expectEqual(@as(usize, 2), children.len);
    try std.testing.expectEqualStrings("port", children[0].name);
    try std.testing.expectEqualStrings("init", children[1].name);
    try std.testing.expectEqualStrings("compute", syms[1].name);
    try std.testing.expectEqual(Transport.SymbolKind.function, syms[1].kind);

    // 2. references(..., include_decl = false) excludes the declaration itself while keeping call sites.
    const lib_doc = ws.getDoc(lib_id);
    const compute_pos = lib_doc.line_index.byteOffsetToPosition(lib_doc.source, lib_fixture.offset);
    const refs_with = try references(arena, &ws, lib_id, compute_pos, true);
    const refs_without = try references(arena, &ws, lib_id, compute_pos, false);
    try std.testing.expectEqual(refs_with.len - 1, refs_without.len);
    try std.testing.expectEqual(@as(usize, 1), refs_without.len);
    try std.testing.expectEqualStrings("file:///tmp/nav_pkg/app.zig", refs_without[0].uri);

    // 3. Cross-file incomingCalls finds `run()` in `app.zig` calling `compute()` in `lib.zig`.
    const prep = try prepareCallHierarchy(arena, &ws, lib_id, compute_pos);
    try std.testing.expectEqual(@as(usize, 1), prep.len);
    const incoming = try incomingCalls(arena, &ws, lib_id, compute_pos);
    try std.testing.expectEqual(@as(usize, 1), incoming.len);
    try std.testing.expectEqualStrings("run", incoming[0].from.name);
    try std.testing.expectEqualStrings("file:///tmp/nav_pkg/app.zig", incoming[0].from.uri);

    // 4. Multi-cursor selectionRange returns one parent chain per requested position.
    const app_doc = ws.getDoc(app_id);
    const p1 = app_doc.line_index.byteOffsetToPosition(app_src, @intCast(std.mem.find(u8, app_src, "8080").?));
    const p2 = app_doc.line_index.byteOffsetToPosition(app_src, @intCast(std.mem.find(u8, app_src, "compute").?));
    const sel = try selectionRange(arena, &ws, app_id, &.{ p1, p2 });
    try std.testing.expectEqual(@as(usize, 2), sel.len);
    try std.testing.expect(sel[0].parent != null);
    try std.testing.expect(sel[1].parent != null);
}

test "features.navigation: rename safety (keywords, stdlib, collisions, shadowing, field keyword quoting, quoted @\"type\")" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    try ws.setStdDir("/fake/std");
    // 3. rename rejects Zig keywords, `_`, and stdlib declarations.
    const ren_src = "pub const val = 1;\n";
    const ren_id = try ws.openDocument("file:///tmp/r5_ren.zig", 1, ren_src);
    try std.testing.expectEqual(@as(?[]Transport.FileEdits, null), try rename(arena, &ws, ren_id, .{ .line = 0, .character = 11 }, "const"));
    try std.testing.expectEqual(@as(?[]Transport.FileEdits, null), try rename(arena, &ws, ren_id, .{ .line = 0, .character = 11 }, "_"));
    const std_id = try ws.openDocument("file:///fake/std/demo.zig", 1, "pub const std_sym = 1;\n");
    try std.testing.expectEqual(@as(?Transport.PrepareRenameResult, null), try prepareRename(arena, &ws, std_id, .{ .line = 0, .character = 12 }));
    try std.testing.expectEqual(@as(?[]Transport.FileEdits, null), try rename(arena, &ws, std_id, .{ .line = 0, .character = 12 }, "renamed"));

    // 8. Quoted `@"type"` works across references, rename, documentHighlight, and captures!
    {
        const uri = "file:///tmp/r5_quoted.zig";
        const src =
            \\pub fn f(opt: ?u32) u32 {
            \\    const @"type": u32 = 1;
            \\    if (opt) |@"error"| return @"error" + @"type";
            \\    return @"type";
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const doc = ws.getDoc(id);
        const off: u32 = @intCast(std.mem.find(u8, src, "@\"type\"").?);
        const pos = doc.line_index.byteOffsetToPosition(src, off);
        const refs = try references(arena, &ws, id, pos, true);
        try std.testing.expectEqual(@as(usize, 3), refs.len);
        const hls = try documentHighlight(arena, &ws, id, pos);
        try std.testing.expectEqual(@as(usize, 3), hls.len);
        const ren = (try rename(arena, &ws, id, pos, "@\"kind\"")).?;
        try std.testing.expectEqual(@as(usize, 3), ren[0].edits.len);
    }

    // 4. `rename` rejects duplicate declaration & lexical shadowing, while auto-quoting keyword names on struct/enum fields
    {
        var ren_ws = Workspace.init(gpa, null);
        defer ren_ws.deinit();
        const src =
            \\pub const Packet = struct {
            \\    code: u32,
            \\    existing: u32,
            \\};
            \\pub const outer_val: u32 = 10;
            \\pub const sibling_val: u32 = 20;
            \\pub fn useIt() u32 {
            \\    const inner_shadow: u32 = 99;
            \\    _ = inner_shadow;
            \\    return outer_val;
            \\}
            \\
        ;
        const id = try ren_ws.openDocument("file:///tmp/rename_safety.zig", 1, src);
        const doc = ren_ws.getDoc(id);

        // Duplicate top-level decl `outer_val` -> `sibling_val` rejected!
        const outer_off: u32 = @intCast(std.mem.find(u8, src, "outer_val: u32").?);
        const dup_res = try rename(arena, &ren_ws, id, doc.line_index.byteOffsetToPosition(src, outer_off), "sibling_val");
        try std.testing.expect(dup_res == null);

        // Lexical shadowing `outer_val` -> `inner_shadow` rejected because `useIt()` has local `inner_shadow`!
        const shadow_res = try rename(arena, &ren_ws, id, doc.line_index.byteOffsetToPosition(src, outer_off), "inner_shadow");
        try std.testing.expect(shadow_res == null);

        // Duplicate struct field `code` -> `existing` rejected!
        const field_off: u32 = @intCast(std.mem.find(u8, src, "code: u32").?);
        const dup_field = try rename(arena, &ren_ws, id, doc.line_index.byteOffsetToPosition(src, field_off), "existing");
        try std.testing.expect(dup_field == null);

        // Keyword rename on struct field `code` -> `"error"` auto-quotes to `@"error"`!
        const kw_field = (try rename(arena, &ren_ws, id, doc.line_index.byteOffsetToPosition(src, field_off), "error")).?;
        try std.testing.expectEqual(@as(usize, 1), kw_field.len);
        try std.testing.expectEqualStrings("@\"error\"", kw_field[0].edits[0].newText);
    }
}

test "features.navigation: outgoingCalls excludes nested fns and test block callHierarchy" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    // 4. outgoingCalls excludes calls inside nested `fn` declarations.
    const call_src =
        \\pub fn innerTarget() void {}
        \\pub fn outerTarget() void {}
        \\pub fn outer() void {
        \\    const Helper = struct {
        \\        fn nested() void { innerTarget(); }
        \\    };
        \\    _ = Helper;
        \\    outerTarget();
        \\}
    ;
    const call_id = try ws.openDocument("file:///tmp/r5_calls.zig", 1, call_src);
    const out_calls = try outgoingCalls(arena, &ws, call_id, .{ .line = 2, .character = 8 });
    try std.testing.expectEqual(@as(usize, 1), out_calls.len);
    try std.testing.expectEqualStrings("outerTarget", out_calls[0].to.name);

    // 9. Call hierarchy on `test "..."` block discovers outgoing calls.
    {
        const uri = "file:///tmp/r5_test_ch.zig";
        const src =
            \\fn helper() void {}
            \\test "my unit test" {
            \\    helper();
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const prep = try prepareCallHierarchy(arena, &ws, id, .{ .line = 1, .character = 6 });
        try std.testing.expectEqual(@as(usize, 1), prep.len);
        const outs = try outgoingCalls(arena, &ws, id, .{ .line = 1, .character = 6 });
        try std.testing.expectEqual(@as(usize, 1), outs.len);
        try std.testing.expectEqualStrings("helper", outs[0].to.name);

        // Decltest `test Widget {}` preserves both `definition` on `Widget` and `prepareCallHierarchy`/`outgoingCalls`.
        const dt_src =
            \\test Widget {
            \\    var w: Widget = .{};
            \\    w.run();
            \\}
            \\pub const Widget = struct {
            \\    pub fn run(self: *Widget) void { _ = self; }
            \\};
        ;
        const dt_id = try ws.openDocument("file:///tmp/decltest_ch.zig", 1, dt_src);
        const dt_pos: Transport.Position = .{ .line = 0, .character = 5 };
        try std.testing.expectEqual(@as(u32, 4), (try definition(&ws, dt_id, dt_pos)).?.range.start.line);
        const dt_items = try prepareCallHierarchy(arena, &ws, dt_id, dt_pos);
        try std.testing.expectEqual(@as(usize, 1), dt_items.len);
        try std.testing.expectEqual(Transport.SymbolKind.event, dt_items[0].kind);
        const dt_out = try outgoingCalls(arena, &ws, dt_id, dt_items[0].selectionRange.start);
        try std.testing.expectEqual(@as(usize, 1), dt_out.len);
        try std.testing.expectEqualStrings("run", dt_out[0].to.name);
    }
}

test "features.navigation: workspaceSymbols ranking, .zon documentLink, and unnamed test codeLens" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. `workspaceSymbols` ranks Exact > Prefix > Subsequence and excludes function-local decls.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        _ = try ws.openDocument("file:///tmp/r7_ws1.zig", 1,
            \\pub const MyUserRecord = struct {};
            \\pub const User = struct {};
            \\pub const UserService = struct {};
            \\pub fn helper() void {
            \\    const UserLocal = 1;
            \\    _ = UserLocal;
            \\}
            \\
        );
        const syms = try workspaceSymbols(arena, &ws, "User");
        try std.testing.expectEqual(@as(usize, 3), syms.len);
        try std.testing.expectEqualStrings("User", syms[0].name);
        try std.testing.expectEqualStrings("UserService", syms[1].name);
        try std.testing.expectEqualStrings("MyUserRecord", syms[2].name);
    }

    // 5. `.zon` `documentLink` resolves `.path = "dep"` to existing sibling directory/build.zig
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_abs = try @import("../test_util.zig").tmpDirRealPath(gpa, io, &tmp);
        defer gpa.free(tmp_abs);

        try tmp.dir.createDirPath(io, "sub_dep");
        try tmp.dir.writeFile(io, .{ .sub_path = "sub_dep/build.zig", .data = "pub fn build() void {}\n" });
        const zon_abs = try std.Io.Dir.path.resolve(gpa, &.{ tmp_abs, "build.zig.zon" });
        defer gpa.free(zon_abs);
        const zon_uri = try Transport.pathToUri(gpa, zon_abs);
        defer gpa.free(zon_uri);

        var ws = Workspace.init(gpa, io);
        defer ws.deinit();
        const zid = try ws.openDocument(zon_uri, 1,
            \\.{
            \\    .name = .demo,
            \\    .dependencies = .{
            \\        .sub = .{ .path = "sub_dep" },
            \\    },
            \\}
            \\
        );
        const links = try documentLink(arena, &ws, zid);
        try std.testing.expectEqual(@as(usize, 1), links.len);
        try std.testing.expect(std.mem.endsWith(u8, links[0].target.?, "sub_dep/build.zig"));
    }

    // Unnamed `test {}` codeLens omits filter arg while named test includes filter arg.
    {
        var lws = Workspace.init(gpa, null);
        defer lws.deinit();
        const lsrc =
            \\pub fn demo() void {}
            \\test { demo(); }
            \\test "named case" { demo(); }
        ;
        const lid = try lws.openDocument("file:///tmp/lens_unnamed.zig", 1, lsrc);
        const lenses = try codeLens(arena, &lws, lid);
        try std.testing.expectEqual(@as(usize, 2), lenses.len);
        try std.testing.expectEqual(@as(usize, 1), lenses[0].command.?.arguments.?.len);
        try std.testing.expectEqual(@as(usize, 2), lenses[1].command.?.arguments.?.len);
        try std.testing.expectEqualStrings("named case", lenses[1].command.?.arguments.?[1]);
    }
}

test "features.navigation: typeDefinition, prepareRename, documentHighlight, foldingRange, selectionRange, and .zon documentSymbols" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. typeDefinition, prepareRename, documentHighlight (read/write), foldingRange, selectionRange.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const src =
            \\// Header comment line 1
            \\// Header comment line 2
            \\pub const Point = struct {
            \\    x: i32,
            \\    y: i32,
            \\    pub fn origin() Point {
            \\        return .{ .x = 0, .y = 0 };
            \\    }
            \\    pub fn scale(self: Point, factor: i32) Point {
            \\        return .{ .x = self.x * factor, .y = self.y * factor };
            \\    }
            \\};
            \\pub fn demo() i32 {
            \\    const p = Point.origin();
            \\    var total: i32 = 10;
            \\    total = total + p.scale(2).x;
            \\    return total;
            \\}
        ;
        const id = try ws.openDocument("file:///tmp/nav_core.zig", 1, src);
        const doc = ws.getDoc(id);

        // typeDefinition on `p` jumps to `Point` declaration (line 2).
        const p_off: u32 = @intCast(std.mem.find(u8, src, "p.scale").?);
        const tdef = (try typeDefinition(&ws, id, doc.line_index.byteOffsetToPosition(src, p_off))).?;
        try std.testing.expectEqual(@as(u32, 2), tdef.range.start.line);

        // prepareRename on `total` succeeds; on primitive `i32` returns null.
        const total_off: u32 = @intCast(std.mem.find(u8, src, "var total").? + 4);
        const prep = (try prepareRename(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, total_off))).?;
        try std.testing.expectEqualStrings("total", prep.placeholder);
        const i32_off: u32 = @intCast(std.mem.find(u8, src, "i32").?);
        try std.testing.expectEqual(@as(?Transport.PrepareRenameResult, null), try prepareRename(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, i32_off)));

        // documentHighlight on `total` distinguishes 2 writes and 2 reads.
        const hls = try documentHighlight(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, total_off));
        var writes: usize = 0;
        var reads: usize = 0;
        for (hls) |hl| {
            if (hl.kind == .write) writes += 1;
            if (hl.kind == .read) reads += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), writes);
        try std.testing.expectEqual(@as(usize, 2), reads);

        // foldingRange finds comment block + struct.
        const folds = try foldingRange(arena, &ws, id);
        var saw_comment_fold = false;
        var saw_struct_fold = false;
        for (folds) |f| {
            if (f.kind != null and std.mem.eql(u8, f.kind.?, "comment") and f.startLine == 0 and f.endLine == 1) saw_comment_fold = true;
            if (f.startLine == 2 and f.endLine == 11) saw_struct_fold = true;
        }
        try std.testing.expect(saw_comment_fold and saw_struct_fold);
    }

    // 2. `.zon` hierarchical `documentSymbols` with range enclosing selectionRange.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const zon_src =
            \\.{
            \\    .name = .demo,
            \\    .version = "0.1.0",
            \\    .dependencies = .{
            \\        .foo = .{
            \\            .path = "../foo",
            \\        },
            \\    },
            \\}
        ;
        const zon_id = try ws.openDocument("file:///tmp/build.zig.zon", 1, zon_src);
        const zon_syms = try documentSymbols(arena, &ws, zon_id);
        try std.testing.expect(zon_syms.len >= 3);
        var saw_deps_nested_path = false;
        for (zon_syms) |sym| {
            try std.testing.expect(sym.range.start.line <= sym.selectionRange.start.line);
            if (std.mem.eql(u8, sym.name, "dependencies")) {
                const deps_children = sym.children orelse continue;
                for (deps_children) |dep| {
                    if (std.mem.eql(u8, dep.name, "foo")) {
                        const foo_children = dep.children orelse continue;
                        for (foo_children) |fc| {
                            if (std.mem.eql(u8, fc.name, "path")) saw_deps_nested_path = true;
                        }
                    }
                }
            }
        }
        try std.testing.expect(saw_deps_nested_path);
    }
}

test "features.navigation: documentLink (@embedFile only), callHierarchy incoming+outgoing, and references lazy-load safety" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. documentLink emits @embedFile links (leaving @import to definition) and callHierarchy tracks incoming + outgoing.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        try ws.setStdDir("/opt/zig/std");
        _ = try ws.setBuildRootModuleGraph("/tmp", &.{}, &.{
            .{ .name = "helper", .root_source_path = "/tmp/helper.zig" },
        }, &.{});
        const src =
            \\const std = @import("std");
            \\const helper = @import("helper");
            \\const data = @embedFile("data.txt");
            \\pub fn leaf(v: i32) i32 { return v + 1; }
            \\pub fn mid(a: i32) i32 { return leaf(a) + leaf(a + 1); }
            \\pub fn entry() i32 { return mid(10); }
        ;
        const id = try ws.openDocument("file:///tmp/nav_ch.zig", 1, src);
        const doc = ws.getDoc(id);

        const links = try documentLink(arena, &ws, id);
        try std.testing.expectEqual(@as(usize, 1), links.len);
        try std.testing.expectEqualStrings("file:///tmp/data.txt", links[0].target.?);

        const mid_off: u32 = @intCast(std.mem.find(u8, src, "pub fn mid").? + "pub fn ".len);
        const items = try prepareCallHierarchy(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, mid_off));
        try std.testing.expectEqual(@as(usize, 1), items.len);
        try std.testing.expectEqualStrings("mid", items[0].name);

        const incoming = try incomingCalls(arena, &ws, ws.findByUri(items[0].uri).?, items[0].selectionRange.start);
        try std.testing.expectEqual(@as(usize, 1), incoming.len);
        try std.testing.expectEqualStrings("entry", incoming[0].from.name);
        try std.testing.expectEqual(@as(usize, 1), incoming[0].fromRanges.len);

        const outgoing = try outgoingCalls(arena, &ws, ws.findByUri(items[0].uri).?, items[0].selectionRange.start);
        try std.testing.expectEqual(@as(usize, 1), outgoing.len);
        try std.testing.expectEqualStrings("leaf", outgoing[0].to.name);
        try std.testing.expectEqual(@as(usize, 2), outgoing[0].fromRanges.len);
    }

    // 2. references does not UAF when lazy @import loading reallocates ws.docs.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();

        const target_src = "pub fn ping() void {}\n";
        const a_src = "const t = @import(\"target.zig\");\npub fn runA() void { t.ping(); }\n";
        const b_src = "const extra1 = @import(\"extra1.zig\");\nconst t = @import(\"target.zig\");\npub fn runB() void { _ = extra1.v; t.ping(); }\n";
        try tmp.dir.writeFile(io, .{ .sub_path = "target.zig", .data = target_src });
        try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = a_src });
        try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = b_src });
        try tmp.dir.writeFile(io, .{ .sub_path = "extra1.zig", .data = "pub const v: i32 = 1;\n" });

        const root_path = try @import("../test_util.zig").tmpDirRealPath(gpa, io, &tmp);
        defer gpa.free(root_path);

        var ws = Workspace.init(gpa, io);
        defer ws.deinit();
        try ws.setRootPath(root_path);

        const target_path = try std.Io.Dir.path.resolve(gpa, &.{ root_path, "target.zig" });
        defer gpa.free(target_path);
        const a_path = try std.Io.Dir.path.resolve(gpa, &.{ root_path, "a.zig" });
        defer gpa.free(a_path);
        const b_path = try std.Io.Dir.path.resolve(gpa, &.{ root_path, "b.zig" });
        defer gpa.free(b_path);
        const target_uri = try Transport.pathToUri(gpa, target_path);
        defer gpa.free(target_uri);
        const a_uri = try Transport.pathToUri(gpa, a_path);
        defer gpa.free(a_uri);
        const b_uri = try Transport.pathToUri(gpa, b_path);
        defer gpa.free(b_uri);

        // Open target, a, b — leaving extra1.zig unloaded so references() triggers lazy disk load & realloc.
        const target_id = try ws.openDocument(target_uri, 1, target_src);
        _ = try ws.openDocument(a_uri, 1, a_src);
        _ = try ws.openDocument(b_uri, 1, b_src);

        const locs = try references(arena, &ws, target_id, .{ .line = 0, .character = 7 }, true);
        try std.testing.expect(locs.len >= 3);
    }
}
