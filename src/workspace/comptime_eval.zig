//! Bounded comptime evaluator and Zig 0.17 `@typeInfo` / `std.meta` reflection engine.
//!
//! Strictly step- and depth-capped with zero heap allocations and zero loop execution.
//! Supports:
//!   - Comptime primitives, arithmetic, comparisons, boolean logic, `if`, `switch`, labeled blocks
//!   - `@hasDecl`, `@hasField` (both concrete containers and anonymous struct literals `spec`)
//!   - Fixed-pattern Zig 0.17 `@typeInfo(T).<variant>.<prop>` (incl. `.@"fn".return_type`) and
//!     `.field_types[i]`
//!   - Container/type-tag `switch (@typeInfo(T))` branching (e.g. `wing.Context`'s `hasLocals`,
//!     `db.Session.transact`'s `TxPayload`, `zio.meta.Payload`)
//!   - `std.meta.{Child, Elem, Tag, BackingInt, FieldEnum, DeclEnum}`
//!   - Guarded `std.MultiArrayList(T).items(.field)` slice inference (preserving optionality)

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
const ResolvedType = Workspace.ResolvedType;
const StructLiteralRef = Workspace.StructLiteralRef;
const TokenRange = Workspace.TokenRange;

pub const ComptimeValue = union(enum) {
    unknown,
    bool_val: bool,
    int_val: i64,
    null_val,
    type_val: ResolvedType,
    struct_lit: StructLiteralRef,
};

pub fn comptimeValuesEqual(a: ComptimeValue, b: ComptimeValue) bool {
    if (a == .unknown or b == .unknown) return false;
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .unknown => false,
        .bool_val => |ab| ab == b.bool_val,
        .int_val => |ai| ai == b.int_val,
        .null_val => true,
        .type_val => |at| at.eql(b.type_val),
        .struct_lit => |as| as.eql(b.struct_lit),
    };
}

/// Evaluates a bounded compile-time expression with strict depth & step caps (zero hang risk).
pub fn evalComptimeValue(
    ws: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    node: Ast.Node.Index,
    depth: u8,
    budget: *u32,
) Allocator.Error!ComptimeValue {
    if (depth >= Workspace.max_resolve_depth or budget.* == 0) return .unknown;
    budget.* -= 1;

    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    const tag = tree.nodeTag(node);

    switch (tag) {
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(node));
            if (env_id != .none) {
                if (ws.lookupTypeEnvInternal(env_id, name)) |bval| {
                    return switch (bval) {
                        .type_val => |t| .{ .type_val = t },
                        .bool_val => |b| .{ .bool_val = b },
                        .int_val => |i| .{ .int_val = i },
                        .null_val => .null_val,
                        .struct_lit => |sl| .{ .struct_lit = sl },
                    };
                }
            }
            if (std.mem.eql(u8, name, "true")) return .{ .bool_val = true };
            if (std.mem.eql(u8, name, "false")) return .{ .bool_val = false };
            if (std.mem.eql(u8, name, "null")) return .null_val;
            if (std.zig.primitives.isPrimitive(name)) return .{ .type_val = .{ .primitive = name } };

            if (Workspace.lookupInScopeChain(index, scope, name)) |didx| {
                const d = index.decls[@backingInt(didx)];
                if (d.kind == .constant) {
                    if (d.init_node.unwrap()) |init_n| {
                        const cv = try evalComptimeValue(ws, doc_id, d.scope, env_id, init_n, depth + 1, budget);
                        if (cv != .unknown) return cv;
                    }
                }
                const ty = try ws.resolveDeclTypeWithEnv(doc_id, didx, env_id, depth + 1);
                if (ty != .unknown) return .{ .type_val = ty };
            }
            return .unknown;
        },

        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        => return .{ .struct_lit = .{
            .doc_id = doc_id,
            .scope = scope,
            .node = node,
            .env_id = env_id,
        } },

        .number_literal => {
            const raw = tree.tokenSlice(tree.nodeMainToken(node));
            const val = std.fmt.parseInt(i64, raw, 0) catch return .unknown;
            return .{ .int_val = val };
        },

        .grouped_expression => {
            return try evalComptimeValue(ws, doc_id, scope, env_id, tree.nodeData(node).node_and_token[0], depth + 1, budget);
        },

        .@"comptime" => {
            return try evalComptimeValue(ws, doc_id, scope, env_id, tree.nodeData(node).node, depth + 1, budget);
        },

        .bool_not => {
            const inner = try evalComptimeValue(ws, doc_id, scope, env_id, tree.nodeData(node).node, depth + 1, budget);
            return if (inner == .bool_val) .{ .bool_val = !inner.bool_val } else .unknown;
        },

        .negation => {
            const inner = try evalComptimeValue(ws, doc_id, scope, env_id, tree.nodeData(node).node, depth + 1, budget);
            if (inner == .int_val and inner.int_val != std.math.minInt(i64)) {
                return .{ .int_val = -inner.int_val };
            }
            return .unknown;
        },

        .bool_and => {
            const pair = tree.nodeData(node).node_and_node;
            const lhs = try evalComptimeValue(ws, doc_id, scope, env_id, pair[0], depth + 1, budget);
            if (lhs != .bool_val) return .unknown;
            if (!lhs.bool_val) return .{ .bool_val = false };
            const rhs = try evalComptimeValue(ws, doc_id, scope, env_id, pair[1], depth + 1, budget);
            return if (rhs == .bool_val) rhs else .unknown;
        },

        .bool_or => {
            const pair = tree.nodeData(node).node_and_node;
            const lhs = try evalComptimeValue(ws, doc_id, scope, env_id, pair[0], depth + 1, budget);
            if (lhs != .bool_val) return .unknown;
            if (lhs.bool_val) return .{ .bool_val = true };
            const rhs = try evalComptimeValue(ws, doc_id, scope, env_id, pair[1], depth + 1, budget);
            return if (rhs == .bool_val) rhs else .unknown;
        },

        .equal_equal, .bang_equal => {
            const pair = tree.nodeData(node).node_and_node;
            const lhs = try evalComptimeValue(ws, doc_id, scope, env_id, pair[0], depth + 1, budget);
            const rhs = try evalComptimeValue(ws, doc_id, scope, env_id, pair[1], depth + 1, budget);
            if (lhs == .unknown or rhs == .unknown) return .unknown;
            const eq = comptimeValuesEqual(lhs, rhs);
            return .{ .bool_val = if (tag == .equal_equal) eq else !eq };
        },

        .less_than, .greater_than, .less_or_equal, .greater_or_equal => {
            const pair = tree.nodeData(node).node_and_node;
            const lhs = try evalComptimeValue(ws, doc_id, scope, env_id, pair[0], depth + 1, budget);
            const rhs = try evalComptimeValue(ws, doc_id, scope, env_id, pair[1], depth + 1, budget);
            if (lhs != .int_val or rhs != .int_val) return .unknown;
            return .{ .bool_val = switch (tag) {
                .less_than => lhs.int_val < rhs.int_val,
                .greater_than => lhs.int_val > rhs.int_val,
                .less_or_equal => lhs.int_val <= rhs.int_val,
                .greater_or_equal => lhs.int_val >= rhs.int_val,
                else => unreachable,
            } };
        },

        .add, .sub, .mul, .div => {
            const pair = tree.nodeData(node).node_and_node;
            const lhs = try evalComptimeValue(ws, doc_id, scope, env_id, pair[0], depth + 1, budget);
            const rhs = try evalComptimeValue(ws, doc_id, scope, env_id, pair[1], depth + 1, budget);
            if (lhs != .int_val or rhs != .int_val) return .unknown;
            const res: ?i64 = switch (tag) {
                .add => std.math.add(i64, lhs.int_val, rhs.int_val) catch null,
                .sub => std.math.sub(i64, lhs.int_val, rhs.int_val) catch null,
                .mul => std.math.mul(i64, lhs.int_val, rhs.int_val) catch null,
                .div => if (rhs.int_val != 0 and !(lhs.int_val == std.math.minInt(i64) and rhs.int_val == -1))
                    @divTrunc(lhs.int_val, rhs.int_val)
                else
                    null,
                else => unreachable,
            };
            return if (res) |v| .{ .int_val = v } else .unknown;
        },

        .if_simple, .@"if" => {
            const fi = tree.fullIf(node) orelse return .unknown;
            const cond_val = try evalComptimeValue(ws, doc_id, scope, env_id, fi.ast.cond_expr, depth + 1, budget);
            switch (cond_val) {
                .bool_val => |b| {
                    if (b) {
                        const then_scope = Workspace.findScopeAt(index, tree.tokenStart(tree.firstToken(fi.ast.then_expr)));
                        return try evalComptimeValue(ws, doc_id, then_scope, env_id, fi.ast.then_expr, depth + 1, budget);
                    } else if (fi.ast.else_expr.unwrap()) |else_n| {
                        const else_scope = Workspace.findScopeAt(index, tree.tokenStart(tree.firstToken(else_n)));
                        return try evalComptimeValue(ws, doc_id, else_scope, env_id, else_n, depth + 1, budget);
                    }
                },
                .null_val => {
                    if (fi.ast.else_expr.unwrap()) |else_n| {
                        const else_scope = Workspace.findScopeAt(index, tree.tokenStart(tree.firstToken(else_n)));
                        return try evalComptimeValue(ws, doc_id, else_scope, env_id, else_n, depth + 1, budget);
                    }
                },
                else => {},
            }
            return .unknown;
        },

        .@"switch", .switch_comma => {
            const sw = tree.fullSwitch(node) orelse return .unknown;
            // Container/type-tag `switch (@typeInfo(T))` branching (e.g. `hasLocals(State)`).
            if (try matchTypeInfoSwitchCase(ws, doc_id, scope, env_id, sw, depth + 1)) |matched_case| {
                const cscope = Workspace.findScopeAt(index, tree.tokenStart(tree.firstToken(matched_case.ast.target_expr)));
                return try evalComptimeValue(ws, doc_id, cscope, env_id, matched_case.ast.target_expr, depth + 1, budget);
            }
            const cond_val = try evalComptimeValue(ws, doc_id, scope, env_id, sw.ast.condition, depth + 1, budget);
            if (cond_val != .unknown) {
                var else_case: ?Ast.Node.Index = null;
                for (sw.ast.cases) |case_node| {
                    const sc = tree.fullSwitchCase(case_node) orelse continue;
                    if (sc.ast.values.len == 0) {
                        else_case = sc.ast.target_expr;
                        continue;
                    }
                    for (sc.ast.values) |v| {
                        const cv = try evalComptimeValue(ws, doc_id, scope, env_id, v, depth + 1, budget);
                        if (comptimeValuesEqual(cond_val, cv)) {
                            const cscope = Workspace.findScopeAt(index, tree.tokenStart(tree.firstToken(sc.ast.target_expr)));
                            return try evalComptimeValue(ws, doc_id, cscope, env_id, sc.ast.target_expr, depth + 1, budget);
                        }
                    }
                }
                if (else_case) |ec| {
                    const escope = Workspace.findScopeAt(index, tree.tokenStart(tree.firstToken(ec)));
                    return try evalComptimeValue(ws, doc_id, escope, env_id, ec, depth + 1, budget);
                }
            }
            return .unknown;
        },

        .block_two, .block_two_semicolon, .block, .block_semicolon => {
            var buf: [2]Ast.Node.Index = undefined;
            const stmts = tree.blockStatements(&buf, node) orelse return .unknown;
            for (stmts) |stmt| {
                if (tree.nodeTag(stmt) == .@"break") {
                    if (tree.nodeData(stmt).opt_token_and_opt_node[1].unwrap()) |val_node| {
                        const vscope = Workspace.findScopeAt(index, tree.tokenStart(tree.firstToken(val_node)));
                        const cv = try evalComptimeValue(ws, doc_id, vscope, env_id, val_node, depth + 1, budget);
                        if (cv != .unknown) return cv;
                    }
                }
            }
            return .unknown;
        },

        .call_one, .call_one_comma, .call, .call_comma => {
            // Bounded evaluation of small pure comptime helper functions returning `bool`
            // (e.g. `wing.Context`'s `hasLocals(State)`).
            var cbuf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&cbuf, node) orelse return .unknown;
            const callee_ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, call.ast.fn_expr, env_id, depth + 1);
            if (callee_ty != .function) return .unknown;
            const sym = callee_ty.function;
            const ctree = try ws.ensureAst(sym.doc_id);
            const cidx = try ws.ensureIndex(sym.doc_id);
            const cdecl = cidx.decls[@backingInt(sym.decl_index)];
            if (cdecl.kind != .function) return .unknown;
            const ret_n = cdecl.type_node.unwrap() orelse return .unknown;
            const is_bool_fn = ctree.nodeTag(ret_n) == .identifier and
                std.mem.eql(u8, ctree.tokenSlice(ctree.nodeMainToken(ret_n)), "bool");
            if (is_bool_fn) {
                if (cdecl.init_node.unwrap()) |body_node| {
                    var bbuf: [2]Ast.Node.Index = undefined;
                    if (ctree.blockStatements(&bbuf, body_node)) |stmts| {
                        const call_env = try ws.bindGenericCallFromAstInternal(
                            doc_id,
                            scope,
                            env_id,
                            sym,
                            call.ast.params,
                            false,
                            depth + 1,
                        );
                        const eval_scope = cdecl.body_scope.unwrap() orelse cdecl.scope;
                        for (stmts) |s| {
                            if (ctree.nodeTag(s) == .@"return") {
                                if (ctree.nodeData(s).opt_node.unwrap()) |rv| {
                                    const rscope = Workspace.findScopeAt(cidx, ctree.tokenStart(ctree.firstToken(rv)));
                                    const cv = try evalComptimeValue(ws, sym.doc_id, rscope, call_env, rv, depth + 1, budget);
                                    if (cv != .unknown) return cv;
                                }
                            } else if (ctree.nodeTag(s) == .if_simple or ctree.nodeTag(s) == .@"if") {
                                const fi = ctree.fullIf(s) orelse continue;
                                const cv = try evalComptimeValue(ws, sym.doc_id, eval_scope, call_env, fi.ast.cond_expr, depth + 1, budget);
                                if (cv == .bool_val) {
                                    const branch = if (cv.bool_val) fi.ast.then_expr else (fi.ast.else_expr.unwrap() orelse continue);
                                    if (ctree.nodeTag(branch) == .@"return") {
                                        if (ctree.nodeData(branch).opt_node.unwrap()) |rv| {
                                            const rscope = Workspace.findScopeAt(cidx, ctree.tokenStart(ctree.firstToken(rv)));
                                            const bcv = try evalComptimeValue(ws, sym.doc_id, rscope, call_env, rv, depth + 1, budget);
                                            if (bcv != .unknown) return bcv;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            const ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, node, env_id, depth + 1);
            return if (ty != .unknown) .{ .type_val = ty } else .unknown;
        },

        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            const bname = tree.tokenSlice(tree.nodeMainToken(node));
            var bbuf: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&bbuf, node) orelse return .unknown;

            if (std.mem.eql(u8, bname, "@TypeOf") and params.len >= 1) {
                if (try resolveStructLitRef(ws, doc_id, scope, env_id, params[0], depth + 1)) |sl| {
                    return .{ .struct_lit = sl };
                }
                const ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, params[0], env_id, depth + 1);
                return if (ty != .unknown) .{ .type_val = ty } else .unknown;
            }

            if (std.mem.eql(u8, bname, "@hasDecl") and params.len >= 2) {
                const target_ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, params[0], env_id, depth + 1);
                const decl_name = Workspace.extractStringLiteral(tree, params[1]) orelse return .unknown;
                const ct = target_ty.containerTarget() orelse return .{ .bool_val = false };
                const tidx = try ws.ensureIndex(ct.doc_id);
                if (Workspace.lookupMember(tidx, ct.scope, decl_name)) |m_idx| {
                    const m = tidx.decls[@backingInt(m_idx)];
                    // Zig 0.17: `@hasDecl` inspects `pub` non-field declarations only.
                    const is_pub_decl = m.is_pub and m.kind != .container_field and m.kind != .enum_field;
                    return .{ .bool_val = is_pub_decl };
                }
                return .{ .bool_val = false };
            }

            if (std.mem.eql(u8, bname, "@hasField") and params.len >= 2) {
                const field_name = Workspace.extractStringLiteral(tree, params[1]) orelse return .unknown;
                // Anonymous struct literal passed as comptime `spec: anytype` (e.g. `Db.compiled(M, .{ .as = User })`).
                if (try resolveStructLitRef(ws, doc_id, scope, env_id, params[0], depth + 1)) |sl| {
                    const has = (try lookupStructLitField(ws, sl, field_name)) != null;
                    return .{ .bool_val = has };
                }
                const target_ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, params[0], env_id, depth + 1);
                const ct = target_ty.containerTarget() orelse return .{ .bool_val = false };
                const tidx = try ws.ensureIndex(ct.doc_id);
                if (Workspace.lookupMember(tidx, ct.scope, field_name)) |m_idx| {
                    const m = tidx.decls[@backingInt(m_idx)];
                    const is_field = m.kind == .container_field or m.kind == .enum_field;
                    return .{ .bool_val = is_field };
                }
                return .{ .bool_val = false };
            }

            if (std.mem.eql(u8, bname, "@divCeil") and params.len >= 2) {
                const a = try evalComptimeValue(ws, doc_id, scope, env_id, params[0], depth + 1, budget);
                const b = try evalComptimeValue(ws, doc_id, scope, env_id, params[1], depth + 1, budget);
                if (a == .int_val and b == .int_val and b.int_val > 0) {
                    const q = std.math.divCeil(i64, a.int_val, b.int_val) catch return .unknown;
                    return .{ .int_val = q };
                }
                return .unknown;
            }
            return .unknown;
        },

        else => {
            const ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, node, env_id, depth + 1);
            if (ty != .unknown) return .{ .type_val = ty };
            return .unknown;
        },
    }
}

/// Resolves an expression (`spec`, `@TypeOf(spec)`, `const SpecT = @TypeOf(spec)`) to an
/// anonymous struct literal reference bound in `TypeEnv` or declared in scope.
pub fn resolveStructLitRef(
    ws: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    node: Ast.Node.Index,
    depth: u8,
) Allocator.Error!?StructLiteralRef {
    if (depth >= Workspace.max_resolve_depth) return null;
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    switch (tree.nodeTag(node)) {
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        => return .{
            .doc_id = doc_id,
            .scope = scope,
            .node = node,
            .env_id = env_id,
        },
        .grouped_expression => return try resolveStructLitRef(ws, doc_id, scope, env_id, tree.nodeData(node).node_and_token[0], depth + 1),
        .@"comptime" => return try resolveStructLitRef(ws, doc_id, scope, env_id, tree.nodeData(node).node, depth + 1),
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@TypeOf")) return null;
            var bbuf: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&bbuf, node) orelse return null;
            if (params.len == 0) return null;
            return try resolveStructLitRef(ws, doc_id, scope, env_id, params[0], depth + 1);
        },
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(node));
            if (env_id != .none) {
                if (ws.lookupTypeEnvInternal(env_id, name)) |bval| {
                    if (bval == .struct_lit) return bval.struct_lit;
                }
            }
            if (Workspace.lookupInScopeChain(index, scope, name)) |didx| {
                const d = index.decls[@backingInt(didx)];
                if (d.kind == .constant) {
                    if (d.init_node.unwrap()) |init_n| {
                        return try resolveStructLitRef(ws, doc_id, d.scope, env_id, init_n, depth + 1);
                    }
                }
            }
            return null;
        },
        else => return null,
    }
}

/// Finds the value AST node assigned to `.field_name = <val>` in an anonymous struct literal.
pub fn lookupStructLitField(
    ws: *Workspace,
    sl: StructLiteralRef,
    field_name: []const u8,
) Allocator.Error!?Ast.Node.Index {
    const tree = try ws.ensureAst(sl.doc_id);
    var sbuf: [2]Ast.Node.Index = undefined;
    const si = tree.fullStructInit(&sbuf, sl.node) orelse return null;
    for (si.ast.fields) |val_node| {
        const val_first = tree.firstToken(val_node);
        if (val_first < 2) continue;
        if (tree.tokenTag(val_first - 1) != .equal) continue;
        const name_tok = val_first - 2;
        if (tree.tokenTag(name_tok) != .identifier) continue;
        const fname = Workspace.stripQuotedIdent(tree.tokenSlice(name_tok));
        if (std.mem.eql(u8, fname, field_name)) return val_node;
    }
    return null;
}

/// Extracts the argument node `T` from `@typeInfo(T)`, returning `null` for any other expression.
pub fn extractTypeInfoArg(tree: *const Ast, node: Ast.Node.Index) ?Ast.Node.Index {
    switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {},
        else => return null,
    }
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@typeInfo")) return null;
    var bbuf: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&bbuf, node) orelse return null;
    return if (params.len == 1) params[0] else null;
}

/// Classifies a `ResolvedType` into its Zig `std.builtin.Type` active tag name.
pub fn classifyTypeInfoTag(ws: *Workspace, ty: ResolvedType) Allocator.Error!?[]const u8 {
    return switch (ty) {
        .unknown => null,
        .function => "fn",
        .field_enum_of, .decl_enum_of => "enum",
        .error_union_of_container => "error_union",
        .optional_of_container => "optional",
        .pointer_to_container => "pointer",
        .container => |c| blk: {
            const tidx = try ws.ensureIndex(c.doc_id);
            const sc = tidx.scopes[@backingInt(c.scope)];
            break :blk switch (sc.kind) {
                .container_struct, .file_root => "struct",
                .container_enum => "enum",
                .container_union => "union",
                .container_opaque => "opaque",
                .error_set => "error_set",
                else => null,
            };
        },
        .primitive => |raw_in| blk: {
            const p = std.mem.trim(u8, raw_in, " \t\r\n");
            if (p.len == 0) break :blk null;
            if (std.mem.indexOfScalar(u8, p, '!') != null) break :blk "error_union";
            if (p[0] == '?') break :blk "optional";
            if (p[0] == '*' or std.mem.startsWith(u8, p, "[]") or std.mem.startsWith(u8, p, "[:") or std.mem.startsWith(u8, p, "[*")) {
                break :blk "pointer";
            }
            if (p[0] == '[') break :blk "array";
            if (std.mem.eql(u8, p, "void")) break :blk "void";
            if (std.mem.eql(u8, p, "bool")) break :blk "bool";
            if (std.mem.eql(u8, p, "noreturn")) break :blk "noreturn";
            if (std.mem.eql(u8, p, "type")) break :blk "type";
            if (std.mem.eql(u8, p, "comptime_int")) break :blk "comptime_int";
            if (std.mem.eql(u8, p, "comptime_float")) break :blk "comptime_float";
            if (std.mem.eql(u8, p, "usize") or std.mem.eql(u8, p, "isize")) break :blk "int";
            if (std.mem.eql(u8, p, "f16") or std.mem.eql(u8, p, "f32") or std.mem.eql(u8, p, "f64") or
                std.mem.eql(u8, p, "f80") or std.mem.eql(u8, p, "f128")) break :blk "float";
            if (p.len >= 2 and (p[0] == 'u' or p[0] == 'i')) {
                if (std.fmt.parseInt(u32, p[1..], 10)) |_| break :blk "int" else |_| {}
            }
            break :blk null;
        },
    };
}

/// If `sw.ast.condition` is `@typeInfo(T)` and `T` resolves cleanly, returns the matching
/// switch prong (or `else` prong).
pub fn matchTypeInfoSwitchCase(
    ws: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    sw: Ast.full.Switch,
    depth: u8,
) Allocator.Error!?Ast.full.SwitchCase {
    if (depth >= Workspace.max_resolve_depth) return null;
    const tree = try ws.ensureAst(doc_id);
    const arg_node = extractTypeInfoArg(tree, sw.ast.condition) orelse return null;
    const arg_ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, arg_node, env_id, depth + 1);
    const tag_name = (try classifyTypeInfoTag(ws, arg_ty)) orelse return null;

    var else_case: ?Ast.full.SwitchCase = null;
    for (sw.ast.cases) |case_node| {
        const sc = tree.fullSwitchCase(case_node) orelse continue;
        if (sc.ast.values.len == 0) {
            else_case = sc;
            continue;
        }
        for (sc.ast.values) |v| {
            if (tree.nodeTag(v) == .enum_literal) {
                const vtag = Workspace.stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(v)));
                if (std.mem.eql(u8, vtag, tag_name)) return sc;
            }
        }
    }
    return else_case;
}

/// Returns true if `node` is `@typeInfo(...).@"fn".return_type` (whose Zig type is `?type`,
/// so `if (node) |ret|` unwraps optionality without stripping `!` from an error-union return type).
pub fn isTypeInfoFnReturnTypeNode(tree: *const Ast, node: Ast.Node.Index) bool {
    if (tree.nodeTag(node) != .field_access) return false;
    const outer = tree.nodeData(node).node_and_token;
    if (!std.mem.eql(u8, Workspace.stripQuotedIdent(tree.tokenSlice(outer[1])), "return_type")) return false;
    if (tree.nodeTag(outer[0]) != .field_access) return false;
    const inner = tree.nodeData(outer[0]).node_and_token;
    if (!std.mem.eql(u8, Workspace.stripQuotedIdent(tree.tokenSlice(inner[1])), "fn")) return false;
    return extractTypeInfoArg(tree, inner[0]) != null;
}

/// Resolves the declared return type of `sym` (preserving inferred `!T` error unions!).
fn resolveFnDeclaredReturnType(ws: *Workspace, sym: SymbolRef, depth: u8) Allocator.Error!ResolvedType {
    if (depth >= Workspace.max_resolve_depth) return .unknown;
    const ftree = try ws.ensureAst(sym.doc_id);
    const fidx = try ws.ensureIndex(sym.doc_id);
    const fdecl = fidx.decls[@backingInt(sym.decl_index)];
    if (fdecl.kind != .function) return .unknown;
    const ret_node = fdecl.type_node.unwrap() orelse return .unknown;
    const eval_scope = fdecl.body_scope.unwrap() orelse fdecl.scope;

    const ret_ty = try ws.resolveExprTypeWithEnvInternal(sym.doc_id, eval_scope, ret_node, sym.env_id, depth + 1);
    const ret_first = ftree.firstToken(ret_node);
    const is_inferred_eu = ret_first > 0 and ftree.tokenTag(ret_first - 1) == .bang;
    if (!is_inferred_eu) return ret_ty;

    return switch (ret_ty) {
        .container => |c| .{ .error_union_of_container = .{
            .doc_id = c.doc_id,
            .scope = c.scope,
            .name = c.name,
            .env_id = c.env_id,
        } },
        .primitive => |p| blk: {
            if (std.mem.indexOfScalar(u8, p, '!') != null) break :blk ret_ty;
            // Slice exact `!RetType` directly out of `ftree.source` (zero allocation!).
            const bang_start = ftree.tokenStart(ret_first - 1);
            const last_tok = ftree.lastToken(ret_node);
            const ret_end = ftree.tokenStart(last_tok) + @as(u32, @intCast(ftree.tokenSlice(last_tok).len));
            if (ret_end > bang_start and ret_end <= ftree.source.len and ret_end - bang_start <= 64) {
                const raw = std.mem.trim(u8, ftree.source[bang_start..ret_end], " \t\r\n");
                if (std.mem.indexOfScalar(u8, raw, '\n') == null) {
                    break :blk .{ .primitive = raw };
                }
            }
            break :blk ret_ty;
        },
        else => ret_ty,
    };
}

/// Fixed-pattern Zig 0.17 `@typeInfo(T).<variant>.<prop>` unwrapping (zero loop execution).
/// Supports:
/// - `@typeInfo(T).pointer.child`
/// - `@typeInfo(T).array.child`
/// - `@typeInfo(T).optional.child`
/// - `@typeInfo(T).error_union.payload`
/// - `@typeInfo(T).@"enum".tag_type`
/// - `@typeInfo(T).@"union".tag_type`
/// - `@typeInfo(Fn).@"fn".return_type`
pub fn resolveTypeInfoFieldAccess(
    ws: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    lhs_node: Ast.Node.Index,
    prop_raw: []const u8,
    depth: u8,
) Allocator.Error!?ResolvedType {
    if (depth >= Workspace.max_resolve_depth) return null;
    const tree = try ws.ensureAst(doc_id);
    if (tree.nodeTag(lhs_node) != .field_access) return null;

    const inner_pair = tree.nodeData(lhs_node).node_and_token;
    const target_expr = extractTypeInfoArg(tree, inner_pair[0]) orelse return null;

    const variant = Workspace.stripQuotedIdent(tree.tokenSlice(inner_pair[1]));
    const prop = Workspace.stripQuotedIdent(prop_raw);

    // `@typeInfo(Fn).@"fn".return_type` (unlocks `zio.spawnBlocking` and `db.Session.transact`).
    if (std.mem.eql(u8, variant, "fn") and std.mem.eql(u8, prop, "return_type")) {
        const fn_ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, target_expr, env_id, depth + 1);
        if (fn_ty == .function) {
            const ret = try resolveFnDeclaredReturnType(ws, fn_ty.function, depth + 1);
            return if (ret != .unknown) ret else null;
        }
        return null;
    }

    // Direct AST unwrapping first so expressions like `@typeInfo(*const i32).pointer.child`
    // and `@typeInfo(MyErr!User).error_union.payload` work with exact precision.
    const ttag = tree.nodeTag(target_expr);
    if (std.mem.eql(u8, variant, "pointer") and std.mem.eql(u8, prop, "child")) {
        if (tree.fullPtrType(target_expr)) |pt| {
            const c = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, pt.ast.child_type, env_id, depth + 1);
            if (c != .unknown) return c;
        }
        const ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, target_expr, env_id, depth + 1);
        const dr = ty.deref();
        if (dr != .unknown) return dr;
        const el = ty.elemType();
        if (el != .unknown) return el;
        return null;
    }
    if (std.mem.eql(u8, variant, "array") and std.mem.eql(u8, prop, "child")) {
        if (tree.fullArrayType(target_expr)) |at| {
            const c = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, at.ast.elem_type, env_id, depth + 1);
            if (c != .unknown) return c;
        }
        const ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, target_expr, env_id, depth + 1);
        const el = ty.elemType();
        return if (el != .unknown) el else null;
    }
    if (std.mem.eql(u8, variant, "optional") and std.mem.eql(u8, prop, "child")) {
        if (ttag == .optional_type) {
            const c = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, tree.nodeData(target_expr).node, env_id, depth + 1);
            if (c != .unknown) return c;
        }
        const ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, target_expr, env_id, depth + 1);
        const un = ty.unwrapOptional();
        return if (!un.eql(ty) or ty == .optional_of_container) un else null;
    }
    if (std.mem.eql(u8, variant, "error_union") and std.mem.eql(u8, prop, "payload")) {
        if (ttag == .error_union) {
            const c = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, tree.nodeData(target_expr).node_and_node[1], env_id, depth + 1);
            if (c != .unknown) return c;
        }
        const ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, target_expr, env_id, depth + 1);
        const un = ty.unwrapErrorUnion();
        return if (!un.eql(ty) or ty == .error_union_of_container) un else null;
    }
    if (std.mem.eql(u8, variant, "enum") and std.mem.eql(u8, prop, "tag_type")) {
        const ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, target_expr, env_id, depth + 1);
        if (ty.containerTarget()) |ct| {
            const bt = try ws.resolveContainerBackingIntInternal(ct, depth + 1);
            if (bt != .unknown) return bt;
        }
        return null;
    }
    if (std.mem.eql(u8, variant, "union") and std.mem.eql(u8, prop, "tag_type")) {
        const ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, target_expr, env_id, depth + 1);
        if (ty.containerTarget()) |ct| {
            const tidx = try ws.ensureIndex(ct.doc_id);
            const sc = tidx.scopes[@backingInt(ct.scope)];
            if (sc.kind == .container_union) {
                const ttree = try ws.ensureAst(ct.doc_id);
                if (sc.node.unwrap()) |cnode| {
                    var cbuf: [2]Ast.Node.Index = undefined;
                    if (ttree.fullContainerDecl(&cbuf, cnode)) |cd| {
                        if (cd.ast.arg.unwrap()) |tag_node| {
                            const pscope = sc.parent.unwrap() orelse .root;
                            const tag_ty = try ws.resolveExprTypeWithEnvInternal(ct.doc_id, pscope, tag_node, ct.env_id, depth + 1);
                            if (tag_ty != .unknown) return tag_ty;
                        }
                    }
                }
            }
        }
        return null;
    }
    return null;
}

/// Resolves payload field accesses inside `switch (@typeInfo(T))`:
/// e.g. `.error_union => |eu| eu.payload`, `.optional => |opt| opt.child`, `.pointer => |ptr| ptr.child`.
pub fn resolveTypeInfoSwitchCaptureField(
    ws: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    lhs_node: Ast.Node.Index,
    prop_raw: []const u8,
    depth: u8,
) Allocator.Error!?ResolvedType {
    if (depth >= Workspace.max_resolve_depth) return null;
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    if (tree.nodeTag(lhs_node) != .identifier) return null;
    const name = tree.tokenSlice(tree.nodeMainToken(lhs_node));
    const didx = Workspace.lookupInScopeChain(index, scope, name) orelse return null;
    const decl = index.decls[@backingInt(didx)];
    if (decl.kind != .capture) return null;
    if (decl.capture_kind != .switch_payload and decl.capture_kind != .switch_payload_ptr) return null;
    const cond_node = decl.init_node.unwrap() orelse return null;
    const target_expr = extractTypeInfoArg(tree, cond_node) orelse return null;

    const parent_scope = index.scopes[@backingInt(decl.scope)].parent.unwrap() orelse decl.scope;
    const target_ty = try ws.resolveExprTypeWithEnvInternal(doc_id, parent_scope, target_expr, env_id, depth + 1);
    if (target_ty == .unknown) return null;

    const prop = Workspace.stripQuotedIdent(prop_raw);
    if (std.mem.eql(u8, prop, "payload")) {
        const un = target_ty.unwrapErrorUnion();
        return if (un != .unknown) un else null;
    }
    if (std.mem.eql(u8, prop, "child")) {
        const un_opt = target_ty.unwrapOptional();
        if (!un_opt.eql(target_ty) or target_ty == .optional_of_container) return un_opt;
        const dr = target_ty.deref();
        if (dr != .unknown) return dr;
        const el = target_ty.elemType();
        if (el != .unknown) return el;
    }
    return null;
}

/// Fixed-pattern Zig 0.17 SoA `@typeInfo(T).@"struct".field_types[i]` / `.@"union".field_types[i]` unwrapping.
pub fn resolveTypeInfoFieldTypesIndex(
    ws: *Workspace,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    lhs_node: Ast.Node.Index,
    index_node: Ast.Node.Index,
    depth: u8,
) Allocator.Error!?ResolvedType {
    if (depth >= Workspace.max_resolve_depth) return null;
    const tree = try ws.ensureAst(doc_id);
    if (tree.nodeTag(lhs_node) != .field_access) return null;

    const outer_pair = tree.nodeData(lhs_node).node_and_token;
    if (!std.mem.eql(u8, Workspace.stripQuotedIdent(tree.tokenSlice(outer_pair[1])), "field_types")) return null;
    if (tree.nodeTag(outer_pair[0]) != .field_access) return null;

    const mid_pair = tree.nodeData(outer_pair[0]).node_and_token;
    const variant = Workspace.stripQuotedIdent(tree.tokenSlice(mid_pair[1]));
    if (!std.mem.eql(u8, variant, "struct") and !std.mem.eql(u8, variant, "union")) return null;

    const target_expr = extractTypeInfoArg(tree, mid_pair[0]) orelse return null;

    var budget: u32 = 32;
    const idx_val = try evalComptimeValue(ws, doc_id, scope, env_id, index_node, depth + 1, &budget);
    if (idx_val != .int_val or idx_val.int_val < 0) return null;
    const field_idx: usize = @intCast(idx_val.int_val);

    const target_ty = try ws.resolveExprTypeWithEnvInternal(doc_id, scope, target_expr, env_id, depth + 1);
    const ct = target_ty.containerTarget() orelse return null;
    const tidx = try ws.ensureIndex(ct.doc_id);
    const sc = tidx.scopes[@backingInt(ct.scope)];
    var seen: usize = 0;
    for (tidx.decls[sc.decls_start..][0..sc.decls_len], 0..) |d, off| {
        if (d.kind != .container_field) continue;
        if (seen == field_idx) {
            const didx: DeclIndex = @fromBackingInt(sc.decls_start + @as(u32, @intCast(off)));
            const fty = try ws.resolveDeclTypeWithEnv(ct.doc_id, didx, ct.env_id, depth + 1);
            return if (fty != .unknown) fty else null;
        }
        seen += 1;
    }
    return null;
}

/// Handles Zig 0.17 `std.meta` reflection helpers (`Child`, `Elem`, `Tag`, `BackingInt`,
/// `FieldEnum`, `DeclEnum`) from an AST call argument.
pub fn resolveStdMetaCall(
    ws: *Workspace,
    caller_doc: DocId,
    caller_scope: ScopeIndex,
    caller_env: TypeEnvId,
    callee: SymbolRef,
    arg_node: Ast.Node.Index,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= Workspace.max_resolve_depth) return .unknown;
    const callee_idx = try ws.ensureIndex(callee.doc_id);
    const callee_name = callee_idx.decls[@backingInt(callee.decl_index)].name;
    const arg_ty = try ws.resolveExprTypeWithEnvInternal(caller_doc, caller_scope, arg_node, caller_env, depth + 1);
    return try applyStdMetaHelper(ws, callee_name, arg_ty, depth);
}

/// Token-based counterpart of `resolveStdMetaCall` for type annotations & dot-chains.
pub fn resolveStdMetaCallTokens(
    ws: *Workspace,
    caller_doc: DocId,
    caller_scope: ScopeIndex,
    caller_env: TypeEnvId,
    callee: SymbolRef,
    arg0: TokenRange,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= Workspace.max_resolve_depth) return .unknown;
    const callee_idx = try ws.ensureIndex(callee.doc_id);
    const callee_name = callee_idx.decls[@backingInt(callee.decl_index)].name;
    const arg_ty = try ws.resolveArgTokenRangeInternal(caller_doc, caller_scope, caller_env, arg0.start, arg0.end, depth + 1);
    return try applyStdMetaHelper(ws, callee_name, arg_ty, depth);
}

fn applyStdMetaHelper(
    ws: *Workspace,
    callee_name: []const u8,
    arg_ty: ResolvedType,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (std.mem.eql(u8, callee_name, "FieldEnum")) {
        if (arg_ty.containerTarget()) |ct| {
            const cname = switch (arg_ty) {
                .container => |c| c.name,
                .pointer_to_container => |p| p.name,
                else => null,
            } orelse ws.containerNameInternal(ct.doc_id, ct.scope);
            return .{ .field_enum_of = .{
                .doc_id = ct.doc_id,
                .scope = ct.scope,
                .name = cname,
                .env_id = ct.env_id,
            } };
        }
        return .unknown;
    }

    if (std.mem.eql(u8, callee_name, "DeclEnum")) {
        if (arg_ty.containerTarget()) |ct| {
            const cname = switch (arg_ty) {
                .container => |c| c.name,
                .pointer_to_container => |p| p.name,
                else => null,
            } orelse ws.containerNameInternal(ct.doc_id, ct.scope);
            return .{ .decl_enum_of = .{
                .doc_id = ct.doc_id,
                .scope = ct.scope,
                .name = cname,
                .env_id = ct.env_id,
            } };
        }
        return .unknown;
    }

    if (std.mem.eql(u8, callee_name, "Child") or std.mem.eql(u8, callee_name, "Elem")) {
        return switch (arg_ty) {
            .pointer_to_container => |p| if (p.is_slice) arg_ty.elemType() else arg_ty.deref(),
            .optional_of_container => arg_ty.unwrapOptional(),
            .error_union_of_container => arg_ty.unwrapErrorUnion(),
            .primitive => blk: {
                const el = arg_ty.elemType();
                if (el != .unknown) break :blk el;
                const dr = arg_ty.deref();
                if (dr != .unknown) break :blk dr;
                const un = arg_ty.unwrapPayload();
                if (!un.eql(arg_ty)) break :blk un;
                break :blk .unknown;
            },
            else => .unknown,
        };
    }

    if (std.mem.eql(u8, callee_name, "BackingInt")) {
        if (arg_ty.containerTarget()) |ct| {
            return try ws.resolveContainerBackingIntInternal(ct, depth + 1);
        }
        return .unknown;
    }

    if (std.mem.eql(u8, callee_name, "Tag")) {
        if (arg_ty.containerTarget()) |ct| {
            const tidx = try ws.ensureIndex(ct.doc_id);
            const sc = tidx.scopes[@backingInt(ct.scope)];
            if (sc.kind == .container_union) {
                const ttree = try ws.ensureAst(ct.doc_id);
                if (sc.node.unwrap()) |cnode| {
                    var buf: [2]Ast.Node.Index = undefined;
                    if (ttree.fullContainerDecl(&buf, cnode)) |cd| {
                        if (cd.ast.arg.unwrap()) |tag_node| {
                            const pscope = sc.parent.unwrap() orelse .root;
                            const tag_ty = try ws.resolveExprTypeWithEnvInternal(ct.doc_id, pscope, tag_node, ct.env_id, depth + 1);
                            if (tag_ty != .unknown) return tag_ty;
                        }
                    }
                }
                return arg_ty;
            }
        }
        return .unknown;
    }

    return .unknown;
}

/// Returns true if `sym` is a `std.meta` reflection helper whose body returns `@Enum(...)`
/// or `@typeInfo`-derived types that should be handled directly by `resolveStdMetaCall*`.
pub fn isStdMetaSpecialHelper(ws: *Workspace, sym: SymbolRef) Allocator.Error!bool {
    const idx = try ws.ensureIndex(sym.doc_id);
    const name = idx.decls[@backingInt(sym.decl_index)].name;
    return std.mem.eql(u8, name, "FieldEnum") or std.mem.eql(u8, name, "DeclEnum");
}

/// Resolves `std.MultiArrayList(Elem).items(.field_name)` and `.slice().items(.field_name)`
/// to a slice of `@FieldType(Elem, "field_name")`, guarded strictly to `MultiArrayList`
/// containers and preserving optionality for `?Child` fields.
pub fn resolveMultiArrayListItems(
    ws: *Workspace,
    callee: SymbolRef,
    field_name: []const u8,
    depth: u8,
) Allocator.Error!?ResolvedType {
    if (depth >= Workspace.max_resolve_depth or callee.env_id == .none) return null;
    const callee_idx = try ws.ensureIndex(callee.doc_id);
    const decl = callee_idx.decls[@backingInt(callee.decl_index)];
    if (!std.mem.eql(u8, decl.name, "items")) return null;

    // Guard strictly to actual `MultiArrayList` definitions (avoid hijacking unrelated generic `.items()`).
    const doc_path = ws.getDoc(callee.doc_id).path;
    const in_mal_file = std.mem.endsWith(u8, doc_path, "multi_array_list.zig");
    var in_mal_scope = in_mal_file;
    if (!in_mal_scope) {
        var cur: ?ScopeIndex = decl.scope;
        while (cur) |sidx| {
            if (Workspace.findDeclOwningScopeInternal(callee_idx, sidx)) |owner_idx| {
                if (std.mem.indexOf(u8, callee_idx.decls[@backingInt(owner_idx)].name, "MultiArrayList") != null) {
                    in_mal_scope = true;
                    break;
                }
            }
            cur = callee_idx.scopes[@backingInt(sidx)].parent.unwrap();
        }
    }
    if (!in_mal_scope) return null;

    const elem_ty: ResolvedType = blk: {
        if (ws.lookupTypeEnvInternal(callee.env_id, "T")) |bv| {
            if (bv == .type_val) break :blk bv.type_val;
        }
        if (ws.firstBoundContainerInEnvInternal(callee.env_id)) |cty| break :blk cty;
        return null;
    };
    const elem_ct = elem_ty.containerTarget() orelse return null;
    const elem_idx = try ws.ensureIndex(elem_ct.doc_id);
    const field_decl = Workspace.lookupMember(elem_idx, elem_ct.scope, field_name) orelse return null;
    const fty = try ws.resolveDeclTypeWithEnv(elem_ct.doc_id, field_decl, elem_ct.env_id, depth + 1);
    return switch (fty) {
        .container => |c| .{ .pointer_to_container = .{
            .doc_id = c.doc_id,
            .scope = c.scope,
            .name = c.name,
            .is_slice = true,
            .is_const = false,
            .env_id = c.env_id,
        } },
        .primitive => |p| if (Workspace.wrapPrimitiveSliceInternal(p, false)) |s| .{ .primitive = s } else null,
        .pointer_to_container => |p| .{ .pointer_to_container = .{
            .doc_id = p.doc_id,
            .scope = p.scope,
            .name = p.name,
            .is_slice = true,
            .is_const = p.is_const,
            .env_id = p.env_id,
        } },
        .optional_of_container => |c| .{ .pointer_to_container = .{
            .doc_id = c.doc_id,
            .scope = c.scope,
            .name = c.name,
            .is_slice = true,
            .is_const = false,
            .elem_optional = true,
            .env_id = c.env_id,
        } },
        else => null,
    };
}
