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
            .identifier => try classifyIdentToken(arena, ws, doc_id, tree, index, ti, &decl_cache),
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
) !ClassifiedToken {
    const raw_name = tree.tokenSlice(tok);
    const name = Workspace.stripQuotedIdent(raw_name);
    const is_dot_member = tok > 0 and tree.tokenTag(tok - 1) == .period;

    // 1. Member access / contextual enum literal after `.`.
    if (is_dot_member) {
        return try classifyDotMemberToken(arena, ws, doc_id, tree, tok, decl_cache);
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
                    if ((try ws.classifyDotReceiver(doc_id, tok - 1)).kind == .value) {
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
    const receiver = (try ws.classifyDotReceiver(doc_id, tok - 1)).kind;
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
        .test_block, .comptime_block => .{ .kind = .function, .modifiers = def_lib },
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
    for (index.scopeDecls(scope_idx)) |d| {
        if (d.kind == .container_field) return true;
    }
    return false;
}

test "features.semantic_tokens: semanticTokensRange emits only tokens strictly inside viewport lines" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const line0: u32 = 0;
        \\pub const line1: u32 = 1;
        \\pub const line2: u32 = 2;
        \\pub const line3: u32 = 3;
        \\pub fn line4(arg: u32) u32 {
        \\    const local5 = arg + 1;
        \\    return local5;
        \\}
        \\pub const line8: u32 = 8;
        \\pub const line9: u32 = 9;
    ;
    const id = try ws.openDocument("file:///tmp/sem_vp.zig", 1, src);

    const vp: Transport.Range = .{
        .start = .{ .line = 4, .character = 0 },
        .end = .{ .line = 7, .character = 0 },
    };
    const full_toks = try semanticTokens(arena, &ws, id);
    const ranged = try semanticTokensRange(arena, &ws, id, vp);
    try std.testing.expect(ranged.data.len >= 5 and ranged.data.len < full_toks.data.len);
    try std.testing.expectEqual(@as(usize, 0), ranged.data.len % 5);
    try std.testing.expectEqual(@as(u32, 4), ranged.data[0]);

    var cur_line: u32 = 0;
    var i: usize = 0;
    while (i < ranged.data.len) : (i += 5) {
        cur_line += ranged.data[i];
        try std.testing.expect(cur_line >= vp.start.line and cur_line <= vp.end.line);
    }
}

const DecodedSemToken = struct {
    line: u32,
    col: u32,
    len: u32,
    kind: Transport.SemanticTokenType,
    modifiers: u32,
};

fn decodeSemanticTokens(arena: Allocator, data: []const u32) ![]DecodedSemToken {
    var out: std.ArrayList(DecodedSemToken) = .empty;
    var line: u32 = 0;
    var col: u32 = 0;
    var i: usize = 0;
    while (i + 4 < data.len) : (i += 5) {
        const dl = data[i];
        const dc = data[i + 1];
        line += dl;
        col = if (dl == 0) col + dc else dc;
        try out.append(arena, .{
            .line = line,
            .col = col,
            .len = data[i + 2],
            .kind = @fromBackingInt(data[i + 3]),
            .modifiers = data[i + 4],
        });
    }
    return out.items;
}

fn findDecodedToken(doc: *const Workspace.Document, tokens: []const DecodedSemToken, needle: []const u8, sub_offset: usize) ?DecodedSemToken {
    const base_off: u32 = @intCast((std.mem.find(u8, doc.source, needle) orelse return null) + sub_offset);
    const pos = doc.line_index.byteOffsetToPosition(doc.source, base_off);
    for (tokens) |t| {
        if (t.line == pos.line and t.col == pos.character) return t;
    }
    return null;
}

test "Features: semanticTokens distinguishes method, static function, property, struct alias, enum_member, and modifiers" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    try ws.setStdDir("/fake/std");

    // Populate a realistic mini stdlib (`std.zig`, `mem.zig`, `mem/Allocator.zig`) in memory.
    _ = try ws.openDocument("file:///fake/std/mem/Allocator.zig", 1,
        \\ptr: *anyopaque,
        \\pub fn free(self: @This(), memory: anytype) void { _ = self; _ = memory; }
    );
    _ = try ws.openDocument("file:///fake/std/mem.zig", 1,
        \\pub const Allocator = @import("mem/Allocator.zig");
        \\pub fn eql(comptime T: type, a: []const T, b: []const T) bool { _ = a; _ = b; return true; }
    );
    _ = try ws.openDocument("file:///fake/std/std.zig", 1,
        \\pub const mem = @import("mem.zig");
    );

    const src =
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\
        \\pub const Color = enum { red, green };
        \\
        \\pub const ZigEnv = struct {
        \\    zig_exe: []u8,
        \\    global_cache_dir: []u8,
        \\
        \\    pub fn deinit(self: *ZigEnv, gpa: Allocator) void {
        \\        gpa.free(self.zig_exe);
        \\        if (self.global_cache_dir.len > 0) {
        \\            _ = self.global_cache_dir.ptr;
        \\            gpa.free(self.global_cache_dir);
        \\        }
        \\    }
        \\};
        \\
        \\pub fn demo(a: Allocator, env: *ZigEnv) bool {
        \\    const c: Color = .red;
        \\    ZigEnv.deinit(env, a);
        \\    return c == .green and std.mem.eql(u8, env.zig_exe, "zig");
        \\}
    ;

    const id = try ws.openDocument("file:///proj/BuildHost.zig", 1, src);
    const doc = ws.getDoc(id);
    const sem = try semanticTokens(arena, &ws, id);
    const toks = try decodeSemanticTokens(arena, sem.data);

    const mod_decl = Transport.SemanticTokenModifier.declaration.bit();
    const mod_ro = Transport.SemanticTokenModifier.readonly.bit();
    const mod_static = Transport.SemanticTokenModifier.static.bit();
    const mod_def_lib = Transport.SemanticTokenModifier.default_library.bit();

    // 1. `gpa.free(self.zig_exe);`
    const tok_gpa = findDecodedToken(doc, toks, "gpa.free(self.zig_exe)", 0).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.parameter, tok_gpa.kind);
    try std.testing.expect((tok_gpa.modifiers & mod_ro) != 0);

    const tok_free = findDecodedToken(doc, toks, "gpa.free(self.zig_exe)", 4).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.method, tok_free.kind);

    const tok_self = findDecodedToken(doc, toks, "gpa.free(self.zig_exe)", 9).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.parameter, tok_self.kind);

    const tok_zig_exe = findDecodedToken(doc, toks, "gpa.free(self.zig_exe)", 14).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.property, tok_zig_exe.kind);

    // 2. `std.mem.eql(...)`
    const tok_std = findDecodedToken(doc, toks, "std.mem.eql", 0).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.namespace, tok_std.kind);
    try std.testing.expect((tok_std.modifiers & mod_def_lib) != 0);

    const tok_mem = findDecodedToken(doc, toks, "std.mem.eql", 4).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.namespace, tok_mem.kind);

    const tok_eql = findDecodedToken(doc, toks, "std.mem.eql", 8).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.function, tok_eql.kind);
    try std.testing.expect((tok_eql.modifiers & mod_static) != 0);

    // 3. `const Allocator = std.mem.Allocator;` and `a: Allocator`
    const tok_alloc_decl = findDecodedToken(doc, toks, "const Allocator =", 6).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.@"struct", tok_alloc_decl.kind);
    try std.testing.expect((tok_alloc_decl.modifiers & mod_decl) != 0);

    const tok_alloc_use = findDecodedToken(doc, toks, "a: Allocator", 3).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.@"struct", tok_alloc_use.kind);

    // 4. `.len` and `.ptr` on slices -> `.property`
    const tok_len = findDecodedToken(doc, toks, "global_cache_dir.len", "global_cache_dir.".len).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.property, tok_len.kind);

    const tok_ptr = findDecodedToken(doc, toks, "global_cache_dir.ptr", "global_cache_dir.".len).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.property, tok_ptr.kind);

    // 5. Contextual `.enum_tag` literals -> `.enum_member`
    const tok_red = findDecodedToken(doc, toks, "= .red;", 3).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.enum_member, tok_red.kind);

    const tok_green = findDecodedToken(doc, toks, "== .green", 4).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.enum_member, tok_green.kind);

    // 6. Static type call `ZigEnv.deinit(env, a)` -> `ZigEnv`: struct, `deinit`: function + static
    const tok_zigenv = findDecodedToken(doc, toks, "ZigEnv.deinit(", 0).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.@"struct", tok_zigenv.kind);

    const tok_static_deinit = findDecodedToken(doc, toks, "ZigEnv.deinit(", 7).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.function, tok_static_deinit.kind);
    try std.testing.expect((tok_static_deinit.modifiers & mod_static) != 0);
}

test "features.semantic_tokens: value-returning PascalCase call classifies method, user .len const, and keywords" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    {
        const uri = "file:///tmp/r5_sem.zig";
        const src =
            \\const ns = struct { pub const Options = struct { flag: bool = true }; };
            \\pub const std_options: ns.Options = .{};
            \\pub const Client = extern struct {
            \\    pub const len: usize = 42;
            \\    pub fn send(self: *const Client) void { _ = self; }
            \\};
            \\pub fn NewClient() Client { return .{}; }
            \\pub fn run() void {
            \\    NewClient().send();
            \\    _ = Client.len;
            \\    const ok = true;
            \\    const nothing = null;
            \\    _ = ok;
            \\    _ = nothing;
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const doc = ws.getDoc(id);
        const sem = try semanticTokens(arena, &ws, id);
        const decoded = try decodeSemanticTokens(arena, sem.data);
        const opts_tok = findDecodedToken(doc, decoded, "std_options: ns.Options", "std_options: ns.".len).?;
        try std.testing.expectEqual(Transport.SemanticTokenType.@"struct", opts_tok.kind);
        const send_tok = findDecodedToken(doc, decoded, "NewClient().send", "NewClient().".len).?;
        try std.testing.expectEqual(Transport.SemanticTokenType.method, send_tok.kind);
        const len_tok = findDecodedToken(doc, decoded, "Client.len", "Client.".len).?;
        try std.testing.expectEqual(Transport.SemanticTokenType.variable, len_tok.kind);
        const true_tok = findDecodedToken(doc, decoded, "const ok = true", "const ok = ".len).?;
        try std.testing.expectEqual(Transport.SemanticTokenType.keyword, true_tok.kind);
        const extern_tok = findDecodedToken(doc, decoded, "extern struct", 0).?;
        try std.testing.expectEqual(Transport.SemanticTokenType.keyword, extern_tok.kind);
    }
}
