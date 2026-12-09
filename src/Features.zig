//! Deep module: Pure LSP Feature Queries over `Workspace` and `BuildHost`.
//!
//! Every feature allocates its response payload into a request-scoped `arena`,
//! keeping memory lifetimes trivial and eliminating per-item teardown boilerplate.

const std = @import("std");
const Ast = std.zig.Ast;
const Zir = std.zig.Zir;
const Allocator = std.mem.Allocator;

const Transport = @import("Transport.zig");
const Workspace = @import("Workspace.zig");
const BuildHost = @import("BuildHost.zig");

const Features = @This();

pub const FeatureOptions = struct {
    enable_snippets: bool = false,
    inlay_hints_show_variable_type_hints: bool = true,
    inlay_hints_show_parameter_name: bool = true,
    inlay_hints_show_capture_types: bool = true,
};

// -----------------------------------------------------------------------------
// Diagnostics: AST Parse + Instant Zig 0.17 ZIR AstGen + BSP Compiler Errors
// -----------------------------------------------------------------------------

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
        const end_offset = @min(offset + 1, @as(u32, @intCast(doc.source.len)));
        try out.append(arena, .{
            .range = doc.byteRange(offset, end_offset),
            .severity = .@"error",
            .source = "zls.ast",
            .message = msg_buf.written(),
        });
    }

    // 2. Instant Zig 0.17 ZIR (AstGen) semantic lowering diagnostics (zero subprocess!).
    if (tree.errors.len == 0) {
        if (try ws.ensureZir(doc_id)) |zir| {
            if (zir.hasCompileErrors()) {
                const payload_index = zir.extra[@backingInt(Zir.ExtraIndex.compile_errors)];
                const header = zir.extraData(Zir.Inst.CompileErrors, payload_index);
                var cursor = header.end;
                for (0..header.data.items_len) |_| {
                    const item_res = zir.extraData(Zir.Inst.CompileErrors.Item, cursor);
                    cursor = item_res.end;
                    const item = item_res.data;
                    const msg = zir.nullTerminatedString(item.msg);

                    const range = if (item.node.unwrap()) |n|
                        doc.nodeRange(n)
                    else if (item.token.unwrap()) |tok|
                        doc.tokenRange(tok)
                    else
                        doc.byteRange(item.byte_offset, item.byte_offset + 1);

                    try out.append(arena, .{
                        .range = range,
                        .severity = .@"error",
                        .source = "zls.zir",
                        .message = try arena.dupe(u8, msg),
                    });
                }
            }
        }
    }

    // 3. Ground-truth compiler diagnostics from Zig 0.17 BSP `ErrorBundle` (exact spans + related notes).
    for (compiler_diags) |cd| {
        if (!std.mem.eql(u8, cd.file_path, doc.path)) continue;
        const start_pos: Transport.Position = .{ .line = cd.line, .character = cd.column };
        const end_pos: Transport.Position = if (cd.end_line > cd.line or (cd.end_line == cd.line and cd.end_column > cd.column))
            .{ .line = cd.end_line, .character = cd.end_column }
        else
            .{ .line = cd.line, .character = cd.column + 1 };

        var related: ?[]const Transport.DiagnosticRelatedInformation = null;
        if (cd.notes.len > 0) {
            var rel_list: std.ArrayList(Transport.DiagnosticRelatedInformation) = .empty;
            for (cd.notes) |note| {
                const note_uri = if (note.file_path) |np|
                    try Transport.pathToUri(arena, np)
                else
                    doc.uri;
                const n_start: Transport.Position = .{ .line = note.line, .character = note.column };
                const n_end: Transport.Position = if (note.end_line > note.line or (note.end_line == note.line and note.end_column > note.column))
                    .{ .line = note.end_line, .character = note.end_column }
                else
                    .{ .line = note.line, .character = note.column + 1 };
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

        try out.append(arena, .{
            .range = .{
                .start = start_pos,
                .end = end_pos,
            },
            .severity = cd.severity,
            .source = "zig.bsp",
            .message = try arena.dupe(u8, cd.message),
            .relatedInformation = related,
        });
    }

    return out.items;
}

// -----------------------------------------------------------------------------
// Hover
// -----------------------------------------------------------------------------

pub fn hover(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) !?Transport.Hover {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    // Check `@builtin` hover first.
    if (Workspace.findTokenAtOffset(tree, offset)) |tok| {
        if (tree.tokenTag(tok) == .builtin) {
            const name = tree.tokenSlice(tok);
            if (std.zig.BuiltinFn.list.get(name)) |info| {
                const md = try arena.print(
                    "```zig\n{s}\n```\n\nZig 0.17 builtin (`param_count`: {s})",
                    .{
                        name,
                        if (info.param_count) |c| try arena.print("{d}", .{c}) else "variadic",
                    },
                );
                return .{
                    .contents = .{ .value = md },
                    .range = doc.tokenRange(tok),
                };
            }
        }
    }

    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return null;
    switch (target) {
        .file_root => |target_doc_id| {
            const tdoc = ws.getDoc(target_doc_id);
            const md = try arena.print("```zig\n// module file\n\"{s}\"\n```", .{tdoc.path});
            return .{ .contents = .{ .value = md } };
        },
        .decl => |sym| {
            const tdoc = ws.getDoc(sym.doc_id);
            const ttree = try ws.ensureAst(sym.doc_id);
            const tidx = try ws.ensureIndex(sym.doc_id);
            const decl = tidx.decls[@backingInt(sym.decl_index)];

            const sig = try formatHoverSignature(arena, ttree, tidx, decl);
            const doc_comment = try Workspace.extractDocComment(arena, ttree, ttree.firstToken(decl.node));
            const resolved_ty = try ws.resolveDeclType(sym.doc_id, sym.decl_index, 0);
            const ty_note = resolved_ty.formatBrief(arena);

            var md: std.ArrayList(u8) = .empty;
            try md.appendSlice(arena, "```zig\n");
            try md.appendSlice(arena, sig);
            try md.appendSlice(arena, "\n```");
            if (ty_note) |note| {
                try md.appendSlice(arena, "\n\n*Resolved*: `");
                try md.appendSlice(arena, note);
                try md.appendSlice(arena, "`");
            }
            if (try ws.evalDeclComptimeValue(sym.doc_id, sym.decl_index)) |cval| {
                const val_str: ?[]const u8 = switch (cval) {
                    .int_val => |iv| try arena.print("{d}", .{iv}),
                    .bool_val => |bv| if (bv) "true" else "false",
                    .null_val => "null",
                    else => null,
                };
                if (val_str) |vs| {
                    try md.appendSlice(arena, "\n\n*Value*: `");
                    try md.appendSlice(arena, vs);
                    try md.appendSlice(arena, "`");
                }
            }
            if (doc_comment) |dc| {
                try md.appendSlice(arena, "\n\n---\n\n");
                try md.appendSlice(arena, dc);
            }
            _ = tdoc;

            const range = if (Workspace.findTokenAtOffset(tree, offset)) |t| doc.tokenRange(t) else null;
            return .{
                .contents = .{ .value = md.items },
                .range = range,
            };
        },
    }
}

fn formatHoverSignature(
    arena: Allocator,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    decl: Workspace.Decl,
) ![]const u8 {
    switch (decl.kind) {
        .type_struct, .type_enum, .type_union => {
            const bs = decl.body_scope.unwrap() orelse return try formatDeclSignature(arena, tree, decl);
            const s = index.scopes[@backingInt(bs)];
            const members = index.decls[s.decls_start..][0..s.decls_len];

            const kw: []const u8 = switch (decl.kind) {
                .type_struct => "struct",
                .type_enum => "enum",
                .type_union => "union",
                else => unreachable,
            };

            var preview_count: usize = 0;
            var total_fields: usize = 0;
            for (members) |m| {
                if (m.kind == .container_field or m.kind == .enum_field) total_fields += 1;
            }
            if (total_fields == 0) return try formatDeclSignature(arena, tree, decl);

            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(arena, try arena.print("{s}const {s} = {s} {{\n", .{
                if (decl.is_pub) "pub " else "",
                decl.name,
                kw,
            }));
            const max_preview: usize = 8;
            for (members) |m| {
                if (m.kind != .container_field and m.kind != .enum_field) continue;
                if (preview_count >= max_preview) break;
                const line = std.mem.trim(u8, tree.getNodeSource(m.node), " \t\r\n,");
                const one_line = if (std.mem.indexOfScalar(u8, line, '\n')) |nl|
                    std.mem.trimEnd(u8, line[0..nl], " \t")
                else
                    line;
                try out.appendSlice(arena, try arena.print("    {s},\n", .{one_line}));
                preview_count += 1;
            }
            if (total_fields > preview_count) {
                try out.appendSlice(arena, try arena.print("    // ... +{d} more\n", .{total_fields - preview_count}));
            }
            try out.appendSlice(arena, "}");
            return out.items;
        },
        else => return try formatDeclSignature(arena, tree, decl),
    }
}

fn formatDeclSignature(arena: Allocator, tree: *const Ast, decl: Workspace.Decl) ![]const u8 {
    switch (decl.kind) {
        .function => {
            const proto_node = if (tree.nodeTag(decl.node) == .fn_decl)
                tree.nodeData(decl.node).node_and_node[0]
            else
                decl.node;
            return try arena.dupe(u8, std.mem.trim(u8, tree.getNodeSource(proto_node), " \t\r\n"));
        },
        .type_struct => return try arena.print("{s}const {s} = struct {{ ... }}", .{ if (decl.is_pub) "pub " else "", decl.name }),
        .type_enum => return try arena.print("{s}const {s} = enum {{ ... }}", .{ if (decl.is_pub) "pub " else "", decl.name }),
        .type_union => return try arena.print("{s}const {s} = union {{ ... }}", .{ if (decl.is_pub) "pub " else "", decl.name }),
        .type_opaque => return try arena.print("{s}const {s} = opaque {{ ... }}", .{ if (decl.is_pub) "pub " else "", decl.name }),
        .parameter => {
            if (decl.type_node.unwrap()) |tn| {
                return try arena.print("{s}: {s}", .{ decl.name, std.mem.trim(u8, tree.getNodeSource(tn), " \t\r\n") });
            }
            return try arena.print("{s}: anytype", .{decl.name});
        },
        .capture => return try arena.print("|{s}|", .{decl.name}),
        else => {
            const raw = std.mem.trim(u8, tree.getNodeSource(decl.node), " \t\r\n");
            // Trim overly long multi-line initializers to keep hover crisp.
            if (std.mem.indexOfScalar(u8, raw, '\n')) |nl| {
                return try arena.print("{s} ...", .{std.mem.trimEnd(u8, raw[0..nl], " \t")});
            }
            return try arena.dupe(u8, raw);
        },
    }
}

// -----------------------------------------------------------------------------
// Go to Definition & Type Definition
// -----------------------------------------------------------------------------

pub fn definition(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) !?Transport.Location {
    _ = arena;
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return null;
    return try cursorTargetToLocation(ws, target);
}

pub fn typeDefinition(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) !?Transport.Location {
    _ = arena;
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    const target = (try ws.resolveTypeDefinitionAt(doc_id, offset)) orelse return null;
    return try cursorTargetToLocation(ws, target);
}

fn cursorTargetToLocation(ws: *Workspace, target: Workspace.CursorTarget) !Transport.Location {
    return switch (target) {
        .file_root => |target_doc_id| .{
            .uri = ws.getDoc(target_doc_id).uri,
            .range = .{
                .start = .{ .line = 0, .character = 0 },
                .end = .{ .line = 0, .character = 0 },
            },
        },
        .decl => |sym| blk: {
            const tdoc = ws.getDoc(sym.doc_id);
            _ = try ws.ensureAst(sym.doc_id);
            const tidx = try ws.ensureIndex(sym.doc_id);
            const decl = tidx.decls[@backingInt(sym.decl_index)];
            break :blk .{
                .uri = tdoc.uri,
                .range = tdoc.tokenRange(decl.name_token),
            };
        },
    };
}

// -----------------------------------------------------------------------------
// Context-Aware Completion (`@import`, Builtins, Dot Members, Scope, Keywords)
// -----------------------------------------------------------------------------

pub fn completion(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) !Transport.CompletionList {
    return try completionWithOptions(arena, ws, doc_id, pos, .{});
}

/// Lazy LSP 3.17 `completionItem/resolve` documentation lookup for large completion lists.
pub fn completionItemResolve(
    arena: Allocator,
    ws: *Workspace,
    doc_id_raw: u32,
    decl_index_raw: u32,
) !?Transport.MarkupContent {
    if (doc_id_raw >= ws.docs.items.len) return null;
    const doc_id: Workspace.DocId = @fromBackingInt(doc_id_raw);
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    if (decl_index_raw >= index.decls.len) return null;
    const decl = index.decls[decl_index_raw];
    const dc = (try Workspace.extractDocComment(arena, tree, tree.firstToken(decl.node))) orelse return null;
    return .{ .value = dc };
}

pub fn completionWithOptions(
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
        try collectImportCompletions(arena, ws, doc, imp_prefix, &items, &seen);
        return .{ .items = items.items };
    }

    // Detect prefix right before cursor (handles incomplete typing like `@ba`, `foo.b`, `foo.`).
    const ctx = scanCompletionContext(doc.source, offset);

    // Context 1: Zig 0.17 `@builtin` completion sourced directly from std.zig.BuiltinFn.list!
    if (ctx.is_builtin) {
        const keys = std.zig.BuiltinFn.list.keys();
        const vals = std.zig.BuiltinFn.list.values();
        for (keys, vals) |bname, binfo| {
            if (ctx.prefix.len == 0 or std.mem.startsWith(u8, bname, ctx.prefix)) {
                var insert_text: ?[]const u8 = null;
                var insert_fmt: ?u8 = null;
                if (opts.enable_snippets) {
                    insert_text = try formatBuiltinSnippet(arena, bname, binfo.param_count);
                    insert_fmt = 2;
                }
                try items.append(arena, .{
                    .label = bname,
                    .kind = .function,
                    .detail = "Zig 0.17 builtin",
                    .sortText = try arena.print("0_{s}", .{bname}),
                    .insertText = insert_text,
                    .insertTextFormat = insert_fmt,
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

                const ins_text: []const u8 = if (opts.enable_snippets)
                    (if (has_leading_dot)
                        try arena.print("{s} = $1", .{decl.name})
                    else
                        try arena.print(".{s} = $1", .{decl.name}))
                else
                    (if (has_leading_dot)
                        try arena.print("{s} = ", .{decl.name})
                    else
                        try arena.print(".{s} = ", .{decl.name}));

                try items.append(arena, .{
                    .label = if (has_leading_dot) decl.name else try arena.print(".{s}", .{decl.name}),
                    .kind = .field,
                    .detail = try formatDeclSignature(arena, ttree, decl),
                    .documentation = if (doc_comment) |dc| .{ .value = dc } else null,
                    .sortText = try arena.print("{c}_{s}", .{ rank, decl.name }),
                    .filterText = decl.name,
                    .insertText = ins_text,
                    .insertTextFormat = if (opts.enable_snippets) 2 else 1,
                    .data = if (decls.len > 16) .{
                        .docId = @backingInt(sctx.container.doc_id),
                        .declIndex = global_decl_idx,
                    } else null,
                });
            }
            if (items.items.len > 0) return .{ .items = items.items };
        }
    }

    // Context 2: Member access (`p.`) + postfix completions OR contextual `.enum_tag` completion after `.`.
    if (ctx.dot_offset) |dot_off| {
        if (Workspace.findTokenAtOffset(tree, dot_off)) |dot_tok| {
            const scope = Workspace.findScopeAt(index, dot_off);
            const maybe_target = try ws.resolveDotChainBeforeToken(doc_id, scope, dot_tok);
            if (maybe_target) |target| {
                const ttree = try ws.ensureAst(target.doc_id);
                const tidx = try ws.ensureIndex(target.doc_id);
                const tscope = tidx.scopes[@backingInt(target.scope)];
                const decls = tidx.decls[tscope.decls_start..][0..tscope.decls_len];
                const lazy_docs = decls.len > 16;

                var dummy_cache: DeclClassCache = .empty;
                const receiver = try classifyDotReceiver(arena, ws, doc_id, tree, index, dot_tok, &dummy_cache);
                const is_value_recv = receiver == .value;

                for (decls, 0..) |decl, local_idx| {
                    if (ctx.prefix.len > 0 and !matchesPrefixCI(decl.name, ctx.prefix)) continue;
                    if (seen.contains(decl.name)) continue;
                    try seen.put(arena, decl.name, {});

                    const global_decl_idx: u32 = tscope.decls_start + @as(u32, @intCast(local_idx));
                    const doc_comment = if (!lazy_docs)
                        try Workspace.extractDocComment(arena, ttree, ttree.firstToken(decl.node))
                    else
                        null;

                    var insert_text: ?[]const u8 = null;
                    var insert_fmt: ?u8 = null;
                    if (opts.enable_snippets and decl.kind == .function) {
                        if (try formatFnCallSnippet(arena, ttree, decl, is_value_recv)) |snip| {
                            insert_text = snip;
                            insert_fmt = 2;
                        }
                    }

                    try items.append(arena, .{
                        .label = decl.name,
                        .kind = if (decl.kind == .function and is_value_recv) .method else declKindToCompletionKind(decl.kind),
                        .detail = try formatDeclSignature(arena, ttree, decl),
                        .documentation = if (doc_comment) |dc| .{ .value = dc } else null,
                        .sortText = try arena.print("0_{s}", .{decl.name}),
                        .insertText = insert_text,
                        .insertTextFormat = insert_fmt,
                        .data = if (lazy_docs) .{
                            .docId = @backingInt(target.doc_id),
                            .declIndex = global_decl_idx,
                        } else null,
                    });
                }
            }

            // Append postfix completions (`expr.try`, `.orelse`, `.catch`, `.if`, `.while`, `.switch`, `.&`, `.*`, `.?`)
            // ranked `2_...` below real members (`0_...`), strictly gated on `enable_snippets` and a real receiver span!
            if (opts.enable_snippets) {
                if (Workspace.findDotReceiverSpan(tree, dot_tok)) |recv_span| {
                    try appendPostfixCompletions(arena, doc, recv_span, offset, ctx.prefix, &items);
                }
            }
            if (maybe_target != null or items.items.len > 0) {
                return .{ .items = items.items };
            }
        }

        // Contextual enum / tagged-union literal `.tag` completion (pruning already-covered `switch` cases!).
        if (try ws.resolveExpectedEnumContainer(doc_id, dot_off)) |enum_target| {
            const maybe_sw = try ws.resolveSwitchContext(doc_id, dot_off);
            const ttree = try ws.ensureAst(enum_target.doc_id);
            const tidx = try ws.ensureIndex(enum_target.doc_id);
            const tscope = tidx.scopes[@backingInt(enum_target.scope)];
            const decls = tidx.decls[tscope.decls_start..][0..tscope.decls_len];
            const lazy_docs = decls.len > 16;

            for (decls, 0..) |decl, local_idx| {
                if (decl.kind != .enum_field and decl.kind != .container_field) continue;
                if (maybe_sw) |sw| {
                    if (sw.in_case_pattern and sw.isTagCovered(decl.name)) continue;
                }
                if (ctx.prefix.len > 0 and !matchesPrefixCI(decl.name, ctx.prefix)) continue;
                if (seen.contains(decl.name)) continue;
                try seen.put(arena, decl.name, {});

                const global_decl_idx: u32 = tscope.decls_start + @as(u32, @intCast(local_idx));
                const doc_comment = if (!lazy_docs)
                    try Workspace.extractDocComment(arena, ttree, ttree.firstToken(decl.node))
                else
                    null;
                try items.append(arena, .{
                    .label = decl.name,
                    .kind = .enum_member,
                    .detail = try formatDeclSignature(arena, ttree, decl),
                    .documentation = if (doc_comment) |dc| .{ .value = dc } else null,
                    .sortText = try arena.print("0_{s}", .{decl.name}),
                    .data = if (lazy_docs) .{
                        .docId = @backingInt(enum_target.doc_id),
                        .declIndex = global_decl_idx,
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
            if (decl.kind == .test_block) continue;
            if (ctx.prefix.len > 0 and !matchesPrefixCI(decl.name, ctx.prefix)) continue;
            if (seen.contains(decl.name)) continue;
            try seen.put(arena, decl.name, {});

            const global_decl_idx: u32 = s.decls_start + @as(u32, @intCast(local_idx));
            var insert_text: ?[]const u8 = null;
            var insert_fmt: ?u8 = null;
            if (opts.enable_snippets and decl.kind == .function) {
                if (try formatFnCallSnippet(arena, tree, decl, false)) |snip| {
                    insert_text = snip;
                    insert_fmt = 2;
                }
            }

            try items.append(arena, .{
                .label = decl.name,
                .kind = declKindToCompletionKind(decl.kind),
                .detail = try formatDeclSignature(arena, tree, decl),
                .sortText = try arena.print("{c}_{s}", .{ rank, decl.name }),
                .insertText = insert_text,
                .insertTextFormat = insert_fmt,
                .data = .{
                    .docId = @backingInt(doc_id),
                    .declIndex = global_decl_idx,
                },
            });
        }
        cur = s.parent.unwrap();
    }

    const primitives = [_][]const u8{
        "anytype", "void", "bool", "usize", "isize",
        "u8",      "u16",  "u32",  "u64",   "i32",
        "i64",     "f32",  "f64",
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

    const keywords = [_][]const u8{
        "const",    "var",       "pub",    "fn",     "return",   "struct",
        "enum",     "union",     "opaque", "error",  "if",       "else",
        "while",    "for",       "switch", "break",  "continue", "defer",
        "errdefer", "try",       "catch",  "orelse", "comptime", "inline",
        "test",     "undefined", "null",   "true",   "false",
    };
    for (keywords) |kw| {
        if (ctx.prefix.len > 0 and !matchesPrefixCI(kw, ctx.prefix)) continue;
        if (seen.contains(kw)) continue;
        try seen.put(arena, kw, {});
        try items.append(arena, .{
            .label = kw,
            .kind = .keyword,
            .sortText = try arena.print("4_{s}", .{kw}),
        });
    }

    return .{ .items = items.items };
}

fn appendPostfixCompletions(
    arena: Allocator,
    doc: *const Workspace.Document,
    recv_span: Workspace.ByteSpan,
    cursor_offset: u32,
    prefix: []const u8,
    items: *std.ArrayList(Transport.CompletionItem),
) !void {
    if (recv_span.end <= recv_span.start or recv_span.end > doc.source.len) return;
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

    for (specs) |sp| {
        if (prefix.len > 0 and !matchesPrefixCI(sp.label, prefix)) continue;
        const new_text: []const u8 = if (std.mem.eql(u8, sp.label, "try"))
            try arena.print("try {s}$0", .{expr})
        else if (std.mem.eql(u8, sp.label, "orelse"))
            try arena.print("{s} orelse ${{1:unreachable}}$0", .{expr})
        else if (std.mem.eql(u8, sp.label, "catch"))
            try arena.print("{s} catch |${{1:err}}| ${{2:return err}}$0", .{expr})
        else if (std.mem.eql(u8, sp.label, "if"))
            try arena.print("if ({s}) |${{1:v}}| {{\n    $0\n}}", .{expr})
        else if (std.mem.eql(u8, sp.label, "while"))
            try arena.print("while ({s}) |${{1:v}}| {{\n    $0\n}}", .{expr})
        else if (std.mem.eql(u8, sp.label, "switch"))
            try arena.print("switch ({s}) {{\n    $0\n}}", .{expr})
        else if (std.mem.eql(u8, sp.label, "&"))
            try arena.print("&{s}$0", .{expr})
        else if (std.mem.eql(u8, sp.label, "*"))
            try arena.print("{s}.*$0", .{expr})
        else
            try arena.print("{s}.?$0", .{expr});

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

fn formatBuiltinSnippet(arena: Allocator, bname: []const u8, param_count: ?u8) ![]const u8 {
    const count = param_count orelse 1;
    if (count == 0) return try arena.print("{s}()$0", .{bname});
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, bname);
    try out.append(arena, '(');
    for (0..@min(count, 4)) |i| {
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
    const proto_node = if (tree.nodeTag(decl.node) == .fn_decl)
        tree.nodeData(decl.node).node_and_node[0]
    else
        decl.node;
    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&pbuf, proto_node) orelse return null;

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, decl.name);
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
            try out.appendSlice(arena, try arena.print("${{{d}:{s}}}", .{ tabstop, tree.tokenSlice(nt) }));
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
    const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..off], '\n')) |nl| nl + 1 else 0;
    const line_before = source[line_start..off];

    // Look for opening `"` of the string containing cursor.
    const quote_pos = std.mem.lastIndexOfScalar(u8, line_before, '"') orelse return null;
    // If there is a closing `"` or `)` between quote and cursor, we're not inside the string.
    const prefix = line_before[quote_pos + 1 ..];
    if (std.mem.indexOfAny(u8, prefix, "\")") != null) return null;

    // Verify `@import(` immediately precedes the opening quote (ignoring spaces/tabs).
    const before_quote = std.mem.trimEnd(u8, line_before[0..quote_pos], " \t");
    if (!std.mem.endsWith(u8, before_quote, "(")) return null;
    const before_paren = std.mem.trimEnd(u8, before_quote[0 .. before_quote.len - 1], " \t");
    if (!std.mem.endsWith(u8, before_paren, "@import")) return null;
    return prefix;
}

fn collectImportCompletions(
    arena: Allocator,
    ws: *Workspace,
    doc: *const Workspace.Document,
    prefix: []const u8,
    items: *std.ArrayList(Transport.CompletionItem),
    seen: *std.StringHashMapUnmanaged(void),
) !void {
    // 1. Standard modules (`std`, `builtin`) and BSP-discovered project modules.
    if (std.mem.indexOfScalar(u8, prefix, '/') == null) {
        const builtins = [_]struct { name: []const u8, detail: []const u8 }{
            .{ .name = "std", .detail = ws.std_dir orelse "Zig standard library" },
            .{ .name = "builtin", .detail = "Zig compiler target & build info" },
        };
        for (builtins) |b| {
            if (prefix.len == 0 or matchesPrefixCI(b.name, prefix)) {
                if (!seen.contains(b.name)) {
                    try seen.put(arena, b.name, {});
                    try items.append(arena, .{
                        .label = b.name,
                        .kind = .module,
                        .detail = b.detail,
                        .sortText = try arena.print("0_{s}", .{b.name}),
                    });
                }
            }
        }

        // Per-module scoped imports (e.g. `build.zig` deps and isolated packages) take priority.
        for (ws.scoped_imports.items) |edge| {
            if (prefix.len > 0 and !matchesPrefixCI(edge.import_name, prefix)) continue;
            if (seen.contains(edge.import_name)) continue;
            const resolved_target = findScopedImportTarget(ws, doc.path, edge.import_name) orelse continue;
            try seen.put(arena, edge.import_name, {});
            try items.append(arena, .{
                .label = edge.import_name,
                .kind = .module,
                .detail = resolved_target,
                .sortText = try arena.print("0_{s}", .{edge.import_name}),
            });
        }

        var mod_it = ws.module_roots.iterator();
        while (mod_it.next()) |entry| {
            const name = entry.key_ptr.*;
            if (prefix.len > 0 and !matchesPrefixCI(name, prefix)) continue;
            if (seen.contains(name)) continue;
            try seen.put(arena, name, {});
            try items.append(arena, .{
                .label = name,
                .kind = .module,
                .detail = entry.value_ptr.*,
                .sortText = try arena.print("0_{s}", .{name}),
            });
        }
    }

    // 2. Sibling `.zig` / `.zon` files & subdirectories in current file's folder.
    const io = ws.io orelse return;
    const base_dir = std.fs.path.dirname(doc.path) orelse return;
    const current_basename = std.fs.path.basename(doc.path);

    const slash_pos = std.mem.lastIndexOfScalar(u8, prefix, '/');
    const sub_dir_rel = if (slash_pos) |sp| prefix[0..sp] else "";
    const file_prefix = if (slash_pos) |sp| prefix[sp + 1 ..] else prefix;
    const label_dir_prefix = if (slash_pos) |sp| prefix[0 .. sp + 1] else "";

    const search_dir_path = if (sub_dir_rel.len > 0)
        try std.fs.path.resolve(arena, &.{ base_dir, sub_dir_rel })
    else
        base_dir;

    var dir = std.Io.Dir.openDirAbsolute(io, search_dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (sub_dir_rel.len == 0 and std.mem.eql(u8, entry.name, current_basename)) continue;

        if (entry.kind == .file) {
            if (!std.mem.endsWith(u8, entry.name, ".zig") and !std.mem.endsWith(u8, entry.name, ".zon")) continue;
            if (file_prefix.len > 0 and !matchesPrefixCI(entry.name, file_prefix)) continue;
            const label = try arena.print("{s}{s}", .{ label_dir_prefix, entry.name });
            if (seen.contains(label)) continue;
            try seen.put(arena, label, {});
            try items.append(arena, .{
                .label = label,
                .kind = .file,
                .detail = "relative Zig file",
                .sortText = try arena.print("1_{s}", .{label}),
            });
        } else if (entry.kind == .directory) {
            if (std.mem.eql(u8, entry.name, "zig-out") or std.mem.eql(u8, entry.name, ".zig-cache")) continue;
            if (file_prefix.len > 0 and !matchesPrefixCI(entry.name, file_prefix)) continue;
            const label = try arena.print("{s}{s}/", .{ label_dir_prefix, entry.name });
            if (seen.contains(label)) continue;
            try seen.put(arena, label, {});
            try items.append(arena, .{
                .label = label,
                .kind = .folder,
                .detail = "directory",
                .sortText = try arena.print("2_{s}", .{label}),
            });
        }
    }
}

// -----------------------------------------------------------------------------
// Signature Help
// -----------------------------------------------------------------------------

pub fn signatureHelp(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) !?Transport.SignatureHelp {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    // 1. Primary path: delegate call-site + method-receiver resolution to `Workspace`.
    if (try ws.resolveCallSiteAt(doc_id, offset)) |call_site| {
        if (try ws.getFnSignatureInfo(arena, call_site.callee, call_site.is_method_call)) |sig| {
            const ttree = try ws.ensureAst(sig.doc_id);
            const tidx = try ws.ensureIndex(sig.doc_id);
            const decl = tidx.decls[@backingInt(sig.decl_index)];
            const doc_comment = try Workspace.extractDocComment(arena, ttree, ttree.firstToken(decl.node));

            var params_list: std.ArrayList(Transport.ParameterInformation) = .empty;
            for (sig.params) |p| {
                const label = try formatParamInfo(arena, p);
                try params_list.append(arena, .{ .label = label });
            }

            var active_param: u32 = call_site.active_arg;
            if (sig.is_method_call) active_param += 1;

            const clamped_active: ?u32 = if (params_list.items.len == 0)
                null
            else if (active_param < params_list.items.len)
                active_param
            else
                @intCast(params_list.items.len - 1);

            const sigs = try arena.alloc(Transport.SignatureInformation, 1);
            sigs[0] = .{
                .label = sig.label,
                .documentation = if (doc_comment) |dc| .{ .value = dc } else null,
                .parameters = params_list.items,
                .activeParameter = clamped_active,
            };
            return .{
                .signatures = sigs,
                .activeSignature = 0,
                .activeParameter = clamped_active,
            };
        }
    }

    // 2. Fallback: `@builtin(...)` signature help directly from `std.zig.BuiltinFn.list`.
    const call_ctx = findEnclosingBuiltinCallContext(tree, offset) orelse return null;
    if (call_ctx.l_paren_tok == 0) return null;
    const callee_tok = call_ctx.l_paren_tok - 1;
    if (tree.tokenTag(callee_tok) != .builtin) return null;

    const bname = tree.tokenSlice(callee_tok);
    const info = std.zig.BuiltinFn.list.get(bname) orelse return null;
    const label = if (info.param_count) |c|
        try arena.print("{s}({d} params)", .{ bname, c })
    else
        try arena.print("{s}(...)", .{bname});
    const sigs = try arena.alloc(Transport.SignatureInformation, 1);
    sigs[0] = .{
        .label = label,
        .documentation = .{ .value = "Zig 0.17 compiler builtin" },
        .activeParameter = call_ctx.arg_index,
    };
    return .{
        .signatures = sigs,
        .activeSignature = 0,
        .activeParameter = call_ctx.arg_index,
    };
}

fn formatParamInfo(arena: Allocator, p: Workspace.ParamInfo) ![]const u8 {
    const prefix = if (p.is_comptime) "comptime " else "";
    if (p.name) |n| {
        if (p.type_text.len > 0) {
            return try arena.print("{s}{s}: {s}", .{ prefix, n, p.type_text });
        }
        return try arena.print("{s}{s}", .{ prefix, n });
    }
    return try arena.print("{s}{s}", .{ prefix, p.type_text });
}

const BuiltinCallContext = struct {
    l_paren_tok: Ast.TokenIndex,
    arg_index: u32,
};

fn findEnclosingBuiltinCallContext(tree: *const Ast, byte_offset: u32) ?BuiltinCallContext {
    const starts = tree.tokens.items(.start);
    if (starts.len == 0) return null;

    var lo: usize = 0;
    var hi: usize = starts.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (starts[mid] < byte_offset) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    if (lo == 0) return null;
    var tok: usize = lo - 1;

    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    var brace_depth: i32 = 0;
    var commas: u32 = 0;

    while (true) {
        const tag = tree.tokenTag(@intCast(tok));
        switch (tag) {
            .r_paren => paren_depth += 1,
            .l_paren => {
                if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
                    return .{
                        .l_paren_tok = @intCast(tok),
                        .arg_index = commas,
                    };
                }
                if (paren_depth > 0) paren_depth -= 1;
            },
            .r_bracket => bracket_depth += 1,
            .l_bracket => {
                if (bracket_depth > 0) bracket_depth -= 1 else return null;
            },
            .r_brace => brace_depth += 1,
            .l_brace => {
                if (brace_depth > 0) brace_depth -= 1 else return null;
            },
            .comma => {
                if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
                    commas += 1;
                }
            },
            .semicolon => {
                if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) return null;
            },
            else => {},
        }
        if (tok == 0) break;
        tok -= 1;
    }
    return null;
}

// -----------------------------------------------------------------------------
// Inlay Hints (Inferred Local Types, Capture Types, Concise Call Parameter Hints)
// -----------------------------------------------------------------------------

pub fn inlayHint(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    range: Transport.Range,
) ![]Transport.InlayHint {
    return try inlayHintWithOptions(arena, ws, doc_id, range, .{});
}

pub fn inlayHintWithOptions(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    range: Transport.Range,
    opts: FeatureOptions,
) ![]Transport.InlayHint {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    if (tree.mode != .zig) return &.{};
    const index = try ws.ensureIndex(doc_id);

    const start_byte = doc.line_index.positionToByteOffset(doc.source, range.start);
    const end_byte = doc.line_index.positionToByteOffset(doc.source, range.end);

    var out: std.ArrayList(Transport.InlayHint) = .empty;

    // 1. Inferred local `const`/`var` types + capture types (`|v|`, `|item|`).
    if (opts.inlay_hints_show_variable_type_hints or opts.inlay_hints_show_capture_types) {
        for (index.decls, 0..) |decl, di_usize| {
            if (std.mem.eql(u8, decl.name, "_")) continue;

            const is_capture = decl.kind == .capture;
            const is_local_var = (decl.kind == .constant or decl.kind == .variable);
            if (!is_capture and !is_local_var) continue;
            if (is_capture and !opts.inlay_hints_show_capture_types) continue;
            if (is_local_var and !opts.inlay_hints_show_variable_type_hints) continue;

            if (is_local_var) {
                if (decl.type_node != .none or decl.init_node == .none) continue;
                const scope_kind = index.scopes[@backingInt(decl.scope)].kind;
                if (scope_kind != .function and scope_kind != .block and scope_kind != .test_decl) continue;
                if (decl.init_node.unwrap()) |init_n| {
                    if (isRedundantVarInitHint(tree, init_n)) continue;
                }
            }

            const name_start = tree.tokenStart(decl.name_token);
            if (name_start < start_byte or name_start > end_byte) continue;

            const decl_idx: Workspace.DeclIndex = @fromBackingInt(@as(u32, @intCast(di_usize)));
            const resolved_ty = try ws.resolveDeclType(doc_id, decl_idx, 0);
            if (resolved_ty == .unknown or resolved_ty == .function) continue;
            const ty_str = resolved_ty.formatBrief(arena) orelse continue;

            const name_range = doc.tokenRange(decl.name_token);
            try out.append(arena, .{
                .position = name_range.end,
                .label = try arena.print(": {s}", .{ty_str}),
                .kind = .type,
            });
        }
    }

    // 2. Concise parameter hints on call sites within `range`.
    if (opts.inlay_hints_show_parameter_name) {
        for (1..tree.nodes.len) |ni_usize| {
            const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni_usize)));
            const tag = tree.nodeTag(node);
            switch (tag) {
                .call_one, .call_one_comma, .call, .call_comma => {},
                else => continue,
            }

            const first_tok = tree.firstToken(node);
            const call_start = tree.tokenStart(first_tok);
            if (call_start > end_byte) continue;
            const last_tok = tree.lastToken(node);
            const call_end = tree.tokenStart(last_tok) + @as(u32, @intCast(tree.tokenSlice(last_tok).len));
            if (call_end < start_byte) continue;

            var cbuf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&cbuf, node) orelse continue;
            if (call.ast.params.len == 0) continue;

            const lparen_after = tree.tokenStart(call.ast.lparen) + 1;
            const call_site = (try ws.resolveCallSiteAt(doc_id, lparen_after)) orelse continue;
            const sig = (try ws.getFnSignatureInfo(arena, call_site.callee, call_site.is_method_call)) orelse continue;

            const param_offset: usize = if (sig.is_method_call) 1 else 0;
            for (call.ast.params, 0..) |arg_node, arg_i| {
                const p_idx = arg_i + param_offset;
                if (p_idx >= sig.params.len) break;
                const pname = sig.params[p_idx].name orelse continue;
                if (pname.len == 0 or std.mem.eql(u8, pname, "_") or std.mem.eql(u8, pname, "self")) continue;
                if (argMatchesParamName(tree, arg_node, pname)) continue;

                const arg_tok = tree.firstToken(arg_node);
                const arg_byte = tree.tokenStart(arg_tok);
                if (arg_byte < start_byte or arg_byte > end_byte) continue;

                try out.append(arena, .{
                    .position = doc.line_index.byteOffsetToPosition(doc.source, arg_byte),
                    .label = try arena.print("{s}:", .{pname}),
                    .kind = .parameter,
                    .paddingRight = true,
                });
            }
        }
    }

    return out.items;
}

/// Suppresses redundant local variable type hints when the RHS already spells out
/// the concrete type visibly (e.g. `Point{ ... }`, `@as(T, ...)`, `@import(...)`, or obvious literals).
fn isRedundantVarInitHint(tree: *const Ast, init_node: Ast.Node.Index) bool {
    return switch (tree.nodeTag(init_node)) {
        .struct_init_one,
        .struct_init_one_comma,
        .struct_init,
        .struct_init_comma,
        .array_init_one,
        .array_init_one_comma,
        .array_init,
        .array_init_comma,
        .number_literal,
        .string_literal,
        .multiline_string_literal,
        .char_literal,
        => true,
        .identifier => blk: {
            const name = tree.tokenSlice(tree.nodeMainToken(init_node));
            break :blk std.mem.eql(u8, name, "true") or std.mem.eql(u8, name, "false");
        },
        .builtin_call_two, .builtin_call_two_comma => blk: {
            const bname = tree.tokenSlice(tree.nodeMainToken(init_node));
            break :blk std.mem.eql(u8, bname, "@as") or std.mem.eql(u8, bname, "@import");
        },
        else => false,
    };
}

fn argMatchesParamName(tree: *const Ast, arg_node: Ast.Node.Index, pname: []const u8) bool {
    return switch (tree.nodeTag(arg_node)) {
        .identifier => std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(arg_node)), pname),
        .field_access => std.mem.eql(u8, tree.tokenSlice(tree.nodeData(arg_node).node_and_token[1]), pname),
        .address_of => argMatchesParamName(tree, tree.nodeData(arg_node).node, pname),
        else => false,
    };
}

const CompletionContext = struct {
    prefix: []const u8,
    is_builtin: bool = false,
    dot_offset: ?u32 = null,
};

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
    while (start > 0 and isIdentChar(source[start - 1])) {
        start -= 1;
    }
    if (start > 0 and source[start - 1] == '@') {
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

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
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

fn declKindToSymbolKind(kind: Workspace.DeclKind) Transport.SymbolKind {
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
            .type_struct, .type_enum, .type_union, .type_opaque => if (decl.body_scope.unwrap()) |bs|
                try collectScopeSymbols(arena, doc, index, bs)
            else
                null,
            else => null,
        };
        try out.append(arena, .{
            .name = decl.name,
            .kind = declKindToSymbolKind(decl.kind),
            .range = doc.nodeRange(decl.node),
            .selectionRange = doc.tokenRange(decl.name_token),
            .children = if (children) |ch| (if (ch.len > 0) ch else null) else null,
        });
    }
    return out.items;
}

/// Case- and underscore-insensitive workspace symbol search across loaded documents.
pub fn workspaceSymbols(
    arena: Allocator,
    ws: *Workspace,
    query: []const u8,
) ![]Transport.SymbolInformation {
    var out: std.ArrayList(Transport.SymbolInformation) = .empty;

    for (ws.docs.items) |doc| {
        _ = try ws.ensureAst(doc.id);
        const index = try ws.ensureIndex(doc.id);
        for (index.decls) |decl| {
            if (decl.kind == .parameter or decl.kind == .capture) continue;
            if (!fuzzyMatchIgnoreUnderscore(decl.name, query)) continue;
            try out.append(arena, .{
                .name = decl.name,
                .kind = declKindToSymbolKind(decl.kind),
                .location = .{
                    .uri = doc.uri,
                    .range = doc.tokenRange(decl.name_token),
                },
            });
            if (out.items.len >= 200) return out.items;
        }
    }
    return out.items;
}

fn fuzzyMatchIgnoreUnderscore(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    var ni: usize = 0;
    for (haystack) |hc| {
        if (hc == '_') continue;
        while (ni < needle.len and needle[ni] == '_') ni += 1;
        if (ni >= needle.len) return true;
        if (std.ascii.toLower(hc) == std.ascii.toLower(needle[ni])) {
            ni += 1;
        }
    }
    while (ni < needle.len and needle[ni] == '_') ni += 1;
    return ni == needle.len;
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

    const tdoc = ws.getDoc(sym.doc_id);
    const tidx = try ws.ensureIndex(sym.doc_id);
    const target_decl = tidx.decls[@backingInt(sym.decl_index)];
    const target_name = target_decl.name;

    var out: std.ArrayList(Transport.Location) = .empty;

    for (ws.docs.items) |scan_doc| {
        // Local non-pub variables/params/captures cannot be referenced outside their defining file.
        if (!target_decl.is_pub and scan_doc.id != sym.doc_id) continue;

        const tree = try ws.ensureAst(scan_doc.id);
        for (0..tree.tokens.len) |ti_usize| {
            const ti: Ast.TokenIndex = @intCast(ti_usize);
            if (tree.tokenTag(ti) != .identifier) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(ti), target_name)) continue;

            const tok_start = tree.tokenStart(ti);
            if (!include_declaration and scan_doc.id == sym.doc_id and ti == target_decl.name_token) {
                continue;
            }

            // Confirm token actually resolves to the exact same declaration (avoids false positives!).
            const resolved = try ws.resolveSymbolAt(scan_doc.id, tok_start);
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

    _ = tdoc;
    return out.items;
}

pub const FileEdits = Transport.FileEdits;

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

    const name = tree.tokenSlice(tok);
    if (std.mem.eql(u8, name, "_") or std.zig.primitives.isPrimitive(name)) return null;

    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return null;
    switch (target) {
        .decl => {},
        .file_root => return null,
    }

    return .{
        .range = doc.tokenRange(tok),
        .placeholder = try arena.dupe(u8, name),
    };
}

pub fn rename(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
    new_name: []const u8,
) !?[]FileEdits {
    if (!isValidZigIdent(new_name)) return null;

    const locs = try references(arena, ws, doc_id, pos, true);
    if (locs.len == 0) return null;

    var by_uri: std.StringArrayHashMapUnmanaged(std.ArrayList(Transport.TextEdit)) = .empty;
    for (locs) |loc| {
        const gop = try by_uri.getOrPut(arena, loc.uri);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(arena, .{
            .range = loc.range,
            .newText = new_name,
        });
    }

    var files: std.ArrayList(FileEdits) = .empty;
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
        if (!std.mem.eql(u8, tree.tokenSlice(ti), target_name)) continue;

        const tok_start = tree.tokenStart(ti);
        const resolved = try ws.resolveSymbolAt(doc_id, tok_start);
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
            .struct_init,
            .struct_init_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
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
    const start = doc.line_index.line_starts[line];
    const end: u32 = if (line + 1 < doc.line_index.line_starts.len)
        doc.line_index.line_starts[line + 1]
    else
        @intCast(doc.source.len);
    const trimmed = std.mem.trimStart(u8, doc.source[start..end], " \t");
    return std.mem.startsWith(u8, trimmed, "//");
}

pub fn codeAction(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    range: Transport.Range,
    client_diags: []const Transport.Diagnostic,
) ![]Transport.CodeAction {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);

    // Gather diagnostics overlapping `range` from both client context and live ZIR diagnostics.
    var diags: std.ArrayList(Transport.Diagnostic) = .empty;
    for (client_diags) |d| {
        if (rangesOverlap(d.range, range)) try diags.append(arena, d);
    }
    const local_diags = try diagnostics(arena, ws, doc_id, &.{});
    for (local_diags) |d| {
        if (!rangesOverlap(d.range, range)) continue;
        var dup = false;
        for (diags.items) |existing| {
            if (existing.range.start.line == d.range.start.line and std.mem.eql(u8, existing.message, d.message)) {
                dup = true;
                break;
            }
        }
        if (!dup) try diags.append(arena, d);
    }

    var actions: std.ArrayList(Transport.CodeAction) = .empty;
    var fix_all_edits: std.ArrayList(Transport.TextEdit) = .empty;

    for (diags.items) |diag| {
        const is_unused_local = std.mem.indexOf(u8, diag.message, "unused local constant") != null or
            std.mem.indexOf(u8, diag.message, "unused local variable") != null;
        const is_unused_param = std.mem.indexOf(u8, diag.message, "unused function parameter") != null;
        const is_unused_capture = std.mem.indexOf(u8, diag.message, "unused capture") != null;

        if (is_unused_local or is_unused_param or is_unused_capture) {
            const start_off = doc.line_index.positionToByteOffset(doc.source, diag.range.start);
            const tok = findIdentTokenNearOffset(tree, start_off) orelse continue;
            const name = tree.tokenSlice(tok);
            if (std.mem.eql(u8, name, "_")) continue;

            const insertion = if (is_unused_local)
                findAfterSemicolonInsertPoint(doc, tree, tok)
            else
                findAfterOpenBraceInsertPoint(doc, tree, tok);

            const ins = insertion orelse continue;
            const new_text = if (ins.inline_insert)
                try arena.print(" _ = {s};", .{name})
            else
                try arena.print("{s}_ = {s};\n", .{ ins.indent, name });

            const edit: Transport.TextEdit = .{
                .range = .{ .start = ins.pos, .end = ins.pos },
                .newText = new_text,
            };
            const edits = try arena.alloc(Transport.TextEdit, 1);
            edits[0] = edit;
            const files = try arena.alloc(Transport.FileEdits, 1);
            files[0] = .{ .uri = doc.uri, .edits = edits };
            const action_diags = try arena.alloc(Transport.Diagnostic, 1);
            action_diags[0] = diag;

            try actions.append(arena, .{
                .title = try arena.print("Discard unused '{s}' (`_ = {s};`)", .{ name, name }),
                .kind = "quickfix",
                .diagnostics = action_diags,
                .isPreferred = true,
                .edit = .{ .files = files },
            });
            try appendNonOverlappingEdit(arena, &fix_all_edits, edit);
            continue;
        }

        if (std.mem.indexOf(u8, diag.message, "local variable is never mutated") != null) {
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
            const edits = try arena.alloc(Transport.TextEdit, 1);
            edits[0] = edit;
            const files = try arena.alloc(Transport.FileEdits, 1);
            files[0] = .{ .uri = doc.uri, .edits = edits };
            const action_diags = try arena.alloc(Transport.Diagnostic, 1);
            action_diags[0] = diag;

            try actions.append(arena, .{
                .title = "Change 'var' to 'const'",
                .kind = "quickfix",
                .diagnostics = action_diags,
                .isPreferred = true,
                .edit = .{ .files = files },
            });
            try appendNonOverlappingEdit(arena, &fix_all_edits, edit);
            continue;
        }

        if (std.mem.indexOf(u8, diag.message, "pointless discard") != null) {
            const del_range = lineDeleteRange(doc, diag.range.start.line);
            const edit: Transport.TextEdit = .{
                .range = del_range,
                .newText = "",
            };
            const edits = try arena.alloc(Transport.TextEdit, 1);
            edits[0] = edit;
            const files = try arena.alloc(Transport.FileEdits, 1);
            files[0] = .{ .uri = doc.uri, .edits = edits };
            const action_diags = try arena.alloc(Transport.Diagnostic, 1);
            action_diags[0] = diag;

            try actions.append(arena, .{
                .title = "Remove pointless discard",
                .kind = "quickfix",
                .diagnostics = action_diags,
                .isPreferred = true,
                .edit = .{ .files = files },
            });
            try appendNonOverlappingEdit(arena, &fix_all_edits, edit);
        }
    }

    // Structural refactor/quickfix actions at cursor: Fill missing switch cases & struct fields.
    const cursor_off = doc.line_index.positionToByteOffset(doc.source, range.start);
    if (try buildFillSwitchCasesAction(arena, ws, doc, doc_id, cursor_off)) |sw_act| {
        try actions.append(arena, sw_act);
    }
    if (try buildFillStructFieldsAction(arena, ws, doc, doc_id, cursor_off)) |st_act| {
        try actions.append(arena, st_act);
    }

    // Source action: `source.organizeImports` (comment-safe sorting of top-level `@import` groups).
    if (try buildOrganizeImportsAction(arena, doc, tree)) |org_action| {
        try actions.append(arena, org_action);
    }

    // Source action: `source.fixAll` (combines all non-overlapping safe quickfixes in one edit).
    if (fix_all_edits.items.len > 0) {
        const files = try arena.alloc(Transport.FileEdits, 1);
        files[0] = .{ .uri = doc.uri, .edits = fix_all_edits.items };
        try actions.append(arena, .{
            .title = "Fix all auto-fixable issues",
            .kind = "source.fixAll",
            .edit = .{ .files = files },
        });
    }

    return actions.items;
}

fn buildFillSwitchCasesAction(
    arena: Allocator,
    ws: *Workspace,
    doc: *const Workspace.Document,
    doc_id: Workspace.DocId,
    cursor_off: u32,
) !?Transport.CodeAction {
    const sw = (try ws.resolveSwitchContext(doc_id, cursor_off)) orelse return null;
    if (sw.has_else) return null;

    const ctree = try ws.ensureAst(sw.container.doc_id);
    const decls = try ws.containerSummaryDecls(sw.container.doc_id, sw.container.scope);

    var missing: std.ArrayList(Workspace.Decl) = .empty;
    for (decls) |d| {
        if (d.kind != .enum_field and d.kind != .container_field) continue;
        if (sw.isTagCovered(d.name)) continue;
        try missing.append(arena, d);
    }
    if (missing.items.len == 0) return null;

    const close_pos = doc.line_index.byteOffsetToPosition(doc.source, sw.insert_offset);
    const open_pos = doc.line_index.byteOffsetToPosition(doc.source, sw.brace_span.start);
    const base_indent = lineIndent(doc, open_pos.line);
    const arm_indent = try arena.print("{s}    ", .{base_indent});

    var buf: std.ArrayList(u8) = .empty;
    const is_single_line = open_pos.line == close_pos.line;
    if (!sw.is_empty and !sw.has_trailing_comma and needsLeadingCommaBefore(doc.source, sw.insert_offset)) {
        try buf.append(arena, ',');
    }
    if (is_single_line) try buf.append(arena, '\n');

    for (missing.items) |d| {
        const has_payload = sw.is_tagged_union and hasNonVoidFieldPayload(ctree, d);
        if (has_payload) {
            try buf.appendSlice(arena, try arena.print("{s}.{s} => |payload| {{ _ = payload; }},\n", .{ arm_indent, d.name }));
        } else {
            try buf.appendSlice(arena, try arena.print("{s}.{s} => {{}},\n", .{ arm_indent, d.name }));
        }
    }
    if (is_single_line) try buf.appendSlice(arena, base_indent);

    const ins_pos = if (!is_single_line and isOnlyWhitespaceBeforeOnLine(doc, sw.insert_offset))
        Transport.Position{ .line = close_pos.line, .character = 0 }
    else
        close_pos;

    const edits = try arena.alloc(Transport.TextEdit, 1);
    edits[0] = .{
        .range = .{ .start = ins_pos, .end = ins_pos },
        .newText = buf.items,
    };
    const files = try arena.alloc(Transport.FileEdits, 1);
    files[0] = .{ .uri = doc.uri, .edits = edits };
    return .{
        .title = try arena.print("Fill missing switch cases ({d})", .{missing.items.len}),
        .kind = "quickfix",
        .edit = .{ .files = files },
    };
}

fn buildFillStructFieldsAction(
    arena: Allocator,
    ws: *Workspace,
    doc: *const Workspace.Document,
    doc_id: Workspace.DocId,
    cursor_off: u32,
) !?Transport.CodeAction {
    const sctx = (try ws.resolveExpectedStructInit(doc_id, cursor_off)) orelse return null;
    const decls = try ws.containerSummaryDecls(sctx.container.doc_id, sctx.container.scope);

    var missing: std.ArrayList(Workspace.Decl) = .empty;
    for (decls) |d| {
        if (d.kind != .container_field) continue;
        if (d.init_node != .none) continue; // only required fields
        if (sctx.isFieldAssigned(d.name)) continue;
        try missing.append(arena, d);
    }
    if (missing.items.len == 0) return null;

    const close_pos = doc.line_index.byteOffsetToPosition(doc.source, sctx.insert_offset);
    const open_pos = doc.line_index.byteOffsetToPosition(doc.source, sctx.brace_span.start);
    const is_single_line = open_pos.line == close_pos.line;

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
            try buf.appendSlice(arena, try arena.print(".{s} = undefined", .{d.name}));
        }
        try buf.append(arena, ' ');
    } else {
        const base_indent = lineIndent(doc, open_pos.line);
        const field_indent = try arena.print("{s}    ", .{base_indent});
        if (!sctx.is_empty and !sctx.has_trailing_comma and needsLeadingCommaBefore(doc.source, sctx.insert_offset)) {
            try buf.appendSlice(arena, ",\n");
        }
        for (missing.items) |d| {
            try buf.appendSlice(arena, try arena.print("{s}.{s} = undefined,\n", .{ field_indent, d.name }));
        }
    }

    const ins_pos = if (!is_single_line and isOnlyWhitespaceBeforeOnLine(doc, sctx.insert_offset))
        Transport.Position{ .line = close_pos.line, .character = 0 }
    else
        close_pos;

    const edits = try arena.alloc(Transport.TextEdit, 1);
    edits[0] = .{
        .range = .{ .start = ins_pos, .end = ins_pos },
        .newText = buf.items,
    };
    const files = try arena.alloc(Transport.FileEdits, 1);
    files[0] = .{ .uri = doc.uri, .edits = edits };
    return .{
        .title = try arena.print("Fill missing struct fields ({d})", .{missing.items.len}),
        .kind = "refactor.rewrite",
        .edit = .{ .files = files },
    };
}

fn hasNonVoidFieldPayload(tree: *const Ast, decl: Workspace.Decl) bool {
    const tn = decl.type_node.unwrap() orelse return false;
    const raw = std.mem.trim(u8, tree.getNodeSource(tn), " \t\r\n");
    return raw.len > 0 and !std.mem.eql(u8, raw, "void");
}

fn needsLeadingCommaBefore(source: []const u8, insert_offset: u32) bool {
    var i: usize = @min(insert_offset, source.len);
    while (i > 0) {
        i -= 1;
        const c = source[i];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') continue;
        return c != ',' and c != '{' and c != '}';
    }
    return false;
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

fn appendNonOverlappingEdit(
    arena: Allocator,
    list: *std.ArrayList(Transport.TextEdit),
    edit: Transport.TextEdit,
) !void {
    for (list.items) |existing| {
        if (rangesOverlap(existing.range, edit.range)) return;
    }
    try list.append(arena, edit);
}

fn lineDeleteRange(doc: *const Workspace.Document, line: u32) Transport.Range {
    const line_count = doc.line_index.lineCount();
    if (line + 1 < line_count) {
        return .{
            .start = .{ .line = line, .character = 0 },
            .end = .{ .line = line + 1, .character = 0 },
        };
    }
    const end_pos = doc.line_index.byteOffsetToPosition(doc.source, @intCast(doc.source.len));
    return .{
        .start = .{ .line = line, .character = 0 },
        .end = end_pos,
    };
}

const ImportDeclItem = struct {
    start_line: u32,
    end_line: u32,
    specifier: []const u8,
    text: []const u8,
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

fn buildOrganizeImportsAction(
    arena: Allocator,
    doc: *const Workspace.Document,
    tree: *const Ast,
) !?Transport.CodeAction {
    if (tree.mode != .zig or tree.errors.len != 0) return null;
    const root_decls = tree.rootDecls();
    if (root_decls.len < 2) return null;

    var all_edits: std.ArrayList(Transport.TextEdit) = .empty;
    var group: std.ArrayList(ImportDeclItem) = .empty;

    for (root_decls) |decl_node| {
        const maybe_item = extractTopLevelImportDecl(doc, tree, decl_node);
        if (maybe_item) |item| {
            // Break group on blank line separation.
            if (group.items.len > 0 and item.start_line > group.items[group.items.len - 1].end_line + 1) {
                try flushImportGroupEdit(arena, doc, &group, &all_edits);
            }
            try group.append(arena, item);
        } else {
            try flushImportGroupEdit(arena, doc, &group, &all_edits);
        }
    }
    try flushImportGroupEdit(arena, doc, &group, &all_edits);

    if (all_edits.items.len == 0) return null;
    const files = try arena.alloc(Transport.FileEdits, 1);
    files[0] = .{ .uri = doc.uri, .edits = all_edits.items };
    return .{
        .title = "Organize imports",
        .kind = "source.organizeImports",
        .edit = .{ .files = files },
    };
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
    const imp = Workspace.extractImportSpecifier(tree, init_n) orelse return null;

    const first_tok = tree.firstToken(node);
    const last_tok = tree.lastToken(node);
    var semi_tok = last_tok;
    if (semi_tok + 1 < tree.tokens.len and tree.tokenTag(semi_tok + 1) == .semicolon) {
        semi_tok += 1;
    }

    var start_line = doc.line_index.byteOffsetToPosition(doc.source, tree.tokenStart(first_tok)).line;
    const end_line = doc.line_index.byteOffsetToPosition(doc.source, tree.tokenStart(semi_tok)).line;

    // Attach immediately preceding contiguous `//` / `///` comment lines (preserving doc comments!).
    while (start_line > 0 and isCommentLine(doc, start_line - 1)) {
        start_line -= 1;
    }

    const start_byte = doc.line_index.line_starts[start_line];
    const end_byte: u32 = if (end_line + 1 < doc.line_index.line_starts.len)
        doc.line_index.line_starts[end_line + 1]
    else
        @intCast(doc.source.len);
    const raw = std.mem.trimEnd(u8, doc.source[start_byte..end_byte], "\r\n");

    return .{
        .start_line = start_line,
        .end_line = end_line,
        .specifier = imp.specifier,
        .text = raw,
        .tier = importSortTier(imp.specifier),
    };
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

    var changed = false;
    for (group.items, sorted) |orig, s| {
        if (!std.mem.eql(u8, orig.text, s.text)) {
            changed = true;
            break;
        }
    }
    if (!changed) return;

    var buf: std.ArrayList(u8) = .empty;
    for (sorted, 0..) |item, i| {
        if (i > 0) try buf.append(arena, '\n');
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
    if (a.end.line < b.start.line or b.end.line < a.start.line) return false;
    if (a.end.line == b.start.line and a.end.character < b.start.character) return false;
    if (b.end.line == a.start.line and b.end.character < a.start.character) return false;
    return true;
}

fn findIdentTokenNearOffset(tree: *const Ast, byte_offset: u32) ?Ast.TokenIndex {
    const base = Workspace.findTokenAtOffset(tree, byte_offset) orelse return null;
    if (tree.tokenTag(base) == .identifier) return base;
    // ZIR sometimes points at `const`/`var` keyword right before the identifier.
    if (base + 1 < tree.tokens.len and tree.tokenTag(base + 1) == .identifier) return base + 1;
    if (base > 0 and tree.tokenTag(base - 1) == .identifier) return base - 1;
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
    if (line >= doc.line_index.line_starts.len) return "";
    const start = doc.line_index.line_starts[line];
    var i: usize = start;
    while (i < doc.source.len and (doc.source[i] == ' ' or doc.source[i] == '\t')) : (i += 1) {}
    return doc.source[start..i];
}

fn findAfterSemicolonInsertPoint(doc: *const Workspace.Document, tree: *const Ast, start_tok: Ast.TokenIndex) ?InsertPoint {
    const decl_line = doc.line_index.byteOffsetToPosition(doc.source, tree.tokenStart(start_tok)).line;
    const indent = lineIndent(doc, decl_line);

    var tok = start_tok;
    while (tok < tree.tokens.len) : (tok += 1) {
        if (tree.tokenTag(tok) == .semicolon) {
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
    }
    return null;
}

fn findAfterOpenBraceInsertPoint(doc: *const Workspace.Document, tree: *const Ast, start_tok: Ast.TokenIndex) ?InsertPoint {
    var tok = start_tok;
    while (tok < tree.tokens.len) : (tok += 1) {
        if (tree.tokenTag(tok) == .l_brace) {
            const brace_end_byte = tree.tokenStart(tok) + 1;
            if (hasTrailingCodeOnLine(doc.source, brace_end_byte)) {
                return .{
                    .pos = doc.tokenRange(tok).end,
                    .indent = "",
                    .inline_insert = true,
                };
            }
            const brace_line = doc.line_index.byteOffsetToPosition(doc.source, tree.tokenStart(tok)).line;
            const next_line = brace_line + 1;
            if (next_line < doc.line_index.lineCount()) {
                const body_indent = lineIndent(doc, next_line);
                const indent = if (body_indent.len > 0) body_indent else "    ";
                return .{
                    .pos = .{ .line = next_line, .character = 0 },
                    .indent = indent,
                };
            }
            const brace_end = doc.tokenRange(tok).end;
            return .{ .pos = brace_end, .indent = "", .inline_insert = true };
        }
    }
    return null;
}

fn isValidZigIdent(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |c| {
        if (!isIdentChar(c)) return false;
    }
    return true;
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
    var decl_cache: DeclClassCache = .empty;
    var prev_line: u32 = 0;
    var prev_col: u32 = 0;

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
            => .{ .kind = .keyword },
            .identifier => try classifyIdentToken(arena, ws, doc_id, tree, index, ti, &decl_cache),
            else => continue,
        };

        const start = tree.tokenStart(ti);
        const slice = tree.tokenSlice(ti);
        if (slice.len == 0) continue;
        // Skip multi-line tokens (LSP semantic tokens must stay single-line).
        if (std.mem.indexOfScalar(u8, slice, '\n') != null) continue;

        const pos = doc.line_index.byteOffsetToPosition(doc.source, start);
        const delta_line = pos.line - prev_line;
        const delta_col = if (delta_line == 0) pos.character - prev_col else pos.character;
        const utf16_len = Workspace.utf8ToUtf16Len(slice);

        try data.appendSlice(arena, &.{
            delta_line,
            delta_col,
            utf16_len,
            @backingInt(classified.kind),
            classified.modifiers,
        });
        prev_line = pos.line;
        prev_col = pos.character;
    }

    return .{ .data = data.items };
}

const DotReceiverKind = enum {
    none,
    value,
    namespace_or_type,
};

fn classifyIdentToken(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    tok: Ast.TokenIndex,
    decl_cache: *DeclClassCache,
) !ClassifiedToken {
    const name = tree.tokenSlice(tok);
    const is_dot_member = tok > 0 and tree.tokenTag(tok - 1) == .period;

    // 1. Member access / contextual enum literal after `.`.
    if (is_dot_member) {
        return try classifyDotMemberToken(arena, ws, doc_id, tree, index, tok, decl_cache);
    }

    // 2. Primitive types (`u8`, `usize`, `bool`, `void`, `anytype`, etc.).
    if (std.zig.primitives.isPrimitive(name)) {
        return .{
            .kind = .type,
            .modifiers = Transport.SemanticTokenModifier.default_library.bit(),
        };
    }

    // 3. Lexical scope identifier lookup (with memoized decl classification).
    const scope = Workspace.findScopeAt(index, tree.tokenStart(tok));
    if (Workspace.lookupInScopeChain(index, scope, name)) |didx| {
        var res = try classifyDeclMemoized(arena, ws, doc_id, didx, decl_cache);
        if (index.decls[@backingInt(didx)].name_token == tok) {
            res.modifiers |= Transport.SemanticTokenModifier.declaration.bit();
        }
        return res;
    }

    // 4. Unresolved identifier fallback: call `foo(...)` -> function, else variable.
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
    index: *const Workspace.DocumentIndex,
    tok: Ast.TokenIndex,
    decl_cache: *DeclClassCache,
) !ClassifiedToken {
    const name = tree.tokenSlice(tok);
    const next_tag: ?std.zig.Token.Tag = if (tok + 1 < tree.tokens.len) tree.tokenTag(tok + 1) else null;

    // Struct literal field initializer `.field = expr` is always a property.
    if (next_tag == .equal) {
        return .{ .kind = .property };
    }

    // Built-in slice/array/pointer properties (`.len`, `.ptr`) when not called as a function.
    if (next_tag != .l_paren and (std.mem.eql(u8, name, "len") or std.mem.eql(u8, name, "ptr"))) {
        return .{ .kind = .property };
    }

    const receiver = try classifyDotReceiver(arena, ws, doc_id, tree, index, tok - 1, decl_cache);

    // Resolve member via Workspace semantic engine (memoized per revision).
    if (try ws.resolveSymbolAt(doc_id, tree.tokenStart(tok))) |target| {
        switch (target) {
            .file_root => |target_doc| {
                const tidx = try ws.ensureIndex(target_doc);
                const kind: Transport.SemanticTokenType = if (scopeHasContainerFields(tidx, .root))
                    .@"struct"
                else
                    .namespace;
                var mods: u32 = 0;
                if (isStdLibDoc(ws, target_doc)) mods |= Transport.SemanticTokenModifier.default_library.bit();
                return .{ .kind = kind, .modifiers = mods };
            },
            .decl => |sym| {
                const tidx = try ws.ensureIndex(sym.doc_id);
                const decl = tidx.decls[@backingInt(sym.decl_index)];
                var mods: u32 = 0;
                if (isStdLibDoc(ws, sym.doc_id)) mods |= Transport.SemanticTokenModifier.default_library.bit();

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

fn classifyDotReceiver(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    dot_tok: Ast.TokenIndex,
    decl_cache: *DeclClassCache,
) !DotReceiverKind {
    if (dot_tok == 0) return .none;
    const prev = dot_tok - 1;
    switch (tree.tokenTag(prev)) {
        .r_bracket, .period_asterisk, .question_mark => return .value,
        .r_paren => {
            var depth: i32 = 1;
            var scan = prev;
            while (scan > 0 and depth > 0) {
                scan -= 1;
                const st = tree.tokenTag(scan);
                if (st == .r_paren) depth += 1;
                if (st == .l_paren) depth -= 1;
            }
            if (scan > 0) {
                const before_lparen = scan - 1;
                const bt = tree.tokenTag(before_lparen);
                if (bt == .builtin) {
                    const bname = tree.tokenSlice(before_lparen);
                    if (std.mem.eql(u8, bname, "@This") or std.mem.eql(u8, bname, "@import")) {
                        return .namespace_or_type;
                    }
                    return .value;
                }
                if (bt == .identifier) {
                    const cname = tree.tokenSlice(before_lparen);
                    // PascalCase generic type constructor calls like `ArrayList(u8).` or `Box(T).`
                    if (cname.len > 0 and std.ascii.isUpper(cname[0])) return .namespace_or_type;
                }
            }
            return .value;
        },
        .identifier => {
            const pname = tree.tokenSlice(prev);
            const prev_is_dot = prev > 0 and tree.tokenTag(prev - 1) == .period;
            if (!prev_is_dot) {
                const scope = Workspace.findScopeAt(index, tree.tokenStart(prev));
                if (Workspace.lookupInScopeChain(index, scope, pname)) |didx| {
                    const cls = try classifyDeclMemoized(arena, ws, doc_id, didx, decl_cache);
                    return switch (cls.kind) {
                        .namespace, .type, .@"struct", .@"enum" => .namespace_or_type,
                        else => .value,
                    };
                }
            } else {
                // Chained receiver like `std.mem.` in `std.mem.eql` or `self.list.` in `self.list.append`
                if (try ws.resolveSymbolAt(doc_id, tree.tokenStart(prev))) |target| {
                    return switch (target) {
                        .file_root => .namespace_or_type,
                        .decl => |sym| blk: {
                            const cls = try classifyDeclMemoized(arena, ws, sym.doc_id, sym.decl_index, decl_cache);
                            break :blk switch (cls.kind) {
                                .namespace, .type, .@"struct", .@"enum" => .namespace_or_type,
                                else => .value,
                            };
                        },
                    };
                }
                // Unresolved chained receiver heuristic: `std.mem.` -> namespace if root was namespace/type!
                const outer = try classifyDotReceiver(arena, ws, doc_id, tree, index, prev - 1, decl_cache);
                if (outer == .namespace_or_type) return .namespace_or_type;
                return .value;
            }
            if (std.mem.eql(u8, pname, "std") or std.mem.eql(u8, pname, "builtin") or
                (pname.len > 0 and std.ascii.isUpper(pname[0])))
            {
                return .namespace_or_type;
            }
            return .value;
        },
        else => return .none,
    }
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
    const result = try classifyDeclUncached(ws, doc_id, decl_idx, 0);
    try decl_cache.put(arena, key, result);
    return result;
}

fn classifyDeclUncached(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    decl_idx: Workspace.DeclIndex,
    depth: u8,
) Allocator.Error!ClassifiedToken {
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(decl_idx)];

    const ro = Transport.SemanticTokenModifier.readonly.bit();
    const def_lib = if (isStdLibDoc(ws, doc_id)) Transport.SemanticTokenModifier.default_library.bit() else 0;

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
        .constant => try classifyConstantDecl(ws, doc_id, tree, index, decl_idx, decl, depth),
        .test_block => .{ .kind = .function, .modifiers = def_lib },
    };
}

fn classifyConstantDecl(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    decl_idx: Workspace.DeclIndex,
    decl: Workspace.Decl,
    depth: u8,
) Allocator.Error!ClassifiedToken {
    const ro = Transport.SemanticTokenModifier.readonly.bit();
    const def_lib = if (isStdLibDoc(ws, doc_id)) Transport.SemanticTokenModifier.default_library.bit() else 0;

    // A typed constant (`const x: u32 = ...` or `const u: User = ...`) is a value unless explicitly `: type`.
    if (decl.type_node.unwrap()) |tn| {
        const is_explicit_type = tree.nodeTag(tn) == .identifier and
            std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(tn)), "type");
        if (!is_explicit_type) {
            return .{ .kind = .variable, .modifiers = ro | def_lib };
        }
    }

    const init_node = decl.init_node.unwrap() orelse {
        return .{ .kind = .variable, .modifiers = ro | def_lib };
    };

    if (depth < 6 and isTypeOrNamespaceInitExpr(ws, doc_id, tree, index, decl.scope, init_node, depth)) {
        const resolved_ty = try ws.resolveDeclType(doc_id, decl_idx, 0);
        switch (resolved_ty) {
            .container => |c| {
                const cidx = try ws.ensureIndex(c.doc_id);
                const ckind = cidx.scopes[@backingInt(c.scope)].kind;
                var mods = def_lib;
                if (isStdLibDoc(ws, c.doc_id)) mods |= Transport.SemanticTokenModifier.default_library.bit();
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

fn isTypeOrNamespaceInitExpr(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    scope: Workspace.ScopeIndex,
    node: Ast.Node.Index,
    depth: u8,
) bool {
    if (depth >= 6) return false;
    const tag = tree.nodeTag(node);
    if (Workspace.isContainerDeclTag(tag)) return true;
    return switch (tag) {
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range, .optional_type, .error_union, .array_type, .array_type_sentinel, .error_set_decl => true,
        .builtin_call_two, .builtin_call_two_comma => blk: {
            const bname = tree.tokenSlice(tree.nodeMainToken(node));
            break :blk std.mem.eql(u8, bname, "@This") or
                std.mem.eql(u8, bname, "@import") or
                std.mem.eql(u8, bname, "@FieldType") or
                std.mem.eql(u8, bname, "@TypeOf");
        },
        .identifier => blk: {
            const name = tree.tokenSlice(tree.nodeMainToken(node));
            if (std.zig.primitives.isPrimitive(name)) break :blk true;
            if (Workspace.lookupInScopeChain(index, scope, name)) |didx| {
                const target_decl = index.decls[@backingInt(didx)];
                break :blk switch (target_decl.kind) {
                    .type_struct, .type_enum, .type_union, .type_opaque, .import_alias => true,
                    .constant => if (target_decl.init_node.unwrap()) |in|
                        (target_decl.type_node == .none and isTypeOrNamespaceInitExpr(ws, doc_id, tree, index, target_decl.scope, in, depth + 1))
                    else
                        false,
                    else => false,
                };
            }
            break :blk false;
        },
        .field_access => blk: {
            const pair = tree.nodeData(node).node_and_token;
            // `std.mem.Allocator` or `std.mem`: LHS must itself be a namespace/type (never `self.field`!).
            break :blk isTypeOrNamespaceInitExpr(ws, doc_id, tree, index, scope, pair[0], depth + 1);
        },
        .call_one, .call_one_comma, .call, .call_comma => blk: {
            var cbuf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&cbuf, node) orelse break :blk false;
            const ctok = tree.lastToken(call.ast.fn_expr);
            if (tree.tokenTag(ctok) != .identifier) break :blk false;
            const cname = tree.tokenSlice(ctok);
            // Generic type constructors in Zig are PascalCase (`ArrayList(u8)`, `Box(T)`, `Child(T)`).
            break :blk cname.len > 0 and std.ascii.isUpper(cname[0]);
        },
        else => false,
    };
}

fn scopeHasContainerFields(index: *const Workspace.DocumentIndex, scope_idx: Workspace.ScopeIndex) bool {
    const s = index.scopes[@backingInt(scope_idx)];
    const decls = index.decls[s.decls_start..][0..s.decls_len];
    for (decls) |d| {
        if (d.kind == .container_field) return true;
    }
    return false;
}

fn isStdLibDoc(ws: *const Workspace, doc_id: Workspace.DocId) bool {
    const std_dir = ws.std_dir orelse return false;
    const doc = ws.getDoc(doc_id);
    return pathUnderDir(doc.path, std_dir);
}

// -----------------------------------------------------------------------------
// Selection Range (AST-Guided Smart Expand / Shrink Selection)
// -----------------------------------------------------------------------------

const ByteSpan = struct {
    start: u32,
    end: u32,

    fn len(self: ByteSpan) u32 {
        return self.end - self.start;
    }

    fn lessThan(_: void, a: ByteSpan, b: ByteSpan) bool {
        if (a.len() != b.len()) return a.len() < b.len();
        return a.start > b.start;
    }
};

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
        var spans: std.ArrayList(ByteSpan) = .empty;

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

        std.mem.sort(ByteSpan, spans.items, {}, ByteSpan.lessThan);

        // Filter to a strictly nested chain (each outer strictly contains its inner).
        var chain: std.ArrayList(ByteSpan) = .empty;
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
// Document Links (`@import("...")` & `@embedFile("...")`)
// -----------------------------------------------------------------------------

pub fn documentLink(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
) ![]Transport.DocumentLink {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    if (tree.mode != .zig) return &.{};

    var out: std.ArrayList(Transport.DocumentLink) = .empty;
    const doc_dir = std.fs.path.dirname(doc.path) orelse ".";

    for (1..tree.nodes.len) |ni_usize| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni_usize)));
        const tag = tree.nodeTag(node);
        switch (tag) {
            .builtin_call_two, .builtin_call_two_comma => {},
            else => continue,
        }

        const bname = tree.tokenSlice(tree.nodeMainToken(node));
        const is_import = std.mem.eql(u8, bname, "@import");
        const is_embed = !is_import and std.mem.eql(u8, bname, "@embedFile");
        if (!is_import and !is_embed) continue;

        const arg0 = tree.nodeData(node).opt_node_and_opt_node[0].unwrap() orelse continue;
        if (tree.nodeTag(arg0) != .string_literal) continue;
        const str_tok = tree.nodeMainToken(arg0);
        const raw = tree.tokenSlice(str_tok);
        if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') continue;
        const spec = raw[1 .. raw.len - 1];
        if (spec.len == 0) continue;

        const target_uri: ?[]const u8 = if (is_import) blk: {
            if (try ws.resolveImport(doc_id, spec)) |target_doc| {
                break :blk ws.getDoc(target_doc).uri;
            }
            if (std.mem.eql(u8, spec, "std")) {
                if (ws.std_dir) |sd| {
                    const p = try std.fs.path.join(arena, &.{ sd, "std.zig" });
                    break :blk try Transport.pathToUri(arena, p);
                }
            }
            if (findScopedImportTarget(ws, doc.path, spec)) |sp| {
                break :blk try Transport.pathToUri(arena, sp);
            }
            if (ws.module_roots.get(spec)) |mp| {
                break :blk try Transport.pathToUri(arena, mp);
            }
            if (std.mem.endsWith(u8, spec, ".zig") or std.mem.endsWith(u8, spec, ".zon")) {
                const resolved = try std.fs.path.resolve(arena, &.{ doc_dir, spec });
                break :blk try Transport.pathToUri(arena, resolved);
            }
            break :blk null;
        } else blk: {
            // `@embedFile("...")`: check named module/file root first, then relative path.
            if (ws.module_roots.get(spec)) |mp| {
                break :blk try Transport.pathToUri(arena, mp);
            }
            const resolved = try std.fs.path.resolve(arena, &.{ doc_dir, spec });
            break :blk try Transport.pathToUri(arena, resolved);
        };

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
    _ = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);

    var out: std.ArrayList(Transport.CodeLens) = .empty;
    for (index.decls) |decl| {
        if (decl.kind != .test_block) continue;
        const args = try arena.alloc([]const u8, 2);
        args[0] = doc.uri;
        args[1] = decl.name;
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

    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return &.{};
    const sym = switch (target) {
        .decl => |s| s,
        .file_root => return &.{},
    };

    const item = (try declToCallHierarchyItem(arena, ws, sym)) orelse return &.{};
    const out = try arena.alloc(Transport.CallHierarchyItem, 1);
    out[0] = item;
    return out;
}

pub fn incomingCalls(
    arena: Allocator,
    ws: *Workspace,
    item_uri: []const u8,
    item_pos: Transport.Position,
) ![]Transport.CallHierarchyIncomingCall {
    const doc_id = ws.findByUri(item_uri) orelse return &.{};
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

    for (ws.docs.items) |scan_doc| {
        if (!target_decl.is_pub and scan_doc.id != sym.doc_id) continue;
        const tree = try ws.ensureAst(scan_doc.id);
        const sidx = try ws.ensureIndex(scan_doc.id);

        for (0..tree.tokens.len) |ti_usize| {
            const ti: Ast.TokenIndex = @intCast(ti_usize);
            if (tree.tokenTag(ti) != .identifier) continue;
            if (ti + 1 >= tree.tokens.len or tree.tokenTag(ti + 1) != .l_paren) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(ti), target_decl.name)) continue;
            if (scan_doc.id == sym.doc_id and ti == target_decl.name_token) continue;

            const tok_start = tree.tokenStart(ti);
            const resolved = (try ws.resolveSymbolAt(scan_doc.id, tok_start)) orelse continue;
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
    item_uri: []const u8,
    item_pos: Transport.Position,
) ![]Transport.CallHierarchyOutgoingCall {
    const doc_id = ws.findByUri(item_uri) orelse return &.{};
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, item_pos);

    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return &.{};
    const sym = switch (target) {
        .decl => |s| s,
        .file_root => return &.{},
    };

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
        const resolved = (try ws.resolveSymbolAt(sym.doc_id, tok_start)) orelse continue;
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
        .detail = try formatDeclSignature(arena, ttree, decl),
        .uri = tdoc.uri,
        .range = tdoc.nodeRange(decl.node),
        .selectionRange = tdoc.tokenRange(decl.name_token),
    };
}

fn pathUnderDir(path: []const u8, dir: []const u8) bool {
    if (dir.len == 0) return false;
    if (std.mem.eql(u8, path, dir)) return true;
    if (!std.mem.startsWith(u8, path, dir)) return false;
    return dir[dir.len - 1] == '/' or path[dir.len] == '/';
}

/// Mirrors `Workspace.resolveImport` 3-tier scoped import precedence:
/// (1) exact file match, (2) longest dir-scoped prefix, (3) longest `dirname` of non-`build.zig` file-scoped root.
fn findScopedImportTarget(ws: *const Workspace, doc_path: []const u8, import_name: []const u8) ?[]const u8 {
    var best_dir_target: ?[]const u8 = null;
    var best_dir_len: usize = 0;
    var best_file_dir_target: ?[]const u8 = null;
    var best_file_dir_len: usize = 0;

    for (ws.scoped_imports.items) |edge| {
        if (!std.mem.eql(u8, edge.import_name, import_name)) continue;
        if (edge.is_file_scope) {
            if (std.mem.eql(u8, edge.owner_scope, doc_path)) {
                return edge.target_root_path;
            }
            const base = std.fs.path.basename(edge.owner_scope);
            if (!std.mem.eql(u8, base, "build.zig")) {
                if (std.fs.path.dirname(edge.owner_scope)) |owner_dir| {
                    if (pathUnderDir(doc_path, owner_dir) and owner_dir.len > best_file_dir_len) {
                        best_file_dir_len = owner_dir.len;
                        best_file_dir_target = edge.target_root_path;
                    }
                }
            }
        } else {
            if (pathUnderDir(doc_path, edge.owner_scope) and edge.owner_scope.len > best_dir_len) {
                best_dir_len = edge.owner_scope.len;
                best_dir_target = edge.target_root_path;
            }
        }
    }
    return best_dir_target orelse best_file_dir_target;
}

fn findEnclosingCallableDecl(index: *const Workspace.DocumentIndex, byte_offset: u32) ?Workspace.DeclIndex {
    var cur: ?Workspace.ScopeIndex = Workspace.findScopeAt(index, byte_offset);
    while (cur) |sidx| {
        const s = index.scopes[@backingInt(sidx)];
        if (s.kind == .function or s.kind == .test_decl) {
            for (index.decls, 0..) |d, di| {
                if (d.body_scope.unwrap() == sidx) {
                    return @fromBackingInt(@as(u32, @intCast(di)));
                }
            }
        }
        cur = s.parent.unwrap();
    }
    return null;
}

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "Features: hover, definition, completion, references, rename, format, diagnostics" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\/// User profile.
        \\pub const User = struct {
        \\    /// Unique numeric ID.
        \\    id: u64,
        \\    pub fn getId(self: User) u64 {
        \\        return self.id;
        \\    }
        \\};
        \\
        \\pub fn run() u64 {
        \\    const u: User = .{ .id = 7 };
        \\    return u.getId();
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/user.zig", 1, src);

    // 1. Clean diagnostics (both AST & ZIR AstGen pass!)
    const diags = try diagnostics(arena, &ws, id, &.{});
    try std.testing.expectEqual(@as(usize, 0), diags.len);

    // 2. Hover on `getId` in `u.getId()`
    const call_off: u32 = @intCast(std.mem.indexOf(u8, src, "u.getId").? + 2);
    const call_pos = ws.getDoc(id).line_index.byteOffsetToPosition(src, call_off);
    const hov = (try hover(arena, &ws, id, call_pos)).?;
    try std.testing.expect(std.mem.indexOf(u8, hov.contents.value, "pub fn getId") != null);

    // 3. Go-to-definition on `u.getId`
    const def = (try definition(arena, &ws, id, call_pos)).?;
    try std.testing.expectEqual(@as(u32, 4), def.range.start.line);

    // 4. Member completion after `u.`
    const dot_pos = ws.getDoc(id).line_index.byteOffsetToPosition(src, call_off);
    const comp = try completion(arena, &ws, id, dot_pos);
    var saw_id = false;
    var saw_get_id = false;
    for (comp.items) |it| {
        if (std.mem.eql(u8, it.label, "id")) saw_id = true;
        if (std.mem.eql(u8, it.label, "getId")) saw_get_id = true;
    }
    try std.testing.expect(saw_id and saw_get_id);

    // 5. Builtin completion includes Zig 0.17 `@backingInt` and excludes removed `@cImport`!
    const bdoc = try ws.openDocument("file:///tmp/b.zig", 1, "const x = @ba");
    const bcomp = try completion(arena, &ws, bdoc, .{ .line = 0, .character = 13 });
    var saw_backing_int = false;
    for (bcomp.items) |it| {
        if (std.mem.eql(u8, it.label, "@backingInt")) saw_backing_int = true;
    }
    try std.testing.expect(saw_backing_int);

    // 6. References & Rename on `User`
    const user_off: u32 = @intCast(std.mem.indexOf(u8, src, "u: User").? + 3);
    const user_pos = ws.getDoc(id).line_index.byteOffsetToPosition(src, user_off);
    const refs = try references(arena, &ws, id, user_pos, true);
    try std.testing.expect(refs.len >= 3);

    const ren = (try rename(arena, &ws, id, user_pos, "Account")).?;
    try std.testing.expectEqual(@as(usize, 1), ren.len);
    try std.testing.expectEqual(refs.len, ren[0].edits.len);

    // 7. Instant ZIR AstGen catches unused local variable without spawning `zig`!
    const bad_id = try ws.openDocument("file:///tmp/unused.zig", 1, "pub fn f() void { const unused = 1; }\n");
    const bad_diags = try diagnostics(arena, &ws, bad_id, &.{});
    try std.testing.expect(bad_diags.len >= 1);
    try std.testing.expectEqualStrings("zls.zir", bad_diags[0].source);
}

test "Features: signatureHelp, inlayHint, prepareRename, documentHighlight, foldingRange, codeAction, typeDefinition, import/sortText completion" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    try ws.setModuleRoot("my_mod", "/tmp/my_mod.zig");

    const src =
        \\// Header comment line 1
        \\// Header comment line 2
        \\pub const Point = struct {
        \\    x: i32,
        \\    y: i32,
        \\
        \\    pub fn origin() Point {
        \\        return .{ .x = 0, .y = 0 };
        \\    }
        \\
        \\    /// Scales this point by `factor`.
        \\    pub fn scale(self: Point, factor: i32, bias: i32) Point {
        \\        return .{ .x = self.x * factor + bias, .y = self.y * factor + bias };
        \\    }
        \\};
        \\
        \\/// Computes weighted sum.
        \\pub fn sum(alpha: i32, beta: i32) i32 {
        \\    return alpha + beta;
        \\}
        \\
        \\pub fn demo() i32 {
        \\    const p = Point.origin();
        \\    var total: i32 = sum(10, 20);
        \\    total = total + p.scale(2, 3).x;
        \\    return total;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/full.zig", 1, src);
    const doc = ws.getDoc(id);

    // 1. signatureHelp on free function call `sum(10, 20)` at arg 1 (after comma)
    const sum_arg2_off: u32 = @intCast(std.mem.indexOf(u8, src, "sum(10, 20)").? + "sum(10, ".len);
    const sum_sig = (try signatureHelp(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, sum_arg2_off))).?;
    try std.testing.expectEqual(@as(usize, 1), sum_sig.signatures.len);
    try std.testing.expectEqual(@as(?u32, 1), sum_sig.activeParameter);
    try std.testing.expect(std.mem.indexOf(u8, sum_sig.signatures[0].label, "pub fn sum") != null);
    try std.testing.expect(sum_sig.signatures[0].documentation != null);

    // 2. signatureHelp on method call `p.scale(2, 3)` shifts past `self`!
    const method_arg2_off: u32 = @intCast(std.mem.indexOf(u8, src, "p.scale(2, 3)").? + "p.scale(2, ".len);
    const method_sig = (try signatureHelp(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, method_arg2_off))).?;
    try std.testing.expectEqual(@as(?u32, 2), method_sig.activeParameter);
    try std.testing.expectEqual(@as(usize, 3), method_sig.signatures[0].parameters.?.len);

    // 3. inlayHint: inferred local `const p` gets `: Point` and `sum(10, 20)` gets `alpha:` and `beta:`
    const full_range: Transport.Range = .{
        .start = .{ .line = 0, .character = 0 },
        .end = doc.line_index.byteOffsetToPosition(src, @intCast(src.len)),
    };
    const hints = try inlayHint(arena, &ws, id, full_range);
    var saw_point_type = false;
    var saw_alpha_param = false;
    var saw_beta_param = false;
    var saw_factor_param = false;
    for (hints) |h| {
        if (std.mem.eql(u8, h.label, ": Point") and h.kind == .type) saw_point_type = true;
        if (std.mem.eql(u8, h.label, "alpha:") and h.kind == .parameter) saw_alpha_param = true;
        if (std.mem.eql(u8, h.label, "beta:") and h.kind == .parameter) saw_beta_param = true;
        if (std.mem.eql(u8, h.label, "factor:") and h.kind == .parameter) saw_factor_param = true;
    }
    try std.testing.expect(saw_point_type);
    try std.testing.expect(saw_alpha_param and saw_beta_param and saw_factor_param);

    // 4. typeDefinition on `p` jumps to `Point` declaration (line 2)
    const p_off: u32 = @intCast(std.mem.indexOf(u8, src, "p.scale").?);
    const tdef = (try typeDefinition(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, p_off))).?;
    try std.testing.expectEqual(@as(u32, 2), tdef.range.start.line);

    // 5. prepareRename on `total` succeeds; on primitive `i32` returns null
    const total_off: u32 = @intCast(std.mem.indexOf(u8, src, "var total").? + 4);
    const prep = (try prepareRename(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, total_off))).?;
    try std.testing.expectEqualStrings("total", prep.placeholder);

    const i32_off: u32 = @intCast(std.mem.indexOf(u8, src, "i32").?);
    try std.testing.expectEqual(@as(?Transport.PrepareRenameResult, null), try prepareRename(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, i32_off)));

    // 6. documentHighlight on `total` distinguishes writes (decl + assignment) and reads
    const hls = try documentHighlight(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, total_off));
    var writes: usize = 0;
    var reads: usize = 0;
    for (hls) |hl| {
        if (hl.kind == .write) writes += 1;
        if (hl.kind == .read) reads += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), writes);
    try std.testing.expectEqual(@as(usize, 2), reads);

    // 7. foldingRange finds comment block + struct + functions
    const folds = try foldingRange(arena, &ws, id);
    var saw_comment_fold = false;
    var saw_struct_fold = false;
    for (folds) |f| {
        if (f.kind != null and std.mem.eql(u8, f.kind.?, "comment") and f.startLine == 0 and f.endLine == 1) {
            saw_comment_fold = true;
        }
        if (f.startLine == 2 and f.endLine == 14) saw_struct_fold = true;
    }
    try std.testing.expect(saw_comment_fold);
    try std.testing.expect(saw_struct_fold);

    // 8. codeAction quick fix for ZIR unused local constant & unmutated var
    const qa_src =
        \\pub fn f() i32 {
        \\    const unused_val = 42;
        \\    var never_mut = 10;
        \\    return never_mut;
        \\}
    ;
    const qa_id = try ws.openDocument("file:///tmp/qa.zig", 1, qa_src);
    const qa_range: Transport.Range = .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 4, .character = 1 },
    };
    const actions = try codeAction(arena, &ws, qa_id, qa_range, &.{});
    var saw_discard_fix = false;
    var saw_const_fix = false;
    for (actions) |act| {
        if (std.mem.indexOf(u8, act.title, "unused_val") != null) {
            saw_discard_fix = true;
            try std.testing.expect(std.mem.indexOf(u8, act.edit.?.files[0].edits[0].newText, "_ = unused_val;") != null);
        }
        if (std.mem.eql(u8, act.title, "Change 'var' to 'const'")) {
            saw_const_fix = true;
            try std.testing.expectEqualStrings("const", act.edit.?.files[0].edits[0].newText);
        }
    }
    try std.testing.expect(saw_discard_fix);
    try std.testing.expect(saw_const_fix);

    // 9. Completion sortText ranking: local `total` sorts ahead of keyword `true`
    const ret_off: u32 = @intCast(std.mem.indexOf(u8, src, "return total").? + "return t".len);
    const ranked = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, ret_off));
    var total_sort: ?[]const u8 = null;
    var true_sort: ?[]const u8 = null;
    for (ranked.items) |it| {
        if (std.mem.eql(u8, it.label, "total")) total_sort = it.sortText;
        if (std.mem.eql(u8, it.label, "true")) true_sort = it.sortText;
    }
    try std.testing.expect(total_sort != null and true_sort != null);
    try std.testing.expect(std.mem.order(u8, total_sort.?, true_sort.?) == .lt);

    // 10. `@import("...")` completion suggests `std`, `builtin`, BSP module `my_mod`, and sibling `.zig` files
    const imp_doc = try ws.openDocument("file:///tmp/imp.zig", 1, "const m = @import(\"");
    const imp_comp = try completion(arena, &ws, imp_doc, .{ .line = 0, .character = 19 });
    var saw_std = false;
    var saw_my_mod = false;
    for (imp_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "std")) saw_std = true;
        if (std.mem.eql(u8, it.label, "my_mod")) saw_my_mod = true;
    }
    try std.testing.expect(saw_std and saw_my_mod);

    // 11. Sibling `.zig` file discovery via live `std.testing.io`
    var live_ws = Workspace.init(gpa, std.testing.io);
    defer live_ws.deinit();
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);
    const fake_src_path = try std.fs.path.join(gpa, &.{ cwd, "src", "main.zig" });
    defer gpa.free(fake_src_path);
    const fake_uri = try Transport.pathToUri(gpa, fake_src_path);
    defer gpa.free(fake_uri);

    const sib_doc = try live_ws.openDocument(fake_uri, 1, "const T = @import(\"Trans");
    const sib_comp = try completion(arena, &live_ws, sib_doc, .{ .line = 0, .character = 24 });
    var saw_transport = false;
    for (sib_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "Transport.zig") and it.kind == .file) saw_transport = true;
    }
    try std.testing.expect(saw_transport);

    // 12. Single-line function unused local quickfix inserts inline inside `{ ... }`
    const sl_id = try ws.openDocument("file:///tmp/sl.zig", 1, "pub fn f() void { const x = 1; }\n");
    const sl_actions = try codeAction(arena, &ws, sl_id, .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 0, .character = 32 },
    }, &.{});
    try std.testing.expect(sl_actions.len >= 1);
    try std.testing.expectEqualStrings(" _ = x;", sl_actions[0].edit.?.files[0].edits[0].newText);

    // 13. Enriched BSP CompilerDiagnostic spans & notes -> LSP Diagnostic + relatedInformation
    const note_path = try gpa.dupe(u8, "/tmp/full.zig");
    defer gpa.free(note_path);
    const note_msg = try gpa.dupe(u8, "declared here");
    defer gpa.free(note_msg);
    const notes = [_]BuildHost.DiagnosticNote{.{
        .file_path = note_path,
        .line = 2,
        .column = 10,
        .end_line = 2,
        .end_column = 15,
        .message = note_msg,
    }};
    const diag_path = try gpa.dupe(u8, "/tmp/full.zig");
    defer gpa.free(diag_path);
    const diag_msg = try gpa.dupe(u8, "type mismatch");
    defer gpa.free(diag_msg);
    const comp_diags = [_]BuildHost.CompilerDiagnostic{.{
        .file_path = diag_path,
        .line = 18,
        .column = 14,
        .end_line = 18,
        .end_column = 19,
        .message = diag_msg,
        .notes = @constCast(&notes),
    }};
    const enriched = try diagnostics(arena, &ws, id, &comp_diags);
    try std.testing.expectEqual(@as(usize, 1), enriched.len);
    try std.testing.expectEqual(@as(u32, 19), enriched[0].range.end.character);
    try std.testing.expect(enriched[0].relatedInformation != null);
    try std.testing.expectEqual(@as(usize, 1), enriched[0].relatedInformation.?.len);
    try std.testing.expectEqualStrings("declared here", enriched[0].relatedInformation.?[0].message);

    // 14. Contextual `.enum_tag` completion via `Workspace.resolveExpectedEnumContainer`
    const enum_src =
        \\pub const Color = enum {
        \\    /// Warm red.
        \\    red,
        \\    green,
        \\    blue,
        \\};
        \\pub fn pick() Color {
        \\    const c: Color = .
        \\    return c;
        \\}
    ;
    const enum_id = try ws.openDocument("file:///tmp/enum_comp.zig", 1, enum_src);
    const enum_doc = ws.getDoc(enum_id);
    const dot_after_eq: u32 = @intCast(std.mem.indexOf(u8, enum_src, "= .").? + 3);
    const enum_comp = try completion(arena, &ws, enum_id, enum_doc.line_index.byteOffsetToPosition(enum_src, dot_after_eq));
    var saw_red = false;
    var saw_green = false;
    var saw_blue = false;
    for (enum_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "red") and it.kind == .enum_member) saw_red = true;
        if (std.mem.eql(u8, it.label, "green") and it.kind == .enum_member) saw_green = true;
        if (std.mem.eql(u8, it.label, "blue") and it.kind == .enum_member) saw_blue = true;
    }
    try std.testing.expect(saw_red and saw_green and saw_blue);
}

test "Features Wave 2: semanticTokensRange, selectionRange, documentLink, codeLens, callHierarchy" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    try ws.setStdDir("/opt/zig/std");
    try ws.setModuleRoot("helper", "/tmp/helper.zig");

    const src =
        \\const std = @import("std");
        \\const helper = @import("helper");
        \\const data = @embedFile("data.txt");
        \\
        \\pub fn leaf(v: i32) i32 {
        \\    return v + 1;
        \\}
        \\
        \\pub fn mid(a: i32) i32 {
        \\    return leaf(a) + leaf(a + 1);
        \\}
        \\
        \\pub fn entry() i32 {
        \\    return mid(10);
        \\}
        \\
        \\test "leaf math works" {
        \\    _ = entry();
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/wave2.zig", 1, src);
    const doc = ws.getDoc(id);

    // 1. semanticTokensRange: viewport lines 4..6 only returns tokens in that range (fewer than full)
    const full_toks = try semanticTokens(arena, &ws, id);
    const range_toks = try semanticTokensRange(arena, &ws, id, .{
        .start = .{ .line = 4, .character = 0 },
        .end = .{ .line = 6, .character = 1 },
    });
    try std.testing.expect(range_toks.data.len > 0);
    try std.testing.expect(range_toks.data.len < full_toks.data.len);
    // First token in range_toks should have deltaLine == 4 (relative to line 0)
    try std.testing.expectEqual(@as(u32, 4), range_toks.data[0]);

    // 2. selectionRange: expanding from `v` inside `return v + 1;` walks token -> expr -> block -> fn -> file
    const v_off: u32 = @intCast(std.mem.indexOf(u8, src, "return v + 1").? + "return ".len);
    const v_pos = doc.line_index.byteOffsetToPosition(src, v_off);
    const srs = try selectionRange(arena, &ws, id, &.{v_pos});
    try std.testing.expectEqual(@as(usize, 1), srs.len);
    var depth: usize = 0;
    var cur: ?*const Transport.SelectionRange = &srs[0];
    while (cur) |sr| {
        depth += 1;
        cur = sr.parent;
    }
    try std.testing.expect(depth >= 4);

    // 3. documentLink finds `@import("std")`, `@import("helper")`, and `@embedFile("data.txt")`
    const links = try documentLink(arena, &ws, id);
    try std.testing.expectEqual(@as(usize, 3), links.len);
    var saw_std_link = false;
    var saw_helper_link = false;
    var saw_embed_link = false;
    for (links) |lnk| {
        const t = lnk.target orelse continue;
        if (std.mem.eql(u8, t, "file:///opt/zig/std/std.zig")) saw_std_link = true;
        if (std.mem.eql(u8, t, "file:///tmp/helper.zig")) saw_helper_link = true;
        if (std.mem.eql(u8, t, "file:///tmp/data.txt")) saw_embed_link = true;
    }
    try std.testing.expect(saw_std_link and saw_helper_link and saw_embed_link);

    // 4. codeLens emits runnable `zls.runTest` lens on `test "leaf math works"`
    const lenses = try codeLens(arena, &ws, id);
    try std.testing.expectEqual(@as(usize, 1), lenses.len);
    try std.testing.expectEqualStrings("zls.runTest", lenses[0].command.?.command);
    try std.testing.expectEqualStrings("leaf math works", lenses[0].command.?.arguments.?[1]);

    // 5. Call Hierarchy: prepare on `mid` -> incoming from `entry`, outgoing to `leaf` (2 call sites)
    const mid_off: u32 = @intCast(std.mem.indexOf(u8, src, "pub fn mid").? + "pub fn ".len);
    const mid_pos = doc.line_index.byteOffsetToPosition(src, mid_off);
    const items = try prepareCallHierarchy(arena, &ws, id, mid_pos);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("mid", items[0].name);

    const incoming = try incomingCalls(arena, &ws, items[0].uri, items[0].selectionRange.start);
    try std.testing.expectEqual(@as(usize, 1), incoming.len);
    try std.testing.expectEqualStrings("entry", incoming[0].from.name);
    try std.testing.expectEqual(@as(usize, 1), incoming[0].fromRanges.len);

    const outgoing = try outgoingCalls(arena, &ws, items[0].uri, items[0].selectionRange.start);
    try std.testing.expectEqual(@as(usize, 1), outgoing.len);
    try std.testing.expectEqualStrings("leaf", outgoing[0].to.name);
    try std.testing.expectEqual(@as(usize, 2), outgoing[0].fromRanges.len);

    // 6. Sibling-file `@import("` completion & `documentLink` match non-`build.zig` file-scoped edges
    //    (and do NOT leak `build.zig`-only dep edges into sibling files!).
    try ws.setModuleImportEdge("/proj/pkg_a/src/root.zig", "build_options", "/cache/pkg_a_opts.zig");
    try ws.setModuleImportEdge("/proj/pkg_b/src/root.zig", "build_options", "/cache/pkg_b_opts.zig");
    try ws.setModuleImportEdge("/proj/pkg_a/build.zig", "build_dep_only", "/deps/foo/build.zig");

    const sib_a = try ws.openDocument("file:///proj/pkg_a/src/foo.zig", 1, "const opts = @import(\"build_options\");\nconst x = @import(\"");
    const sib_links = try documentLink(arena, &ws, sib_a);
    try std.testing.expectEqual(@as(usize, 1), sib_links.len);
    try std.testing.expectEqualStrings("file:///cache/pkg_a_opts.zig", sib_links[0].target.?);

    const sib_comp = try completion(arena, &ws, sib_a, .{ .line = 1, .character = 19 });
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
    try std.testing.expect(saw_pkg_a_opts);
    try std.testing.expect(!saw_leaked_build_dep);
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
    const base_off: u32 = @intCast((std.mem.indexOf(u8, doc.source, needle) orelse return null) + sub_offset);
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

test "Features Wave 3: struct/switch completion, snippets, postfix, lazy resolve, fill cases/fields, organizeImports, fixAll, rich hover, capture inlay hints" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    // 1. Rich Hover: struct field preview + evaluated comptime value
    const hover_src =
        \\pub const answer = 20 + 22;
        \\pub const Config = struct {
        \\    host: []const u8,
        \\    port: u16 = 8080,
        \\    tls: bool = false,
        \\};
        \\pub fn use(c: Config) usize { _ = c; return answer; }
    ;
    const h_id = try ws.openDocument("file:///tmp/w3_hover.zig", 1, hover_src);
    const h_doc = ws.getDoc(h_id);

    const cfg_off: u32 = @intCast(std.mem.indexOf(u8, hover_src, "c: Config").? + 3);
    const cfg_hov = (try hover(arena, &ws, h_id, h_doc.line_index.byteOffsetToPosition(hover_src, cfg_off))).?;
    try std.testing.expect(std.mem.indexOf(u8, cfg_hov.contents.value, "host: []const u8") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_hov.contents.value, "port: u16 = 8080") != null);

    const ans_off: u32 = @intCast(std.mem.indexOf(u8, hover_src, "return answer").? + 7);
    const ans_hov = (try hover(arena, &ws, h_id, h_doc.line_index.byteOffsetToPosition(hover_src, ans_off))).?;
    try std.testing.expect(std.mem.indexOf(u8, ans_hov.contents.value, "*Value*: `42`") != null);

    // 2. Struct literal `.field = ` completion (required ranked ahead of defaulted, assigned omitted) + Fill Struct Fields code action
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
    const st_id = try ws.openDocument("file:///tmp/w3_struct.zig", 1, st_src);
    const st_doc = ws.getDoc(st_id);
    const st_dot_off: u32 = @intCast(std.mem.indexOf(u8, st_src, ", .").? + 3);
    const st_comp = try completionWithOptions(arena, &ws, st_id, st_doc.line_index.byteOffsetToPosition(st_src, st_dot_off), .{ .enable_snippets = true });
    var saw_host = false;
    var port_sort: ?[]const u8 = null;
    var timeout_sort: ?[]const u8 = null;
    var saw_port_snip = false;
    for (st_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "host")) saw_host = true;
        if (std.mem.eql(u8, it.label, "port")) {
            port_sort = it.sortText;
            if (it.insertText != null and std.mem.eql(u8, it.insertText.?, "port = $1")) saw_port_snip = true;
        }
        if (std.mem.eql(u8, it.label, "timeout_ms")) timeout_sort = it.sortText;
    }
    try std.testing.expect(!saw_host);
    try std.testing.expect(port_sort != null and timeout_sort != null);
    try std.testing.expect(std.mem.order(u8, port_sort.?, timeout_sort.?) == .lt);
    try std.testing.expect(saw_port_snip);

    // Fill missing struct fields code action on valid incomplete struct init
    const st_fill_src =
        \\pub const Pair = struct {
        \\    a: i32,
        \\    b: i32,
        \\    opt: bool = false,
        \\};
        \\pub fn f() Pair {
        \\    return .{ .a = 1 };
        \\}
    ;
    const st_fill_id = try ws.openDocument("file:///tmp/w3_st_fill.zig", 1, st_fill_src);
    const st_fill_doc = ws.getDoc(st_fill_id);
    const st_fill_off: u32 = @intCast(std.mem.indexOf(u8, st_fill_src, ".a = 1").?);
    const st_fill_pos = st_fill_doc.line_index.byteOffsetToPosition(st_fill_src, st_fill_off);
    const st_acts = try codeAction(arena, &ws, st_fill_id, .{ .start = st_fill_pos, .end = st_fill_pos }, &.{});
    var saw_fill_fields = false;
    for (st_acts) |act| {
        if (std.mem.indexOf(u8, act.title, "Fill missing struct fields (1)") != null) {
            saw_fill_fields = true;
            try std.testing.expect(std.mem.indexOf(u8, act.edit.?.files[0].edits[0].newText, ".b = undefined") != null);
        }
    }
    try std.testing.expect(saw_fill_fields);

    // 3. Pruned `switch` `.tag` completion + Fill Missing Switch Cases (tagged union with payload!)
    const sw_src =
        \\pub const Msg = union(enum) {
        \\    ping: void,
        \\    data: []const u8,
        \\    close: u16,
        \\};
        \\pub fn handle(m: Msg) void {
        \\    switch (m) {
        \\        .ping => {},
        \\        .
        \\    }
        \\}
    ;
    const sw_id = try ws.openDocument("file:///tmp/w3_sw.zig", 1, sw_src);
    const sw_doc = ws.getDoc(sw_id);
    const sw_dot_off: u32 = @intCast(std.mem.indexOf(u8, sw_src, "        .\n").? + "        .".len);
    const sw_comp = try completion(arena, &ws, sw_id, sw_doc.line_index.byteOffsetToPosition(sw_src, sw_dot_off));
    var saw_ping = false;
    var saw_data = false;
    var saw_close = false;
    for (sw_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "ping")) saw_ping = true;
        if (std.mem.eql(u8, it.label, "data")) saw_data = true;
        if (std.mem.eql(u8, it.label, "close")) saw_close = true;
    }
    try std.testing.expect(!saw_ping and saw_data and saw_close);

    const sw_clean_src =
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
    const sw_c_id = try ws.openDocument("file:///tmp/w3_sw_fill.zig", 1, sw_clean_src);
    const sw_c_doc = ws.getDoc(sw_c_id);
    const sw_c_off: u32 = @intCast(std.mem.indexOf(u8, sw_clean_src, ".ping").?);
    const sw_c_pos = sw_c_doc.line_index.byteOffsetToPosition(sw_clean_src, sw_c_off);
    const sw_acts = try codeAction(arena, &ws, sw_c_id, .{ .start = sw_c_pos, .end = sw_c_pos }, &.{});
    var saw_fill_sw = false;
    for (sw_acts) |act| {
        if (std.mem.indexOf(u8, act.title, "Fill missing switch cases (2)") != null) {
            saw_fill_sw = true;
            const txt = act.edit.?.files[0].edits[0].newText;
            try std.testing.expect(std.mem.indexOf(u8, txt, ".data => |payload|") != null);
            try std.testing.expect(std.mem.indexOf(u8, txt, ".close => |payload|") != null);
        }
    }
    try std.testing.expect(saw_fill_sw);

    // 4. Postfix completions (`.try`, `.if`, `.?`) + Snippet method placeholders (skipping `self`)
    const pf_src =
        \\pub const Box = struct {
        \\    pub fn add(self: Box, x: i32, y: i32) i32 { _ = self; return x + y; }
        \\};
        \\pub fn run(b: Box, opt: ?i32) void {
        \\    _ = b.
        \\    _ = opt.if
        \\}
    ;
    const pf_id = try ws.openDocument("file:///tmp/w3_pf.zig", 1, pf_src);
    const pf_doc = ws.getDoc(pf_id);
    const b_dot_off: u32 = @intCast(std.mem.indexOf(u8, pf_src, "b.\n").? + 2);
    const b_comp = try completionWithOptions(arena, &ws, pf_id, pf_doc.line_index.byteOffsetToPosition(pf_src, b_dot_off), .{ .enable_snippets = true });
    var saw_add_snip = false;
    var saw_try_postfix = false;
    for (b_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "add") and it.insertText != null and std.mem.eql(u8, it.insertText.?, "add(${1:x}, ${2:y})$0")) {
            saw_add_snip = true;
        }
        if (std.mem.eql(u8, it.label, "try") and it.textEdit != null and std.mem.eql(u8, it.textEdit.?.newText, "try b$0")) {
            saw_try_postfix = true;
        }
    }
    try std.testing.expect(saw_add_snip and saw_try_postfix);

    const opt_if_off: u32 = @intCast(std.mem.indexOf(u8, pf_src, "opt.if").? + "opt.if".len);
    const pf_if_comp = try completionWithOptions(arena, &ws, pf_id, pf_doc.line_index.byteOffsetToPosition(pf_src, opt_if_off), .{ .enable_snippets = true });
    var saw_if_postfix = false;
    for (pf_if_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "if") and it.textEdit != null and std.mem.startsWith(u8, it.textEdit.?.newText, "if (opt) |${1:v}|")) {
            saw_if_postfix = true;
        }
    }
    try std.testing.expect(saw_if_postfix);

    // 5. `source.organizeImports` + `source.fixAll` + pointless discard removal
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
    const org_id = try ws.openDocument("file:///tmp/w3_org.zig", 1, org_src);
    const org_acts = try codeAction(arena, &ws, org_id, .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 10, .character = 1 },
    }, &.{});
    var saw_organize = false;
    var saw_fix_all = false;
    for (org_acts) |act| {
        if (act.kind != null and std.mem.eql(u8, act.kind.?, "source.organizeImports")) {
            saw_organize = true;
            const txt = act.edit.?.files[0].edits[0].newText;
            const idx_std = std.mem.indexOf(u8, txt, "\"std\"").?;
            const idx_builtin = std.mem.indexOf(u8, txt, "\"builtin\"").?;
            const idx_pkg = std.mem.indexOf(u8, txt, "\"pkg\"").?;
            const idx_local = std.mem.indexOf(u8, txt, "\"local.zig\"").?;
            try std.testing.expect(idx_std < idx_builtin and idx_builtin < idx_pkg and idx_pkg < idx_local);
            try std.testing.expect(std.mem.indexOf(u8, txt, "// local import comment") != null);
        }
        if (act.kind != null and std.mem.eql(u8, act.kind.?, "source.fixAll")) {
            saw_fix_all = true;
            try std.testing.expect(act.edit.?.files[0].edits.len >= 2);
        }
    }
    try std.testing.expect(saw_organize and saw_fix_all);

    // 6. Capture inlay hints (`|v|` -> `: Item`) + redundant local var hint suppression
    const ih_src =
        \\pub const Item = struct { x: i32 };
        \\pub fn f(opt: ?Item) i32 {
        \\    const redundant = Item{ .x = 1 };
        \\    const lit = 42;
        \\    const cast_val = @as(i32, 3);
        \\    if (opt) |v| {
        \\        return v.x + redundant.x + lit + cast_val;
        \\    }
        \\    return 0;
        \\}
    ;
    const ih_id = try ws.openDocument("file:///tmp/w3_ih.zig", 1, ih_src);
    const ih_hints = try inlayHintWithOptions(arena, &ws, ih_id, .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 9, .character = 1 },
    }, .{});
    var saw_capture_item = false;
    var saw_redundant_var = false;
    for (ih_hints) |h| {
        if (h.kind == .type and h.position.line == 5 and std.mem.eql(u8, h.label, ": Item")) saw_capture_item = true;
        if (h.kind == .type and (h.position.line == 2 or h.position.line == 3 or h.position.line == 4)) saw_redundant_var = true;
    }
    try std.testing.expect(saw_capture_item);
    try std.testing.expect(!saw_redundant_var);

    // 7. Lazy `completionItemResolve` on large struct (>16 members)
    const big_src =
        \\pub const Big = struct {
        \\    /// Documented field alpha.
        \\    f01: i32, f02: i32, f03: i32, f04: i32, f05: i32, f06: i32,
        \\    f07: i32, f08: i32, f09: i32, f10: i32, f11: i32, f12: i32,
        \\    f13: i32, f14: i32, f15: i32, f16: i32, f17: i32,
        \\};
        \\pub fn use(b: Big) void { _ = b. }
    ;
    const big_id = try ws.openDocument("file:///tmp/w3_big.zig", 1, big_src);
    const big_doc = ws.getDoc(big_id);
    const big_dot: u32 = @intCast(std.mem.indexOf(u8, big_src, "b. }").? + 2);
    const big_comp = try completion(arena, &ws, big_id, big_doc.line_index.byteOffsetToPosition(big_src, big_dot));
    var f01_data: ?Transport.CompletionResolveData = null;
    for (big_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "f01")) {
            try std.testing.expectEqual(@as(?Transport.MarkupContent, null), it.documentation);
            f01_data = it.data;
        }
    }
    try std.testing.expect(f01_data != null);
    const resolved_doc = (try completionItemResolve(arena, &ws, f01_data.?.docId, f01_data.?.declIndex)).?;
    try std.testing.expect(std.mem.indexOf(u8, resolved_doc.value, "Documented field alpha.") != null);
}
