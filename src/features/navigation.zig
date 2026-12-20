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

fn collectScopeSymbols(
    arena: Allocator,
    doc: *const Workspace.Document,
    index: *const Workspace.DocumentIndex,
    scope_idx: Workspace.ScopeIndex,
) Allocator.Error![]Transport.DocumentSymbol {
    const scope = index.scopes[@backingInt(scope_idx)];
    const decls = index.decls[scope.decls_start..][0..scope.decls_len];

    var out: std.ArrayList(Transport.DocumentSymbol) = .empty;
    for (decls) |decl| {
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
            .kind = common.declKindToSymbolKind(decl.kind),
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
                        .kind = common.declKindToSymbolKind(decl.kind),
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
    const target_name = target_decl.name;

    var out: std.ArrayList(Transport.Location) = .empty;

    const target_in_std = ws.isStdLibDoc(sym.doc_id);
    const initial_doc_count = ws.docCount();
    for (0..initial_doc_count) |doc_idx| {
        const scan_id = ws.docIdAt(doc_idx);
        const scan_doc = ws.getDoc(scan_id);
        if (scan_doc.is_deleted) continue;
        // Local non-pub variables/params/captures cannot be referenced outside their defining file.
        if (!target_decl.is_pub and scan_doc.id != sym.doc_id) continue;
        // User symbols are never referenced by Zig's standard library.
        if (!target_in_std and ws.isStdLibDoc(scan_doc.id)) continue;
        // Fast word-boundary pre-filter avoids parsing unrelated workspace files!
        if (!containsIdentifierWord(scan_doc.source, target_name)) continue;

        const tree = try ws.ensureAst(scan_doc.id);
        for (0..tree.tokens.len) |ti_usize| {
            const ti: Ast.TokenIndex = @intCast(ti_usize);
            if (tree.tokenTag(ti) != .identifier) continue;
            if (!std.mem.eql(u8, Workspace.stripQuotedIdent(tree.tokenSlice(ti)), target_name)) continue;

            if (!include_declaration and scan_doc.id == sym.doc_id and ti == target_decl.name_token) {
                continue;
            }

            // Confirm token actually resolves to the exact same declaration (avoids false positives!).
            const resolved = try ws.resolveSymbolAtToken(scan_doc.id, ti);
            if (resolved) |res| {
                switch (res) {
                    .decl => |rsym| {
                        if (rsym.doc_id == sym.doc_id and rsym.decl_index == sym.decl_index) {
                            try out.append(arena, .{
                                .uri = scan_doc.uri,
                                .range = scan_doc.tokenRange(ti),
                            });
                        }
                    },
                    .file_root => {},
                }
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
    const is_lexical_symbol = target_decl.kind != .container_field and target_decl.kind != .enum_field;
    if (is_lexical_symbol and !std.mem.eql(u8, clean_new, target_decl.name)) {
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
        if (tree.tokenTag(ti) != .identifier) continue;
        if (!std.mem.eql(u8, Workspace.stripQuotedIdent(tree.tokenSlice(ti)), target_name)) continue;

        const resolved = try ws.resolveSymbolAtToken(doc_id, ti);
        if (resolved) |res| {
            switch (res) {
                .decl => |rsym| {
                    if (rsym.doc_id == sym.doc_id and rsym.decl_index == sym.decl_index) {
                        const is_write = (doc_id == sym.doc_id and ti == target_decl.name_token) or
                            isFollowedByAssignment(tree, ti);
                        try out.append(arena, .{
                            .range = doc.tokenRange(ti),
                            .kind = if (is_write) .write else .read,
                        });
                    }
                },
                .file_root => {},
            }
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
                const raw = tree.tokenSlice(str_tok);
                if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') continue;
                const rel = raw[1 .. raw.len - 1];
                if (rel.len == 0) continue;
                const dep_build = try arena.print("{s}/build.zig", .{rel});
                const resolved = (try ws.resolveImportPath(arena, doc_id, dep_build, true)) orelse
                    (try ws.resolveImportPath(arena, doc_id, rel, true)) orelse continue;
                const uri = try Transport.pathToUri(arena, resolved);
                const tok_start = tree.tokenStart(str_tok);
                try out.append(arena, .{
                    .range = doc.byteRange(tok_start + 1, tok_start + @as(u32, @intCast(raw.len)) - 1),
                    .target = uri,
                    .tooltip = try arena.print("Open {s}", .{rel}),
                });
            }
        }
        return out.items;
    }

    if (tree.mode != .zig) return &.{};

    for (1..tree.nodes.len) |ni_usize| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni_usize)));
        const tag = tree.nodeTag(node);
        switch (tag) {
            .builtin_call_two, .builtin_call_two_comma => {},
            else => continue,
        }

        const bname = tree.tokenSlice(tree.nodeMainToken(node));
        if (!std.mem.eql(u8, bname, "@embedFile")) continue;

        const arg0 = tree.nodeData(node).opt_node_and_opt_node[0].unwrap() orelse continue;
        if (tree.nodeTag(arg0) != .string_literal) continue;
        const str_tok = tree.nodeMainToken(arg0);
        const raw = tree.tokenSlice(str_tok);
        if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') continue;
        const spec = raw[1 .. raw.len - 1];
        if (spec.len == 0) continue;

        // Pure path resolution — zero disk file loading or workspace mutation on `documentLink`!
        const target_uri: ?[]const u8 = if (try ws.resolveImportPath(arena, doc_id, spec, true)) |resolved_path|
            try Transport.pathToUri(arena, resolved_path)
        else
            null;

        const uri = target_uri orelse continue;
        const tok_start = tree.tokenStart(str_tok);
        const inner_range = doc.byteRange(tok_start + 1, tok_start + @as(u32, @intCast(raw.len)) - 1);
        try out.append(arena, .{
            .range = inner_range,
            .target = uri,
            .tooltip = try arena.print("Open {s}", .{spec}),
        });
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
        const scan_id = ws.docIdAt(doc_idx);
        const scan_doc = ws.getDoc(scan_id);
        if (scan_doc.is_deleted) continue;
        if (!target_decl.is_pub and scan_doc.id != sym.doc_id) continue;
        if (!target_in_std and ws.isStdLibDoc(scan_doc.id)) continue;
        if (!containsIdentifierWord(scan_doc.source, target_decl.name)) continue;
        const tree = try ws.ensureAst(scan_doc.id);
        const sidx = try ws.ensureIndex(scan_doc.id);

        for (0..tree.tokens.len) |ti_usize| {
            const ti: Ast.TokenIndex = @intCast(ti_usize);
            if (tree.tokenTag(ti) != .identifier) continue;
            if (ti + 1 >= tree.tokens.len or tree.tokenTag(ti + 1) != .l_paren) continue;
            if (!std.mem.eql(u8, Workspace.stripQuotedIdent(tree.tokenSlice(ti)), target_decl.name)) continue;
            if (scan_doc.id == sym.doc_id and ti == target_decl.name_token) continue;

            const tok_start = tree.tokenStart(ti);
            const resolved = (try ws.resolveSymbolAtToken(scan_doc.id, ti)) orelse continue;
            switch (resolved) {
                .decl => |rsym| {
                    if (rsym.doc_id != sym.doc_id or rsym.decl_index != sym.decl_index) continue;
                },
                .file_root => continue,
            }

            const caller_decl = findEnclosingCallableDecl(sidx, tok_start) orelse continue;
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
            if (s.parent.unwrap()) |parent_scope| {
                const ps = index.scopes[@backingInt(parent_scope)];
                for (index.scopeDecls(parent_scope), 0..) |d, local_i| {
                    if (d.body_scope.unwrap() == sidx) {
                        return @fromBackingInt(ps.decls_start + @as(u32, @intCast(local_i)));
                    }
                }
            }
        }
        cur = s.parent.unwrap();
    }
    return null;
}
