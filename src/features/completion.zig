//! Context-aware LSP completion and lazy completionItem/resolve.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const Transport = @import("../Transport.zig");
const Workspace = @import("../Workspace.zig");
const common = @import("common.zig");
const FeatureOptions = common.FeatureOptions;

// -----------------------------------------------------------------------------
// Context-Aware Completion (`@import`, Builtins, Dot Members, Scope, Keywords)
// -----------------------------------------------------------------------------

/// Lazy LSP 3.17 `completionItem/resolve` documentation lookup for large completion lists.
/// Validates `data.docRevision` against the live document revision to prevent stale index reads after edits.
pub fn completionItemResolve(
    arena: Allocator,
    ws: *Workspace,
    data: Transport.CompletionResolveData,
) !?Transport.MarkupContent {
    if (data.docId >= ws.docCount()) return null;
    const doc_id: Workspace.DocId = @fromBackingInt(data.docId);
    const doc = ws.getDoc(doc_id);
    if (data.docRevision == 0 or doc.revision != data.docRevision) return null;
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    if (data.declIndex >= index.decls.len) return null;
    const decl = index.decls[data.declIndex];
    const dc = (try Workspace.extractDocComment(arena, tree, tree.firstToken(decl.node))) orelse return null;
    return .{ .value = dc };
}

pub fn completion(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
    opts: FeatureOptions,
) !Transport.CompletionList {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    var items: std.ArrayList(Transport.CompletionItem) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    // Context 0: `@import("...")` module & sibling `.zig`/`.zon` file completion.
    if (scanImportCompletionPrefix(doc.source, offset)) |imp_prefix| {
        const replace_range = doc.byteRange(offset - @as(u32, @intCast(imp_prefix.len)), offset);
        try collectImportCompletions(arena, ws, doc_id, imp_prefix, replace_range, &items, &seen);
        return .{ .items = items.items };
    }

    // Suppress completions inside comments and non-`@import` string/char literals.
    if (isCursorInCommentOrString(doc, tree, offset)) {
        return .{ .items = &.{} };
    }

    // Detect prefix right before cursor (handles incomplete typing like `@ba`, `foo.b`, `foo.`).
    const ctx = scanCompletionContext(doc.source, offset);

    // Context 1: Zig 0.17 `@builtin` completion sourced directly from std.zig.BuiltinFn.list!
    if (ctx.is_builtin) {
        const replace_start = offset - @as(u32, @intCast(ctx.prefix.len));
        const replace_range = doc.byteRange(replace_start, offset);
        const keys = std.zig.BuiltinFn.list.keys();
        const vals = std.zig.BuiltinFn.list.values();
        for (keys, vals) |bname, binfo| {
            if (ctx.prefix.len == 0 or std.mem.startsWith(u8, bname, ctx.prefix)) {
                const new_text: []const u8 = if (opts.enable_snippets)
                    try formatBuiltinSnippet(arena, bname, binfo.param_count)
                else
                    bname;
                const insert_fmt: ?u8 = if (opts.enable_snippets) 2 else null;
                try items.append(arena, .{
                    .label = bname,
                    .kind = .function,
                    .detail = "Zig 0.17 builtin",
                    .sortText = try arena.print("0_{s}", .{bname}),
                    .insertText = if (opts.enable_snippets) new_text else null,
                    .insertTextFormat = insert_fmt,
                    .textEdit = .{
                        .range = replace_range,
                        .newText = new_text,
                    },
                });
            }
        }
        return .{ .items = items.items };
    }

    // Context 1.5: Struct literal `.field = ` completion (required fields first, already-assigned omitted).
    if (try ws.resolveExpectedStructInit(doc_id, offset)) |sctx| {
        if (sctx.in_field_name_pos) {
            const ttree = try ws.ensureAst(sctx.container.doc_id);
            const tidx = try ws.ensureIndex(sctx.container.doc_id);
            const tscope = tidx.scopes[@backingInt(sctx.container.scope)];
            const decls = tidx.decls[tscope.decls_start..][0..tscope.decls_len];
            const has_leading_dot = ctx.dot_offset != null;

            for (decls, 0..) |decl, local_idx| {
                if (decl.kind != .container_field) continue;
                if (sctx.isFieldAssigned(decl.name)) continue;
                if (ctx.prefix.len > 0 and !matchesPrefixCI(decl.name, ctx.prefix)) continue;
                if (seen.contains(decl.name)) continue;
                try seen.put(arena, decl.name, {});

                const is_required = decl.init_node == .none;
                const rank: u8 = if (is_required) '0' else '1';
                const global_decl_idx: u32 = tscope.decls_start + @as(u32, @intCast(local_idx));
                const doc_comment = if (decls.len <= 16)
                    try Workspace.extractDocComment(arena, ttree, ttree.firstToken(decl.node))
                else
                    null;

                const fmt_name = try common.formatZigIdent(arena, decl.name);
                const needs_quote = !std.mem.eql(u8, fmt_name, decl.name);
                const ins_text: []const u8 = if (opts.enable_snippets)
                    (if (has_leading_dot)
                        try arena.print("{s} = $1", .{fmt_name})
                    else
                        try arena.print(".{s} = $1", .{fmt_name}))
                else
                    (if (has_leading_dot)
                        try arena.print("{s} = ", .{fmt_name})
                    else
                        try arena.print(".{s} = ", .{fmt_name}));
                const field_edit: ?Transport.TextEdit = if (ctx.is_quoted_ident or needs_quote)
                    (if (ctx.dot_offset) |doff| .{
                        .range = quotedDotReplaceRange(doc, doff, offset, ctx.is_quoted_ident),
                        .newText = ins_text,
                    } else null)
                else
                    null;

                try items.append(arena, .{
                    .label = if (has_leading_dot) decl.name else try arena.print(".{s}", .{decl.name}),
                    .kind = .field,
                    .detail = try common.formatDeclSignature(arena, ttree, decl),
                    .documentation = if (doc_comment) |dc| .{ .value = dc } else null,
                    .sortText = try arena.print("{c}_{s}", .{ rank, decl.name }),
                    .filterText = decl.name,
                    .insertText = if (field_edit == null) ins_text else null,
                    .insertTextFormat = if (opts.enable_snippets) 2 else 1,
                    .textEdit = field_edit,
                    .data = if (decls.len > 16) .{
                        .docId = @backingInt(sctx.container.doc_id),
                        .declIndex = global_decl_idx,
                        .docRevision = ws.getDoc(sctx.container.doc_id).revision,
                    } else null,
                });
            }
            // Do not fall through to irrelevant keywords/locals inside a struct literal field position.
            return .{ .items = items.items };
        }
    }

    // Context 2: Error-set (`error.`), member access (`p.`) + postfix completions, OR contextual `.enum_tag` completion after `.`.
    if (ctx.dot_offset) |dot_off| {
        if (Workspace.findTokenAtOffset(tree, dot_off)) |dot_tok| {
            // `#2499`/`#2624`/`#3292`: `error.<Name>` completion inside `switch (err)` or `return error.`.
            if (dot_tok > 0 and tree.tokenTag(dot_tok - 1) == .keyword_error) {
                if (try ws.resolveSwitchContext(doc_id, dot_off)) |sw| {
                    if (sw.target == .error_set and sw.target.error_set.entries().len > 0) {
                        for (sw.target.error_set.entries()) |e| {
                            const ename = e.name;
                            if (sw.in_case_pattern and sw.isTagCovered(ename)) continue;
                            if (ctx.prefix.len > 0 and !matchesPrefixCI(ename, ctx.prefix)) continue;
                            if (seen.contains(ename)) continue;
                            try seen.put(arena, ename, {});
                            try items.append(arena, .{
                                .label = ename,
                                .kind = .enum_member,
                                .detail = "error",
                                .sortText = try arena.print("0_{s}", .{ename}),
                            });
                        }
                        return .{ .items = items.items };
                    }
                }
                if (try ws.resolveErrorSetForReturn(doc_id, dot_off)) |eset| {
                    for (eset.entries()) |e| {
                        const ename = e.name;
                        if (ctx.prefix.len > 0 and !matchesPrefixCI(ename, ctx.prefix)) continue;
                        if (seen.contains(ename)) continue;
                        try seen.put(arena, ename, {});
                        try items.append(arena, .{
                            .label = ename,
                            .kind = .enum_member,
                            .detail = "error",
                            .sortText = try arena.print("0_{s}", .{ename}),
                        });
                    }
                }
                // Fallback for `const e: MyErr = error.|`, `if (err == error.|)`, or inferred `!void` bodies:
                // check expected type before `error.` and collect in-scope `error{...}` declarations.
                if (items.items.len == 0) {
                    const err_kw_start = tree.tokenStart(dot_tok - 1);
                    if (try ws.resolveExpectedEnumTarget(doc_id, err_kw_start)) |et| {
                        const tidx = try ws.ensureIndex(et.doc_id);
                        const tsc = tidx.scopes[@backingInt(et.scope)];
                        if (tsc.kind == .error_set) {
                            for (tidx.scopeDecls(et.scope)) |ed| {
                                if (ctx.prefix.len > 0 and !matchesPrefixCI(ed.name, ctx.prefix)) continue;
                                if (seen.contains(ed.name)) continue;
                                try seen.put(arena, ed.name, {});
                                try items.append(arena, .{
                                    .label = ed.name,
                                    .kind = .enum_member,
                                    .detail = "error",
                                    .sortText = try arena.print("0_{s}", .{ed.name}),
                                });
                            }
                        }
                    }
                }
                if (items.items.len == 0) {
                    for (index.scopes, 0..) |sc, si| {
                        if (sc.kind != .error_set) continue;
                        const sidx: Workspace.ScopeIndex = @fromBackingInt(@as(u32, @intCast(si)));
                        for (index.scopeDecls(sidx)) |ed| {
                            if (ctx.prefix.len > 0 and !matchesPrefixCI(ed.name, ctx.prefix)) continue;
                            if (seen.contains(ed.name)) continue;
                            try seen.put(arena, ed.name, {});
                            try items.append(arena, .{
                                .label = ed.name,
                                .kind = .enum_member,
                                .detail = "error",
                                .sortText = try arena.print("1_{s}", .{ed.name}),
                            });
                        }
                    }
                }
                return .{ .items = items.items };
            }

            const recv_span = Workspace.findDotReceiverSpan(tree, dot_tok);
            const scope = Workspace.findScopeAt(index, dot_off);
            const maybe_target = try ws.resolveDotChainBeforeToken(doc_id, scope, dot_tok);
            if (maybe_target) |target| {
                const tdoc = ws.getDoc(target.doc_id);
                const ttree = try ws.ensureAst(target.doc_id);
                const tidx = try ws.ensureIndex(target.doc_id);
                const tscope = tidx.scopes[@backingInt(target.scope)];
                const decls = tidx.decls[tscope.decls_start..][0..tscope.decls_len];
                const lazy_docs = decls.len > 16;
                const is_cross_file = target.doc_id != doc_id;
                const is_zon = ttree.mode == .zon;

                const receiver = (try ws.classifyDotReceiver(doc_id, dot_tok)).kind;
                const is_value_recv = receiver == .value or is_zon;

                for (decls, 0..) |decl, local_idx| {
                    if (decl.kind == .test_block) continue;
                    // Cross-file visibility: hide private non-field declarations from other files.
                    if (is_cross_file and !decl.is_pub and decl.kind != .container_field and decl.kind != .enum_field) {
                        continue;
                    }
                    // Value vs Type/Namespace member filtering:
                    // - Value instances expose fields + instance methods (`self` receiver).
                    // - Type/module namespaces hide instance struct fields (keep enum tags, fns, types, consts, module vars).
                    if (is_value_recv) {
                        switch (decl.kind) {
                            .container_field => {},
                            .function => {
                                if (!isInstanceMethod(ttree, tidx, tdoc, target.scope, decl)) continue;
                            },
                            else => continue,
                        }
                    } else {
                        if (decl.kind == .container_field) continue;
                    }
                    if (ctx.prefix.len > 0 and !matchesPrefixCI(decl.name, ctx.prefix)) continue;
                    if (seen.contains(decl.name)) continue;
                    try seen.put(arena, decl.name, {});

                    const global_decl_idx: u32 = tscope.decls_start + @as(u32, @intCast(local_idx));
                    const doc_comment = if (!lazy_docs)
                        try Workspace.extractDocComment(arena, ttree, ttree.firstToken(decl.node))
                    else
                        null;

                    const fmt_name = try common.formatZigIdent(arena, decl.name);
                    const needs_quoting = !std.mem.eql(u8, fmt_name, decl.name);
                    var insert_text: ?[]const u8 = null;
                    var insert_fmt: ?u8 = null;
                    if (opts.enable_snippets and decl.kind == .function) {
                        if (try formatFnCallSnippet(arena, ttree, decl, is_value_recv)) |snip| {
                            insert_text = snip;
                            insert_fmt = 2;
                        }
                    }
                    const text_edit: ?Transport.TextEdit = if (ctx.is_quoted_ident or needs_quoting) .{
                        .range = quotedDotReplaceRange(doc, dot_off, offset, ctx.is_quoted_ident),
                        .newText = insert_text orelse fmt_name,
                    } else null;
                    const filter_text: ?[]const u8 = if (ctx.is_quoted_ident and !needs_quoting)
                        try arena.print("@\"{s}\"", .{decl.name})
                    else
                        null;

                    try items.append(arena, .{
                        .label = fmt_name,
                        .kind = if (decl.kind == .function and is_value_recv) .method else declKindToCompletionKind(decl.kind),
                        .detail = try common.formatDeclSignature(arena, ttree, decl),
                        .documentation = if (doc_comment) |dc| .{ .value = dc } else null,
                        .sortText = try arena.print("0_{s}", .{decl.name}),
                        .filterText = filter_text,
                        .insertText = if (text_edit == null) insert_text else null,
                        .insertTextFormat = insert_fmt,
                        .textEdit = text_edit,
                        .data = if (lazy_docs) .{
                            .docId = @backingInt(target.doc_id),
                            .declIndex = global_decl_idx,
                            .docRevision = tdoc.revision,
                        } else null,
                    });
                }
            }

            // Append postfix completions (`expr.try`, `.orelse`, `.catch`, `.if`, `.while`, `.switch`, `.&`, `.*`, `.?`)
            // ranked `2_...` below real members (`0_...`), strictly gated on `enable_snippets` and a real receiver span!
            if (opts.enable_snippets and !ctx.is_quoted_ident) {
                if (recv_span) |rspan| {
                    try appendPostfixCompletions(arena, doc, rspan, offset, ctx.prefix, &items);
                }
            }
            // Never fall through to contextual enum tags or lexical scope when `.` follows a dot receiver!
            if (maybe_target != null or recv_span != null or items.items.len > 0) {
                return .{ .items = items.items };
            }
        }

        // Contextual enum / tagged-union / Zig decl literal / `std.meta.FieldEnum` / `std.meta.DeclEnum`
        // `.tag` / `.decl` / `.fn(...)` completion (pruning already-covered `switch` cases!).
        if (try ws.resolveExpectedEnumTarget(doc_id, dot_off)) |enum_target| {
            const maybe_sw = try ws.resolveSwitchContext(doc_id, dot_off);
            const in_switch_pattern = if (maybe_sw) |sw| sw.in_case_pattern else false;
            const tdoc = ws.getDoc(enum_target.doc_id);
            const ttree = try ws.ensureAst(enum_target.doc_id);
            const tidx = try ws.ensureIndex(enum_target.doc_id);
            const tscope = tidx.scopes[@backingInt(enum_target.scope)];
            const decls = tidx.decls[tscope.decls_start..][0..tscope.decls_len];
            const lazy_docs = decls.len > 16;
            const is_cross_file = enum_target.doc_id != doc_id;

            for (decls, 0..) |decl, local_idx| {
                const is_value_decl_lit = (decl.kind == .constant or decl.kind == .variable or
                    (decl.kind == .function and !isInstanceMethod(ttree, tidx, tdoc, enum_target.scope, decl))) and
                    (!is_cross_file or decl.is_pub);
                const include = switch (enum_target.kind) {
                    .enum_or_union => (decl.kind == .enum_field or decl.kind == .container_field) or
                        (!in_switch_pattern and is_value_decl_lit),
                    .container_decl => !in_switch_pattern and is_value_decl_lit,
                    .field_enum => decl.kind == .container_field,
                    .decl_enum => decl.kind != .container_field and
                        decl.kind != .enum_field and
                        decl.kind != .test_block and
                        (!is_cross_file or decl.is_pub),
                };
                if (!include) continue;
                if (maybe_sw) |sw| {
                    if (sw.in_case_pattern and sw.isTagCovered(decl.name)) continue;
                }
                if (ctx.prefix.len > 0 and !matchesPrefixCI(decl.name, ctx.prefix)) continue;
                if (seen.contains(decl.name)) continue;
                try seen.put(arena, decl.name, {});

                const is_enum_tag = switch (enum_target.kind) {
                    .enum_or_union => decl.kind == .enum_field or decl.kind == .container_field,
                    .field_enum, .decl_enum => true,
                    .container_decl => false,
                };
                const comp_kind: Transport.CompletionItemKind = if (is_enum_tag)
                    .enum_member
                else
                    declKindToCompletionKind(decl.kind);
                const rank: u8 = if (enum_target.kind == .enum_or_union and !is_enum_tag) '1' else '0';

                const fmt_name = try common.formatZigIdent(arena, decl.name);
                const needs_quoting = !std.mem.eql(u8, fmt_name, decl.name);
                var insert_text: ?[]const u8 = null;
                var insert_fmt: ?u8 = null;
                if (opts.enable_snippets and !is_enum_tag and decl.kind == .function) {
                    if (try formatFnCallSnippet(arena, ttree, decl, false)) |snip| {
                        insert_text = snip;
                        insert_fmt = 2;
                    }
                }
                const text_edit: ?Transport.TextEdit = if (ctx.is_quoted_ident or needs_quoting) .{
                    .range = quotedDotReplaceRange(doc, dot_off, offset, ctx.is_quoted_ident),
                    .newText = insert_text orelse fmt_name,
                } else null;
                const filter_text: ?[]const u8 = if (ctx.is_quoted_ident and !needs_quoting)
                    try arena.print("@\"{s}\"", .{decl.name})
                else
                    null;

                const global_decl_idx: u32 = tscope.decls_start + @as(u32, @intCast(local_idx));
                const doc_comment = if (!lazy_docs)
                    try Workspace.extractDocComment(arena, ttree, ttree.firstToken(decl.node))
                else
                    null;
                try items.append(arena, .{
                    .label = fmt_name,
                    .kind = comp_kind,
                    .detail = try common.formatDeclSignature(arena, ttree, decl),
                    .documentation = if (doc_comment) |dc| .{ .value = dc } else null,
                    .sortText = try arena.print("{c}_{s}", .{ rank, decl.name }),
                    .filterText = filter_text,
                    .insertText = if (text_edit == null) insert_text else null,
                    .insertTextFormat = insert_fmt,
                    .textEdit = text_edit,
                    .data = if (lazy_docs) .{
                        .docId = @backingInt(enum_target.doc_id),
                        .declIndex = global_decl_idx,
                        .docRevision = tdoc.revision,
                    } else null,
                });
            }
            return .{ .items = items.items };
        }
    }

    // Context 3: Lexical scope identifiers (ranked: locals -> container/root -> primitives -> keywords).
    const scope = Workspace.findScopeAt(index, offset);
    var cur: ?Workspace.ScopeIndex = scope;
    while (cur) |sidx| {
        const s = index.scopes[@backingInt(sidx)];
        const rank: u8 = switch (s.kind) {
            .function, .block, .test_decl => '1',
            else => '2',
        };
        const decls = index.decls[s.decls_start..][0..s.decls_len];
        for (decls, 0..) |decl, local_idx| {
            if (decl.kind == .test_block or decl.kind == .container_field or decl.kind == .enum_field) continue;
            if (ctx.prefix.len > 0 and !matchesPrefixCI(decl.name, ctx.prefix)) continue;
            if (seen.contains(decl.name)) continue;
            try seen.put(arena, decl.name, {});

            const global_decl_idx: u32 = s.decls_start + @as(u32, @intCast(local_idx));
            const fmt_ident = try common.formatZigIdent(arena, decl.name);
            const needs_quote = !std.mem.eql(u8, fmt_ident, decl.name);
            var insert_text: ?[]const u8 = null;
            var insert_fmt: ?u8 = null;
            var lex_edit: ?Transport.TextEdit = null;
            if (opts.enable_snippets and decl.kind == .function) {
                if (try formatFnCallSnippet(arena, tree, decl, false)) |snip| {
                    insert_text = snip;
                    insert_fmt = 2;
                }
            }
            if (ctx.is_quoted_ident or needs_quote) {
                const q_start: u32 = if (ctx.is_quoted_ident)
                    offset - @as(u32, @intCast(ctx.prefix.len)) - 2
                else
                    offset - @as(u32, @intCast(ctx.prefix.len));
                const q_end: u32 = if (ctx.is_quoted_ident and offset < doc.source.len and doc.source[offset] == '"')
                    offset + 1
                else
                    offset;
                lex_edit = .{
                    .range = doc.byteRange(q_start, q_end),
                    .newText = insert_text orelse fmt_ident,
                };
                if (lex_edit != null) insert_text = null;
            }

            try items.append(arena, .{
                .label = decl.name,
                .kind = declKindToCompletionKind(decl.kind),
                .detail = try common.formatDeclSignature(arena, tree, decl),
                .sortText = try arena.print("{c}_{s}", .{ rank, decl.name }),
                .filterText = decl.name,
                .insertText = insert_text,
                .insertTextFormat = insert_fmt,
                .textEdit = lex_edit,
                .data = .{
                    .docId = @backingInt(doc_id),
                    .declIndex = global_decl_idx,
                    .docRevision = doc.revision,
                },
            });
        }
        cur = s.parent.unwrap();
    }

    if (tree.mode == .zon) return .{ .items = items.items };

    // Context 3.5: Unimported workspace & named-module auto-import completions (with `additionalTextEdits`).
    if (ctx.prefix.len >= 2 and !ctx.is_quoted_ident) {
        try collectAutoImportCompletions(arena, ws, doc, doc_id, tree, ctx.prefix, &items, &seen);
    }

    const primitives = [_][]const u8{
        "anytype", "anyopaque", "anyerror", "anyframe",     "noreturn",       "type", "void",
        "bool",    "usize",     "isize",    "u8",           "u16",            "u32",  "u64",
        "u128",    "i8",        "i16",      "i32",          "i64",            "i128", "f16",
        "f32",     "f64",       "f128",     "comptime_int", "comptime_float",
    };
    for (primitives) |prim| {
        if (ctx.prefix.len > 0 and !matchesPrefixCI(prim, ctx.prefix)) continue;
        if (seen.contains(prim)) continue;
        try seen.put(arena, prim, {});
        try items.append(arena, .{
            .label = prim,
            .kind = .keyword,
            .detail = "primitive type",
            .sortText = try arena.print("3_{s}", .{prim}),
        });
    }

    // Source keywords directly from `std.zig.Token.keywords` (Zig 0.17 lexer SSOT) + literal keywords.
    for (std.zig.Token.keywords.keys()) |kw| {
        if (ctx.prefix.len > 0 and !matchesPrefixCI(kw, ctx.prefix)) continue;
        if (seen.contains(kw)) continue;
        try seen.put(arena, kw, {});
        try items.append(arena, .{
            .label = kw,
            .kind = .keyword,
            .sortText = try arena.print("4_{s}", .{kw}),
        });
    }
    for ([_][]const u8{ "undefined", "null", "true", "false" }) |lit| {
        if (ctx.prefix.len > 0 and !matchesPrefixCI(lit, ctx.prefix)) continue;
        if (seen.contains(lit)) continue;
        try seen.put(arena, lit, {});
        try items.append(arena, .{
            .label = lit,
            .kind = .keyword,
            .sortText = try arena.print("4_{s}", .{lit}),
        });
    }

    return .{ .items = items.items };
}

/// Returns true if `decl` is an instance method on container `tscope` (i.e. its first parameter
/// accepts `Self` / `@This()` / the owning container type / `anytype` named `self` or `_`).
fn isInstanceMethod(
    ttree: *const Ast,
    tidx: *const Workspace.DocumentIndex,
    tdoc: *const Workspace.Document,
    tscope: Workspace.ScopeIndex,
    decl: Workspace.Decl,
) bool {
    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = Workspace.declFnProto(ttree, decl, &pbuf) orelse return false;
    var it = proto.iterate(ttree);
    const first_param = it.next() orelse return false;

    const param_name: ?[]const u8 = if (first_param.name_token) |nt| ttree.tokenSlice(nt) else null;

    // `anytype` receiver (e.g. `self: anytype`, `_: anytype` on generic mixins/scopes).
    if (first_param.type_expr == null and first_param.anytype_ellipsis3 != null) {
        if (param_name) |pn| {
            return std.mem.eql(u8, pn, "self") or std.mem.eql(u8, pn, "_");
        }
        return false;
    }

    const raw_te = first_param.type_expr orelse return false;
    // Unwrap single-item pointer (`*T`, `*const T`, `*align(N) T`, etc.) — slices/multi-ptrs are not receivers.
    const te = if (ttree.fullPtrType(raw_te)) |pt|
        (if (pt.size == .one) pt.ast.child_type else return false)
    else
        raw_te;

    switch (ttree.nodeTag(te)) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            return std.mem.eql(u8, ttree.tokenSlice(ttree.nodeMainToken(te)), "@This");
        },
        .identifier => {
            const type_ident = ttree.tokenSlice(ttree.nodeMainToken(te));
            // 1. Matches the container's owning declaration name (e.g. `UserRepository`, `Session`, `Response`).
            if (ownerDeclNameForScope(tidx, tscope)) |owner_name| {
                if (std.mem.eql(u8, type_ident, owner_name)) return true;
            }
            // 2. Matches a `const Self = @This();` (or any `@This()` alias) inside `tscope`.
            if (Workspace.lookupMember(tidx, tscope, type_ident)) |alias_idx| {
                const ad = tidx.decls[@backingInt(alias_idx)];
                if (ad.kind == .constant) {
                    if (ad.init_node.unwrap()) |init_n| {
                        switch (ttree.nodeTag(init_n)) {
                            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                                if (std.mem.eql(u8, ttree.tokenSlice(ttree.nodeMainToken(init_n)), "@This")) return true;
                            },
                            else => {},
                        }
                    }
                }
            }
            // 3. File-as-struct (`tscope == .root`, e.g. `Allocator.zig`, `Io.zig`, `Workspace.zig`).
            if (tscope == .root) {
                const base = std.Io.Dir.path.basename(tdoc.path);
                if (std.mem.endsWith(u8, base, ".zig")) {
                    const stem = base[0 .. base.len - ".zig".len];
                    if (std.mem.eql(u8, type_ident, stem)) return true;
                }
            }
            // 4. Conventional `"Self"` or explicit `self: <non-primitive>` receiver alias.
            if (std.mem.eql(u8, type_ident, "Self")) return true;
            if (param_name) |pn| {
                if (std.mem.eql(u8, pn, "self") and !std.zig.primitives.isPrimitive(type_ident)) {
                    // Guard against static helper taking an unrelated type named `self` unless in file-root.
                    if (tscope == .root) return true;
                }
            }
            return false;
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            // Generic struct method taking `self: *Box(T)` where enclosing fn is `fn Box(...) type`.
            var cbuf: [1]Ast.Node.Index = undefined;
            const call = ttree.fullCall(&cbuf, te) orelse return false;
            const ctok = ttree.lastToken(call.ast.fn_expr);
            if (ttree.tokenTag(ctok) != .identifier) return false;
            const cname = ttree.tokenSlice(ctok);
            var cur: ?Workspace.ScopeIndex = tidx.scopes[@backingInt(tscope)].parent.unwrap();
            while (cur) |sidx| {
                if (tidx.scopes[@backingInt(sidx)].kind == .function) {
                    if (ownerDeclNameForScope(tidx, sidx)) |fn_name| {
                        if (std.mem.eql(u8, cname, fn_name)) return true;
                    }
                    break;
                }
                cur = tidx.scopes[@backingInt(sidx)].parent.unwrap();
            }
            return false;
        },
        else => return false,
    }
}

fn ownerDeclNameForScope(index: *const Workspace.DocumentIndex, target_scope: Workspace.ScopeIndex) ?[]const u8 {
    const parent = index.scopes[@backingInt(target_scope)].parent.unwrap() orelse return null;
    const ps = index.scopes[@backingInt(parent)];
    for (index.decls[ps.decls_start..][0..ps.decls_len]) |d| {
        if (d.body_scope.unwrap() == target_scope) return d.name;
    }
    return null;
}

fn appendPostfixCompletions(
    arena: Allocator,
    doc: *const Workspace.Document,
    recv_span: Workspace.ByteSpan,
    cursor_offset: u32,
    prefix: []const u8,
    items: *std.ArrayList(Transport.CompletionItem),
) !void {
    if (recv_span.end <= recv_span.start or recv_span.end > doc.source.len or cursor_offset < recv_span.end) return;
    const expr = doc.source[recv_span.start..recv_span.end];
    const replace_range = doc.byteRange(recv_span.start, cursor_offset);

    const PostfixSpec = struct {
        label: []const u8,
        detail: []const u8,
    };
    const specs = [_]PostfixSpec{
        .{ .label = "try", .detail = "try expr" },
        .{ .label = "orelse", .detail = "expr orelse ..." },
        .{ .label = "catch", .detail = "expr catch |err| ..." },
        .{ .label = "if", .detail = "if (expr) |v| { ... }" },
        .{ .label = "while", .detail = "while (expr) |v| { ... }" },
        .{ .label = "switch", .detail = "switch (expr) { ... }" },
        .{ .label = "&", .detail = "&expr" },
        .{ .label = "*", .detail = "expr.*" },
        .{ .label = "?", .detail = "expr.?" },
    };

    const escaped_expr = try escapeSnippetText(arena, expr);

    for (specs) |sp| {
        if (prefix.len > 0 and !matchesPrefixCI(sp.label, prefix)) continue;
        const new_text: []const u8 = if (std.mem.eql(u8, sp.label, "try"))
            try arena.print("try {s}$0", .{escaped_expr})
        else if (std.mem.eql(u8, sp.label, "orelse"))
            try arena.print("{s} orelse ${{1:unreachable}}$0", .{escaped_expr})
        else if (std.mem.eql(u8, sp.label, "catch"))
            try arena.print("{s} catch |${{1:err}}| ${{2:return err}}$0", .{escaped_expr})
        else if (std.mem.eql(u8, sp.label, "if"))
            try arena.print("if ({s}) |${{1:v}}| {{\n    $0\n}}", .{escaped_expr})
        else if (std.mem.eql(u8, sp.label, "while"))
            try arena.print("while ({s}) |${{1:v}}| {{\n    $0\n}}", .{escaped_expr})
        else if (std.mem.eql(u8, sp.label, "switch"))
            try arena.print("switch ({s}) {{\n    $0\n}}", .{escaped_expr})
        else if (std.mem.eql(u8, sp.label, "&"))
            try arena.print("&{s}$0", .{escaped_expr})
        else if (std.mem.eql(u8, sp.label, "*"))
            try arena.print("{s}.*$0", .{escaped_expr})
        else
            try arena.print("{s}.?$0", .{escaped_expr});

        try items.append(arena, .{
            .label = sp.label,
            .kind = .snippet,
            .detail = sp.detail,
            .sortText = try arena.print("2_{s}", .{sp.label}),
            .filterText = sp.label,
            .insertTextFormat = 2,
            .textEdit = .{
                .range = replace_range,
                .newText = new_text,
            },
        });
    }
}

fn escapeSnippetText(arena: Allocator, raw: []const u8) ![]const u8 {
    var needs_escape = false;
    for (raw) |c| {
        if (c == '\\' or c == '$' or c == '}') {
            needs_escape = true;
            break;
        }
    }
    if (!needs_escape) return raw;
    var out: std.ArrayList(u8) = .empty;
    for (raw) |c| {
        if (c == '\\' or c == '$' or c == '}') {
            try out.append(arena, '\\');
        }
        try out.append(arena, c);
    }
    return out.items;
}

fn formatBuiltinSnippet(arena: Allocator, bname: []const u8, param_count: ?u8) ![]const u8 {
    const count = param_count orelse 1;
    if (count == 0) return try arena.print("{s}()$0", .{bname});
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, bname);
    try out.append(arena, '(');
    for (0..@min(count, 16)) |i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, try arena.print("${d}", .{i + 1}));
    }
    try out.appendSlice(arena, ")$0");
    return out.items;
}

fn formatFnCallSnippet(
    arena: Allocator,
    tree: *const Ast,
    decl: Workspace.Decl,
    skip_receiver: bool,
) !?[]const u8 {
    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = Workspace.declFnProto(tree, decl, &pbuf) orelse return null;

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, try escapeSnippetText(arena, try common.formatZigIdent(arena, decl.name)));
    try out.append(arena, '(');

    var it = proto.iterate(tree);
    var p_idx: usize = 0;
    var tabstop: usize = 1;
    while (it.next()) |param| {
        if (p_idx == 0 and skip_receiver) {
            p_idx += 1;
            continue;
        }
        if (tabstop > 1) try out.appendSlice(arena, ", ");
        if (param.name_token) |nt| {
            const escaped_param = try escapeSnippetText(arena, tree.tokenSlice(nt));
            try out.appendSlice(arena, try arena.print("${{{d}:{s}}}", .{ tabstop, escaped_param }));
        } else {
            try out.appendSlice(arena, try arena.print("${d}", .{tabstop}));
        }
        tabstop += 1;
        p_idx += 1;
    }
    try out.appendSlice(arena, ")$0");
    return out.items;
}

fn scanImportCompletionPrefix(source: []const u8, raw_offset: u32) ?[]const u8 {
    const off: usize = @min(raw_offset, source.len);
    // Find the start of the current line so we never scan across lines.
    const line_start = if (std.mem.findScalarLast(u8, source[0..off], '\n')) |nl| nl + 1 else 0;
    const line_before = source[line_start..off];

    // Look for opening `"` of the string containing cursor.
    const quote_pos = std.mem.findScalarLast(u8, line_before, '"') orelse return null;
    // If there is a closing `"` or `)` between quote and cursor, we're not inside the string.
    const prefix = line_before[quote_pos + 1 ..];
    if (std.mem.findAny(u8, prefix, "\")") != null) return null;

    // Verify `@import(` immediately precedes the opening quote (ignoring spaces/tabs).
    const before_quote = std.mem.trimEnd(u8, line_before[0..quote_pos], " \t");
    if (!std.mem.endsWith(u8, before_quote, "(")) return null;
    const before_paren = std.mem.trimEnd(u8, before_quote[0 .. before_quote.len - 1], " \t");
    if (!std.mem.endsWith(u8, before_paren, "@import")) return null;
    return prefix;
}

fn collectImportCompletions(
    arena: Allocator,
    ws: *const Workspace,
    doc_id: Workspace.DocId,
    prefix: []const u8,
    replace_range: Transport.Range,
    items: *std.ArrayList(Transport.CompletionItem),
    seen: *std.StringHashMapUnmanaged(void),
) !void {
    const candidates = try ws.listImportCandidates(arena, doc_id, prefix);
    for (candidates) |cand| {
        if (seen.contains(cand.label)) continue;
        try seen.put(arena, cand.label, {});
        const kind: Transport.CompletionItemKind = switch (cand.kind) {
            .scoped_module, .named_module, .stdlib => .module,
            .sibling_file => .file,
            .sibling_dir => .folder,
        };
        const rank: u8 = switch (cand.kind) {
            .scoped_module, .named_module, .stdlib => '0',
            .sibling_file => '1',
            .sibling_dir => '2',
        };
        try items.append(arena, .{
            .label = cand.label,
            .kind = kind,
            .detail = cand.detail,
            .sortText = try arena.print("{c}_{s}", .{ rank, cand.label }),
            .textEdit = .{
                .range = replace_range,
                .newText = cand.label,
            },
        });
    }
}

/// Returns true when `offset` sits inside a line comment (`//`, `///`, `//!`) or inside a string/char literal.
fn isCursorInCommentOrString(doc: *const Workspace.Document, tree: *const Ast, raw_offset: u32) bool {
    const off: usize = @min(raw_offset, doc.source.len);
    const pos = doc.line_index.byteOffsetToPosition(doc.source, @intCast(off));
    const line_slice = doc.lineSlice(pos.line);
    const line_start = doc.line_index.line_starts[pos.line];
    const col_bytes = @min(off -| line_start, line_slice.len);

    // Quick line-level lexer state scan handles both incomplete strings (`"abc|`) and comments (`// foo|`).
    var i: usize = 0;
    var in_str = false;
    var in_char = false;
    var in_quoted_ident = false;
    var escaped = false;
    while (i < col_bytes) : (i += 1) {
        const c = line_slice[i];
        if (in_str) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        if (in_char) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '\'') {
                in_char = false;
            }
            continue;
        }
        if (in_quoted_ident) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_quoted_ident = false;
            }
            continue;
        }
        if (c == '/' and i + 1 < col_bytes and line_slice[i + 1] == '/') return true;
        if (c == '\\' and i + 1 < col_bytes and line_slice[i + 1] == '\\') return true;
        if (c == '@' and i + 1 < col_bytes and line_slice[i + 1] == '"') {
            in_quoted_ident = true;
            i += 1;
            continue;
        }
        if (c == '"') {
            in_str = true;
        } else if (c == '\'') {
            in_char = true;
        }
    }
    if (in_str or in_char) return true;

    // Also check AST token for multiline string literals.
    if (Workspace.findTokenAtOffset(tree, @intCast(off))) |tok| {
        const tag = tree.tokenTag(tok);
        if (tag == .multiline_string_literal_line or tag == .doc_comment or tag == .container_doc_comment) {
            const start = tree.tokenStart(tok);
            const end = start + @as(u32, @intCast(tree.tokenSlice(tok).len));
            if (off > start and off <= end) return true;
        }
    }
    return false;
}

const CompletionContext = struct {
    prefix: []const u8,
    is_builtin: bool = false,
    is_quoted_ident: bool = false,
    dot_offset: ?u32 = null,
};

fn quotedDotReplaceRange(
    doc: *const Workspace.Document,
    dot_off: u32,
    offset: u32,
    is_quoted_ident: bool,
) Transport.Range {
    const replace_end: u32 = if (is_quoted_ident and offset < doc.source.len and doc.source[offset] == '"')
        offset + 1
    else
        offset;
    return doc.byteRange(dot_off + 1, replace_end);
}

fn scanCompletionContext(source: []const u8, raw_offset: u32) CompletionContext {
    const off: usize = @min(raw_offset, source.len);
    // Support single-char postfix symbols after `.` (`expr.&`, `expr.*`, `expr.?`).
    if (off >= 2 and source[off - 2] == '.' and (source[off - 1] == '&' or source[off - 1] == '*' or source[off - 1] == '?')) {
        if (!(off >= 3 and source[off - 3] == '.')) {
            return .{
                .prefix = source[off - 1 .. off],
                .dot_offset = @intCast(off - 2),
            };
        }
    }
    var start = off;
    while (start > 0 and common.isIdentChar(source[start - 1])) {
        start -= 1;
    }
    // Quoted identifier after `.` (`info.@"|`, `info.@"st|`, `info != .@"st|`).
    if (start >= 2 and source[start - 1] == '"' and source[start - 2] == '@') {
        const qstart = start - 2;
        if (qstart > 0 and source[qstart - 1] == '.' and !(qstart >= 2 and source[qstart - 2] == '.')) {
            return .{
                .prefix = source[start..off],
                .is_quoted_ident = true,
                .dot_offset = @intCast(qstart - 1),
            };
        }
        return .{
            .prefix = source[start..off],
            .is_quoted_ident = true,
        };
    }
    if (start > 0 and source[start - 1] == '@') {
        // `.@|` immediately after a single dot begins a quoted identifier (`.@"..."`), never a `@builtin`.
        if (start == off and start >= 2 and source[start - 2] == '.' and !(start >= 3 and source[start - 3] == '.')) {
            return .{
                .prefix = "",
                .is_quoted_ident = true,
                .dot_offset = @intCast(start - 2),
            };
        }
        return .{
            .prefix = source[start - 1 .. off],
            .is_builtin = true,
        };
    }
    if (start > 0 and source[start - 1] == '.') {
        // Ignore range operators `..` and `...`
        if (start >= 2 and source[start - 2] == '.') {
            return .{ .prefix = source[start..off] };
        }
        return .{
            .prefix = source[start..off],
            .dot_offset = @intCast(start - 1),
        };
    }
    return .{
        .prefix = source[start..off],
    };
}

fn matchesPrefixCI(candidate: []const u8, prefix: []const u8) bool {
    if (prefix.len > candidate.len) return false;
    return std.ascii.eqlIgnoreCase(candidate[0..prefix.len], prefix);
}

fn declKindToCompletionKind(kind: Workspace.DeclKind) Transport.CompletionItemKind {
    return switch (kind) {
        .function => .function,
        .constant => .constant,
        .variable, .parameter, .capture => .variable,
        .container_field => .field,
        .enum_field => .enum_member,
        .type_struct, .type_opaque => .@"struct",
        .type_enum => .@"enum",
        .type_union => .interface,
        .import_alias => .module,
        .test_block => .event,
    };
}

fn collectAutoImportCompletions(
    arena: Allocator,
    ws: *Workspace,
    doc: *const Workspace.Document,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    prefix: []const u8,
    items: *std.ArrayList(Transport.CompletionItem),
    seen: *std.StringHashMapUnmanaged(void),
) !void {
    const ins_pos = common.findTopImportInsertPos(doc, tree);
    const nl = if (std.mem.find(u8, doc.source, "\r\n") != null) "\r\n" else "\n";
    const prefix_nl = if (ins_pos.line >= doc.line_index.lineCount() and doc.source.len > 0 and doc.source[doc.source.len - 1] != '\n') nl else "";

    var emitted: usize = 0;
    const max_auto_imports: usize = 16;

    // 1. Named / std / builtin modules matching `prefix` (e.g. `std`, `builtin`, BSP modules).
    const mod_cands = try ws.listImportCandidates(arena, doc_id, prefix);
    for (mod_cands) |mc| {
        if (emitted >= max_auto_imports) return;
        if (mc.kind != .scoped_module and mc.kind != .named_module and mc.kind != .stdlib) continue;
        if (!common.isValidZigIdent(mc.label) or std.mem.startsWith(u8, mc.label, "@\"")) continue;
        if (seen.contains(mc.label)) continue;
        try seen.put(arena, mc.label, {});

        const add_edits = try arena.alloc(Transport.TextEdit, 1);
        add_edits[0] = .{
            .range = .{ .start = ins_pos, .end = ins_pos },
            .newText = try arena.print("{s}const {s} = @import(\"{s}\");{s}", .{ prefix_nl, mc.label, mc.label, nl }),
        };
        try items.append(arena, .{
            .label = mc.label,
            .kind = .module,
            .detail = try arena.print("auto-import @import(\"{s}\")", .{mc.label}),
            .sortText = try arena.print("3_{s}", .{mc.label}),
            .additionalTextEdits = add_edits,
        });
        emitted += 1;
    }

    // 2. Loaded workspace `.zig` files (file-as-struct stem or top-level `pub` declarations).
    const doc_count = ws.docCount();
    var cold_budget: usize = 8;
    for (0..doc_count) |di| {
        if (emitted >= max_auto_imports) return;
        const other = ws.getDoc(ws.docIdAt(di));
        if (other.id == doc_id or other.is_deleted or ws.isStdLibDoc(other.id)) continue;
        if (!std.mem.endsWith(u8, other.path, ".zig")) continue;

        const base = std.Io.Dir.path.basename(other.path);
        const stem = base[0 .. base.len - ".zig".len];

        if (matchesPrefixCI(stem, prefix) and common.isValidZigIdent(stem) and !std.mem.startsWith(u8, stem, "@\"") and !seen.contains(stem)) {
            if (try ws.bestImportSpecifierForTarget(arena, doc_id, other.id)) |spec| {
                try seen.put(arena, stem, {});
                const add_edits = try arena.alloc(Transport.TextEdit, 1);
                add_edits[0] = .{
                    .range = .{ .start = ins_pos, .end = ins_pos },
                    .newText = try arena.print("{s}const {s} = @import(\"{s}\");{s}", .{ prefix_nl, stem, spec, nl }),
                };
                try items.append(arena, .{
                    .label = stem,
                    .kind = .module,
                    .detail = try arena.print("auto-import from \"{s}\"", .{spec}),
                    .sortText = try arena.print("3_{s}", .{stem}),
                    .additionalTextEdits = add_edits,
                });
                emitted += 1;
            }
        }

        if (other.index == null) {
            if (cold_budget == 0) continue;
            cold_budget -= 1;
        }
        const oidx = try ws.ensureIndex(other.id);
        for (oidx.scopeDecls(.root)) |od| {
            if (emitted >= max_auto_imports) return;
            if (!od.is_pub or od.kind == .test_block or od.kind == .container_field or od.kind == .enum_field) continue;
            if (!matchesPrefixCI(od.name, prefix) or !common.isValidZigIdent(od.name) or std.mem.startsWith(u8, od.name, "@\"")) continue;
            if (seen.contains(od.name)) continue;

            const spec = (try ws.bestImportSpecifierForTarget(arena, doc_id, other.id)) orelse break;
            try seen.put(arena, od.name, {});
            const add_edits = try arena.alloc(Transport.TextEdit, 1);
            add_edits[0] = .{
                .range = .{ .start = ins_pos, .end = ins_pos },
                .newText = try arena.print("{s}const {s} = @import(\"{s}\").{s};{s}", .{ prefix_nl, od.name, spec, od.name, nl }),
            };
            try items.append(arena, .{
                .label = od.name,
                .kind = declKindToCompletionKind(od.kind),
                .detail = try arena.print("auto-import from \"{s}\"", .{spec}),
                .sortText = try arena.print("3_{s}", .{od.name}),
                .additionalTextEdits = add_edits,
            });
            emitted += 1;
        }
    }
}
