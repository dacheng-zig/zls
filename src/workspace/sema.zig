//! Internal semantic query engine: AST & token-level type inference, generic `TypeEnv`
//! instantiation, `anytype` inference, dot-chains, struct/enum/call-site resolution.
//!
//! Strict acyclic module: imports ONLY `std` and `store.zig`.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const Store = @import("store.zig");
const sema = @This();

const DocId = Store.DocId;
const ScopeIndex = Store.ScopeIndex;
const DeclIndex = Store.DeclIndex;
const Decl = Store.Decl;
const DocumentIndex = Store.DocumentIndex;
const TypeEnvId = Store.TypeEnvId;
const SymbolRef = Store.SymbolRef;
const ContainerTarget = Store.ContainerTarget;
const ExpectedEnumTarget = Store.ExpectedEnumTarget;
const StructLiteralRef = Store.StructLiteralRef;
const ResolvedType = Store.ResolvedType;
const BindingValue = Store.BindingValue;
const TypeEnv = Store.TypeEnv;
const TokenRange = Store.TokenRange;
const CursorTarget = Store.CursorTarget;
const StructInitContext = Store.StructInitContext;
const ParamInfo = Store.ParamInfo;
const FnSignatureInfo = Store.FnSignatureInfo;
const CallSiteInfo = Store.CallSiteInfo;
const BuiltinCallSite = Store.BuiltinCallSite;
const DotReceiverInfo = Store.DotReceiverInfo;
const ResolvedCallee = Store.ResolvedCallee;
const ComptimeValue = Store.ComptimeValue;
const ExprCacheKey = Store.ExprCacheKey;
const AnytypeCacheKey = Store.AnytypeCacheKey;

const PostfixOp = union(enum) {
    call: struct {
        lparen: Ast.TokenIndex,
        rparen: Ast.TokenIndex,
    },
    index,
    slice,
    deref,
    unwrap,
};

const ChainSegment = struct {
    name: []const u8,
    ops: [4]PostfixOp = undefined,
    ops_len: u8 = 0,
};

const ExprBeforeResult = struct {
    ty: ResolvedType = .unknown,
    is_namespace_or_type: bool = false,
};

const max_resolve_depth = Store.max_resolve_depth;
const isContainerDeclTag = Store.isContainerDeclTag;
const extractImportSpecifier = Store.extractImportSpecifier;
const findScopeAt = Store.findScopeAt;
const lookupInScopeChain = Store.lookupInScopeChain;
const lookupMember = Store.lookupMember;
const enclosingContainerScope = Store.enclosingContainerScope;
const extractStringLiteral = Store.extractStringLiteral;
const isInsideFunctionScope = Store.isInsideFunctionScope;
const stripQuotedIdent = Store.stripQuotedIdent;
const cleanContainerDisplayName = Store.cleanContainerDisplayName;
const wrapPrimitiveSlice = Store.wrapPrimitiveSlice;
const wrapPrimitivePtr = Store.wrapPrimitivePtr;
const compactNodeSource = Store.compactNodeSource;
const findScopeByNode = Store.findScopeByNode;
const findDeclOwningScope = Store.findDeclOwningScope;
const findMatchingLParen = Store.findMatchingLParen;
const findMatchingLBracket = Store.findMatchingLBracket;
const findEnclosingIfToken = Store.findEnclosingIfToken;
const findEnclosingSwitchToken = Store.findEnclosingSwitchToken;
const skipBalancedParensForward = Store.skipBalancedParensForward;
const findTokenAtOffset = Store.findTokenAtOffset;

pub const evalComptimeValue = comptime_eval.eval;

pub fn resolveExprType(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    expr_node: Ast.Node.Index,
    depth: u8,
) Allocator.Error!ResolvedType {
    return try resolveExprTypeWithEnv(self, doc_id, scope, expr_node, .none, depth);
}

pub fn resolveExprTypeWithEnv(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    expr_node: Ast.Node.Index,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;

    const rg = self.enterResolve();
    defer rg.exit();
    if (rg.exhausted()) return .unknown;

    const cache_key: ExprCacheKey = .{
        .doc_id = doc_id,
        .scope = scope,
        .node = expr_node,
        .env_id = env_id,
    };
    const use_std_cache = (env_id == .none and self.isStdLibDoc(doc_id));
    if (use_std_cache) {
        if (self.std_expr_cache.get(cache_key)) |cached| return cached;
        if (self.expr_cache.get(cache_key)) |cached| return cached;
    } else {
        if (self.expr_cache.get(cache_key)) |cached| return cached;
    }

    const result = try resolveExprTypeUncached(self, doc_id, scope, expr_node, env_id, depth);
    // P0.3: Never poison `expr_cache` or `std_expr_cache` with a depth- or step-truncated `.unknown`.
    // R2: Never persist a `ResolvedType` carrying a revision-scoped `TypeEnvId` into `std_expr_cache`
    // (because `bumpRevision` clears `type_envs` and invalidates old `env_generation`).
    if (!self.resolve_exhausted and (result != .unknown or depth == 0)) {
        if (use_std_cache and !result.hasTypeEnv()) {
            if (self.std_expr_cache.count() < Store.max_expr_cache_entries) {
                try self.std_expr_cache.put(self.gpa, cache_key, result);
            }
        } else if (self.expr_cache.count() < Store.max_expr_cache_entries) {
            try self.expr_cache.put(self.gpa, cache_key, result);
        }
    }
    return result;
}

fn resolveExprTypeUncached(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    expr_node: Ast.Node.Index,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const tag = tree.nodeTag(expr_node);

    switch (tag) {
        .identifier => {
            const name = stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(expr_node)));
            if (env_id != .none) {
                if (self.lookupTypeEnv(env_id, name)) |bval| {
                    switch (bval) {
                        .type_val => |t| return t,
                        .bool_val => return .{ .primitive = "bool" },
                        .int_val => return .{ .primitive = "comptime_int" },
                        .null_val, .struct_lit => return .unknown,
                    }
                }
            }
            if (std.mem.eql(u8, name, "true") or std.mem.eql(u8, name, "false")) {
                return .{ .primitive = "bool" };
            }
            if (std.zig.primitives.isPrimitive(name)) {
                return .{ .primitive = name };
            }
            if (lookupInScopeChain(index, scope, name)) |decl_idx| {
                return try resolveDeclTypeWithEnv(self, doc_id, decl_idx, env_id, depth + 1);
            }
            return .unknown;
        },

        .field_access => {
            const pair = tree.nodeData(expr_node).node_and_token;
            const raw_field = tree.tokenSlice(pair[1]);
            // Fixed-pattern Zig 0.17 `@typeInfo(T).<variant>.<prop>` unwrapping (incl. `.@"fn".return_type`).
            if (try comptime_eval.resolveTypeInfoFieldAccess(self, doc_id, scope, env_id, pair[0], raw_field, depth + 1)) |ti_ty| {
                return ti_ty;
            }
            // Payload field access inside `switch (@typeInfo(T))` (e.g. `.error_union => |eu| eu.payload`).
            if (try comptime_eval.resolveTypeInfoSwitchCaptureField(self, doc_id, scope, env_id, pair[0], raw_field, depth + 1)) |cap_ty| {
                return cap_ty;
            }
            // Anonymous comptime struct literal field projection (e.g. `spec.as` in `CompiledQuery`).
            const field_name = stripQuotedIdent(raw_field);
            if (try comptime_eval.resolveStructLitRef(self, doc_id, scope, env_id, pair[0], depth + 1)) |sl| {
                if (try comptime_eval.lookupStructLitField(self, sl, field_name)) |val_node| {
                    return try resolveExprTypeWithEnv(self, sl.doc_id, sl.scope, val_node, sl.env_id, depth + 1);
                }
            }
            const lhs_ty = try resolveExprTypeWithEnv(self, doc_id, scope, pair[0], env_id, depth + 1);
            const target = lhs_ty.containerTarget() orelse return .unknown;
            const target_idx = try self.ensureIndex(target.doc_id);
            const member_decl = lookupMember(target_idx, target.scope, field_name) orelse return .unknown;
            return try resolveDeclTypeWithEnv(self, target.doc_id, member_decl, target.env_id, depth + 1);
        },

        .call_one, .call_one_comma, .call, .call_comma => {
            var cbuf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&cbuf, expr_node) orelse return .unknown;
            const callee_ty = try resolveExprTypeWithEnv(self, doc_id, scope, call.ast.fn_expr, env_id, depth + 1);
            switch (callee_ty) {
                .function => |sym| {
                    var is_method_call = false;
                    if (tree.nodeTag(call.ast.fn_expr) == .field_access and
                        (try isFunctionDeclSymbol(self, sym)) and
                        !(try isGenericTypeConstructor(self, sym)))
                    {
                        const recv_node = tree.nodeData(call.ast.fn_expr).node_and_token[0];
                        is_method_call = !(try isNodeTypeOrNamespace(self, doc_id, scope, env_id, recv_node, false, depth + 1));
                    }
                    // `std.MultiArrayList(T).items(.field)` & `.slice().items(.field)` inference (guarded).
                    if (call.ast.params.len == 1 and tree.nodeTag(call.ast.params[0]) == .enum_literal) {
                        const field_name = stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(call.ast.params[0])));
                        if (try comptime_eval.resolveMultiArrayListItems(self, sym, field_name, depth + 1)) |slice_ty| {
                            return slice_ty;
                        }
                    }
                    // `std.meta.FieldEnum(T)` & `std.meta.DeclEnum(T)` return `@Enum(...)` in stdlib,
                    // so intercept them before generic body evaluation returns `.primitive = "type"`.
                    if (call.ast.params.len == 1 and try comptime_eval.isStdMetaSpecialHelper(self, sym)) {
                        const special = try comptime_eval.resolveStdMetaCall(self, doc_id, scope, env_id, sym, call.ast.params[0], depth + 1);
                        if (special != .unknown) return special;
                    }
                    const call_env = try bindGenericCallFromAst(self, doc_id, scope, env_id, sym, call.ast.params, is_method_call, depth + 1);
                    const ret = try resolveFnCallReturnTypeWithEnv(self, sym.doc_id, sym.decl_index, call_env, depth + 1);
                    if (ret != .unknown and !(ret == .primitive and std.mem.eql(u8, ret.primitive, "type"))) {
                        return ret;
                    }
                    // Zig 0.17 `std.meta` reflection intrinsics (`Child`, `Elem`, `Tag`, `BackingInt`, `FieldEnum`, `DeclEnum`).
                    if (call.ast.params.len == 1) {
                        const meta_ty = try comptime_eval.resolveStdMetaCall(self, doc_id, scope, env_id, sym, call.ast.params[0], depth + 1);
                        if (meta_ty != .unknown) return meta_ty;
                    }
                    return ret;
                },
                else => return .unknown,
            }
        },

        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            const bname = tree.tokenSlice(tree.nodeMainToken(expr_node));
            if (std.mem.eql(u8, bname, "@This")) {
                return resolveThisContainer(self, doc_id, index, scope, env_id);
            }
            if (extractImportSpecifier(tree, expr_node)) |imp| {
                if (try resolveImportContainer(self, doc_id, imp.specifier)) |cty| return cty;
            }
            if (std.mem.eql(u8, bname, "@typeInfo")) {
                return try resolveStdBuiltinType(self);
            }
            var bbuf: [2]Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&bbuf, expr_node) orelse return .unknown;
            if (std.mem.eql(u8, bname, "@as") and params.len >= 1) {
                return try resolveExprTypeWithEnv(self, doc_id, scope, params[0], env_id, depth + 1);
            }
            if (std.mem.eql(u8, bname, "@TypeOf") and params.len >= 1) {
                for (params) |p| {
                    const ty = try resolveExprTypeWithEnv(self, doc_id, scope, p, env_id, depth + 1);
                    if (ty != .unknown) return ty;
                }
                return .unknown;
            }
            if (std.mem.eql(u8, bname, "@FieldType") and params.len >= 2) {
                const owner_ty = try resolveExprTypeWithEnv(self, doc_id, scope, params[0], env_id, depth + 1);
                const field_name = extractStringLiteral(tree, params[1]) orelse return .unknown;
                const ct = owner_ty.containerTarget() orelse return .unknown;
                const tidx = try self.ensureIndex(ct.doc_id);
                const member = lookupMember(tidx, ct.scope, field_name) orelse return .unknown;
                return try resolveDeclTypeWithEnv(self, ct.doc_id, member, ct.env_id, depth + 1);
            }
            if (std.mem.eql(u8, bname, "@backingInt") and params.len >= 1) {
                const arg_ty = try resolveExprTypeWithEnv(self, doc_id, scope, params[0], env_id, depth + 1);
                if (arg_ty.containerTarget()) |ct| {
                    return try resolveContainerBackingInt(self, ct, depth + 1);
                }
                return .unknown;
            }
            if (std.mem.eql(u8, bname, "@fromBackingInt") and params.len >= 1) {
                const main_tok = tree.nodeMainToken(expr_node);
                if (try resolveExpectedTypeAtDot(self, doc_id, scope, main_tok, depth + 1)) |exp| {
                    return exp;
                }
                return .unknown;
            }
            if (std.mem.eql(u8, bname, "@splat") and params.len >= 1) {
                const elem_ty = try resolveExprTypeWithEnv(self, doc_id, scope, params[0], env_id, depth + 1);
                return switch (elem_ty) {
                    .container => elem_ty.wrapSlice(false),
                    else => elem_ty,
                };
            }
            if (std.mem.eql(u8, bname, "@divCeil") and params.len >= 1) {
                return try resolveExprTypeWithEnv(self, doc_id, scope, params[0], env_id, depth + 1);
            }
            if (std.mem.eql(u8, bname, "@hasDecl") or std.mem.eql(u8, bname, "@hasField")) {
                return .{ .primitive = "bool" };
            }
            if (std.mem.eql(u8, bname, "@Struct") or std.mem.eql(u8, bname, "@Enum") or std.mem.eql(u8, bname, "@Union")) {
                return .{ .primitive = "type" };
            }
            if (std.mem.eql(u8, bname, "@constCast") and params.len >= 1) {
                const ty = try resolveExprTypeWithEnv(self, doc_id, scope, params[0], env_id, depth + 1);
                return ty.setTopPtrConst(false);
            }
            if ((std.mem.eql(u8, bname, "@alignCast") or
                std.mem.eql(u8, bname, "@volatileCast") or
                std.mem.eql(u8, bname, "@ptrCast")) and params.len >= 1)
            {
                return try resolveExprTypeWithEnv(self, doc_id, scope, params[0], env_id, depth + 1);
            }
            if (std.mem.eql(u8, bname, "@fieldParentPtr")) {
                if (params.len == 3) {
                    const parent_ty = try resolveExprTypeWithEnv(self, doc_id, scope, params[0], env_id, depth + 1);
                    return parent_ty.pointerTo(false);
                }
            }
            return .unknown;
        },

        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
            const pt = tree.fullPtrType(expr_node) orelse return .unknown;
            const child = try resolveExprTypeWithEnv(self, doc_id, scope, pt.ast.child_type, env_id, depth + 1);
            const ptr_kind: Store.PtrKind = switch (pt.size) {
                .one => .single,
                .slice => .slice,
                .many => .many,
                .c => .c,
            };
            const is_const = pt.const_token != null;
            return switch (child) {
                .container, .modified => child.wrapPtr(ptr_kind, is_const),
                .primitive => |p| blk: {
                    if (env_id == .none) {
                        if (compactNodeSource(tree, expr_node)) |src| break :blk .{ .primitive = src };
                    }
                    if (ptr_kind == .slice) {
                        if (wrapPrimitiveSlice(p, is_const)) |wrapped| break :blk .{ .primitive = wrapped };
                    } else if (ptr_kind == .single) {
                        if (wrapPrimitivePtr(p, is_const)) |wrapped| break :blk .{ .primitive = wrapped };
                    }
                    break :blk child.wrapPtr(ptr_kind, is_const);
                },
                else => .unknown,
            };
        },

        .array_type, .array_type_sentinel => {
            const at = tree.fullArrayType(expr_node) orelse return .unknown;
            const elem = try resolveExprTypeWithEnv(self, doc_id, scope, at.ast.elem_type, env_id, depth + 1);
            var maybe_len: ?u32 = null;
            var budget: u32 = 32;
            const len_cv = try comptime_eval.eval(self, doc_id, scope, env_id, at.ast.elem_count, depth + 1, &budget);
            if (len_cv == .int_val and len_cv.int_val >= 0 and len_cv.int_val <= std.math.maxInt(u32)) {
                maybe_len = @intCast(len_cv.int_val);
            }
            return switch (elem) {
                .container, .modified => elem.wrapArray(maybe_len),
                .primitive => if (env_id == .none) (if (compactNodeSource(tree, expr_node)) |src|
                    .{ .primitive = src }
                else
                    elem.wrapArray(maybe_len)) else elem.wrapArray(maybe_len),
                else => .unknown,
            };
        },

        .optional_type => {
            const child = try resolveExprTypeWithEnv(self, doc_id, scope, tree.nodeData(expr_node).node, env_id, depth + 1);
            return switch (child) {
                .container, .modified => child.wrapOptional(),
                .primitive => if (env_id == .none) (if (compactNodeSource(tree, expr_node)) |src|
                    .{ .primitive = src }
                else
                    child.wrapOptional()) else child.wrapOptional(),
                else => child,
            };
        },

        .error_union => {
            const rhs = tree.nodeData(expr_node).node_and_node[1];
            const child = try resolveExprTypeWithEnv(self, doc_id, scope, rhs, env_id, depth + 1);
            return switch (child) {
                .container, .modified => child.wrapErrorUnion(),
                .primitive => if (env_id == .none) (if (compactNodeSource(tree, expr_node)) |src|
                    .{ .primitive = src }
                else
                    child.wrapErrorUnion()) else child.wrapErrorUnion(),
                else => child,
            };
        },

        .@"try" => {
            const inner = try resolveExprTypeWithEnv(self, doc_id, scope, tree.nodeData(expr_node).node, env_id, depth + 1);
            return inner.unwrapErrorUnion();
        },

        .unwrap_optional => {
            const inner_node = tree.nodeData(expr_node).node_and_token[0];
            const inner = try resolveExprTypeWithEnv(self, doc_id, scope, inner_node, env_id, depth + 1);
            if (comptime_eval.isTypeInfoFnReturnTypeNode(tree, inner_node)) return inner;
            return inner.unwrapOptional();
        },

        .@"orelse" => {
            const pair = tree.nodeData(expr_node).node_and_node;
            const lhs = try resolveExprTypeWithEnv(self, doc_id, scope, pair[0], env_id, depth + 1);
            if (comptime_eval.isTypeInfoFnReturnTypeNode(tree, pair[0]) and lhs != .unknown) return lhs;
            const unwrapped = lhs.unwrapOptional();
            if (unwrapped != .unknown) return unwrapped;
            return try resolveExprTypeWithEnv(self, doc_id, scope, pair[1], env_id, depth + 1);
        },

        .@"catch" => {
            const pair = tree.nodeData(expr_node).node_and_node;
            const lhs = try resolveExprTypeWithEnv(self, doc_id, scope, pair[0], env_id, depth + 1);
            const unwrapped = lhs.unwrapErrorUnion();
            if (unwrapped != .unknown) return unwrapped;
            const rhs_scope = findScopeAt(index, tree.tokenStart(tree.firstToken(pair[1])));
            return try resolveExprTypeWithEnv(self, doc_id, rhs_scope, pair[1], env_id, depth + 1);
        },

        .address_of => {
            const inner = try resolveExprTypeWithEnv(self, doc_id, scope, tree.nodeData(expr_node).node, env_id, depth + 1);
            return inner.pointerTo(false);
        },

        .deref => {
            const inner = try resolveExprTypeWithEnv(self, doc_id, scope, tree.nodeData(expr_node).node, env_id, depth + 1);
            return inner.deref();
        },

        .array_access => {
            const pair = tree.nodeData(expr_node).node_and_node;
            // Fixed-pattern Zig 0.17 SoA `@typeInfo(T).@"struct".field_types[i]` unwrapping.
            if (try comptime_eval.resolveTypeInfoFieldTypesIndex(self, doc_id, scope, env_id, pair[0], pair[1], depth + 1)) |ft_ty| {
                return ft_ty;
            }
            const lhs_ty = try resolveExprTypeWithEnv(self, doc_id, scope, pair[0], env_id, depth + 1);
            return lhs_ty.elemType();
        },

        .slice_open, .slice, .slice_sentinel => {
            const sl = tree.fullSlice(expr_node) orelse return .unknown;
            const lhs_ty = try resolveExprTypeWithEnv(self, doc_id, scope, sl.ast.sliced, env_id, depth + 1);
            return lhs_ty.sliceType();
        },

        .if_simple, .@"if" => {
            const fi = tree.fullIf(expr_node) orelse return .unknown;
            var budget: u32 = 32;
            const cond_val = try comptime_eval.eval(self, doc_id, scope, env_id, fi.ast.cond_expr, depth + 1, &budget);
            switch (cond_val) {
                .bool_val => |b| {
                    if (b) {
                        const then_scope = findScopeAt(index, tree.tokenStart(tree.firstToken(fi.ast.then_expr)));
                        return try resolveExprTypeWithEnv(self, doc_id, then_scope, fi.ast.then_expr, env_id, depth + 1);
                    } else if (fi.ast.else_expr.unwrap()) |else_n| {
                        const else_scope = findScopeAt(index, tree.tokenStart(tree.firstToken(else_n)));
                        return try resolveExprTypeWithEnv(self, doc_id, else_scope, else_n, env_id, depth + 1);
                    }
                    return .unknown;
                },
                .null_val => {
                    if (fi.ast.else_expr.unwrap()) |else_n| {
                        const else_scope = findScopeAt(index, tree.tokenStart(tree.firstToken(else_n)));
                        return try resolveExprTypeWithEnv(self, doc_id, else_scope, else_n, env_id, depth + 1);
                    }
                    return .unknown;
                },
                else => {},
            }
            const then_scope = findScopeAt(index, tree.tokenStart(tree.firstToken(fi.ast.then_expr)));
            const then_ty = try resolveExprTypeWithEnv(self, doc_id, then_scope, fi.ast.then_expr, env_id, depth + 1);
            if (then_ty != .unknown) return then_ty;
            if (fi.ast.else_expr.unwrap()) |else_n| {
                const else_scope = findScopeAt(index, tree.tokenStart(tree.firstToken(else_n)));
                return try resolveExprTypeWithEnv(self, doc_id, else_scope, else_n, env_id, depth + 1);
            }
            return .unknown;
        },

        .@"switch", .switch_comma => {
            const sw = tree.fullSwitch(expr_node) orelse return .unknown;
            // Container/type-tag `switch (@typeInfo(T))` branching (e.g. `TxPayload`, `wing.Context`).
            if (try comptime_eval.matchTypeInfoSwitchCase(self, doc_id, scope, env_id, sw, depth + 1)) |matched_case| {
                const cscope = findScopeAt(index, tree.tokenStart(tree.firstToken(matched_case.ast.target_expr)));
                return try resolveExprTypeWithEnv(self, doc_id, cscope, matched_case.ast.target_expr, env_id, depth + 1);
            }
            var budget: u32 = 32;
            const cond_val = try comptime_eval.eval(self, doc_id, scope, env_id, sw.ast.condition, depth + 1, &budget);
            if (cond_val != .unknown) {
                var else_case: ?Ast.Node.Index = null;
                for (sw.ast.cases) |case_node| {
                    const sc = tree.fullSwitchCase(case_node) orelse continue;
                    if (sc.ast.values.len == 0) {
                        else_case = sc.ast.target_expr;
                        continue;
                    }
                    for (sc.ast.values) |v| {
                        const cv = try comptime_eval.eval(self, doc_id, scope, env_id, v, depth + 1, &budget);
                        if (comptime_eval.comptimeValuesEqual(cond_val, cv)) {
                            const cscope = findScopeAt(index, tree.tokenStart(tree.firstToken(sc.ast.target_expr)));
                            return try resolveExprTypeWithEnv(self, doc_id, cscope, sc.ast.target_expr, env_id, depth + 1);
                        }
                    }
                }
                if (else_case) |ec| {
                    const escope = findScopeAt(index, tree.tokenStart(tree.firstToken(ec)));
                    return try resolveExprTypeWithEnv(self, doc_id, escope, ec, env_id, depth + 1);
                }
            }
            for (sw.ast.cases) |case_node| {
                const sc = tree.fullSwitchCase(case_node) orelse continue;
                const cscope = findScopeAt(index, tree.tokenStart(tree.firstToken(sc.ast.target_expr)));
                const target_ty = try resolveExprTypeWithEnv(self, doc_id, cscope, sc.ast.target_expr, env_id, depth + 1);
                if (target_ty != .unknown) return target_ty;
            }
            return .unknown;
        },

        .block_two, .block_two_semicolon, .block, .block_semicolon => {
            return try resolveBlockBreakType(self, doc_id, expr_node, env_id, depth + 1);
        },

        .grouped_expression => {
            return try resolveExprTypeWithEnv(self, doc_id, scope, tree.nodeData(expr_node).node_and_token[0], env_id, depth + 1);
        },

        .@"comptime" => {
            return try resolveExprTypeWithEnv(self, doc_id, scope, tree.nodeData(expr_node).node, env_id, depth + 1);
        },

        .struct_init_one, .struct_init_one_comma, .struct_init, .struct_init_comma => {
            var sbuf: [2]Ast.Node.Index = undefined;
            const si = tree.fullStructInit(&sbuf, expr_node) orelse return .unknown;
            if (si.ast.type_expr.unwrap()) |ty_node| {
                return try resolveExprTypeWithEnv(self, doc_id, scope, ty_node, env_id, depth + 1);
            }
            return .unknown;
        },

        .array_init_one,
        .array_init_one_comma,
        .array_init_dot_two,
        .array_init_dot_two_comma,
        .array_init_dot,
        .array_init_dot_comma,
        .array_init,
        .array_init_comma,
        => {
            var abuf: [2]Ast.Node.Index = undefined;
            const ai = tree.fullArrayInit(&abuf, expr_node) orelse return .unknown;
            if (ai.ast.type_expr.unwrap()) |ty_node| {
                return try resolveExprTypeWithEnv(self, doc_id, scope, ty_node, env_id, depth + 1);
            }
            if (ai.ast.elements.len > 0) {
                const first_ty = try resolveExprTypeWithEnv(self, doc_id, scope, ai.ast.elements[0], env_id, depth + 1);
                return switch (first_ty) {
                    .container, .primitive, .modified => first_ty.wrapArray(@intCast(ai.ast.elements.len)),
                    else => .unknown,
                };
            }
            return .unknown;
        },

        .enum_literal => {
            const main_tok = tree.nodeMainToken(expr_node);
            if (main_tok > 0) {
                if (try resolveExpectedEnumTargetDepth(self, doc_id, tree.tokenStart(main_tok - 1), depth + 1)) |et| {
                    const cname = self.containerName(et.doc_id, et.scope);
                    switch (et.kind) {
                        .enum_or_union, .container_decl => {
                            const tidx = try self.ensureIndex(et.doc_id);
                            const name = stripQuotedIdent(tree.tokenSlice(main_tok));
                            if (lookupMemberForEnumTarget(tidx, et, name)) |mdecl| {
                                const d = tidx.decls[@backingInt(mdecl)];
                                if (d.kind == .function or d.kind == .constant or d.kind == .variable) {
                                    const mty = try resolveDeclTypeWithEnv(self, et.doc_id, mdecl, et.env_id, depth + 1);
                                    if (mty != .unknown) return mty;
                                }
                            }
                            return .{ .container = .{
                                .doc_id = et.doc_id,
                                .scope = et.scope,
                                .name = cname,
                                .env_id = et.env_id,
                            } };
                        },
                        .field_enum => return .{ .field_enum_of = .{
                            .doc_id = et.doc_id,
                            .scope = et.scope,
                            .name = cname,
                            .env_id = et.env_id,
                        } },
                        .decl_enum => return .{ .decl_enum_of = .{
                            .doc_id = et.doc_id,
                            .scope = et.scope,
                            .name = cname,
                            .env_id = et.env_id,
                        } },
                    }
                }
            }
            return .unknown;
        },

        .equal_equal,
        .bang_equal,
        .less_than,
        .greater_than,
        .less_or_equal,
        .greater_or_equal,
        .bool_and,
        .bool_or,
        .bool_not,
        => return .{ .primitive = "bool" },

        .number_literal => {
            const raw = tree.tokenSlice(tree.nodeMainToken(expr_node));
            const is_float = if (std.mem.startsWith(u8, raw, "0x") or std.mem.startsWith(u8, raw, "0X"))
                std.mem.findAny(u8, raw, ".pP") != null
            else
                std.mem.findAny(u8, raw, ".eE") != null;
            return .{ .primitive = if (is_float) "comptime_float" else "comptime_int" };
        },
        .string_literal, .multiline_string_literal => return .{ .primitive = "[]const u8" },
        .char_literal => return .{ .primitive = "u8" },

        .error_set_decl => {
            if (findScopeByNode(tree, index, expr_node)) |sidx| {
                return .{ .container = .{
                    .doc_id = doc_id,
                    .scope = sidx,
                    .name = self.containerName(doc_id, sidx) orelse compactNodeSource(tree, expr_node) orelse "anyerror",
                    .env_id = env_id,
                } };
            }
            if (compactNodeSource(tree, expr_node)) |src| {
                return .{ .primitive = src };
            }
            return .unknown;
        },

        else => {
            if (isContainerDeclTag(tag)) {
                if (findScopeByNode(tree, index, expr_node)) |sidx| {
                    return .{ .container = .{
                        .doc_id = doc_id,
                        .scope = sidx,
                        .env_id = env_id,
                    } };
                }
            }
            return .unknown;
        },
    }
}

/// Resolves `@typeInfo(...)`'s return type (`std.lang.Type` in Zig 0.17).
fn resolveStdBuiltinType(self: *Store) Allocator.Error!ResolvedType {
    const std_dir = self.std_dir orelse return .unknown;
    const path = try std.Io.Dir.path.join(self.gpa, &.{ std_dir, "lang.zig" });
    defer self.gpa.free(path);
    const doc_id = (try self.loadFileFromDisk(path)) orelse return .unknown;
    const idx = try self.ensureIndex(doc_id);
    const type_decl = lookupMember(idx, .root, "Type") orelse return .unknown;
    const decl = idx.decls[@backingInt(type_decl)];
    if (decl.body_scope.unwrap()) |body_scope| {
        return .{ .container = .{
            .doc_id = doc_id,
            .scope = body_scope,
            .name = "std.lang.Type",
        } };
    }
    return .unknown;
}

fn smallestUnsignedIntForEnumCount(count: usize) ResolvedType {
    if (count == 0) return .{ .primitive = "noreturn" };
    if (count == 1) return .{ .primitive = "u0" };
    const bits: usize = @bitSizeOf(usize) - @clz(count - 1);
    const names = [_][]const u8{
        "u0", "u1",  "u2",  "u3",  "u4",  "u5",  "u6",  "u7",  "u8",
        "u9", "u10", "u11", "u12", "u13", "u14", "u15", "u16",
    };
    if (bits < names.len) return .{ .primitive = names[bits] };
    if (bits <= 32) return .{ .primitive = "u32" };
    return .{ .primitive = "u64" };
}

fn declCallableProtoNode(tree: *const Ast, decl: Decl) ?Ast.Node.Index {
    if (decl.kind == .function) {
        return if (tree.nodeTag(decl.node) == .fn_decl)
            tree.nodeData(decl.node).node_and_node[0]
        else
            decl.node;
    }
    var cur = decl.type_node.unwrap() orelse return null;
    var steps: u8 = 0;
    while (steps < 4) : (steps += 1) {
        var pbuf: [1]Ast.Node.Index = undefined;
        if (tree.fullFnProto(&pbuf, cur) != null) return cur;
        if (tree.nodeTag(cur) == .optional_type) {
            cur = tree.nodeData(cur).node;
            continue;
        }
        if (tree.fullPtrType(cur)) |pt| {
            if (pt.size == .one) {
                cur = pt.ast.child_type;
                continue;
            }
        }
        break;
    }
    return null;
}

fn isFunctionDeclSymbol(self: *Store, sym: SymbolRef) Allocator.Error!bool {
    const idx = try self.ensureIndex(sym.doc_id);
    return idx.decls[@backingInt(sym.decl_index)].kind == .function;
}

pub fn resolveContainerBackingInt(self: *Store, ct: ContainerTarget, depth: u8) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const tree = try self.ensureAst(ct.doc_id);
    const index = try self.ensureIndex(ct.doc_id);
    const sc = index.scopes[@backingInt(ct.scope)];
    const cnode = sc.node.unwrap() orelse return .unknown;
    var buf: [2]Ast.Node.Index = undefined;
    const cd = tree.fullContainerDecl(&buf, cnode) orelse return .unknown;
    if (cd.ast.arg.unwrap()) |arg_node| {
        const parent_scope = sc.parent.unwrap() orelse .root;
        const ty = try resolveExprTypeWithEnv(self, ct.doc_id, parent_scope, arg_node, ct.env_id, depth + 1);
        if (ty != .unknown) {
            if (sc.kind == .container_union) {
                if (ty.containerTarget()) |tag_ct| {
                    return try resolveContainerBackingInt(self, tag_ct, depth + 1);
                }
            }
            return ty;
        }
    }
    if (sc.kind == .container_enum or sc.kind == .container_union) {
        var count: usize = 0;
        for (index.scopeDecls(ct.scope)) |d| {
            if (d.kind == .enum_field or (sc.kind == .container_union and d.kind == .container_field)) {
                count += 1;
            }
        }
        if (sc.kind == .container_enum) return smallestUnsignedIntForEnumCount(count);
        const ctag = tree.nodeTag(cnode);
        const is_auto_tagged = switch (ctag) {
            .tagged_union,
            .tagged_union_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            => true,
            else => false,
        };
        if (is_auto_tagged) return smallestUnsignedIntForEnumCount(count);
    }
    return .unknown;
}

fn resolveThisContainer(
    self: *const Store,
    doc_id: DocId,
    index: *const DocumentIndex,
    scope: ScopeIndex,
    env_id: TypeEnvId,
) ResolvedType {
    const cscope = enclosingContainerScope(index, scope);
    const cname: ?[]const u8 = if (cscope == .root)
        cleanContainerDisplayName(self.getDoc(doc_id).path)
    else
        self.containerName(doc_id, cscope);
    return .{ .container = .{
        .doc_id = doc_id,
        .scope = cscope,
        .name = cname,
        .env_id = if (isInsideFunctionScope(index, cscope)) env_id else .none,
    } };
}

fn resolveImportContainer(self: *Store, doc_id: DocId, specifier: []const u8) Allocator.Error!?ResolvedType {
    const imp_doc = (try self.resolveImport(doc_id, specifier)) orelse return null;
    _ = try self.ensureIndex(imp_doc);
    return .{ .container = .{
        .doc_id = imp_doc,
        .scope = .root,
        .name = cleanContainerDisplayName(specifier),
    } };
}

fn isNodeTypeOrNamespace(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    node: Ast.Node.Index,
    allow_unresolved_fallback: bool,
    depth: u8,
) Allocator.Error!bool {
    if (depth >= max_resolve_depth) return false;
    const rg = self.enterResolve();
    defer rg.exit();
    if (rg.exhausted()) return false;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const tag = tree.nodeTag(node);
    if (isContainerDeclTag(tag)) return true;
    switch (tag) {
        .ptr_type_aligned,
        .ptr_type_sentinel,
        .ptr_type,
        .ptr_type_bit_range,
        .optional_type,
        .error_union,
        .array_type,
        .array_type_sentinel,
        .error_set_decl,
        .merge_error_sets,
        => return true,
        .identifier => {
            const name = stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(node)));
            if (env_id != .none) {
                if (self.lookupTypeEnv(env_id, name)) |bv| {
                    if (bv == .type_val) return true;
                }
            }
            if (std.zig.primitives.isPrimitive(name)) return true;
            if (lookupInScopeChain(index, scope, name)) |didx| {
                return try isDeclTypeOrNamespace(self, doc_id, index.decls[@backingInt(didx)], depth + 1);
            }
            return false;
        },
        .field_access => {
            const pair = tree.nodeData(node).node_and_token;
            const lhs_ty = try resolveExprTypeWithEnv(self, doc_id, scope, pair[0], env_id, depth + 1);
            if (lhs_ty.containerTarget()) |ct| {
                const tidx = try self.ensureIndex(ct.doc_id);
                const mdecl = lookupMember(tidx, ct.scope, stripQuotedIdent(tree.tokenSlice(pair[1]))) orelse return false;
                return try isDeclTypeOrNamespace(self, ct.doc_id, tidx.decls[@backingInt(mdecl)], depth + 1);
            }
            if (allow_unresolved_fallback) {
                return try isNodeTypeOrNamespace(self, doc_id, scope, env_id, pair[0], true, depth + 1);
            }
            return false;
        },
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            const bname = tree.tokenSlice(tree.nodeMainToken(node));
            return std.mem.eql(u8, bname, "@This") or std.mem.eql(u8, bname, "@import") or
                std.mem.eql(u8, bname, "@TypeOf") or std.mem.eql(u8, bname, "@FieldType");
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            var cbuf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&cbuf, node) orelse return false;
            const callee = try resolveExprTypeWithEnv(self, doc_id, scope, call.ast.fn_expr, env_id, depth + 1);
            if (callee == .function) return try isGenericTypeConstructor(self, callee.function);
            if (allow_unresolved_fallback and callee == .unknown) {
                const ctok = tree.lastToken(call.ast.fn_expr);
                if (tree.tokenTag(ctok) == .identifier) {
                    const cname = stripQuotedIdent(tree.tokenSlice(ctok));
                    if (cname.len > 0 and std.ascii.isUpper(cname[0])) return true;
                }
            }
            return false;
        },
        .grouped_expression => return try isNodeTypeOrNamespace(
            self,
            doc_id,
            scope,
            env_id,
            tree.nodeData(node).node_and_token[0],
            allow_unresolved_fallback,
            depth + 1,
        ),
        else => return false,
    }
}

fn isFnParamAnytype(self: *Store, sym: SymbolRef, param_index: u32) Allocator.Error!bool {
    const tree = try self.ensureAst(sym.doc_id);
    const index = try self.ensureIndex(sym.doc_id);
    const decl = index.decls[@backingInt(sym.decl_index)];
    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = Store.declFnProto(tree, decl, &pbuf) orelse return false;
    var it = proto.iterate(tree);
    var i: u32 = 0;
    while (it.next()) |param| : (i += 1) {
        if (i == param_index) {
            return param.type_expr == null and param.anytype_ellipsis3 != null;
        }
    }
    return false;
}

fn resolveBlockBreakType(
    self: *Store,
    doc_id: DocId,
    block_node: Ast.Node.Index,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    var buf: [2]Ast.Node.Index = undefined;
    const stmts = tree.blockStatements(&buf, block_node) orelse return .unknown;
    for (stmts) |stmt| {
        if (tree.nodeTag(stmt) == .@"break") {
            if (tree.nodeData(stmt).opt_token_and_opt_node[1].unwrap()) |val_node| {
                const vscope = findScopeAt(index, tree.tokenStart(tree.firstToken(val_node)));
                const ty = try resolveExprTypeWithEnv(self, doc_id, vscope, val_node, env_id, depth + 1);
                if (ty != .unknown) return ty;
            }
        }
    }
    return .unknown;
}

pub fn resolveDeclType(self: *Store, doc_id: DocId, decl_idx: DeclIndex, depth: u8) Allocator.Error!ResolvedType {
    return try resolveDeclTypeWithEnv(self, doc_id, decl_idx, .none, depth);
}

pub fn resolveDeclTypeWithEnv(
    self: *Store,
    doc_id: DocId,
    decl_idx: DeclIndex,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const index = try self.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(decl_idx)];

    switch (decl.kind) {
        .type_struct, .type_enum, .type_union, .type_opaque => {
            if (decl.body_scope.unwrap()) |bs| {
                return .{ .container = .{
                    .doc_id = doc_id,
                    .scope = bs,
                    .name = decl.name,
                    .env_id = if (isInsideFunctionScope(index, bs)) env_id else .none,
                } };
            }
        },
        .container_field, .constant => {
            if (decl.body_scope.unwrap()) |bs| {
                return .{ .container = .{
                    .doc_id = doc_id,
                    .scope = bs,
                    .name = decl.name,
                    .env_id = if (isInsideFunctionScope(index, bs)) env_id else .none,
                } };
            }
        },
        .function => return .{ .function = .{ .doc_id = doc_id, .decl_index = decl_idx, .env_id = env_id } },
        .capture => return try resolveCaptureType(self, doc_id, index, decl, env_id, depth + 1),
        .parameter => {
            if (env_id != .none) {
                if (self.lookupTypeEnv(env_id, decl.name)) |bval| {
                    if (bval == .type_val) return bval.type_val;
                }
            }
            if (decl.type_node == .none) {
                return try resolveAnytypeParam(self, doc_id, decl.scope, decl_idx, depth + 1);
            }
        },
        else => {},
    }

    if (decl.type_node.unwrap()) |ty_node| {
        const check_tree = try self.ensureAst(doc_id);
        if (declCallableProtoNode(check_tree, decl) != null) {
            return .{ .function = .{ .doc_id = doc_id, .decl_index = decl_idx, .env_id = env_id } };
        }
        const ty = try resolveExprTypeWithEnv(self, doc_id, decl.scope, ty_node, env_id, depth + 1);
        // For `const RowT: type = <type_expr>;`, evaluate the initializer so `RowT` resolves to the
        // concrete type (`User`) rather than stopping at `.primitive = "type"`.
        const is_type_alias_const = decl.kind == .constant and
            decl.init_node != .none and
            ty == .primitive and std.mem.eql(u8, ty.primitive, "type");
        if (ty != .unknown and !is_type_alias_const) return ty;
        if (is_type_alias_const) {
            const init_ty = try resolveExprTypeWithEnv(self, doc_id, decl.scope, decl.init_node.unwrap().?, env_id, depth + 1);
            if (init_ty != .unknown) return init_ty;
            return ty;
        }
    }

    if (decl.init_node.unwrap()) |init_node| {
        const tree = try self.ensureAst(doc_id);
        if (tree.nodeTag(init_node) == .assign_destructure) {
            return try resolveDestructuredVarType(self, doc_id, decl, init_node, env_id, depth + 1);
        }
        return try resolveExprTypeWithEnv(self, doc_id, decl.scope, init_node, env_id, depth + 1);
    }

    return .unknown;
}

fn resolveDestructuredVarType(
    self: *Store,
    doc_id: DocId,
    decl: Decl,
    ad_node: Ast.Node.Index,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const tree = try self.ensureAst(doc_id);
    const ad = tree.assignDestructure(ad_node);
    var var_idx: ?usize = null;
    for (ad.ast.variables, 0..) |vn, idx| {
        if (vn == decl.node) {
            var_idx = idx;
            break;
        }
    }
    const k = var_idx orelse return .unknown;
    const val_node = ad.ast.value_expr;

    // 1. Direct tuple/array literal RHS `.{ expr0, expr1 }`: resolve `k`-th element directly.
    var abuf: [2]Ast.Node.Index = undefined;
    if (tree.fullArrayInit(&abuf, val_node)) |ai| {
        if (k < ai.ast.elements.len) {
            return try resolveExprTypeWithEnv(self, doc_id, decl.scope, ai.ast.elements[k], env_id, depth + 1);
        }
    }
    var sbuf: [2]Ast.Node.Index = undefined;
    if (tree.fullStructInit(&sbuf, val_node)) |si| {
        if (k < si.ast.fields.len) {
            return try resolveExprTypeWithEnv(self, doc_id, decl.scope, si.ast.fields[k], env_id, depth + 1);
        }
    }

    // 2. Typed tuple container or homogeneous array/slice RHS.
    const rhs_ty = try resolveExprTypeWithEnv(self, doc_id, decl.scope, val_node, env_id, depth + 1);
    if (rhs_ty.containerTarget()) |ct| {
        const tidx = try self.ensureIndex(ct.doc_id);
        var field_i: usize = 0;
        for (tidx.scopeDecls(ct.scope), 0..) |d, off| {
            if (d.kind != .container_field) continue;
            if (field_i == k) {
                const didx: DeclIndex = @fromBackingInt(tidx.scopes[@backingInt(ct.scope)].decls_start + @as(u32, @intCast(off)));
                return try resolveDeclTypeWithEnv(self, ct.doc_id, didx, ct.env_id, depth + 1);
            }
            field_i += 1;
        }
    }
    return rhs_ty.elemType();
}

/// Infers an `anytype` parameter's concrete type from call sites in the defining file
/// and loaded workspace documents (bounded scan, revision-cached, cycle-safe).
fn resolveAnytypeParam(
    self: *Store,
    doc_id: DocId,
    fn_scope: ScopeIndex,
    param_decl_idx: DeclIndex,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;

    const key: AnytypeCacheKey = .{ .doc_id = doc_id, .decl_index = param_decl_idx };
    if (self.anytype_cache.get(key)) |cached| return cached;

    // Insert `.unknown` immediately to break any recursive self-calls (respecting cache cap).
    if (self.anytype_cache.count() >= Store.max_anytype_cache_entries) return .unknown;
    try self.anytype_cache.put(self.gpa, key, .unknown);

    const index = try self.ensureIndex(doc_id);
    const fn_decl_idx = findDeclOwningScope(index, fn_scope) orelse return .unknown;
    const fn_decl = index.decls[@backingInt(fn_decl_idx)];
    if (fn_decl.kind != .function) return .unknown;

    // Determine 0-based parameter index of `param_decl_idx` in `fn_scope`.
    const fsc = index.scopes[@backingInt(fn_scope)];
    var param_idx: u32 = 0;
    var found_param = false;
    for (index.decls[fsc.decls_start..][0..fsc.decls_len], 0..) |d, off| {
        if (d.kind != .parameter) continue;
        const didx: DeclIndex = @fromBackingInt(fsc.decls_start + @as(u32, @intCast(off)));
        if (didx == param_decl_idx) {
            found_param = true;
            break;
        }
        param_idx += 1;
    }
    if (!found_param) return .unknown;

    // 1. Scan the defining document first.
    if (try scanDocForAnytypeCallArg(self, doc_id, doc_id, fn_decl_idx, fn_decl.name, param_idx, depth + 1)) |inferred| {
        try self.anytype_cache.put(self.gpa, key, inferred);
        return inferred;
    }

    // 2. If `pub`, scan up to 32 other already-parsed workspace documents (zero cold AST parses on hover/completion!).
    if (fn_decl.is_pub) {
        var scanned: usize = 0;
        const doc_count = self.docs.items.len;
        for (0..doc_count) |di| {
            const other_doc = self.docs.items[di];
            if (other_doc.id == doc_id or other_doc.is_deleted or (!other_doc.is_open and other_doc.tree == null)) continue;
            if (std.mem.find(u8, other_doc.source, fn_decl.name) == null) continue;
            if (scanned >= 32) break;
            scanned += 1;
            if (try scanDocForAnytypeCallArg(self, other_doc.id, doc_id, fn_decl_idx, fn_decl.name, param_idx, depth + 1)) |inferred| {
                try self.anytype_cache.put(self.gpa, key, inferred);
                return inferred;
            }
        }
    }

    return .unknown;
}

fn scanDocForAnytypeCallArg(
    self: *Store,
    scan_doc_id: DocId,
    target_doc_id: DocId,
    target_fn_decl: DeclIndex,
    fn_name: []const u8,
    param_idx: u32,
    depth: u8,
) Allocator.Error!?ResolvedType {
    const tree = try self.ensureAst(scan_doc_id);
    const idx = try self.ensureIndex(scan_doc_id);
    const starts = tree.tokens.items(.start);
    const limit = @min(tree.tokens.len, 16384);

    var ti: usize = 0;
    while (ti + 1 < limit) : (ti += 1) {
        const tok: Ast.TokenIndex = @intCast(ti);
        if (tree.tokenTag(tok) != .identifier) continue;
        if (tree.tokenTag(tok + 1) != .l_paren) continue;
        if (!std.mem.eql(u8, stripQuotedIdent(tree.tokenSlice(tok)), fn_name)) continue;
        // Skip function declarations (`fn process(...)`).
        if (tok > 0 and tree.tokenTag(tok - 1) == .keyword_fn) continue;

        const call_scope = findScopeAt(idx, starts[ti]);
        // Verify this call site actually invokes `target_fn_decl` (prevents unrelated `init`/`get` hijacking).
        const callee = (try resolveCalleeBeforeLParen(self, scan_doc_id, call_scope, tok + 1, depth + 1)) orelse continue;
        if (callee.sym.doc_id != target_doc_id or callee.sym.decl_index != target_fn_decl) continue;

        var arg_idx = param_idx;
        if (callee.is_method_call and tok >= 2 and tree.tokenTag(tok - 1) == .period) {
            const recv = try resolveExprTypeBeforeToken(self, scan_doc_id, call_scope, tok - 1, depth + 1);
            if (!recv.is_namespace_or_type and recv.ty != .unknown) {
                if (param_idx == 0) return recv.ty;
                arg_idx = param_idx - 1;
            }
        }

        const rparen = skipBalancedParensForward(tree, tok + 1, @intCast(tree.tokens.len)) - 1;
        if (rparen <= tok + 1 or tree.tokenTag(rparen) != .r_paren) continue;

        if (findNthCallArgTokenRange(tree, tok + 1, rparen, arg_idx)) |arg_range| {
            const ty = try resolveArgTokenRange(self, scan_doc_id, call_scope, .none, arg_range.start, arg_range.end, depth + 1);
            if (ty != .unknown) return ty;
        }
    }
    return null;
}

fn findNthCallArgTokenRange(
    tree: *const Ast,
    lparen_tok: Ast.TokenIndex,
    rparen_tok: Ast.TokenIndex,
    target_arg: u32,
) ?TokenRange {
    var cur = lparen_tok + 1;
    var arg_start = cur;
    var arg_i: u32 = 0;
    var pdepth: i32 = 0;
    var bdepth: i32 = 0;
    var cdepth: i32 = 0;

    while (cur < rparen_tok) : (cur += 1) {
        switch (tree.tokenTag(cur)) {
            .l_paren => pdepth += 1,
            .r_paren => pdepth -= 1,
            .l_bracket => bdepth += 1,
            .r_bracket => bdepth -= 1,
            .l_brace => cdepth += 1,
            .r_brace => cdepth -= 1,
            .comma => if (pdepth == 0 and bdepth == 0 and cdepth == 0) {
                if (arg_i == target_arg) {
                    return if (arg_start < cur) .{ .start = arg_start, .end = cur } else null;
                }
                arg_i += 1;
                arg_start = cur + 1;
            },
            else => {},
        }
    }
    if (arg_i == target_arg and arg_start < rparen_tok) {
        return .{ .start = arg_start, .end = rparen_tok };
    }
    return null;
}

pub fn resolveArgTokenRange(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    start_tok: Ast.TokenIndex,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth or start_tok >= end_tok) return .unknown;
    const tree = try self.ensureAst(doc_id);
    if (tree.tokenTag(start_tok) == .ampersand and start_tok + 1 < end_tok) {
        const inner = try resolveArgTokenRange(self, doc_id, scope, env_id, start_tok + 1, end_tok, depth + 1);
        return inner.pointerTo(false);
    }
    // Try type-token resolution first (handles `[]const u8`, `?User`, `Box(Point)`, `User`).
    const type_try = try resolveTypeTokensWithEnv(self, doc_id, scope, env_id, start_tok, end_tok, depth + 1);
    if (type_try != .unknown) return type_try;
    // Fall back to backward postfix-chain expression resolution (handles `xs[0]`, `getObj()`, `p.*`).
    const expr_res = try resolveExprTypeBeforeTokenWithEnv(self, doc_id, scope, env_id, end_tok, depth + 1);
    return expr_res.ty;
}

fn resolveCaptureType(
    self: *Store,
    doc_id: DocId,
    index: *const DocumentIndex,
    decl: Decl,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const parent_scope = index.scopes[@backingInt(decl.scope)].parent.unwrap() orelse decl.scope;

    switch (decl.capture_kind) {
        .none => return .unknown,
        .error_capture => {
            if (decl.init_node.unwrap()) |eu_node| {
                const err_ty = try resolveErrorSetTypeFromExpr(self, doc_id, parent_scope, env_id, eu_node, depth + 1);
                if (err_ty != .unknown) return err_ty;
            }
            return .{ .primitive = "anyerror" };
        },
        .payload_unwrap, .payload_unwrap_ptr => {
            const cond_node = decl.init_node.unwrap() orelse return .unknown;
            const tree = try self.ensureAst(doc_id);
            const cond_ty = try resolveExprTypeWithEnv(self, doc_id, parent_scope, cond_node, env_id, depth + 1);
            // `if (@typeInfo(Fn).@"fn".return_type) |ret|` unwraps `?type` without stripping `!` from error-union returns.
            const unwrapped = if (comptime_eval.isTypeInfoFnReturnTypeNode(tree, cond_node))
                cond_ty
            else
                cond_ty.unwrapPayload();
            return if (decl.capture_kind == .payload_unwrap_ptr) unwrapped.pointerTo(false) else unwrapped;
        },
        .for_elem, .for_elem_ptr => {
            const inp_node = decl.init_node.unwrap() orelse return .unknown;
            const tree = try self.ensureAst(doc_id);
            if (tree.nodeTag(inp_node) == .for_range) {
                return .{ .primitive = "usize" };
            }
            const inp_ty = try resolveExprTypeWithEnv(self, doc_id, parent_scope, inp_node, env_id, depth + 1);
            const elem_ty = inp_ty.elemType();
            const is_const = inp_ty.isTopConstPtr();
            return if (decl.capture_kind == .for_elem_ptr) elem_ty.pointerTo(is_const) else elem_ty;
        },
        .switch_payload, .switch_payload_ptr => {
            const cond_node = decl.init_node.unwrap() orelse return .unknown;
            const cond_ty = try resolveExprTypeWithEnv(self, doc_id, parent_scope, cond_node, env_id, depth + 1);
            const resolved = try resolveSwitchPayloadType(self, doc_id, cond_ty, decl.type_node, depth + 1);
            return if (decl.capture_kind == .switch_payload_ptr) resolved.pointerTo(false) else resolved;
        },
    }
}

fn fnReturnTypeNode(tree: *const Ast, decl: Decl) ?Ast.Node.Index {
    if (decl.kind == .function) return decl.type_node.unwrap();
    const pnode = declCallableProtoNode(tree, decl) orelse return null;
    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&pbuf, pnode) orelse return null;
    return proto.ast.return_type.unwrap();
}

fn sanitizeErrorSetType(self: *Store, ty: ResolvedType) Allocator.Error!ResolvedType {
    return switch (ty) {
        .primitive => ty,
        .container => |c| blk: {
            if (c.name == null) break :blk .unknown;
            const tidx = try self.ensureIndex(c.doc_id);
            if (tidx.scopes[@backingInt(c.scope)].kind == .error_set) break :blk ty;
            break :blk .unknown;
        },
        else => .unknown,
    };
}

fn resolveErrorSetTypeFromExpr(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    expr_node: Ast.Node.Index,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    switch (tree.nodeTag(expr_node)) {
        .grouped_expression => {
            return try resolveErrorSetTypeFromExpr(self, doc_id, scope, env_id, tree.nodeData(expr_node).node_and_token[0], depth + 1);
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            var cbuf: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&cbuf, expr_node) orelse return .unknown;
            const callee_ty = try resolveExprTypeWithEnv(self, doc_id, scope, call.ast.fn_expr, env_id, depth + 1);
            if (callee_ty != .function) return .unknown;
            const sym = callee_ty.function;

            var is_method_call = false;
            if (tree.nodeTag(call.ast.fn_expr) == .field_access and
                (try isFunctionDeclSymbol(self, sym)) and
                !(try isGenericTypeConstructor(self, sym)))
            {
                const recv_node = tree.nodeData(call.ast.fn_expr).node_and_token[0];
                is_method_call = !(try isNodeTypeOrNamespace(self, doc_id, scope, env_id, recv_node, false, depth + 1));
            }
            const call_env = try bindGenericCallFromAst(self, doc_id, scope, env_id, sym, call.ast.params, is_method_call, depth + 1);

            const sym_tree = try self.ensureAst(sym.doc_id);
            const sym_index = try self.ensureIndex(sym.doc_id);
            const sym_decl = sym_index.decls[@backingInt(sym.decl_index)];
            const ret_node = fnReturnTypeNode(sym_tree, sym_decl) orelse return .unknown;
            const eval_scope = sym_decl.body_scope.unwrap() orelse sym_decl.scope;
            return try resolveErrorSetTypeFromTypeNode(self, sym.doc_id, eval_scope, call_env, ret_node, depth + 1);
        },
        .builtin_call_two, .builtin_call_two_comma => {
            if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(expr_node)), "@as")) {
                var bbuf: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&bbuf, expr_node) orelse return .unknown;
                if (params.len >= 1) {
                    return try resolveErrorSetTypeFromTypeNode(self, doc_id, scope, env_id, params[0], depth + 1);
                }
            }
            return .unknown;
        },
        .identifier => {
            const name = stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(expr_node)));
            const didx = lookupInScopeChain(index, scope, name) orelse return .unknown;
            return try resolveErrorSetTypeFromDecl(self, doc_id, didx, env_id, depth + 1);
        },
        .field_access => {
            const pair = tree.nodeData(expr_node).node_and_token;
            const lhs_ty = try resolveExprTypeWithEnv(self, doc_id, scope, pair[0], env_id, depth + 1);
            const ct = lhs_ty.containerTarget() orelse return .unknown;
            const tidx = try self.ensureIndex(ct.doc_id);
            const mdecl = lookupMember(tidx, ct.scope, stripQuotedIdent(tree.tokenSlice(pair[1]))) orelse return .unknown;
            return try resolveErrorSetTypeFromDecl(self, ct.doc_id, mdecl, ct.env_id, depth + 1);
        },
        else => return .unknown,
    }
}

fn resolveErrorSetTypeFromDecl(
    self: *Store,
    doc_id: DocId,
    decl_idx: DeclIndex,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const index = try self.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(decl_idx)];
    if (decl.kind == .capture) return .unknown;

    if (decl.type_node.unwrap()) |tn| {
        const ty = try resolveErrorSetTypeFromTypeNode(self, doc_id, decl.scope, env_id, tn, depth + 1);
        if (ty != .unknown) return ty;
    }
    if (decl.init_node.unwrap()) |init_n| {
        return try resolveErrorSetTypeFromExpr(self, doc_id, decl.scope, env_id, init_n, depth + 1);
    }
    return .unknown;
}

fn resolveErrorSetTypeFromTypeNode(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    type_node: Ast.Node.Index,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    switch (tree.nodeTag(type_node)) {
        .grouped_expression => {
            return try resolveErrorSetTypeFromTypeNode(self, doc_id, scope, env_id, tree.nodeData(type_node).node_and_token[0], depth + 1);
        },
        .error_union => {
            const lhs = tree.nodeData(type_node).node_and_node[0];
            return try resolveErrorSetLhsType(self, doc_id, scope, env_id, lhs, depth + 1);
        },
        .identifier => {
            const name = stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(type_node)));
            const didx = lookupInScopeChain(index, scope, name) orelse return .unknown;
            const decl = index.decls[@backingInt(didx)];
            if (decl.kind == .constant and decl.body_scope == .none) {
                if (decl.init_node.unwrap()) |init_n| {
                    return try resolveErrorSetTypeFromTypeNode(self, doc_id, decl.scope, env_id, init_n, depth + 1);
                }
            }
            return .unknown;
        },
        .field_access => {
            const pair = tree.nodeData(type_node).node_and_token;
            const lhs_ty = try resolveExprTypeWithEnv(self, doc_id, scope, pair[0], env_id, depth + 1);
            const ct = lhs_ty.containerTarget() orelse return .unknown;
            const tidx = try self.ensureIndex(ct.doc_id);
            const mdecl_idx = lookupMember(tidx, ct.scope, stripQuotedIdent(tree.tokenSlice(pair[1]))) orelse return .unknown;
            const mdecl = tidx.decls[@backingInt(mdecl_idx)];
            if (mdecl.kind == .constant and mdecl.body_scope == .none) {
                if (mdecl.init_node.unwrap()) |init_n| {
                    return try resolveErrorSetTypeFromTypeNode(self, ct.doc_id, mdecl.scope, ct.env_id, init_n, depth + 1);
                }
            }
            return .unknown;
        },
        else => return .unknown,
    }
}

fn resolveErrorSetLhsType(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    lhs_node: Ast.Node.Index,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    switch (tree.nodeTag(lhs_node)) {
        .grouped_expression => {
            return try resolveErrorSetLhsType(self, doc_id, scope, env_id, tree.nodeData(lhs_node).node_and_token[0], depth + 1);
        },
        .identifier => {
            const name = stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(lhs_node)));
            if (std.mem.eql(u8, name, "anyerror")) return .{ .primitive = "anyerror" };
            if (env_id != .none) {
                if (self.lookupTypeEnv(env_id, name)) |bval| {
                    if (bval == .type_val) return try sanitizeErrorSetType(self, bval.type_val);
                }
            }
            const didx = lookupInScopeChain(index, scope, name) orelse return .unknown;
            return try resolveNamedErrorSetDecl(self, doc_id, didx, env_id, depth + 1);
        },
        .field_access => {
            const pair = tree.nodeData(lhs_node).node_and_token;
            const lhs_ty = try resolveExprTypeWithEnv(self, doc_id, scope, pair[0], env_id, depth + 1);
            const ct = lhs_ty.containerTarget() orelse return .unknown;
            const tidx = try self.ensureIndex(ct.doc_id);
            const mdecl_idx = lookupMember(tidx, ct.scope, stripQuotedIdent(tree.tokenSlice(pair[1]))) orelse return .unknown;
            return try resolveNamedErrorSetDecl(self, ct.doc_id, mdecl_idx, ct.env_id, depth + 1);
        },
        .error_set_decl, .merge_error_sets => {
            if (compactNodeSource(tree, lhs_node)) |src| return .{ .primitive = src };
            return .unknown;
        },
        else => {
            const ty = try resolveExprTypeWithEnv(self, doc_id, scope, lhs_node, env_id, depth + 1);
            return try sanitizeErrorSetType(self, ty);
        },
    }
}

fn resolveNamedErrorSetDecl(
    self: *Store,
    doc_id: DocId,
    decl_idx: DeclIndex,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const index = try self.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(decl_idx)];

    if (decl.body_scope.unwrap()) |bs| {
        if (index.scopes[@backingInt(bs)].kind == .error_set) {
            return .{ .container = .{
                .doc_id = doc_id,
                .scope = bs,
                .name = decl.name,
                .env_id = if (isInsideFunctionScope(index, bs)) env_id else .none,
            } };
        }
        return .unknown;
    }

    if (decl.kind == .parameter and env_id != .none) {
        if (self.lookupTypeEnv(env_id, decl.name)) |bval| {
            if (bval == .type_val) return try sanitizeErrorSetType(self, bval.type_val);
        }
    }

    if (decl.kind == .constant) {
        if (decl.init_node.unwrap()) |init_n| {
            const tree = try self.ensureAst(doc_id);
            switch (tree.nodeTag(init_n)) {
                .merge_error_sets, .error_set_decl => return .{ .primitive = decl.name },
                .identifier, .field_access, .grouped_expression => {
                    return try resolveErrorSetLhsType(self, doc_id, decl.scope, env_id, init_n, depth + 1);
                },
                else => {},
            }
        }
    }
    return .unknown;
}

fn resolveSwitchPayloadType(
    self: *Store,
    doc_id: DocId,
    cond_ty: ResolvedType,
    case_opt: Ast.Node.OptionalIndex,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const case_node = case_opt.unwrap() orelse return cond_ty;
    const tree = try self.ensureAst(doc_id);
    const sc = tree.fullSwitchCase(case_node) orelse return cond_ty;

    if (cond_ty.containerTarget()) |ct| {
        const target_idx = try self.ensureIndex(ct.doc_id);
        if (target_idx.scopes[@backingInt(ct.scope)].kind == .container_union) {
            if (sc.ast.values.len == 1) {
                const val = sc.ast.values[0];
                const maybe_tag_name: ?[]const u8 = switch (tree.nodeTag(val)) {
                    .enum_literal => stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(val))),
                    .field_access => stripQuotedIdent(tree.tokenSlice(tree.nodeData(val).node_and_token[1])),
                    else => null,
                };
                if (maybe_tag_name) |tag_name| {
                    if (lookupMember(target_idx, ct.scope, tag_name)) |field_decl| {
                        return try resolveDeclTypeWithEnv(self, ct.doc_id, field_decl, ct.env_id, depth + 1);
                    }
                }
            } else if (sc.ast.values.len == 0) {
                return cond_ty;
            }
        }
    }
    return cond_ty;
}

fn genericParamNameIfBindable(callee_tree: *const Ast, param: Ast.full.FnProto.Param, is_type_ctor: bool) ?[]const u8 {
    const pname_tok = param.name_token orelse return null;
    const is_comptime = if (param.comptime_noalias) |t| callee_tree.tokenTag(t) == .keyword_comptime else false;
    const is_type_param = if (param.type_expr) |te|
        (callee_tree.nodeTag(te) == .identifier and std.mem.eql(u8, callee_tree.tokenSlice(callee_tree.nodeMainToken(te)), "type"))
    else
        false;
    const is_anytype_param = param.type_expr == null and param.anytype_ellipsis3 != null;
    if (!is_type_ctor and !is_comptime and !is_type_param and !is_anytype_param) return null;
    return callee_tree.tokenSlice(pname_tok);
}

pub fn bindGenericCallFromAst(
    self: *Store,
    caller_doc: DocId,
    caller_scope: ScopeIndex,
    caller_env: TypeEnvId,
    callee: SymbolRef,
    arg_nodes: []const Ast.Node.Index,
    is_method_call: bool,
    depth: u8,
) Allocator.Error!TypeEnvId {
    if (depth >= max_resolve_depth) return callee.env_id;
    const is_type_ctor = try isGenericTypeConstructor(self, callee);
    if (arg_nodes.len == 0 and !is_type_ctor) return callee.env_id;

    const callee_tree = try self.ensureAst(callee.doc_id);
    const callee_idx = try self.ensureIndex(callee.doc_id);
    const decl = callee_idx.decls[@backingInt(callee.decl_index)];
    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = Store.declFnProto(callee_tree, decl, &pbuf) orelse return callee.env_id;

    var env: TypeEnv = if (is_type_ctor) .{} else self.getTypeEnvCopy(callee.env_id);
    var any_bound = false;

    const param_offset: usize = if (is_method_call and !is_type_ctor) 1 else 0;
    var it = proto.iterate(callee_tree);
    var pi: usize = 0;
    while (it.next()) |param| : (pi += 1) {
        if (pi < param_offset) continue;
        const ai = pi - param_offset;
        if (ai >= arg_nodes.len) break;
        const pname = genericParamNameIfBindable(callee_tree, param, is_type_ctor) orelse continue;

        const arg_node = arg_nodes[ai];
        var budget: u32 = 32;
        const cval = try comptime_eval.eval(self, caller_doc, caller_scope, caller_env, arg_node, depth + 1, &budget);
        switch (cval) {
            .bool_val => |b| {
                env.put(pname, .{ .bool_val = b });
                any_bound = true;
            },
            .int_val => |iv| {
                env.put(pname, .{ .int_val = iv });
                any_bound = true;
            },
            .null_val => {
                env.put(pname, .null_val);
                any_bound = true;
            },
            .type_val => |tv| {
                env.put(pname, .{ .type_val = tv });
                any_bound = true;
            },
            .struct_lit => |sl| {
                env.put(pname, .{ .struct_lit = sl });
                any_bound = true;
            },
            .unknown => {
                const ty = try resolveExprTypeWithEnv(self, caller_doc, caller_scope, arg_node, caller_env, depth + 1);
                if (ty != .unknown) {
                    env.put(pname, .{ .type_val = ty });
                    any_bound = true;
                }
            },
        }
    }

    if (!any_bound) return if (is_type_ctor) .none else callee.env_id;
    return try self.internTypeEnv(env);
}

/// Token-based counterpart of `bindGenericCallFromAst` for dot-chain queries like
/// `Box(Point).unwrap().` or `std.ArrayList(User).initCapacity(...)`.
fn bindGenericCallFromTokens(
    self: *Store,
    caller_doc: DocId,
    caller_scope: ScopeIndex,
    caller_env: TypeEnvId,
    callee: SymbolRef,
    lparen_tok: Ast.TokenIndex,
    rparen_tok: Ast.TokenIndex,
    is_method_call: bool,
    depth: u8,
) Allocator.Error!TypeEnvId {
    if (depth >= max_resolve_depth or lparen_tok + 1 >= rparen_tok) return callee.env_id;
    const is_type_ctor = try isGenericTypeConstructor(self, callee);
    const callee_tree = try self.ensureAst(callee.doc_id);
    const callee_idx = try self.ensureIndex(callee.doc_id);
    const decl = callee_idx.decls[@backingInt(callee.decl_index)];
    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = Store.declFnProto(callee_tree, decl, &pbuf) orelse return callee.env_id;

    const caller_tree = try self.ensureAst(caller_doc);
    var env: TypeEnv = if (is_type_ctor) .{} else self.getTypeEnvCopy(callee.env_id);
    var any_bound = false;

    const param_offset: u32 = if (is_method_call and !is_type_ctor) 1 else 0;
    var it = proto.iterate(callee_tree);
    var pi: u32 = 0;
    while (it.next()) |param| : (pi += 1) {
        if (pi < param_offset) continue;
        const ai = pi - param_offset;
        const pname = genericParamNameIfBindable(callee_tree, param, is_type_ctor) orelse continue;

        const arg_range = findNthCallArgTokenRange(caller_tree, lparen_tok, rparen_tok, ai) orelse break;
        // Bind anonymous struct literal `.{ .as = User, ... }` for dot-chain comptime spec inspection.
        if (arg_range.start + 1 < arg_range.end and
            caller_tree.tokenTag(arg_range.start) == .period and
            caller_tree.tokenTag(arg_range.start + 1) == .l_brace)
        {
            if (findStructInitNodeAtToken(caller_tree, arg_range.start + 1)) |si_node| {
                env.put(pname, .{ .struct_lit = .{
                    .doc_id = caller_doc,
                    .scope = caller_scope,
                    .node = si_node,
                    .env_id = caller_env,
                } });
                any_bound = true;
                continue;
            }
        }
        const first_slice = caller_tree.tokenSlice(arg_range.start);
        if (arg_range.start + 1 == arg_range.end) {
            if (std.mem.eql(u8, first_slice, "null")) {
                env.put(pname, .null_val);
                any_bound = true;
                continue;
            }
            if (std.mem.eql(u8, first_slice, "true")) {
                env.put(pname, .{ .bool_val = true });
                any_bound = true;
                continue;
            }
            if (std.mem.eql(u8, first_slice, "false")) {
                env.put(pname, .{ .bool_val = false });
                any_bound = true;
                continue;
            }
            if (caller_tree.tokenTag(arg_range.start) == .number_literal) {
                if (std.fmt.parseInt(i64, first_slice, 0)) |iv| {
                    env.put(pname, .{ .int_val = iv });
                    any_bound = true;
                    continue;
                } else |_| {}
            }
        }
        const ty = try resolveArgTokenRange(self, caller_doc, caller_scope, caller_env, arg_range.start, arg_range.end, depth + 1);
        if (ty != .unknown) {
            env.put(pname, .{ .type_val = ty });
            any_bound = true;
        }
    }

    if (!any_bound) return if (is_type_ctor) .none else callee.env_id;
    return try self.internTypeEnv(env);
}

fn findStructInitNodeAtToken(tree: *const Ast, lbrace_tok: Ast.TokenIndex) ?Ast.Node.Index {
    const main_tokens = tree.nodes.items(.main_token);
    var pos: usize = 1;
    while (std.mem.findScalarPos(Ast.TokenIndex, main_tokens, pos, lbrace_tok)) |ni_usize| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni_usize)));
        switch (tree.nodeTag(node)) {
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            => return node,
            else => {},
        }
        pos = ni_usize + 1;
    }
    return null;
}

/// Resolves the return type of a function call — including Zig generic type constructors
/// like `fn Vec(comptime T: type) type { return struct { ... }; }` and delegating wrappers
/// like `std.ArrayList(T) -> array_list.Aligned(T, null)`!
fn resolveFnCallReturnType(self: *Store, doc_id: DocId, fn_decl_idx: DeclIndex, depth: u8) Allocator.Error!ResolvedType {
    return try resolveFnCallReturnTypeWithEnv(self, doc_id, fn_decl_idx, .none, depth);
}

pub fn resolveFnCallReturnTypeWithEnv(
    self: *Store,
    doc_id: DocId,
    fn_decl_idx: DeclIndex,
    env_id: TypeEnvId,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(fn_decl_idx)];
    const ret_node = fnReturnTypeNode(tree, decl) orelse return .unknown;
    const eval_scope = decl.body_scope.unwrap() orelse decl.scope;

    // Generic type constructor: `fn Foo(...) type { ... return ...; }`
    if (tree.nodeTag(ret_node) == .identifier and
        std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(ret_node)), "type"))
    {
        if (decl.init_node.unwrap()) |body_node| {
            if (try evalReturnedTypeInBody(self, doc_id, eval_scope, body_node, env_id, decl.name, depth + 1)) |ty| {
                return ty;
            }
        }
        return .unknown;
    }

    return try resolveExprTypeWithEnv(self, doc_id, eval_scope, ret_node, env_id, depth + 1);
}

fn isGenericTypeConstructor(self: *Store, sym: SymbolRef) !bool {
    const tree = try self.ensureAst(sym.doc_id);
    const index = try self.ensureIndex(sym.doc_id);
    const decl = index.decls[@backingInt(sym.decl_index)];
    const ret_node = decl.type_node.unwrap() orelse return false;
    return tree.nodeTag(ret_node) == .identifier and
        std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(ret_node)), "type");
}

/// Evaluates the returned type expression of a generic type constructor body, supporting:
/// - direct `return struct { ... };` (attaching `env_id`)
/// - delegating calls `return array_list.Aligned(T, null);` / `return HashMapUnmanaged(...);`
/// - comptime `if (cond) return ...;` guards (skipping untaken branches like `if (alignment)`)
fn evalReturnedTypeInBody(
    self: *Store,
    doc_id: DocId,
    eval_scope: ScopeIndex,
    body_node: Ast.Node.Index,
    env_id: TypeEnvId,
    ctor_name: []const u8,
    depth: u8,
) Allocator.Error!?ResolvedType {
    if (depth >= max_resolve_depth) return null;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const tag = tree.nodeTag(body_node);

    switch (tag) {
        .block_two, .block_two_semicolon, .block, .block_semicolon => {
            var buf: [2]Ast.Node.Index = undefined;
            const stmts = tree.blockStatements(&buf, body_node) orelse return null;
            // Pass 1: check direct unconditional `return` or comptime-known `if` branches.
            // Prefer an unconditional `return` over an unknown-condition early guard (e.g. `if (alignment) ... return struct {}`).
            var deferred_unknown_if: ?Ast.Node.Index = null;
            for (stmts) |s| {
                const stag = tree.nodeTag(s);
                if (stag == .@"return") {
                    if (try evalReturnedTypeInBody(self, doc_id, eval_scope, s, env_id, ctor_name, depth + 1)) |ty| {
                        return ty;
                    }
                } else if (stag == .if_simple or stag == .@"if") {
                    const fi = tree.fullIf(s) orelse continue;
                    var budget: u32 = 32;
                    const cv = try comptime_eval.eval(self, doc_id, eval_scope, env_id, fi.ast.cond_expr, depth + 1, &budget);
                    switch (cv) {
                        .bool_val => |b| {
                            if (b) {
                                if (try evalReturnedTypeInBody(self, doc_id, eval_scope, fi.ast.then_expr, env_id, ctor_name, depth + 1)) |ty| {
                                    return ty;
                                }
                            } else if (fi.ast.else_expr.unwrap()) |en| {
                                if (try evalReturnedTypeInBody(self, doc_id, eval_scope, en, env_id, ctor_name, depth + 1)) |ty| {
                                    return ty;
                                }
                            }
                        },
                        .null_val => {
                            if (fi.ast.else_expr.unwrap()) |en| {
                                if (try evalReturnedTypeInBody(self, doc_id, eval_scope, en, env_id, ctor_name, depth + 1)) |ty| {
                                    return ty;
                                }
                            }
                        },
                        else => {
                            if (deferred_unknown_if == null) deferred_unknown_if = s;
                        },
                    }
                }
            }
            if (deferred_unknown_if) |if_stmt| {
                const fi = tree.fullIf(if_stmt) orelse return null;
                if (try evalReturnedTypeInBody(self, doc_id, eval_scope, fi.ast.then_expr, env_id, ctor_name, depth + 1)) |ty| {
                    return ty;
                }
                if (fi.ast.else_expr.unwrap()) |en| {
                    if (try evalReturnedTypeInBody(self, doc_id, eval_scope, en, env_id, ctor_name, depth + 1)) |ty| {
                        return ty;
                    }
                }
            }
            return null;
        },
        .@"return" => {
            const rv = tree.nodeData(body_node).opt_node.unwrap() orelse return null;
            if (isContainerDeclTag(tree.nodeTag(rv))) {
                if (findScopeByNode(tree, index, rv)) |cscope| {
                    return .{ .container = .{
                        .doc_id = doc_id,
                        .scope = cscope,
                        .name = ctor_name,
                        .env_id = env_id,
                    } };
                }
            }
            const rscope = findScopeAt(index, tree.tokenStart(tree.firstToken(rv)));
            const ty = try resolveExprTypeWithEnv(self, doc_id, rscope, rv, env_id, depth + 1);
            return if (ty != .unknown) ty else null;
        },
        else => return null,
    }
}

pub fn lookupMemberForEnumTarget(index: *const DocumentIndex, target: ExpectedEnumTarget, name: []const u8) ?DeclIndex {
    const sc = index.scopes[@backingInt(target.scope)];
    const decls = index.decls[sc.decls_start..][0..sc.decls_len];
    for (decls, 0..) |d, off| {
        if (!std.mem.eql(u8, d.name, name)) continue;
        const ok = switch (target.kind) {
            .enum_or_union => d.kind.isLookupable(),
            .container_decl => d.kind != .container_field and d.kind != .enum_field and d.kind.isLookupable(),
            .field_enum => d.kind == .container_field,
            .decl_enum => d.kind != .container_field and d.kind != .enum_field and d.kind.isLookupable(),
        };
        if (ok) return @fromBackingInt(sc.decls_start + @as(u32, @intCast(off)));
    }
    return null;
}

/// Maps an already-resolved `ResolvedType` directly to its declaring `CursorTarget`
/// (reused by `resolveTypeDefinitionAt` and clickable inlay hints without double resolution).
pub fn resolveTypeTarget(self: *Store, ty: ResolvedType) Allocator.Error!?CursorTarget {
    const base_c = ty.baseContainer() orelse return null;
    const ct: ContainerTarget = .{ .doc_id = base_c.doc_id, .scope = base_c.scope };
    if (ct.scope == .root) return .{ .file_root = ct.doc_id };

    const c_idx = try self.ensureIndex(ct.doc_id);
    if (findDeclOwningScope(c_idx, ct.scope)) |owner_decl| {
        return .{ .decl = .{ .doc_id = ct.doc_id, .decl_index = owner_decl } };
    }
    // Anonymous struct returned by a generic type constructor `fn Box(...) type`:
    // walk up to the enclosing `.function` scope and jump to that constructor decl.
    var cur: ?ScopeIndex = c_idx.scopes[@backingInt(ct.scope)].parent.unwrap();
    while (cur) |sidx| {
        if (c_idx.scopes[@backingInt(sidx)].kind == .function) {
            if (findDeclOwningScope(c_idx, sidx)) |fn_decl| {
                return .{ .decl = .{ .doc_id = ct.doc_id, .decl_index = fn_decl } };
            }
            break;
        }
        cur = c_idx.scopes[@backingInt(sidx)].parent.unwrap();
    }
    return .{ .file_root = ct.doc_id };
}

pub fn resolveExpectedStructInit(self: *Store, doc_id: DocId, byte_offset: u32) !?StructInitContext {
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const starts = tree.tokens.items(.start);
    if (starts.len == 0) return null;

    // Locate the token at or right after `byte_offset` so scanning backward finds the enclosing `{`.
    const cursor_tok = findTokenIndexAtOrBefore(tree, byte_offset);
    const lbrace_tok = findEnclosingStructInitLBrace(tree, cursor_tok, byte_offset) orelse return null;
    if (lbrace_tok == 0) return null;

    const scope = findScopeAt(index, starts[lbrace_tok]);
    const container: ContainerTarget = blk: {
        if (tree.tokenTag(lbrace_tok - 1) == .period) {
            const expected_ty = (try resolveExpectedTypeAtDot(self, doc_id, scope, lbrace_tok - 1, 0)) orelse return null;
            break :blk expected_ty.unwrapPayload().containerTarget() orelse return null;
        }
        // Reject function bodies (`fn foo() Point {`), control flow, and container defs.
        if (isNonStructInitBrace(tree, lbrace_tok)) return null;
        const res = try resolveExprTypeBeforeToken(self, doc_id, scope, lbrace_tok, 0);
        if (!res.is_namespace_or_type) return null;
        break :blk res.ty.unwrapPayload().containerTarget() orelse return null;
    };

    const tidx = try self.ensureIndex(container.doc_id);
    const ckind = tidx.scopes[@backingInt(container.scope)].kind;
    if (ckind != .container_struct and ckind != .container_union and ckind != .file_root) return null;

    var ctx: StructInitContext = .{
        .container = container,
        .lbrace_offset = starts[lbrace_tok],
        .insert_offset = @intCast(tree.source.len),
    };

    // Scan forward across `{ ... }` to collect depth-0 `.field = ...` assignments and closing `}`.
    var brace_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    var rbrace_tok: ?Ast.TokenIndex = null;
    var last_content_tok: ?Ast.TokenIndex = null;

    var scan: Ast.TokenIndex = lbrace_tok + 1;
    while (scan < tree.tokens.len) : (scan += 1) {
        const tag = tree.tokenTag(scan);
        if (tag == .eof) break;
        if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) {
            if (tag == .r_brace) {
                rbrace_tok = scan;
                break;
            }
            if (tag != .doc_comment and tag != .container_doc_comment) {
                last_content_tok = scan;
            }
            if (tag == .period and scan + 2 < tree.tokens.len and
                tree.tokenTag(scan + 1) == .identifier and
                tree.tokenTag(scan + 2) == .equal)
            {
                ctx.recordAssigned(tree.tokenSlice(scan + 1));
            }
        }
        switch (tag) {
            .l_brace => brace_depth += 1,
            .r_brace => if (brace_depth > 0) {
                brace_depth -= 1;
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

    ctx.insert_offset = if (rbrace_tok) |rb|
        starts[rb]
    else if (last_content_tok) |lc|
        starts[lc] + @as(u32, @intCast(tree.tokenSlice(lc).len))
    else
        starts[lbrace_tok] + 1;

    ctx.is_empty = (last_content_tok == null);
    ctx.has_trailing_comma = if (last_content_tok) |lc| tree.tokenTag(lc) == .comma else true;
    ctx.in_field_name_pos = isCursorInStructFieldNamePos(tree, lbrace_tok, byte_offset);
    return ctx;
}

const findTokenIndexAtOrBefore = Store.findTokenIndexAtOrBefore;
fn findEnclosingStructInitLBrace(tree: *const Ast, cursor_tok: Ast.TokenIndex, byte_offset: u32) ?Ast.TokenIndex {
    const starts = tree.tokens.items(.start);
    // If cursor is directly on `{` of `.{ ... }` or `T{ ... }`, or on `.` right before `{`.
    if (tree.tokenTag(cursor_tok) == .l_brace and byte_offset >= starts[cursor_tok]) {
        return cursor_tok;
    }
    if (tree.tokenTag(cursor_tok) == .period and cursor_tok + 1 < tree.tokens.len and
        tree.tokenTag(cursor_tok + 1) == .l_brace and byte_offset <= starts[cursor_tok + 1])
    {
        return cursor_tok + 1;
    }

    // Start scanning from the token strictly before `byte_offset` when cursor sits on `}`.
    var scan: Ast.TokenIndex = cursor_tok;
    if (tree.tokenTag(scan) == .r_brace and byte_offset <= starts[scan]) {
        // Cursor right before `}` — treat as inside this `{ ... }` by starting one token earlier.
        if (scan == 0) return null;
        scan -= 1;
    }

    var brace_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    while (true) {
        const tag = tree.tokenTag(scan);
        switch (tag) {
            .r_brace => brace_depth += 1,
            .l_brace => {
                if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) {
                    return scan;
                }
                if (brace_depth > 0) brace_depth -= 1;
            },
            .r_paren => paren_depth += 1,
            .l_paren => if (paren_depth > 0) {
                paren_depth -= 1;
            },
            .r_bracket => bracket_depth += 1,
            .l_bracket => if (bracket_depth > 0) {
                bracket_depth -= 1;
            },
            .semicolon => if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) return null,
            else => {},
        }
        if (scan == 0) break;
        scan -= 1;
    }
    return null;
}

fn isNonStructInitBrace(tree: *const Ast, lbrace_tok: Ast.TokenIndex) bool {
    if (lbrace_tok == 0) return true;
    const prev = lbrace_tok - 1;
    switch (tree.tokenTag(prev)) {
        .keyword_struct,
        .keyword_enum,
        .keyword_union,
        .keyword_opaque,
        .keyword_else,
        .keyword_defer,
        .keyword_errdefer,
        .keyword_comptime,
        .keyword_catch,
        .keyword_test,
        .keyword_try,
        .keyword_orelse,
        .pipe,
        .colon,
        .equal_angle_bracket_right,
        .string_literal,
        => return true,
        .r_paren => {
            if (findMatchingLParen(tree, prev)) |lp| {
                if (lp > 0) {
                    switch (tree.tokenTag(lp - 1)) {
                        .keyword_if, .keyword_while, .keyword_for, .keyword_switch, .keyword_struct, .keyword_enum, .keyword_union => return true,
                        else => {},
                    }
                }
            }
        },
        else => {},
    }
    // Check if this `{` is a function body (`fn name(...) RetType {`).
    var pdepth: i32 = 0;
    var scan = prev;
    var steps: usize = 0;
    while (steps < 64) : (steps += 1) {
        const tag = tree.tokenTag(scan);
        switch (tag) {
            .r_paren => pdepth += 1,
            .l_paren => {
                if (pdepth == 0) return false;
                pdepth -= 1;
            },
            .keyword_fn => if (pdepth == 0) return true,
            .semicolon, .equal, .comma, .l_brace, .r_brace, .keyword_return, .keyword_const, .keyword_var => if (pdepth == 0) return false,
            else => {},
        }
        if (scan == 0) break;
        scan -= 1;
    }
    return false;
}

fn isCursorInStructFieldNamePos(tree: *const Ast, lbrace_tok: Ast.TokenIndex, byte_offset: u32) bool {
    const starts = tree.tokens.items(.start);
    if (byte_offset <= starts[lbrace_tok]) return false;

    // Walk forward from `lbrace_tok + 1` to the last token strictly before `byte_offset`,
    // ensuring we are at depth 0 inside `{ ... }`.
    var brace_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    var last_tok: Ast.TokenIndex = lbrace_tok;

    var scan: Ast.TokenIndex = lbrace_tok + 1;
    while (scan < tree.tokens.len) : (scan += 1) {
        const tag = tree.tokenTag(scan);
        if (tag == .eof) break;
        if (starts[scan] >= byte_offset) break;
        if (tag == .doc_comment or tag == .container_doc_comment) continue;
        // If cursor is inside an identifier token (`starts[scan] < byte_offset <= end`), stop before it.
        const tok_end = starts[scan] + @as(u32, @intCast(tree.tokenSlice(scan).len));
        if (tag == .identifier and byte_offset <= tok_end) break;

        last_tok = scan;
        switch (tag) {
            .l_brace => brace_depth += 1,
            .r_brace => if (brace_depth > 0) {
                brace_depth -= 1;
            } else return false,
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

    if (brace_depth != 0 or paren_depth != 0 or bracket_depth != 0) return false;
    return switch (tree.tokenTag(last_tok)) {
        .l_brace, .comma => true,
        .period => last_tok > 0 and (tree.tokenTag(last_tok - 1) == .l_brace or tree.tokenTag(last_tok - 1) == .comma),
        else => false,
    };
}

pub fn evalDeclComptimeValue(self: *Store, doc_id: DocId, decl_idx: DeclIndex) !?BindingValue {
    const index = try self.ensureIndex(doc_id);
    const decl = index.decls[@backingInt(decl_idx)];
    if (decl.kind != .constant and decl.kind != .enum_field) return null;
    const init_node = decl.init_node.unwrap() orelse return null;

    var budget: u32 = 64;
    const cv = try comptime_eval.eval(self, doc_id, decl.scope, .none, init_node, 0, &budget);
    return switch (cv) {
        .bool_val => |b| .{ .bool_val = b },
        .int_val => |i| .{ .int_val = i },
        .null_val => .null_val,
        .type_val, .struct_lit, .unknown => null,
    };
}

pub fn resolveExpectedEnumTarget(self: *Store, doc_id: DocId, byte_offset: u32) !?ExpectedEnumTarget {
    return try resolveExpectedEnumTargetDepth(self, doc_id, byte_offset, 0);
}

fn resolveExpectedEnumTargetDepth(self: *Store, doc_id: DocId, byte_offset: u32, depth: u8) !?ExpectedEnumTarget {
    if (depth >= max_resolve_depth) return null;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    const dot_tok = locateLeadingDotToken(tree, byte_offset) orelse return null;
    const scope = findScopeAt(index, tree.tokenStart(dot_tok));

    const expected_ty = (try resolveExpectedTypeAtDot(self, doc_id, scope, dot_tok, depth + 1)) orelse return null;
    const unwrapped = expected_ty.unwrapPayload();
    return switch (unwrapped) {
        .field_enum_of => |c| .{
            .doc_id = c.doc_id,
            .scope = c.scope,
            .env_id = c.env_id,
            .kind = .field_enum,
        },
        .decl_enum_of => |c| .{
            .doc_id = c.doc_id,
            .scope = c.scope,
            .env_id = c.env_id,
            .kind = .decl_enum,
        },
        else => blk: {
            const ct = unwrapped.containerTarget() orelse break :blk null;
            const tidx = try self.ensureIndex(ct.doc_id);
            const kind = tidx.scopes[@backingInt(ct.scope)].kind;
            if (kind == .container_enum or kind == .container_union) {
                break :blk .{
                    .doc_id = ct.doc_id,
                    .scope = ct.scope,
                    .env_id = ct.env_id,
                    .kind = .enum_or_union,
                };
            }
            if (kind == .container_struct or kind == .container_opaque or kind == .file_root) {
                break :blk .{
                    .doc_id = ct.doc_id,
                    .scope = ct.scope,
                    .env_id = ct.env_id,
                    .kind = .container_decl,
                };
            }
            break :blk null;
        },
    };
}

fn locateLeadingDotToken(tree: *const Ast, byte_offset: u32) ?Ast.TokenIndex {
    if (tree.tokens.len == 0) return null;
    const tok = findTokenAtOffset(tree, byte_offset) orelse blk: {
        if (byte_offset > 0) {
            break :blk findTokenAtOffset(tree, byte_offset - 1) orelse return null;
        }
        return null;
    };

    const dot_tok: Ast.TokenIndex = switch (tree.tokenTag(tok)) {
        .period => tok,
        .identifier => if (tok > 0 and tree.tokenTag(tok - 1) == .period) tok - 1 else return null,
        else => if (tok > 0 and tree.tokenTag(tok - 1) == .period and tree.tokenStart(tok) == byte_offset)
            tok - 1
        else
            return null,
    };

    if (dot_tok == 0) return null;
    const prev_tag = tree.tokenTag(dot_tok - 1);
    switch (prev_tag) {
        .identifier => {
            // Allow `break :label .tag`; reject member access `obj.field`.
            if (!(dot_tok >= 3 and tree.tokenTag(dot_tok - 2) == .colon and tree.tokenTag(dot_tok - 3) == .keyword_break)) {
                return null;
            }
        },
        .r_bracket, .r_brace, .question_mark, .asterisk, .period_asterisk => return null,
        .r_paren => {
            // Only allow `)` before `.tag` if it closes `if (...)` / `while (...)` rather than a call `f().x`.
            const lp = findMatchingLParen(tree, dot_tok - 1) orelse return null;
            if (lp == 0) return null;
            const before_lp = tree.tokenTag(lp - 1);
            if (before_lp != .keyword_if and before_lp != .keyword_while) return null;
        },
        else => {},
    }
    return dot_tok;
}

fn resolveExpectedTypeAtDot(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    dot_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!?ResolvedType {
    if (depth >= max_resolve_depth or dot_tok == 0) return null;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    // Handle `.tag == expr` / `.tag != expr` when enum literal sits on LHS of comparison.
    if (tree.tokenTag(dot_tok) == .period) {
        const after_dot: Ast.TokenIndex = if (dot_tok + 1 < tree.tokens.len and tree.tokenTag(dot_tok + 1) == .identifier)
            dot_tok + 2
        else
            dot_tok + 1;
        if (after_dot < tree.tokens.len and
            (tree.tokenTag(after_dot) == .equal_equal or tree.tokenTag(after_dot) == .bang_equal))
        {
            if (after_dot + 1 < tree.tokens.len) {
                const rhs_ty = try resolveExprTokensForward(self, doc_id, scope, after_dot + 1, depth + 1);
                if (rhs_ty != .unknown) return rhs_ty;
            }
        }
    }

    const prev = dot_tok - 1;
    const prev_tag = tree.tokenTag(prev);

    switch (prev_tag) {
        .equal => {
            // Subcase 1: Struct field initializer `.field = .tag` or `.field = .{ ... }`.
            // Require `{` or `,` before `.` so qualified types (`const x: std.Options = .{}`)
            // and member assignments (`a.b = .tag`) fall through to Subcase 2/3.
            if (prev >= 3 and
                tree.tokenTag(prev - 1) == .identifier and
                tree.tokenTag(prev - 2) == .period and
                (tree.tokenTag(prev - 3) == .l_brace or tree.tokenTag(prev - 3) == .comma))
            {
                const field_name = tree.tokenSlice(prev - 1);
                if (try resolveEnclosingStructInitContainer(self, doc_id, scope, prev - 2, depth + 1)) |st| {
                    const st_idx = try self.ensureIndex(st.doc_id);
                    if (lookupMember(st_idx, st.scope, field_name)) |field_decl| {
                        const fty = try resolveDeclTypeWithEnv(self, st.doc_id, field_decl, st.env_id, depth + 2);
                        if (fty != .unknown) return fty;
                    }
                }
                return null;
            }

            // Subcase 2: `const x: Type = .tag` / `var x: Type = .tag`
            if (findTypeAnnotationColonBeforeEqual(tree, prev)) |colon_tok| {
                const ty = try resolveTypeTokens(self, doc_id, scope, colon_tok + 1, prev, depth + 1);
                if (ty != .unknown) return ty;
                return null;
            }

            // Subcase 3: Plain assignment `x = .tag` / `a.b = .tag`
            // Never fall through on unannotated `const x = ...` / `var x = ...` (would cycle back to RHS).
            if (isVarDeclEqual(tree, prev)) return null;
            const lhs_res = try resolveExprTypeBeforeToken(self, doc_id, scope, prev, depth + 1);
            if (lhs_res.ty != .unknown) return lhs_res.ty;
            return null;
        },

        .equal_equal, .bang_equal => {
            const lhs_res = try resolveExprTypeBeforeToken(self, doc_id, scope, prev, depth + 1);
            if (lhs_res.ty != .unknown) return lhs_res.ty;
            return null;
        },

        .keyword_return => {
            return try resolveEnclosingFnReturnType(self, doc_id, scope, depth + 1);
        },

        .keyword_else => {
            // `const x: E = if (cond) .a else .b` — find matching `if` and recurse on token before it.
            if (findEnclosingIfToken(tree, prev)) |if_tok| {
                return try resolveExpectedTypeAtDot(self, doc_id, scope, if_tok, depth + 1);
            }
            return null;
        },

        .r_paren => {
            // `const x: E = if (cond) .a` — jump before `if` and recurse.
            const lp = findMatchingLParen(tree, prev) orelse return null;
            if (lp > 0 and tree.tokenTag(lp - 1) == .keyword_if) {
                return try resolveExpectedTypeAtDot(self, doc_id, scope, lp - 1, depth + 1);
            }
            return null;
        },

        .equal_angle_bracket_right => {
            // `const c: Color = switch (n) { 0 => .red, else => .blue };`
            if (findEnclosingSwitchToken(tree, prev)) |sw_tok| {
                return try resolveExpectedTypeAtDot(self, doc_id, scope, sw_tok, depth + 1);
            }
            return null;
        },

        .keyword_try => {
            // `const x: T = try .init(...)` -> inherit expected type from before `try`.
            return try resolveExpectedTypeAtDot(self, doc_id, scope, prev, depth + 1);
        },

        .keyword_orelse => {
            // `const u: User = opt orelse .{ .id = 1 }` or `opt_mode orelse .fast`
            const lhs = try resolveExprTypeBeforeToken(self, doc_id, scope, prev, depth + 1);
            const unwrapped = lhs.ty.unwrapOptional();
            if (unwrapped != .unknown) return unwrapped;
            return null;
        },

        .keyword_catch => {
            const lhs = try resolveExprTypeBeforeToken(self, doc_id, scope, prev, depth + 1);
            const unwrapped = lhs.ty.unwrapErrorUnion();
            if (unwrapped != .unknown) return unwrapped;
            return null;
        },

        .pipe => {
            // `expr catch |err| .fallback`
            var scan = prev;
            while (scan > 0) {
                scan -= 1;
                const st = tree.tokenTag(scan);
                if (st == .pipe) {
                    if (scan > 0 and tree.tokenTag(scan - 1) == .keyword_catch) {
                        const lhs = try resolveExprTypeBeforeToken(self, doc_id, scope, scan - 1, depth + 1);
                        const unwrapped = lhs.ty.unwrapErrorUnion();
                        if (unwrapped != .unknown) return unwrapped;
                    }
                    break;
                }
                if (st != .identifier and st != .asterisk) break;
            }
            return null;
        },

        .identifier => {
            // `break :blk .tag` -> inherit expected type from before `blk: { ... }`.
            if (prev >= 2 and tree.tokenTag(prev - 1) == .colon and tree.tokenTag(prev - 2) == .keyword_break) {
                const label = stripQuotedIdent(tree.tokenSlice(prev));
                var scan = prev - 2;
                while (scan > 0) {
                    scan -= 1;
                    if (tree.tokenTag(scan) == .colon and scan > 0 and tree.tokenTag(scan - 1) == .identifier) {
                        if (std.mem.eql(u8, stripQuotedIdent(tree.tokenSlice(scan - 1)), label)) {
                            return try resolveExpectedTypeAtDot(self, doc_id, scope, scan - 1, depth + 1);
                        }
                    }
                }
            }
            return null;
        },

        .ampersand => {
            // `&.{ ... }` -> inherit expected pointer/slice type from before `&`.
            // Keep `is_slice` intact so `[]const T` feeds `elemType()` for inner elements
            // without matching `containerTarget()`, while `*const T` still unwraps via `containerTarget()`.
            return try resolveExpectedTypeAtDot(self, doc_id, scope, prev, depth + 1);
        },

        .l_brace, .comma, .l_paren, .ellipsis3 => {
            // Find the nearest unmatched `{` (switch) or `(` (call or grouped expr).
            return try resolveExpectedTypeFromEnclosure(self, doc_id, index, scope, dot_tok, depth + 1);
        },

        else => return null,
    }
}

fn isVarDeclEqual(tree: *const Ast, eq_tok: Ast.TokenIndex) bool {
    var scan = eq_tok;
    while (scan > 0) {
        scan -= 1;
        switch (tree.tokenTag(scan)) {
            .keyword_const, .keyword_var => return true,
            .semicolon, .l_brace, .r_brace, .l_paren, .r_paren, .comma => return false,
            else => {},
        }
    }
    return false;
}

fn findTypeAnnotationColonBeforeEqual(tree: *const Ast, eq_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    var scan = eq_tok;
    while (scan > 0) {
        scan -= 1;
        switch (tree.tokenTag(scan)) {
            .r_paren => paren_depth += 1,
            .l_paren => {
                if (paren_depth == 0) return null;
                paren_depth -= 1;
            },
            .r_bracket => bracket_depth += 1,
            .l_bracket => {
                if (bracket_depth == 0) return null;
                bracket_depth -= 1;
            },
            .colon => if (paren_depth == 0 and bracket_depth == 0) return scan,
            .keyword_const => {
                // Pointer/slice qualifier (`*const T`, `[]const T`, `*align(4) const T`, `*volatile const T`)
                // is part of the type annotation, not the declaration keyword.
                if (scan > 0) {
                    switch (tree.tokenTag(scan - 1)) {
                        .asterisk, .r_bracket, .r_paren, .keyword_volatile, .keyword_allowzero => continue,
                        else => {},
                    }
                }
                return null;
            },
            .semicolon, .l_brace, .r_brace, .keyword_var => return null,
            else => {},
        }
    }
    return null;
}

fn resolveEnclosingFnReturnType(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    depth: u8,
) Allocator.Error!?ResolvedType {
    const index = try self.ensureIndex(doc_id);
    var cur: ?ScopeIndex = scope;
    while (cur) |sidx| {
        const sc = index.scopes[@backingInt(sidx)];
        if (sc.kind == .function) {
            if (findDeclOwningScope(index, sidx)) |fn_decl_idx| {
                const ty = try resolveFnCallReturnType(self, doc_id, fn_decl_idx, depth + 1);
                if (ty != .unknown) return ty;
            }
            return null;
        }
        cur = sc.parent.unwrap();
    }
    return null;
}

pub fn resolveEnclosingStructInitContainer(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    field_dot_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!?ContainerTarget {
    if (depth >= max_resolve_depth) return null;
    const tree = try self.ensureAst(doc_id);
    var brace_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var scan = field_dot_tok;
    while (scan > 0) {
        scan -= 1;
        switch (tree.tokenTag(scan)) {
            .r_brace => brace_depth += 1,
            .l_brace => {
                if (brace_depth == 0 and paren_depth == 0) {
                    if (scan == 0) return null;
                    if (tree.tokenTag(scan - 1) == .period) {
                        // Anonymous struct literal `.{ ... }`
                        const ty = (try resolveExpectedTypeAtDot(self, doc_id, scope, scan - 1, depth + 1)) orelse return null;
                        return ty.unwrapPayload().containerTarget();
                    }
                    // Explicitly typed struct literal `MyStruct{ ... }` or `mod.MyStruct{ ... }`
                    const res = try resolveExprTypeBeforeToken(self, doc_id, scope, scan, depth + 1);
                    return res.ty.unwrapPayload().containerTarget();
                }
                if (brace_depth > 0) brace_depth -= 1;
            },
            .r_paren => paren_depth += 1,
            .l_paren => if (paren_depth > 0) {
                paren_depth -= 1;
            },
            .semicolon => if (brace_depth == 0) return null,
            else => {},
        }
    }
    return null;
}

fn resolveExpectedTypeFromEnclosure(
    self: *Store,
    doc_id: DocId,
    index: *const DocumentIndex,
    scope: ScopeIndex,
    dot_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!?ResolvedType {
    if (depth >= max_resolve_depth) return null;
    const tree = try self.ensureAst(doc_id);

    var brace_depth: i32 = 0;
    var paren_depth: i32 = 0;
    var bracket_depth: i32 = 0;
    var comma_count: u32 = 0;
    var scan = dot_tok;
    while (scan > 0) {
        scan -= 1;
        const tag = tree.tokenTag(scan);
        switch (tag) {
            .r_brace => brace_depth += 1,
            .l_brace => {
                if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) {
                    // Check for `switch (cond) { ... }`
                    if (scan > 0 and tree.tokenTag(scan - 1) == .r_paren) {
                        if (findMatchingLParen(tree, scan - 1)) |lp| {
                            if (lp > 0 and tree.tokenTag(lp - 1) == .keyword_switch) {
                                const cond_scope = findScopeAt(index, tree.tokenStart(lp));
                                const cond_res = try resolveExprTypeBeforeToken(self, doc_id, cond_scope, scan - 1, depth + 1);
                                if (cond_res.ty != .unknown) return cond_res.ty;
                            }
                        }
                    }
                    // Anonymous array/slice literal `.{ elem, ... }` or `&.{ elem, ... }`
                    if (scan > 0 and tree.tokenTag(scan - 1) == .period) {
                        if (try resolveExpectedTypeAtDot(self, doc_id, scope, scan - 1, depth + 1)) |outer_ty| {
                            const elem = outer_ty.unwrapPayload().elemType();
                            if (elem != .unknown) return elem;
                        }
                    } else if (scan > 0 and !isNonStructInitBrace(tree, scan)) {
                        // Explicitly typed array literal `[_]T{ elem, ... }` or `[N]T{ elem, ... }`
                        if (findArrayTypeStartBeforeBrace(tree, scan)) |arr_start| {
                            const arr_ty = try resolveTypeTokens(self, doc_id, scope, arr_start, scan, depth + 1);
                            const elem = arr_ty.unwrapPayload().elemType();
                            if (elem != .unknown) return elem;
                        }
                    }
                    return null;
                }
                if (brace_depth > 0) brace_depth -= 1;
            },
            .r_paren => paren_depth += 1,
            .l_paren => {
                if (paren_depth == 0 and brace_depth == 0 and bracket_depth == 0) {
                    // Could be a function call `foo(a, .tag)` / `std.mem.zeroInit(T, .{ .| })` or grouped `(.tag)`.
                    if (scan > 0) {
                        const before_lp = tree.tokenTag(scan - 1);
                        if (before_lp == .identifier or before_lp == .r_paren or before_lp == .r_bracket) {
                            const call_scope = findScopeAt(index, tree.tokenStart(scan));
                            const callee = try resolveCalleeBeforeLParen(self, doc_id, call_scope, scan, depth + 1);
                            if (callee) |c| {
                                // Bind generic/comptime args up to `dot_tok` (or closing `)`) so
                                // `std.mem.zeroInit(MyStruct, .{ .| })` & `fn f(comptime T: type, v: T)` resolve `T`.
                                const after_rp = skipBalancedParensForward(tree, scan, @intCast(tree.tokens.len));
                                const arg_end_tok: Ast.TokenIndex = if (after_rp > scan + 1 and tree.tokenTag(after_rp - 1) == .r_paren)
                                    after_rp - 1
                                else
                                    dot_tok;
                                const call_env = try bindGenericCallFromTokens(
                                    self,
                                    doc_id,
                                    call_scope,
                                    .none,
                                    c.sym,
                                    scan,
                                    arg_end_tok,
                                    c.is_method_call,
                                    depth + 1,
                                );
                                var bound_sym = c.sym;
                                bound_sym.env_id = call_env;
                                const param_idx = comma_count + @as(u32, if (c.is_method_call) 1 else 0);
                                if (try resolveFnParamType(self, bound_sym, param_idx, depth + 1)) |pty| {
                                    return pty;
                                }
                                // Fallback strictly scoped to `std.mem.zeroInit(MyStruct, .{ .| })`
                                // (never fire on `Db.compiled(UserRecord, .{ .| })` or `db.Schema(UserRecord, .{ .| })`!).
                                if (call_env != .none and try isFnParamAnytype(self, bound_sym, param_idx)) {
                                    const cidx = try self.ensureIndex(bound_sym.doc_id);
                                    if (std.mem.eql(u8, cidx.decls[@backingInt(bound_sym.decl_index)].name, "zeroInit")) {
                                        if (self.firstBoundContainerInEnv(call_env)) |bound_ty| {
                                            return bound_ty;
                                        }
                                    }
                                }
                            }
                            return null;
                        }
                    }
                    // Grouped expression `(.tag)` -> check context before `(`.
                    return try resolveExpectedTypeAtDot(self, doc_id, scope, scan, depth + 1);
                }
                if (paren_depth > 0) paren_depth -= 1;
            },
            .r_bracket => bracket_depth += 1,
            .l_bracket => if (bracket_depth > 0) {
                bracket_depth -= 1;
            },
            .comma => if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) {
                comma_count += 1;
            },
            .semicolon => if (brace_depth == 0 and paren_depth == 0 and bracket_depth == 0) return null,
            else => {},
        }
    }
    return null;
}

fn findArrayTypeStartBeforeBrace(tree: *const Ast, lbrace_tok: Ast.TokenIndex) ?Ast.TokenIndex {
    var cur = lbrace_tok;
    while (cur > 0) {
        switch (tree.tokenTag(cur - 1)) {
            .identifier => {
                cur -= 1;
                if (cur > 0 and tree.tokenTag(cur - 1) == .period) {
                    cur -= 1;
                    continue;
                }
                break;
            },
            .r_paren => {
                cur = findMatchingLParen(tree, cur - 1) orelse return null;
            },
            else => break,
        }
    }
    if (cur < lbrace_tok and cur > 0 and tree.tokenTag(cur - 1) == .r_bracket) {
        return findMatchingLBracket(tree, cur - 1);
    }
    return null;
}

fn resolveFnParamType(self: *Store, sym: SymbolRef, param_index: u32, depth: u8) Allocator.Error!?ResolvedType {
    if (depth >= max_resolve_depth) return null;
    const tree = try self.ensureAst(sym.doc_id);
    const index = try self.ensureIndex(sym.doc_id);
    const decl = index.decls[@backingInt(sym.decl_index)];
    const proto_node = declCallableProtoNode(tree, decl) orelse return null;

    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&pbuf, proto_node) orelse return null;
    var it = proto.iterate(tree);
    var i: u32 = 0;
    while (it.next()) |param| : (i += 1) {
        if (i == param_index) {
            const type_expr = param.type_expr orelse return null;
            const eval_scope = decl.body_scope.unwrap() orelse decl.scope;
            const ty = try resolveExprTypeWithEnv(self, sym.doc_id, eval_scope, type_expr, sym.env_id, depth + 1);
            return if (ty != .unknown) ty else null;
        }
    }
    return null;
}

/// Resolves a token range representing a Zig type expression (e.g. `?MyEnum`, `!mod.Color`, `Box(Point)`, `[]const u8`).
/// Works even when the surrounding statement has syntax errors while the user is typing.
fn resolveTypeTokens(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    start_tok: Ast.TokenIndex,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!ResolvedType {
    return try resolveTypeTokensWithEnv(self, doc_id, scope, .none, start_tok, end_tok, depth);
}

fn resolveTypeTokensWithEnv(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    start_tok: Ast.TokenIndex,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth or start_tok >= end_tok) return .unknown;
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    var cur = start_tok;
    var is_opt = false;
    var is_eu = false;
    var is_ptr = false;
    var is_slice = false;
    var is_const_ptr = false;

    while (cur < end_tok and tree.tokenTag(cur) == .question_mark) {
        is_opt = true;
        cur += 1;
    }

    // Skip `ErrorSet!` or `!` at paren depth 0 within the type expression itself.
    {
        var pdepth: i32 = 0;
        var scan = cur;
        while (scan < end_tok) : (scan += 1) {
            switch (tree.tokenTag(scan)) {
                .l_paren => pdepth += 1,
                .r_paren => {
                    if (pdepth == 0) break;
                    pdepth -= 1;
                },
                .bang => if (pdepth == 0) {
                    is_eu = true;
                    cur = scan + 1;
                    break;
                },
                .identifier, .period, .question_mark, .builtin => {},
                else => if (pdepth == 0) break,
            }
        }
    }

    while (cur < end_tok and tree.tokenTag(cur) == .question_mark) {
        is_opt = true;
        cur += 1;
    }

    // Handle leading pointer / slice / array prefixes (`*const T`, `[]const T`, `[*]T`, `[*c]T`, `[N]T`).
    var prefix_kind: ?Store.PtrKind = null;
    var prefix_array_len: ?u32 = null;
    var is_array_prefix = false;
    if (cur < end_tok and tree.tokenTag(cur) == .asterisk) {
        is_ptr = true;
        prefix_kind = .single;
        cur += 1;
        while (cur < end_tok and (tree.tokenTag(cur) == .keyword_const or tree.tokenTag(cur) == .keyword_volatile or tree.tokenTag(cur) == .keyword_allowzero)) {
            if (tree.tokenTag(cur) == .keyword_const) is_const_ptr = true;
            cur += 1;
        }
    } else if (cur < end_tok and tree.tokenTag(cur) == .l_bracket) {
        is_slice = true;
        const lb_tok = cur;
        var bdepth: i32 = 0;
        while (cur < end_tok) : (cur += 1) {
            if (tree.tokenTag(cur) == .l_bracket) bdepth += 1 else if (tree.tokenTag(cur) == .r_bracket) {
                bdepth -= 1;
                if (bdepth == 0) {
                    cur += 1;
                    break;
                }
            }
        }
        const rb_tok = cur - 1;
        if (lb_tok + 1 == rb_tok or (lb_tok + 1 < rb_tok and tree.tokenTag(lb_tok + 1) == .colon)) {
            prefix_kind = .slice;
        } else if (lb_tok + 1 < rb_tok and tree.tokenTag(lb_tok + 1) == .asterisk) {
            if (lb_tok + 2 < rb_tok and tree.tokenTag(lb_tok + 2) == .identifier and
                std.mem.eql(u8, tree.tokenSlice(lb_tok + 2), "c"))
            {
                prefix_kind = .c;
            } else {
                prefix_kind = .many;
            }
        } else {
            is_array_prefix = true;
            if (lb_tok + 1 < rb_tok and tree.tokenTag(lb_tok + 1) == .number_literal) {
                prefix_array_len = std.fmt.parseInt(u32, tree.tokenSlice(lb_tok + 1), 0) catch null;
            }
        }
        while (cur < end_tok and (tree.tokenTag(cur) == .keyword_const or tree.tokenTag(cur) == .keyword_volatile or tree.tokenTag(cur) == .keyword_allowzero)) {
            if (tree.tokenTag(cur) == .keyword_const) is_const_ptr = true;
            cur += 1;
        }
    }

    if (cur >= end_tok) return .unknown;

    var ty: ResolvedType = .unknown;
    const first_tag = tree.tokenTag(cur);
    if (first_tag == .identifier) {
        const name = stripQuotedIdent(tree.tokenSlice(cur));
        if (env_id != .none) {
            if (self.lookupTypeEnv(env_id, name)) |bval| {
                if (bval == .type_val) ty = bval.type_val;
            }
        }
        if (ty == .unknown) {
            if (std.zig.primitives.isPrimitive(name)) {
                ty = .{ .primitive = name };
            } else if (lookupInScopeChain(index, scope, name)) |didx| {
                ty = try resolveDeclTypeWithEnv(self, doc_id, didx, env_id, depth + 1);
            }
        }
        cur += 1;
    } else if (first_tag == .builtin) {
        const bname = tree.tokenSlice(cur);
        if (cur + 2 < end_tok and tree.tokenTag(cur + 1) == .l_paren) {
            if (std.mem.eql(u8, bname, "@This")) {
                ty = resolveThisContainer(self, doc_id, index, scope, env_id);
                cur = skipBalancedParensForward(tree, cur + 1, end_tok);
            } else if (std.mem.eql(u8, bname, "@import") and tree.tokenTag(cur + 2) == .string_literal) {
                const raw = tree.tokenSlice(cur + 2);
                if (raw.len >= 2) {
                    if (try resolveImportContainer(self, doc_id, raw[1 .. raw.len - 1])) |cty| ty = cty;
                }
                cur = skipBalancedParensForward(tree, cur + 1, end_tok);
            }
        }
    }

    while (cur < end_tok) {
        const tag = tree.tokenTag(cur);
        if (tag == .l_paren) {
            const lp = cur;
            const after_rp = skipBalancedParensForward(tree, cur, end_tok);
            const rp = if (after_rp > lp) after_rp - 1 else lp;
            cur = after_rp;
            if (ty == .function) {
                ty = (try evalTokenCallType(self, doc_id, scope, env_id, tree, ty.function, lp, rp, false, depth)).ty;
            }
        } else if (tag == .period and cur + 1 < end_tok and tree.tokenTag(cur + 1) == .identifier) {
            const target = ty.containerTarget() orelse return .unknown;
            const tidx = try self.ensureIndex(target.doc_id);
            const member_name = stripQuotedIdent(tree.tokenSlice(cur + 1));
            const mdecl = lookupMember(tidx, target.scope, member_name) orelse return .unknown;
            ty = try resolveDeclTypeWithEnv(self, target.doc_id, mdecl, target.env_id, depth + 1);
            cur += 2;
        } else {
            break;
        }
    }

    if (is_slice or is_ptr) {
        switch (ty) {
            .container, .modified => {
                if (is_array_prefix) {
                    ty = ty.wrapArray(prefix_array_len);
                } else if (prefix_kind) |pk| {
                    ty = ty.wrapPtr(pk, is_const_ptr);
                }
            },
            .primitive => {
                if (env_id == .none and !is_opt and !is_eu) {
                    const start_byte = tree.tokenStart(start_tok);
                    const last_tok = end_tok - 1;
                    const end_byte = tree.tokenStart(last_tok) + @as(u32, @intCast(tree.tokenSlice(last_tok).len));
                    if (end_byte > start_byte and end_byte <= tree.source.len and end_byte - start_byte <= 64) {
                        const raw = std.mem.trim(u8, tree.source[start_byte..end_byte], " \t\r\n");
                        if (std.mem.findScalar(u8, raw, '\n') == null) {
                            return .{ .primitive = raw };
                        }
                    }
                }
                if (is_array_prefix) {
                    ty = ty.wrapArray(prefix_array_len);
                } else if (prefix_kind) |pk| {
                    ty = ty.wrapPtr(pk, is_const_ptr);
                }
            },
            else => {},
        }
    }

    if (is_opt) {
        ty = ty.wrapOptional();
    }
    if (is_eu) {
        ty = ty.wrapErrorUnion();
    }
    return ty;
}

/// Forward-resolves a simple identifier / dot-chain expression starting at `start_tok`
/// (used for `.tag == x` / `.tag == a.b`).
fn resolveExprTokensForward(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    start_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!ResolvedType {
    if (depth >= max_resolve_depth) return .unknown;
    const tree = try self.ensureAst(doc_id);
    if (start_tok >= tree.tokens.len) return .unknown;
    const end_tok: Ast.TokenIndex = @intCast(@min(tree.tokens.len, @as(usize, start_tok) + 16));
    return try resolveTypeTokens(self, doc_id, scope, start_tok, end_tok, depth + 1);
}

pub fn resolveDotChainBeforeToken(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    dot_tok: Ast.TokenIndex,
) !?ContainerTarget {
    return try resolveDotChainBeforeTokenWithDepth(self, doc_id, scope, dot_tok, 0);
}

pub fn resolveDotChainBeforeTokenWithDepth(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    dot_tok: Ast.TokenIndex,
    depth: u8,
) !?ContainerTarget {
    const res = try resolveExprTypeBeforeToken(self, doc_id, scope, dot_tok, depth);
    return res.ty.containerTarget();
}

/// Resolves the type of a postfix/member chain ending immediately before `end_tok`.
pub fn resolveExprTypeBeforeToken(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!ExprBeforeResult {
    return try resolveExprTypeBeforeTokenWithEnv(self, doc_id, scope, .none, end_tok, depth);
}

fn resolveExprTypeBeforeTokenWithEnv(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    env_id: TypeEnvId,
    end_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!ExprBeforeResult {
    if (depth >= max_resolve_depth or end_tok == 0) return .{};
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);

    var segments: [16]ChainSegment = undefined;
    var seg_len: usize = 0;
    var pending_ops: [4]PostfixOp = undefined;
    var pending_len: u8 = 0;
    var cur_tok: Ast.TokenIndex = end_tok;

    // Optional builtin root found at the start of the chain (`@This()`, `@import(...)`, `@as(T, e)`, `@FieldType(...)`).
    var builtin_base: ?ExprBeforeResult = null;

    while (cur_tok > 0 and seg_len < segments.len) {
        const prev = cur_tok - 1;
        const ptag = tree.tokenTag(prev);
        if (ptag == .identifier) {
            var seg: ChainSegment = .{ .name = stripQuotedIdent(tree.tokenSlice(prev)) };
            seg.ops_len = pending_len;
            @memcpy(seg.ops[0..pending_len], pending_ops[0..pending_len]);
            pending_len = 0;
            segments[seg_len] = seg;
            seg_len += 1;

            if (prev >= 2 and tree.tokenTag(prev - 1) == .period) {
                cur_tok = prev - 1;
                continue;
            }
            break;
        } else if (ptag == .r_paren) {
            const lp = findMatchingLParen(tree, prev) orelse break;
            if (lp > 0 and tree.tokenTag(lp - 1) == .builtin) {
                const bname = tree.tokenSlice(lp - 1);
                if (std.mem.eql(u8, bname, "@This")) {
                    builtin_base = .{
                        .ty = resolveThisContainer(self, doc_id, index, scope, env_id),
                        .is_namespace_or_type = true,
                    };
                    break;
                }
                if (std.mem.eql(u8, bname, "@import") and lp + 1 < prev and tree.tokenTag(lp + 1) == .string_literal) {
                    const raw = tree.tokenSlice(lp + 1);
                    if (raw.len >= 2) {
                        if (try resolveImportContainer(self, doc_id, raw[1 .. raw.len - 1])) |cty| {
                            builtin_base = .{ .ty = cty, .is_namespace_or_type = true };
                        }
                    }
                    break;
                }
                if (std.mem.eql(u8, bname, "@as")) {
                    if (findNthCallArgTokenRange(tree, lp, prev, 0)) |arg0| {
                        const cast_ty = try resolveTypeTokensWithEnv(self, doc_id, scope, env_id, arg0.start, arg0.end, depth + 1);
                        builtin_base = .{ .ty = cast_ty, .is_namespace_or_type = false };
                    }
                    break;
                }
                if (std.mem.eql(u8, bname, "@FieldType")) {
                    if (findNthCallArgTokenRange(tree, lp, prev, 0)) |arg0| {
                        if (findNthCallArgTokenRange(tree, lp, prev, 1)) |arg1| {
                            if (tree.tokenTag(arg1.start) == .string_literal) {
                                const raw = tree.tokenSlice(arg1.start);
                                if (raw.len >= 2) {
                                    const owner_ty = try resolveTypeTokensWithEnv(self, doc_id, scope, env_id, arg0.start, arg0.end, depth + 1);
                                    if (owner_ty.containerTarget()) |ct| {
                                        const tidx = try self.ensureIndex(ct.doc_id);
                                        if (lookupMember(tidx, ct.scope, raw[1 .. raw.len - 1])) |mdecl| {
                                            const fty = try resolveDeclTypeWithEnv(self, ct.doc_id, mdecl, ct.env_id, depth + 1);
                                            builtin_base = .{ .ty = fty, .is_namespace_or_type = true };
                                        }
                                    }
                                }
                            }
                        }
                    }
                    break;
                }
                if (std.mem.eql(u8, bname, "@typeInfo")) {
                    const ti_ty = try resolveStdBuiltinType(self);
                    if (ti_ty != .unknown) {
                        builtin_base = .{ .ty = ti_ty, .is_namespace_or_type = false };
                    }
                    break;
                }
                if (std.mem.eql(u8, bname, "@TypeOf")) {
                    const inner = try resolveExprTypeBeforeTokenWithEnv(self, doc_id, scope, env_id, prev, depth + 1);
                    builtin_base = .{ .ty = inner.ty, .is_namespace_or_type = true };
                    break;
                }
                if (std.mem.eql(u8, bname, "@constCast") or
                    std.mem.eql(u8, bname, "@alignCast") or
                    std.mem.eql(u8, bname, "@volatileCast") or
                    std.mem.eql(u8, bname, "@ptrCast"))
                {
                    var inner = try resolveExprTypeBeforeTokenWithEnv(self, doc_id, scope, env_id, prev, depth + 1);
                    if (std.mem.eql(u8, bname, "@constCast")) {
                        inner.ty = inner.ty.setTopPtrConst(false);
                    }
                    builtin_base = inner;
                    break;
                }
                break;
            }
            // Grouped expression `(expr)` vs call `callee(...)`.
            const is_call = lp > 0 and switch (tree.tokenTag(lp - 1)) {
                .identifier, .r_paren, .r_bracket, .question_mark, .asterisk, .period_asterisk => true,
                else => false,
            };
            if (!is_call) {
                if (seg_len == 0 and pending_len == 0) {
                    return try resolveExprTypeBeforeTokenWithEnv(self, doc_id, scope, env_id, prev, depth + 1);
                }
                break;
            }
            if (pending_len < pending_ops.len) {
                pending_ops[pending_len] = .{ .call = .{ .lparen = lp, .rparen = prev } };
                pending_len += 1;
            }
            cur_tok = lp;
            continue;
        } else if (ptag == .r_bracket) {
            const lb = findMatchingLBracket(tree, prev) orelse break;
            if (pending_len < pending_ops.len) {
                pending_ops[pending_len] = if (bracketRangeHasSliceEllipsis(tree, lb, prev)) .slice else .index;
                pending_len += 1;
            }
            cur_tok = lb;
            continue;
        } else if (ptag == .period_asterisk) {
            if (pending_len < pending_ops.len) {
                pending_ops[pending_len] = .deref;
                pending_len += 1;
            }
            cur_tok = prev;
            continue;
        } else if (ptag == .question_mark and prev > 0 and tree.tokenTag(prev - 1) == .period) {
            if (pending_len < pending_ops.len) {
                pending_ops[pending_len] = .unwrap;
                pending_len += 1;
            }
            cur_tok = prev - 1;
            continue;
        } else {
            break;
        }
    }

    var cur_res: ExprBeforeResult = .{};
    var next_seg_rev: usize = seg_len;

    if (builtin_base) |base| {
        cur_res = try applyPostfixOps(self, doc_id, scope, env_id, base, false, pending_ops[0..pending_len], depth + 1);
    } else {
        if (seg_len == 0) return .{};
        next_seg_rev = seg_len - 1;
        const root_seg = segments[next_seg_rev];
        var root_ty: ResolvedType = .unknown;
        var root_is_ns = false;
        if (env_id != .none) {
            if (self.lookupTypeEnv(env_id, root_seg.name)) |bval| {
                if (bval == .type_val) {
                    root_ty = bval.type_val;
                    root_is_ns = true;
                }
            }
        }
        if (root_ty == .unknown) {
            const root_decl = lookupInScopeChain(index, scope, root_seg.name) orelse return .{};
            const d = index.decls[@backingInt(root_decl)];
            root_ty = try resolveDeclTypeWithEnv(self, doc_id, root_decl, env_id, depth + 1);
            root_is_ns = try isDeclTypeOrNamespace(self, doc_id, d, depth + 1);
        }
        cur_res = try applyPostfixOps(self, doc_id, scope, env_id, .{ .ty = root_ty, .is_namespace_or_type = root_is_ns }, false, root_seg.ops[0..root_seg.ops_len], depth + 1);
    }

    var i: usize = next_seg_rev;
    while (i > 0) {
        i -= 1;
        const seg = segments[i];
        const prev_is_value_recv = !cur_res.is_namespace_or_type and cur_res.ty != .unknown;
        const target = cur_res.ty.containerTarget() orelse return .{};
        const tidx = try self.ensureIndex(target.doc_id);
        const m_decl = lookupMember(tidx, target.scope, seg.name) orelse return .{};
        const md = tidx.decls[@backingInt(m_decl)];
        const m_ty = try resolveDeclTypeWithEnv(self, target.doc_id, m_decl, target.env_id, depth + 1);
        const m_is_ns = try isDeclTypeOrNamespace(self, target.doc_id, md, depth + 1);
        const is_actual_method = prev_is_value_recv and md.kind == .function;
        cur_res = try applyPostfixOps(self, doc_id, scope, env_id, .{ .ty = m_ty, .is_namespace_or_type = m_is_ns }, is_actual_method, seg.ops[0..seg.ops_len], depth + 1);
    }

    return cur_res;
}

fn bracketRangeHasSliceEllipsis(tree: *const Ast, lb_tok: Ast.TokenIndex, rb_tok: Ast.TokenIndex) bool {
    var pdepth: i32 = 0;
    var bdepth: i32 = 0;
    var cdepth: i32 = 0;
    var cur = lb_tok + 1;
    while (cur < rb_tok) : (cur += 1) {
        switch (tree.tokenTag(cur)) {
            .l_paren => pdepth += 1,
            .r_paren => pdepth -= 1,
            .l_bracket => bdepth += 1,
            .r_bracket => bdepth -= 1,
            .l_brace => cdepth += 1,
            .r_brace => cdepth -= 1,
            .ellipsis2 => if (pdepth == 0 and bdepth == 0 and cdepth == 0) return true,
            else => {},
        }
    }
    return false;
}

fn evalTokenCallType(
    self: *Store,
    caller_doc: DocId,
    caller_scope: ScopeIndex,
    caller_env: TypeEnvId,
    caller_tree: *const Ast,
    sym: SymbolRef,
    lp: Ast.TokenIndex,
    rp: Ast.TokenIndex,
    is_method_call: bool,
    depth: u8,
) Allocator.Error!struct { ty: ResolvedType, is_special_meta: bool } {
    if (try comptime_eval.isStdMetaSpecialHelper(self, sym)) {
        if (findNthCallArgTokenRange(caller_tree, lp, rp, 0)) |arg0| {
            if (findNthCallArgTokenRange(caller_tree, lp, rp, 1) == null) {
                const special = try comptime_eval.resolveStdMetaCallTokens(self, caller_doc, caller_scope, caller_env, sym, arg0, depth + 1);
                if (special != .unknown) return .{ .ty = special, .is_special_meta = true };
            }
        }
    }
    const call_env = try bindGenericCallFromTokens(self, caller_doc, caller_scope, caller_env, sym, lp, rp, is_method_call, depth + 1);
    var ret = try resolveFnCallReturnTypeWithEnv(self, sym.doc_id, sym.decl_index, call_env, depth + 1);
    if (ret == .unknown or (ret == .primitive and std.mem.eql(u8, ret.primitive, "type"))) {
        if (findNthCallArgTokenRange(caller_tree, lp, rp, 0)) |arg0| {
            if (findNthCallArgTokenRange(caller_tree, lp, rp, 1) == null) {
                const meta_ty = try comptime_eval.resolveStdMetaCallTokens(self, caller_doc, caller_scope, caller_env, sym, arg0, depth + 1);
                if (meta_ty != .unknown) ret = meta_ty;
            }
        }
    }
    return .{ .ty = ret, .is_special_meta = false };
}

fn applyPostfixOps(
    self: *Store,
    caller_doc: DocId,
    caller_scope: ScopeIndex,
    caller_env: TypeEnvId,
    start: ExprBeforeResult,
    first_call_is_method: bool,
    reversed_ops: []const PostfixOp,
    depth: u8,
) Allocator.Error!ExprBeforeResult {
    var res = start;
    var is_first_call = true;
    var i: usize = reversed_ops.len;
    while (i > 0) {
        i -= 1;
        switch (reversed_ops[i]) {
            .call => |call_span| {
                const is_method_call = is_first_call and first_call_is_method;
                is_first_call = false;
                if (res.ty == .function) {
                    const sym = res.ty.function;
                    const is_type_ctor = try isGenericTypeConstructor(self, sym);
                    const caller_tree = try self.ensureAst(caller_doc);
                    // `std.MultiArrayList(T).items(.field)` & `.slice().items(.field)` in dot chains (guarded).
                    if (findNthCallArgTokenRange(caller_tree, call_span.lparen, call_span.rparen, 0)) |arg0| {
                        if (findNthCallArgTokenRange(caller_tree, call_span.lparen, call_span.rparen, 1) == null and
                            arg0.start + 1 < arg0.end and
                            caller_tree.tokenTag(arg0.start) == .period and
                            caller_tree.tokenTag(arg0.start + 1) == .identifier)
                        {
                            const fname = stripQuotedIdent(caller_tree.tokenSlice(arg0.start + 1));
                            if (try comptime_eval.resolveMultiArrayListItems(self, sym, fname, depth + 1)) |slice_ty| {
                                res.ty = slice_ty;
                                res.is_namespace_or_type = false;
                                continue;
                            }
                        }
                    }
                    const call_res = try evalTokenCallType(
                        self,
                        caller_doc,
                        caller_scope,
                        caller_env,
                        caller_tree,
                        sym,
                        call_span.lparen,
                        call_span.rparen,
                        is_method_call,
                        depth,
                    );
                    res.ty = call_res.ty;
                    res.is_namespace_or_type = call_res.is_special_meta or is_type_ctor;
                } else {
                    res = .{};
                }
            },
            .index => {
                res.ty = res.ty.elemType();
                res.is_namespace_or_type = false;
            },
            .slice => {
                res.ty = res.ty.sliceType();
                res.is_namespace_or_type = false;
            },
            .deref => {
                res.ty = res.ty.deref();
                res.is_namespace_or_type = false;
            },
            .unwrap => {
                res.ty = res.ty.unwrapOptional();
                res.is_namespace_or_type = false;
            },
        }
    }
    return res;
}

pub fn isDeclTypeOrNamespace(self: *Store, doc_id: DocId, decl: Decl, depth: u8) Allocator.Error!bool {
    if (depth >= max_resolve_depth) return false;
    const rg = self.enterResolve();
    defer rg.exit();
    if (rg.exhausted()) return false;
    switch (decl.kind) {
        .type_struct, .type_enum, .type_union, .type_opaque, .import_alias => return true,
        .constant => {
            if (decl.body_scope != .none) return true;
            // Type aliases like `const MyPoint = Point;`, `const A = std.mem.Allocator;`, or `const BoxI32 = Box(i32);`
            // have no explicit type annotation (or `: type`) and an init that denotes a type.
            const tree = try self.ensureAst(doc_id);
            if (decl.type_node.unwrap()) |tn| {
                return tree.nodeTag(tn) == .identifier and
                    std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(tn)), "type");
            }
            const init_n = decl.init_node.unwrap() orelse return false;
            return try isNodeTypeOrNamespace(self, doc_id, decl.scope, .none, init_n, true, depth + 1);
        },
        else => return false,
    }
}

/// Single semantic source of truth for classifying the expression immediately preceding `dot_tok` (`.`).
/// Returns `.none` for contextual leading dots (`.tag`, `.{}`), `.namespace_or_type` for modules/types/
/// generic type constructors, and `.value` for runtime instances/fields/value-returning calls.
pub fn classifyDotReceiver(self: *Store, doc_id: DocId, dot_tok: Ast.TokenIndex) Allocator.Error!DotReceiverInfo {
    return try classifyDotReceiverDepth(self, doc_id, dot_tok, 0);
}

fn classifyDotReceiverDepth(
    self: *Store,
    doc_id: DocId,
    dot_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!DotReceiverInfo {
    if (dot_tok == 0 or depth >= max_resolve_depth) return .{};
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const prev = dot_tok - 1;
    const ptag = tree.tokenTag(prev);

    switch (ptag) {
        .identifier, .r_paren, .r_bracket, .period_asterisk => {},
        .question_mark => {
            if (prev == 0 or tree.tokenTag(prev - 1) != .period) return .{};
        },
        else => return .{},
    }

    const scope = findScopeAt(index, tree.tokenStart(dot_tok));
    const expr_res = try resolveExprTypeBeforeToken(self, doc_id, scope, dot_tok, 0);
    if (expr_res.ty != .unknown or expr_res.is_namespace_or_type) {
        return .{
            .kind = if (expr_res.is_namespace_or_type) .namespace_or_type else .value,
            .target = expr_res.ty.containerTarget(),
        };
    }

    // Unresolved fallback (e.g. `std.mem.` or `std.ArrayList(u8).` when `std_dir` is unset):
    // ONLY runs when `sema` could not resolve the receiver at all.
    switch (ptag) {
        .r_bracket, .period_asterisk, .question_mark => return .{ .kind = .value },
        .r_paren => {
            const lp = findMatchingLParen(tree, prev) orelse return .{ .kind = .value };
            if (lp > 0) {
                const bt = tree.tokenTag(lp - 1);
                if (bt == .builtin) {
                    const bname = tree.tokenSlice(lp - 1);
                    if (std.mem.eql(u8, bname, "@This") or
                        std.mem.eql(u8, bname, "@import") or
                        std.mem.eql(u8, bname, "@TypeOf") or
                        std.mem.eql(u8, bname, "@FieldType"))
                    {
                        return .{ .kind = .namespace_or_type };
                    }
                    return .{ .kind = .value };
                }
                if (bt == .identifier) {
                    const cname = stripQuotedIdent(tree.tokenSlice(lp - 1));
                    if (cname.len > 0 and std.ascii.isUpper(cname[0])) {
                        return .{ .kind = .namespace_or_type };
                    }
                }
            }
            return .{ .kind = .value };
        },
        .identifier => {
            const pname = stripQuotedIdent(tree.tokenSlice(prev));
            if (prev > 0 and tree.tokenTag(prev - 1) == .period) {
                const outer = try classifyDotReceiverDepth(self, doc_id, prev - 1, depth + 1);
                if (outer.kind == .namespace_or_type) return .{ .kind = .namespace_or_type };
                return .{ .kind = .value };
            }
            if (std.mem.eql(u8, pname, "std") or std.mem.eql(u8, pname, "builtin") or
                (pname.len > 0 and std.ascii.isUpper(pname[0])))
            {
                return .{ .kind = .namespace_or_type };
            }
            return .{ .kind = .value };
        },
        else => return .{},
    }
}

pub fn getFnSignatureInfo(
    self: *Store,
    arena: Allocator,
    sym: SymbolRef,
    is_method_call: bool,
) !?FnSignatureInfo {
    const tree = try self.ensureAst(sym.doc_id);
    const index = try self.ensureIndex(sym.doc_id);
    const decl = index.decls[@backingInt(sym.decl_index)];
    const proto_node = declCallableProtoNode(tree, decl) orelse return null;

    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&pbuf, proto_node) orelse return null;

    var params: std.ArrayList(ParamInfo) = .empty;
    const eval_scope = decl.body_scope.unwrap() orelse decl.scope;
    var it = proto.iterate(tree);
    while (it.next()) |p| {
        const pname: ?[]const u8 = if (p.name_token) |nt| try arena.dupe(u8, stripQuotedIdent(tree.tokenSlice(nt))) else null;
        const is_comptime = if (p.comptime_noalias) |t| tree.tokenTag(t) == .keyword_comptime else false;
        const raw_ty: []const u8 = if (p.type_expr) |te|
            std.mem.trim(u8, tree.getNodeSource(te), " \t\r\n")
        else if (p.anytype_ellipsis3) |ae|
            tree.tokenSlice(ae)
        else
            "";
        var formatted_ty: []const u8 = try collapseWhitespace(arena, raw_ty);
        if (sym.env_id != .none and !is_comptime) {
            if (p.type_expr) |te| {
                if (typeExprReferencesBoundParam(self, tree, te, sym.env_id)) {
                    const resolved_param_ty = try resolveExprTypeWithEnv(self, sym.doc_id, eval_scope, te, sym.env_id, 1);
                    if (resolved_param_ty.formatBrief(arena)) |instantiated| {
                        formatted_ty = instantiated;
                    }
                }
            }
        }
        try params.append(arena, .{
            .name = pname,
            .type_text = formatted_ty,
            .is_comptime = is_comptime,
        });
    }

    const label = try collapseWhitespace(arena, tree.getNodeSource(proto_node));

    return .{
        .doc_id = sym.doc_id,
        .decl_index = sym.decl_index,
        .label = label,
        .params = params.items,
        .is_method_call = is_method_call and params.items.len > 0,
    };
}

fn typeExprReferencesBoundParam(self: *const Store, tree: *const Ast, type_node: Ast.Node.Index, env_id: TypeEnvId) bool {
    const first = tree.firstToken(type_node);
    const last = tree.lastToken(type_node);
    var tok = first;
    while (tok <= last and tok < tree.tokens.len) : (tok += 1) {
        if (tree.tokenTag(tok) == .identifier) {
            const ident = stripQuotedIdent(tree.tokenSlice(tok));
            if (self.lookupTypeEnv(env_id, ident) != null) return true;
        }
    }
    return false;
}

fn collapseWhitespace(arena: Allocator, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    var prev_space = false;
    for (trimmed) |c| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            if (!prev_space) {
                try out.append(arena, ' ');
                prev_space = true;
            }
        } else {
            try out.append(arena, c);
            prev_space = false;
        }
    }
    return out.items;
}

pub fn resolveCalleeBeforeLParen(
    self: *Store,
    doc_id: DocId,
    scope: ScopeIndex,
    lparen_tok: Ast.TokenIndex,
    depth: u8,
) Allocator.Error!?ResolvedCallee {
    if (depth >= 16 or lparen_tok == 0) return null;
    const tree = try self.ensureAst(doc_id);
    const callee_res = try resolveExprTypeBeforeToken(self, doc_id, scope, lparen_tok, depth + 1);
    const sym = switch (callee_res.ty) {
        .function => |s| s,
        else => {
            // Decl literal call `.fn_name(args...)` resolved from enclosing expected result type
            // (e.g. `falcon.defaultRuntimeOptions(.exact(2))`, `const d: Duration = .fromSeconds(5)`).
            if (lparen_tok >= 2 and tree.tokenTag(lparen_tok - 1) == .identifier and tree.tokenTag(lparen_tok - 2) == .period) {
                const dot_off = tree.tokenStart(lparen_tok - 2);
                if (try resolveExpectedEnumTargetDepth(self, doc_id, dot_off, depth + 1)) |et| {
                    const tidx = try self.ensureIndex(et.doc_id);
                    const fname = stripQuotedIdent(tree.tokenSlice(lparen_tok - 1));
                    if (lookupMemberForEnumTarget(tidx, et, fname)) |mdecl| {
                        const mty = try resolveDeclTypeWithEnv(self, et.doc_id, mdecl, et.env_id, depth + 1);
                        if (mty == .function) {
                            return .{
                                .sym = mty.function,
                                .is_method_call = false,
                            };
                        }
                    }
                }
            }
            return null;
        },
    };

    // Determine whether this is a method call `value.method(...)` vs function-pointer field or namespace call.
    var is_method = false;
    if (lparen_tok >= 2 and tree.tokenTag(lparen_tok - 1) == .identifier and tree.tokenTag(lparen_tok - 2) == .period) {
        const recv_res = try resolveExprTypeBeforeToken(self, doc_id, scope, lparen_tok - 2, depth + 1);
        if (!recv_res.is_namespace_or_type and recv_res.ty != .unknown) {
            const member_name = stripQuotedIdent(tree.tokenSlice(lparen_tok - 1));
            if (recv_res.ty.containerTarget()) |recv_ct| {
                const ridx = try self.ensureIndex(recv_ct.doc_id);
                if (lookupMember(ridx, recv_ct.scope, member_name)) |m_idx| {
                    is_method = ridx.decls[@backingInt(m_idx)].kind == .function;
                }
            }
        }
    }

    return .{
        .sym = sym,
        .is_method_call = is_method,
    };
}

const CallParenHit = struct {
    lparen_tok: Ast.TokenIndex,
    active_arg: u32,
};

const CallParenScanner = struct {
    tree: *const Ast,
    scan: Ast.TokenIndex,
    paren_depth: i32 = 0,
    bracket_depth: i32 = 0,
    brace_depth: i32 = 0,
    active_arg: u32 = 0,

    fn init(tree: *const Ast, byte_offset: u32) ?CallParenScanner {
        const starts = tree.tokens.items(.start);
        if (starts.len == 0) return null;
        var lo: usize = 0;
        var hi: usize = starts.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (starts[mid] < byte_offset) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        return .{ .tree = tree, .scan = @intCast(lo) };
    }

    fn next(self: *CallParenScanner) ?CallParenHit {
        while (self.scan > 0) {
            self.scan -= 1;
            switch (self.tree.tokenTag(self.scan)) {
                .r_paren => self.paren_depth += 1,
                .l_paren => {
                    if (self.paren_depth == 0 and self.bracket_depth == 0 and self.brace_depth == 0) {
                        const arg = self.active_arg;
                        self.active_arg = 0;
                        return .{ .lparen_tok = self.scan, .active_arg = arg };
                    }
                    if (self.paren_depth > 0) self.paren_depth -= 1;
                },
                .r_bracket => self.bracket_depth += 1,
                .l_bracket => if (self.bracket_depth > 0) {
                    self.bracket_depth -= 1;
                },
                .r_brace => self.brace_depth += 1,
                .l_brace => {
                    if (self.brace_depth == 0 and self.paren_depth == 0 and self.bracket_depth == 0) return null;
                    if (self.brace_depth > 0) self.brace_depth -= 1;
                },
                .comma => if (self.paren_depth == 0 and self.bracket_depth == 0 and self.brace_depth == 0) {
                    self.active_arg += 1;
                },
                .semicolon => if (self.paren_depth == 0 and self.bracket_depth == 0 and self.brace_depth == 0) return null,
                else => {},
            }
        }
        return null;
    }
};

/// Resolves the enclosing function call site and active argument index at `byte_offset`
/// (works on incomplete code while typing `foo(a, `).
pub fn resolveCallSiteAt(self: *Store, doc_id: DocId, byte_offset: u32) !?CallSiteInfo {
    const tree = try self.ensureAst(doc_id);
    const index = try self.ensureIndex(doc_id);
    const starts = tree.tokens.items(.start);
    var scanner = CallParenScanner.init(tree, byte_offset) orelse return null;
    while (scanner.next()) |hit| {
        const call_scope = findScopeAt(index, starts[hit.lparen_tok]);
        if (try resolveCalleeBeforeLParen(self, doc_id, call_scope, hit.lparen_tok, 0)) |callee| {
            return .{
                .callee = callee.sym,
                .active_arg = hit.active_arg,
                .is_method_call = callee.is_method_call,
                .lparen_offset = starts[hit.lparen_tok],
            };
        }
    }
    return null;
}

/// Resolves the enclosing `@builtin(...)` call and active argument index at `byte_offset`,
/// properly skipping grouped `(expr)` and inner non-builtin call parentheses.
pub fn resolveBuiltinCallSiteAt(self: *Store, doc_id: DocId, byte_offset: u32) Allocator.Error!?BuiltinCallSite {
    const tree = try self.ensureAst(doc_id);
    var scanner = CallParenScanner.init(tree, byte_offset) orelse return null;
    while (scanner.next()) |hit| {
        if (hit.lparen_tok > 0 and tree.tokenTag(hit.lparen_tok - 1) == .builtin) {
            return .{
                .name = tree.tokenSlice(hit.lparen_tok - 1),
                .active_arg = hit.active_arg,
            };
        }
    }
    return null;
}

// -----------------------------------------------------------------------------
// Bounded Comptime Evaluator & Zig 0.17 @typeInfo / std.meta Reflection
// -----------------------------------------------------------------------------

const comptime_eval = struct {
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
    pub fn eval(
        ws: *Store,
        doc_id: DocId,
        scope: ScopeIndex,
        env_id: TypeEnvId,
        node: Ast.Node.Index,
        depth: u8,
        budget: *u32,
    ) Allocator.Error!ComptimeValue {
        if (depth >= Store.max_resolve_depth or budget.* == 0) return .unknown;
        budget.* -= 1;

        const tree = try ws.ensureAst(doc_id);
        const index = try ws.ensureIndex(doc_id);
        const tag = tree.nodeTag(node);

        switch (tag) {
            .identifier => {
                const name = Store.stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(node)));
                if (env_id != .none) {
                    if (ws.lookupTypeEnv(env_id, name)) |bval| {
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

                if (Store.lookupInScopeChain(index, scope, name)) |didx| {
                    const d = index.decls[@backingInt(didx)];
                    if (d.kind == .constant) {
                        if (d.init_node.unwrap()) |init_n| {
                            const cv = try eval(ws, doc_id, d.scope, env_id, init_n, depth + 1, budget);
                            if (cv != .unknown) return cv;
                        }
                    }
                    const ty = try sema.resolveDeclTypeWithEnv(ws, doc_id, didx, env_id, depth + 1);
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

            .field_access => {
                const pair = tree.nodeData(node).node_and_token;
                const raw_field = tree.tokenSlice(pair[1]);
                if (try resolveTypeInfoFieldAccess(ws, doc_id, scope, env_id, pair[0], raw_field, depth + 1)) |ti_ty| {
                    return .{ .type_val = ti_ty };
                }
                const fname = Store.stripQuotedIdent(raw_field);
                if (try resolveStructLitRef(ws, doc_id, scope, env_id, pair[0], depth + 1)) |sl| {
                    if (try lookupStructLitField(ws, sl, fname)) |val_node| {
                        return try eval(ws, sl.doc_id, sl.scope, sl.env_id, val_node, depth + 1, budget);
                    }
                }
                const lhs_ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, pair[0], env_id, depth + 1);
                if (lhs_ty.containerTarget()) |ct| {
                    const tidx = try ws.ensureIndex(ct.doc_id);
                    if (Store.lookupMember(tidx, ct.scope, fname)) |mdecl| {
                        const md = tidx.decls[@backingInt(mdecl)];
                        if (md.kind == .container_field or md.kind == .variable) return .unknown;
                        if (md.kind == .constant or md.kind == .enum_field) {
                            if (md.init_node.unwrap()) |init_n| {
                                const cv = try eval(ws, ct.doc_id, md.scope, ct.env_id, init_n, depth + 1, budget);
                                if (cv != .unknown) return cv;
                            }
                        }
                        if (try sema.isDeclTypeOrNamespace(ws, ct.doc_id, md, depth + 1)) {
                            const mty = try sema.resolveDeclTypeWithEnv(ws, ct.doc_id, mdecl, ct.env_id, depth + 1);
                            if (mty != .unknown) return .{ .type_val = mty };
                        }
                    }
                }
                return .unknown;
            },

            .number_literal => {
                const raw = tree.tokenSlice(tree.nodeMainToken(node));
                const val = std.fmt.parseInt(i64, raw, 0) catch return .unknown;
                return .{ .int_val = val };
            },

            .grouped_expression => {
                return try eval(ws, doc_id, scope, env_id, tree.nodeData(node).node_and_token[0], depth + 1, budget);
            },

            .@"comptime" => {
                return try eval(ws, doc_id, scope, env_id, tree.nodeData(node).node, depth + 1, budget);
            },

            .bool_not => {
                const inner = try eval(ws, doc_id, scope, env_id, tree.nodeData(node).node, depth + 1, budget);
                return if (inner == .bool_val) .{ .bool_val = !inner.bool_val } else .unknown;
            },

            .negation => {
                const inner = try eval(ws, doc_id, scope, env_id, tree.nodeData(node).node, depth + 1, budget);
                if (inner == .int_val and inner.int_val != std.math.minInt(i64)) {
                    return .{ .int_val = -inner.int_val };
                }
                return .unknown;
            },

            .bool_and => {
                const pair = tree.nodeData(node).node_and_node;
                const lhs = try eval(ws, doc_id, scope, env_id, pair[0], depth + 1, budget);
                if (lhs != .bool_val) return .unknown;
                if (!lhs.bool_val) return .{ .bool_val = false };
                const rhs = try eval(ws, doc_id, scope, env_id, pair[1], depth + 1, budget);
                return if (rhs == .bool_val) rhs else .unknown;
            },

            .bool_or => {
                const pair = tree.nodeData(node).node_and_node;
                const lhs = try eval(ws, doc_id, scope, env_id, pair[0], depth + 1, budget);
                if (lhs != .bool_val) return .unknown;
                if (lhs.bool_val) return .{ .bool_val = true };
                const rhs = try eval(ws, doc_id, scope, env_id, pair[1], depth + 1, budget);
                return if (rhs == .bool_val) rhs else .unknown;
            },

            .equal_equal, .bang_equal => {
                const pair = tree.nodeData(node).node_and_node;
                const lhs = try eval(ws, doc_id, scope, env_id, pair[0], depth + 1, budget);
                const rhs = try eval(ws, doc_id, scope, env_id, pair[1], depth + 1, budget);
                if (lhs == .unknown or rhs == .unknown) return .unknown;
                const eq = comptimeValuesEqual(lhs, rhs);
                return .{ .bool_val = if (tag == .equal_equal) eq else !eq };
            },

            .less_than, .greater_than, .less_or_equal, .greater_or_equal => {
                const pair = tree.nodeData(node).node_and_node;
                const lhs = try eval(ws, doc_id, scope, env_id, pair[0], depth + 1, budget);
                const rhs = try eval(ws, doc_id, scope, env_id, pair[1], depth + 1, budget);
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
                const lhs = try eval(ws, doc_id, scope, env_id, pair[0], depth + 1, budget);
                const rhs = try eval(ws, doc_id, scope, env_id, pair[1], depth + 1, budget);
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
                const cond_val = try eval(ws, doc_id, scope, env_id, fi.ast.cond_expr, depth + 1, budget);
                switch (cond_val) {
                    .bool_val => |b| {
                        if (b) {
                            const then_scope = Store.findScopeAt(index, tree.tokenStart(tree.firstToken(fi.ast.then_expr)));
                            return try eval(ws, doc_id, then_scope, env_id, fi.ast.then_expr, depth + 1, budget);
                        } else if (fi.ast.else_expr.unwrap()) |else_n| {
                            const else_scope = Store.findScopeAt(index, tree.tokenStart(tree.firstToken(else_n)));
                            return try eval(ws, doc_id, else_scope, env_id, else_n, depth + 1, budget);
                        }
                    },
                    .null_val => {
                        if (fi.ast.else_expr.unwrap()) |else_n| {
                            const else_scope = Store.findScopeAt(index, tree.tokenStart(tree.firstToken(else_n)));
                            return try eval(ws, doc_id, else_scope, env_id, else_n, depth + 1, budget);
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
                    const cscope = Store.findScopeAt(index, tree.tokenStart(tree.firstToken(matched_case.ast.target_expr)));
                    return try eval(ws, doc_id, cscope, env_id, matched_case.ast.target_expr, depth + 1, budget);
                }
                const cond_val = try eval(ws, doc_id, scope, env_id, sw.ast.condition, depth + 1, budget);
                if (cond_val != .unknown) {
                    var else_case: ?Ast.Node.Index = null;
                    for (sw.ast.cases) |case_node| {
                        const sc = tree.fullSwitchCase(case_node) orelse continue;
                        if (sc.ast.values.len == 0) {
                            else_case = sc.ast.target_expr;
                            continue;
                        }
                        for (sc.ast.values) |v| {
                            const cv = try eval(ws, doc_id, scope, env_id, v, depth + 1, budget);
                            if (comptimeValuesEqual(cond_val, cv)) {
                                const cscope = Store.findScopeAt(index, tree.tokenStart(tree.firstToken(sc.ast.target_expr)));
                                return try eval(ws, doc_id, cscope, env_id, sc.ast.target_expr, depth + 1, budget);
                            }
                        }
                    }
                    if (else_case) |ec| {
                        const escope = Store.findScopeAt(index, tree.tokenStart(tree.firstToken(ec)));
                        return try eval(ws, doc_id, escope, env_id, ec, depth + 1, budget);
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
                            const vscope = Store.findScopeAt(index, tree.tokenStart(tree.firstToken(val_node)));
                            const cv = try eval(ws, doc_id, vscope, env_id, val_node, depth + 1, budget);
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
                const callee_ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, call.ast.fn_expr, env_id, depth + 1);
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
                            const call_env = try sema.bindGenericCallFromAst(
                                ws,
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
                                        const rscope = Store.findScopeAt(cidx, ctree.tokenStart(ctree.firstToken(rv)));
                                        const cv = try eval(ws, sym.doc_id, rscope, call_env, rv, depth + 1, budget);
                                        if (cv != .unknown) return cv;
                                    }
                                } else if (ctree.nodeTag(s) == .if_simple or ctree.nodeTag(s) == .@"if") {
                                    const fi = ctree.fullIf(s) orelse continue;
                                    const cv = try eval(ws, sym.doc_id, eval_scope, call_env, fi.ast.cond_expr, depth + 1, budget);
                                    if (cv == .bool_val) {
                                        const branch = if (cv.bool_val) fi.ast.then_expr else (fi.ast.else_expr.unwrap() orelse continue);
                                        if (ctree.nodeTag(branch) == .@"return") {
                                            if (ctree.nodeData(branch).opt_node.unwrap()) |rv| {
                                                const rscope = Store.findScopeAt(cidx, ctree.tokenStart(ctree.firstToken(rv)));
                                                const bcv = try eval(ws, sym.doc_id, rscope, call_env, rv, depth + 1, budget);
                                                if (bcv != .unknown) return bcv;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                const ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, node, env_id, depth + 1);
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
                    const ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, params[0], env_id, depth + 1);
                    return if (ty != .unknown) .{ .type_val = ty } else .unknown;
                }

                if (std.mem.eql(u8, bname, "@hasDecl") and params.len >= 2) {
                    const target_ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, params[0], env_id, depth + 1);
                    const decl_name = Store.extractStringLiteral(tree, params[1]) orelse return .unknown;
                    const ct = target_ty.containerTarget() orelse return .{ .bool_val = false };
                    const tidx = try ws.ensureIndex(ct.doc_id);
                    if (Store.lookupMember(tidx, ct.scope, decl_name)) |m_idx| {
                        const m = tidx.decls[@backingInt(m_idx)];
                        // Zig 0.17: `@hasDecl` inspects `pub` non-field declarations only.
                        const is_pub_decl = m.is_pub and m.kind != .container_field and m.kind != .enum_field;
                        return .{ .bool_val = is_pub_decl };
                    }
                    return .{ .bool_val = false };
                }

                if (std.mem.eql(u8, bname, "@hasField") and params.len >= 2) {
                    const field_name = Store.extractStringLiteral(tree, params[1]) orelse return .unknown;
                    // Anonymous struct literal passed as comptime `spec: anytype` (e.g. `Db.compiled(M, .{ .as = User })`).
                    if (try resolveStructLitRef(ws, doc_id, scope, env_id, params[0], depth + 1)) |sl| {
                        const has = (try lookupStructLitField(ws, sl, field_name)) != null;
                        return .{ .bool_val = has };
                    }
                    const target_ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, params[0], env_id, depth + 1);
                    const ct = target_ty.containerTarget() orelse return .{ .bool_val = false };
                    const tidx = try ws.ensureIndex(ct.doc_id);
                    if (Store.lookupMember(tidx, ct.scope, field_name)) |m_idx| {
                        const m = tidx.decls[@backingInt(m_idx)];
                        const is_field = m.kind == .container_field or m.kind == .enum_field;
                        return .{ .bool_val = is_field };
                    }
                    return .{ .bool_val = false };
                }

                if (std.mem.eql(u8, bname, "@divCeil") and params.len >= 2) {
                    const a = try eval(ws, doc_id, scope, env_id, params[0], depth + 1, budget);
                    const b = try eval(ws, doc_id, scope, env_id, params[1], depth + 1, budget);
                    if (a == .int_val and b == .int_val and b.int_val > 0) {
                        const q = std.math.divCeil(i64, a.int_val, b.int_val) catch return .unknown;
                        return .{ .int_val = q };
                    }
                    return .unknown;
                }
                return .unknown;
            },

            else => {
                const ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, node, env_id, depth + 1);
                if (ty != .unknown) return .{ .type_val = ty };
                return .unknown;
            },
        }
    }

    /// Resolves an expression (`spec`, `@TypeOf(spec)`, `const SpecT = @TypeOf(spec)`) to an
    /// anonymous struct literal reference bound in `TypeEnv` or declared in scope.
    pub fn resolveStructLitRef(
        ws: *Store,
        doc_id: DocId,
        scope: ScopeIndex,
        env_id: TypeEnvId,
        node: Ast.Node.Index,
        depth: u8,
    ) Allocator.Error!?StructLiteralRef {
        if (depth >= Store.max_resolve_depth) return null;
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
                const name = Store.stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(node)));
                if (env_id != .none) {
                    if (ws.lookupTypeEnv(env_id, name)) |bval| {
                        if (bval == .struct_lit) return bval.struct_lit;
                    }
                }
                if (Store.lookupInScopeChain(index, scope, name)) |didx| {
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
        ws: *Store,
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
            const fname = Store.stripQuotedIdent(tree.tokenSlice(name_tok));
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

    /// Classifies a `ResolvedType` into its Zig `std.lang.Type` active tag name.
    pub fn classifyTypeInfoTag(ws: *Store, ty: ResolvedType) Allocator.Error!?[]const u8 {
        return switch (ty) {
            .unknown => null,
            .function => "fn",
            .field_enum_of, .decl_enum_of => "enum",
            .modified => |m| if (m.mods_len == 0) null else switch (m.top()) {
                .error_union => "error_union",
                .optional => "optional",
                .ptr => "pointer",
                .array => "array",
            },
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
                if (std.mem.findScalar(u8, p, '!') != null) break :blk "error_union";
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
        ws: *Store,
        doc_id: DocId,
        scope: ScopeIndex,
        env_id: TypeEnvId,
        sw: Ast.full.Switch,
        depth: u8,
    ) Allocator.Error!?Ast.full.SwitchCase {
        if (depth >= Store.max_resolve_depth) return null;
        const tree = try ws.ensureAst(doc_id);
        const arg_node = extractTypeInfoArg(tree, sw.ast.condition) orelse return null;
        const arg_ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, arg_node, env_id, depth + 1);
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
                    const vtag = Store.stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(v)));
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
        if (!std.mem.eql(u8, Store.stripQuotedIdent(tree.tokenSlice(outer[1])), "return_type")) return false;
        if (tree.nodeTag(outer[0]) != .field_access) return false;
        const inner = tree.nodeData(outer[0]).node_and_token;
        if (!std.mem.eql(u8, Store.stripQuotedIdent(tree.tokenSlice(inner[1])), "fn")) return false;
        return extractTypeInfoArg(tree, inner[0]) != null;
    }

    /// Resolves the declared return type of `sym` (preserving inferred `!T` error unions!).
    fn resolveFnDeclaredReturnType(ws: *Store, sym: SymbolRef, depth: u8) Allocator.Error!ResolvedType {
        if (depth >= Store.max_resolve_depth) return .unknown;
        const ftree = try ws.ensureAst(sym.doc_id);
        const fidx = try ws.ensureIndex(sym.doc_id);
        const fdecl = fidx.decls[@backingInt(sym.decl_index)];
        if (fdecl.kind != .function) return .unknown;
        const ret_node = fdecl.type_node.unwrap() orelse return .unknown;
        const eval_scope = fdecl.body_scope.unwrap() orelse fdecl.scope;

        const ret_ty = try sema.resolveExprTypeWithEnv(ws, sym.doc_id, eval_scope, ret_node, sym.env_id, depth + 1);
        const ret_first = ftree.firstToken(ret_node);
        const is_inferred_eu = ret_first > 0 and ftree.tokenTag(ret_first - 1) == .bang;
        if (!is_inferred_eu) return ret_ty;

        return switch (ret_ty) {
            .container, .modified => ret_ty.wrapErrorUnion(),
            .primitive => |p| blk: {
                if (std.mem.findScalar(u8, p, '!') != null) break :blk ret_ty;
                // Slice exact `!RetType` directly out of `ftree.source` (zero allocation!).
                const bang_start = ftree.tokenStart(ret_first - 1);
                const last_tok = ftree.lastToken(ret_node);
                const ret_end = ftree.tokenStart(last_tok) + @as(u32, @intCast(ftree.tokenSlice(last_tok).len));
                if (ret_end > bang_start and ret_end <= ftree.source.len and ret_end - bang_start <= 64) {
                    const raw = std.mem.trim(u8, ftree.source[bang_start..ret_end], " \t\r\n");
                    if (std.mem.findScalar(u8, raw, '\n') == null) {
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
        ws: *Store,
        doc_id: DocId,
        scope: ScopeIndex,
        env_id: TypeEnvId,
        lhs_node: Ast.Node.Index,
        prop_raw: []const u8,
        depth: u8,
    ) Allocator.Error!?ResolvedType {
        if (depth >= Store.max_resolve_depth) return null;
        const tree = try ws.ensureAst(doc_id);
        if (tree.nodeTag(lhs_node) != .field_access) return null;

        const inner_pair = tree.nodeData(lhs_node).node_and_token;
        const target_expr = extractTypeInfoArg(tree, inner_pair[0]) orelse return null;

        const variant = Store.stripQuotedIdent(tree.tokenSlice(inner_pair[1]));
        const prop = Store.stripQuotedIdent(prop_raw);

        // `@typeInfo(Fn).@"fn".return_type` (unlocks `zio.spawnBlocking` and `db.Session.transact`).
        if (std.mem.eql(u8, variant, "fn") and std.mem.eql(u8, prop, "return_type")) {
            const fn_ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, target_expr, env_id, depth + 1);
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
                const c = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, pt.ast.child_type, env_id, depth + 1);
                if (c != .unknown) return c;
            }
            const ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, target_expr, env_id, depth + 1);
            const dr = ty.deref();
            if (dr != .unknown) return dr;
            const el = ty.elemType();
            if (el != .unknown) return el;
            return null;
        }
        if (std.mem.eql(u8, variant, "array") and std.mem.eql(u8, prop, "child")) {
            if (tree.fullArrayType(target_expr)) |at| {
                const c = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, at.ast.elem_type, env_id, depth + 1);
                if (c != .unknown) return c;
            }
            const ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, target_expr, env_id, depth + 1);
            const el = ty.elemType();
            return if (el != .unknown) el else null;
        }
        if (std.mem.eql(u8, variant, "optional") and std.mem.eql(u8, prop, "child")) {
            if (ttag == .optional_type) {
                const c = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, tree.nodeData(target_expr).node, env_id, depth + 1);
                if (c != .unknown) return c;
            }
            const ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, target_expr, env_id, depth + 1);
            const un = ty.unwrapOptional();
            return if (!un.eql(ty)) un else null;
        }
        if (std.mem.eql(u8, variant, "error_union") and std.mem.eql(u8, prop, "payload")) {
            if (ttag == .error_union) {
                const c = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, tree.nodeData(target_expr).node_and_node[1], env_id, depth + 1);
                if (c != .unknown) return c;
            }
            const ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, target_expr, env_id, depth + 1);
            const un = ty.unwrapErrorUnion();
            return if (!un.eql(ty)) un else null;
        }
        if (std.mem.eql(u8, variant, "enum") and std.mem.eql(u8, prop, "tag_type")) {
            const ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, target_expr, env_id, depth + 1);
            if (ty.containerTarget()) |ct| {
                const bt = try sema.resolveContainerBackingInt(ws, ct, depth + 1);
                if (bt != .unknown) return bt;
            }
            return null;
        }
        if (std.mem.eql(u8, variant, "union") and std.mem.eql(u8, prop, "tag_type")) {
            const ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, target_expr, env_id, depth + 1);
            if (ty.containerTarget()) |ct| {
                return try resolveExplicitUnionTagType(ws, ct, depth);
            }
            return null;
        }
        return null;
    }

    fn resolveExplicitUnionTagType(ws: *Store, ct: ContainerTarget, depth: u8) Allocator.Error!?ResolvedType {
        const tidx = try ws.ensureIndex(ct.doc_id);
        const sc = tidx.scopes[@backingInt(ct.scope)];
        if (sc.kind != .container_union) return null;
        const ttree = try ws.ensureAst(ct.doc_id);
        const cnode = sc.node.unwrap() orelse return null;
        var cbuf: [2]Ast.Node.Index = undefined;
        const cd = ttree.fullContainerDecl(&cbuf, cnode) orelse return null;
        const tag_node = cd.ast.arg.unwrap() orelse return null;
        const pscope = sc.parent.unwrap() orelse .root;
        const tag_ty = try sema.resolveExprTypeWithEnv(ws, ct.doc_id, pscope, tag_node, ct.env_id, depth + 1);
        return if (tag_ty != .unknown) tag_ty else null;
    }

    /// Resolves payload field accesses inside `switch (@typeInfo(T))`:
    /// e.g. `.error_union => |eu| eu.payload`, `.optional => |opt| opt.child`, `.pointer => |ptr| ptr.child`.
    pub fn resolveTypeInfoSwitchCaptureField(
        ws: *Store,
        doc_id: DocId,
        scope: ScopeIndex,
        env_id: TypeEnvId,
        lhs_node: Ast.Node.Index,
        prop_raw: []const u8,
        depth: u8,
    ) Allocator.Error!?ResolvedType {
        if (depth >= Store.max_resolve_depth) return null;
        const tree = try ws.ensureAst(doc_id);
        const index = try ws.ensureIndex(doc_id);
        if (tree.nodeTag(lhs_node) != .identifier) return null;
        const name = Store.stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(lhs_node)));
        const didx = Store.lookupInScopeChain(index, scope, name) orelse return null;
        const decl = index.decls[@backingInt(didx)];
        if (decl.kind != .capture) return null;
        if (decl.capture_kind != .switch_payload and decl.capture_kind != .switch_payload_ptr) return null;
        const cond_node = decl.init_node.unwrap() orelse return null;
        const target_expr = extractTypeInfoArg(tree, cond_node) orelse return null;

        const parent_scope = index.scopes[@backingInt(decl.scope)].parent.unwrap() orelse decl.scope;
        const target_ty = try sema.resolveExprTypeWithEnv(ws, doc_id, parent_scope, target_expr, env_id, depth + 1);
        if (target_ty == .unknown) return null;

        const prop = Store.stripQuotedIdent(prop_raw);
        if (std.mem.eql(u8, prop, "payload")) {
            const un = target_ty.unwrapErrorUnion();
            return if (un != .unknown) un else null;
        }
        if (std.mem.eql(u8, prop, "child")) {
            const un_opt = target_ty.unwrapOptional();
            if (!un_opt.eql(target_ty)) return un_opt;
            const dr = target_ty.deref();
            if (dr != .unknown) return dr;
            const el = target_ty.elemType();
            if (el != .unknown) return el;
        }
        return null;
    }

    /// Fixed-pattern Zig 0.17 SoA `@typeInfo(T).@"struct".field_types[i]` / `.@"union".field_types[i]` unwrapping.
    pub fn resolveTypeInfoFieldTypesIndex(
        ws: *Store,
        doc_id: DocId,
        scope: ScopeIndex,
        env_id: TypeEnvId,
        lhs_node: Ast.Node.Index,
        index_node: Ast.Node.Index,
        depth: u8,
    ) Allocator.Error!?ResolvedType {
        if (depth >= Store.max_resolve_depth) return null;
        const tree = try ws.ensureAst(doc_id);
        if (tree.nodeTag(lhs_node) != .field_access) return null;

        const outer_pair = tree.nodeData(lhs_node).node_and_token;
        if (!std.mem.eql(u8, Store.stripQuotedIdent(tree.tokenSlice(outer_pair[1])), "field_types")) return null;
        if (tree.nodeTag(outer_pair[0]) != .field_access) return null;

        const mid_pair = tree.nodeData(outer_pair[0]).node_and_token;
        const variant = Store.stripQuotedIdent(tree.tokenSlice(mid_pair[1]));
        if (!std.mem.eql(u8, variant, "struct") and !std.mem.eql(u8, variant, "union")) return null;

        const target_expr = extractTypeInfoArg(tree, mid_pair[0]) orelse return null;

        var budget: u32 = 32;
        const idx_val = try eval(ws, doc_id, scope, env_id, index_node, depth + 1, &budget);
        if (idx_val != .int_val or idx_val.int_val < 0) return null;
        const field_idx: usize = @intCast(idx_val.int_val);

        const target_ty = try sema.resolveExprTypeWithEnv(ws, doc_id, scope, target_expr, env_id, depth + 1);
        const ct = target_ty.containerTarget() orelse return null;
        const tidx = try ws.ensureIndex(ct.doc_id);
        const sc = tidx.scopes[@backingInt(ct.scope)];
        var seen: usize = 0;
        for (tidx.decls[sc.decls_start..][0..sc.decls_len], 0..) |d, off| {
            if (d.kind != .container_field) continue;
            if (seen == field_idx) {
                const didx: DeclIndex = @fromBackingInt(sc.decls_start + @as(u32, @intCast(off)));
                const fty = try sema.resolveDeclTypeWithEnv(ws, ct.doc_id, didx, ct.env_id, depth + 1);
                return if (fty != .unknown) fty else null;
            }
            seen += 1;
        }
        return null;
    }

    /// Handles Zig 0.17 `std.meta` reflection helpers (`Child`, `Elem`, `Tag`, `BackingInt`,
    /// `FieldEnum`, `DeclEnum`) from an AST call argument.
    pub fn resolveStdMetaCall(
        ws: *Store,
        caller_doc: DocId,
        caller_scope: ScopeIndex,
        caller_env: TypeEnvId,
        callee: SymbolRef,
        arg_node: Ast.Node.Index,
        depth: u8,
    ) Allocator.Error!ResolvedType {
        if (depth >= Store.max_resolve_depth) return .unknown;
        if (!(try isStdMetaScope(ws, callee))) return .unknown;
        const callee_idx = try ws.ensureIndex(callee.doc_id);
        const callee_name = callee_idx.decls[@backingInt(callee.decl_index)].name;
        const arg_ty = try sema.resolveExprTypeWithEnv(ws, caller_doc, caller_scope, arg_node, caller_env, depth + 1);
        return try applyStdMetaHelper(ws, callee_name, arg_ty, depth);
    }

    /// Token-based counterpart of `resolveStdMetaCall` for type annotations & dot-chains.
    pub fn resolveStdMetaCallTokens(
        ws: *Store,
        caller_doc: DocId,
        caller_scope: ScopeIndex,
        caller_env: TypeEnvId,
        callee: SymbolRef,
        arg0: TokenRange,
        depth: u8,
    ) Allocator.Error!ResolvedType {
        if (depth >= Store.max_resolve_depth) return .unknown;
        if (!(try isStdMetaScope(ws, callee))) return .unknown;
        const callee_idx = try ws.ensureIndex(callee.doc_id);
        const callee_name = callee_idx.decls[@backingInt(callee.decl_index)].name;
        const arg_ty = try sema.resolveArgTokenRange(ws, caller_doc, caller_scope, caller_env, arg0.start, arg0.end, depth + 1);
        return try applyStdMetaHelper(ws, callee_name, arg_ty, depth);
    }

    fn applyStdMetaHelper(
        ws: *Store,
        callee_name: []const u8,
        arg_ty: ResolvedType,
        depth: u8,
    ) Allocator.Error!ResolvedType {
        if (std.mem.eql(u8, callee_name, "FieldEnum")) {
            if (arg_ty.containerTarget()) |ct| {
                const cname = (if (arg_ty.baseContainer()) |bc| bc.name else null) orelse ws.containerName(ct.doc_id, ct.scope);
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
                const cname = (if (arg_ty.baseContainer()) |bc| bc.name else null) orelse ws.containerName(ct.doc_id, ct.scope);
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
            const el = arg_ty.elemType();
            if (el != .unknown) return el;
            const dr = arg_ty.deref();
            if (dr != .unknown) return dr;
            const un = arg_ty.unwrapPayload();
            if (!un.eql(arg_ty)) return un;
            return .unknown;
        }

        if (std.mem.eql(u8, callee_name, "BackingInt")) {
            if (arg_ty.containerTarget()) |ct| {
                return try sema.resolveContainerBackingInt(ws, ct, depth + 1);
            }
            return .unknown;
        }

        if (std.mem.eql(u8, callee_name, "Tag")) {
            if (arg_ty.containerTarget()) |ct| {
                if (try resolveExplicitUnionTagType(ws, ct, depth)) |tag_ty| return tag_ty;
                const tidx = try ws.ensureIndex(ct.doc_id);
                if (tidx.scopes[@backingInt(ct.scope)].kind == .container_union) return arg_ty;
            }
            return .unknown;
        }

        return .unknown;
    }

    /// Returns true if `sym` lives in `std/meta.zig` or an enclosing `meta` container namespace,
    /// preventing `Child`/`Elem`/`Tag`/`FieldEnum`/`DeclEnum` helpers from hijacking unrelated user functions.
    fn isStdMetaScope(ws: *Store, sym: SymbolRef) Allocator.Error!bool {
        const path = ws.getDoc(sym.doc_id).path;
        if (std.mem.endsWith(u8, path, "meta.zig")) return true;
        const idx = try ws.ensureIndex(sym.doc_id);
        const decl = idx.decls[@backingInt(sym.decl_index)];
        var cur: ?ScopeIndex = decl.scope;
        while (cur) |sidx| {
            if (Store.findDeclOwningScope(idx, sidx)) |owner_idx| {
                if (std.mem.eql(u8, idx.decls[@backingInt(owner_idx)].name, "meta")) {
                    return true;
                }
            }
            cur = idx.scopes[@backingInt(sidx)].parent.unwrap();
        }
        return false;
    }

    pub fn isStdMetaSpecialHelper(ws: *Store, sym: SymbolRef) Allocator.Error!bool {
        if (!(try isStdMetaScope(ws, sym))) return false;
        const idx = try ws.ensureIndex(sym.doc_id);
        const name = idx.decls[@backingInt(sym.decl_index)].name;
        return std.mem.eql(u8, name, "FieldEnum") or std.mem.eql(u8, name, "DeclEnum");
    }

    /// Resolves `std.MultiArrayList(Elem).items(.field_name)` and `.slice().items(.field_name)`
    /// to a slice of `@FieldType(Elem, "field_name")`, guarded strictly to `MultiArrayList`
    /// containers and preserving optionality for `?Child` fields.
    pub fn resolveMultiArrayListItems(
        ws: *Store,
        callee: SymbolRef,
        field_name: []const u8,
        depth: u8,
    ) Allocator.Error!?ResolvedType {
        if (depth >= Store.max_resolve_depth or callee.env_id == .none) return null;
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
                if (Store.findDeclOwningScope(callee_idx, sidx)) |owner_idx| {
                    if (std.mem.find(u8, callee_idx.decls[@backingInt(owner_idx)].name, "MultiArrayList") != null) {
                        in_mal_scope = true;
                        break;
                    }
                }
                cur = callee_idx.scopes[@backingInt(sidx)].parent.unwrap();
            }
        }
        if (!in_mal_scope) return null;

        const elem_ty: ResolvedType = blk: {
            if (ws.lookupTypeEnv(callee.env_id, "T")) |bv| {
                if (bv == .type_val) break :blk bv.type_val;
            }
            if (ws.firstBoundContainerInEnv(callee.env_id)) |cty| break :blk cty;
            return null;
        };
        const elem_ct = elem_ty.containerTarget() orelse return null;
        const elem_idx = try ws.ensureIndex(elem_ct.doc_id);
        const field_decl = Store.lookupMember(elem_idx, elem_ct.scope, field_name) orelse return null;
        const fty = try sema.resolveDeclTypeWithEnv(ws, elem_ct.doc_id, field_decl, elem_ct.env_id, depth + 1);
        return switch (fty) {
            .container, .modified => fty.wrapSlice(false),
            .primitive => |p| if (Store.wrapPrimitiveSlice(p, false)) |s| .{ .primitive = s } else fty.wrapSlice(false),
            else => null,
        };
    }
};

test "sema: classifyDotReceiver distinguishes value vs type receivers" {
    const gpa = std.testing.allocator;
    var store = Store.init(gpa, null);
    defer store.deinit();

    const src =
        \\pub const Point = struct {
        \\    x: i32,
        \\    pub fn init(v: i32) Point { return .{ .x = v }; }
        \\    pub fn getX(self: Point) i32 { return self.x; }
        \\};
        \\pub fn use(p: Point) void {
        \\    _ = Point.init(1);
        \\    _ = p.getX();
        \\}
    ;
    const id = try store.openDocument("file:///tmp/sema_dot.zig", 1, src);
    const tree = try store.ensureAst(id);
    _ = try store.ensureIndex(id);

    const type_dot_off: u32 = @intCast(std.mem.find(u8, src, "Point.init").? + "Point".len);
    const type_dot_tok = Store.findTokenAtOffset(tree, type_dot_off).?;
    const type_info = try classifyDotReceiver(&store, id, type_dot_tok);
    try std.testing.expectEqual(Store.DotReceiverKind.namespace_or_type, type_info.kind);
    try std.testing.expect(type_info.target != null);

    const val_dot_off: u32 = @intCast(std.mem.find(u8, src, "p.getX").? + 1);
    const val_dot_tok = Store.findTokenAtOffset(tree, val_dot_off).?;
    const val_info = try classifyDotReceiver(&store, id, val_dot_tok);
    try std.testing.expectEqual(Store.DotReceiverKind.value, val_info.kind);
    try std.testing.expect(val_info.target != null);
}

test "sema: resolveBuiltinCallSiteAt tracks active argument across grouped expressions and returns null outside builtins" {
    const gpa = std.testing.allocator;
    var store = Store.init(gpa, null);
    defer store.deinit();

    const src =
        \\fn helper(a: u32, b: u32) u32 { return a + b; }
        \\pub fn use() void {
        \\    const x = @as(u32, (1 + 2));
        \\    const y = helper(10, 20);
        \\    _ = .{ x, y };
        \\}
    ;
    const id = try store.openDocument("file:///tmp/sema_builtin.zig", 1, src);
    _ = try store.ensureIndex(id);

    // Inside first arg of `@as(u32, ...)`: name == "@as", active_arg == 0
    const arg0_off: u32 = @intCast(std.mem.find(u8, src, "u32, (1").?);
    const cs0 = (try resolveBuiltinCallSiteAt(&store, id, arg0_off)).?;
    try std.testing.expectEqualStrings("@as", cs0.name);
    try std.testing.expectEqual(@as(u32, 0), cs0.active_arg);

    // Inside grouped `(1 + 2)` in second arg: scans outward to `@as` with active_arg == 1
    const grouped_off: u32 = @intCast(std.mem.find(u8, src, "1 + 2").?);
    const cs1 = (try resolveBuiltinCallSiteAt(&store, id, grouped_off)).?;
    try std.testing.expectEqualStrings("@as", cs1.name);
    try std.testing.expectEqual(@as(u32, 1), cs1.active_arg);

    // Standalone non-builtin call `helper(10, 20)` returns null
    const regular_off: u32 = @intCast(std.mem.find(u8, src, "10, 20").?);
    try std.testing.expect((try resolveBuiltinCallSiteAt(&store, id, regular_off)) == null);
}

test "sema: comptime_eval division-by-zero, overflow guards, arithmetic, booleans, null, and enum values" {
    const gpa = std.testing.allocator;
    var store = Store.init(gpa, null);
    defer store.deinit();

    const src =
        \\pub const div_zero = 10 / 0;
        \\pub const overflow_add = 9223372036854775807 + 1;
        \\pub const arith_ok = -(3 + 4) * 2;
        \\pub const from_runtime = unknown_ident + 1;
        \\pub const is_valid = (1024 * 64) > 1000 and @divCeil(5, 3) == 2;
        \\pub const maybe_none = null;
        \\pub const Status = enum(u8) { ok = 0, failed = 7 };
    ;
    const id = try store.openDocument("file:///tmp/sema_ct.zig", 1, src);
    const idx = try store.ensureIndex(id);

    try std.testing.expectEqual(@as(?Store.BindingValue, null), try evalDeclComptimeValue(&store, id, Store.lookupMember(idx, .root, "div_zero").?));
    try std.testing.expectEqual(@as(?Store.BindingValue, null), try evalDeclComptimeValue(&store, id, Store.lookupMember(idx, .root, "overflow_add").?));
    try std.testing.expectEqual(@as(i64, -14), (try evalDeclComptimeValue(&store, id, Store.lookupMember(idx, .root, "arith_ok").?)).?.int_val);
    try std.testing.expectEqual(@as(?Store.BindingValue, null), try evalDeclComptimeValue(&store, id, Store.lookupMember(idx, .root, "from_runtime").?));
    try std.testing.expect((try evalDeclComptimeValue(&store, id, Store.lookupMember(idx, .root, "is_valid").?)).?.bool_val);
    try std.testing.expect((try evalDeclComptimeValue(&store, id, Store.lookupMember(idx, .root, "maybe_none").?)).? == .null_val);
    const st_scope = idx.decls[@backingInt(Store.lookupMember(idx, .root, "Status").?)].body_scope.unwrap().?;
    try std.testing.expectEqual(@as(i64, 7), (try evalDeclComptimeValue(&store, id, Store.lookupMember(idx, st_scope, "failed").?)).?.int_val);
}

test "sema: cyclic call/decl termination and std_expr_cache TypeEnvId safety across edits" {
    const gpa = std.testing.allocator;

    // 1. Cyclic call receiver (`const x = x.f();`) and cyclic decls (`a = b; b = a;`) terminate cleanly.
    {
        var store = Store.init(gpa, null);
        defer store.deinit();
        const cyc_src = "pub fn demo() void { const x = x.f(); const a = b; const b = a; _ = .{ x, a, b }; }\n";
        const id = try store.openDocument("file:///tmp/sema_cycle.zig", 1, cyc_src);
        const idx = try store.ensureIndex(id);
        for (idx.decls, 0..) |_, di| {
            _ = try resolveDeclType(&store, id, @fromBackingInt(@as(u32, @intCast(di))), 0);
        }
    }

    // 2. `std_expr_cache` never stores revision-scoped TypeEnvIds across user edits, and clears on stdlib edit.
    {
        var store = Store.init(gpa, null);
        defer store.deinit();
        try store.setStdDir("/fake/std");
        const std_src =
            \\pub const Plain = struct { n: u32 };
            \\pub const PlainAlias = Plain;
            \\pub fn Box(comptime T: type) type { return struct { value: T }; }
            \\pub const IntBox = Box(u32);
        ;
        const std_id = try store.openDocument("file:///fake/std/box.zig", 1, std_src);
        _ = try store.openDocument("file:///tmp/user.zig", 1, "pub const a = 1;\n");
        const std_idx = try store.ensureIndex(std_id);
        try std.testing.expect((try resolveDeclType(&store, std_id, Store.lookupMember(std_idx, .root, "PlainAlias").?, 0)) == .container);

        const alias_decl = Store.lookupMember(std_idx, .root, "IntBox").?;
        const ty1 = try resolveDeclType(&store, std_id, alias_decl, 0);
        try std.testing.expect(ty1 == .container and ty1.container.env_id != .none);
        try std.testing.expect(store.std_expr_cache.count() > 0);
        var std_it = store.std_expr_cache.valueIterator();
        while (std_it.next()) |val| {
            try std.testing.expect(!val.hasTypeEnv());
        }

        _ = try store.applyChanges("file:///tmp/user.zig", 2, &.{.{ .text = "pub const a = 2;\n" }});
        const ty2 = try resolveDeclType(&store, std_id, alias_decl, 0);
        try std.testing.expect(ty2 == .container);
        try std.testing.expect(store.lookupTypeEnvBinding(ty2.container.env_id, "T") != null);

        _ = try store.applyChanges("file:///fake/std/box.zig", 2, &.{.{ .text = "pub const Plain = struct { n: u64 };\n" }});
        try std.testing.expectEqual(@as(usize, 0), store.std_expr_cache.count());
    }
}

test "sema: orphan AST local recovery, 4-deep ModifiedType, sub-slice, destructuring, and @backingInt" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Orphan local & parameter recovery inside incomplete function with unclosed call `helper(local_u.`
    {
        var store = Store.init(gpa, null);
        defer store.deinit();
        const incomplete_src =
            \\pub const User = struct { id: u64, name: []const u8 };
            \\pub fn helper(x: anytype) void { _ = x; }
            \\pub fn editMe(param_u: User) void {
            \\    const local_u = param_u;
            \\    helper(local_u.
        ;
        const doc_id = try store.openDocument("file:///tmp/sema_orphan.zig", 1, incomplete_src);
        const tree = try store.ensureAst(doc_id);
        try std.testing.expect(tree.errors.len > 0);
        const idx = try store.ensureIndex(doc_id);
        const dot_off: u32 = @intCast(std.mem.findLast(u8, incomplete_src, ".").?);
        const dot_tok = Store.findTokenAtOffset(tree, dot_off).?;
        const target = (try resolveDotChainBeforeToken(&store, doc_id, Store.findScopeAt(idx, dot_off), dot_tok)).?;
        const user_decl_idx = Store.lookupMember(idx, target.scope, "name").?;
        try std.testing.expectEqualStrings("name", idx.decls[@backingInt(user_decl_idx)].name);
    }

    // 2. `[*c]User`, sub-slice vs elem, tuple destructuring, generic `?T`/`!T`, `&x`, `|*u_ptr|`, `@backingInt`.
    {
        var store = Store.init(gpa, null);
        defer store.deinit();
        const src =
            \\pub const User = extern struct { id: u64, flags: u32 };
            \\pub const SmallTag = enum { zero, one, two };
            \\pub const Tagged = union(SmallTag) { zero: void, one: u32, two: u64 };
            \\pub const PairTuple = struct { User, u32 };
            \\pub fn GenericOpt(comptime T: type) ?T { return null; }
            \\pub fn GenericErr(comptime T: type) error{Boom}!T { return error.Boom; }
            \\pub fn probe(c_ptr: [*c]User, users: []const User, pair: PairTuple) void {
            \\    const sub = users[1..3];
            \\    const elem = users[1..3][0];
            \\    const first_u, const second_n = pair;
            \\    const opt_n = GenericOpt(u32);
            \\    const err_n = GenericErr(u32);
            \\    const addr_n = &second_n;
            \\    const backing_e: @backingInt(SmallTag) = 0;
            \\    const backing_u: @backingInt(Tagged) = 1;
            \\    for (users) |*u_ptr| { _ = u_ptr.id; }
            \\    _ = .{ c_ptr, sub, elem, first_u, addr_n, opt_n, err_n, backing_e, backing_u };
            \\}
        ;
        const doc_id = try store.openDocument("file:///tmp/sema_mod4.zig", 1, src);
        const idx = try store.ensureIndex(doc_id);
        const findDecl = struct {
            fn call(d_idx: *const Store.DocumentIndex, name: []const u8) DeclIndex {
                for (d_idx.decls, 0..) |d, i| {
                    if (std.mem.eql(u8, d.name, name)) return @fromBackingInt(@as(u32, @intCast(i)));
                }
                unreachable;
            }
        }.call;

        const c_ptr_ty = try resolveDeclType(&store, doc_id, findDecl(idx, "c_ptr"), 0);
        try std.testing.expect(c_ptr_ty.containerTarget() != null);
        try std.testing.expectEqualStrings("[*c]User", c_ptr_ty.formatBrief(arena).?);
        try std.testing.expectEqualStrings("[]const User", (try resolveDeclType(&store, doc_id, findDecl(idx, "sub"), 0)).formatBrief(arena).?);
        try std.testing.expectEqualStrings("User", (try resolveDeclType(&store, doc_id, findDecl(idx, "elem"), 0)).formatBrief(arena).?);
        try std.testing.expectEqualStrings("User", (try resolveDeclType(&store, doc_id, findDecl(idx, "first_u"), 0)).formatBrief(arena).?);
        try std.testing.expectEqualStrings("u32", (try resolveDeclType(&store, doc_id, findDecl(idx, "second_n"), 0)).formatBrief(arena).?);
        try std.testing.expectEqualStrings("?u32", (try resolveDeclType(&store, doc_id, findDecl(idx, "opt_n"), 0)).formatBrief(arena).?);
        try std.testing.expectEqualStrings("!u32", (try resolveDeclType(&store, doc_id, findDecl(idx, "err_n"), 0)).formatBrief(arena).?);
        try std.testing.expectEqualStrings("*u32", (try resolveDeclType(&store, doc_id, findDecl(idx, "addr_n"), 0)).formatBrief(arena).?);
        try std.testing.expectEqualStrings("*const User", (try resolveDeclType(&store, doc_id, findDecl(idx, "u_ptr"), 0)).formatBrief(arena).?);
        try std.testing.expectEqualStrings("u2", (try resolveDeclType(&store, doc_id, findDecl(idx, "backing_e"), 0)).formatBrief(arena).?);
        try std.testing.expectEqualStrings("u2", (try resolveDeclType(&store, doc_id, findDecl(idx, "backing_u"), 0)).formatBrief(arena).?);
    }
}

test "sema: fn-ptr field vs method call site, generic TypeEnv signature, and expected enum across orelse/catch/break/@fromBackingInt" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Struct function-pointer field call vs container method call + generic TypeEnv substitution.
    {
        var store = Store.init(gpa, null);
        defer store.deinit();
        const src =
            \\pub const User = struct { id: u64 };
            \\pub const VTable = struct { alloc: *const fn (ctx: *anyopaque, n: usize) ?[*]u8 };
            \\pub fn Box(comptime T: type) type {
            \\    return struct {
            \\        pub fn push(self: *@This(), item: T) void { _ = .{ self, item }; }
            \\    };
            \\}
            \\pub fn testCalls(vt: VTable, p: *anyopaque, b: *Box(User), u: User) void {
            \\    _ = vt.alloc(p, 64);
            \\    b.push(u);
            \\}
        ;
        const doc_id = try store.openDocument("file:///tmp/sema_fnptr.zig", 1, src);
        _ = try store.ensureIndex(doc_id);

        const fp_cs = (try resolveCallSiteAt(&store, doc_id, @intCast(std.mem.find(u8, src, "64);").?))).?;
        try std.testing.expect(!fp_cs.is_method_call);
        try std.testing.expectEqual(@as(u32, 1), fp_cs.active_arg);

        const m_cs = (try resolveCallSiteAt(&store, doc_id, @intCast(std.mem.find(u8, src, "u);").?))).?;
        try std.testing.expect(m_cs.is_method_call);
        try std.testing.expectEqual(@as(u32, 0), m_cs.active_arg);
        const sig_info = (try getFnSignatureInfo(&store, arena, m_cs.callee, m_cs.is_method_call)).?;
        try std.testing.expectEqual(@as(usize, 2), sig_info.params.len);
        try std.testing.expectEqualStrings("item", sig_info.params[1].name.?);
        try std.testing.expectEqualStrings("User", sig_info.params[1].type_text);
    }

    // 2. Contextual expected enum target across `orelse`, `catch`, `break :blk`, and `@fromBackingInt`.
    {
        var store = Store.init(gpa, null);
        defer store.deinit();
        const src =
            \\pub const Mode = enum(u8) { fast, safe };
            \\pub fn check(opt_m: ?Mode, err_m: error{Bad}!Mode) Mode {
            \\    const m1 = opt_m orelse .fast;
            \\    const m2 = err_m catch |err| blk: { _ = err; break :blk .safe; };
            \\    const m3: Mode = @fromBackingInt(0);
            \\    _ = .{ m1, m2 };
            \\    return m3;
            \\}
        ;
        const doc_id = try store.openDocument("file:///tmp/sema_exp_enum.zig", 1, src);
        const idx = try store.ensureIndex(doc_id);

        const t1 = (try resolveExpectedEnumTarget(&store, doc_id, @intCast(std.mem.find(u8, src, ".fast").?))).?;
        try std.testing.expect(Store.lookupMember(idx, t1.scope, "fast") != null);

        const t2 = (try resolveExpectedEnumTarget(&store, doc_id, @intCast(std.mem.find(u8, src, ".safe").?))).?;
        try std.testing.expectEqual(t1.scope, t2.scope);

        var find_m3: ?DeclIndex = null;
        for (idx.decls, 0..) |d, i| {
            if (std.mem.eql(u8, d.name, "m3")) find_m3 = @fromBackingInt(@as(u32, @intCast(i)));
        }
        try std.testing.expectEqualStrings("Mode", (try resolveDeclType(&store, doc_id, find_m3.?, 0)).formatBrief(arena).?);
    }
}

test "sema: fn.return_type, spec.as projection, switch(@typeInfo), zeroInit scope guard, and MAL guard" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var store = Store.init(gpa, null);
    defer store.deinit();

    const src =
        \\pub const User = struct { id: u64, name: []const u8 };
        \\pub const UserRecord = struct { id: u64, name: []const u8, secret: []const u8 };
        \\pub const RichState = struct {
        \\    pub const Locals = struct { trace_id: u64 = 0 };
        \\    db_name: []const u8,
        \\};
        \\pub const PlainState = struct { db_name: []const u8 };
        \\pub fn JoinHandle(comptime T: type) type {
        \\    return struct { pub fn join(self: *@This()) T { _ = self; unreachable; } };
        \\}
        \\pub fn ReturnType(func: anytype) type {
        \\    return if (@typeInfo(@TypeOf(func)).@"fn".return_type) |ret| ret else void;
        \\}
        \\pub fn spawnBlocking(func: anytype) !JoinHandle(ReturnType(func)) { _ = func; unreachable; }
        \\pub fn hashPw() ![]const u8 { return "h"; }
        \\pub fn verifyPw() bool { return true; }
        \\pub fn TxPayload(comptime BodyFn: type) type {
        \\    const ret = @typeInfo(BodyFn).@"fn".return_type.?;
        \\    return switch (@typeInfo(ret)) { .error_union => |eu| eu.payload, else => ret };
        \\}
        \\pub fn transact(comptime body: anytype) !TxPayload(@TypeOf(body)) { _ = body; unreachable; }
        \\pub fn txBody() !User { unreachable; }
        \\pub fn Compiled(comptime Model: type, comptime spec: anytype) type {
        \\    const SpecT = @TypeOf(spec);
        \\    const RowT: type = comptime if (@hasField(SpecT, "as")) spec.as else Model;
        \\    return struct { pub fn optional() !?RowT { unreachable; } };
        \\}
        \\pub fn ContextImpl(comptime State: type, comptime StateField: type, comptime LocalsT: type) type {
        \\    return struct { pub const StateType = State; state: StateField, locals: LocalsT };
        \\}
        \\pub fn Context(comptime State: type) type {
        \\    if (State == void) return ContextImpl(void, void, void);
        \\    const LocalsT = switch (@typeInfo(State)) {
        \\        .@"struct", .@"union", .@"enum" => if (@hasDecl(State, "Locals")) State.Locals else void,
        \\        else => void,
        \\    };
        \\    return ContextImpl(State, *State, LocalsT);
        \\}
        \\pub fn Bucket(comptime T: type) type {
        \\    return struct { pub fn items(self: @This(), comptime k: anytype) u32 { _ = self; _ = k; return 0; } };
        \\}
        \\const QAs = Compiled(UserRecord, .{ .as = User });
        \\const QDef = Compiled(UserRecord, .{ .limit = 10 });
        \\pub fn use(ctx_rich: *Context(RichState), ctx_plain: *Context(PlainState), ctx_void: *Context(void), b: Bucket(User)) !void {
        \\    var h_task = try spawnBlocking(hashPw);
        \\    const hashed = try h_task.join();
        \\    var v_task = try spawnBlocking(verifyPw);
        \\    const verified = v_task.join();
        \\    const tx_user = try transact(txBody);
        \\    const u_as = (try QAs.optional()).?;
        \\    const u_def = (try QDef.optional()).?;
        \\    const b_res = b.items(.id);
        \\    _ = ctx_rich.state;
        \\    _ = ctx_rich.locals.trace_id;
        \\    _ = ctx_plain.locals;
        \\    _ = ctx_void.state;
        \\    _ = .{ hashed, verified, tx_user.name, u_as.name, u_def.secret, b_res };
        \\}
    ;

    const id = try store.openDocument("file:///tmp/sema_dx.zig", 1, src);
    const idx = try store.ensureIndex(id);
    const user_scope = idx.decls[@backingInt(Store.lookupMember(idx, .root, "User").?)].body_scope.unwrap().?;
    const rec_scope = idx.decls[@backingInt(Store.lookupMember(idx, .root, "UserRecord").?)].body_scope.unwrap().?;
    const rich_scope = idx.decls[@backingInt(Store.lookupMember(idx, .root, "RichState").?)].body_scope.unwrap().?;
    const locals_scope = idx.decls[@backingInt(Store.lookupMember(idx, rich_scope, "Locals").?)].body_scope.unwrap().?;

    const use_body_scope = Store.findScopeAt(idx, @intCast(std.mem.find(u8, src, "_ = .{ hashed").?));
    try std.testing.expectEqualStrings("[]const u8", (try resolveDeclType(&store, id, Store.lookupInScopeChain(idx, use_body_scope, "hashed").?, 0)).primitive);
    try std.testing.expectEqualStrings("bool", (try resolveDeclType(&store, id, Store.lookupInScopeChain(idx, use_body_scope, "verified").?, 0)).primitive);
    try std.testing.expectEqualStrings("u32", (try resolveDeclType(&store, id, Store.lookupInScopeChain(idx, use_body_scope, "b_res").?, 0)).primitive);

    // Helper: resolve member after dot.
    const resolveMember = struct {
        fn call(s: *Store, d_id: DocId, d_idx: *const Store.DocumentIndex, source: []const u8, needle: []const u8, member: []const u8) !DeclIndex {
            const tree = try s.ensureAst(d_id);
            const dot_off: u32 = @intCast(std.mem.find(u8, source, needle).? + std.mem.findScalarLast(u8, needle, '.').?);
            const dot_tok = Store.findTokenAtOffset(tree, dot_off).?;
            const ct = (try resolveDotChainBeforeToken(s, d_id, Store.findScopeAt(d_idx, dot_off), dot_tok)).?;
            return Store.lookupMember(d_idx, ct.scope, member).?;
        }
    }.call;

    try std.testing.expectEqual(Store.lookupMember(idx, user_scope, "name").?, try resolveMember(&store, id, idx, src, "tx_user.name", "name"));
    try std.testing.expectEqual(Store.lookupMember(idx, user_scope, "name").?, try resolveMember(&store, id, idx, src, "u_as.name", "name"));
    try std.testing.expectEqual(Store.lookupMember(idx, rec_scope, "secret").?, try resolveMember(&store, id, idx, src, "u_def.secret", "secret"));
    try std.testing.expectEqual(Store.lookupMember(idx, locals_scope, "trace_id").?, try resolveMember(&store, id, idx, src, "ctx_rich.locals.trace_id", "trace_id"));

    // Context(RichState|PlainState|void) env-aware field types + resolveTypeTarget.
    const tree = try store.ensureAst(id);
    const rich_dot: u32 = @intCast(std.mem.find(u8, src, "ctx_rich.state").? + "ctx_rich".len);
    const rich_ct = (try resolveDotChainBeforeToken(&store, id, Store.findScopeAt(idx, rich_dot), Store.findTokenAtOffset(tree, rich_dot).?)).?;
    const rich_state_ty = try resolveDeclTypeWithEnv(&store, rich_ct.doc_id, Store.lookupMember(idx, rich_ct.scope, "state").?, rich_ct.env_id, 0);
    try std.testing.expectEqualStrings("*RichState", rich_state_ty.formatBrief(arena).?);
    try std.testing.expectEqual(Store.lookupMember(idx, .root, "RichState").?, (try resolveTypeTarget(&store, rich_state_ty)).?.decl.decl_index);

    const plain_dot: u32 = @intCast(std.mem.find(u8, src, "ctx_plain.locals").? + "ctx_plain".len);
    const plain_ct = (try resolveDotChainBeforeToken(&store, id, Store.findScopeAt(idx, plain_dot), Store.findTokenAtOffset(tree, plain_dot).?)).?;
    try std.testing.expectEqualStrings("void", (try resolveDeclTypeWithEnv(&store, plain_ct.doc_id, Store.lookupMember(idx, plain_ct.scope, "locals").?, plain_ct.env_id, 0)).primitive);

    const void_dot: u32 = @intCast(std.mem.find(u8, src, "ctx_void.state").? + "ctx_void".len);
    const void_ct = (try resolveDotChainBeforeToken(&store, id, Store.findScopeAt(idx, void_dot), Store.findTokenAtOffset(tree, void_dot).?)).?;
    try std.testing.expectEqualStrings("void", (try resolveDeclTypeWithEnv(&store, void_ct.doc_id, Store.lookupMember(idx, void_ct.scope, "state").?, void_ct.env_id, 0)).primitive);

    // `zeroInit` fallback must NOT fire on `Compiled(UserRecord, .{ .as = User })`.
    const compiled_dot: u32 = @intCast(std.mem.find(u8, src, ".{ .as = User }").? + 3);
    try std.testing.expect((try resolveExpectedStructInit(&store, id, compiled_dot)) == null);
}
