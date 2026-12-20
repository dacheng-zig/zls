//! LSP hover, signatureHelp, and inlayHint providers.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const Transport = @import("../Transport.zig");
const Workspace = @import("../Workspace.zig");
const common = @import("common.zig");
const FeatureOptions = common.FeatureOptions;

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

    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse {
        // Fallback for ad-hoc `error.<Name>` literals (e.g. in inferred `!T` functions without
        // a named `error{ Name }` declaration): still show exact Zig type and ABI layout.
        if (Workspace.findTokenAtOffset(tree, offset)) |tok| {
            if (tok >= 2 and
                tree.tokenTag(tok) == .identifier and
                tree.tokenTag(tok - 1) == .period and
                tree.tokenTag(tok - 2) == .keyword_error)
            {
                const err_name = Workspace.stripQuotedIdent(tree.tokenSlice(tok));
                const fmt_name = try common.formatZigIdent(arena, err_name);
                var md: std.ArrayList(u8) = .empty;
                try md.appendSlice(arena, try arena.print(
                    "```zig\nerror.{s}\n```\n\n*Resolved*: `error{{{s}}}`",
                    .{ fmt_name, fmt_name },
                ));
                if (try ws.computeTypeLayout(.{ .primitive = "anyerror" })) |layout| {
                    try md.appendSlice(arena, try arena.print(
                        "\n\n*Layout*: `size = {d}, align = {d}`",
                        .{ layout.size, layout.alignment },
                    ));
                }
                return .{
                    .contents = .{ .value = md.items },
                    .range = doc.tokenRange(tok),
                };
            }
        }
        return null;
    };
    switch (target) {
        .file_root => |target_doc_id| {
            const tdoc = ws.getDoc(target_doc_id);
            const md = try arena.print("```zig\n// module file\n\"{s}\"\n```", .{tdoc.path});
            return .{ .contents = .{ .value = md } };
        },
        .decl => |sym| {
            const ttree = try ws.ensureAst(sym.doc_id);
            const tidx = try ws.ensureIndex(sym.doc_id);
            const decl = tidx.decls[@backingInt(sym.decl_index)];
            const is_err_member = Workspace.isErrorSetMember(ttree, decl);

            const sig = try formatHoverSignature(arena, ws, ttree, tidx, sym.doc_id, decl, sym.env_id);
            const doc_comment = try Workspace.extractDeclDocComment(arena, ttree, decl);
            const resolved_ty = try ws.resolveDeclTypeWithEnv(sym.doc_id, sym.decl_index, sym.env_id);
            const ty_note: ?[]const u8 = if (is_err_member)
                try arena.print("error{{{s}}}", .{try common.formatZigIdent(arena, decl.name)})
            else
                resolved_ty.formatBrief(arena);
            const layout_ty: Workspace.ResolvedType = if (is_err_member) .{ .primitive = "anyerror" } else resolved_ty;

            var md: std.ArrayList(u8) = .empty;
            try md.appendSlice(arena, "```zig\n");
            try md.appendSlice(arena, sig);
            try md.appendSlice(arena, "\n```");
            if (ty_note) |note| {
                try md.appendSlice(arena, "\n\n*Resolved*: `");
                try md.appendSlice(arena, note);
                try md.appendSlice(arena, "`");
            }
            if (decl.kind != .function and decl.kind != .import_alias and decl.kind != .test_block and
                layout_ty != .unknown and layout_ty != .function)
            {
                if (try ws.computeTypeLayout(layout_ty)) |layout| {
                    const approx = if (!layout.is_exact) " (auto estimate)" else "";
                    if (layout.padding > 0) {
                        try md.appendSlice(arena, try arena.print(
                            "\n\n*Layout*: `size = {d}, align = {d}, padding = {d}`{s}",
                            .{ layout.size, layout.alignment, layout.padding, approx },
                        ));
                    } else {
                        try md.appendSlice(arena, try arena.print(
                            "\n\n*Layout*: `size = {d}, align = {d}`{s}",
                            .{ layout.size, layout.alignment, approx },
                        ));
                    }
                }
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
    ws: *Workspace,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    doc_id: Workspace.DocId,
    decl: Workspace.Decl,
    env_id: Workspace.TypeEnvId,
) ![]const u8 {
    switch (decl.kind) {
        .enum_field => {
            if (Workspace.isErrorSetMember(tree, decl)) {
                const member_name = try common.formatZigIdent(arena, decl.name);
                if (Workspace.findDeclOwningScope(index, decl.scope)) |owner_idx| {
                    const owner_name = try common.formatZigIdent(arena, index.decls[@backingInt(owner_idx)].name);
                    return try arena.print("{s}.{s}", .{ owner_name, member_name });
                }
                return try arena.print("error.{s}", .{member_name});
            }
            return try formatDeclSignatureWithEnv(arena, ws, tree, index, doc_id, decl, env_id);
        },
        .constant, .type_struct, .type_enum, .type_union => {
            const bs = decl.body_scope.unwrap() orelse return try formatDeclSignatureWithEnv(arena, ws, tree, index, doc_id, decl, env_id);
            const s = index.scopes[@backingInt(bs)];
            const is_error_set = s.kind == .error_set;
            if (decl.kind == .constant and !is_error_set) {
                return try formatDeclSignatureWithEnv(arena, ws, tree, index, doc_id, decl, env_id);
            }
            const members = index.scopeDecls(bs);

            const kw: []const u8 = if (is_error_set) "error" else switch (decl.kind) {
                .type_struct => "struct",
                .type_enum => "enum",
                .type_union => "union",
                else => unreachable,
            };
            var header_kw: []const u8 = kw;
            if (!is_error_set) {
                if (s.node.unwrap()) |cnode| {
                    var cbuf: [2]Ast.Node.Index = undefined;
                    if (tree.fullContainerDecl(&cbuf, cnode)) |cd| {
                        const layout_prefix: []const u8 = if (cd.layout_token) |lt| switch (tree.tokenTag(lt)) {
                            .keyword_extern => "extern ",
                            .keyword_packed => "packed ",
                            else => "",
                        } else "";
                        if (cd.ast.arg.unwrap()) |arg_n| {
                            const arg_src = std.mem.trim(u8, tree.getNodeSource(arg_n), " \t\r\n");
                            header_kw = try arena.print("{s}{s}({s})", .{ layout_prefix, kw, arg_src });
                        } else if (cd.ast.enum_token != null) {
                            header_kw = try arena.print("{s}{s}(enum)", .{ layout_prefix, kw });
                        } else if (layout_prefix.len > 0) {
                            header_kw = try arena.print("{s}{s}", .{ layout_prefix, kw });
                        }
                    }
                }
            }

            var preview_count: usize = 0;
            var total_fields: usize = 0;
            for (members) |m| {
                if (m.kind == .container_field or m.kind == .enum_field) total_fields += 1;
            }
            if (total_fields == 0) return try formatDeclSignatureWithEnv(arena, ws, tree, index, doc_id, decl, env_id);

            var out: std.ArrayList(u8) = .empty;
            const brace_sep: []const u8 = if (is_error_set) "" else " ";
            try out.appendSlice(arena, try arena.print("{s}const {s} = {s}{s}{{\n", .{
                if (decl.is_pub) "pub " else "",
                try common.formatZigIdent(arena, decl.name),
                header_kw,
                brace_sep,
            }));
            const max_preview: usize = 8;
            for (members) |m| {
                if (m.kind != .container_field and m.kind != .enum_field) continue;
                if (preview_count >= max_preview) break;
                const one_line: []const u8 = if (is_error_set)
                    try common.formatZigIdent(arena, m.name)
                else blk: {
                    const raw_field = if (env_id != .none)
                        try expandNodeSourceWithEnv(arena, ws, tree, index, doc_id, m, env_id, m.node)
                    else
                        tree.getNodeSource(m.node);
                    const line = std.mem.trim(u8, raw_field, " \t\r\n,");
                    break :blk if (std.mem.findScalar(u8, line, '\n')) |nl|
                        std.mem.trimEnd(u8, line[0..nl], " \t")
                    else
                        line;
                };
                try out.appendSlice(arena, try arena.print("    {s},\n", .{one_line}));
                preview_count += 1;
            }
            if (total_fields > preview_count) {
                try out.appendSlice(arena, try arena.print("    // ... +{d} more\n", .{total_fields - preview_count}));
            }
            try out.appendSlice(arena, "}");
            return out.items;
        },
        else => return try formatDeclSignatureWithEnv(arena, ws, tree, index, doc_id, decl, env_id),
    }
}

fn formatDeclSignatureWithEnv(
    arena: Allocator,
    ws: *Workspace,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    doc_id: Workspace.DocId,
    decl: Workspace.Decl,
    env_id: Workspace.TypeEnvId,
) ![]const u8 {
    if (env_id == .none) return try common.formatDeclSignature(arena, tree, decl);
    switch (decl.kind) {
        .function => {
            const proto_node = if (tree.nodeTag(decl.node) == .fn_decl)
                tree.nodeData(decl.node).node_and_node[0]
            else
                decl.node;
            const expanded = try expandNodeSourceWithEnv(arena, ws, tree, index, doc_id, decl, env_id, proto_node);
            return std.mem.trim(u8, expanded, " \t\r\n");
        },
        .parameter => {
            if (decl.type_node.unwrap()) |tn| {
                const expanded_ty = try expandNodeSourceWithEnv(arena, ws, tree, index, doc_id, decl, env_id, tn);
                return try arena.print("{s}: {s}", .{ decl.name, std.mem.trim(u8, expanded_ty, " \t\r\n") });
            }
            return try arena.print("{s}: anytype", .{decl.name});
        },
        .container_field, .constant, .variable => {
            const expanded = try expandNodeSourceWithEnv(arena, ws, tree, index, doc_id, decl, env_id, decl.node);
            const raw = std.mem.trim(u8, expanded, " \t\r\n");
            if (std.mem.findScalar(u8, raw, '\n')) |nl| {
                return try arena.print("{s} ...", .{std.mem.trimEnd(u8, raw[0..nl], " \t")});
            }
            return raw;
        },
        else => return try common.formatDeclSignature(arena, tree, decl),
    }
}

/// Substitutes bound generic `TypeEnv` type parameters (and local container type aliases referencing
/// them) inside an AST node's source text while preserving exact formatting and never renaming the
/// declaration itself, parameter/field names before `:`, or member identifiers after `.`.
fn expandNodeSourceWithEnv(
    arena: Allocator,
    ws: *Workspace,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    doc_id: Workspace.DocId,
    decl: Workspace.Decl,
    env_id: Workspace.TypeEnvId,
    node: Ast.Node.Index,
) ![]const u8 {
    const first_tok = tree.firstToken(node);
    const last_tok = tree.lastToken(node);
    const start_byte = tree.tokenStart(first_tok);
    const end_byte = tree.tokenStart(last_tok) + @as(u32, @intCast(tree.tokenSlice(last_tok).len));

    var out: std.ArrayList(u8) = .empty;
    var cursor: u32 = start_byte;
    var changed = false;

    var t: Ast.TokenIndex = first_tok;
    while (t <= last_tok) : (t += 1) {
        if (tree.tokenTag(t) != .identifier) continue;
        if (t == decl.name_token) continue;
        if (t > first_tok and tree.tokenTag(t - 1) == .period) continue;
        if (t + 1 <= last_tok and tree.tokenTag(t + 1) == .colon) continue;

        const tok_name = Workspace.stripQuotedIdent(tree.tokenSlice(t));
        const replacement = try lookupHoverTypeSubstitution(arena, ws, index, doc_id, decl, env_id, tok_name) orelse continue;
        if (std.mem.eql(u8, replacement, tok_name)) continue;

        const tok_start = tree.tokenStart(t);
        const tok_end = tok_start + @as(u32, @intCast(tree.tokenSlice(t).len));
        if (tok_start < cursor or tok_end > end_byte) continue;

        try out.appendSlice(arena, tree.source[cursor..tok_start]);
        try out.appendSlice(arena, replacement);
        cursor = tok_end;
        changed = true;
    }

    if (!changed) return try arena.dupe(u8, tree.source[start_byte..end_byte]);
    if (cursor < end_byte) try out.appendSlice(arena, tree.source[cursor..end_byte]);
    return out.items;
}

fn lookupHoverTypeSubstitution(
    arena: Allocator,
    ws: *Workspace,
    index: *const Workspace.DocumentIndex,
    doc_id: Workspace.DocId,
    decl: Workspace.Decl,
    env_id: Workspace.TypeEnvId,
    tok_name: []const u8,
) !?[]const u8 {
    // 1. Direct `TypeEnv` generic parameter binding (e.g. `RowT` -> `User`, `StateField` -> `*AppState`).
    if (ws.lookupTypeEnvBinding(env_id, tok_name)) |bound_ty| {
        if (formatConcreteDisplayType(arena, bound_ty)) |disp| return disp;
    }
    // 2. Local container type alias referencing bound params (e.g. `const Row = Schema;`, `const Elem = T;`),
    //    skipping `Self` to keep `self: Self` idiomatic and NEVER substituting value constants (`const N = 16;`).
    if ((decl.kind == .function or decl.kind == .container_field) and !std.mem.eql(u8, tok_name, "Self")) {
        if (Workspace.lookupInScopeChain(index, decl.scope, tok_name)) |alias_idx| {
            const alias_decl = index.decls[@backingInt(alias_idx)];
            if (alias_decl.kind == .constant and alias_decl.body_scope == .none and
                try ws.isDeclTypeOrNamespace(doc_id, alias_idx))
            {
                const alias_ty = try ws.resolveDeclTypeWithEnv(doc_id, alias_idx, env_id);
                if (formatConcreteDisplayType(arena, alias_ty)) |disp| {
                    if (!std.mem.eql(u8, disp, tok_name)) return disp;
                }
            }
        }
    }
    return null;
}

fn formatConcreteDisplayType(arena: Allocator, ty: Workspace.ResolvedType) ?[]const u8 {
    const raw = ty.formatBrief(arena) orelse return null;
    if (std.mem.eql(u8, raw, "type") or std.mem.eql(u8, raw, "container")) return null;
    return raw;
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
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    // 1. Primary path: delegate call-site + method-receiver resolution to `Workspace`.
    if (try ws.resolveCallSiteAt(doc_id, offset)) |call_site| {
        if (try ws.getFnSignatureInfo(arena, call_site.callee, call_site.is_method_call)) |sig| {
            const ttree = try ws.ensureAst(sig.doc_id);
            const tidx = try ws.ensureIndex(sig.doc_id);
            const decl = tidx.decls[@backingInt(sig.decl_index)];
            const doc_comment = try Workspace.extractDeclDocComment(arena, ttree, decl);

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

    // 2. Fallback: `@builtin(...)` signature help via Workspace (handles grouped `(expr)`).
    const call_ctx = (try ws.resolveBuiltinCallSiteAt(doc_id, offset)) orelse return null;
    const bname = call_ctx.name;
    const info = std.zig.BuiltinFn.list.get(bname) orelse return null;
    var p_infos: ?[]Transport.ParameterInformation = null;
    var active_param: u32 = call_ctx.active_arg;
    const label: []const u8 = if (info.param_count) |c| blk: {
        var lbuf: std.ArrayList(u8) = .empty;
        try lbuf.appendSlice(arena, bname);
        try lbuf.append(arena, '(');
        const plist = try arena.alloc(Transport.ParameterInformation, c);
        for (0..c) |pi| {
            if (pi > 0) try lbuf.appendSlice(arena, ", ");
            const plabel = try arena.print("arg{d}", .{pi});
            try lbuf.appendSlice(arena, plabel);
            plist[pi] = .{ .label = plabel };
        }
        try lbuf.append(arena, ')');
        p_infos = plist;
        if (c == 0) active_param = 0 else if (active_param >= c) active_param = @intCast(c - 1);
        break :blk lbuf.items;
    } else try arena.print("{s}(...)", .{bname});
    const sigs = try arena.alloc(Transport.SignatureInformation, 1);
    sigs[0] = .{
        .label = label,
        .documentation = .{ .value = "Zig 0.17 compiler builtin" },
        .parameters = p_infos,
        .activeParameter = active_param,
    };
    return .{
        .signatures = sigs,
        .activeSignature = 0,
        .activeParameter = active_param,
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

// -----------------------------------------------------------------------------
// Inlay Hints (Inferred Local Types, Capture Types, Concise Call Parameter Hints)
// -----------------------------------------------------------------------------

pub fn inlayHint(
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

    // `#2174`: collect `// zig fmt: off` .. `// zig fmt: on` line spans to suppress hints inside them
    // (ignoring `\\ // zig fmt: off` inside multiline string tokens).
    const fmt_off_spans = try collectFmtOffLineSpans(arena, doc, tree, range.end.line);

    var out: std.ArrayList(Transport.InlayHint) = .empty;

    // 1. Inferred local `const`/`var` types + capture types (`|v|`, `|item|`) clipped to viewport scopes.
    if (opts.inlay_hints_show_variable_type_hints or opts.inlay_hints_show_capture_types) {
        for (index.scopes, 0..) |sc, si| {
            if (sc.kind != .function and sc.kind != .block and sc.kind != .test_decl) continue;
            if (sc.end_byte < start_byte or sc.start_byte > end_byte) continue;
            if (sc.decls_len == 0) continue;

            const sidx: Workspace.ScopeIndex = @fromBackingInt(@as(u32, @intCast(si)));
            for (index.scopeDecls(sidx), 0..) |decl, off| {
                const di_usize: usize = sc.decls_start + off;
                if (std.mem.eql(u8, decl.name, "_")) continue;

                const is_capture = decl.kind == .capture;
                const is_local_var = (decl.kind == .constant or decl.kind == .variable);
                if (!is_capture and !is_local_var) continue;
                if (is_capture and !opts.inlay_hints_show_capture_types) continue;
                if (is_local_var and !opts.inlay_hints_show_variable_type_hints) continue;

                if (is_local_var) {
                    if (decl.type_node != .none or decl.init_node == .none) continue;
                    if (decl.init_node.unwrap()) |init_n| {
                        if (isRedundantVarInitHint(tree, init_n)) continue;
                    }
                }

                const name_start = tree.tokenStart(decl.name_token);
                if (name_start < start_byte or name_start > end_byte) continue;

                const name_range = doc.tokenRange(decl.name_token);
                if (isLineInSpans(fmt_off_spans, name_range.end.line)) continue;

                const decl_idx: Workspace.DeclIndex = @fromBackingInt(@as(u32, @intCast(di_usize)));
                // Suppress misleading value-type hints on type/namespace aliases (`const MyT = Foo;`).
                if (decl.kind == .constant and try ws.isDeclTypeOrNamespace(doc_id, decl_idx)) continue;
                const resolved_ty = try ws.resolveDeclType(doc_id, decl_idx);
                if (resolved_ty == .unknown or resolved_ty == .function) continue;
                const raw_ty_str = resolved_ty.formatBrief(arena) orelse continue;
                const ty_str = try truncateInlayLabel(arena, raw_ty_str, 48);

                const type_loc: ?Transport.Location = if (try ws.resolveTypeTarget(resolved_ty)) |t|
                    try common.cursorTargetToLocation(ws, t)
                else
                    null;
                const label: Transport.InlayHintLabel = if (type_loc) |loc| blk: {
                    const parts = try arena.alloc(Transport.InlayHintLabelPart, 2);
                    parts[0] = .{ .value = ": " };
                    parts[1] = .{
                        .value = ty_str,
                        .location = loc,
                    };
                    break :blk .{ .parts = parts };
                } else .{
                    .string = try arena.print(": {s}", .{ty_str}),
                };

                try out.append(arena, .{
                    .position = name_range.end,
                    .label = label,
                    .kind = .type,
                });
            }
        }
    }

    // 2. Concise parameter hints on call sites within `range`.
    if (opts.inlay_hints_show_parameter_name) {
        const tok_starts = tree.tokens.items(.start);
        const main_tokens = tree.nodes.items(.main_token);
        const node_tags = tree.nodes.items(.tag);
        for (1..tree.nodes.len) |ni_usize| {
            switch (node_tags[ni_usize]) {
                .call_one, .call_one_comma, .call, .call_comma => {},
                else => continue,
            }
            // O(1) viewport pre-check using call's `(` main token before walking `firstToken`/`lastToken`.
            const lp_tok = main_tokens[ni_usize];
            if (lp_tok < tok_starts.len) {
                const lp_byte = tok_starts[lp_tok];
                if (lp_byte > end_byte) continue;
            }
            const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni_usize)));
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
            if (call_site.lparen_offset != tree.tokenStart(call.ast.lparen)) continue;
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

                const arg_pos = doc.line_index.byteOffsetToPosition(doc.source, arg_byte);
                if (isLineInSpans(fmt_off_spans, arg_pos.line)) continue;

                try out.append(arena, .{
                    .position = arg_pos,
                    .label = .{ .string = try arena.print("{s}:", .{pname}) },
                    .kind = .parameter,
                    .paddingRight = true,
                });
            }
        }
    }

    return out.items;
}

const LineSpan = struct {
    start_line: u32,
    end_line: u32,
};

fn collectFmtOffLineSpans(arena: Allocator, doc: *const Workspace.Document, tree: *const Ast, max_line: u32) ![]const LineSpan {
    const line_count = doc.line_index.lineCount();
    const scan_limit: usize = @min(line_count, @as(usize, max_line) + 1);
    var spans: std.ArrayList(LineSpan) = .empty;
    var off_start: ?u32 = null;

    for (0..scan_limit) |li_usize| {
        const line: u32 = @intCast(li_usize);
        const raw_line = doc.lineSlice(line);
        const trimmed = std.mem.trim(u8, raw_line, " \t\r\n");
        if (std.mem.startsWith(u8, trimmed, "//")) {
            const comment_off = doc.line_index.line_starts[line] + @as(u32, @intCast(raw_line.len - std.mem.trimStart(u8, raw_line, " \t").len));
            if (Workspace.findTokenAtOffset(tree, comment_off)) |tok| {
                if (tree.tokenTag(tok) == .multiline_string_literal_line) continue;
            }
            const body = std.mem.trim(u8, trimmed[2..], " \t");
            if (std.mem.eql(u8, body, "zig fmt: off")) {
                if (off_start == null) off_start = line;
            } else if (std.mem.eql(u8, body, "zig fmt: on")) {
                if (off_start) |st| {
                    try spans.append(arena, .{ .start_line = st, .end_line = line });
                    off_start = null;
                }
            }
        }
    }
    if (off_start) |st| {
        try spans.append(arena, .{ .start_line = st, .end_line = line_count });
    }
    return spans.items;
}

fn isLineInSpans(spans: []const LineSpan, line: u32) bool {
    for (spans) |sp| {
        if (line >= sp.start_line and line <= sp.end_line) return true;
    }
    return false;
}

fn truncateInlayLabel(arena: Allocator, label: []const u8, max_bytes: usize) ![]const u8 {
    if (label.len <= max_bytes) return label;
    // Reserve 3 bytes for UTF-8 ellipsis `…` (`\xe2\x80\xa6`), backing off to a valid UTF-8 boundary.
    var cut = if (max_bytes > 3) max_bytes - 3 else 0;
    while (cut > 0 and (label[cut] & 0xC0) == 0x80) : (cut -= 1) {}
    return try arena.print("{s}\xe2\x80\xa6", .{label[0..cut]});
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
        .negation => tree.nodeTag(tree.nodeData(init_node).node) == .number_literal,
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
        .identifier => std.mem.eql(u8, Workspace.stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(arg_node))), pname),
        .field_access => std.mem.eql(u8, Workspace.stripQuotedIdent(tree.tokenSlice(tree.nodeData(arg_node).node_and_token[1])), pname),
        .address_of => argMatchesParamName(tree, tree.nodeData(arg_node).node, pname),
        else => false,
    };
}

fn testInlayLabelText(arena: Allocator, label: Transport.InlayHintLabel) ![]const u8 {
    return switch (label) {
        .string => |s| s,
        .parts => |parts| blk: {
            var buf: std.ArrayList(u8) = .empty;
            for (parts) |p| try buf.appendSlice(arena, p.value);
            break :blk buf.items;
        },
    };
}

test "features.hover: inlayHint config switches, argMatchesParamName suppression, method self-shift, and signatureHelp clamp" {
    const test_util = @import("../test_util.zig");
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Point = struct {
        \\    x: i32,
        \\    /// Scales this point.
        \\    pub fn scale(self: Point, factor: i32, bias: i32) Point {
        \\        return .{ .x = self.x * factor + bias };
        \\    }
        \\};
        \\pub fn add(lhs: i32, rhs: i32) i32 { return lhs + rhs; }
        \\pub fn demo(p: Point, opt: ?u32, lhs: i32) void {
        \\    const total = add(lhs, 42);
        \\    const scaled = p.scale(2, 3);
        \\    if (opt) |val| {
        \\        _ = .{ total, scaled, val };
        \\    }
        \\}
    ;
    const id = try ws.openDocument("file:///tmp/hover_opts.zig", 1, src);
    const doc = ws.getDoc(id);
    const full_range: Transport.Range = .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 16, .character = 0 },
    };

    // 1. Default options emit variable (`: i32`), capture (`: u32`), and non-matching parameter (`rhs:`, `factor:`, `bias:`) hints,
    // while suppressing `lhs:` because the argument identifier matches the parameter name `lhs`.
    const all_hints = try inlayHint(arena, &ws, id, full_range, .{});
    var saw_var = false;
    var saw_cap = false;
    var saw_rhs = false;
    var saw_factor = false;
    var saw_lhs = false;
    for (all_hints) |h| {
        const txt = try testInlayLabelText(arena, h.label);
        if (std.mem.eql(u8, txt, ": i32")) saw_var = true;
        if (std.mem.eql(u8, txt, ": u32")) saw_cap = true;
        if (std.mem.eql(u8, txt, "rhs:")) saw_rhs = true;
        if (std.mem.eql(u8, txt, "factor:")) saw_factor = true;
        if (std.mem.eql(u8, txt, "lhs:")) saw_lhs = true;
    }
    try std.testing.expect(saw_var and saw_cap and saw_rhs and saw_factor and !saw_lhs);

    // 2. Method call `p.scale(2, 3)` shifts activeParameter past `self`.
    const method_arg2_off: u32 = @intCast(std.mem.find(u8, src, "p.scale(2, 3)").? + "p.scale(2, ".len);
    const method_sig = (try signatureHelp(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, method_arg2_off))).?;
    try std.testing.expectEqual(@as(?u32, 2), method_sig.activeParameter);
    try std.testing.expect(method_sig.signatures[0].documentation != null);

    // 3. Disabling each inlayHint flag individually removes only that hint category.
    const no_var = try inlayHint(arena, &ws, id, full_range, .{ .inlay_hints_show_variable_type_hints = false });
    for (no_var) |h| {
        try std.testing.expect(std.mem.find(u8, try testInlayLabelText(arena, h.label), "i32") == null);
    }

    const no_param = try inlayHint(arena, &ws, id, full_range, .{ .inlay_hints_show_parameter_name = false });
    for (no_param) |h| {
        try std.testing.expect(h.kind != .parameter);
    }

    const no_cap = try inlayHint(arena, &ws, id, full_range, .{ .inlay_hints_show_capture_types = false });
    for (no_cap) |h| {
        try std.testing.expect(std.mem.find(u8, try testInlayLabelText(arena, h.label), "u32") == null);
    }

    // 4. signatureHelp clamps activeParameter when cursor is past the last declared parameter (3rd arg of 2-arg fn).
    const clamp_fx = try test_util.parseCursor(gpa,
        \\pub fn pair(a: u32, b: u32) void { _ = .{ a, b }; }
        \\pub fn caller() void {
        \\    pair(1, 2, <|>3);
        \\}
    , "<|>");
    defer clamp_fx.deinit(gpa);
    const cid = try ws.openDocument("file:///tmp/sig_clamp.zig", 1, clamp_fx.source);
    const cpos = ws.getDoc(cid).line_index.byteOffsetToPosition(clamp_fx.source, clamp_fx.offset);
    const sig = (try signatureHelp(arena, &ws, cid, cpos)).?;
    try std.testing.expectEqual(@as(u32, 1), sig.activeParameter.?);
}

test "features.hover: preserves extern/enum/const-N display, builtin @as signatureHelp, and fmt:off comment/multiline-string immunity" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    // 12. Hover preserves `extern struct` / `enum(u8)` and does not turn value constant `const N = 16;` into `[comptime_int]u8`.
    {
        const uri = "file:///tmp/r5_hover.zig";
        const src =
            \\pub const Flags = enum(u8) { a = 1, b = 2 };
            \\pub fn Buf(comptime T: type) type {
            \\    return struct {
            \\        const N = 16;
            \\        pub fn items(self: *const @This()) [N]T { _ = self; unreachable; }
            \\    };
            \\}
            \\pub fn use(b: Buf(u8)) void { _ = b.items(); }
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const doc = ws.getDoc(id);
        const flags_hov = (try hover(arena, &ws, id, .{ .line = 0, .character = 10 })).?;
        try std.testing.expect(std.mem.find(u8, flags_hov.contents.value, "enum(u8)") != null);
        const items_off: u32 = @intCast(std.mem.find(u8, src, "b.items").? + 2);
        const items_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, items_off))).?;
        try std.testing.expect(std.mem.find(u8, items_hov.contents.value, "[N]u8") != null);
        try std.testing.expect(std.mem.find(u8, items_hov.contents.value, "comptime_int") == null);
    }

    // `// zig fmt: offline` must NOT disable inlay hints, and explicit struct-init/@as/literals suppress redundant var hints.
    {
        const src =
            \\// zig fmt: offline
            \\pub const Item = struct { x: i32 };
            \\pub fn make() i32 { return 7; }
            \\pub fn demo() void {
            \\    const v = make();
            \\    const neg = -42;
            \\    const redundant = Item{ .x = 1 };
            \\    const cast_val = @as(i32, 3);
            \\    _ = .{ v, neg, redundant, cast_val };
            \\}
        ;
        const id = try ws.openDocument("file:///tmp/hover_fmt_offline.zig", 1, src);
        const hints = try inlayHint(arena, &ws, id, .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 12, .character = 0 } }, .{});
        var saw_v = false;
        var saw_redundant = false;
        for (hints) |h| {
            if (h.position.line == 4) saw_v = true;
            if (h.position.line >= 5 and h.position.line <= 7) saw_redundant = true;
        }
        try std.testing.expect(saw_v and !saw_redundant);
    }
    // Builtin `@as(` signatureHelp populates parameters & multiline string `\\ // zig fmt: off` does NOT suppress inlayHint.
    {
        const src =
            \\fn computeSeed() u32 { return 7; }
            \\pub fn demo() u32 {
            \\    const banner =
            \\        \\hello
            \\        \\ // zig fmt: off
            \\        \\world
            \\    ;
            \\    _ = banner;
            \\    const count = computeSeed();
            \\    return @as(u32, count);
            \\}
        ;
        const id = try ws.openDocument("file:///tmp/hover_builtin_ml.zig", 1, src);
        const doc = ws.getDoc(id);
        const as_second_arg: u32 = @intCast(std.mem.find(u8, src, "count);").?);
        const sh = (try signatureHelp(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, as_second_arg))).?;
        try std.testing.expectEqual(@as(?u32, 1), sh.activeParameter);
        try std.testing.expect(sh.signatures[0].parameters != null);
        try std.testing.expectEqual(@as(usize, 2), sh.signatures[0].parameters.?.len);

        const hints = try inlayHint(arena, &ws, id, .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 12, .character = 0 } }, .{});
        var saw_count_hint = false;
        for (hints) |h| {
            if (std.mem.find(u8, try testInlayLabelText(arena, h.label), "u32") != null) saw_count_hint = true;
        }
        try std.testing.expect(saw_count_hint);
    }
}

test "features.hover: rich hover (fields, error sets, ad-hoc error, comptime value, ABI layout, generic expansion)" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Struct field preview + evaluated comptime value.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const src =
            \\pub const answer = 20 + 22;
            \\pub const Config = struct {
            \\    host: []const u8,
            \\    port: u16 = 8080,
            \\    tls: bool = false,
            \\};
            \\pub const NamespaceOnly = struct {
            \\    pub fn helper() void {}
            \\};
            \\pub const Header = extern struct {
            \\    tag: u8,
            \\    len: u64,
            \\};
            \\pub fn use(c: Config) usize { _ = c; return answer; }
        ;
        const id = try ws.openDocument("file:///tmp/hover_rich.zig", 1, src);
        const doc = ws.getDoc(id);

        const cfg_off: u32 = @intCast(std.mem.find(u8, src, "c: Config").? + 3);
        const cfg_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, cfg_off))).?;
        try std.testing.expect(std.mem.find(u8, cfg_hov.contents.value, "host: []const u8") != null);
        try std.testing.expect(std.mem.find(u8, cfg_hov.contents.value, "port: u16 = 8080") != null);

        const ans_off: u32 = @intCast(std.mem.find(u8, src, "return answer").? + 7);
        const ans_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, ans_off))).?;
        try std.testing.expect(std.mem.find(u8, ans_hov.contents.value, "*Value*: `42`") != null);

        // Extern struct reports exact ABI layout; 0-field namespace struct suppresses `*Layout*`.
        const hdr_off: u32 = @intCast(std.mem.find(u8, src, "pub const Header").? + "pub const ".len);
        const hdr_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, hdr_off))).?;
        try std.testing.expect(std.mem.find(u8, hdr_hov.contents.value, "*Layout*: `size = 16, align = 8, padding = 7`") != null);

        const ns_off: u32 = @intCast(std.mem.find(u8, src, "NamespaceOnly").?);
        const ns_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, ns_off))).?;
        try std.testing.expect(std.mem.find(u8, ns_hov.contents.value, "*Layout*") == null);

        // Named error set member doc/signature, error-set preview, and ad-hoc `error.Boom` fallback.
        const err_src =
            \\pub const IoErr = error{
            \\    /// Stream timed out.
            \\    TimedOut,
            \\    BrokenPipe,
            \\};
            \\pub fn fail() IoErr!void { return error.TimedOut; }
            \\pub fn adhoc() !void { return error.Boom; }
        ;
        const eid = try ws.openDocument("file:///tmp/hover_err.zig", 1, err_src);
        const edoc = ws.getDoc(eid);
        const mem_hov = (try hover(arena, &ws, eid, edoc.line_index.byteOffsetToPosition(err_src, @intCast(std.mem.find(u8, err_src, "error.TimedOut").? + 6)))).?;
        try std.testing.expect(std.mem.find(u8, mem_hov.contents.value, "IoErr.TimedOut") != null);
        try std.testing.expect(std.mem.find(u8, mem_hov.contents.value, "Stream timed out.") != null);
        const set_hov = (try hover(arena, &ws, eid, edoc.line_index.byteOffsetToPosition(err_src, @intCast(std.mem.find(u8, err_src, "IoErr =").?)))).?;
        try std.testing.expect(std.mem.find(u8, set_hov.contents.value, "pub const IoErr = error{\n    TimedOut,\n    BrokenPipe,\n}") != null);
        const boom_hov = (try hover(arena, &ws, eid, edoc.line_index.byteOffsetToPosition(err_src, @intCast(std.mem.find(u8, err_src, "error.Boom").? + 6)))).?;
        try std.testing.expect(std.mem.find(u8, boom_hov.contents.value, "*Resolved*: `error{Boom}`") != null);
    }

    // 2. Generic `sym.env_id` (`ctx.state` -> `*AppState`) & expanded generic fn signature.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const gen_src =
            \\pub const AppState = struct { count: u32 };
            \\pub const User = struct { id: u64, name: []const u8 };
            \\pub const UserRecord = struct { id: u64, name: []const u8, secret: []const u8 };
            \\fn ContextImpl(comptime State: type, comptime StateField: type) type {
            \\    return struct {
            \\        const Self = @This();
            \\        pub const StateType = State;
            \\        state: StateField,
            \\        pub fn ping(self: *Self) void { _ = self; }
            \\    };
            \\}
            \\pub fn Context(comptime State: type) type {
            \\    if (State == void) return ContextImpl(void, void);
            \\    return ContextImpl(State, *State);
            \\}
            \\pub fn compiledAs(comptime Model: type, comptime RowT: type) type {
            \\    _ = Model;
            \\    return struct {
            \\        pub fn optional(id: u64) !?RowT { _ = id; return null; }
            \\        fn bindArgs() void {}
            \\    };
            \\}
            \\const find_user = compiledAs(UserRecord, User);
            \\const Ctx = Context(AppState);
            \\pub fn handle(ctx: *Ctx) !?User {
            \\    _ = ctx.state.count;
            \\    return find_user.optional(1);
            \\}
        ;
        const gen_id = try ws.openDocument("file:///tmp/hover_generic.zig", 1, gen_src);
        const gen_doc = ws.getDoc(gen_id);

        const state_off: u32 = @intCast(std.mem.find(u8, gen_src, "ctx.state.count").? + "ctx.".len);
        const state_hov = (try hover(arena, &ws, gen_id, gen_doc.line_index.byteOffsetToPosition(gen_src, state_off))).?;
        try std.testing.expect(std.mem.find(u8, state_hov.contents.value, "*AppState") != null);
        try std.testing.expect(std.mem.find(u8, state_hov.contents.value, "*Resolved*: `type`") == null);

        const opt_off: u32 = @intCast(std.mem.find(u8, gen_src, "find_user.optional").? + "find_user.".len);
        const opt_hov = (try hover(arena, &ws, gen_id, gen_doc.line_index.byteOffsetToPosition(gen_src, opt_off))).?;
        try std.testing.expect(std.mem.find(u8, opt_hov.contents.value, "pub fn optional(id: u64) !?User") != null);
    }
}

test "features.hover: inlayHint clickable parts, decl-literal call args, error-capture hints, truncation, and fmt-off" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Decl-literal call `useExec(.exact(2))` attaches `executors:` to `.exact(2)` and `n:` to `2`,
    //    and error-capture hints cover clickable named, merged alias, inline, and `anyerror` fallback.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const src =
            \\pub const Executors = struct {
            \\    count: usize,
            \\    pub fn exact(n: usize) Executors { return .{ .count = n }; }
            \\};
            \\pub fn useExec(executors: Executors) void { _ = executors; }
            \\pub const IoErr = error{ ReadFailed };
            \\pub const ParseErr = error{ BadSyntax };
            \\pub const Combined = IoErr || ParseErr;
            \\pub fn fNamed() IoErr!void { return error.ReadFailed; }
            \\pub fn fMerged() Combined!void { return error.BadSyntax; }
            \\pub fn fInline() error{ A, B }!void { return error.A; }
            \\pub fn fInferred() !void { return error.Boom; }
            \\pub fn run() void {
            \\    useExec(.exact(2));
            \\    fNamed() catch |e1| { _ = e1; };
            \\    fMerged() catch |e2| { _ = e2; };
            \\    fInline() catch |e3| { _ = e3; };
            \\    fInferred() catch |e4| { _ = e4; };
            \\}
        ;
        const id = try ws.openDocument("file:///tmp/inlay_decl_err.zig", 1, src);
        const doc = ws.getDoc(id);
        const hints = try inlayHint(arena, &ws, id, .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 20, .character = 0 },
        }, .{});
        const arg2_pos = doc.line_index.byteOffsetToPosition(src, @intCast(std.mem.find(u8, src, ".exact(2)").? + ".exact(".len));
        var saw_exec = false;
        var saw_n = false;
        var saw_named = false;
        var saw_merged = false;
        var saw_inline = false;
        var saw_inf = false;
        for (hints) |h| {
            const lbl = try testInlayLabelText(arena, h.label);
            if (std.mem.eql(u8, lbl, "executors:") and h.position.character != arg2_pos.character) saw_exec = true;
            if (std.mem.eql(u8, lbl, "n:") and h.position.character == arg2_pos.character) saw_n = true;
            if (std.mem.eql(u8, lbl, ": IoErr") and h.label == .parts and h.label.parts[1].location != null) saw_named = true;
            if (std.mem.eql(u8, lbl, ": Combined")) saw_merged = true;
            if (std.mem.eql(u8, lbl, ": error{ A, B }")) saw_inline = true;
            if (std.mem.eql(u8, lbl, ": anyerror")) saw_inf = true;
        }
        try std.testing.expect(saw_exec and saw_n and saw_named and saw_merged and saw_inline and saw_inf);
    }

    // 2. Clickable `InlayHintLabelPart.location`, long-name truncation (`…`), and `// zig fmt: off` suppression.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const src =
            \\pub const Header = extern struct {
            \\    tag: u8,
            \\    len: u64,
            \\};
            \\pub const VeryLongContainerNameExceedingFortyEightCharactersForTruncationCheck = struct {
            \\    v: u8,
            \\};
            \\pub fn makeHdr() Header { return .{ .tag = 1, .len = 2 }; }
            \\pub fn makeLong() VeryLongContainerNameExceedingFortyEightCharactersForTruncationCheck { return .{ .v = 0 }; }
            \\pub fn demo() u64 {
            \\    const h = makeHdr();
            \\    const long_v = makeLong();
            \\    // zig fmt: off
            \\    const hidden = makeHdr();
            \\    // zig fmt: on
            \\    return h.len + hidden.len + long_v.v;
            \\}
        ;
        const id = try ws.openDocument("file:///tmp/inlay_clickable.zig", 1, src);
        const hints = try inlayHint(arena, &ws, id, .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 16, .character = 1 },
        }, .{});
        var saw_clickable_hdr = false;
        var saw_truncated_long = false;
        var saw_fmt_off_hint = false;
        for (hints) |h| {
            if (h.position.line == 10 and h.kind == .type) {
                switch (h.label) {
                    .parts => |parts| {
                        try std.testing.expectEqual(@as(usize, 2), parts.len);
                        try std.testing.expectEqualStrings("Header", parts[1].value);
                        try std.testing.expect(parts[1].location != null);
                        try std.testing.expectEqual(@as(u32, 0), parts[1].location.?.range.start.line);
                        saw_clickable_hdr = true;
                    },
                    .string => {},
                }
            }
            if (h.position.line == 11 and h.kind == .type) {
                const txt = try testInlayLabelText(arena, h.label);
                if (std.mem.endsWith(u8, txt, "\xe2\x80\xa6") and txt.len <= 52) saw_truncated_long = true;
            }
            if (h.position.line == 13) saw_fmt_off_hint = true;
        }
        try std.testing.expect(saw_clickable_hdr);
        try std.testing.expect(saw_truncated_long);
        try std.testing.expect(!saw_fmt_off_hint);
    }
}
