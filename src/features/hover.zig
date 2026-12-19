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
            else if (resolved_ty.formatBrief(arena)) |raw|
                try common.formatCleanTypeDisplay(arena, raw)
            else
                null;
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
                layout_ty != .unknown and layout_ty != .function and
                !(try isNamespaceOnlyContainer(ws, layout_ty)))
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
            const members = index.decls[s.decls_start..][0..s.decls_len];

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
    if (env_id == .none) return try arena.dupe(u8, tree.getNodeSource(node));
    const first_tok = tree.firstToken(node);
    const last_tok = tree.lastToken(node);
    if (first_tok > last_tok or last_tok >= tree.tokens.len) {
        return try arena.dupe(u8, tree.getNodeSource(node));
    }

    const start_byte = tree.tokenStart(first_tok);
    const end_byte = tree.tokenStart(last_tok) + @as(u32, @intCast(tree.tokenSlice(last_tok).len));
    if (end_byte <= start_byte or end_byte > tree.source.len) {
        return try arena.dupe(u8, tree.getNodeSource(node));
    }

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
        if (try formatConcreteDisplayType(arena, bound_ty)) |disp| return disp;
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
                if (try formatConcreteDisplayType(arena, alias_ty)) |disp| {
                    if (!std.mem.eql(u8, disp, tok_name)) return disp;
                }
            }
        }
    }
    return null;
}

fn formatConcreteDisplayType(arena: Allocator, ty: Workspace.ResolvedType) !?[]const u8 {
    const raw = ty.formatBrief(arena) orelse return null;
    if (std.mem.eql(u8, raw, "type") or std.mem.eql(u8, raw, "container")) return null;
    return try common.formatCleanTypeDisplay(arena, raw);
}

/// Strips directory prefixes and `.zig` suffixes from file-as-struct type names
/// (e.g. `mem/Allocator.zig` -> `Allocator`, `*const Io.zig` -> `*const Io`).
fn isNamespaceOnlyContainer(ws: *Workspace, ty: Workspace.ResolvedType) !bool {
    const ct = switch (ty) {
        .container => |c| c,
        else => return false,
    };
    const tidx = try ws.ensureIndex(ct.doc_id);
    const tscope = tidx.scopes[@backingInt(ct.scope)];
    if (tscope.kind != .container_struct and tscope.kind != .file_root) return false;
    var field_count: usize = 0;
    var other_count: usize = 0;
    for (tidx.decls[tscope.decls_start..][0..tscope.decls_len]) |d| {
        if (d.kind == .container_field) {
            field_count += 1;
        } else if (d.kind != .test_block) {
            other_count += 1;
        }
    }
    return field_count == 0 and other_count > 0;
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
        for (index.scopes) |sc| {
            if (sc.kind != .function and sc.kind != .block and sc.kind != .test_decl) continue;
            if (sc.end_byte < start_byte or sc.start_byte > end_byte) continue;
            if (sc.decls_len == 0) continue;

            for (index.decls[sc.decls_start..][0..sc.decls_len], 0..) |decl, off| {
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
                const clean_ty_str = try common.formatCleanTypeDisplay(arena, raw_ty_str);
                const ty_str = try truncateInlayLabel(arena, clean_ty_str, 48);

                const type_loc = try resolveTypeLocationFromType(ws, resolved_ty);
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

fn resolveTypeLocationFromType(ws: *Workspace, ty: Workspace.ResolvedType) !?Transport.Location {
    const target = (try ws.resolveTypeTarget(ty)) orelse return null;
    return try common.cursorTargetToLocation(ws, target);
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
