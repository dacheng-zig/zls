//! Shared feature options, formatting helpers, and AST/LSP utilities.
//! Strict leaf under `src/features/` (imports ONLY `std`, `Transport`, `Workspace`).

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const Transport = @import("../Transport.zig");
const Workspace = @import("../Workspace.zig");

pub const FeatureOptions = struct {
    enable_snippets: bool = false,
    inlay_hints_show_variable_type_hints: bool = true,
    inlay_hints_show_parameter_name: bool = true,
    inlay_hints_show_capture_types: bool = true,
};

pub fn formatDeclSignature(arena: Allocator, tree: *const Ast, decl: Workspace.Decl) ![]const u8 {
    if (Workspace.isErrorSetMember(tree, decl)) {
        return try arena.print("error.{s}", .{try formatZigIdent(arena, decl.name)});
    }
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
            if (std.mem.findScalar(u8, raw, '\n')) |nl| {
                return try arena.print("{s} ...", .{std.mem.trimEnd(u8, raw[0..nl], " \t")});
            }
            return try arena.dupe(u8, raw);
        },
    }
}

pub fn minPos(a: Transport.Position, b: Transport.Position) Transport.Position {
    if (a.line < b.line or (a.line == b.line and a.character <= b.character)) return a;
    return b;
}

pub fn maxPos(a: Transport.Position, b: Transport.Position) Transport.Position {
    if (a.line > b.line or (a.line == b.line and a.character >= b.character)) return a;
    return b;
}

pub fn cursorTargetToLocation(ws: *Workspace, target: Workspace.CursorTarget) !Transport.Location {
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

pub fn cursorTargetToLocationLink(
    ws: *Workspace,
    target: Workspace.CursorTarget,
    origin_range: ?Transport.Range,
) !Transport.LocationLink {
    return switch (target) {
        .file_root => |target_doc_id| .{
            .originSelectionRange = origin_range,
            .targetUri = ws.getDoc(target_doc_id).uri,
            .targetRange = .{
                .start = .{ .line = 0, .character = 0 },
                .end = .{ .line = 0, .character = 0 },
            },
            .targetSelectionRange = .{
                .start = .{ .line = 0, .character = 0 },
                .end = .{ .line = 0, .character = 0 },
            },
        },
        .decl => |sym| blk: {
            const tdoc = ws.getDoc(sym.doc_id);
            const ttree = try ws.ensureAst(sym.doc_id);
            const tidx = try ws.ensureIndex(sym.doc_id);
            const decl = tidx.decls[@backingInt(sym.decl_index)];
            const sel_range = tdoc.tokenRange(decl.name_token);
            const target_range: Transport.Range = if (Workspace.isErrorSetMember(ttree, decl))
                sel_range
            else enclosing: {
                const raw = tdoc.nodeRange(decl.node);
                // LSP invariant: `targetSelectionRange` must be contained by `targetRange`.
                break :enclosing .{
                    .start = minPos(raw.start, sel_range.start),
                    .end = maxPos(raw.end, sel_range.end),
                };
            };
            break :blk .{
                .originSelectionRange = origin_range,
                .targetUri = tdoc.uri,
                .targetRange = target_range,
                .targetSelectionRange = sel_range,
            };
        },
    };
}

pub fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub fn isPlainZigIdent(name: []const u8) bool {
    return !std.mem.eql(u8, name, "_") and std.zig.isValidId(name);
}

pub fn isValidZigIdent(name: []const u8) bool {
    if (isPlainZigIdent(name)) return true;
    // Allow valid Zig quoted identifiers `@"..."` (non-empty, single-line, properly escaped).
    if (name.len >= 4 and std.mem.startsWith(u8, name, "@\"") and name[name.len - 1] == '"') {
        const inner = name[2 .. name.len - 1];
        if (inner.len == 0) return false;
        var escaped = false;
        for (inner) |c| {
            if (c == '\n' or c == '\r' or c == 0) return false;
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                return false;
            }
        }
        return !escaped;
    }
    return false;
}

/// Formats `name` as a valid Zig identifier token, quoting as `@"..."` if it is a keyword
/// or contains non-identifier characters.
pub fn formatZigIdent(arena: Allocator, name: []const u8) ![]const u8 {
    if (isPlainZigIdent(name)) return name;
    return try arena.print("@\"{f}\"", .{std.zig.fmtString(name)});
}

/// Returns true if `name` is a plain identifier shape (allowing Zig keywords so callers can auto-quote them).
pub fn isAutoQuotableKeywordIdent(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, "_")) return false;
    if (std.zig.Token.keywords.get(name) == null) return false;
    return true;
}

/// Unwraps `@import("...")` as well as chained member imports `@import("...").Foo.Bar`.
pub fn extractImportSpecifierUnwrapped(tree: *const Ast, start_node: Ast.Node.Index) ?Workspace.ImportSpec {
    var cur = start_node;
    var depth: u8 = 0;
    while (depth < 8) : (depth += 1) {
        if (Workspace.extractImportSpecifier(tree, cur)) |imp| return imp;
        if (tree.nodeTag(cur) == .field_access) {
            cur = tree.nodeData(cur).node_and_token[0];
            continue;
        }
        break;
    }
    return null;
}

/// Finds the line immediately after the file's top-level import block, skipping leading `//!`
/// module doc comments and top-of-file `//` license/copyright header comments (never `///` doc comments).
pub fn findTopImportInsertPos(doc: *const Workspace.Document, tree: *const Ast) Transport.Position {
    var last_import_line: ?u32 = null;
    for (tree.rootDecls()) |decl_node| {
        switch (tree.nodeTag(decl_node)) {
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                if (tree.fullVarDecl(decl_node)) |vd| {
                    if (vd.ast.init_node.unwrap()) |init_n| {
                        if (extractImportSpecifierUnwrapped(tree, init_n) != null) {
                            var semi_tok = tree.lastToken(decl_node);
                            if (semi_tok + 1 < tree.tokens.len and tree.tokenTag(semi_tok + 1) == .semicolon) {
                                semi_tok += 1;
                            }
                            last_import_line = doc.line_index.byteOffsetToPosition(doc.source, tree.tokenStart(semi_tok)).line;
                            continue;
                        }
                    }
                }
            },
            else => {},
        }
        if (last_import_line != null) break;
    }
    if (last_import_line) |ll| {
        if (ll + 1 < doc.line_index.lineCount()) {
            return .{ .line = ll + 1, .character = 0 };
        }
        return doc.line_index.byteOffsetToPosition(doc.source, @intCast(doc.source.len));
    }

    const lc = doc.line_index.lineCount();
    var line: u32 = 0;
    // 1. Skip leading `//!` container doc comments.
    while (line < lc) : (line += 1) {
        const trimmed = std.mem.trimStart(u8, doc.lineSlice(line), " \t");
        if (!std.mem.startsWith(u8, trimmed, "//!")) break;
    }
    // 2. Skip a top-of-file plain `//` header block (e.g. `// Copyright ...`, `// SPDX-License-Identifier: ...`)
    //    without skipping `///` doc comments attached to the first declaration!
    if (line < lc) {
        const first_after = std.mem.trimStart(u8, doc.lineSlice(line), " \t");
        const starts_plain_comment = std.mem.startsWith(u8, first_after, "//") and
            !std.mem.startsWith(u8, first_after, "///") and
            !std.mem.startsWith(u8, first_after, "//!");
        if (starts_plain_comment) {
            var banner_end = line;
            var has_banner_keyword = false;
            while (banner_end < lc) : (banner_end += 1) {
                const t = std.mem.trimStart(u8, doc.lineSlice(banner_end), " \t");
                if (std.mem.startsWith(u8, t, "//") and
                    !std.mem.startsWith(u8, t, "///") and
                    !std.mem.startsWith(u8, t, "//!"))
                {
                    if (std.ascii.findIgnoreCase(t, "copyright") != null or
                        std.ascii.findIgnoreCase(t, "license") != null or
                        std.ascii.findIgnoreCase(t, "spdx-") != null or
                        std.ascii.findIgnoreCase(t, "author") != null or
                        banner_end == 0)
                    {
                        has_banner_keyword = true;
                    }
                    continue;
                }
                break;
            }
            if (has_banner_keyword) {
                line = banner_end;
                while (line < lc) : (line += 1) {
                    if (std.mem.trim(u8, doc.lineSlice(line), " \t\r\n").len != 0) break;
                }
            }
        }
    }
    return .{ .line = line, .character = 0 };
}

pub const AutoImportMatch = struct {
    name: []const u8,
    specifier: []const u8,
    /// `null` for file-as-struct/module import (`const Foo = @import("Foo.zig");`),
    /// non-null for top-level `pub` declaration import (`const foo = @import("bar.zig").foo;`).
    decl_kind: ?Workspace.DeclKind,
};

/// Scans loaded user `.zig` files for file-as-struct stems or top-level `pub` declarations
/// matching `query` (exact when `exact_only == true`, case-insensitive prefix otherwise).
pub fn collectWorkspaceAutoImports(
    arena: Allocator,
    ws: *Workspace,
    from_doc_id: Workspace.DocId,
    query: []const u8,
    exact_only: bool,
    max_results: usize,
) ![]AutoImportMatch {
    if (max_results == 0 or query.len == 0) return &.{};
    var out: std.ArrayList(AutoImportMatch) = .empty;
    const doc_count = ws.docCount();
    var cold_budget: usize = 8;

    for (0..doc_count) |di| {
        if (out.items.len >= max_results) break;
        const other = ws.getDoc(ws.docIdAt(di));
        if (other.id == from_doc_id or other.is_deleted or ws.isStdLibDoc(other.id)) continue;
        if (!std.mem.endsWith(u8, other.path, ".zig")) continue;

        const base = std.Io.Dir.path.basename(other.path);
        const stem = base[0 .. base.len - ".zig".len];
        const stem_matches = if (exact_only) std.mem.eql(u8, stem, query) else std.ascii.startsWithIgnoreCase(stem, query);
        if (stem_matches and isPlainZigIdent(stem)) {
            if (try ws.bestImportSpecifierForTarget(arena, from_doc_id, other.id)) |spec| {
                try out.append(arena, .{ .name = stem, .specifier = spec, .decl_kind = null });
                if (exact_only or out.items.len >= max_results) continue;
            }
        }

        if (exact_only and std.mem.find(u8, other.source, query) == null) continue;
        if (other.index == null) {
            if (cold_budget == 0) continue;
            cold_budget -= 1;
        }
        const oidx = try ws.ensureIndex(other.id);
        if (exact_only) {
            if (Workspace.lookupMember(oidx, .root, query)) |didx| {
                const od = oidx.decls[@backingInt(didx)];
                if (od.is_pub and od.kind.isLookupable() and od.kind != .container_field and od.kind != .enum_field and isPlainZigIdent(od.name)) {
                    if (try ws.bestImportSpecifierForTarget(arena, from_doc_id, other.id)) |spec| {
                        try out.append(arena, .{ .name = od.name, .specifier = spec, .decl_kind = od.kind });
                    }
                }
            }
            continue;
        }

        for (oidx.scopeDecls(.root)) |od| {
            if (out.items.len >= max_results) break;
            if (!od.is_pub or !od.kind.isLookupable() or od.kind == .container_field or od.kind == .enum_field) continue;
            if (!std.ascii.startsWithIgnoreCase(od.name, query) or !isPlainZigIdent(od.name)) continue;
            const spec = (try ws.bestImportSpecifierForTarget(arena, from_doc_id, other.id)) orelse break;
            try out.append(arena, .{ .name = od.name, .specifier = spec, .decl_kind = od.kind });
        }
    }
    return out.items;
}

pub fn isErrorSetDecl(index: *const Workspace.DocumentIndex, decl: Workspace.Decl) bool {
    if (decl.kind != .constant) return false;
    const bs = decl.body_scope.unwrap() orelse return false;
    return index.scopes[@backingInt(bs)].kind == .error_set;
}

pub fn isTaggedUnionNode(tree: *const Ast, node: Ast.Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => true,
        else => false,
    };
}

pub fn isTaggedUnionDecl(tree: *const Ast, decl: Workspace.Decl) bool {
    if (decl.kind != .type_union) return false;
    const init_n = decl.init_node.unwrap() orelse return false;
    return isTaggedUnionNode(tree, init_n);
}

pub fn isThisBuiltin(tree: *const Ast, node: Ast.Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => std.mem.eql(
            u8,
            tree.tokenSlice(tree.nodeMainToken(node)),
            "@This",
        ),
        else => false,
    };
}

pub fn scopeHasContainerFields(index: *const Workspace.DocumentIndex, scope_idx: Workspace.ScopeIndex) bool {
    for (index.scopeDecls(scope_idx)) |d| {
        if (d.kind == .container_field) return true;
    }
    return false;
}

/// Returns true if `ident` resolves within `tscope` (following up to 4 local const aliases)
/// directly to `@This()`.
fn isLocalThisAlias(
    ttree: *const Ast,
    tidx: *const Workspace.DocumentIndex,
    tscope: Workspace.ScopeIndex,
    ident: []const u8,
) bool {
    var cur_name = ident;
    var hops: u8 = 0;
    while (hops < 4) : (hops += 1) {
        const alias_idx = Workspace.lookupMember(tidx, tscope, cur_name) orelse return false;
        const ad = tidx.decls[@backingInt(alias_idx)];
        if (ad.kind != .constant) return false;
        const init_n = ad.init_node.unwrap() orelse return false;
        if (isThisBuiltin(ttree, init_n)) return true;
        if (ttree.nodeTag(init_n) == .identifier) {
            cur_name = Workspace.stripQuotedIdent(ttree.tokenSlice(ttree.nodeMainToken(init_n)));
            continue;
        }
        return false;
    }
    return false;
}

fn scopeHasThisAlias(
    ttree: *const Ast,
    tidx: *const Workspace.DocumentIndex,
    tscope: Workspace.ScopeIndex,
) bool {
    for (tidx.scopeDecls(tscope)) |d| {
        if (d.kind != .constant) continue;
        if (d.init_node.unwrap()) |init_n| {
            if (isThisBuiltin(ttree, init_n)) return true;
        }
    }
    return false;
}

fn matchesContainerReceiverIdent(
    ttree: *const Ast,
    tidx: *const Workspace.DocumentIndex,
    tdoc: *const Workspace.Document,
    tscope: Workspace.ScopeIndex,
    type_ident: []const u8,
) bool {
    // 1. Matches the container's owning declaration name (e.g. `UserRepository`, `Session`, `Response`).
    if (Workspace.findDeclOwningScope(tidx, tscope)) |oidx| {
        if (std.mem.eql(u8, type_ident, tidx.decls[@backingInt(oidx)].name)) return true;
    }
    // 2. Matches a local `const Self = @This();` (or chained `@This()` alias) inside `tscope`.
    if (isLocalThisAlias(ttree, tidx, tscope, type_ident)) return true;
    // If `type_ident` is explicitly bound in `tscope` to something else (e.g. an import or nested type),
    // it cannot refer to the enclosing file-as-struct.
    if (Workspace.lookupMember(tidx, tscope, type_ident) != null) return false;
    // 3. File-as-struct (`tscope == .root`, e.g. `Allocator.zig`, `Io.zig`, `Workspace.zig`).
    if (tscope == .root) {
        const base = std.Io.Dir.path.basename(tdoc.path);
        if (std.mem.endsWith(u8, base, ".zig")) {
            const stem = base[0 .. base.len - ".zig".len];
            if (std.mem.eql(u8, type_ident, stem)) return true;
        }
    }
    return false;
}

/// Returns true if `decl` is an instance method on container `tscope` (i.e. its first parameter
/// accepts `@This()` / a local `@This()` alias / the owning container type / `anytype` named
/// `self` or `_` on a container type).
pub fn isInstanceMethod(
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

    // `anytype` receiver (e.g. `self: anytype`, `_: anytype` on generic mixins/structs).
    // Exclude pure namespace files (root scope with neither fields nor `@This()` alias).
    if (first_param.type_expr == null and first_param.anytype_ellipsis3 != null) {
        const is_type_scope = tscope != .root or
            scopeHasContainerFields(tidx, .root) or
            scopeHasThisAlias(ttree, tidx, .root);
        if (!is_type_scope) return false;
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
            return isThisBuiltin(ttree, te);
        },
        .identifier => {
            const type_ident = Workspace.stripQuotedIdent(ttree.tokenSlice(ttree.nodeMainToken(te)));
            return matchesContainerReceiverIdent(ttree, tidx, tdoc, tscope, type_ident);
        },
        .field_access => {
            // Qualified receiver type (e.g. `self: *Outer.Inner` or `self: *mod.Transport`).
            const field_tok = ttree.nodeData(te).node_and_token[1];
            if (ttree.tokenTag(field_tok) != .identifier) return false;
            const type_ident = Workspace.stripQuotedIdent(ttree.tokenSlice(field_tok));
            return matchesContainerReceiverIdent(ttree, tidx, tdoc, tscope, type_ident);
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            // Generic struct method taking `self: *Box(T)` where enclosing fn is `fn Box(...) type`.
            var cbuf: [1]Ast.Node.Index = undefined;
            const call = ttree.fullCall(&cbuf, te) orelse return false;
            const ctok = ttree.lastToken(call.ast.fn_expr);
            if (ttree.tokenTag(ctok) != .identifier) return false;
            const cname = Workspace.stripQuotedIdent(ttree.tokenSlice(ctok));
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

/// Strips Zig `//` line comments (preserving string/char literals), collapses runs of ASCII
/// whitespace/newlines into single spaces, and truncates cleanly to at most `max_len` bytes
/// (UTF-8 boundary safe) with `"..."`.
pub fn compactSourceSnippet(arena: Allocator, raw: []const u8, max_len: usize) Allocator.Error!?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;

    var buf: std.ArrayList(u8) = .empty;
    var prev_space = false;
    var in_str = false;
    var in_char = false;
    var escaped = false;
    var i: usize = 0;
    while (i < trimmed.len) {
        const c = trimmed[i];
        if (!in_str and !in_char and c == '/' and i + 1 < trimmed.len and trimmed[i + 1] == '/') {
            // Skip `// ...` until end of line.
            i += 2;
            while (i < trimmed.len and trimmed[i] != '\n') : (i += 1) {}
            if (buf.items.len > 0 and !prev_space) {
                try buf.append(arena, ' ');
                prev_space = true;
            }
            continue;
        }
        if (in_str) {
            try buf.append(arena, c);
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_str = false;
            }
            prev_space = false;
            i += 1;
            continue;
        }
        if (in_char) {
            try buf.append(arena, c);
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '\'') {
                in_char = false;
            }
            prev_space = false;
            i += 1;
            continue;
        }
        const is_ws = (c == ' ' or c == '\t' or c == '\r' or c == '\n');
        if (is_ws) {
            if (buf.items.len > 0 and !prev_space) {
                try buf.append(arena, ' ');
                prev_space = true;
            }
        } else {
            if (c == '"') in_str = true else if (c == '\'') in_char = true;
            try buf.append(arena, c);
            prev_space = false;
        }
        i += 1;
    }
    while (buf.items.len > 0 and buf.items[buf.items.len - 1] == ' ') {
        buf.items.len -= 1;
    }
    if (buf.items.len == 0) return null;
    if (buf.items.len > max_len and max_len >= 4) {
        var cut = max_len - 3;
        while (cut > 0 and (buf.items[cut] & 0xC0) == 0x80) cut -= 1;
        while (cut > 0 and buf.items[cut - 1] == ' ') cut -= 1;
        buf.items.len = cut;
        try buf.appendSlice(arena, "...");
    }
    return buf.items;
}
