//! LSP navigation, symbols, references, rename, folding, selection, links, codeLens, and callHierarchy.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const Transport = @import("../Transport.zig");
const Workspace = @import("../Workspace.zig");
const common = @import("common.zig");

// -----------------------------------------------------------------------------
// Go to Definition & Type Definition
// -----------------------------------------------------------------------------

fn originTokenRangeAtOffset(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    offset: u32,
) !?Transport.Range {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    for (index.imports) |imp| {
        const start = tree.tokenStart(imp.token);
        const end = start + @as(u32, @intCast(tree.tokenSlice(imp.token).len));
        if (offset >= start and offset <= end) {
            return doc.tokenRange(imp.token);
        }
    }
    const tok = Workspace.findTokenAtOffset(tree, offset) orelse return null;
    return doc.tokenRange(tok);
}

pub fn definition(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) !?Transport.Location {
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return null;
    return try common.cursorTargetToLocation(ws, target);
}

pub fn definitionLink(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) !?Transport.LocationLink {
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return null;
    const origin_range = try originTokenRangeAtOffset(ws, doc_id, offset);
    return try common.cursorTargetToLocationLink(ws, target, origin_range);
}

pub fn typeDefinition(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) !?Transport.Location {
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    const target = (try ws.resolveTypeDefinitionAt(doc_id, offset)) orelse return null;
    return try common.cursorTargetToLocation(ws, target);
}

pub fn typeDefinitionLink(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
) !?Transport.LocationLink {
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);

    const target = (try ws.resolveTypeDefinitionAt(doc_id, offset)) orelse return null;
    const origin_range = try originTokenRangeAtOffset(ws, doc_id, offset);
    return try common.cursorTargetToLocationLink(ws, target, origin_range);
}

// -----------------------------------------------------------------------------
// Document Symbols & Workspace Symbols
// -----------------------------------------------------------------------------

/// LSP 3.17 baseline `SymbolKind` mask (kinds 1..18: `File`..`Array`) assumed when a client
/// omits `capabilities.textDocument.documentSymbol.symbolKind.valueSet`.
pub const lsp_baseline_symbol_kind_mask: u32 = (@as(u32, 1) << 19) - 2;

pub const DocumentSymbolOptions = struct {
    /// Bitmask of supported LSP `SymbolKind` values (`1 << @backingInt(kind)`).
    /// `0` means unrestricted (all LSP 3.17 kinds 1..26 enabled).
    supported_kinds_mask: u32 = 0,
    /// True when the client advertises `tagSupport.valueSet` containing `SymbolTag.Deprecated` (1).
    support_deprecated_tag: bool = false,
};

const deprecated_symbol_tags = [_]Transport.SymbolTag{.deprecated};

pub fn documentSymbols(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
) ![]Transport.DocumentSymbol {
    return try documentSymbolsWithOptions(arena, ws, doc_id, .{});
}

pub fn documentSymbolsWithOptions(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    opts: DocumentSymbolOptions,
) ![]Transport.DocumentSymbol {
    const prev_disk = ws.setAllowDiskLoad(false);
    defer _ = ws.setAllowDiskLoad(prev_disk);

    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    return try collectScopeSymbols(arena, ws, doc_id, doc, tree, index, .root, opts);
}

/// Flattens hierarchical document symbols into LSP `SymbolInformation[]` for clients that do
/// not advertise `hierarchicalDocumentSymbolSupport: true`.
pub fn documentSymbolsFlat(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    opts: DocumentSymbolOptions,
) ![]Transport.SymbolInformation {
    const tree_syms = try documentSymbolsWithOptions(arena, ws, doc_id, opts);
    const doc = ws.getDoc(doc_id);
    var out: std.ArrayList(Transport.SymbolInformation) = .empty;
    try flattenDocumentSymbols(arena, doc.uri, tree_syms, null, &out);
    return out.items;
}

fn flattenDocumentSymbols(
    arena: Allocator,
    uri: []const u8,
    syms: []const Transport.DocumentSymbol,
    container_name: ?[]const u8,
    out: *std.ArrayList(Transport.SymbolInformation),
) Allocator.Error!void {
    for (syms) |s| {
        try out.append(arena, .{
            .name = s.name,
            .kind = s.kind,
            .tags = s.tags,
            .location = .{
                .uri = uri,
                .range = s.range,
            },
            .containerName = container_name,
        });
        if (s.children) |children| {
            const next_container: []const u8 = if (container_name) |cn|
                try arena.print("{s}.{s}", .{ cn, s.name })
            else
                s.name;
            try flattenDocumentSymbols(arena, uri, children, next_container, out);
        }
    }
}

fn supportsSymbolKind(mask: u32, kind: Transport.SymbolKind) bool {
    if (mask == 0) return true;
    const bit: u5 = @intCast(@backingInt(kind));
    return (mask & (@as(u32, 1) << bit)) != 0;
}

fn downgradeSymbolKind(kind: Transport.SymbolKind, mask: u32) Transport.SymbolKind {
    if (supportsSymbolKind(mask, kind)) return kind;
    const fallbacks: []const Transport.SymbolKind = switch (kind) {
        .@"struct" => &.{ .class, .namespace, .variable },
        .enum_member => &.{ .constant, .field, .variable },
        .object => &.{ .module, .class, .variable },
        .package => &.{ .module, .namespace, .constant },
        .property => &.{ .field, .variable },
        .null_kind, .key => &.{ .constant, .variable },
        .event, .operator => &.{ .function, .variable },
        .type_parameter => &.{ .class, .constant, .variable },
        .method => &.{ .function, .variable },
        .string, .number, .boolean, .array => &.{ .constant, .variable },
        else => &.{ .variable, .constant, .function, .file },
    };
    for (fallbacks) |cand| {
        if (supportsSymbolKind(mask, cand)) return cand;
    }
    var k: u8 = 1;
    while (k <= 26) : (k += 1) {
        const cand: Transport.SymbolKind = @fromBackingInt(k);
        if (supportsSymbolKind(mask, cand)) return cand;
    }
    return kind;
}

fn declHasDeprecatedDoc(tree: *const Ast, decl: Workspace.Decl) bool {
    const first_tok = if (Workspace.isErrorSetMember(tree, decl)) decl.name_token else tree.firstToken(decl.node);
    if (first_tok == 0) return false;
    var tok = first_tok;
    while (tok > 0 and tree.tokenTag(tok - 1) == .doc_comment) {
        tok -= 1;
        const raw = tree.tokenSlice(tok);
        const clean = std.mem.trim(u8, std.mem.trimStart(u8, raw, "/"), " \t\r\n");
        if (std.ascii.startsWithIgnoreCase(clean, "deprecated:") or
            std.ascii.startsWithIgnoreCase(clean, "@deprecated") or
            std.ascii.startsWithIgnoreCase(clean, "deprecated ") or
            std.ascii.eqlIgnoreCase(clean, "deprecated"))
        {
            return true;
        }
    }
    return false;
}

fn zonFieldSymbolKind(tree: *const Ast, decl: Workspace.Decl) Transport.SymbolKind {
    if (decl.body_scope != .none) return .object;
    const vn = decl.init_node.unwrap() orelse return .field;
    return switch (tree.nodeTag(vn)) {
        .struct_init_one,
        .struct_init_one_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init,
        .struct_init_comma,
        => .object,
        .array_init_one,
        .array_init_one_comma,
        .array_init_dot_two,
        .array_init_dot_two_comma,
        .array_init_dot,
        .array_init_dot_comma,
        .array_init,
        .array_init_comma,
        => .array,
        .string_literal, .multiline_string_literal => .string,
        .number_literal, .negation => .number,
        .enum_literal => .enum_member,
        .identifier => blk: {
            const slice = tree.tokenSlice(tree.nodeMainToken(vn));
            if (std.mem.eql(u8, slice, "true") or std.mem.eql(u8, slice, "false")) break :blk .boolean;
            if (std.mem.eql(u8, slice, "null")) break :blk .null_kind;
            break :blk .property;
        },
        else => .field,
    };
}

fn enclosingContainerSymbolKind(
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    scope_idx: Workspace.ScopeIndex,
) Transport.SymbolKind {
    const sc = index.scopes[@backingInt(scope_idx)];
    return switch (sc.kind) {
        .container_enum, .error_set => .@"enum",
        .container_union => if (sc.node.unwrap()) |n|
            (if (common.isTaggedUnionNode(tree, n)) .@"enum" else .@"struct")
        else
            .@"struct",
        else => .@"struct",
    };
}

/// Fast local AST/index classification shared by `documentSymbols`, `workspaceSymbols`, and `callHierarchy`.
fn localSymbolKindForDecl(
    doc: *const Workspace.Document,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    scope_idx: Workspace.ScopeIndex,
    decl: Workspace.Decl,
) Transport.SymbolKind {
    return switch (decl.kind) {
        .function => if (common.isInstanceMethod(tree, index, doc, scope_idx, decl)) .method else .function,
        .test_block, .comptime_block => .function,
        .import_alias => .package,
        .constant => blk: {
            if (common.isErrorSetDecl(index, decl)) break :blk .@"enum";
            if (decl.init_node.unwrap()) |init_n| {
                if (common.isThisBuiltin(tree, init_n)) {
                    break :blk if (decl.is_pub) enclosingContainerSymbolKind(tree, index, scope_idx) else .constant;
                }
                if (tree.nodeTag(init_n) == .merge_error_sets) break :blk .@"enum";
            }
            break :blk .constant;
        },
        .variable, .parameter, .capture => .variable,
        .container_field => if (tree.mode == .zon) zonFieldSymbolKind(tree, decl) else .field,
        .enum_field => .enum_member,
        .type_struct, .type_opaque => .@"struct",
        .type_enum => .@"enum",
        .type_union => if (common.isTaggedUnionDecl(tree, decl)) .@"enum" else .@"struct",
    };
}

fn classifyDocumentSymbolKind(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    doc: *const Workspace.Document,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    scope_idx: Workspace.ScopeIndex,
    decl_idx: Workspace.DeclIndex,
    decl: Workspace.Decl,
) Allocator.Error!Transport.SymbolKind {
    const local_kind = localSymbolKindForDecl(doc, tree, index, scope_idx, decl);
    if (decl.kind != .constant or local_kind != .constant) return local_kind;
    if (decl.init_node == .none) return .constant;
    // Private local aliases (`const Allocator = std.mem.Allocator;`, `const Self = @This();`)
    // stay `.constant` so `.struct`/`.enum` icons visually highlight types defined or publicly
    // re-exported by this file.
    if (!decl.is_pub) return .constant;

    const resolved_ty = try ws.resolveDeclType(doc_id, decl_idx);
    if (resolved_ty == .function) return .function;

    if (try ws.isDeclTypeOrNamespace(doc_id, decl_idx)) {
        switch (resolved_ty) {
            .container => |c| {
                const cidx = try ws.ensureIndex(c.doc_id);
                const ctree = try ws.ensureAst(c.doc_id);
                const cscope = cidx.scopes[@backingInt(c.scope)];
                return switch (cscope.kind) {
                    .container_enum, .error_set => .@"enum",
                    .container_union => if (cscope.node.unwrap()) |cn|
                        (if (common.isTaggedUnionNode(ctree, cn)) .@"enum" else .@"struct")
                    else
                        .@"struct",
                    .container_struct, .container_opaque => .@"struct",
                    .file_root => if (common.scopeHasContainerFields(cidx, .root)) .@"struct" else .constant,
                    else => .constant,
                };
            },
            .unknown => {
                // Unresolved PascalCase public type alias (e.g. `pub const Allocator = std.mem.Allocator;`).
                if (decl.name.len > 0 and std.ascii.isUpper(decl.name[0])) return .@"struct";
            },
            else => {},
        }
    }
    return .constant;
}

fn formatDocumentSymbolName(
    arena: Allocator,
    tree: *const Ast,
    decl: Workspace.Decl,
) Allocator.Error![]const u8 {
    if (decl.kind == .test_block and tree.nodeTag(decl.node) == .test_decl) {
        if (tree.nodeData(decl.node).opt_token_and_node[0].unwrap()) |opt_tok| {
            return try arena.print("test {s}", .{tree.tokenSlice(opt_tok)});
        }
        return "test";
    }
    return decl.name;
}

fn formatContainerHeader(
    arena: Allocator,
    tree: *const Ast,
    init_node: Ast.Node.Index,
) Allocator.Error!?[]const u8 {
    const first_tok = tree.firstToken(init_node);
    const start_off = tree.tokenStart(first_tok);
    var tok = first_tok;
    var steps: usize = 0;
    while (tok < tree.tokens.len and steps < 24) : ({
        tok += 1;
        steps += 1;
    }) {
        if (tree.tokenTag(tok) == .l_brace) {
            const end_off = tree.tokenStart(tok);
            if (end_off <= start_off or end_off > tree.source.len) return null;
            return try common.compactSourceSnippet(arena, tree.source[start_off..end_off], 48);
        }
    }
    return null;
}

fn formatFnDetail(
    arena: Allocator,
    tree: *const Ast,
    decl: Workspace.Decl,
) Allocator.Error!?[]const u8 {
    var pbuf: [1]Ast.Node.Index = undefined;
    const proto = Workspace.declFnProto(tree, decl, &pbuf) orelse return null;

    const ret_str: ?[]const u8 = if (proto.ast.return_type.unwrap()) |rt| blk: {
        const first_rt = tree.firstToken(rt);
        const has_inferred_err = first_rt > 0 and tree.tokenTag(first_rt - 1) == .bang;
        const base_ret = (try common.compactSourceSnippet(arena, tree.getNodeSource(rt), if (has_inferred_err) 27 else 28)) orelse break :blk null;
        break :blk if (has_inferred_err)
            try arena.print("!{s}", .{base_ret})
        else
            base_ret;
    } else null;

    // Reserve budget for `()` and optional ` <ret_str>` so long parameter lists never chop the return type.
    const max_total: usize = 64;
    const suffix_len: usize = 2 + if (ret_str) |r| 1 + r.len else 0;
    const param_budget: usize = if (max_total > suffix_len) max_total - suffix_len else 0;

    var params_buf: std.ArrayList(u8) = .empty;
    var it = proto.iterate(tree);
    var count: usize = 0;
    while (it.next()) |param| {
        var one: std.ArrayList(u8) = .empty;
        if (param.comptime_noalias) |cn| {
            try one.appendSlice(arena, tree.tokenSlice(cn));
            try one.append(arena, ' ');
        }
        if (param.name_token) |nt| {
            try one.appendSlice(arena, tree.tokenSlice(nt));
            try one.appendSlice(arena, ": ");
        }
        if (param.type_expr) |te| {
            const ty = (try common.compactSourceSnippet(arena, tree.getNodeSource(te), 24)) orelse "...";
            try one.appendSlice(arena, ty);
        } else if (param.anytype_ellipsis3) |at| {
            try one.appendSlice(arena, tree.tokenSlice(at));
        }

        const sep_len: usize = if (count > 0) 2 else 0;
        const needed = params_buf.items.len + sep_len + one.items.len;
        if (needed > param_budget) {
            try params_buf.appendSlice(arena, if (count > 0) ", ..." else "...");
            break;
        }
        if (count > 0) try params_buf.appendSlice(arena, ", ");
        try params_buf.appendSlice(arena, one.items);
        count += 1;
    }

    if (ret_str) |r| {
        return try arena.print("({s}) {s}", .{ params_buf.items, r });
    }
    return try arena.print("({s})", .{params_buf.items});
}

fn formatContainerFieldDetail(
    arena: Allocator,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    decl: Workspace.Decl,
) Allocator.Error!?[]const u8 {
    if (tree.mode == .zon) {
        if (decl.body_scope.unwrap()) |bs| {
            if (index.scopeDecls(bs).len > 0) return null;
        }
        const vn = decl.init_node.unwrap() orelse return null;
        return switch (tree.nodeTag(vn)) {
            .array_init_one,
            .array_init_one_comma,
            .array_init_dot_two,
            .array_init_dot_two_comma,
            .array_init_dot,
            .array_init_dot_comma,
            .array_init,
            .array_init_comma,
            => blk: {
                var abuf: [2]Ast.Node.Index = undefined;
                if (tree.fullArrayInit(&abuf, vn)) |ai| {
                    break :blk try arena.print("[{d}]", .{ai.ast.elements.len});
                }
                break :blk "[]";
            },
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init,
            .struct_init_comma,
            => "{}",
            .string_literal,
            .number_literal,
            .enum_literal,
            .identifier,
            .char_literal,
            .negation,
            => try common.compactSourceSnippet(arena, tree.getNodeSource(vn), 32),
            else => null,
        };
    }

    const is_comptime = if (tree.fullContainerField(decl.node)) |cf| cf.comptime_token != null else false;
    const ty_str: ?[]const u8 = if (decl.type_node.unwrap()) |tn| blk: {
        const tn_tag = tree.nodeTag(tn);
        if (Workspace.isContainerDeclTag(tn_tag)) {
            break :blk (try formatContainerHeader(arena, tree, tn)) orelse "struct";
        }
        if (tn_tag == .error_set_decl) break :blk "error set";
        break :blk try common.compactSourceSnippet(arena, tree.getNodeSource(tn), 40);
    } else null;
    const def_str: ?[]const u8 = if (decl.init_node.unwrap()) |vn|
        try common.compactSourceSnippet(arena, tree.getNodeSource(vn), 20)
    else
        null;

    if (ty_str == null and def_str == null) return if (is_comptime) "comptime" else null;
    var buf: std.ArrayList(u8) = .empty;
    if (is_comptime) try buf.appendSlice(arena, "comptime ");
    if (ty_str) |ty| try buf.appendSlice(arena, ty);
    if (def_str) |def| {
        if (buf.items.len > 0) try buf.appendSlice(arena, " = ") else try buf.appendSlice(arena, "= ");
        try buf.appendSlice(arena, def);
    }
    return try common.compactSourceSnippet(arena, buf.items, 56);
}

fn formatInitTypeOrScalarDetail(
    arena: Allocator,
    tree: *const Ast,
    init_n: Ast.Node.Index,
) Allocator.Error!?[]const u8 {
    return switch (tree.nodeTag(init_n)) {
        .array_init, .array_init_comma, .array_init_one, .array_init_one_comma => blk: {
            var abuf: [2]Ast.Node.Index = undefined;
            const ai = tree.fullArrayInit(&abuf, init_n) orelse break :blk null;
            const te = ai.ast.type_expr.unwrap() orelse break :blk null;
            break :blk try common.compactSourceSnippet(arena, tree.getNodeSource(te), 48);
        },
        .struct_init, .struct_init_comma, .struct_init_one, .struct_init_one_comma => blk: {
            var sbuf: [2]Ast.Node.Index = undefined;
            const si = tree.fullStructInit(&sbuf, init_n) orelse break :blk null;
            const te = si.ast.type_expr.unwrap() orelse break :blk null;
            break :blk try common.compactSourceSnippet(arena, tree.getNodeSource(te), 48);
        },
        .number_literal, .string_literal, .char_literal, .enum_literal, .negation => blk: {
            const val = (try common.compactSourceSnippet(arena, tree.getNodeSource(init_n), 32)) orelse break :blk null;
            break :blk try arena.print("= {s}", .{val});
        },
        else => null,
    };
}

fn formatDocumentSymbolDetail(
    arena: Allocator,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    decl: Workspace.Decl,
) Allocator.Error!?[]const u8 {
    return switch (decl.kind) {
        .function => try formatFnDetail(arena, tree, decl),
        .test_block, .comptime_block, .parameter, .capture => null,
        .enum_field => blk: {
            if (Workspace.isErrorSetMember(tree, decl)) break :blk null;
            const vn = decl.init_node.unwrap() orelse break :blk null;
            const val_str = (try common.compactSourceSnippet(arena, tree.getNodeSource(vn), 24)) orelse break :blk null;
            break :blk try arena.print("= {s}", .{val_str});
        },
        .import_alias => blk: {
            const init_n = decl.init_node.unwrap() orelse break :blk null;
            const imp = Workspace.extractImportSpecifier(tree, init_n) orelse break :blk null;
            break :blk try arena.print("@import(\"{s}\")", .{imp.specifier});
        },
        .type_struct => blk: {
            const init_n = decl.init_node.unwrap() orelse break :blk null;
            const hdr = (try formatContainerHeader(arena, tree, init_n)) orelse break :blk null;
            if (std.mem.eql(u8, hdr, "struct")) break :blk null;
            break :blk hdr;
        },
        .type_enum => blk: {
            const init_n = decl.init_node.unwrap() orelse break :blk null;
            const hdr = (try formatContainerHeader(arena, tree, init_n)) orelse break :blk null;
            if (std.mem.eql(u8, hdr, "enum")) break :blk null;
            break :blk hdr;
        },
        .type_union => blk: {
            const init_n = decl.init_node.unwrap() orelse break :blk "union";
            break :blk (try formatContainerHeader(arena, tree, init_n)) orelse "union";
        },
        .type_opaque => "opaque",
        .container_field => try formatContainerFieldDetail(arena, tree, index, decl),
        .variable => blk: {
            if (decl.type_node.unwrap()) |tn| {
                break :blk try common.compactSourceSnippet(arena, tree.getNodeSource(tn), 48);
            }
            const init_n = decl.init_node.unwrap() orelse break :blk null;
            break :blk try formatInitTypeOrScalarDetail(arena, tree, init_n);
        },
        .constant => blk: {
            if (common.isErrorSetDecl(index, decl)) break :blk "error set";
            if (decl.type_node.unwrap()) |tn| {
                break :blk try common.compactSourceSnippet(arena, tree.getNodeSource(tn), 48);
            }
            const init_n = decl.init_node.unwrap() orelse break :blk null;
            if (common.isThisBuiltin(tree, init_n)) break :blk "@This()";
            switch (tree.nodeTag(init_n)) {
                .identifier,
                .field_access,
                .merge_error_sets,
                .optional_type,
                .ptr_type,
                .ptr_type_aligned,
                .ptr_type_sentinel,
                .ptr_type_bit_range,
                .array_type,
                .array_type_sentinel,
                .error_union,
                .call_one,
                .call_one_comma,
                .call,
                .call_comma,
                .builtin_call_two,
                .builtin_call_two_comma,
                .builtin_call,
                .builtin_call_comma,
                => break :blk try common.compactSourceSnippet(arena, tree.getNodeSource(init_n), 48),
                else => break :blk try formatInitTypeOrScalarDetail(arena, tree, init_n),
            }
        },
    };
}

fn findScopeByNode(
    index: *const Workspace.DocumentIndex,
    root: Workspace.ScopeIndex,
    target_node: Ast.Node.Index,
    depth: u8,
) ?Workspace.ScopeIndex {
    if (depth > 3) return null;
    const sc = index.scopes[@backingInt(root)];
    if (sc.node.unwrap()) |n| {
        if (n == target_node) return root;
    }
    const children = index.scope_children[sc.children_start..][0..sc.children_len];
    for (children) |ch| {
        if (findScopeByNode(index, ch, target_node, depth + 1)) |found| return found;
    }
    return null;
}

/// For generic type constructors (`fn Box(comptime T: type) type { return struct { ... }; }`
/// or `const Impl = struct { ... }; return Impl;`), returns the returned container's scope
/// so its fields and methods appear as outline children of the constructor.
fn findGenericReturnedContainerScope(
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    decl: Workspace.Decl,
) ?Workspace.ScopeIndex {
    if (decl.kind != .function) return null;
    const ret_ty = decl.type_node.unwrap() orelse return null;
    if (tree.nodeTag(ret_ty) != .identifier) return null;
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(ret_ty)), "type")) return null;
    const fn_scope = decl.body_scope.unwrap() orelse return null;
    const body_node = decl.init_node.unwrap() orelse return null;

    var sbuf: [2]Ast.Node.Index = undefined;
    const stmts = tree.blockStatements(&sbuf, body_node) orelse return null;
    // Scan from the end so the primary trailing `return` takes precedence over early guards.
    var i: usize = stmts.len;
    while (i > 0) {
        i -= 1;
        const s = stmts[i];
        if (tree.nodeTag(s) != .@"return") continue;
        const rv = tree.nodeData(s).opt_node.unwrap() orelse continue;
        if (Workspace.isContainerDeclTag(tree.nodeTag(rv))) {
            return findScopeByNode(index, fn_scope, rv, 0);
        }
        if (tree.nodeTag(rv) == .identifier) {
            const ret_name = Workspace.stripQuotedIdent(tree.tokenSlice(tree.nodeMainToken(rv)));
            if (findScopeByNode(index, fn_scope, body_node, 0)) |blk_scope| {
                if (Workspace.lookupMember(index, blk_scope, ret_name)) |didx| {
                    const local_d = index.decls[@backingInt(didx)];
                    switch (local_d.kind) {
                        .type_struct, .type_enum, .type_union, .type_opaque => return local_d.body_scope.unwrap(),
                        else => {},
                    }
                }
            }
        }
    }
    return null;
}

fn collectScopeSymbols(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    doc: *const Workspace.Document,
    tree: *const Ast,
    index: *const Workspace.DocumentIndex,
    scope_idx: Workspace.ScopeIndex,
    opts: DocumentSymbolOptions,
) Allocator.Error![]Transport.DocumentSymbol {
    var out: std.ArrayList(Transport.DocumentSymbol) = .empty;
    const scope_meta = index.scopes[@backingInt(scope_idx)];
    for (index.scopeDecls(scope_idx), 0..) |decl, local_idx| {
        const decl_idx: Workspace.DeclIndex = @fromBackingInt(scope_meta.decls_start + @as(u32, @intCast(local_idx)));
        const child_scope: ?Workspace.ScopeIndex = switch (decl.kind) {
            .type_struct, .type_enum, .type_union, .type_opaque, .container_field => decl.body_scope.unwrap(),
            .constant => if (common.isErrorSetDecl(index, decl)) decl.body_scope.unwrap() else null,
            .function => findGenericReturnedContainerScope(tree, index, decl),
            else => null,
        };
        const children: ?[]const Transport.DocumentSymbol = if (child_scope) |bs|
            try collectScopeSymbols(arena, ws, doc_id, doc, tree, index, bs, opts)
        else
            null;
        const sel_range = doc.tokenRange(decl.name_token);
        var range: Transport.Range = if (Workspace.isErrorSetMember(tree, decl))
            sel_range
        else blk: {
            const raw_range = doc.nodeRange(decl.node);
            // Ensure `range` always encloses `selectionRange` and any syntax-error-recovered
            // `body_scope` (keeps VS Code Sticky Scroll & Breadcrumbs stable while typing).
            var r: Transport.Range = .{
                .start = common.minPos(raw_range.start, sel_range.start),
                .end = common.maxPos(raw_range.end, sel_range.end),
            };
            if (decl.body_scope.unwrap()) |bs| {
                const sc = index.scopes[@backingInt(bs)];
                const sc_range = doc.byteRange(sc.start_byte, sc.end_byte);
                r.start = common.minPos(r.start, sc_range.start);
                r.end = common.maxPos(r.end, sc_range.end);
            }
            break :blk r;
        };
        if (children) |ch| {
            for (ch) |c| {
                range.start = common.minPos(range.start, c.range.start);
                range.end = common.maxPos(range.end, c.range.end);
            }
        }
        const raw_kind = try classifyDocumentSymbolKind(ws, doc_id, doc, tree, index, scope_idx, decl_idx, decl);
        const tags: ?[]const Transport.SymbolTag = if (opts.support_deprecated_tag and declHasDeprecatedDoc(tree, decl))
            &deprecated_symbol_tags
        else
            null;
        try out.append(arena, .{
            .name = try formatDocumentSymbolName(arena, tree, decl),
            .detail = try formatDocumentSymbolDetail(arena, tree, index, decl),
            .kind = downgradeSymbolKind(raw_kind, opts.supported_kinds_mask),
            .tags = tags,
            .range = range,
            .selectionRange = sel_range,
            .children = if (children) |ch| (if (ch.len > 0) ch else null) else null,
        });
    }
    return out.items;
}

fn buildWorkspaceContainerName(
    arena: Allocator,
    doc: *const Workspace.Document,
    index: *const Workspace.DocumentIndex,
    scope_idx: Workspace.ScopeIndex,
) Allocator.Error!?[]const u8 {
    var parts: [16][]const u8 = undefined;
    var count: usize = 0;
    var cur: ?Workspace.ScopeIndex = scope_idx;
    while (cur) |sidx| {
        if (sidx == .root) break;
        if (Workspace.findDeclOwningScope(index, sidx)) |oidx| {
            if (count < parts.len) {
                parts[count] = index.decls[@backingInt(oidx)].name;
                count += 1;
            }
        }
        cur = index.scopes[@backingInt(sidx)].parent.unwrap();
    }
    if (count > 0) {
        var buf: std.ArrayList(u8) = .empty;
        var i: usize = count;
        while (i > 0) {
            i -= 1;
            if (buf.items.len > 0) try buf.append(arena, '.');
            try buf.appendSlice(arena, parts[i]);
        }
        return buf.items;
    }
    const base = std.Io.Dir.path.basename(doc.path);
    if (std.mem.endsWith(u8, base, ".zig") and base.len > ".zig".len) {
        return base[0 .. base.len - ".zig".len];
    }
    return if (base.len > 0) base else null;
}

/// Case- and underscore-insensitive workspace symbol search across loaded documents.
/// Ranks matches (Exact > Prefix > Subsequence), skips function-local variables and tests, and caps cold AST parsing.
pub fn workspaceSymbols(
    arena: Allocator,
    ws: *Workspace,
    query: []const u8,
) ![]Transport.SymbolInformation {
    const prev_disk = ws.setAllowDiskLoad(false);
    defer _ = ws.setAllowDiskLoad(prev_disk);

    const RankedSym = struct {
        rank: u8,
        info: Transport.SymbolInformation,
        fn lessThan(_: void, a: @This(), b: @This()) bool {
            if (a.rank != b.rank) return a.rank < b.rank;
            return a.info.name.len < b.info.name.len;
        }
    };
    var ranked: std.ArrayList(RankedSym) = .empty;
    var cold_budget: usize = 8;

    // Pass 1: user workspace documents first; Pass 2: stdlib documents only if under cap.
    const doc_count = ws.docCount();
    for (0..2) |pass| {
        const want_std = (pass == 1);
        for (0..doc_count) |di| {
            const id = ws.docIdAt(di);
            if (ws.isStdLibDoc(id) != want_std) continue;
            const doc = ws.getDoc(id);
            if (doc.is_deleted) continue;
            if (doc.index == null) {
                if (want_std or cold_budget == 0) continue;
                cold_budget -= 1;
            }
            const tree = try ws.ensureAst(doc.id);
            const index = try ws.ensureIndex(doc.id);
            for (index.decls, 0..) |decl, raw_idx| {
                if (!decl.kind.isLookupable() or decl.kind == .parameter or decl.kind == .capture) continue;
                const sc_kind = index.scopes[@backingInt(decl.scope)].kind;
                // Exclude function/block/test-local declarations from global workspace symbols.
                if (sc_kind == .function or sc_kind == .block or sc_kind == .test_decl) continue;
                const match_rank = fuzzyMatchRankIgnoreUnderscore(decl.name, query) orelse continue;
                const rank: u8 = match_rank + (if (want_std) @as(u8, 4) else 0);
                const decl_idx: Workspace.DeclIndex = @fromBackingInt(@as(u32, @intCast(raw_idx)));
                try ranked.append(arena, .{
                    .rank = rank,
                    .info = .{
                        .name = decl.name,
                        .kind = try classifyDocumentSymbolKind(ws, doc.id, doc, tree, index, decl.scope, decl_idx, decl),
                        .location = .{
                            .uri = doc.uri,
                            .range = doc.tokenRange(decl.name_token),
                        },
                        .containerName = try buildWorkspaceContainerName(arena, doc, index, decl.scope),
                    },
                });
                if (ranked.items.len >= 1000) break;
            }
            if (ranked.items.len >= 1000) break;
        }
        if (ranked.items.len >= 200 and pass == 0) break;
    }

    std.mem.sort(RankedSym, ranked.items, {}, RankedSym.lessThan);
    const keep = @min(ranked.items.len, 200);
    const out = try arena.alloc(Transport.SymbolInformation, keep);
    for (0..keep) |i| out[i] = ranked.items[i].info;
    return out;
}

fn fuzzyMatchRankIgnoreUnderscore(haystack: []const u8, needle: []const u8) ?u8 {
    if (needle.len == 0) return 2;
    if (std.ascii.eqlIgnoreCase(haystack, needle)) return 0;
    if (haystack.len >= needle.len and std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle)) return 1;
    var ni: usize = 0;
    for (haystack) |hc| {
        if (hc == '_') continue;
        while (ni < needle.len and needle[ni] == '_') ni += 1;
        if (ni >= needle.len) return 2;
        if (std.ascii.toLower(hc) == std.ascii.toLower(needle[ni])) {
            ni += 1;
        }
    }
    while (ni < needle.len and needle[ni] == '_') ni += 1;
    return if (ni == needle.len) 2 else null;
}

/// Word-boundary substring pre-filter: avoids parsing unrelated files when searching for short names (`id`, `in`).
fn containsIdentifierWord(source: []const u8, name: []const u8) bool {
    if (name.len == 0 or name.len > source.len) return false;
    var start: usize = 0;
    while (std.mem.findPos(u8, source, start, name)) |pos| {
        const left_ok = pos == 0 or !common.isIdentChar(source[pos - 1]);
        const end = pos + name.len;
        const right_ok = end == source.len or !common.isIdentChar(source[end]);
        if (left_ok and right_ok) return true;
        start = pos + 1;
    }
    return false;
}

fn canDocReferenceDecl(
    ws: *const Workspace,
    scan_doc: *const Workspace.Document,
    sym: Workspace.SymbolRef,
    target_decl: Workspace.Decl,
    target_in_std: bool,
) bool {
    if (scan_doc.is_deleted) return false;
    if (!target_decl.is_pub and scan_doc.id != sym.doc_id) return false;
    if (!target_in_std and ws.isStdLibDoc(scan_doc.id)) return false;
    return containsIdentifierWord(scan_doc.source, target_decl.name);
}

fn tokenResolvesToDecl(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    tree: *const Ast,
    ti: Ast.TokenIndex,
    target_name: []const u8,
    sym: Workspace.SymbolRef,
) !bool {
    if (tree.tokenTag(ti) != .identifier) return false;
    if (!std.mem.eql(u8, Workspace.stripQuotedIdent(tree.tokenSlice(ti)), target_name)) return false;
    const resolved = (try ws.resolveSymbolAtToken(doc_id, ti)) orelse return false;
    return switch (resolved) {
        .decl => |rsym| rsym.doc_id == sym.doc_id and rsym.decl_index == sym.decl_index,
        .file_root => false,
    };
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

    const tidx = try ws.ensureIndex(sym.doc_id);
    const target_decl = tidx.decls[@backingInt(sym.decl_index)];
    var out: std.ArrayList(Transport.Location) = .empty;

    const target_in_std = ws.isStdLibDoc(sym.doc_id);
    const initial_doc_count = ws.docCount();
    for (0..initial_doc_count) |doc_idx| {
        const scan_doc = ws.getDoc(ws.docIdAt(doc_idx));
        if (!canDocReferenceDecl(ws, scan_doc, sym, target_decl, target_in_std)) continue;

        const tree = try ws.ensureAst(scan_doc.id);
        for (0..tree.tokens.len) |ti_usize| {
            const ti: Ast.TokenIndex = @intCast(ti_usize);
            if (!include_declaration and scan_doc.id == sym.doc_id and ti == target_decl.name_token) continue;
            if (try tokenResolvesToDecl(ws, scan_doc.id, tree, ti, target_decl.name, sym)) {
                try out.append(arena, .{
                    .uri = scan_doc.uri,
                    .range = scan_doc.tokenRange(ti),
                });
            }
        }
    }

    return out.items;
}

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

    const raw_name = tree.tokenSlice(tok);
    const norm_name = Workspace.stripQuotedIdent(raw_name);
    if (std.mem.eql(u8, norm_name, "_") or (raw_name.len == norm_name.len and std.zig.primitives.isPrimitive(norm_name))) return null;

    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return null;
    switch (target) {
        .decl => |sym| {
            if (ws.isStdLibDoc(sym.doc_id)) return null;
        },
        .file_root => return null,
    }

    return .{
        .range = doc.tokenRange(tok),
        .placeholder = try arena.dupe(u8, raw_name),
    };
}

pub fn rename(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    pos: Transport.Position,
    new_name: []const u8,
) !?[]Transport.FileEdits {
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, pos);
    const target = (try ws.resolveSymbolAt(doc_id, offset)) orelse return null;
    const sym = switch (target) {
        .decl => |s| blk: {
            if (ws.isStdLibDoc(s.doc_id)) return null;
            break :blk s;
        },
        .file_root => return null,
    };

    const tidx = try ws.ensureIndex(sym.doc_id);
    const target_decl = tidx.decls[@backingInt(sym.decl_index)];
    const is_field_or_variant = target_decl.kind == .container_field or target_decl.kind == .enum_field;

    const formatted_new: []const u8 = if (common.isValidZigIdent(new_name))
        new_name
    else if (is_field_or_variant and common.isAutoQuotableKeywordIdent(new_name))
        try common.formatZigIdent(arena, new_name)
    else
        return null;

    const clean_new = Workspace.stripQuotedIdent(formatted_new);
    if (clean_new.len == 0 or std.mem.eql(u8, clean_new, "_")) return null;
    if (std.mem.eql(u8, formatted_new, clean_new) and std.zig.primitives.isPrimitive(clean_new)) return null;

    // Collision check 1: reject duplicate declaration in the owning scope.
    if (!std.mem.eql(u8, clean_new, target_decl.name)) {
        if (Workspace.lookupMember(tidx, target_decl.scope, clean_new)) |existing_idx| {
            if (existing_idx != sym.decl_index) return null;
        }
    }

    const locs = try references(arena, ws, doc_id, pos, true);
    if (locs.len == 0) return null;

    // Collision check 2: for lexical symbols, reject if `clean_new` is shadowed at any unqualified reference site.
    if (!is_field_or_variant and !std.mem.eql(u8, clean_new, target_decl.name)) {
        for (locs) |loc| {
            const rdoc_id = ws.findByUri(loc.uri) orelse continue;
            const rdoc = ws.getDoc(rdoc_id);
            const rtree = try ws.ensureAst(rdoc_id);
            const ridx = try ws.ensureIndex(rdoc_id);
            const roff = rdoc.line_index.positionToByteOffset(rdoc.source, loc.range.start);
            const rtok = Workspace.findTokenAtOffset(rtree, roff) orelse continue;
            if (rtok > 0 and rtree.tokenTag(rtok - 1) == .period) continue;
            const rscope = Workspace.findScopeAt(ridx, roff);
            if (Workspace.lookupInScopeChain(ridx, rscope, clean_new)) |shadow_idx| {
                if (!(rdoc_id == sym.doc_id and shadow_idx == sym.decl_index)) {
                    return null;
                }
            }
        }
    }

    var by_uri: std.StringArrayHashMapUnmanaged(std.ArrayList(Transport.TextEdit)) = .empty;
    for (locs) |loc| {
        const gop = try by_uri.getOrPut(arena, loc.uri);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(arena, .{
            .range = loc.range,
            .newText = formatted_new,
        });
    }

    var files: std.ArrayList(Transport.FileEdits) = .empty;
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
        if (try tokenResolvesToDecl(ws, doc_id, tree, ti, target_name, sym)) {
            const is_write = (doc_id == sym.doc_id and ti == target_decl.name_token) or
                isFollowedByAssignment(tree, ti);
            try out.append(arena, .{
                .range = doc.tokenRange(ti),
                .kind = if (is_write) .write else .read,
            });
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
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .struct_init,
            .struct_init_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .array_init_one,
            .array_init_one_comma,
            .array_init_dot_two,
            .array_init_dot_two_comma,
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
    const trimmed = std.mem.trimStart(u8, doc.lineSlice(line), " \t");
    return std.mem.startsWith(u8, trimmed, "//");
}

// -----------------------------------------------------------------------------
// Selection Range (AST-Guided Smart Expand / Shrink Selection)
// -----------------------------------------------------------------------------

fn byteSpanLessThan(_: void, a: Workspace.ByteSpan, b: Workspace.ByteSpan) bool {
    const alen = a.end - a.start;
    const blen = b.end - b.start;
    if (alen != blen) return alen < blen;
    return a.start > b.start;
}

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
        var spans: std.ArrayList(Workspace.ByteSpan) = .empty;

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

        std.mem.sort(Workspace.ByteSpan, spans.items, {}, byteSpanLessThan);

        // Filter to a strictly nested chain (each outer strictly contains its inner).
        var chain: std.ArrayList(Workspace.ByteSpan) = .empty;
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
// Document Links (`@embedFile("...")` & `.zon` `.path`)
// Note: `@import("...")` navigation is handled by `definition` so editors do
// not render permanent underlines on every import string.
// -----------------------------------------------------------------------------

fn unquoteStringToken(tree: *const Ast, str_tok: Ast.TokenIndex) ?[]const u8 {
    const raw = tree.tokenSlice(str_tok);
    if (raw.len < 3 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
    return raw[1 .. raw.len - 1];
}

fn appendResolvedDocLink(
    arena: Allocator,
    doc: *const Workspace.Document,
    tree: *const Ast,
    str_tok: Ast.TokenIndex,
    resolved_path: []const u8,
    label: []const u8,
    out: *std.ArrayList(Transport.DocumentLink),
) !void {
    const tok_start = tree.tokenStart(str_tok);
    const raw_len: u32 = @intCast(tree.tokenSlice(str_tok).len);
    try out.append(arena, .{
        .range = doc.byteRange(tok_start + 1, tok_start + raw_len - 1),
        .target = try Transport.pathToUri(arena, resolved_path),
        .tooltip = try arena.print("Open {s}", .{label}),
    });
}

pub fn documentLink(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
) ![]Transport.DocumentLink {
    const doc = ws.getDoc(doc_id);
    const tree = try ws.ensureAst(doc_id);
    var out: std.ArrayList(Transport.DocumentLink) = .empty;

    if (tree.mode == .zon) {
        // Clickable `.path = "../dep"` links in `build.zig.zon`.
        var ti: usize = 0;
        while (ti + 3 < tree.tokens.len) : (ti += 1) {
            const tok: Ast.TokenIndex = @intCast(ti);
            if (tree.tokenTag(tok) == .period and
                tree.tokenTag(tok + 1) == .identifier and
                std.mem.eql(u8, Workspace.stripQuotedIdent(tree.tokenSlice(tok + 1)), "path") and
                tree.tokenTag(tok + 2) == .equal and
                tree.tokenTag(tok + 3) == .string_literal)
            {
                const str_tok = tok + 3;
                const rel = unquoteStringToken(tree, str_tok) orelse continue;
                const dep_build = try arena.print("{s}/build.zig", .{rel});
                const resolved = (try ws.resolveImportPath(arena, doc_id, dep_build, true)) orelse
                    (try ws.resolveImportPath(arena, doc_id, rel, true)) orelse continue;
                try appendResolvedDocLink(arena, doc, tree, str_tok, resolved, rel, &out);
            }
        }
        return out.items;
    }

    if (tree.mode != .zig) return &.{};

    for (1..tree.nodes.len) |ni_usize| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(ni_usize)));
        switch (tree.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma => {},
            else => continue,
        }
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@embedFile")) continue;

        const arg0 = tree.nodeData(node).opt_node_and_opt_node[0].unwrap() orelse continue;
        if (tree.nodeTag(arg0) != .string_literal) continue;
        const str_tok = tree.nodeMainToken(arg0);
        const spec = unquoteStringToken(tree, str_tok) orelse continue;

        // Pure path resolution — zero disk file loading or workspace mutation on `documentLink`!
        const resolved = (try ws.resolveImportPath(arena, doc_id, spec, true)) orelse continue;
        try appendResolvedDocLink(arena, doc, tree, str_tok, resolved, spec, &out);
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
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);

    var out: std.ArrayList(Transport.CodeLens) = .empty;
    for (index.decls) |decl| {
        if (decl.kind != .test_block) continue;
        const has_explicit_name = tree.nodeTag(decl.node) == .test_decl and
            tree.nodeData(decl.node).opt_token_and_node[0] != .none;
        const args: []const []const u8 = if (has_explicit_name) blk: {
            const a = try arena.alloc([]const u8, 2);
            a[0] = doc.uri;
            a[1] = decl.name;
            break :blk a;
        } else blk: {
            const a = try arena.alloc([]const u8, 1);
            a[0] = doc.uri;
            break :blk a;
        };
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

    const sym = (try resolveCallableSymbolAt(ws, doc_id, offset)) orelse return &.{};
    const item = (try declToCallHierarchyItem(arena, ws, sym)) orelse return &.{};
    const out = try arena.alloc(Transport.CallHierarchyItem, 1);
    out[0] = item;
    return out;
}

pub fn incomingCalls(
    arena: Allocator,
    ws: *Workspace,
    doc_id: Workspace.DocId,
    item_pos: Transport.Position,
) ![]Transport.CallHierarchyIncomingCall {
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

    const target_in_std = ws.isStdLibDoc(sym.doc_id);
    const initial_doc_count = ws.docCount();
    for (0..initial_doc_count) |doc_idx| {
        const scan_doc = ws.getDoc(ws.docIdAt(doc_idx));
        if (!canDocReferenceDecl(ws, scan_doc, sym, target_decl, target_in_std)) continue;
        const tree = try ws.ensureAst(scan_doc.id);
        const sidx = try ws.ensureIndex(scan_doc.id);

        for (0..tree.tokens.len) |ti_usize| {
            const ti: Ast.TokenIndex = @intCast(ti_usize);
            if (ti + 1 >= tree.tokens.len or tree.tokenTag(ti + 1) != .l_paren) continue;
            if (scan_doc.id == sym.doc_id and ti == target_decl.name_token) continue;
            if (!try tokenResolvesToDecl(ws, scan_doc.id, tree, ti, target_decl.name, sym)) continue;

            const caller_decl = findEnclosingCallableDecl(sidx, tree.tokenStart(ti)) orelse continue;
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
    doc_id: Workspace.DocId,
    item_pos: Transport.Position,
) ![]Transport.CallHierarchyOutgoingCall {
    const doc = ws.getDoc(doc_id);
    const offset = doc.line_index.positionToByteOffset(doc.source, item_pos);

    const sym = (try resolveCallableSymbolAt(ws, doc_id, offset)) orelse return &.{};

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
        // Exclude calls made inside nested `fn` / `test` declarations.
        if (findEnclosingCallableDecl(index, tok_start) != sym.decl_index) continue;
        const resolved = (try ws.resolveSymbolAtToken(sym.doc_id, ti)) orelse continue;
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

fn resolveCallableSymbolAt(
    ws: *Workspace,
    doc_id: Workspace.DocId,
    byte_offset: u32,
) !?Workspace.SymbolRef {
    // Match `test`, `test "..."`, and decltest `test Foo` headers directly before lexical lookup,
    // since `test Foo` resolves lexically to `Foo` (often a struct/const rather than a callable).
    const tree = try ws.ensureAst(doc_id);
    const index = try ws.ensureIndex(doc_id);
    if (Workspace.findTokenAtOffset(tree, byte_offset)) |tok| {
        for (index.decls, 0..) |d, di| {
            if (d.kind != .test_block) continue;
            if (tok == d.name_token or tok == tree.firstToken(d.node)) {
                return .{
                    .doc_id = doc_id,
                    .decl_index = @fromBackingInt(@as(u32, @intCast(di))),
                };
            }
        }
    }
    if (try ws.resolveSymbolAt(doc_id, byte_offset)) |target| {
        if (target == .decl) return target.decl;
    }
    return null;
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
        .kind = localSymbolKindForDecl(tdoc, ttree, tidx, decl.scope, decl),
        .detail = try common.formatDeclSignature(arena, ttree, decl),
        .uri = tdoc.uri,
        .range = tdoc.nodeRange(decl.node),
        .selectionRange = tdoc.tokenRange(decl.name_token),
    };
}

fn findEnclosingCallableDecl(index: *const Workspace.DocumentIndex, byte_offset: u32) ?Workspace.DeclIndex {
    var cur: ?Workspace.ScopeIndex = Workspace.findScopeAt(index, byte_offset);
    while (cur) |sidx| {
        const s = index.scopes[@backingInt(sidx)];
        if (s.kind == .function or s.kind == .test_decl) {
            if (Workspace.findDeclOwningScope(index, sidx)) |didx| return didx;
        }
        cur = s.parent.unwrap();
    }
    return null;
}

test "features.navigation: Zig documentSymbols hierarchy, references exclude decl, cross-file incomingCalls, multi-cursor selectionRange" {
    const test_util = @import("../test_util.zig");
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const lib_fixture = try test_util.parseCursor(gpa,
        \\pub const Config = struct {
        \\    port: u16,
        \\    pub fn init(p: u16) Config {
        \\        return .{ .port = p };
        \\    }
        \\};
        \\pub fn <|>compute(c: Config) u16 {
        \\    return c.port;
        \\}
    , "<|>");
    defer lib_fixture.deinit(gpa);

    const app_src =
        \\const lib = @import("lib.zig");
        \\pub fn run() u16 {
        \\    const cfg = lib.Config.init(8080);
        \\    return lib.compute(cfg);
        \\}
    ;
    const lib_id = try ws.openDocument("file:///tmp/nav_pkg/lib.zig", 1, lib_fixture.source);
    const app_id = try ws.openDocument("file:///tmp/nav_pkg/app.zig", 1, app_src);

    // 1. Ordinary `.zig` documentSymbols returns nested struct -> field/method + top-level function.
    const syms = try documentSymbols(arena, &ws, lib_id);
    try std.testing.expectEqual(@as(usize, 2), syms.len);
    try std.testing.expectEqualStrings("Config", syms[0].name);
    try std.testing.expectEqual(Transport.SymbolKind.@"struct", syms[0].kind);
    const children = syms[0].children.?;
    try std.testing.expectEqual(@as(usize, 2), children.len);
    try std.testing.expectEqualStrings("port", children[0].name);
    try std.testing.expectEqualStrings("init", children[1].name);
    try std.testing.expectEqualStrings("compute", syms[1].name);
    try std.testing.expectEqual(Transport.SymbolKind.function, syms[1].kind);

    // 2. references(..., include_decl = false) excludes the declaration itself while keeping call sites.
    const lib_doc = ws.getDoc(lib_id);
    const compute_pos = lib_doc.line_index.byteOffsetToPosition(lib_doc.source, lib_fixture.offset);
    const refs_with = try references(arena, &ws, lib_id, compute_pos, true);
    const refs_without = try references(arena, &ws, lib_id, compute_pos, false);
    try std.testing.expectEqual(refs_with.len - 1, refs_without.len);
    try std.testing.expectEqual(@as(usize, 1), refs_without.len);
    try std.testing.expectEqualStrings("file:///tmp/nav_pkg/app.zig", refs_without[0].uri);

    // 3. Cross-file incomingCalls finds `run()` in `app.zig` calling `compute()` in `lib.zig`.
    const prep = try prepareCallHierarchy(arena, &ws, lib_id, compute_pos);
    try std.testing.expectEqual(@as(usize, 1), prep.len);
    const incoming = try incomingCalls(arena, &ws, lib_id, compute_pos);
    try std.testing.expectEqual(@as(usize, 1), incoming.len);
    try std.testing.expectEqualStrings("run", incoming[0].from.name);
    try std.testing.expectEqualStrings("file:///tmp/nav_pkg/app.zig", incoming[0].from.uri);

    // 4. Multi-cursor selectionRange returns one parent chain per requested position.
    const app_doc = ws.getDoc(app_id);
    const p1 = app_doc.line_index.byteOffsetToPosition(app_src, @intCast(std.mem.find(u8, app_src, "8080").?));
    const p2 = app_doc.line_index.byteOffsetToPosition(app_src, @intCast(std.mem.find(u8, app_src, "compute").?));
    const sel = try selectionRange(arena, &ws, app_id, &.{ p1, p2 });
    try std.testing.expectEqual(@as(usize, 2), sel.len);
    try std.testing.expect(sel[0].parent != null);
    try std.testing.expect(sel[1].parent != null);
}

test "features.navigation: rename safety (keywords, stdlib, collisions, shadowing, field keyword quoting, quoted @\"type\")" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    try ws.setStdDir("/fake/std");
    // 3. rename rejects Zig keywords, `_`, and stdlib declarations.
    const ren_src = "pub const val = 1;\n";
    const ren_id = try ws.openDocument("file:///tmp/r5_ren.zig", 1, ren_src);
    try std.testing.expectEqual(@as(?[]Transport.FileEdits, null), try rename(arena, &ws, ren_id, .{ .line = 0, .character = 11 }, "const"));
    try std.testing.expectEqual(@as(?[]Transport.FileEdits, null), try rename(arena, &ws, ren_id, .{ .line = 0, .character = 11 }, "_"));
    const std_id = try ws.openDocument("file:///fake/std/demo.zig", 1, "pub const std_sym = 1;\n");
    try std.testing.expectEqual(@as(?Transport.PrepareRenameResult, null), try prepareRename(arena, &ws, std_id, .{ .line = 0, .character = 12 }));
    try std.testing.expectEqual(@as(?[]Transport.FileEdits, null), try rename(arena, &ws, std_id, .{ .line = 0, .character = 12 }, "renamed"));

    // 8. Quoted `@"type"` works across references, rename, documentHighlight, and captures!
    {
        const uri = "file:///tmp/r5_quoted.zig";
        const src =
            \\pub fn f(opt: ?u32) u32 {
            \\    const @"type": u32 = 1;
            \\    if (opt) |@"error"| return @"error" + @"type";
            \\    return @"type";
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const doc = ws.getDoc(id);
        const off: u32 = @intCast(std.mem.find(u8, src, "@\"type\"").?);
        const pos = doc.line_index.byteOffsetToPosition(src, off);
        const refs = try references(arena, &ws, id, pos, true);
        try std.testing.expectEqual(@as(usize, 3), refs.len);
        const hls = try documentHighlight(arena, &ws, id, pos);
        try std.testing.expectEqual(@as(usize, 3), hls.len);
        const ren = (try rename(arena, &ws, id, pos, "@\"kind\"")).?;
        try std.testing.expectEqual(@as(usize, 3), ren[0].edits.len);
    }

    // 4. `rename` rejects duplicate declaration & lexical shadowing, while auto-quoting keyword names on struct/enum fields
    {
        var ren_ws = Workspace.init(gpa, null);
        defer ren_ws.deinit();
        const src =
            \\pub const Packet = struct {
            \\    code: u32,
            \\    existing: u32,
            \\};
            \\pub const outer_val: u32 = 10;
            \\pub const sibling_val: u32 = 20;
            \\pub fn useIt() u32 {
            \\    const inner_shadow: u32 = 99;
            \\    _ = inner_shadow;
            \\    return outer_val;
            \\}
            \\
        ;
        const id = try ren_ws.openDocument("file:///tmp/rename_safety.zig", 1, src);
        const doc = ren_ws.getDoc(id);

        // Duplicate top-level decl `outer_val` -> `sibling_val` rejected!
        const outer_off: u32 = @intCast(std.mem.find(u8, src, "outer_val: u32").?);
        const dup_res = try rename(arena, &ren_ws, id, doc.line_index.byteOffsetToPosition(src, outer_off), "sibling_val");
        try std.testing.expect(dup_res == null);

        // Lexical shadowing `outer_val` -> `inner_shadow` rejected because `useIt()` has local `inner_shadow`!
        const shadow_res = try rename(arena, &ren_ws, id, doc.line_index.byteOffsetToPosition(src, outer_off), "inner_shadow");
        try std.testing.expect(shadow_res == null);

        // Duplicate struct field `code` -> `existing` rejected!
        const field_off: u32 = @intCast(std.mem.find(u8, src, "code: u32").?);
        const dup_field = try rename(arena, &ren_ws, id, doc.line_index.byteOffsetToPosition(src, field_off), "existing");
        try std.testing.expect(dup_field == null);

        // Keyword rename on struct field `code` -> `"error"` auto-quotes to `@"error"`!
        const kw_field = (try rename(arena, &ren_ws, id, doc.line_index.byteOffsetToPosition(src, field_off), "error")).?;
        try std.testing.expectEqual(@as(usize, 1), kw_field.len);
        try std.testing.expectEqualStrings("@\"error\"", kw_field[0].edits[0].newText);
    }
}

test "features.navigation: outgoingCalls excludes nested fns and test block callHierarchy" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    // 4. outgoingCalls excludes calls inside nested `fn` declarations.
    const call_src =
        \\pub fn innerTarget() void {}
        \\pub fn outerTarget() void {}
        \\pub fn outer() void {
        \\    const Helper = struct {
        \\        fn nested() void { innerTarget(); }
        \\    };
        \\    _ = Helper;
        \\    outerTarget();
        \\}
    ;
    const call_id = try ws.openDocument("file:///tmp/r5_calls.zig", 1, call_src);
    const out_calls = try outgoingCalls(arena, &ws, call_id, .{ .line = 2, .character = 8 });
    try std.testing.expectEqual(@as(usize, 1), out_calls.len);
    try std.testing.expectEqualStrings("outerTarget", out_calls[0].to.name);

    // 9. Call hierarchy on `test "..."` block discovers outgoing calls.
    {
        const uri = "file:///tmp/r5_test_ch.zig";
        const src =
            \\fn helper() void {}
            \\test "my unit test" {
            \\    helper();
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const prep = try prepareCallHierarchy(arena, &ws, id, .{ .line = 1, .character = 6 });
        try std.testing.expectEqual(@as(usize, 1), prep.len);
        const outs = try outgoingCalls(arena, &ws, id, .{ .line = 1, .character = 6 });
        try std.testing.expectEqual(@as(usize, 1), outs.len);
        try std.testing.expectEqualStrings("helper", outs[0].to.name);

        // Decltest `test Widget {}` preserves both `definition` on `Widget` and `prepareCallHierarchy`/`outgoingCalls`.
        const dt_src =
            \\test Widget {
            \\    var w: Widget = .{};
            \\    w.run();
            \\}
            \\pub const Widget = struct {
            \\    pub fn run(self: *Widget) void { _ = self; }
            \\};
        ;
        const dt_id = try ws.openDocument("file:///tmp/decltest_ch.zig", 1, dt_src);
        const dt_pos: Transport.Position = .{ .line = 0, .character = 5 };
        try std.testing.expectEqual(@as(u32, 4), (try definition(&ws, dt_id, dt_pos)).?.range.start.line);
        const dt_items = try prepareCallHierarchy(arena, &ws, dt_id, dt_pos);
        try std.testing.expectEqual(@as(usize, 1), dt_items.len);
        try std.testing.expectEqual(Transport.SymbolKind.function, dt_items[0].kind);
        const dt_out = try outgoingCalls(arena, &ws, dt_id, dt_items[0].selectionRange.start);
        try std.testing.expectEqual(@as(usize, 1), dt_out.len);
        try std.testing.expectEqualStrings("run", dt_out[0].to.name);
    }
}

test "features.navigation: workspaceSymbols ranking, .zon documentLink, and unnamed test codeLens" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. `workspaceSymbols` ranks Exact > Prefix > Subsequence and excludes function-local decls.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        _ = try ws.openDocument("file:///tmp/r7_ws1.zig", 1,
            \\pub const MyUserRecord = struct {};
            \\pub const User = struct {};
            \\pub const UserService = struct {};
            \\pub fn helper() void {
            \\    const UserLocal = 1;
            \\    _ = UserLocal;
            \\}
            \\
        );
        const syms = try workspaceSymbols(arena, &ws, "User");
        try std.testing.expectEqual(@as(usize, 3), syms.len);
        try std.testing.expectEqualStrings("User", syms[0].name);
        try std.testing.expectEqualStrings("UserService", syms[1].name);
        try std.testing.expectEqualStrings("MyUserRecord", syms[2].name);
    }

    // 5. `.zon` `documentLink` resolves `.path = "dep"` to existing sibling directory/build.zig
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_abs = try @import("../test_util.zig").tmpDirRealPath(gpa, io, &tmp);
        defer gpa.free(tmp_abs);

        try tmp.dir.createDirPath(io, "sub_dep");
        try tmp.dir.writeFile(io, .{ .sub_path = "sub_dep/build.zig", .data = "pub fn build() void {}\n" });
        const zon_abs = try std.Io.Dir.path.resolve(gpa, &.{ tmp_abs, "build.zig.zon" });
        defer gpa.free(zon_abs);
        const zon_uri = try Transport.pathToUri(gpa, zon_abs);
        defer gpa.free(zon_uri);

        var ws = Workspace.init(gpa, io);
        defer ws.deinit();
        const zid = try ws.openDocument(zon_uri, 1,
            \\.{
            \\    .name = .demo,
            \\    .dependencies = .{
            \\        .sub = .{ .path = "sub_dep" },
            \\    },
            \\}
            \\
        );
        const links = try documentLink(arena, &ws, zid);
        try std.testing.expectEqual(@as(usize, 1), links.len);
        try std.testing.expect(std.mem.endsWith(u8, links[0].target.?, "sub_dep/build.zig"));
    }

    // Unnamed `test {}` codeLens omits filter arg while named test includes filter arg.
    {
        var lws = Workspace.init(gpa, null);
        defer lws.deinit();
        const lsrc =
            \\pub fn demo() void {}
            \\test { demo(); }
            \\test "named case" { demo(); }
        ;
        const lid = try lws.openDocument("file:///tmp/lens_unnamed.zig", 1, lsrc);
        const lenses = try codeLens(arena, &lws, lid);
        try std.testing.expectEqual(@as(usize, 2), lenses.len);
        try std.testing.expectEqual(@as(usize, 1), lenses[0].command.?.arguments.?.len);
        try std.testing.expectEqual(@as(usize, 2), lenses[1].command.?.arguments.?.len);
        try std.testing.expectEqualStrings("named case", lenses[1].command.?.arguments.?[1]);
    }
}

test "features.navigation: typeDefinition, prepareRename, documentHighlight, foldingRange, selectionRange, and .zon documentSymbols" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. typeDefinition, prepareRename, documentHighlight (read/write), foldingRange, selectionRange.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const src =
            \\// Header comment line 1
            \\// Header comment line 2
            \\pub const Point = struct {
            \\    x: i32,
            \\    y: i32,
            \\    pub fn origin() Point {
            \\        return .{ .x = 0, .y = 0 };
            \\    }
            \\    pub fn scale(self: Point, factor: i32) Point {
            \\        return .{ .x = self.x * factor, .y = self.y * factor };
            \\    }
            \\};
            \\pub fn demo() i32 {
            \\    const p = Point.origin();
            \\    var total: i32 = 10;
            \\    total = total + p.scale(2).x;
            \\    return total;
            \\}
        ;
        const id = try ws.openDocument("file:///tmp/nav_core.zig", 1, src);
        const doc = ws.getDoc(id);

        // typeDefinition on `p` jumps to `Point` declaration (line 2).
        const p_off: u32 = @intCast(std.mem.find(u8, src, "p.scale").?);
        const tdef = (try typeDefinition(&ws, id, doc.line_index.byteOffsetToPosition(src, p_off))).?;
        try std.testing.expectEqual(@as(u32, 2), tdef.range.start.line);

        // prepareRename on `total` succeeds; on primitive `i32` returns null.
        const total_off: u32 = @intCast(std.mem.find(u8, src, "var total").? + 4);
        const prep = (try prepareRename(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, total_off))).?;
        try std.testing.expectEqualStrings("total", prep.placeholder);
        const i32_off: u32 = @intCast(std.mem.find(u8, src, "i32").?);
        try std.testing.expectEqual(@as(?Transport.PrepareRenameResult, null), try prepareRename(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, i32_off)));

        // documentHighlight on `total` distinguishes 2 writes and 2 reads.
        const hls = try documentHighlight(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, total_off));
        var writes: usize = 0;
        var reads: usize = 0;
        for (hls) |hl| {
            if (hl.kind == .write) writes += 1;
            if (hl.kind == .read) reads += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), writes);
        try std.testing.expectEqual(@as(usize, 2), reads);

        // foldingRange finds comment block + struct.
        const folds = try foldingRange(arena, &ws, id);
        var saw_comment_fold = false;
        var saw_struct_fold = false;
        for (folds) |f| {
            if (f.kind != null and std.mem.eql(u8, f.kind.?, "comment") and f.startLine == 0 and f.endLine == 1) saw_comment_fold = true;
            if (f.startLine == 2 and f.endLine == 11) saw_struct_fold = true;
        }
        try std.testing.expect(saw_comment_fold and saw_struct_fold);
    }

    // 2. `.zon` hierarchical `documentSymbols` with range enclosing selectionRange.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const zon_src =
            \\.{
            \\    .name = .demo,
            \\    .version = "0.1.0",
            \\    .dependencies = .{
            \\        .foo = .{
            \\            .path = "../foo",
            \\        },
            \\    },
            \\}
        ;
        const zon_id = try ws.openDocument("file:///tmp/build.zig.zon", 1, zon_src);
        const zon_syms = try documentSymbols(arena, &ws, zon_id);
        try std.testing.expect(zon_syms.len >= 3);
        var saw_deps_nested_path = false;
        for (zon_syms) |sym| {
            try std.testing.expect(sym.range.start.line <= sym.selectionRange.start.line);
            if (std.mem.eql(u8, sym.name, "dependencies")) {
                const deps_children = sym.children orelse continue;
                for (deps_children) |dep| {
                    if (std.mem.eql(u8, dep.name, "foo")) {
                        const foo_children = dep.children orelse continue;
                        for (foo_children) |fc| {
                            if (std.mem.eql(u8, fc.name, "path")) saw_deps_nested_path = true;
                        }
                    }
                }
            }
        }
        try std.testing.expect(saw_deps_nested_path);
    }
}

test "features.navigation: documentLink (@embedFile only), callHierarchy incoming+outgoing, and references lazy-load safety" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. documentLink emits @embedFile links (leaving @import to definition) and callHierarchy tracks incoming + outgoing.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        try ws.setStdDir("/opt/zig/std");
        _ = try ws.setBuildRootModuleGraph("/tmp", &.{}, &.{
            .{ .name = "helper", .root_source_path = "/tmp/helper.zig" },
        }, &.{});
        const src =
            \\const std = @import("std");
            \\const helper = @import("helper");
            \\const data = @embedFile("data.txt");
            \\pub fn leaf(v: i32) i32 { return v + 1; }
            \\pub fn mid(a: i32) i32 { return leaf(a) + leaf(a + 1); }
            \\pub fn entry() i32 { return mid(10); }
        ;
        const id = try ws.openDocument("file:///tmp/nav_ch.zig", 1, src);
        const doc = ws.getDoc(id);

        const links = try documentLink(arena, &ws, id);
        try std.testing.expectEqual(@as(usize, 1), links.len);
        try std.testing.expectEqualStrings("file:///tmp/data.txt", links[0].target.?);

        const mid_off: u32 = @intCast(std.mem.find(u8, src, "pub fn mid").? + "pub fn ".len);
        const items = try prepareCallHierarchy(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, mid_off));
        try std.testing.expectEqual(@as(usize, 1), items.len);
        try std.testing.expectEqualStrings("mid", items[0].name);

        const incoming = try incomingCalls(arena, &ws, ws.findByUri(items[0].uri).?, items[0].selectionRange.start);
        try std.testing.expectEqual(@as(usize, 1), incoming.len);
        try std.testing.expectEqualStrings("entry", incoming[0].from.name);
        try std.testing.expectEqual(@as(usize, 1), incoming[0].fromRanges.len);

        const outgoing = try outgoingCalls(arena, &ws, ws.findByUri(items[0].uri).?, items[0].selectionRange.start);
        try std.testing.expectEqual(@as(usize, 1), outgoing.len);
        try std.testing.expectEqualStrings("leaf", outgoing[0].to.name);
        try std.testing.expectEqual(@as(usize, 2), outgoing[0].fromRanges.len);
    }

    // 2. references does not UAF when lazy @import loading reallocates ws.docs.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();

        const target_src = "pub fn ping() void {}\n";
        const a_src = "const t = @import(\"target.zig\");\npub fn runA() void { t.ping(); }\n";
        const b_src = "const extra1 = @import(\"extra1.zig\");\nconst t = @import(\"target.zig\");\npub fn runB() void { _ = extra1.v; t.ping(); }\n";
        try tmp.dir.writeFile(io, .{ .sub_path = "target.zig", .data = target_src });
        try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = a_src });
        try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = b_src });
        try tmp.dir.writeFile(io, .{ .sub_path = "extra1.zig", .data = "pub const v: i32 = 1;\n" });

        const root_path = try @import("../test_util.zig").tmpDirRealPath(gpa, io, &tmp);
        defer gpa.free(root_path);

        var ws = Workspace.init(gpa, io);
        defer ws.deinit();
        try ws.setRootPath(root_path);

        const target_path = try std.Io.Dir.path.resolve(gpa, &.{ root_path, "target.zig" });
        defer gpa.free(target_path);
        const a_path = try std.Io.Dir.path.resolve(gpa, &.{ root_path, "a.zig" });
        defer gpa.free(a_path);
        const b_path = try std.Io.Dir.path.resolve(gpa, &.{ root_path, "b.zig" });
        defer gpa.free(b_path);
        const target_uri = try Transport.pathToUri(gpa, target_path);
        defer gpa.free(target_uri);
        const a_uri = try Transport.pathToUri(gpa, a_path);
        defer gpa.free(a_uri);
        const b_uri = try Transport.pathToUri(gpa, b_path);
        defer gpa.free(b_uri);

        // Open target, a, b — leaving extra1.zig unloaded so references() triggers lazy disk load & realloc.
        const target_id = try ws.openDocument(target_uri, 1, target_src);
        _ = try ws.openDocument(a_uri, 1, a_src);
        _ = try ws.openDocument(b_uri, 1, b_src);

        const locs = try references(arena, &ws, target_id, .{ .line = 0, .character = 7 }, true);
        try std.testing.expect(locs.len >= 3);
    }
}

test "features.navigation: documentSymbols classifies imports, tests, methods, error sets, unions, opaques, aliases, and details" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\const Self = @This();
        \\const max_bytes: usize = 1024;
        \\gpa: Allocator,
        \\pub fn init(gpa: Allocator) Self {
        \\    return .{ .gpa = gpa };
        \\}
        \\pub fn deinit(self: *Self) void {
        \\    _ = self;
        \\}
        \\pub const ReadError = error{
        \\    InvalidHeader,
        \\    EndOfStream,
        \\};
        \\pub const AnyError = ReadError || error{Other};
        \\pub const Tagged = union(enum) {
        \\    int: i64,
        \\    str: []const u8,
        \\};
        \\pub const Bare = union {
        \\    raw: u32,
        \\};
        \\pub const Handle = opaque {};
        \\pub const Flags = packed struct(u8) {
        \\    ok: bool,
        \\    _pad: u7 = 0,
        \\};
        \\pub const Code = enum(u8) {
        \\    ok = 0,
        \\};
        \\pub const CodeAlias = Code;
        \\pub const PubSelf = @This();
        \\pub const PubAllocator = std.mem.Allocator;
        \\pub const InitAlias = init;
        \\test "named case" {}
        \\test Self {}
        \\test {}
    ;

    const doc_id = try ws.openDocument("file:///tmp/Transport.zig", 1, src);
    const syms = try documentSymbols(arena, &ws, doc_id);

    const findSym = struct {
        fn byName(list: []const Transport.DocumentSymbol, name: []const u8) ?Transport.DocumentSymbol {
            for (list) |s| {
                if (std.mem.eql(u8, s.name, name)) return s;
            }
            return null;
        }
    }.byName;

    // 1. Imports -> package with `@import("...")` detail so IDEs can filter imports separately from constants.
    const s_std = findSym(syms, "std").?;
    try std.testing.expectEqual(Transport.SymbolKind.package, s_std.kind);
    try std.testing.expectEqualStrings("@import(\"std\")", s_std.detail.?);

    // 2. Private aliases (`Allocator`, `Self`) stay constant; public re-exports get semantic struct/enum/function kinds.
    const s_alloc = findSym(syms, "Allocator").?;
    try std.testing.expectEqual(Transport.SymbolKind.constant, s_alloc.kind);
    try std.testing.expectEqualStrings("std.mem.Allocator", s_alloc.detail.?);

    const s_self = findSym(syms, "Self").?;
    try std.testing.expectEqual(Transport.SymbolKind.constant, s_self.kind);
    try std.testing.expectEqualStrings("@This()", s_self.detail.?);

    const s_pub_alloc = findSym(syms, "PubAllocator").?;
    try std.testing.expectEqual(Transport.SymbolKind.@"struct", s_pub_alloc.kind);
    try std.testing.expectEqualStrings("std.mem.Allocator", s_pub_alloc.detail.?);

    const s_pub_self = findSym(syms, "PubSelf").?;
    try std.testing.expectEqual(Transport.SymbolKind.@"struct", s_pub_self.kind);
    try std.testing.expectEqualStrings("@This()", s_pub_self.detail.?);

    const s_init_alias = findSym(syms, "InitAlias").?;
    try std.testing.expectEqual(Transport.SymbolKind.function, s_init_alias.kind);
    try std.testing.expectEqualStrings("init", s_init_alias.detail.?);

    const s_max = findSym(syms, "max_bytes").?;
    try std.testing.expectEqual(Transport.SymbolKind.constant, s_max.kind);
    try std.testing.expectEqualStrings("usize", s_max.detail.?);

    const s_code_alias = findSym(syms, "CodeAlias").?;
    try std.testing.expectEqual(Transport.SymbolKind.@"enum", s_code_alias.kind);
    try std.testing.expectEqualStrings("Code", s_code_alias.detail.?);

    // 3. Field detail + function vs instance method distinction.
    const s_gpa = findSym(syms, "gpa").?;
    try std.testing.expectEqual(Transport.SymbolKind.field, s_gpa.kind);
    try std.testing.expectEqualStrings("Allocator", s_gpa.detail.?);

    const s_init = findSym(syms, "init").?;
    try std.testing.expectEqual(Transport.SymbolKind.function, s_init.kind);
    try std.testing.expectEqualStrings("(gpa: Allocator) Self", s_init.detail.?);

    const s_deinit = findSym(syms, "deinit").?;
    try std.testing.expectEqual(Transport.SymbolKind.method, s_deinit.kind);
    try std.testing.expectEqualStrings("(self: *Self) void", s_deinit.detail.?);

    // 4. Error sets -> enum + expanded enum_member children with exact token ranges.
    const s_err = findSym(syms, "ReadError").?;
    try std.testing.expectEqual(Transport.SymbolKind.@"enum", s_err.kind);
    try std.testing.expectEqualStrings("error set", s_err.detail.?);
    const err_children = s_err.children.?;
    try std.testing.expectEqual(@as(usize, 2), err_children.len);
    try std.testing.expectEqualStrings("InvalidHeader", err_children[0].name);
    try std.testing.expectEqual(Transport.SymbolKind.enum_member, err_children[0].kind);
    try std.testing.expectEqual(err_children[0].selectionRange, err_children[0].range);
    try std.testing.expectEqualStrings("EndOfStream", err_children[1].name);

    const s_any_err = findSym(syms, "AnyError").?;
    try std.testing.expectEqual(Transport.SymbolKind.@"enum", s_any_err.kind);

    // 5. Tagged union -> enum, bare union / opaque -> struct, container headers in detail.
    const s_tagged = findSym(syms, "Tagged").?;
    try std.testing.expectEqual(Transport.SymbolKind.@"enum", s_tagged.kind);
    try std.testing.expectEqualStrings("union(enum)", s_tagged.detail.?);

    const s_bare = findSym(syms, "Bare").?;
    try std.testing.expectEqual(Transport.SymbolKind.@"struct", s_bare.kind);
    try std.testing.expectEqualStrings("union", s_bare.detail.?);

    const s_handle = findSym(syms, "Handle").?;
    try std.testing.expectEqual(Transport.SymbolKind.@"struct", s_handle.kind);
    try std.testing.expectEqualStrings("opaque", s_handle.detail.?);

    const s_flags = findSym(syms, "Flags").?;
    try std.testing.expectEqual(Transport.SymbolKind.@"struct", s_flags.kind);
    try std.testing.expectEqualStrings("packed struct(u8)", s_flags.detail.?);

    const s_code = findSym(syms, "Code").?;
    try std.testing.expectEqual(Transport.SymbolKind.@"enum", s_code.kind);
    try std.testing.expectEqualStrings("enum(u8)", s_code.detail.?);

    // 6. Test blocks -> function kind + explicit `test` prefix in display name (no missing Event icon).
    const s_test_named = findSym(syms, "test \"named case\"").?;
    try std.testing.expectEqual(Transport.SymbolKind.function, s_test_named.kind);
    try std.testing.expect(s_test_named.detail == null);

    const s_test_decl = findSym(syms, "test Self").?;
    try std.testing.expectEqual(Transport.SymbolKind.function, s_test_decl.kind);

    const s_test_anon = findSym(syms, "test").?;
    try std.testing.expectEqual(Transport.SymbolKind.function, s_test_anon.kind);
}

test "features.navigation: P0-P2 method accuracy, AST fn details, field/enum/zon details, and generic container children" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const findSym = struct {
        fn byName(list: []const Transport.DocumentSymbol, name: []const u8) ?Transport.DocumentSymbol {
            for (list) |s| {
                if (std.mem.eql(u8, s.name, name)) return s;
            }
            return null;
        }
    }.byName;

    // 1. P0: Pure namespace file (`sema_helper.zig`) with `self: *Store` & `anytype` must NOT be misclassified as method.
    {
        const ns_src =
            \\const Store = @import("store.zig");
            \\pub fn resolve(self: *Store) void { _ = self; }
            \\pub fn dump(self: anytype) void { _ = self; }
            \\pub fn chained(
            \\    // allocator comment must not leak
            \\    gpa: Store,
            \\    extra_arg_one: u64,
            \\    extra_arg_two: u64,
            \\    extra_arg_three: u64,
            \\) !u32 {
            \\    _ = .{ gpa, extra_arg_one, extra_arg_two, extra_arg_three };
            \\    return 0;
            \\}
        ;
        const ns_id = try ws.openDocument("file:///tmp/sema_helper.zig", 1, ns_src);
        const syms = try documentSymbols(arena, &ws, ns_id);

        try std.testing.expectEqual(Transport.SymbolKind.function, findSym(syms, "resolve").?.kind);
        try std.testing.expectEqual(Transport.SymbolKind.function, findSym(syms, "dump").?.kind);

        const s_chained = findSym(syms, "chained").?;
        try std.testing.expectEqual(Transport.SymbolKind.function, s_chained.kind);
        const det = s_chained.detail.?;
        try std.testing.expect(std.mem.find(u8, det, "comment") == null);
        try std.testing.expect(std.mem.endsWith(u8, det, ") !u32"));
        try std.testing.expect(std.mem.find(u8, det, "...") != null);
    }

    // 2. P0: Nested struct referencing outer `Self`, shadowed file stem (`Point.zig`), and qualified/chained receivers.
    {
        const pt_src =
            \\pub const Point = struct {
            \\    const Self = @This();
            \\    const Alias = Self;
            \\    x: i32 = 0,
            \\    comptime tag: u8 = 1,
            \\    pub fn move(self: *Alias) void { _ = self; }
            \\    pub const Inner = struct {
            \\        pub fn fromOuter(parent: *Self) Inner { _ = parent; return .{}; }
            \\        pub fn touch(self: *Point.Inner) void { _ = self; }
            \\    };
            \\};
            \\pub fn distance(p: Point) i32 { return p.x; }
        ;
        const pt_id = try ws.openDocument("file:///tmp/Point.zig", 1, pt_src);
        const syms = try documentSymbols(arena, &ws, pt_id);

        // `Point.zig` defines nested `pub const Point`, so top-level `distance(p: Point)` is a function, not a file method.
        try std.testing.expectEqual(Transport.SymbolKind.function, findSym(syms, "distance").?.kind);

        const pt_children = findSym(syms, "Point").?.children.?;
        try std.testing.expectEqual(Transport.SymbolKind.method, findSym(pt_children, "move").?.kind);
        try std.testing.expectEqualStrings("i32 = 0", findSym(pt_children, "x").?.detail.?);
        try std.testing.expectEqualStrings("comptime u8 = 1", findSym(pt_children, "tag").?.detail.?);

        const inner_children = findSym(pt_children, "Inner").?.children.?;
        // `fromOuter(parent: *Self)` takes outer `Point` (`Self`), NOT `Inner` -> function.
        try std.testing.expectEqual(Transport.SymbolKind.function, findSym(inner_children, "fromOuter").?.kind);
        // `touch(self: *Point.Inner)` takes qualified `Inner` -> method.
        try std.testing.expectEqual(Transport.SymbolKind.method, findSym(inner_children, "touch").?.kind);
    }

    // 3. P1 + P2: Enum explicit values, `.zon` scalar details, and generic type constructor container children.
    {
        const gen_src =
            \\pub const ErrCode = enum(i32) {
            \\    parse_error = -32700,
            \\    ok,
            \\};
            \\pub fn Box(comptime T: type) type {
            \\    return struct {
            \\        const Self = @This();
            \\        value: T,
            \\        pub fn init(v: T) Self { return .{ .value = v }; }
            \\        pub fn get(self: *const Box(T)) T { return self.value; }
            \\    };
            \\}
            \\pub fn NamedBox(comptime T: type) type {
            \\    const Impl = struct {
            \\        item: T,
            \\        pub fn peek(self: Impl) T { return self.item; }
            \\    };
            \\    return Impl;
            \\}
        ;
        const gen_id = try ws.openDocument("file:///tmp/generics.zig", 1, gen_src);
        const syms = try documentSymbols(arena, &ws, gen_id);

        const ec_children = findSym(syms, "ErrCode").?.children.?;
        try std.testing.expectEqualStrings("= -32700", findSym(ec_children, "parse_error").?.detail.?);
        try std.testing.expect(findSym(ec_children, "ok").?.detail == null);

        const box_sym = findSym(syms, "Box").?;
        try std.testing.expectEqual(Transport.SymbolKind.function, box_sym.kind);
        const box_children = box_sym.children.?;
        try std.testing.expectEqual(Transport.SymbolKind.field, findSym(box_children, "value").?.kind);
        try std.testing.expectEqual(Transport.SymbolKind.function, findSym(box_children, "init").?.kind);
        try std.testing.expectEqual(Transport.SymbolKind.method, findSym(box_children, "get").?.kind);

        const nbox_children = findSym(syms, "NamedBox").?.children.?;
        try std.testing.expectEqual(Transport.SymbolKind.field, findSym(nbox_children, "item").?.kind);
        try std.testing.expectEqual(Transport.SymbolKind.method, findSym(nbox_children, "peek").?.kind);

        const zon_src =
            \\.{
            \\    .name = .demo,
            \\    .version = "0.1.0",
            \\    .dependencies = .{
            \\        .foo = .{
            \\            .path = "../foo",
            \\        },
            \\    },
            \\}
        ;
        const zon_id = try ws.openDocument("file:///tmp/detail_check.zig.zon", 1, zon_src);
        const zon_syms = try documentSymbols(arena, &ws, zon_id);
        try std.testing.expectEqualStrings(".demo", findSym(zon_syms, "name").?.detail.?);
        try std.testing.expectEqualStrings("\"0.1.0\"", findSym(zon_syms, "version").?.detail.?);
        try std.testing.expect(findSym(zon_syms, "dependencies").?.detail == null);
    }
}

test "features.navigation: inline container fields, error-recovered ranges, comptime, ZON kinds, capabilities, and workspaceSymbols" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const findSym = struct {
        fn byName(list: []const Transport.DocumentSymbol, name: []const u8) ?Transport.DocumentSymbol {
            for (list) |s| {
                if (std.mem.eql(u8, s.name, name)) return s;
            }
            return null;
        }
    }.byName;

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    // 1. P0-1 + P1-3: Inline struct/packed-struct/error-set fields, constant/var details, comptime block, deprecated doc tag.
    {
        const src =
            \\const std = @import("std");
            \\const MyList = std.ArrayList(u8);
            \\const tags = [_][]const u8{ "a", "b" };
            \\const retries = 3;
            \\var counter = 0;
            \\pub const Report = union(enum) {
            \\    full: struct {
            \\        resultId: []const u8,
            \\        items: []const u8,
            \\    },
            \\    bits: packed struct(u16) {
            \\        lo: u8,
            \\        hi: u8,
            \\    },
            \\    err: error{ A, B },
            \\};
            \\/// Deprecated: use `newApi` instead.
            \\pub fn oldApi() void {}
            \\comptime {
            \\    _ = retries;
            \\}
            \\test "hidden from workspaceSymbols" {}
        ;
        const doc_id = try ws.openDocument("file:///tmp/outline_ext.zig", 1, src);
        const syms = try documentSymbolsWithOptions(arena, &ws, doc_id, .{
            .support_deprecated_tag = true,
        });

        // Inline container fields expose clean header detail + nested children (no body dump).
        const rep = findSym(syms, "Report").?;
        const rep_children = rep.children.?;
        const full = findSym(rep_children, "full").?;
        try std.testing.expectEqual(Transport.SymbolKind.field, full.kind);
        try std.testing.expectEqualStrings("struct", full.detail.?);
        const full_children = full.children.?;
        try std.testing.expectEqual(@as(usize, 2), full_children.len);
        try std.testing.expectEqualStrings("resultId", full_children[0].name);
        try std.testing.expectEqualStrings("items", full_children[1].name);

        const bits = findSym(rep_children, "bits").?;
        try std.testing.expectEqualStrings("packed struct(u16)", bits.detail.?);
        try std.testing.expectEqual(@as(usize, 2), bits.children.?.len);

        const err_f = findSym(rep_children, "err").?;
        try std.testing.expectEqualStrings("error set", err_f.detail.?);
        try std.testing.expectEqual(@as(usize, 2), err_f.children.?.len);
        try std.testing.expectEqual(Transport.SymbolKind.enum_member, err_f.children.?[0].kind);

        // Constant / generic alias / array init / scalar details.
        try std.testing.expectEqualStrings("std.ArrayList(u8)", findSym(syms, "MyList").?.detail.?);
        try std.testing.expectEqualStrings("[_][]const u8", findSym(syms, "tags").?.detail.?);
        try std.testing.expectEqualStrings("= 3", findSym(syms, "retries").?.detail.?);
        try std.testing.expectEqualStrings("= 0", findSym(syms, "counter").?.detail.?);

        // Top-level comptime block appears in outline.
        const s_ct = findSym(syms, "comptime").?;
        try std.testing.expectEqual(Transport.SymbolKind.function, s_ct.kind);

        // Deprecated tag emitted only when client supports it.
        const s_old = findSym(syms, "oldApi").?;
        try std.testing.expectEqual(@as(usize, 1), s_old.tags.?.len);
        try std.testing.expectEqual(Transport.SymbolTag.deprecated, s_old.tags.?[0]);
        const syms_no_tags = try documentSymbolsWithOptions(arena, &ws, doc_id, .{
            .support_deprecated_tag = false,
        });
        try std.testing.expect(findSym(syms_no_tags, "oldApi").?.tags == null);

        // P2-1: LSP 3.17 baseline symbolKind downgrade & flat SymbolInformation[].
        const flat_syms = try documentSymbolsFlat(arena, &ws, doc_id, .{
            .supported_kinds_mask = lsp_baseline_symbol_kind_mask,
            .support_deprecated_tag = true,
        });
        var saw_full_nested = false;
        var saw_result_id_nested = false;
        var saw_err_member_downgraded = false;
        for (flat_syms) |fs| {
            try std.testing.expect(@backingInt(fs.kind) <= 18);
            if (std.mem.eql(u8, fs.name, "full") and fs.containerName != null and std.mem.eql(u8, fs.containerName.?, "Report")) {
                saw_full_nested = true;
            }
            if (std.mem.eql(u8, fs.name, "resultId") and fs.containerName != null and std.mem.eql(u8, fs.containerName.?, "Report.full")) {
                saw_result_id_nested = true;
            }
            if (std.mem.eql(u8, fs.name, "A")) {
                try std.testing.expectEqual(Transport.SymbolKind.constant, fs.kind);
                saw_err_member_downgraded = true;
            }
        }
        try std.testing.expect(saw_full_nested and saw_result_id_nested and saw_err_member_downgraded);

        // P2-2: workspaceSymbols excludes tests and comptime blocks and populates containerName.
        const ws_test_hits = try workspaceSymbols(arena, &ws, "hidden");
        try std.testing.expectEqual(@as(usize, 0), ws_test_hits.len);
        const ws_ct_hits = try workspaceSymbols(arena, &ws, "comptime");
        try std.testing.expectEqual(@as(usize, 0), ws_ct_hits.len);

        const ws_old_hits = try workspaceSymbols(arena, &ws, "oldApi");
        try std.testing.expectEqual(@as(usize, 1), ws_old_hits.len);
        try std.testing.expectEqualStrings("outline_ext", ws_old_hits[0].containerName.?);

        const ws_res_hits = try workspaceSymbols(arena, &ws, "resultId");
        try std.testing.expectEqual(@as(usize, 1), ws_res_hits.len);
        try std.testing.expectEqualStrings("Report.full", ws_res_hits[0].containerName.?);
    }

    // 2. P0-2: Syntax-error resilient `range` for incomplete functions keeps Sticky Scroll range multi-line.
    {
        const broken_src =
            \\pub fn editing(x: i32) i32 {
            \\    const a = x.
            \\    return a;
            \\}
        ;
        const broken_id = try ws.openDocument("file:///tmp/broken_range.zig", 1, broken_src);
        const syms = try documentSymbols(arena, &ws, broken_id);
        const s_edit = findSym(syms, "editing").?;
        try std.testing.expectEqual(@as(u32, 0), s_edit.range.start.line);
        try std.testing.expectEqual(@as(u32, 3), s_edit.range.end.line);
        try std.testing.expectEqual(@as(u32, 0), s_edit.selectionRange.start.line);
    }

    // 3. P1-3: `.zon` semantic SymbolKind (object/array/string/number/boolean/null/enum_member) & array/empty-object details.
    {
        const zon_src =
            \\.{
            \\    .name = .zls,
            \\    .version = "0.1.0",
            \\    .port = 8080,
            \\    .enabled = true,
            \\    .extra = null,
            \\    .dependencies = .{},
            \\    .paths = .{
            \\        "build.zig",
            \\        "src",
            \\    },
            \\    .nested = .{
            \\        .path = "../foo",
            \\    },
            \\}
        ;
        const zon_id = try ws.openDocument("file:///tmp/kinds_check.zig.zon", 1, zon_src);
        const zsyms = try documentSymbols(arena, &ws, zon_id);
        try std.testing.expectEqual(Transport.SymbolKind.enum_member, findSym(zsyms, "name").?.kind);
        try std.testing.expectEqual(Transport.SymbolKind.string, findSym(zsyms, "version").?.kind);
        try std.testing.expectEqual(Transport.SymbolKind.number, findSym(zsyms, "port").?.kind);
        try std.testing.expectEqual(Transport.SymbolKind.boolean, findSym(zsyms, "enabled").?.kind);
        try std.testing.expectEqual(Transport.SymbolKind.null_kind, findSym(zsyms, "extra").?.kind);
        try std.testing.expectEqual(Transport.SymbolKind.object, findSym(zsyms, "dependencies").?.kind);
        try std.testing.expectEqualStrings("{}", findSym(zsyms, "dependencies").?.detail.?);
        try std.testing.expectEqual(Transport.SymbolKind.array, findSym(zsyms, "paths").?.kind);
        try std.testing.expectEqualStrings("[2]", findSym(zsyms, "paths").?.detail.?);
        const nested = findSym(zsyms, "nested").?;
        try std.testing.expectEqual(Transport.SymbolKind.object, nested.kind);
        try std.testing.expectEqual(Transport.SymbolKind.string, findSym(nested.children.?, "path").?.kind);
    }

    // 4. P2-3: Cold-start disk I/O guard prevents `documentSymbols` from synchronously loading uncached files from disk.
    {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "dep.zig", .data = "pub const Exported = enum { a, b };\n" });
        const dep_abs = try tmp.dir.realPathFileAlloc(io, "dep.zig", gpa);
        defer gpa.free(dep_abs);
        const dir_abs = std.Io.Dir.path.dirname(dep_abs).?;
        const main_path = try std.Io.Dir.path.join(gpa, &.{ dir_abs, "main.zig" });
        defer gpa.free(main_path);
        const main_uri = try Transport.pathToUri(gpa, main_path);
        defer gpa.free(main_uri);

        var disk_ws = Workspace.init(gpa, io);
        defer disk_ws.deinit();
        const main_id = try disk_ws.openDocument(main_uri, 1,
            \\const dep = @import("dep.zig");
            \\pub const Alias = dep.Exported;
        );
        const count_before = disk_ws.docCount();
        const syms = try documentSymbols(arena, &disk_ws, main_id);
        try std.testing.expectEqual(count_before, disk_ws.docCount());
        // Unloaded PascalCase public alias falls back cleanly to `.struct` without touching disk.
        try std.testing.expectEqual(Transport.SymbolKind.@"struct", findSym(syms, "Alias").?.kind);
    }
}
