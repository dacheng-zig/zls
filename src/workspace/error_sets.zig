//! Error-set resolution (`return error.<Name>`, `switch (err)`, `error.<Name>` definition)
//! and `SwitchContext` introspection.
//!
//! Strict acyclic module: imports ONLY `std`, `store.zig`, and `sema.zig`.
//! Single-pass unified collector populates both error names and declaring `SymbolRef`s.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Store = @import("store.zig");
const sema = @import("sema.zig");

const DocId = Store.DocId;
const ScopeIndex = Store.ScopeIndex;
const DeclIndex = Store.DeclIndex;
const TypeEnvId = Store.TypeEnvId;
const SymbolRef = Store.SymbolRef;
const DocumentIndex = Store.DocumentIndex;
const SwitchContext = Store.SwitchContext;
const ErrorSetResult = Store.ErrorSetResult;

/// Resolves the error set of the enclosing function's return type at `byte_offset`
/// (supports explicit `MyErr!T`, merged `A || B`, `error{ ... }!T`, and inferred `!T` body scan).
pub fn resolveErrorSetForReturn(ws: *Store, doc_id: DocId, byte_offset: u32) Allocator.Error!?ErrorSetResult {
    const index = try ws.ensureIndex(doc_id);
    const scope = Store.findScopeAt(index, byte_offset);
    var cur: ?ScopeIndex = scope;
    while (cur) |sidx| {
        const sc = index.scopes[@backingInt(sidx)];
        if (sc.kind == .function) {
            if (Store.findDeclOwningScope(index, sidx)) |fn_decl_idx| {
                var out: ErrorSetResult = .{};
                try collectErrorSetFromFn(ws, doc_id, fn_decl_idx, .none, &out, 0);
                if (out.names_len > 0 or out.has_set) return out;
            }
            return null;
        }
        cur = sc.parent.unwrap();
    }
    return null;
}

fn collectErrorSetFromScope(
    doc_id: DocId,
    env_id: TypeEnvId,
    index: *const DocumentIndex,
    scope: ScopeIndex,
    out: *ErrorSetResult,
) void {
    const sc = index.scopes[@backingInt(scope)];
    if (sc.kind != .error_set) return;
    for (index.decls[sc.decls_start..][0..sc.decls_len], 0..) |d, off| {
        if (d.kind == .enum_field) {
            const didx: DeclIndex = @fromBackingInt(sc.decls_start + @as(u32, @intCast(off)));
            out.addEntry(d.name, .{ .doc_id = doc_id, .decl_index = didx, .env_id = env_id });
        }
    }
}

fn collectErrorSetFromNode(
    ws: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    node: Ast.Node.Index,
    out: *ErrorSetResult,
    depth: u8,
) Allocator.Error!void {
    if (depth >= Store.max_resolve_depth) return;
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    switch (tree.nodeTag(node)) {
        .error_set_decl => {
            if (Store.findScopeByNode(tree, index, node)) |sidx| {
                out.has_set = true;
                collectErrorSetFromScope(doc_id, env_id, index, sidx, out);
                return;
            }
            const pair = tree.nodeData(node).token_and_token;
            var t: Ast.TokenIndex = pair[0] + 1;
            while (t < pair[1] and t < tree.tokens.len) : (t += 1) {
                if (tree.tokenTag(t) == .identifier) out.addName(Store.stripQuotedIdent(tree.tokenSlice(t)));
            }
        },
        .merge_error_sets => {
            const pair = tree.nodeData(node).node_and_node;
            try collectErrorSetFromNode(ws, doc_id, scope, env_id, pair[0], out, depth + 1);
            try collectErrorSetFromNode(ws, doc_id, scope, env_id, pair[1], out, depth + 1);
        },
        .error_union => {
            const lhs = tree.nodeData(node).node_and_node[0];
            try collectErrorSetFromNode(ws, doc_id, scope, env_id, lhs, out, depth + 1);
        },
        .grouped_expression => {
            try collectErrorSetFromNode(ws, doc_id, scope, env_id, tree.nodeData(node).node_and_token[0], out, depth + 1);
        },
        .identifier => {
            const name = Store.stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(node)));
            if (Store.lookupInScopeChain(index, scope, name)) |didx| {
                try collectErrorSetFromDecl(ws, doc_id, didx, env_id, out, depth + 1);
            }
        },
        .field_access => {
            const pair = tree.nodeData(node).node_and_token;
            const lhs_ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, pair[0], env_id, depth + 1);
            if (lhs_ty.containerTarget()) |ct| {
                const tidx = try ws.ensureIndex(ct.doc_id);
                if (Store.lookupMember(tidx, ct.scope, Store.stripQuotedIdent(tree.tokenSlice(pair[1])))) |mdecl| {
                    try collectErrorSetFromDecl(ws, ct.doc_id, mdecl, ct.env_id, out, depth + 1);
                }
            }
        },
        else => {},
    }
}

fn collectErrorSetFromDecl(
    ws: *Store,
    doc_id: DocId,
    decl_idx: DeclIndex,
    env_id: TypeEnvId,
    out: *ErrorSetResult,
    depth: u8,
) Allocator.Error!void {
    if (depth >= Store.max_resolve_depth) return;
    const index = try ws.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(decl_idx)];

    if (decl.body_scope.unwrap()) |bs| {
        if (index.scopes[@backingInt(bs)].kind == .error_set) {
            out.has_set = true;
            collectErrorSetFromScope(doc_id, env_id, index, bs, out);
            return;
        }
    }

    if (decl.kind == .capture and decl.capture_kind == .error_capture) {
        if (decl.init_node.unwrap()) |eu_node| {
            const parent_scope = index.scopes[@backingInt(decl.scope)].parent.unwrap() orelse decl.scope;
            try collectErrorSetFromExpr(ws, doc_id, parent_scope, env_id, eu_node, out, depth + 1);
        }
        return;
    }

    if (decl.kind == .function) {
        try collectErrorSetFromFn(ws, doc_id, decl_idx, env_id, out, depth + 1);
        return;
    }

    if (decl.type_node.unwrap()) |tn| {
        try collectErrorSetFromNode(ws, doc_id, decl.scope, env_id, tn, out, depth + 1);
        if (out.names_len > 0) return;
    }
    if (decl.init_node.unwrap()) |init_n| {
        try collectErrorSetFromExpr(ws, doc_id, decl.scope, env_id, init_n, out, depth + 1);
    }
}

fn collectErrorSetFromExpr(
    ws: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    expr_node: Ast.Node.Index,
    out: *ErrorSetResult,
    depth: u8,
) Allocator.Error!void {
    if (depth >= Store.max_resolve_depth) return;
    const tree = try ws.ensureAst(doc_id);
    switch (tree.nodeTag(expr_node)) {
        .error_set_decl, .merge_error_sets, .error_union, .identifier, .field_access, .grouped_expression => {
            try collectErrorSetFromNode(ws, doc_id, scope, env_id, expr_node, out, depth + 1);
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            var cbuf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&cbuf, expr_node) orelse return;
            const callee_ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, call.ast.fn_expr, env_id, depth + 1);
            if (callee_ty == .function) {
                const sym = callee_ty.function;
                try collectErrorSetFromFn(ws, sym.doc_id, sym.decl_index, sym.env_id, out, depth + 1);
            }
        },
        .@"try" => {
            try collectErrorSetFromExpr(ws, doc_id, scope, env_id, tree.nodeData(expr_node).node, out, depth + 1);
        },
        else => {},
    }
}

fn collectErrorSetFromFn(
    ws: *Store,
    doc_id: DocId,
    fn_decl_idx: DeclIndex,
    env_id: TypeEnvId,
    out: *ErrorSetResult,
    depth: u8,
) Allocator.Error!void {
    if (depth >= Store.max_resolve_depth) return;
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(fn_decl_idx)];
    if (decl.kind != .function) return;
    const ret_node = decl.type_node.unwrap() orelse return;
    const eval_scope = decl.body_scope.unwrap() orelse decl.scope;

    const rtag = tree.nodeTag(ret_node);
    if (rtag == .error_union or rtag == .error_set_decl or rtag == .merge_error_sets or rtag == .identifier or rtag == .field_access) {
        try collectErrorSetFromNode(ws, doc_id, eval_scope, env_id, ret_node, out, depth + 1);
    }

    const ret_first = tree.firstToken(ret_node);
    const is_inferred_eu = ret_first > 0 and tree.tokenTag(ret_first - 1) == .bang;
    if (is_inferred_eu and out.names_len == 0) {
        if (decl.init_node.unwrap()) |body_node| {
            const start_tok = tree.firstToken(body_node);
            const end_tok = @min(tree.lastToken(body_node) + 1, start_tok + 2048);
            var t: Ast.TokenIndex = start_tok;
            while (t + 2 < end_tok) : (t += 1) {
                if (tree.tokenTag(t) == .keyword_error and
                    tree.tokenTag(t + 1) == .period and
                    tree.tokenTag(t + 2) == .identifier)
                {
                    out.addName(Store.stripQuotedIdent(tree.tokenSlice(t + 2)));
                }
            }
        }
    }
}

fn resolveErrorSetFromTokenRange(
    ws: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    start_tok: Ast.TokenIndex,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!?ErrorSetResult {
    if (depth >= Store.max_resolve_depth or start_tok >= end_tok) return null;
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    var out: ErrorSetResult = .{};

    if (start_tok + 1 == end_tok and tree.tokenTag(start_tok) == .identifier) {
        const name = Store.stripQuotedIdent(tree.tokenSlice(start_tok));
        if (Store.lookupInScopeChain(index, scope, name)) |didx| {
            try collectErrorSetFromDecl(ws, doc_id, didx, .none, &out, depth + 1);
            if (out.names_len > 0 or out.has_set) return out;
        }
        if (try resolveErrorCaptureTokenFallback(ws, doc_id, start_tok, name, depth + 1)) |fallback_set| {
            return fallback_set;
        }
        return null;
    }

    return try resolveErrorSetEndingBeforeToken(ws, doc_id, scope, end_tok, depth + 1);
}

fn resolveErrorSetEndingBeforeToken(
    ws: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!?ErrorSetResult {
    if (depth >= Store.max_resolve_depth or end_tok == 0) return null;
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    var out: ErrorSetResult = .{};

    const prev = end_tok - 1;
    switch (tree.tokenTag(prev)) {
        .r_paren => {
            const lp = Store.findMatchingLParen(tree, prev) orelse return null;
            if (lp > 0) {
                const before_lp = tree.tokenTag(lp - 1);
                if (before_lp == .identifier or before_lp == .r_paren or before_lp == .r_bracket or before_lp == .period_asterisk) {
                    if (try sema.resolveCalleeBeforeLParen(ws, doc_id, scope, lp, depth + 1)) |c| {
                        try collectErrorSetFromFn(ws, c.sym.doc_id, c.sym.decl_index, c.sym.env_id, &out, depth + 1);
                        if (out.names_len > 0 or out.has_set) return out;
                    }
                    return null;
                }
            }
            return try resolveErrorSetEndingBeforeToken(ws, doc_id, scope, prev, depth + 1);
        },
        .identifier => {
            const ident = Store.stripQuotedIdent(tree.tokenSlice(prev));
            if (prev >= 2 and tree.tokenTag(prev - 1) == .period) {
                if (try sema.resolveDotChainBeforeTokenWithDepth(ws, doc_id, scope, prev - 1, depth + 1)) |ct| {
                    const tidx = try ws.ensureIndex(ct.doc_id);
                    if (Store.lookupMember(tidx, ct.scope, ident)) |mdecl| {
                        try collectErrorSetFromDecl(ws, ct.doc_id, mdecl, ct.env_id, &out, depth + 1);
                        if (out.names_len > 0 or out.has_set) return out;
                    }
                }
                return null;
            }
            if (Store.lookupInScopeChain(index, scope, ident)) |didx| {
                try collectErrorSetFromDecl(ws, doc_id, didx, .none, &out, depth + 1);
                if (out.names_len > 0 or out.has_set) return out;
            }
            return null;
        },
        else => return null,
    }
}

fn resolveErrorCaptureTokenFallback(
    ws: *Store,
    doc_id: DocId,
    ident_tok: Ast.TokenIndex,
    capture_name: []const u8,
    depth: u8,
) Allocator.Error!?ErrorSetResult {
    if (depth >= Store.max_resolve_depth or ident_tok == 0) return null;
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);

    var scan = ident_tok;
    var steps: usize = 0;
    while (scan > 0 and steps < 128) : (steps += 1) {
        scan -= 1;
        const tag = tree.tokenTag(scan);
        if (tag == .keyword_fn) break;

        if ((tag == .keyword_catch or tag == .keyword_else) and
            scan + 3 < tree.tokens.len and
            tree.tokenTag(scan + 1) == .pipe and
            tree.tokenTag(scan + 2) == .identifier and
            tree.tokenTag(scan + 3) == .pipe and
            std.mem.eql(u8, Store.stripQuotedIdent(tree.tokenSlice(scan + 2)), capture_name))
        {
            if (tag == .keyword_catch) {
                const catch_scope = Store.findScopeAt(index, tree.tokenStart(scan));
                return try resolveErrorSetEndingBeforeToken(ws, doc_id, catch_scope, scan, depth + 1);
            }
            if (Store.findEnclosingIfToken(tree, scan)) |if_tok| {
                if (if_tok + 2 < scan and tree.tokenTag(if_tok + 1) == .l_paren) {
                    const after_rp = Store.skipBalancedParensForward(tree, if_tok + 1, scan);
                    if (after_rp > if_tok + 2 and tree.tokenTag(after_rp - 1) == .r_paren) {
                        const if_scope = Store.findScopeAt(index, tree.tokenStart(if_tok));
                        return try resolveErrorSetEndingBeforeToken(ws, doc_id, if_scope, after_rp - 1, depth + 1);
                    }
                }
            }
        }
    }
    return null;
}

/// Resolves `error.<err_name>` to its declaring `enum_field` inside a named `error{ ... }` set,
/// reusing the single unified collector for both switch scrutinees and merged return error sets.
pub fn resolveErrorDeclAt(
    ws: *Store,
    doc_id: DocId,
    byte_offset: u32,
    err_name: []const u8,
) Allocator.Error!?SymbolRef {
    // 1. Check enclosing switch error set first (handles merged `A || B` sets via `findSymbol`).
    if (try resolveSwitchContext(ws, doc_id, byte_offset)) |sw| {
        switch (sw.target) {
            .error_set => |eset| if (eset.findSymbol(err_name)) |sym| return sym,
            .@"enum", .tagged_union => {},
        }
    }

    // 2. Check enclosing function's return error set.
    if (try resolveErrorSetForReturn(ws, doc_id, byte_offset)) |ret_es| {
        if (ret_es.findSymbol(err_name)) |sym| return sym;
    }
    return null;
}

/// Resolves the enclosing `switch (expr) { ... }` context at `byte_offset`, returning its
/// enum / tagged-union / error-set target, already-covered tags, `has_else`, `insert_offset`,
/// and whether the cursor sits on a case pattern LHS.
pub fn resolveSwitchContext(self: *Store, doc_id: DocId, byte_offset: u32) !?SwitchContext {
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const starts = tree.tokens.items(.start);
    if (starts.len == 0) return null;

    const sw_tokens = Store.findEnclosingSwitchTokens(tree, byte_offset) orelse return null;
    const cond_scope = Store.findScopeAt(index, starts[sw_tokens.lparen]);
    const cond_res = try sema.resolveExprTypeBeforeToken(self, doc_id, cond_scope, sw_tokens.rparen, 0);

    const target: Store.SwitchTarget = blk: {
        if (cond_res.ty.unwrapPayload().containerTarget()) |ct| {
            const tidx = try self.ensureIndex(ct.doc_id);
            const ckind = tidx.scopes[@backingInt(ct.scope)].kind;
            if (ckind == .container_enum) {
                break :blk .{ .@"enum" = ct };
            } else if (ckind == .container_union) {
                break :blk .{ .tagged_union = ct };
            } else if (ckind == .error_set) {
                var eset: ErrorSetResult = .{ .has_set = true };
                collectErrorSetFromScope(ct.doc_id, ct.env_id, tidx, ct.scope, &eset);
                break :blk .{ .error_set = eset };
            }
        }
        if (try resolveErrorSetFromTokenRange(self, doc_id, cond_scope, sw_tokens.lparen + 1, sw_tokens.rparen, 0)) |eset| {
            break :blk .{ .error_set = eset };
        }
        return null;
    };

    var ctx: SwitchContext = .{
        .target = target,
        .lbrace_offset = starts[sw_tokens.lbrace],
        .insert_offset = @intCast(tree.source.len),
    };

    var brace_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    var in_pattern = true;
    var cursor_in_pattern = false;
    var cursor_checked = false;
    var rbrace_tok: ?Ast.TokenIndex = null;
    var last_content_tok: ?Ast.TokenIndex = null;

    var scan: Ast.TokenIndex = sw_tokens.lbrace + 1;
    while (scan < tree.tokens.len) : (scan += 1) {
        const tag = tree.tokenTag(scan);
        if (tag == .eof) break;

        if (!cursor_checked and byte_offset > starts[sw_tokens.lbrace] and starts[scan] >= byte_offset) {
            cursor_in_pattern = in_pattern and brace_depth == 0 and paren_depth == 0 and bracket_depth == 0;
            cursor_checked = true;
        }

        if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) {
            if (tag == .r_brace) {
                rbrace_tok = scan;
                break;
            }
            if (tag != .doc_comment and tag != .container_doc_comment) {
                last_content_tok = scan;
            }
            if (in_pattern) {
                if (tag == .keyword_else) {
                    ctx.has_else = true;
                } else if (tag == .period and scan + 1 < tree.tokens.len and tree.tokenTag(scan + 1) == .identifier) {
                    ctx.recordCovered(Store.stripQuotedIdent(tree.tokenSlice(scan + 1)));
                } else if (tag == .equal_angle_bracket_right) {
                    in_pattern = false;
                }
            } else {
                if (tag == .comma) {
                    in_pattern = true;
                }
            }
        }

        switch (tag) {
            .l_brace => brace_depth += 1,
            .r_brace => if (brace_depth > 0) {
                brace_depth -= 1;
                // In Zig, a switch prong ending with a `{ ... }` block omits the trailing comma.
                if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0 and !in_pattern) {
                    const next_tag: std.zig.Token.Tag = if (scan + 1 < tree.tokens.len) tree.tokenTag(scan + 1) else .eof;
                    const next_is_if_else = next_tag == .keyword_else and
                        (scan + 2 >= tree.tokens.len or tree.tokenTag(scan + 2) != .equal_angle_bracket_right);
                    if (next_tag != .period and
                        next_tag != .keyword_catch and
                        next_tag != .keyword_orelse and
                        !next_is_if_else)
                    {
                        in_pattern = true;
                    }
                }
            },
            .l_paren => paren_depth += 1,
            .r_paren => if (paren_depth > 0) {
                paren_depth -= 1;
            },
            .l_bracket => bracket_depth += 1,
            .r_bracket => if (bracket_depth > 0) {
                bracket_depth -= 1;
            },
            else => {},
        }
    }

    if (!cursor_checked and byte_offset > starts[sw_tokens.lbrace]) {
        cursor_in_pattern = in_pattern and brace_depth == 0 and paren_depth == 0 and bracket_depth == 0;
    }

    ctx.insert_offset = if (rbrace_tok) |rb|
        starts[rb]
    else if (last_content_tok) |lc|
        starts[lc] + @as(u32, @intCast(tree.tokenSlice(lc).len))
    else
        starts[sw_tokens.lbrace] + 1;

    ctx.is_empty = (last_content_tok == null);
    ctx.has_trailing_comma = if (last_content_tok) |lc|
        (tree.tokenTag(lc) == .comma or tree.tokenTag(lc) == .r_brace)
    else
        true;
    ctx.in_case_pattern = cursor_in_pattern;
    return ctx;
}

test "error_sets: indexing, inferred return sets, switch context (complete + incomplete), and error.Name go-to-def" {
    const gpa = std.testing.allocator;
    var store = Store.init(gpa, null);
    defer store.deinit();

    const src =
        \\pub const IoErr = error{ NotFound, AccessDenied };
        \\pub const ParseErr = error{ InvalidSyntax, Overflow };
        \\pub const AppErr = IoErr || ParseErr;
        \\pub fn run() AppErr!void {
        \\    return error.NotFound;
        \\}
        \\pub fn inferred() !void {
        \\    return error.Boom;
        \\}
        \\pub fn handle() void {
        \\    run() catch |err| switch (err) {
        \\        error.NotFound => {},
        \\        error.Overflow => {},
        \\    };
        \\}
    ;

    const id = try store.openDocument("file:///tmp/err_sets_full.zig", 1, src);
    const idx = try store.ensureIndex(id);

    // 1. Named error-set scope indexed with `.error_set` kind.
    const io_err_decl = idx.decls[@backingInt(Store.lookupMember(idx, .root, "IoErr").?)];
    const io_err_scope = io_err_decl.body_scope.unwrap().?;
    try std.testing.expectEqual(Store.ScopeKind.error_set, idx.scopes[@backingInt(io_err_scope)].kind);
    try std.testing.expect(Store.lookupMember(idx, io_err_scope, "NotFound") != null);
    try std.testing.expect(Store.lookupMember(idx, io_err_scope, "AccessDenied") != null);

    // 2. Merged `AppErr!void` and inferred `!void` return error sets.
    const ret_pos: u32 = @intCast(std.mem.find(u8, src, "return error.NotFound").? + "return error.".len);
    const ret_set = (try resolveErrorSetForReturn(&store, id, ret_pos)).?;
    try std.testing.expectEqual(@as(usize, 4), ret_set.entries().len);
    try std.testing.expect(ret_set.contains("NotFound") and ret_set.contains("AccessDenied"));
    try std.testing.expect(ret_set.contains("InvalidSyntax") and ret_set.contains("Overflow"));

    const inf_pos: u32 = @intCast(std.mem.find(u8, src, "return error.Boom").? + "return error.".len);
    const inf_set = (try resolveErrorSetForReturn(&store, id, inf_pos)).?;
    try std.testing.expect(inf_set.contains("Boom"));

    // 3. `resolveSwitchContext` on `run() catch |err| switch (err)`.
    const sw_pos: u32 = @intCast(std.mem.find(u8, src, "error.Overflow =>").?);
    const sw_ctx = (try resolveSwitchContext(&store, id, sw_pos)).?;
    try std.testing.expect(sw_ctx.target == .error_set);
    try std.testing.expect(sw_ctx.isTagCovered("NotFound") and sw_ctx.isTagCovered("Overflow"));
    try std.testing.expect(!sw_ctx.isTagCovered("AccessDenied"));
    try std.testing.expect(sw_ctx.target.error_set.contains("AccessDenied") and sw_ctx.target.error_set.contains("InvalidSyntax"));

    // 4. `resolveErrorDeclAt` on `error.NotFound` in return & switch jumps to `IoErr.NotFound`.
    const ret_sym = (try resolveErrorDeclAt(&store, id, ret_pos, "NotFound")).?;
    try std.testing.expectEqualStrings("NotFound", idx.decls[@backingInt(ret_sym.decl_index)].name);
    const sw_nf_pos: u32 = @intCast(std.mem.find(u8, src, "error.NotFound =>").? + "error.".len);
    const sw_sym = (try resolveErrorDeclAt(&store, id, sw_nf_pos, "NotFound")).?;
    try std.testing.expectEqualStrings("NotFound", idx.decls[@backingInt(sw_sym.decl_index)].name);

    // 5. Incomplete-AST mid-typing recovery inside `switch (err) { error.Timeout => {}, error.| }`.
    const incomplete_src =
        \\pub const NetErr = error{ Timeout, Refused, Reset };
        \\pub fn dial() NetErr!void { return error.Timeout; }
        \\pub fn connect() void {
        \\    dial() catch |err| switch (err) {
        \\        error.Timeout => {},
        \\        error.
        \\    };
        \\}
    ;
    const inc_id = try store.openDocument("file:///tmp/err_incomplete.zig", 1, incomplete_src);
    const inc_pos: u32 = @intCast(std.mem.find(u8, incomplete_src, "        error.\n").? + "        error.".len);
    const inc_sw = (try resolveSwitchContext(&store, inc_id, inc_pos)).?;
    try std.testing.expect(inc_sw.target == .error_set);
    try std.testing.expect(inc_sw.in_case_pattern);
    try std.testing.expect(inc_sw.isTagCovered("Timeout") and !inc_sw.isTagCovered("Refused"));
    try std.testing.expect(inc_sw.target.error_set.contains("Timeout") and inc_sw.target.error_set.contains("Refused") and inc_sw.target.error_set.contains("Reset"));
}
