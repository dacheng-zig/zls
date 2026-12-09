//! Error-set resolution for `return error.<Name>`, `switch (err)`, and `error.<Name>` go-to-definition.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Workspace = @import("../Workspace.zig");
const DocId = Workspace.DocId;
const ScopeIndex = Workspace.ScopeIndex;
const DeclIndex = Workspace.DeclIndex;
const TypeEnvId = Workspace.TypeEnvId;
const SymbolRef = Workspace.SymbolRef;
const ContainerTarget = Workspace.ContainerTarget;
const DocumentIndex = Workspace.DocumentIndex;

pub const ErrorSetResult = struct {
    /// Fixed-size inline list of distinct error names in the resolved set (zero heap allocations).
    names_buf: [128][]const u8 = undefined,
    names_len: u8 = 0,
    /// Primary error-set container target when backed by an indexed `error{ ... }` scope.
    container: ?ContainerTarget = null,

    pub fn names(self: *const ErrorSetResult) []const []const u8 {
        return self.names_buf[0..self.names_len];
    }

    pub fn contains(self: *const ErrorSetResult, name: []const u8) bool {
        for (self.names_buf[0..self.names_len]) |n| {
            if (std.mem.eql(u8, n, name)) return true;
        }
        return false;
    }

    pub fn addName(self: *ErrorSetResult, name: []const u8) void {
        if (self.contains(name)) return;
        if (self.names_len < self.names_buf.len) {
            self.names_buf[self.names_len] = name;
            self.names_len += 1;
        }
    }
};

/// Resolves the error set of the enclosing function's return type at `byte_offset`
/// (supports explicit `MyErr!T`, merged `A || B`, `error{ ... }!T`, and inferred `!T` body scan).
pub fn resolveErrorSetForReturn(ws: *Workspace, doc_id: DocId, byte_offset: u32) !?ErrorSetResult {
    const index = try ws.ensureIndex(doc_id);
    const scope = Workspace.findScopeAt(index, byte_offset);
    var cur: ?ScopeIndex = scope;
    while (cur) |sidx| {
        const sc = index.scopes[@backingInt(sidx)];
        if (sc.kind == .function) {
            if (Workspace.findDeclOwningScopeInternal(index, sidx)) |fn_decl_idx| {
                var out: ErrorSetResult = .{};
                try collectErrorSetFromFn(ws, doc_id, fn_decl_idx, .none, &out, 0);
                if (out.names_len > 0 or out.container != null) return out;
            }
            return null;
        }
        cur = sc.parent.unwrap();
    }
    return null;
}

pub fn collectErrorSetFromScope(index: *const DocumentIndex, scope: ScopeIndex, out: *ErrorSetResult) void {
    const sc = index.scopes[@backingInt(scope)];
    if (sc.kind != .error_set) return;
    for (index.decls[sc.decls_start..][0..sc.decls_len]) |d| {
        if (d.kind == .enum_field) out.addName(d.name);
    }
}

fn collectErrorSetFromNode(
    ws: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    node: Ast.Node.Index,
    out: *ErrorSetResult,
    depth: u8,
) Allocator.Error!void {
    if (depth >= Workspace.max_resolve_depth) return;
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    switch (tree.nodeTag(node)) {
        .error_set_decl => {
            if (Workspace.findScopeByNodeInternal(tree, index, node)) |sidx| {
                if (out.container == null) {
                    out.container = .{ .doc_id = doc_id, .scope = sidx, .env_id = env_id };
                }
                collectErrorSetFromScope(index, sidx, out);
                return;
            }
            const pair = tree.nodeData(node).token_and_token;
            var t: Ast.TokenIndex = pair[0] + 1;
            while (t < pair[1]) : (t += 1) {
                if (tree.tokenTag(t) == .identifier) out.addName(tree.tokenSlice(t));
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
            const name = tree.tokenSlice(tree.nodeMainToken(node));
            if (Workspace.lookupInScopeChain(index, scope, name)) |didx| {
                try collectErrorSetFromDecl(ws, doc_id, didx, env_id, out, depth + 1);
            }
        },
        .field_access => {
            const pair = tree.nodeData(node).node_and_token;
            const lhs_ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, pair[0], env_id, depth + 1);
            if (lhs_ty.containerTarget()) |ct| {
                const tidx = try ws.ensureIndex(ct.doc_id);
                if (Workspace.lookupMember(tidx, ct.scope, Workspace.stripQuotedIdent(tree.tokenSlice(pair[1])))) |mdecl| {
                    try collectErrorSetFromDecl(ws, ct.doc_id, mdecl, ct.env_id, out, depth + 1);
                }
            }
        },
        else => {},
    }
}

fn collectErrorSetFromDecl(
    ws: *Workspace,
    doc_id: DocId,
    decl_idx: DeclIndex,
    env_id: TypeEnvId,
    out: *ErrorSetResult,
    depth: u8,
) Allocator.Error!void {
    if (depth >= Workspace.max_resolve_depth) return;
    const index = try ws.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(decl_idx)];

    if (decl.body_scope.unwrap()) |bs| {
        if (index.scopes[@backingInt(bs)].kind == .error_set) {
            if (out.container == null) {
                out.container = .{ .doc_id = doc_id, .scope = bs, .env_id = env_id };
            }
            collectErrorSetFromScope(index, bs, out);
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
    ws: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    expr_node: Ast.Node.Index,
    out: *ErrorSetResult,
    depth: u8,
) Allocator.Error!void {
    if (depth >= Workspace.max_resolve_depth) return;
    const tree = try ws.ensureAst(doc_id);
    switch (tree.nodeTag(expr_node)) {
        .error_set_decl, .merge_error_sets, .error_union, .identifier, .field_access, .grouped_expression => {
            try collectErrorSetFromNode(ws, doc_id, scope, env_id, expr_node, out, depth + 1);
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            var cbuf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&cbuf, expr_node) orelse return;
            const callee_ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, call.ast.fn_expr, env_id, depth + 1);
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
    ws: *Workspace,
    doc_id: DocId,
    fn_decl_idx: DeclIndex,
    env_id: TypeEnvId,
    out: *ErrorSetResult,
    depth: u8,
) Allocator.Error!void {
    if (depth >= Workspace.max_resolve_depth) return;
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

    // Inferred error set (`fn foo() !T`): `firstToken(ret_node) - 1` is `.bang`.
    // Scan function body tokens for `error.<Name>` literals (bounded).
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
                    out.addName(tree.tokenSlice(t + 2));
                }
            }
        }
    }
}

pub fn resolveErrorSetFromTokenRange(
    ws: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    start_tok: Ast.TokenIndex,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!?ErrorSetResult {
    if (depth >= Workspace.max_resolve_depth or start_tok >= end_tok) return null;
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    var out: ErrorSetResult = .{};

    // Simple identifier scrutinee: `switch (err) { ... }`
    if (start_tok + 1 == end_tok and tree.tokenTag(start_tok) == .identifier) {
        const name = tree.tokenSlice(start_tok);
        if (Workspace.lookupInScopeChain(index, scope, name)) |didx| {
            try collectErrorSetFromDecl(ws, doc_id, didx, .none, &out, depth + 1);
            if (out.names_len > 0 or out.container != null) return out;
        }
        // Token-level recovery when mid-typing syntax errors (e.g. `error.|`) cause
        // `Ast.parse` to drop the enclosing `catch |err|` or `if (...) ... else |err|` node.
        if (try resolveErrorCaptureTokenFallback(ws, doc_id, start_tok, name, depth + 1)) |fallback_set| {
            return fallback_set;
        }
        return null;
    }

    return try resolveErrorSetEndingBeforeToken(ws, doc_id, scope, end_tok, depth + 1);
}

fn resolveErrorSetEndingBeforeToken(
    ws: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!?ErrorSetResult {
    if (depth >= Workspace.max_resolve_depth or end_tok == 0) return null;
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    var out: ErrorSetResult = .{};

    const prev = end_tok - 1;
    switch (tree.tokenTag(prev)) {
        .r_paren => {
            const lp = Workspace.findMatchingLParenInternal(tree, prev) orelse return null;
            if (lp > 0) {
                const before_lp = tree.tokenTag(lp - 1);
                if (before_lp == .identifier or before_lp == .r_paren or before_lp == .r_bracket or before_lp == .period_asterisk) {
                    if (try ws.resolveCalleeBeforeLParenInternal(doc_id, scope, lp, depth + 1)) |c| {
                        try collectErrorSetFromFn(ws, c.sym.doc_id, c.sym.decl_index, c.sym.env_id, &out, depth + 1);
                        if (out.names_len > 0 or out.container != null) return out;
                    }
                    return null;
                }
            }
            // Grouped expression `(expr)` -> unwrap parens.
            return try resolveErrorSetEndingBeforeToken(ws, doc_id, scope, prev, depth + 1);
        },
        .identifier => {
            const ident = tree.tokenSlice(prev);
            if (prev >= 2 and tree.tokenTag(prev - 1) == .period) {
                if (try ws.resolveDotChainBeforeToken(doc_id, scope, prev - 1)) |ct| {
                    const tidx = try ws.ensureIndex(ct.doc_id);
                    if (Workspace.lookupMember(tidx, ct.scope, ident)) |mdecl| {
                        try collectErrorSetFromDecl(ws, ct.doc_id, mdecl, ct.env_id, &out, depth + 1);
                        if (out.names_len > 0 or out.container != null) return out;
                    }
                }
                return null;
            }
            if (Workspace.lookupInScopeChain(index, scope, ident)) |didx| {
                try collectErrorSetFromDecl(ws, doc_id, didx, .none, &out, depth + 1);
                if (out.names_len > 0 or out.container != null) return out;
            }
            return null;
        },
        else => return null,
    }
}

fn resolveErrorCaptureTokenFallback(
    ws: *Workspace,
    doc_id: DocId,
    ident_tok: Ast.TokenIndex,
    capture_name: []const u8,
    depth: u8,
) Allocator.Error!?ErrorSetResult {
    if (depth >= Workspace.max_resolve_depth or ident_tok == 0) return null;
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
            std.mem.eql(u8, tree.tokenSlice(scan + 2), capture_name))
        {
            if (tag == .keyword_catch) {
                const catch_scope = Workspace.findScopeAt(index, tree.tokenStart(scan));
                return try resolveErrorSetEndingBeforeToken(ws, doc_id, catch_scope, scan, depth + 1);
            }
            // `if (<eu_expr>) |_| ... else |err|`
            if (Workspace.findEnclosingIfTokenInternal(tree, scan)) |if_tok| {
                if (if_tok + 2 < scan and tree.tokenTag(if_tok + 1) == .l_paren) {
                    const after_rp = Workspace.skipBalancedParensForwardInternal(tree, if_tok + 1, scan);
                    if (after_rp > if_tok + 2 and tree.tokenTag(after_rp - 1) == .r_paren) {
                        const if_scope = Workspace.findScopeAt(index, tree.tokenStart(if_tok));
                        return try resolveErrorSetEndingBeforeToken(ws, doc_id, if_scope, after_rp - 1, depth + 1);
                    }
                }
            }
        }
    }
    return null;
}

/// Resolves `error.<err_name>` to its declaring `enum_field` inside a named `error{ ... }` set.
pub fn resolveErrorDeclAt(
    ws: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    byte_offset: u32,
    err_name: []const u8,
) Allocator.Error!?SymbolRef {
    // 1. Check enclosing switch error set first (e.g. `switch (err) { error.OutOfMemory => ... }`).
    if (try ws.resolveSwitchContext(doc_id, byte_offset)) |sw| {
        if (sw.is_error_set) {
            if (sw.error_set.container) |ct| {
                const tidx = try ws.ensureIndex(ct.doc_id);
                if (Workspace.lookupMember(tidx, ct.scope, err_name)) |mdecl| {
                    return .{ .doc_id = ct.doc_id, .decl_index = mdecl, .env_id = ct.env_id };
                }
            }
            const tree = try ws.ensureAst(doc_id);
            if (Workspace.findEnclosingSwitchTokensInternal(tree, byte_offset)) |sw_toks| {
                const cond_scope = Workspace.findScopeAt(try ws.ensureIndex(doc_id), tree.tokenStart(sw_toks.lparen));
                if (sw_toks.lparen + 2 == sw_toks.rparen and tree.tokenTag(sw_toks.lparen + 1) == .identifier) {
                    const idx = try ws.ensureIndex(doc_id);
                    if (Workspace.lookupInScopeChain(idx, cond_scope, tree.tokenSlice(sw_toks.lparen + 1))) |didx| {
                        if (try findErrorMemberInDecl(ws, doc_id, didx, .none, err_name, 0)) |sym| return sym;
                    }
                }
            }
        }
    }

    // 2. Check enclosing function's return error set (handles merged `A || B` sets).
    const index = try ws.ensureIndex(doc_id);
    var cur: ?ScopeIndex = scope;
    while (cur) |sidx| {
        const sc = index.scopes[@backingInt(sidx)];
        if (sc.kind == .function) {
            if (Workspace.findDeclOwningScopeInternal(index, sidx)) |fn_decl_idx| {
                const fn_decl = index.decls[@backingInt(fn_decl_idx)];
                if (fn_decl.type_node.unwrap()) |ret_node| {
                    if (try findErrorMemberInNode(ws, doc_id, sidx, .none, ret_node, err_name, 0)) |sym| {
                        return sym;
                    }
                }
            }
            break;
        }
        cur = sc.parent.unwrap();
    }
    return null;
}

fn findErrorMemberInNode(
    ws: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    node: Ast.Node.Index,
    err_name: []const u8,
    depth: u8,
) Allocator.Error!?SymbolRef {
    if (depth >= Workspace.max_resolve_depth) return null;
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    switch (tree.nodeTag(node)) {
        .error_set_decl => {
            if (Workspace.findScopeByNodeInternal(tree, index, node)) |sidx| {
                if (Workspace.lookupMember(index, sidx, err_name)) |mdecl| {
                    return .{ .doc_id = doc_id, .decl_index = mdecl, .env_id = env_id };
                }
            }
        },
        .merge_error_sets => {
            const pair = tree.nodeData(node).node_and_node;
            if (try findErrorMemberInNode(ws, doc_id, scope, env_id, pair[0], err_name, depth + 1)) |s| return s;
            return try findErrorMemberInNode(ws, doc_id, scope, env_id, pair[1], err_name, depth + 1);
        },
        .error_union => {
            return try findErrorMemberInNode(ws, doc_id, scope, env_id, tree.nodeData(node).node_and_node[0], err_name, depth + 1);
        },
        .grouped_expression => {
            return try findErrorMemberInNode(ws, doc_id, scope, env_id, tree.nodeData(node).node_and_token[0], err_name, depth + 1);
        },
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(node));
            if (Workspace.lookupInScopeChain(index, scope, name)) |didx| {
                return try findErrorMemberInDecl(ws, doc_id, didx, env_id, err_name, depth + 1);
            }
        },
        .field_access => {
            const pair = tree.nodeData(node).node_and_token;
            const lhs_ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, pair[0], env_id, depth + 1);
            if (lhs_ty.containerTarget()) |ct| {
                const tidx = try ws.ensureIndex(ct.doc_id);
                if (Workspace.lookupMember(tidx, ct.scope, Workspace.stripQuotedIdent(tree.tokenSlice(pair[1])))) |mdecl| {
                    return try findErrorMemberInDecl(ws, ct.doc_id, mdecl, ct.env_id, err_name, depth + 1);
                }
            }
        },
        else => {},
    }
    return null;
}

fn findErrorMemberInDecl(
    ws: *Workspace,
    doc_id: DocId,
    decl_idx: DeclIndex,
    env_id: TypeEnvId,
    err_name: []const u8,
    depth: u8,
) Allocator.Error!?SymbolRef {
    if (depth >= Workspace.max_resolve_depth) return null;
    const index = try ws.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(decl_idx)];
    if (decl.body_scope.unwrap()) |bs| {
        if (index.scopes[@backingInt(bs)].kind == .error_set) {
            if (Workspace.lookupMember(index, bs, err_name)) |mdecl| {
                return .{ .doc_id = doc_id, .decl_index = mdecl, .env_id = env_id };
            }
            return null;
        }
    }
    if (decl.kind == .capture and decl.capture_kind == .error_capture) {
        if (decl.init_node.unwrap()) |eu_node| {
            const tree = try ws.ensureAst(doc_id);
            const parent_scope = index.scopes[@backingInt(decl.scope)].parent.unwrap() orelse decl.scope;
            if (tree.nodeTag(eu_node) == .call_one or tree.nodeTag(eu_node) == .call_one_comma or
                tree.nodeTag(eu_node) == .call or tree.nodeTag(eu_node) == .call_comma)
            {
                var cbuf: [1]Ast.Node.Index = undefined;
                if (tree.fullCall(&cbuf, eu_node)) |call| {
                    const callee_ty = try ws.resolveExprTypeWithEnvInternal(doc_id, parent_scope, call.ast.fn_expr, env_id, depth + 1);
                    if (callee_ty == .function) {
                        const sym = callee_ty.function;
                        const cidx = try ws.ensureIndex(sym.doc_id);
                        const fdecl = cidx.decls[@backingInt(sym.decl_index)];
                        if (fdecl.type_node.unwrap()) |ret_n| {
                            const fscope = fdecl.body_scope.unwrap() orelse fdecl.scope;
                            return try findErrorMemberInNode(ws, sym.doc_id, fscope, sym.env_id, ret_n, err_name, depth + 1);
                        }
                    }
                }
            }
            return try findErrorMemberInNode(ws, doc_id, parent_scope, env_id, eu_node, err_name, depth + 1);
        }
        return null;
    }
    if (decl.type_node.unwrap()) |tn| {
        if (try findErrorMemberInNode(ws, doc_id, decl.scope, env_id, tn, err_name, depth + 1)) |s| return s;
    }
    if (decl.init_node.unwrap()) |init_n| {
        return try findErrorMemberInNode(ws, doc_id, decl.scope, env_id, init_n, err_name, depth + 1);
    }
    return null;
}
