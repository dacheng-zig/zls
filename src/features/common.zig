//! Shared feature options, formatting helpers, and AST/LSP utilities.
//! Strict leaf under `src/features/` (imports ONLY `std`, `Transport`, `Workspace`, `BuildHost`).

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const Transport = @import("../Transport.zig");
const Workspace = @import("../Workspace.zig");
const BuildHost = @import("../BuildHost.zig");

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

pub fn isPlainZigIdent(name: []const u8) bool {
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
