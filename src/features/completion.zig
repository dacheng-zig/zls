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
    const dc = (try Workspace.extractDeclDocComment(arena, tree, decl)) orelse return null;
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
            const decls = tidx.scopeDecls(sctx.container.scope);
            const has_leading_dot = ctx.dot_offset != null;

            for (decls, 0..) |decl, local_idx| {
                if (decl.kind != .container_field) continue;
                if (sctx.isFieldAssigned(decl.name)) continue;
                if (ctx.prefix.len > 0 and !std.ascii.startsWithIgnoreCase(decl.name, ctx.prefix)) continue;
                if (seen.contains(decl.name)) continue;
                try seen.put(arena, decl.name, {});

                const is_required = decl.init_node == .none;
                const rank: u8 = if (is_required) '0' else '1';
                const global_decl_idx: u32 = tscope.decls_start + @as(u32, @intCast(local_idx));
                const doc_comment = if (decls.len <= 16)
                    try Workspace.extractDeclDocComment(arena, ttree, decl)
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
                            if (sw.in_case_pattern and sw.isTagCovered(e.name)) continue;
                            try appendErrorCompletionItem(arena, ws, &items, &seen, ctx.prefix, e.name, e.symbol, '0');
                        }
                        return .{ .items = items.items };
                    }
                }
                if (try ws.resolveErrorSetForReturn(doc_id, dot_off)) |eset| {
                    for (eset.entries()) |e| {
                        try appendErrorCompletionItem(arena, ws, &items, &seen, ctx.prefix, e.name, e.symbol, '0');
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
                            for (tidx.scopeDecls(et.scope), 0..) |ed, off| {
                                const sym: Workspace.SymbolRef = .{
                                    .doc_id = et.doc_id,
                                    .decl_index = @fromBackingInt(tsc.decls_start + @as(u32, @intCast(off))),
                                };
                                try appendErrorCompletionItem(arena, ws, &items, &seen, ctx.prefix, ed.name, sym, '0');
                            }
                        }
                    }
                }
                if (items.items.len == 0) {
                    for (index.scopes, 0..) |sc, si| {
                        if (sc.kind != .error_set) continue;
                        const sidx: Workspace.ScopeIndex = @fromBackingInt(@as(u32, @intCast(si)));
                        for (index.scopeDecls(sidx), 0..) |ed, off| {
                            const sym: Workspace.SymbolRef = .{
                                .doc_id = doc_id,
                                .decl_index = @fromBackingInt(sc.decls_start + @as(u32, @intCast(off))),
                            };
                            try appendErrorCompletionItem(arena, ws, &items, &seen, ctx.prefix, ed.name, sym, '1');
                        }
                    }
                }
                return .{ .items = items.items };
            }

            const recv_span = Workspace.findDotReceiverSpan(tree, dot_tok);
            const recv_info = try ws.classifyDotReceiver(doc_id, dot_tok);
            if (recv_info.target) |target| {
                const tdoc = ws.getDoc(target.doc_id);
                const ttree = try ws.ensureAst(target.doc_id);
                const tidx = try ws.ensureIndex(target.doc_id);
                const tscope = tidx.scopes[@backingInt(target.scope)];
                const decls = tidx.scopeDecls(target.scope);
                const lazy_docs = decls.len > 16;
                const is_cross_file = target.doc_id != doc_id;
                const is_zon = ttree.mode == .zon;
                const is_value_recv = recv_info.kind == .value or is_zon;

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
                    if (ctx.prefix.len > 0 and !std.ascii.startsWithIgnoreCase(decl.name, ctx.prefix)) continue;
                    if (seen.contains(decl.name)) continue;
                    try seen.put(arena, decl.name, {});

                    try appendDotDeclCompletionItem(
                        arena,
                        &items,
                        doc,
                        ctx,
                        dot_off,
                        offset,
                        opts,
                        target.doc_id,
                        tdoc,
                        ttree,
                        decl,
                        tscope.decls_start + @as(u32, @intCast(local_idx)),
                        if (decl.kind == .function and is_value_recv) .method else declKindToCompletionKind(decl.kind),
                        '0',
                        true,
                        is_value_recv,
                        lazy_docs,
                    );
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
            if (recv_info.target != null or recv_span != null or items.items.len > 0) {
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
            const decls = tidx.scopeDecls(enum_target.scope);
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
                if (ctx.prefix.len > 0 and !std.ascii.startsWithIgnoreCase(decl.name, ctx.prefix)) continue;
                if (seen.contains(decl.name)) continue;
                try seen.put(arena, decl.name, {});

                const is_enum_tag = switch (enum_target.kind) {
                    .enum_or_union => decl.kind == .enum_field or decl.kind == .container_field,
                    .field_enum, .decl_enum => true,
                    .container_decl => false,
                };
                try appendDotDeclCompletionItem(
                    arena,
                    &items,
                    doc,
                    ctx,
                    dot_off,
                    offset,
                    opts,
                    enum_target.doc_id,
                    tdoc,
                    ttree,
                    decl,
                    tscope.decls_start + @as(u32, @intCast(local_idx)),
                    if (is_enum_tag) .enum_member else declKindToCompletionKind(decl.kind),
                    if (enum_target.kind == .enum_or_union and !is_enum_tag) '1' else '0',
                    !is_enum_tag,
                    false,
                    lazy_docs,
                );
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
        const decls = index.scopeDecls(sidx);
        for (decls, 0..) |decl, local_idx| {
            if (decl.kind == .test_block or decl.kind == .container_field or decl.kind == .enum_field) continue;
            if (ctx.prefix.len > 0 and !std.ascii.startsWithIgnoreCase(decl.name, ctx.prefix)) continue;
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
        if (ctx.prefix.len > 0 and !std.ascii.startsWithIgnoreCase(prim, ctx.prefix)) continue;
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
        if (ctx.prefix.len > 0 and !std.ascii.startsWithIgnoreCase(kw, ctx.prefix)) continue;
        if (seen.contains(kw)) continue;
        try seen.put(arena, kw, {});
        try items.append(arena, .{
            .label = kw,
            .kind = .keyword,
            .sortText = try arena.print("4_{s}", .{kw}),
        });
    }
    for ([_][]const u8{ "undefined", "null", "true", "false" }) |lit| {
        if (ctx.prefix.len > 0 and !std.ascii.startsWithIgnoreCase(lit, ctx.prefix)) continue;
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
            if (Workspace.findDeclOwningScope(tidx, tscope)) |oidx| {
                if (std.mem.eql(u8, type_ident, tidx.decls[@backingInt(oidx)].name)) return true;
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
                    if (Workspace.findDeclOwningScope(tidx, sidx)) |oidx| {
                        if (std.mem.eql(u8, cname, tidx.decls[@backingInt(oidx)].name)) return true;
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

fn appendDotDeclCompletionItem(
    arena: Allocator,
    items: *std.ArrayList(Transport.CompletionItem),
    doc: *const Workspace.Document,
    ctx: CompletionContext,
    dot_off: u32,
    offset: u32,
    opts: FeatureOptions,
    target_doc_id: Workspace.DocId,
    tdoc: *const Workspace.Document,
    ttree: *const Ast,
    decl: Workspace.Decl,
    global_decl_idx: u32,
    comp_kind: Transport.CompletionItemKind,
    rank: u8,
    allow_fn_snippet: bool,
    skip_fn_receiver: bool,
    lazy_docs: bool,
) !void {
    const doc_comment = if (!lazy_docs)
        try Workspace.extractDeclDocComment(arena, ttree, decl)
    else
        null;
    const fmt_name = try common.formatZigIdent(arena, decl.name);
    const needs_quoting = !std.mem.eql(u8, fmt_name, decl.name);
    var insert_text: ?[]const u8 = null;
    var insert_fmt: ?u8 = null;
    if (opts.enable_snippets and allow_fn_snippet and decl.kind == .function) {
        if (try formatFnCallSnippet(arena, ttree, decl, skip_fn_receiver)) |snip| {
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
        .kind = comp_kind,
        .detail = try common.formatDeclSignature(arena, ttree, decl),
        .documentation = if (doc_comment) |dc| .{ .value = dc } else null,
        .sortText = try arena.print("{c}_{s}", .{ rank, decl.name }),
        .filterText = filter_text,
        .insertText = if (text_edit == null) insert_text else null,
        .insertTextFormat = insert_fmt,
        .textEdit = text_edit,
        .data = if (lazy_docs) .{
            .docId = @backingInt(target_doc_id),
            .declIndex = global_decl_idx,
            .docRevision = tdoc.revision,
        } else null,
    });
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
        if (prefix.len > 0 and !std.ascii.startsWithIgnoreCase(sp.label, prefix)) continue;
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

fn appendErrorCompletionItem(
    arena: Allocator,
    ws: *Workspace,
    items: *std.ArrayList(Transport.CompletionItem),
    seen: *std.StringHashMapUnmanaged(void),
    prefix: []const u8,
    ename: []const u8,
    maybe_sym: ?Workspace.SymbolRef,
    rank: u8,
) !void {
    if (prefix.len > 0 and !std.ascii.startsWithIgnoreCase(ename, prefix)) return;
    if (seen.contains(ename)) return;
    try seen.put(arena, ename, {});

    var detail: []const u8 = "error";
    var doc_comment: ?[]u8 = null;
    if (maybe_sym) |sym| {
        const stree = try ws.ensureAst(sym.doc_id);
        const sidx = try ws.ensureIndex(sym.doc_id);
        const sdecl = sidx.decls[@backingInt(sym.decl_index)];
        doc_comment = try Workspace.extractDeclDocComment(arena, stree, sdecl);
        if (Workspace.findDeclOwningScope(sidx, sdecl.scope)) |owner_idx| {
            detail = sidx.decls[@backingInt(owner_idx)].name;
        }
    }

    const fmt_name = try common.formatZigIdent(arena, ename);
    try items.append(arena, .{
        .label = fmt_name,
        .kind = .enum_member,
        .detail = detail,
        .documentation = if (doc_comment) |dc| .{ .value = dc } else null,
        .sortText = try arena.print("{c}_{s}", .{ rank, ename }),
    });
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
        if (!common.isPlainZigIdent(mc.label)) continue;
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
    for (try common.collectWorkspaceAutoImports(arena, ws, doc_id, prefix, false, max_auto_imports)) |m| {
        if (emitted >= max_auto_imports) break;
        if (seen.contains(m.name)) continue;
        try seen.put(arena, m.name, {});
        const add_edits = try arena.alloc(Transport.TextEdit, 1);
        add_edits[0] = .{
            .range = .{ .start = ins_pos, .end = ins_pos },
            .newText = if (m.decl_kind == null)
                try arena.print("{s}const {s} = @import(\"{s}\");{s}", .{ prefix_nl, m.name, m.specifier, nl })
            else
                try arena.print("{s}const {s} = @import(\"{s}\").{s};{s}", .{ prefix_nl, m.name, m.specifier, m.name, nl }),
        };
        try items.append(arena, .{
            .label = m.name,
            .kind = if (m.decl_kind) |dk| declKindToCompletionKind(dk) else .module,
            .detail = try arena.print("auto-import from \"{s}\"", .{m.specifier}),
            .sortText = try arena.print("3_{s}", .{m.name}),
            .additionalTextEdits = add_edits,
        });
        emitted += 1;
    }
}

test "features.completion: cursor-marker completion and OOM resilience" {
    const test_util = @import("../test_util.zig");
    const gpa = std.testing.allocator;

    const fx = try test_util.parseCursor(gpa,
        \\pub const Widget = struct {
        \\    width: u32,
        \\    pub fn area(self: Widget) u32 { return self.width * self.width; }
        \\};
        \\pub fn use(w: Widget) void {
        \\    _ = w.<|>
        \\}
    , "<|>");
    defer fx.deinit(gpa);

    const OomCase = struct {
        source: []const u8,
        offset: u32,

        fn run(alloc: Allocator, source: []const u8, offset: u32) !void {
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            var ws = Workspace.init(alloc, null);
            defer ws.deinit();
            const id = try ws.openDocument("file:///tmp/comp_oom.zig", 1, source);
            const pos = ws.getDoc(id).line_index.byteOffsetToPosition(source, offset);
            const res = try completion(arena, &ws, id, pos, .{ .enable_snippets = true });
            var saw_width = false;
            var saw_area = false;
            for (res.items) |it| {
                if (std.mem.eql(u8, it.label, "width")) saw_width = true;
                if (std.mem.eql(u8, it.label, "area")) saw_area = true;
            }
            try std.testing.expect(saw_width and saw_area);
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, OomCase.run, .{ fx.source, fx.offset });
}

test "features.completion: auto-import additionalTextEdits, quoted struct-init field edit, and error.| fallback" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 1. Auto-import completion with `additionalTextEdits` placed after `//!` + `// Copyright` banner, before `///` doc comment!
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        _ = try ws.openDocument("file:///proj/src/math_helper.zig", 1,
            \\pub fn computeChecksum(data: []const u8) u32 {
            \\    return @intCast(data.len);
            \\}
            \\
        );
        const main_src =
            \\//! Main application module.
            \\// Copyright 2026 Demo Corp.
            \\
            \\/// Entry point doc comment (must stay attached to `run`!).
            \\pub fn run() u32 {
            \\    return computeCh
            \\}
            \\
        ;
        const main_id = try ws.openDocument("file:///proj/src/main.zig", 1, main_src);
        const main_doc = ws.getDoc(main_id);
        const cur_off: u32 = @intCast(std.mem.find(u8, main_src, "computeCh").? + "computeCh".len);
        const comp = try completion(arena, &ws, main_id, main_doc.line_index.byteOffsetToPosition(main_src, cur_off), .{});

        var auto_item: ?Transport.CompletionItem = null;
        for (comp.items) |it| {
            if (std.mem.eql(u8, it.label, "computeChecksum") and it.additionalTextEdits != null) {
                auto_item = it;
                break;
            }
        }
        try std.testing.expect(auto_item != null);
        try std.testing.expectEqualStrings("computeChecksum", auto_item.?.label);
        const imp_edit = auto_item.?.additionalTextEdits.?[0];
        // Inserted AFTER line 0 (`//!`) and line 1 (`// Copyright`), BEFORE line 3 (`/// Entry point`)!
        try std.testing.expect(imp_edit.range.start.line >= 2 and imp_edit.range.start.line <= 3);
        try std.testing.expectEqualStrings("const computeChecksum = @import(\"math_helper.zig\").computeChecksum;\n", imp_edit.newText);
    }

    // 2. Quoted struct-init field completion `.@"|` emits clean `textEdit` replacing `@"` without duplicating `.` or `@"`
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const src =
            \\pub const Spec = struct {
            \\    @"error": u32,
            \\    normal: u32 = 0,
            \\};
            \\pub fn make() Spec {
            \\    return .{ .@"err" };
            \\}
            \\
        ;
        const id = try ws.openDocument("file:///tmp/quoted_field_comp.zig", 1, src);
        const doc = ws.getDoc(id);
        const cur_off: u32 = @intCast(std.mem.find(u8, src, ".@\"err").? + ".@\"err".len);
        const comp = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, cur_off), .{ .enable_snippets = true });

        var err_item: ?Transport.CompletionItem = null;
        for (comp.items) |it| {
            if (std.mem.eql(u8, it.label, "error")) {
                err_item = it;
                break;
            }
        }
        try std.testing.expect(err_item != null);
        try std.testing.expect(err_item.?.textEdit != null);
        try std.testing.expectEqualStrings("@\"error\" = $1", err_item.?.textEdit.?.newText);
    }

    // 3. Quoted-identifier dot completion variants (`.@`, `.@"st`, `.@"st"`) and same-line `@"..."` lexer handling
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const base_decl = "pub const Info = union(enum) { @\"struct\": struct { field_names: u32, field_types: u32 } };\n";
        const q_cases = [_]struct { tail: []const u8, marker: []const u8, expect_rep: []const u8 }{
            .{ .tail = "fn f(i: Info) void { _ = i.@\n}\n", .marker = "i.@", .expect_rep = "@" },
            .{ .tail = "fn f(i: Info) void { _ = i.@\"st\n}\n", .marker = "i.@\"st", .expect_rep = "@\"st" },
            .{ .tail = "fn f(i: Info) void { _ = i.@\"st\"\n}\n", .marker = "i.@\"st", .expect_rep = "@\"st\"" },
            .{ .tail = "fn f(i: Info) void { if (i != .@\"st\n) {} }\n", .marker = "!= .@\"st", .expect_rep = "@\"st" },
        };
        for (q_cases, 0..) |qc, ci| {
            const qsrc = try arena.print("{s}{s}", .{ base_decl, qc.tail });
            const qid = try ws.openDocument(try arena.print("file:///tmp/q_{d}.zig", .{ci}), 1, qsrc);
            const qdoc = ws.getDoc(qid);
            const off: u32 = @intCast(std.mem.find(u8, qsrc, qc.marker).? + qc.marker.len);
            const list = try completion(arena, &ws, qid, qdoc.line_index.byteOffsetToPosition(qsrc, off), .{ .enable_snippets = true });
            var te: ?Transport.TextEdit = null;
            for (list.items) |it| {
                if (std.mem.eql(u8, it.label, "@\"struct\"")) te = it.textEdit;
            }
            try std.testing.expectEqualStrings("@\"struct\"", te.?.newText);
            const rs = qdoc.line_index.positionToByteOffset(qsrc, te.?.range.start);
            const re = qdoc.line_index.positionToByteOffset(qsrc, te.?.range.end);
            try std.testing.expectEqualStrings(qc.expect_rep, qsrc[rs..re]);
        }

        const line_src = try arena.print("{s}fn g(i: Info) void {{ _ = i.@\"struct\".field_names + i.@\"struct\".field_types; }}\n", .{base_decl});
        const lid = try ws.openDocument("file:///tmp/q_line.zig", 1, line_src);
        const ldoc = ws.getDoc(lid);
        const second_off: u32 = @intCast(std.mem.find(u8, line_src, ".field_types").? + 1);
        const lcomp = try completion(arena, &ws, lid, ldoc.line_index.byteOffsetToPosition(line_src, second_off), .{});
        try std.testing.expect(lcomp.items.len >= 2);
    }
}

test "features.completion: suppresses bare struct fields, .zon keywords, comments, and string literals" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    // 5. Completion Context 3 skips bare struct fields (while keeping visible sibling locals) & skips Zig keywords in `.zon`.
    const f_src = "pub const S = struct {\n    secret_field: u32,\n    pub fn m() void {\n        const sec_local: u32 = 1;\n        _ = sec_local;\n        sec\n    }\n};\n";
    const f_id = try ws.openDocument("file:///tmp/r5_fields.zig", 1, f_src);
    const f_comp = try completion(arena, &ws, f_id, .{ .line = 5, .character = 11 }, .{});
    var saw_sec_local = false;
    for (f_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "sec_local")) saw_sec_local = true;
        try std.testing.expect(!std.mem.eql(u8, it.label, "secret_field"));
    }
    try std.testing.expect(saw_sec_local);
    const zon_id = try ws.openDocument("file:///tmp/r5.zon", 1, ".{\n    .name = .foo,\n    co\n}\n");
    const zon_comp = try completion(arena, &ws, zon_id, .{ .line = 2, .character = 6 }, .{});
    for (zon_comp.items) |it| {
        try std.testing.expect(!std.mem.eql(u8, it.label, "const"));
    }

    {
        const ctx_src =
            \\pub fn demo() void {
            \\    // @"struct" con
            \\    const s = "hello @\"world\" ";
            \\    for (0..@as) |_| {}
            \\    _ = s;
            \\}
        ;
        const cid = try ws.openDocument("file:///tmp/comp_ctx_suppress.zig", 1, ctx_src);
        try std.testing.expectEqual(@as(usize, 0), (try completion(arena, &ws, cid, .{ .line = 1, .character = 19 }, .{})).items.len);
        try std.testing.expectEqual(@as(usize, 0), (try completion(arena, &ws, cid, .{ .line = 2, .character = 28 }, .{})).items.len);
        const as_comp = try completion(arena, &ws, cid, .{ .line = 3, .character = 15 }, .{});
        var saw_as = false;
        for (as_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "@as")) saw_as = true;
        }
        try std.testing.expect(saw_as);

        const bdoc = try ws.openDocument("file:///tmp/b.zig", 1, "const x = @ba");
        const bcomp = try completion(arena, &ws, bdoc, .{ .line = 0, .character = 13 }, .{});
        var saw_backing_int = false;
        for (bcomp.items) |it| {
            if (std.mem.eql(u8, it.label, "@backingInt")) saw_backing_int = true;
        }
        try std.testing.expect(saw_backing_int);

        const cdoc = try ws.openDocument("file:///tmp/c.zig", 1, "const y = @c");
        const ccomp = try completion(arena, &ws, cdoc, .{ .line = 0, .character = 12 }, .{});
        try std.testing.expect(ccomp.items.len > 0);
        for (ccomp.items) |it| {
            try std.testing.expect(!std.mem.eql(u8, it.label, "@cImport"));
        }
    }
}

test "features.completion: sortText ranking, @import (module graph, scoped edges, live sibling files), and contextual .enum_tag" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Local `total` sorts ahead of keyword `true`; `@import("` suggests `std` and module graph roots.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        _ = try ws.setBuildRootModuleGraph("/tmp", &.{}, &.{
            .{ .name = "my_mod", .root_source_path = "/tmp/my_mod.zig" },
        }, &.{});

        const src = "pub fn demo() i32 { var total: i32 = 1; return total; }\n";
        const id = try ws.openDocument("file:///tmp/comp_rank.zig", 1, src);
        const doc = ws.getDoc(id);
        const ret_off: u32 = @intCast(std.mem.find(u8, src, "return total").? + "return t".len);
        const ranked = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, ret_off), .{});
        var total_sort: ?[]const u8 = null;
        var true_sort: ?[]const u8 = null;
        for (ranked.items) |it| {
            if (std.mem.eql(u8, it.label, "total")) total_sort = it.sortText;
            if (std.mem.eql(u8, it.label, "true")) true_sort = it.sortText;
        }
        try std.testing.expect(total_sort != null and true_sort != null);
        try std.testing.expect(std.mem.order(u8, total_sort.?, true_sort.?) == .lt);

        const imp_doc = try ws.openDocument("file:///tmp/imp.zig", 1, "const m = @import(\"");
        const imp_comp = try completion(arena, &ws, imp_doc, .{ .line = 0, .character = 19 }, .{});
        var saw_std = false;
        var saw_my_mod = false;
        for (imp_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "std")) saw_std = true;
            if (std.mem.eql(u8, it.label, "my_mod")) saw_my_mod = true;
        }
        try std.testing.expect(saw_std and saw_my_mod);
    }

    // 2. File-scoped `@import("` edges isolate per package and never leak `build.zig`-only deps.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        _ = try ws.setBuildRootModuleGraph("/proj", &.{}, &.{}, &.{
            .{ .owner_root_path = "/proj/pkg_a/src/root.zig", .import_name = "build_options", .target_root_path = "/cache/pkg_a_opts.zig" },
            .{ .owner_root_path = "/proj/pkg_b/src/root.zig", .import_name = "build_options", .target_root_path = "/cache/pkg_b_opts.zig" },
            .{ .owner_root_path = "/proj/pkg_a/build.zig", .import_name = "build_dep_only", .target_root_path = "/deps/foo/build.zig" },
        });
        const sib_a = try ws.openDocument("file:///proj/pkg_a/src/foo.zig", 1, "const opts = @import(\"build_options\");\nconst x = @import(\"");
        try std.testing.expectEqualStrings("/cache/pkg_a_opts.zig", (try ws.resolveImportPath(arena, sib_a, "build_options", false)).?);

        const sib_comp = try completion(arena, &ws, sib_a, .{ .line = 1, .character = 19 }, .{});
        var saw_pkg_a_opts = false;
        var saw_leaked_build_dep = false;
        for (sib_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "build_options") and
                it.detail != null and std.mem.eql(u8, it.detail.?, "/cache/pkg_a_opts.zig"))
            {
                saw_pkg_a_opts = true;
            }
            if (std.mem.eql(u8, it.label, "build_dep_only")) saw_leaked_build_dep = true;
        }
        try std.testing.expect(saw_pkg_a_opts and !saw_leaked_build_dep);
    }

    // 3. Sibling `.zig` file discovery via `std.testing.io` & contextual `.enum_tag` completion.
    {
        var live_ws = Workspace.init(gpa, std.testing.io);
        defer live_ws.deinit();
        const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
        defer gpa.free(cwd);
        const fake_src_path = try std.Io.Dir.path.join(gpa, &.{ cwd, "src", "main.zig" });
        defer gpa.free(fake_src_path);
        const fake_uri = try Transport.pathToUri(gpa, fake_src_path);
        defer gpa.free(fake_uri);

        const sib_doc = try live_ws.openDocument(fake_uri, 1, "const T = @import(\"Trans");
        const sib_comp = try completion(arena, &live_ws, sib_doc, .{ .line = 0, .character = 24 }, .{});
        var saw_transport = false;
        for (sib_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "Transport.zig") and it.kind == .file) saw_transport = true;
        }
        try std.testing.expect(saw_transport);
    }
}

test "features.completion: struct fields, pruned switch/error-set, postfix, snippets, fn-ptr, and lazy resolve" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Struct literal `.field = $1` (required < defaulted, assigned omitted).
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const st_src =
            \\pub const ServerCfg = struct {
            \\    host: []const u8,
            \\    port: u16,
            \\    timeout_ms: u32 = 5000,
            \\};
            \\pub fn make() ServerCfg {
            \\    return .{ .host = "localhost", .
            \\}
        ;
        const id = try ws.openDocument("file:///tmp/comp_struct.zig", 1, st_src);
        const doc = ws.getDoc(id);
        const dot_off: u32 = @intCast(std.mem.find(u8, st_src, ", .").? + 3);
        const comp = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(st_src, dot_off), .{ .enable_snippets = true });
        var saw_host = false;
        var port_sort: ?[]const u8 = null;
        var timeout_sort: ?[]const u8 = null;
        var saw_port_snip = false;
        for (comp.items) |it| {
            if (std.mem.eql(u8, it.label, "host")) saw_host = true;
            if (std.mem.eql(u8, it.label, "port")) {
                port_sort = it.sortText;
                if (it.insertText != null and std.mem.eql(u8, it.insertText.?, "port = $1")) saw_port_snip = true;
            }
            if (std.mem.eql(u8, it.label, "timeout_ms")) timeout_sort = it.sortText;
        }
        try std.testing.expect(!saw_host and saw_port_snip);
        try std.testing.expect(port_sort != null and timeout_sort != null);
        try std.testing.expect(std.mem.order(u8, port_sort.?, timeout_sort.?) == .lt);
    }

    // 2. Pruned `switch` `.tag`, `return error.`, and pruned `switch (err)` `error.` completion.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const sw_src =
            \\pub const Msg = union(enum) { ping: void, data: []const u8, close: u16 };
            \\pub fn handle(m: Msg) void {
            \\    switch (m) {
            \\        .ping => {},
            \\        .
            \\    }
            \\}
        ;
        const sw_id = try ws.openDocument("file:///tmp/comp_sw.zig", 1, sw_src);
        const sw_doc = ws.getDoc(sw_id);
        const sw_dot: u32 = @intCast(std.mem.find(u8, sw_src, "        .\n").? + "        .".len);
        const sw_comp = try completion(arena, &ws, sw_id, sw_doc.line_index.byteOffsetToPosition(sw_src, sw_dot), .{});
        var saw_ping = false;
        var saw_data = false;
        var saw_close = false;
        for (sw_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "ping")) saw_ping = true;
            if (std.mem.eql(u8, it.label, "data")) saw_data = true;
            if (std.mem.eql(u8, it.label, "close")) saw_close = true;
        }
        try std.testing.expect(!saw_ping and saw_data and saw_close);

        const err_ret_src =
            \\pub const NetErr = error{ Timeout, Refused, Reset };
            \\pub fn dial() NetErr!void {
            \\    return error.
            \\}
        ;
        const err_ret_id = try ws.openDocument("file:///tmp/comp_err_ret.zig", 1, err_ret_src);
        const err_ret_doc = ws.getDoc(err_ret_id);
        const ret_off: u32 = @intCast(std.mem.find(u8, err_ret_src, "return error.").? + "return error.".len);
        const ret_comp = try completion(arena, &ws, err_ret_id, err_ret_doc.line_index.byteOffsetToPosition(err_ret_src, ret_off), .{});
        var saw_timeout = false;
        var saw_refused = false;
        for (ret_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "Timeout")) saw_timeout = true;
            if (std.mem.eql(u8, it.label, "Refused")) saw_refused = true;
        }
        try std.testing.expect(saw_timeout and saw_refused);

        const err_sw_src =
            \\pub const NetErr = error{
            \\    Timeout,
            \\    Refused,
            \\    /// Peer reset TCP stream.
            \\    Reset,
            \\};
            \\pub fn dial() NetErr!void { return error.Timeout; }
            \\pub fn handle() void {
            \\    dial() catch |err| switch (err) {
            \\        error.Timeout => {},
            \\        error.
            \\    };
            \\}
        ;
        const err_sw_id = try ws.openDocument("file:///tmp/comp_err_sw.zig", 1, err_sw_src);
        const err_sw_doc = ws.getDoc(err_sw_id);
        const sw_err_off: u32 = @intCast(std.mem.find(u8, err_sw_src, "        error.\n").? + "        error.".len);
        const sw_err_comp = try completion(arena, &ws, err_sw_id, err_sw_doc.line_index.byteOffsetToPosition(err_sw_src, sw_err_off), .{});
        var saw_sw_timeout = false;
        var saw_sw_reset = false;
        for (sw_err_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "Timeout")) saw_sw_timeout = true;
            if (std.mem.eql(u8, it.label, "Reset")) {
                try std.testing.expectEqualStrings("NetErr", it.detail.?);
                try std.testing.expect(std.mem.find(u8, it.documentation.?.value, "Peer reset TCP stream.") != null);
                saw_sw_reset = true;
            }
        }
        try std.testing.expect(!saw_sw_timeout and saw_sw_reset);
    }

    // 3. Postfix (`.try`, `.if`), method snippet skipping `self`, fn-ptr no-parens, and lazy resolve + revision check.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const pf_src =
            \\pub const Box = struct {
            \\    on_tick: *const fn (i32) void,
            \\    pub fn add(self: Box, x: i32, y: i32) i32 { _ = self; return x + y; }
            \\};
            \\pub fn run(b: Box, opt: ?i32) void {
            \\    _ = b.
            \\    _ = opt.if
            \\}
        ;
        const pf_id = try ws.openDocument("file:///tmp/comp_pf.zig", 1, pf_src);
        const pf_doc = ws.getDoc(pf_id);
        const b_dot_off: u32 = @intCast(std.mem.find(u8, pf_src, "b.\n").? + 2);
        const b_comp = try completion(arena, &ws, pf_id, pf_doc.line_index.byteOffsetToPosition(pf_src, b_dot_off), .{ .enable_snippets = true });
        var saw_add_snip = false;
        var saw_try_postfix = false;
        var saw_on_tick = false;
        for (b_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "add") and it.insertText != null and std.mem.eql(u8, it.insertText.?, "add(${1:x}, ${2:y})$0")) saw_add_snip = true;
            if (std.mem.eql(u8, it.label, "try") and it.textEdit != null and std.mem.eql(u8, it.textEdit.?.newText, "try b$0")) saw_try_postfix = true;
            if (std.mem.eql(u8, it.label, "on_tick")) {
                saw_on_tick = true;
                try std.testing.expectEqual(@as(?[]const u8, null), it.insertText);
            }
        }
        try std.testing.expect(saw_add_snip and saw_try_postfix and saw_on_tick);

        const opt_if_off: u32 = @intCast(std.mem.find(u8, pf_src, "opt.if").? + "opt.if".len);
        const pf_if_comp = try completion(arena, &ws, pf_id, pf_doc.line_index.byteOffsetToPosition(pf_src, opt_if_off), .{ .enable_snippets = true });
        var saw_if_postfix = false;
        for (pf_if_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "if") and it.textEdit != null and std.mem.startsWith(u8, it.textEdit.?.newText, "if (opt) |${1:v}|")) saw_if_postfix = true;
        }
        try std.testing.expect(saw_if_postfix);

        const big_src =
            \\pub const Big = struct {
            \\    /// Documented field alpha.
            \\    f01: i32, f02: i32, f03: i32, f04: i32, f05: i32, f06: i32,
            \\    f07: i32, f08: i32, f09: i32, f10: i32, f11: i32, f12: i32,
            \\    f13: i32, f14: i32, f15: i32, f16: i32, f17: i32,
            \\};
            \\pub fn use(b: Big) void { _ = b. }
        ;
        const big_id = try ws.openDocument("file:///tmp/comp_big.zig", 1, big_src);
        const big_doc = ws.getDoc(big_id);
        const big_dot: u32 = @intCast(std.mem.find(u8, big_src, "b. }").? + 2);
        const big_comp = try completion(arena, &ws, big_id, big_doc.line_index.byteOffsetToPosition(big_src, big_dot), .{});
        var f01_data: ?Transport.CompletionResolveData = null;
        for (big_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "f01")) {
                try std.testing.expectEqual(@as(?Transport.MarkupContent, null), it.documentation);
                f01_data = it.data;
            }
        }
        try std.testing.expect(f01_data != null);
        const resolved_doc = (try completionItemResolve(arena, &ws, f01_data.?)).?;
        try std.testing.expect(std.mem.find(u8, resolved_doc.value, "Documented field alpha.") != null);
        _ = try ws.applyChanges("file:///tmp/comp_big.zig", 2, &.{.{ .text = "pub const Other = struct {};\n" }});
        try std.testing.expectEqual(@as(?Transport.MarkupContent, null), try completionItemResolve(arena, &ws, f01_data.?));
    }
}

test "features.completion: cross-file visibility, value-vs-type filtering, no lexical fallthrough, and FieldEnum/DeclEnum" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Cross-file `is_pub`, value-vs-type, lowercase generic type ctor, and no lexical fallthrough.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const lib_src =
            \\const hidden_import = @import("std");
            \\pub const Repo = struct {
            \\    const Self = @This();
            \\    pub const Tag = enum { a, b };
            \\    pool: u32,
            \\    pub fn init(pool: u32) Repo { return .{ .pool = pool }; }
            \\    pub fn find(self: *Repo, id: u64) u64 { _ = self; return id; }
            \\    fn secretHelper(self: *Repo) void { _ = self; }
            \\    fn privateStatic() void {}
            \\};
            \\pub fn model(comptime Schema: type) type {
            \\    return struct {
            \\        pub const Row = Schema;
            \\        pub fn get(id: u64) ?Schema { _ = id; return null; }
            \\        fn requirePk() void {}
            \\    };
            \\}
        ;
        _ = try ws.openDocument("file:///tmp/comp_lib.zig", 1, lib_src);

        const caller_src =
            \\const lib = @import("comp_lib.zig");
            \\const UserRec = struct { id: u64, email: []const u8 };
            \\const Users = lib.model(UserRec);
            \\pub fn demo(repo: *lib.Repo, local_var: u32) void {
            \\    _ = local_var;
            \\    _ = repo.
            \\    _ = lib.Repo.
            \\    _ = Users.
            \\    _ = unknown_xyz.zzz
            \\}
        ;
        const caller_id = try ws.openDocument("file:///tmp/comp_caller.zig", 1, caller_src);
        const caller_doc = ws.getDoc(caller_id);

        const repo_dot: u32 = @intCast(std.mem.find(u8, caller_src, "repo.\n").? + "repo.".len);
        const repo_comp = try completion(arena, &ws, caller_id, caller_doc.line_index.byteOffsetToPosition(caller_src, repo_dot), .{});
        var saw_pool = false;
        var saw_find = false;
        var saw_init = false;
        var saw_tag = false;
        var saw_secret = false;
        var saw_self = false;
        for (repo_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "pool")) saw_pool = true;
            if (std.mem.eql(u8, it.label, "find")) saw_find = true;
            if (std.mem.eql(u8, it.label, "init")) saw_init = true;
            if (std.mem.eql(u8, it.label, "Tag")) saw_tag = true;
            if (std.mem.eql(u8, it.label, "secretHelper")) saw_secret = true;
            if (std.mem.eql(u8, it.label, "Self")) saw_self = true;
        }
        try std.testing.expect(saw_pool and saw_find);
        try std.testing.expect(!saw_init and !saw_tag and !saw_secret and !saw_self);

        const type_dot: u32 = @intCast(std.mem.find(u8, caller_src, "lib.Repo.\n").? + "lib.Repo.".len);
        const type_comp = try completion(arena, &ws, caller_id, caller_doc.line_index.byteOffsetToPosition(caller_src, type_dot), .{});
        var t_saw_pool = false;
        var t_saw_init = false;
        var t_saw_tag = false;
        var t_saw_priv = false;
        for (type_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "pool")) t_saw_pool = true;
            if (std.mem.eql(u8, it.label, "init")) t_saw_init = true;
            if (std.mem.eql(u8, it.label, "Tag")) t_saw_tag = true;
            if (std.mem.eql(u8, it.label, "privateStatic") or std.mem.eql(u8, it.label, "Self")) t_saw_priv = true;
        }
        try std.testing.expect(t_saw_init and t_saw_tag and !t_saw_pool and !t_saw_priv);

        const users_dot: u32 = @intCast(std.mem.find(u8, caller_src, "Users.\n").? + "Users.".len);
        const users_comp = try completion(arena, &ws, caller_id, caller_doc.line_index.byteOffsetToPosition(caller_src, users_dot), .{});
        var u_saw_get = false;
        var u_saw_row = false;
        var u_saw_req_pk = false;
        for (users_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "get")) u_saw_get = true;
            if (std.mem.eql(u8, it.label, "Row")) u_saw_row = true;
            if (std.mem.eql(u8, it.label, "requirePk")) u_saw_req_pk = true;
        }
        try std.testing.expect(u_saw_get and u_saw_row and !u_saw_req_pk);

        const unk_off: u32 = @intCast(std.mem.find(u8, caller_src, "unknown_xyz.zzz").? + "unknown_xyz.zzz".len);
        const unk_pos = caller_doc.line_index.byteOffsetToPosition(caller_src, unk_off);
        try std.testing.expectEqual(@as(usize, 0), (try completion(arena, &ws, caller_id, unk_pos, .{ .enable_snippets = false })).items.len);
        try std.testing.expectEqual(@as(usize, 0), (try completion(arena, &ws, caller_id, unk_pos, .{ .enable_snippets = true })).items.len);
    }

    // 2. `std.meta.FieldEnum` & `std.meta.DeclEnum` contextual `.tag` completion.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const meta_src =
            \\const std = struct {
            \\    pub const meta = struct {
            \\        pub fn FieldEnum(comptime T: type) type { _ = T; return enum {}; }
            \\        pub fn DeclEnum(comptime T: type) type { _ = T; return enum {}; }
            \\    };
            \\};
            \\pub const UserRec = struct {
            \\    id: u64,
            \\    email: []const u8,
            \\    pub fn helper() void {}
            \\};
            \\pub fn Query(comptime Model: type) type {
            \\    return struct {
            \\        const Self = @This();
            \\        pub fn whereEq(self: Self, comptime field: std.meta.FieldEnum(Model)) Self { _ = field; return self; }
            \\        pub fn pickDecl(self: Self, comptime d: std.meta.DeclEnum(Model)) Self { _ = d; return self; }
            \\    };
            \\}
            \\pub fn run(q: Query(UserRec)) void {
            \\    _ = q.whereEq(.
            \\    _ = q.pickDecl(.
            \\}
        ;
        const meta_id = try ws.openDocument("file:///tmp/comp_field_enum.zig", 1, meta_src);
        const meta_doc = ws.getDoc(meta_id);

        const fe_off: u32 = @intCast(std.mem.find(u8, meta_src, "whereEq(.\n").? + "whereEq(.".len);
        const fe_comp = try completion(arena, &ws, meta_id, meta_doc.line_index.byteOffsetToPosition(meta_src, fe_off), .{});
        var fe_saw_id = false;
        var fe_saw_email = false;
        var fe_saw_helper = false;
        for (fe_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "id")) fe_saw_id = true;
            if (std.mem.eql(u8, it.label, "email")) fe_saw_email = true;
            if (std.mem.eql(u8, it.label, "helper")) fe_saw_helper = true;
        }
        try std.testing.expect(fe_saw_id and fe_saw_email and !fe_saw_helper);

        const de_off: u32 = @intCast(std.mem.find(u8, meta_src, "pickDecl(.\n").? + "pickDecl(.".len);
        const de_comp = try completion(arena, &ws, meta_id, meta_doc.line_index.byteOffsetToPosition(meta_src, de_off), .{});
        var de_saw_helper = false;
        var de_saw_id = false;
        for (de_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "helper")) de_saw_helper = true;
            if (std.mem.eql(u8, it.label, "id")) de_saw_id = true;
        }
        try std.testing.expect(de_saw_helper and !de_saw_id);

        // Decl-literal filtering: struct value arg `.` offers static decls (`auto`, `exact`), hides fields/methods;
        // enum value `.` includes static `defaultMode`, while `switch` pattern `.` excludes `defaultMode`.
        const dl_src =
            \\pub const Exec = struct {
            \\    count: usize,
            \\    pub const auto: Exec = .{ .count = 0 };
            \\    pub fn exact(n: usize) Exec { return .{ .count = n }; }
            \\    pub fn countVal(self: Exec) usize { return self.count; }
            \\};
            \\pub const Mode = enum {
            \\    fast,
            \\    pub fn defaultMode() Mode { return .fast; }
            \\};
            \\fn use(e: Exec) void { _ = e; }
            \\fn run(m: Mode) void {
            \\    use(.
            \\    const x: Mode = .
            \\    switch (m) {
            \\        .
            \\    }
            \\}
        ;
        const dl_id = try ws.openDocument("file:///tmp/comp_decl_lit.zig", 1, dl_src);
        const dl_doc = ws.getDoc(dl_id);
        const use_off: u32 = @intCast(std.mem.find(u8, dl_src, "use(.\n").? + "use(.".len);
        const use_comp = try completion(arena, &ws, dl_id, dl_doc.line_index.byteOffsetToPosition(dl_src, use_off), .{});
        var saw_auto = false;
        var saw_exact = false;
        var saw_bad_member = false;
        for (use_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "auto")) saw_auto = true;
            if (std.mem.eql(u8, it.label, "exact")) saw_exact = true;
            if (std.mem.eql(u8, it.label, "count") or std.mem.eql(u8, it.label, "countVal")) saw_bad_member = true;
        }
        try std.testing.expect(saw_auto and saw_exact and !saw_bad_member);

        const mv_off: u32 = @intCast(std.mem.find(u8, dl_src, "Mode = .\n").? + "Mode = .".len);
        const mv_comp = try completion(arena, &ws, dl_id, dl_doc.line_index.byteOffsetToPosition(dl_src, mv_off), .{});
        var mv_default = false;
        for (mv_comp.items) |it| {
            if (std.mem.eql(u8, it.label, "defaultMode")) mv_default = true;
        }
        try std.testing.expect(mv_default);

        const ms_off: u32 = @intCast(std.mem.find(u8, dl_src, "switch (m) {\n        .\n").? + "switch (m) {\n        .".len);
        const ms_comp = try completion(arena, &ws, dl_id, dl_doc.line_index.byteOffsetToPosition(dl_src, ms_off), .{});
        for (ms_comp.items) |it| {
            try std.testing.expect(!std.mem.eql(u8, it.label, "defaultMode"));
        }
    }
}
