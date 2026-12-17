//! LSP semanticTokens (full & range) backed directly by Workspace semantic queries.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const Transport = @import("../Transport.zig");
const Workspace = @import("../Workspace.zig");

// -----------------------------------------------------------------------------
// Semantic Tokens (Full & Viewport-Scoped Range, Single-Pass Delta Encoded)
// -----------------------------------------------------------------------------

pub fn semanticTokens(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
) !Transport.SemanticTokens {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    return try encodeSemanticTokenSlice(arena, ws, doc_id, doc, tree, index, 0, tree.tokens.len);
}

/// Viewport-only semantic highlighting: binary-searches `tree.tokens.items(.start)`
/// so only tokens intersecting `range` are classified and delta-encoded.
pub fn semanticTokensRange(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    range: Transport.Range,
) !Transport.SemanticTokens {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);

    const starts = tree.tokens.items(.start);
    if (starts.len == 0) return .{ .data = &.{} };

    const start_byte = doc.line_index.positionToByteOffset(doc.source, range.start);
    const end_byte = doc.line_index.positionToByteOffset(doc.source, range.end);
    if (end_byte < start_byte) return .{ .data = &.{} };

    // Lower bound: first token whose start >= start_byte (stepping back 1 to catch token spanning start_byte).
    var lo: usize = 0;
    var hi: usize = starts.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (starts[mid] < start_byte) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    var first_tok: usize = lo;
    if (first_tok > 0) {
        const prev: Ast.TokenIndex = @intCast(first_tok - 1);
        const prev_end = starts[first_tok - 1] + @as(u32, @intCast(tree.tokenSlice(prev).len));
        if (prev_end > start_byte) first_tok -= 1;
    }

    // Upper bound: first token whose start > end_byte.
    var end_lo: usize = first_tok;
    var end_hi: usize = starts.len;
    while (end_lo < end_hi) {
        const mid = end_lo + (end_hi - end_lo) / 2;
        if (starts[mid] <= end_byte) {
            end_lo = mid + 1;
        } else {
            end_hi = mid;
        }
    }

    return try encodeSemanticTokenSlice(arena, ws, doc_id, doc, tree, index, first_tok, end_lo);
}

const ClassifiedToken = struct {
    kind: Transport.SemanticTokenType,
    modifiers: u32 = 0,
};

const DeclClassKey = struct {
    doc_id: Workspace.DocId,
    decl_index: Workspace.DeclIndex,
};

const DeclClassCache = std.AutoHashMapUnmanaged(DeclClassKey, ClassifiedToken);
const RecvClassCache = std.AutoHashMapUnmanaged(Ast.TokenIndex, Workspace.DotReceiverKind);

fn encodeSemanticTokenSlice(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    doc: *const Workspace.Document,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    first_tok: usize,
    end_tok: usize,
) !Transport.SemanticTokens {
    if (first_tok >= end_tok) return .{ .data = &.{} };

    var data: std.ArrayList(u32) = .empty;
    const init_tokens: usize = @min(end_tok - first_tok, 512);
    try data.ensureTotalCapacity(arena, init_tokens * 5);
    var decl_cache: DeclClassCache = .empty;
    var recv_cache: RecvClassCache = .empty;
    var prev_line: u32 = 0;
    var prev_col: u32 = 0;
    // Monotonic O(1) line cursor replaces per-token binary search over `line_starts`.
    const line_starts = doc.line_index.line_starts;
    var cur_line: u32 = if (first_tok < tree.tokens.len)
        doc.line_index.byteOffsetToPosition(doc.source, tree.tokenStart(@intCast(first_tok))).line
    else
        0;

    for (first_tok..end_tok) |ti_usize| {
        const ti: Ast.TokenIndex = @intCast(ti_usize);
        const tag = tree.tokenTag(ti);
        const classified: ClassifiedToken = switch (tag) {
            .builtin => .{
                .kind = .builtin,
                .modifiers = Transport.SemanticTokenModifier.default_library.bit(),
            },
            .number_literal => .{ .kind = .number },
            .string_literal, .multiline_string_literal_line, .char_literal => .{ .kind = .string },
            .keyword_const,
            .keyword_var,
            .keyword_pub,
            .keyword_fn,
            .keyword_return,
            .keyword_struct,
            .keyword_enum,
            .keyword_union,
            .keyword_opaque,
            .keyword_error,
            .keyword_if,
            .keyword_else,
            .keyword_while,
            .keyword_for,
            .keyword_switch,
            .keyword_try,
            .keyword_catch,
            .keyword_orelse,
            .keyword_defer,
            .keyword_errdefer,
            .keyword_comptime,
            .keyword_inline,
            .keyword_test,
            .keyword_break,
            .keyword_continue,
            .keyword_and,
            .keyword_or,
            .keyword_unreachable,
            .keyword_extern,
            .keyword_export,
            .keyword_packed,
            .keyword_align,
            .keyword_volatile,
            .keyword_allowzero,
            .keyword_noalias,
            .keyword_nosuspend,
            .keyword_asm,
            .keyword_threadlocal,
            .keyword_linksection,
            .keyword_callconv,
            .keyword_addrspace,
            => .{ .kind = .keyword },
            .identifier => try classifyIdentToken(arena, ws, doc_id, tree, index, ti, &decl_cache, &recv_cache),
            else => continue,
        };

        const start = tree.tokenStart(ti);
        const slice = tree.tokenSlice(ti);
        if (slice.len == 0) continue;
        // Skip multi-line tokens (LSP semantic tokens must stay single-line).
        if (std.mem.findScalar(u8, slice, '\n') != null) continue;

        while (cur_line + 1 < line_starts.len and line_starts[cur_line + 1] <= start) {
            cur_line += 1;
        }
        const line_start = line_starts[cur_line];
        const col = Workspace.utf8ToUtf16Len(doc.source[line_start..@min(start, @as(u32, @intCast(doc.source.len)))]);
        const delta_line = cur_line - prev_line;
        const delta_col = if (delta_line == 0) col - prev_col else col;
        const utf16_len = Workspace.utf8ToUtf16Len(slice);

        try data.appendSlice(arena, &.{
            delta_line,
            delta_col,
            utf16_len,
            @backingInt(classified.kind),
            classified.modifiers,
        });
        prev_line = cur_line;
        prev_col = col;
    }

    return .{ .data = data.items };
}

fn classifyIdentToken(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    tok: Ast.TokenIndex,
    decl_cache: *DeclClassCache,
    recv_cache: *RecvClassCache,
) !ClassifiedToken {
    const raw_name = tree.tokenSlice(tok);
    const name = Workspace.stripQuotedIdent(raw_name);
    const is_dot_member = tok > 0 and tree.tokenTag(tok - 1) == .period;

    // 1. Member access / contextual enum literal after `.`.
    if (is_dot_member) {
        return try classifyDotMemberToken(arena, ws, doc_id, tree, tok, decl_cache, recv_cache);
    }

    // 2. Built-in literal keywords (`true`, `false`, `null`, `undefined`) when unquoted.
    if (raw_name.len == name.len and
        (std.mem.eql(u8, name, "true") or std.mem.eql(u8, name, "false") or
            std.mem.eql(u8, name, "null") or std.mem.eql(u8, name, "undefined")))
    {
        return .{ .kind = .keyword };
    }

    // 3. Primitive types (`u8`, `usize`, `bool`, `void`, `anytype`, etc.) when unquoted.
    if (raw_name.len == name.len and std.zig.primitives.isPrimitive(name)) {
        return .{
            .kind = .type,
            .modifiers = Transport.SemanticTokenModifier.default_library.bit(),
        };
    }

    // 4. Lexical scope identifier lookup (with memoized decl classification).
    const scope = Workspace.findScopeAt(index, tree.tokenStart(tok));
    if (Workspace.lookupInScopeChain(index, scope, name)) |didx| {
        var res = try classifyDeclMemoized(arena, ws, doc_id, didx, decl_cache);
        if (index.decls[@backingInt(didx)].name_token == tok) {
            res.modifiers |= Transport.SemanticTokenModifier.declaration.bit();
        }
        return res;
    }

    // 5. Unresolved identifier fallback: call `foo(...)` -> function, else variable.
    if (tok + 1 < tree.tokens.len and tree.tokenTag(tok + 1) == .l_paren) {
        return .{ .kind = .function };
    }
    return .{ .kind = .variable };
}

fn classifyDotMemberToken(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    tok: Ast.TokenIndex,
    decl_cache: *DeclClassCache,
    recv_cache: *RecvClassCache,
) !ClassifiedToken {
    const name = Workspace.stripQuotedIdent(tree.tokenSlice(tok));
    const next_tag: ?std.zig.Token.Tag = if (tok + 1 < tree.tokens.len) tree.tokenTag(tok + 1) else null;

    // Struct literal field initializer `.field = expr` is always a property.
    // Require `{` or `,` before `.` so qualified types (`const x: std.Options = .{}`)
    // and member assignments (`a.b = .tag`) resolve via the semantic engine.
    if (next_tag == .equal and tok >= 2 and
        (tree.tokenTag(tok - 2) == .l_brace or tree.tokenTag(tok - 2) == .comma))
    {
        return .{ .kind = .property };
    }

    const receiver: Workspace.DotReceiverKind = if (recv_cache.get(tok - 1)) |cached| cached else blk: {
        const k = (try ws.classifyDotReceiver(doc_id, tok - 1)).kind;
        try recv_cache.put(arena, tok - 1, k);
        break :blk k;
    };

    // Resolve member via Workspace semantic engine FIRST (so user methods/consts named `.len` or `.ptr` resolve accurately!).
    if (try ws.resolveSymbolAtToken(doc_id, tok)) |target| {
        switch (target) {
            .file_root => |target_doc| {
                const tidx = try ws.ensureIndex(target_doc);
                const kind: Transport.SemanticTokenType = if (scopeHasContainerFields(tidx, .root))
                    .@"struct"
                else
                    .namespace;
                var mods: u32 = 0;
                if (ws.isStdLibDoc(target_doc)) mods |= Transport.SemanticTokenModifier.default_library.bit();
                return .{ .kind = kind, .modifiers = mods };
            },
            .decl => |sym| {
                const tidx = try ws.ensureIndex(sym.doc_id);
                const decl = tidx.decls[@backingInt(sym.decl_index)];
                var mods: u32 = 0;
                if (ws.isStdLibDoc(sym.doc_id)) mods |= Transport.SemanticTokenModifier.default_library.bit();

                if (decl.kind == .function) {
                    if (receiver == .value) {
                        return .{ .kind = .method, .modifiers = mods };
                    }
                    mods |= Transport.SemanticTokenModifier.static.bit();
                    return .{ .kind = .function, .modifiers = mods };
                }

                var res = try classifyDeclMemoized(arena, ws, sym.doc_id, sym.decl_index, decl_cache);
                res.modifiers |= mods;
                return res;
            },
        }
    }

    // Built-in slice/array/pointer properties (`.len`, `.ptr`) when not resolved as a user decl and not called.
    if (next_tag != .l_paren and (std.mem.eql(u8, name, "len") or std.mem.eql(u8, name, "ptr"))) {
        return .{ .kind = .property };
    }

    // Semantic fallback (e.g. unresolved external/stdlib member when std_dir is unset):
    if (next_tag == .l_paren) {
        return switch (receiver) {
            .value => .{ .kind = .method },
            .namespace_or_type => .{
                .kind = .function,
                .modifiers = Transport.SemanticTokenModifier.static.bit(),
            },
            .none => .{ .kind = .function },
        };
    }
    return switch (receiver) {
        .none => .{
            .kind = .enum_member,
            .modifiers = Transport.SemanticTokenModifier.readonly.bit(),
        },
        .value => .{ .kind = .property },
        .namespace_or_type => blk: {
            if (name.len > 0 and std.ascii.isUpper(name[0])) {
                break :blk .{ .kind = .@"struct" };
            }
            if (next_tag == .period) {
                break :blk .{ .kind = .namespace };
            }
            break :blk .{
                .kind = .variable,
                .modifiers = Transport.SemanticTokenModifier.readonly.bit(),
            };
        },
    };
}

fn classifyDeclMemoized(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    decl_idx: Workspace.DeclIndex,
    decl_cache: *DeclClassCache,
) Allocator.Error!ClassifiedToken {
    const key: DeclClassKey = .{ .doc_id = doc_id, .decl_index = decl_idx };
    if (decl_cache.get(key)) |cached| return cached;

    // Insert placeholder first to prevent any cycle on recursive type aliases.
    try decl_cache.put(arena, key, .{ .kind = .variable });
    const result = try classifyDeclUncached(ws, doc_id, decl_idx);
    try decl_cache.put(arena, key, result);
    return result;
}

fn classifyDeclUncached(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    decl_idx: Workspace.DeclIndex,
) Allocator.Error!ClassifiedToken {
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(decl_idx)];

    const ro = Transport.SemanticTokenModifier.readonly.bit();
    const def_lib = if (ws.isStdLibDoc(doc_id)) Transport.SemanticTokenModifier.default_library.bit() else 0;

    return switch (decl.kind) {
        .function => .{ .kind = .function, .modifiers = def_lib },
        .parameter => .{ .kind = .parameter, .modifiers = ro | def_lib },
        .type_struct, .type_opaque => .{ .kind = .@"struct", .modifiers = def_lib },
        .type_enum => .{ .kind = .@"enum", .modifiers = def_lib },
        .type_union => .{ .kind = .type, .modifiers = def_lib },
        .container_field => .{ .kind = .property, .modifiers = def_lib },
        .enum_field => .{ .kind = .enum_member, .modifiers = ro | def_lib },
        .import_alias => blk: {
            var mods: u32 = def_lib;
            if (decl.init_node.unwrap()) |init_n| {
                if (Workspace.extractImportSpecifier(tree, init_n)) |imp| {
                    if (std.mem.eql(u8, imp.specifier, "std") or std.mem.eql(u8, imp.specifier, "builtin")) {
                        mods |= Transport.SemanticTokenModifier.default_library.bit();
                    }
                }
            }
            break :blk .{ .kind = .namespace, .modifiers = mods };
        },
        .variable => .{ .kind = .variable, .modifiers = def_lib },
        .capture => .{ .kind = .variable, .modifiers = ro | def_lib },
        .constant => try classifyConstantDecl(ws, doc_id, tree, decl_idx, decl),
        .test_block => .{ .kind = .function, .modifiers = def_lib },
    };
}

fn classifyConstantDecl(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    decl_idx: Workspace.DeclIndex,
    decl: Workspace.Decl,
) Allocator.Error!ClassifiedToken {
    const ro = Transport.SemanticTokenModifier.readonly.bit();
    const def_lib = if (ws.isStdLibDoc(doc_id)) Transport.SemanticTokenModifier.default_library.bit() else 0;

    const init_node = decl.init_node.unwrap() orelse {
        return .{ .kind = .variable, .modifiers = ro | def_lib };
    };

    if (try ws.isDeclTypeOrNamespace(doc_id, decl_idx)) {
        const resolved_ty = try ws.resolveDeclType(doc_id, decl_idx);
        switch (resolved_ty) {
            .container => |c| {
                const cidx = try ws.ensureIndex(c.doc_id);
                const ckind = cidx.scopes[@backingInt(c.scope)].kind;
                var mods = def_lib;
                if (ws.isStdLibDoc(c.doc_id)) mods |= Transport.SemanticTokenModifier.default_library.bit();
                const kind: Transport.SemanticTokenType = switch (ckind) {
                    .container_struct, .container_opaque => .@"struct",
                    .container_enum => .@"enum",
                    .container_union => .type,
                    .file_root => if (scopeHasContainerFields(cidx, .root)) .@"struct" else .namespace,
                    else => .type,
                };
                return .{ .kind = kind, .modifiers = mods };
            },
            .primitive => return .{ .kind = .type, .modifiers = def_lib },
            else => {
                // Unresolved type/namespace alias (e.g. `const Allocator = std.mem.Allocator;` when std isn't loaded):
                if (decl.name.len > 0 and std.ascii.isUpper(decl.name[0])) {
                    return .{ .kind = .@"struct", .modifiers = def_lib };
                }
                if (tree.nodeTag(init_node) == .field_access) {
                    return .{ .kind = .namespace, .modifiers = def_lib };
                }
            },
        }
    }

    return .{ .kind = .variable, .modifiers = ro | def_lib };
}

fn scopeHasContainerFields(index: *const Workspace.DocumentIndex, scope_idx: Workspace.ScopeIndex) bool {
    const s = index.scopes[@backingInt(scope_idx)];
    const decls = index.decls[s.decls_start..][0..s.decls_len];
    for (decls) |d| {
        if (d.kind == .container_field) return true;
    }
    return false;
}
