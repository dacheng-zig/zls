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

pub const CodeActionContext = struct {
    diagnostics: []const Transport.Diagnostic = &.{},
    only_kinds: []const []const u8 = &.{},
};

pub fn formatCleanTypeDisplay(arena: Allocator, raw: []const u8) ![]const u8 {
    if (!std.mem.endsWith(u8, raw, ".zig")) return raw;
    // Preserve leading type prefix (`!`, `?`, `*`, `[]`, `const `, etc.) before the path token.
    var prefix_end: usize = 0;
    while (prefix_end < raw.len) {
        if (std.mem.startsWith(u8, raw[prefix_end..], "const ")) {
            prefix_end += "const ".len;
        } else if (std.mem.startsWith(u8, raw[prefix_end..], "volatile ")) {
            prefix_end += "volatile ".len;
        } else if (std.mem.startsWith(u8, raw[prefix_end..], "allowzero ")) {
            prefix_end += "allowzero ".len;
        } else if (raw[prefix_end] == '*' or raw[prefix_end] == '?' or raw[prefix_end] == '!' or
            raw[prefix_end] == '[' or raw[prefix_end] == ']' or raw[prefix_end] == ' ')
        {
            prefix_end += 1;
        } else {
            break;
        }
    }
    const base_with_ext = raw[prefix_end..];
    if (!std.mem.endsWith(u8, base_with_ext, ".zig")) return raw;
    const without_ext = base_with_ext[0 .. base_with_ext.len - ".zig".len];
    const stem = if (std.mem.findLastAny(u8, without_ext, "/\\")) |sep|
        without_ext[sep + 1 ..]
    else
        without_ext;
    if (stem.len == 0) return raw;
    if (prefix_end == 0) return stem;
    return try arena.print("{s}{s}", .{ raw[0..prefix_end], stem });
}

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

pub fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub fn declKindToSymbolKind(kind: Workspace.DeclKind) Transport.SymbolKind {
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

fn isPlainZigIdent(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, "_")) return false;
    if (std.zig.Token.keywords.get(name) != null) return false;
    if (!(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |c| {
        if (!isIdentChar(c)) return false;
    }
    return true;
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

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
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
                    if (containsAsciiIgnoreCase(t, "copyright") or
                        containsAsciiIgnoreCase(t, "license") or
                        containsAsciiIgnoreCase(t, "spdx-") or
                        containsAsciiIgnoreCase(t, "author") or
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
