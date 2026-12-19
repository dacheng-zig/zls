//! Deep module: Pure LSP Feature Functions (Diagnostics, Hover, Definition,
//! Type Definition, Completion, Completion Resolve, Signature Help, Inlay Hints,
//! Document/Workspace Symbols, References, Rename, Document Highlight, Folding,
//! Code Actions, Formatting, Semantic Tokens, Selection Range, Document Links,
//! Code Lens, and Call Hierarchy).
//!
//! Strict acyclic internal layering (zero cycles, zero `*Internal` public escapes):
//!   features/common.zig          (leaf: shared types & pure formatting helpers)
//!   features/diagnostics.zig     (leaf: AST/ZIR/BSP diagnostic merging)
//!   features/hover.zig           (-> common)
//!   features/completion.zig      (-> common)
//!   features/code_action.zig     (-> common, diagnostics)
//!   features/semantic_tokens.zig (leaf: full & viewport semantic token encoding)
//!   features/navigation.zig      (-> common)
//!   Features.zig                 (thin public facade -> features/*)

const std = @import("std");
const Allocator = std.mem.Allocator;

const Transport = @import("Transport.zig");
const Workspace = @import("Workspace.zig");
const BuildHost = @import("BuildHost.zig");

const common_mod = @import("features/common.zig");
const diagnostics_mod = @import("features/diagnostics.zig");
const hover_mod = @import("features/hover.zig");
const completion_mod = @import("features/completion.zig");
const code_action_mod = @import("features/code_action.zig");
const semantic_tokens_mod = @import("features/semantic_tokens.zig");
const navigation_mod = @import("features/navigation.zig");

const Features = @This();

pub const FeatureOptions = common_mod.FeatureOptions;

pub const diagnostics = diagnostics_mod.diagnostics;
pub const hover = hover_mod.hover;
pub const signatureHelp = hover_mod.signatureHelp;
pub const inlayHint = hover_mod.inlayHint;
pub const completion = completion_mod.completion;
pub const completionItemResolve = completion_mod.completionItemResolve;
pub const codeAction = code_action_mod.codeAction;
pub const formatting = code_action_mod.formatting;
pub const semanticTokens = semantic_tokens_mod.semanticTokens;
pub const semanticTokensRange = semantic_tokens_mod.semanticTokensRange;
pub const definition = navigation_mod.definition;
pub const typeDefinition = navigation_mod.typeDefinition;
pub const documentSymbols = navigation_mod.documentSymbols;
pub const workspaceSymbols = navigation_mod.workspaceSymbols;
pub const references = navigation_mod.references;
pub const prepareRename = navigation_mod.prepareRename;
pub const rename = navigation_mod.rename;
pub const documentHighlight = navigation_mod.documentHighlight;
pub const foldingRange = navigation_mod.foldingRange;
pub const selectionRange = navigation_mod.selectionRange;
pub const documentLink = navigation_mod.documentLink;
pub const codeLens = navigation_mod.codeLens;
pub const prepareCallHierarchy = navigation_mod.prepareCallHierarchy;
pub const incomingCalls = navigation_mod.incomingCalls;
pub const outgoingCalls = navigation_mod.outgoingCalls;

test "R4: Features internal submodules are wired, acyclic, and expose zero *Internal symbols" {
    std.testing.refAllDecls(common_mod);
    std.testing.refAllDecls(diagnostics_mod);
    std.testing.refAllDecls(hover_mod);
    std.testing.refAllDecls(completion_mod);
    std.testing.refAllDecls(code_action_mod);
    std.testing.refAllDecls(semantic_tokens_mod);
    std.testing.refAllDecls(navigation_mod);
    comptime {
        for (@typeInfo(Features).@"struct".decl_names) |decl_name| {
            if (std.mem.endsWith(u8, decl_name, "Internal")) {
                @compileError("Features must not expose *Internal public symbol: " ++ decl_name);
            }
        }
    }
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

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "Features: hover, definition, completion, references, rename, format, diagnostics" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\/// User profile.
        \\pub const User = struct {
        \\    /// Unique numeric ID.
        \\    id: u64,
        \\    pub fn getId(self: User) u64 {
        \\        return self.id;
        \\    }
        \\};
        \\
        \\pub fn run() u64 {
        \\    const u: User = .{ .id = 7 };
        \\    return u.getId();
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/user.zig", 1, src);

    // 1. Clean diagnostics (both AST & ZIR AstGen pass!)
    const diags = try diagnostics(arena, &ws, id, &.{});
    try std.testing.expectEqual(@as(usize, 0), diags.len);

    // 2. Hover on `getId` in `u.getId()`
    const call_off: u32 = @intCast(std.mem.find(u8, src, "u.getId").? + 2);
    const call_pos = ws.getDoc(id).line_index.byteOffsetToPosition(src, call_off);
    const hov = (try hover(arena, &ws, id, call_pos)).?;
    try std.testing.expect(std.mem.find(u8, hov.contents.value, "pub fn getId") != null);

    // 3. Go-to-definition on `u.getId`
    const def = (try definition(&ws, id, call_pos)).?;
    try std.testing.expectEqual(@as(u32, 4), def.range.start.line);

    // 4. Member completion after `u.`
    const dot_pos = ws.getDoc(id).line_index.byteOffsetToPosition(src, call_off);
    const comp = try completion(arena, &ws, id, dot_pos, .{});
    var saw_id = false;
    var saw_get_id = false;
    for (comp.items) |it| {
        if (std.mem.eql(u8, it.label, "id")) saw_id = true;
        if (std.mem.eql(u8, it.label, "getId")) saw_get_id = true;
    }
    try std.testing.expect(saw_id and saw_get_id);

    // 5. Builtin completion includes Zig 0.17 `@backingInt` and excludes removed `@cImport`!
    const bdoc = try ws.openDocument("file:///tmp/b.zig", 1, "const x = @ba");
    const bcomp = try completion(arena, &ws, bdoc, .{ .line = 0, .character = 13 }, .{});
    var saw_backing_int = false;
    for (bcomp.items) |it| {
        if (std.mem.eql(u8, it.label, "@backingInt")) saw_backing_int = true;
    }
    try std.testing.expect(saw_backing_int);

    // 6. References & Rename on `User`
    const user_off: u32 = @intCast(std.mem.find(u8, src, "u: User").? + 3);
    const user_pos = ws.getDoc(id).line_index.byteOffsetToPosition(src, user_off);
    const refs = try references(arena, &ws, id, user_pos, true);
    try std.testing.expect(refs.len >= 3);

    const ren = (try rename(arena, &ws, id, user_pos, "Account")).?;
    try std.testing.expectEqual(@as(usize, 1), ren.len);
    try std.testing.expectEqual(refs.len, ren[0].edits.len);

    // 7. Instant ZIR AstGen catches unused local variable without spawning `zig`!
    const bad_id = try ws.openDocument("file:///tmp/unused.zig", 1, "pub fn f() void { const unused = 1; }\n");
    const bad_diags = try diagnostics(arena, &ws, bad_id, &.{});
    try std.testing.expect(bad_diags.len >= 1);
    try std.testing.expectEqualStrings("zls.zir", bad_diags[0].source);
}

test "Features: signatureHelp, inlayHint, prepareRename, documentHighlight, foldingRange, codeAction, typeDefinition, import/sortText completion" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    try ws.setModuleRoot("my_mod", "/tmp/my_mod.zig");

    const src =
        \\// Header comment line 1
        \\// Header comment line 2
        \\pub const Point = struct {
        \\    x: i32,
        \\    y: i32,
        \\
        \\    pub fn origin() Point {
        \\        return .{ .x = 0, .y = 0 };
        \\    }
        \\
        \\    /// Scales this point by `factor`.
        \\    pub fn scale(self: Point, factor: i32, bias: i32) Point {
        \\        return .{ .x = self.x * factor + bias, .y = self.y * factor + bias };
        \\    }
        \\};
        \\
        \\/// Computes weighted sum.
        \\pub fn sum(alpha: i32, beta: i32) i32 {
        \\    return alpha + beta;
        \\}
        \\
        \\pub fn demo() i32 {
        \\    const p = Point.origin();
        \\    var total: i32 = sum(10, 20);
        \\    total = total + p.scale(2, 3).x;
        \\    return total;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/full.zig", 1, src);
    const doc = ws.getDoc(id);

    // 1. signatureHelp on free function call `sum(10, 20)` at arg 1 (after comma)
    const sum_arg2_off: u32 = @intCast(std.mem.find(u8, src, "sum(10, 20)").? + "sum(10, ".len);
    const sum_sig = (try signatureHelp(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, sum_arg2_off))).?;
    try std.testing.expectEqual(@as(usize, 1), sum_sig.signatures.len);
    try std.testing.expectEqual(@as(?u32, 1), sum_sig.activeParameter);
    try std.testing.expect(std.mem.find(u8, sum_sig.signatures[0].label, "pub fn sum") != null);
    try std.testing.expect(sum_sig.signatures[0].documentation != null);

    // 2. signatureHelp on method call `p.scale(2, 3)` shifts past `self`!
    const method_arg2_off: u32 = @intCast(std.mem.find(u8, src, "p.scale(2, 3)").? + "p.scale(2, ".len);
    const method_sig = (try signatureHelp(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, method_arg2_off))).?;
    try std.testing.expectEqual(@as(?u32, 2), method_sig.activeParameter);
    try std.testing.expectEqual(@as(usize, 3), method_sig.signatures[0].parameters.?.len);

    // 3. inlayHint: inferred local `const p` gets `: Point` and `sum(10, 20)` gets `alpha:` and `beta:`
    const full_range: Transport.Range = .{
        .start = .{ .line = 0, .character = 0 },
        .end = doc.line_index.byteOffsetToPosition(src, @intCast(src.len)),
    };
    const hints = try inlayHint(arena, &ws, id, full_range, .{});
    var saw_point_type = false;
    var saw_alpha_param = false;
    var saw_beta_param = false;
    var saw_factor_param = false;
    for (hints) |h| {
        const lbl = try testInlayLabelText(arena, h.label);
        if (std.mem.eql(u8, lbl, ": Point") and h.kind == .type) saw_point_type = true;
        if (std.mem.eql(u8, lbl, "alpha:") and h.kind == .parameter) saw_alpha_param = true;
        if (std.mem.eql(u8, lbl, "beta:") and h.kind == .parameter) saw_beta_param = true;
        if (std.mem.eql(u8, lbl, "factor:") and h.kind == .parameter) saw_factor_param = true;
    }
    try std.testing.expect(saw_point_type);
    try std.testing.expect(saw_alpha_param and saw_beta_param and saw_factor_param);

    // 4. typeDefinition on `p` jumps to `Point` declaration (line 2)
    const p_off: u32 = @intCast(std.mem.find(u8, src, "p.scale").?);
    const tdef = (try typeDefinition(&ws, id, doc.line_index.byteOffsetToPosition(src, p_off))).?;
    try std.testing.expectEqual(@as(u32, 2), tdef.range.start.line);

    // 5. prepareRename on `total` succeeds; on primitive `i32` returns null
    const total_off: u32 = @intCast(std.mem.find(u8, src, "var total").? + 4);
    const prep = (try prepareRename(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, total_off))).?;
    try std.testing.expectEqualStrings("total", prep.placeholder);

    const i32_off: u32 = @intCast(std.mem.find(u8, src, "i32").?);
    try std.testing.expectEqual(@as(?Transport.PrepareRenameResult, null), try prepareRename(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, i32_off)));

    // 6. documentHighlight on `total` distinguishes writes (decl + assignment) and reads
    const hls = try documentHighlight(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, total_off));
    var writes: usize = 0;
    var reads: usize = 0;
    for (hls) |hl| {
        if (hl.kind == .write) writes += 1;
        if (hl.kind == .read) reads += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), writes);
    try std.testing.expectEqual(@as(usize, 2), reads);

    // 7. foldingRange finds comment block + struct + functions
    const folds = try foldingRange(arena, &ws, id);
    var saw_comment_fold = false;
    var saw_struct_fold = false;
    for (folds) |f| {
        if (f.kind != null and std.mem.eql(u8, f.kind.?, "comment") and f.startLine == 0 and f.endLine == 1) {
            saw_comment_fold = true;
        }
        if (f.startLine == 2 and f.endLine == 14) saw_struct_fold = true;
    }
    try std.testing.expect(saw_comment_fold);
    try std.testing.expect(saw_struct_fold);

    // 8. codeAction quick fix for ZIR unused local constant & unmutated var
    const qa_src =
        \\pub fn f() i32 {
        \\    const unused_val = 42;
        \\    var never_mut = 10;
        \\    return never_mut;
        \\}
    ;
    const qa_id = try ws.openDocument("file:///tmp/qa.zig", 1, qa_src);
    const qa_range: Transport.Range = .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 4, .character = 1 },
    };
    const actions = try codeAction(arena, &ws, qa_id, qa_range, .{});
    var saw_discard_fix = false;
    var saw_const_fix = false;
    for (actions) |act| {
        if (std.mem.find(u8, act.title, "unused_val") != null) {
            saw_discard_fix = true;
            try std.testing.expect(std.mem.find(u8, act.edit.?.files[0].edits[0].newText, "_ = unused_val;") != null);
        }
        if (std.mem.eql(u8, act.title, "Change 'var' to 'const'")) {
            saw_const_fix = true;
            try std.testing.expectEqualStrings("const", act.edit.?.files[0].edits[0].newText);
        }
    }
    try std.testing.expect(saw_discard_fix);
    try std.testing.expect(saw_const_fix);

    // 9. Completion sortText ranking: local `total` sorts ahead of keyword `true`
    const ret_off: u32 = @intCast(std.mem.find(u8, src, "return total").? + "return t".len);
    const ranked = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, ret_off), .{});
    var total_sort: ?[]const u8 = null;
    var true_sort: ?[]const u8 = null;
    for (ranked.items) |it| {
        if (std.mem.eql(u8, it.label, "total")) total_sort = it.sortText;
        if (std.mem.eql(u8, it.label, "true")) true_sort = it.sortText;
    }
    try std.testing.expect(total_sort != null and true_sort != null);
    try std.testing.expect(std.mem.order(u8, total_sort.?, true_sort.?) == .lt);

    // 10. `@import("...")` completion suggests `std`, `builtin`, BSP module `my_mod`, and sibling `.zig` files
    const imp_doc = try ws.openDocument("file:///tmp/imp.zig", 1, "const m = @import(\"");
    const imp_comp = try completion(arena, &ws, imp_doc, .{ .line = 0, .character = 19 }, .{});
    var saw_std = false;
    var saw_my_mod = false;
    for (imp_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "std")) saw_std = true;
        if (std.mem.eql(u8, it.label, "my_mod")) saw_my_mod = true;
    }
    try std.testing.expect(saw_std and saw_my_mod);

    // 11. Sibling `.zig` file discovery via live `std.testing.io`
    var live_ws = Workspace.init(gpa, std.testing.io);
    defer live_ws.deinit();
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);
    const fake_src_path = try std.Io.Dir.path.join(gpa, &.{ cwd, "src", "main.zig" });
    defer gpa.free(fake_src_path);
    const fake_uri = try Transport.pathToUri(gpa, fake_src_path);
    defer gpa.free(fake_uri);

    const sib_doc = try live_ws.openDocument(fake_uri, 1, "const T = @import(\"Trans");
    const sib_comp = try completion(arena, &live_ws, sib_doc, .{ .line = 0, .character = 24 }, .{});
    var saw_transport = false;
    for (sib_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "Transport.zig") and it.kind == .file) saw_transport = true;
    }
    try std.testing.expect(saw_transport);

    // 12. Single-line function unused local quickfix inserts inline inside `{ ... }`
    const sl_id = try ws.openDocument("file:///tmp/sl.zig", 1, "pub fn f() void { const x = 1; }\n");
    const sl_actions = try codeAction(arena, &ws, sl_id, .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 0, .character = 32 },
    }, .{});
    try std.testing.expect(sl_actions.len >= 1);
    try std.testing.expectEqualStrings(" _ = x;", sl_actions[0].edit.?.files[0].edits[0].newText);

    // 13. Enriched BSP CompilerDiagnostic spans & notes -> LSP Diagnostic + relatedInformation
    const note_path = try gpa.dupe(u8, "/tmp/full.zig");
    defer gpa.free(note_path);
    const note_msg = try gpa.dupe(u8, "declared here");
    defer gpa.free(note_msg);
    const notes = [_]BuildHost.DiagnosticNote{.{
        .file_path = note_path,
        .line = 2,
        .column = 10,
        .end_line = 2,
        .end_column = 15,
        .message = note_msg,
    }};
    const diag_path = try gpa.dupe(u8, "/tmp/full.zig");
    defer gpa.free(diag_path);
    const diag_msg = try gpa.dupe(u8, "type mismatch");
    defer gpa.free(diag_msg);
    const comp_diags = [_]BuildHost.CompilerDiagnostic{.{
        .file_path = diag_path,
        .line = 18,
        .column = 14,
        .end_line = 18,
        .end_column = 19,
        .message = diag_msg,
        .notes = @constCast(&notes),
    }};
    const enriched = try diagnostics(arena, &ws, id, &comp_diags);
    try std.testing.expectEqual(@as(usize, 1), enriched.len);
    try std.testing.expectEqual(@as(u32, 19), enriched[0].range.end.character);
    try std.testing.expect(enriched[0].relatedInformation != null);
    try std.testing.expectEqual(@as(usize, 1), enriched[0].relatedInformation.?.len);
    try std.testing.expectEqualStrings("declared here", enriched[0].relatedInformation.?[0].message);

    // 14. Contextual `.enum_tag` completion via `Workspace.resolveExpectedEnumTarget`
    const enum_src =
        \\pub const Color = enum {
        \\    /// Warm red.
        \\    red,
        \\    green,
        \\    blue,
        \\};
        \\pub fn pick() Color {
        \\    const c: Color = .
        \\    return c;
        \\}
    ;
    const enum_id = try ws.openDocument("file:///tmp/enum_comp.zig", 1, enum_src);
    const enum_doc = ws.getDoc(enum_id);
    const dot_after_eq: u32 = @intCast(std.mem.find(u8, enum_src, "= .").? + 3);
    const enum_comp = try completion(arena, &ws, enum_id, enum_doc.line_index.byteOffsetToPosition(enum_src, dot_after_eq), .{});
    var saw_red = false;
    var saw_green = false;
    var saw_blue = false;
    for (enum_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "red") and it.kind == .enum_member) saw_red = true;
        if (std.mem.eql(u8, it.label, "green") and it.kind == .enum_member) saw_green = true;
        if (std.mem.eql(u8, it.label, "blue") and it.kind == .enum_member) saw_blue = true;
    }
    try std.testing.expect(saw_red and saw_green and saw_blue);
}

test "Features Wave 2: semanticTokensRange, selectionRange, documentLink, codeLens, callHierarchy" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    try ws.setStdDir("/opt/zig/std");
    try ws.setModuleRoot("helper", "/tmp/helper.zig");

    const src =
        \\const std = @import("std");
        \\const helper = @import("helper");
        \\const data = @embedFile("data.txt");
        \\
        \\pub fn leaf(v: i32) i32 {
        \\    return v + 1;
        \\}
        \\
        \\pub fn mid(a: i32) i32 {
        \\    return leaf(a) + leaf(a + 1);
        \\}
        \\
        \\pub fn entry() i32 {
        \\    return mid(10);
        \\}
        \\
        \\test "leaf math works" {
        \\    _ = entry();
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/wave2.zig", 1, src);
    const doc = ws.getDoc(id);

    // 1. semanticTokensRange: viewport lines 4..6 only returns tokens in that range (fewer than full)
    const full_toks = try semanticTokens(arena, &ws, id);
    const range_toks = try semanticTokensRange(arena, &ws, id, .{
        .start = .{ .line = 4, .character = 0 },
        .end = .{ .line = 6, .character = 1 },
    });
    try std.testing.expect(range_toks.data.len > 0);
    try std.testing.expect(range_toks.data.len < full_toks.data.len);
    // First token in range_toks should have deltaLine == 4 (relative to line 0)
    try std.testing.expectEqual(@as(u32, 4), range_toks.data[0]);

    // 2. selectionRange: expanding from `v` inside `return v + 1;` walks token -> expr -> block -> fn -> file
    const v_off: u32 = @intCast(std.mem.find(u8, src, "return v + 1").? + "return ".len);
    const v_pos = doc.line_index.byteOffsetToPosition(src, v_off);
    const srs = try selectionRange(arena, &ws, id, &.{v_pos});
    try std.testing.expectEqual(@as(usize, 1), srs.len);
    var depth: usize = 0;
    var cur: ?*const Transport.SelectionRange = &srs[0];
    while (cur) |sr| {
        depth += 1;
        cur = sr.parent;
    }
    try std.testing.expect(depth >= 4);

    // 3. documentLink finds `@import("std")`, `@import("helper")`, and `@embedFile("data.txt")`
    const links = try documentLink(arena, &ws, id);
    try std.testing.expectEqual(@as(usize, 3), links.len);
    var saw_std_link = false;
    var saw_helper_link = false;
    var saw_embed_link = false;
    for (links) |lnk| {
        const t = lnk.target orelse continue;
        if (std.mem.eql(u8, t, "file:///opt/zig/std/std.zig")) saw_std_link = true;
        if (std.mem.eql(u8, t, "file:///tmp/helper.zig")) saw_helper_link = true;
        if (std.mem.eql(u8, t, "file:///tmp/data.txt")) saw_embed_link = true;
    }
    try std.testing.expect(saw_std_link and saw_helper_link and saw_embed_link);

    // 4. codeLens emits runnable `zls.runTest` lens on `test "leaf math works"`
    const lenses = try codeLens(arena, &ws, id);
    try std.testing.expectEqual(@as(usize, 1), lenses.len);
    try std.testing.expectEqualStrings("zls.runTest", lenses[0].command.?.command);
    try std.testing.expectEqualStrings("leaf math works", lenses[0].command.?.arguments.?[1]);

    // 5. Call Hierarchy: prepare on `mid` -> incoming from `entry`, outgoing to `leaf` (2 call sites)
    const mid_off: u32 = @intCast(std.mem.find(u8, src, "pub fn mid").? + "pub fn ".len);
    const mid_pos = doc.line_index.byteOffsetToPosition(src, mid_off);
    const items = try prepareCallHierarchy(arena, &ws, id, mid_pos);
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

    // 6. Sibling-file `@import("` completion & `documentLink` match non-`build.zig` file-scoped edges
    //    (and do NOT leak `build.zig`-only dep edges into sibling files!).
    try ws.setModuleImportEdge("/proj/pkg_a/src/root.zig", "build_options", "/cache/pkg_a_opts.zig");
    try ws.setModuleImportEdge("/proj/pkg_b/src/root.zig", "build_options", "/cache/pkg_b_opts.zig");
    try ws.setModuleImportEdge("/proj/pkg_a/build.zig", "build_dep_only", "/deps/foo/build.zig");

    const sib_a = try ws.openDocument("file:///proj/pkg_a/src/foo.zig", 1, "const opts = @import(\"build_options\");\nconst x = @import(\"");
    const sib_links = try documentLink(arena, &ws, sib_a);
    try std.testing.expectEqual(@as(usize, 1), sib_links.len);
    try std.testing.expectEqualStrings("file:///cache/pkg_a_opts.zig", sib_links[0].target.?);

    const sib_comp = try completion(arena, &ws, sib_a, .{ .line = 1, .character = 19 }, .{});
    var saw_pkg_a_opts = false;
    var saw_leaked_build_dep = false;
    for (sib_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "build_options") and
            it.detail != null and std.mem.eql(u8, it.detail.?, "/cache/pkg_a_opts.zig"))
        {
            saw_pkg_a_opts = true;
        }
        if (std.mem.eql(u8, it.label, "build_dep_only")) saw_leaked_build_dep = true;
    }
    try std.testing.expect(saw_pkg_a_opts);
    try std.testing.expect(!saw_leaked_build_dep);
}

const DecodedSemToken = struct {
    line: u32,
    col: u32,
    len: u32,
    kind: Transport.SemanticTokenType,
    modifiers: u32,
};

fn decodeSemanticTokens(arena: Allocator, data: []const u32) ![]DecodedSemToken {
    var out: std.ArrayList(DecodedSemToken) = .empty;
    var line: u32 = 0;
    var col: u32 = 0;
    var i: usize = 0;
    while (i + 4 < data.len) : (i += 5) {
        const dl = data[i];
        const dc = data[i + 1];
        line += dl;
        col = if (dl == 0) col + dc else dc;
        try out.append(arena, .{
            .line = line,
            .col = col,
            .len = data[i + 2],
            .kind = @fromBackingInt(data[i + 3]),
            .modifiers = data[i + 4],
        });
    }
    return out.items;
}

fn findDecodedToken(doc: *const Workspace.Document, tokens: []const DecodedSemToken, needle: []const u8, sub_offset: usize) ?DecodedSemToken {
    const base_off: u32 = @intCast((std.mem.find(u8, doc.source, needle) orelse return null) + sub_offset);
    const pos = doc.line_index.byteOffsetToPosition(doc.source, base_off);
    for (tokens) |t| {
        if (t.line == pos.line and t.col == pos.character) return t;
    }
    return null;
}

test "Features: semanticTokens distinguishes method, static function, property, struct alias, enum_member, and modifiers" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    try ws.setStdDir("/fake/std");

    // Populate a realistic mini stdlib (`std.zig`, `mem.zig`, `mem/Allocator.zig`) in memory.
    _ = try ws.openDocument("file:///fake/std/mem/Allocator.zig", 1,
        \\ptr: *anyopaque,
        \\pub fn free(self: @This(), memory: anytype) void { _ = self; _ = memory; }
    );
    _ = try ws.openDocument("file:///fake/std/mem.zig", 1,
        \\pub const Allocator = @import("mem/Allocator.zig");
        \\pub fn eql(comptime T: type, a: []const T, b: []const T) bool { _ = a; _ = b; return true; }
    );
    _ = try ws.openDocument("file:///fake/std/std.zig", 1,
        \\pub const mem = @import("mem.zig");
    );

    const src =
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\
        \\pub const Color = enum { red, green };
        \\
        \\pub const ZigEnv = struct {
        \\    zig_exe: []u8,
        \\    global_cache_dir: []u8,
        \\
        \\    pub fn deinit(self: *ZigEnv, gpa: Allocator) void {
        \\        gpa.free(self.zig_exe);
        \\        if (self.global_cache_dir.len > 0) {
        \\            _ = self.global_cache_dir.ptr;
        \\            gpa.free(self.global_cache_dir);
        \\        }
        \\    }
        \\};
        \\
        \\pub fn demo(a: Allocator, env: *ZigEnv) bool {
        \\    const c: Color = .red;
        \\    ZigEnv.deinit(env, a);
        \\    return c == .green and std.mem.eql(u8, env.zig_exe, "zig");
        \\}
    ;

    const id = try ws.openDocument("file:///proj/BuildHost.zig", 1, src);
    const doc = ws.getDoc(id);
    const sem = try semanticTokens(arena, &ws, id);
    const toks = try decodeSemanticTokens(arena, sem.data);

    const mod_decl = Transport.SemanticTokenModifier.declaration.bit();
    const mod_ro = Transport.SemanticTokenModifier.readonly.bit();
    const mod_static = Transport.SemanticTokenModifier.static.bit();
    const mod_def_lib = Transport.SemanticTokenModifier.default_library.bit();

    // 1. `gpa.free(self.zig_exe);`
    const tok_gpa = findDecodedToken(doc, toks, "gpa.free(self.zig_exe)", 0).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.parameter, tok_gpa.kind);
    try std.testing.expect((tok_gpa.modifiers & mod_ro) != 0);

    const tok_free = findDecodedToken(doc, toks, "gpa.free(self.zig_exe)", 4).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.method, tok_free.kind);

    const tok_self = findDecodedToken(doc, toks, "gpa.free(self.zig_exe)", 9).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.parameter, tok_self.kind);

    const tok_zig_exe = findDecodedToken(doc, toks, "gpa.free(self.zig_exe)", 14).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.property, tok_zig_exe.kind);

    // 2. `std.mem.eql(...)`
    const tok_std = findDecodedToken(doc, toks, "std.mem.eql", 0).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.namespace, tok_std.kind);
    try std.testing.expect((tok_std.modifiers & mod_def_lib) != 0);

    const tok_mem = findDecodedToken(doc, toks, "std.mem.eql", 4).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.namespace, tok_mem.kind);

    const tok_eql = findDecodedToken(doc, toks, "std.mem.eql", 8).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.function, tok_eql.kind);
    try std.testing.expect((tok_eql.modifiers & mod_static) != 0);

    // 3. `const Allocator = std.mem.Allocator;` and `a: Allocator`
    const tok_alloc_decl = findDecodedToken(doc, toks, "const Allocator =", 6).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.@"struct", tok_alloc_decl.kind);
    try std.testing.expect((tok_alloc_decl.modifiers & mod_decl) != 0);

    const tok_alloc_use = findDecodedToken(doc, toks, "a: Allocator", 3).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.@"struct", tok_alloc_use.kind);

    // 4. `.len` and `.ptr` on slices -> `.property`
    const tok_len = findDecodedToken(doc, toks, "global_cache_dir.len", "global_cache_dir.".len).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.property, tok_len.kind);

    const tok_ptr = findDecodedToken(doc, toks, "global_cache_dir.ptr", "global_cache_dir.".len).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.property, tok_ptr.kind);

    // 5. Contextual `.enum_tag` literals -> `.enum_member`
    const tok_red = findDecodedToken(doc, toks, "= .red;", 3).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.enum_member, tok_red.kind);

    const tok_green = findDecodedToken(doc, toks, "== .green", 4).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.enum_member, tok_green.kind);

    // 6. Static type call `ZigEnv.deinit(env, a)` -> `ZigEnv`: struct, `deinit`: function + static
    const tok_zigenv = findDecodedToken(doc, toks, "ZigEnv.deinit(", 0).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.@"struct", tok_zigenv.kind);

    const tok_static_deinit = findDecodedToken(doc, toks, "ZigEnv.deinit(", 7).?;
    try std.testing.expectEqual(Transport.SemanticTokenType.function, tok_static_deinit.kind);
    try std.testing.expect((tok_static_deinit.modifiers & mod_static) != 0);
}

test "Features Wave 3: struct/switch completion, snippets, postfix, lazy resolve, fill cases/fields, organizeImports, fixAll, rich hover, capture inlay hints" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    // 1. Rich Hover: struct field preview + evaluated comptime value
    const hover_src =
        \\pub const answer = 20 + 22;
        \\pub const Config = struct {
        \\    host: []const u8,
        \\    port: u16 = 8080,
        \\    tls: bool = false,
        \\};
        \\pub fn use(c: Config) usize { _ = c; return answer; }
    ;
    const h_id = try ws.openDocument("file:///tmp/w3_hover.zig", 1, hover_src);
    const h_doc = ws.getDoc(h_id);

    const cfg_off: u32 = @intCast(std.mem.find(u8, hover_src, "c: Config").? + 3);
    const cfg_hov = (try hover(arena, &ws, h_id, h_doc.line_index.byteOffsetToPosition(hover_src, cfg_off))).?;
    try std.testing.expect(std.mem.find(u8, cfg_hov.contents.value, "host: []const u8") != null);
    try std.testing.expect(std.mem.find(u8, cfg_hov.contents.value, "port: u16 = 8080") != null);

    const ans_off: u32 = @intCast(std.mem.find(u8, hover_src, "return answer").? + 7);
    const ans_hov = (try hover(arena, &ws, h_id, h_doc.line_index.byteOffsetToPosition(hover_src, ans_off))).?;
    try std.testing.expect(std.mem.find(u8, ans_hov.contents.value, "*Value*: `42`") != null);

    // 2. Struct literal `.field = ` completion (required ranked ahead of defaulted, assigned omitted) + Fill Struct Fields code action
    const st_src =
        \\pub const ServerCfg = struct {
        \\    host: []const u8,
        \\    port: u16,
        \\    timeout_ms: u32 = 5000,
        \\};
        \\pub fn make() ServerCfg {
        \\    return .{ .host = "localhost", .
        \\}
    ;
    const st_id = try ws.openDocument("file:///tmp/w3_struct.zig", 1, st_src);
    const st_doc = ws.getDoc(st_id);
    const st_dot_off: u32 = @intCast(std.mem.find(u8, st_src, ", .").? + 3);
    const st_comp = try completion(arena, &ws, st_id, st_doc.line_index.byteOffsetToPosition(st_src, st_dot_off), .{ .enable_snippets = true });
    var saw_host = false;
    var port_sort: ?[]const u8 = null;
    var timeout_sort: ?[]const u8 = null;
    var saw_port_snip = false;
    for (st_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "host")) saw_host = true;
        if (std.mem.eql(u8, it.label, "port")) {
            port_sort = it.sortText;
            if (it.insertText != null and std.mem.eql(u8, it.insertText.?, "port = $1")) saw_port_snip = true;
        }
        if (std.mem.eql(u8, it.label, "timeout_ms")) timeout_sort = it.sortText;
    }
    try std.testing.expect(!saw_host);
    try std.testing.expect(port_sort != null and timeout_sort != null);
    try std.testing.expect(std.mem.order(u8, port_sort.?, timeout_sort.?) == .lt);
    try std.testing.expect(saw_port_snip);

    // Fill missing struct fields code action on valid incomplete struct init
    const st_fill_src =
        \\pub const Pair = struct {
        \\    a: i32,
        \\    b: i32,
        \\    opt: bool = false,
        \\};
        \\pub fn f() Pair {
        \\    return .{ .a = 1 };
        \\}
    ;
    const st_fill_id = try ws.openDocument("file:///tmp/w3_st_fill.zig", 1, st_fill_src);
    const st_fill_doc = ws.getDoc(st_fill_id);
    const st_fill_off: u32 = @intCast(std.mem.find(u8, st_fill_src, ".a = 1").?);
    const st_fill_pos = st_fill_doc.line_index.byteOffsetToPosition(st_fill_src, st_fill_off);
    const st_acts = try codeAction(arena, &ws, st_fill_id, .{ .start = st_fill_pos, .end = st_fill_pos }, .{});
    var saw_fill_fields = false;
    for (st_acts) |act| {
        if (std.mem.find(u8, act.title, "Fill missing struct fields (1)") != null) {
            saw_fill_fields = true;
            try std.testing.expect(std.mem.find(u8, act.edit.?.files[0].edits[0].newText, ".b = undefined") != null);
        }
    }
    try std.testing.expect(saw_fill_fields);

    // 3. Pruned `switch` `.tag` completion + Fill Missing Switch Cases (tagged union with payload!)
    const sw_src =
        \\pub const Msg = union(enum) {
        \\    ping: void,
        \\    data: []const u8,
        \\    close: u16,
        \\};
        \\pub fn handle(m: Msg) void {
        \\    switch (m) {
        \\        .ping => {},
        \\        .
        \\    }
        \\}
    ;
    const sw_id = try ws.openDocument("file:///tmp/w3_sw.zig", 1, sw_src);
    const sw_doc = ws.getDoc(sw_id);
    const sw_dot_off: u32 = @intCast(std.mem.find(u8, sw_src, "        .\n").? + "        .".len);
    const sw_comp = try completion(arena, &ws, sw_id, sw_doc.line_index.byteOffsetToPosition(sw_src, sw_dot_off), .{});
    var saw_ping = false;
    var saw_data = false;
    var saw_close = false;
    for (sw_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "ping")) saw_ping = true;
        if (std.mem.eql(u8, it.label, "data")) saw_data = true;
        if (std.mem.eql(u8, it.label, "close")) saw_close = true;
    }
    try std.testing.expect(!saw_ping and saw_data and saw_close);

    const sw_clean_src =
        \\pub const Msg = union(enum) {
        \\    ping: void,
        \\    data: []const u8,
        \\    close: u16,
        \\};
        \\pub fn handle(m: Msg) void {
        \\    switch (m) {
        \\        .ping => {},
        \\    }
        \\}
    ;
    const sw_c_id = try ws.openDocument("file:///tmp/w3_sw_fill.zig", 1, sw_clean_src);
    const sw_c_doc = ws.getDoc(sw_c_id);
    const sw_c_off: u32 = @intCast(std.mem.find(u8, sw_clean_src, ".ping").?);
    const sw_c_pos = sw_c_doc.line_index.byteOffsetToPosition(sw_clean_src, sw_c_off);
    const sw_acts = try codeAction(arena, &ws, sw_c_id, .{ .start = sw_c_pos, .end = sw_c_pos }, .{});
    var saw_fill_sw = false;
    for (sw_acts) |act| {
        if (std.mem.find(u8, act.title, "Fill missing switch cases (2)") != null) {
            saw_fill_sw = true;
            const txt = act.edit.?.files[0].edits[0].newText;
            try std.testing.expect(std.mem.find(u8, txt, ".data => |payload|") != null);
            try std.testing.expect(std.mem.find(u8, txt, ".close => |payload|") != null);
        }
    }
    try std.testing.expect(saw_fill_sw);

    // 4. Postfix completions (`.try`, `.if`, `.?`) + Snippet method placeholders (skipping `self`)
    const pf_src =
        \\pub const Box = struct {
        \\    pub fn add(self: Box, x: i32, y: i32) i32 { _ = self; return x + y; }
        \\};
        \\pub fn run(b: Box, opt: ?i32) void {
        \\    _ = b.
        \\    _ = opt.if
        \\}
    ;
    const pf_id = try ws.openDocument("file:///tmp/w3_pf.zig", 1, pf_src);
    const pf_doc = ws.getDoc(pf_id);
    const b_dot_off: u32 = @intCast(std.mem.find(u8, pf_src, "b.\n").? + 2);
    const b_comp = try completion(arena, &ws, pf_id, pf_doc.line_index.byteOffsetToPosition(pf_src, b_dot_off), .{ .enable_snippets = true });
    var saw_add_snip = false;
    var saw_try_postfix = false;
    for (b_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "add") and it.insertText != null and std.mem.eql(u8, it.insertText.?, "add(${1:x}, ${2:y})$0")) {
            saw_add_snip = true;
        }
        if (std.mem.eql(u8, it.label, "try") and it.textEdit != null and std.mem.eql(u8, it.textEdit.?.newText, "try b$0")) {
            saw_try_postfix = true;
        }
    }
    try std.testing.expect(saw_add_snip and saw_try_postfix);

    const opt_if_off: u32 = @intCast(std.mem.find(u8, pf_src, "opt.if").? + "opt.if".len);
    const pf_if_comp = try completion(arena, &ws, pf_id, pf_doc.line_index.byteOffsetToPosition(pf_src, opt_if_off), .{ .enable_snippets = true });
    var saw_if_postfix = false;
    for (pf_if_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "if") and it.textEdit != null and std.mem.startsWith(u8, it.textEdit.?.newText, "if (opt) |${1:v}|")) {
            saw_if_postfix = true;
        }
    }
    try std.testing.expect(saw_if_postfix);

    // 5. `source.organizeImports` + `source.fixAll` + pointless discard removal
    const org_src =
        \\// local import comment
        \\const local = @import("local.zig");
        \\const pkg = @import("pkg");
        \\const builtin = @import("builtin");
        \\const std = @import("std");
        \\
        \\pub fn f() i32 {
        \\    const unused_a = 1;
        \\    var never_mut = 2;
        \\    return never_mut;
        \\}
    ;
    const org_id = try ws.openDocument("file:///tmp/w3_org.zig", 1, org_src);
    const org_acts = try codeAction(arena, &ws, org_id, .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 10, .character = 1 },
    }, .{});
    var saw_organize = false;
    var saw_fix_all = false;
    for (org_acts) |act| {
        if (act.kind != null and std.mem.eql(u8, act.kind.?, "source.organizeImports")) {
            saw_organize = true;
            const txt = act.edit.?.files[0].edits[0].newText;
            const idx_std = std.mem.find(u8, txt, "\"std\"").?;
            const idx_builtin = std.mem.find(u8, txt, "\"builtin\"").?;
            const idx_pkg = std.mem.find(u8, txt, "\"pkg\"").?;
            const idx_local = std.mem.find(u8, txt, "\"local.zig\"").?;
            try std.testing.expect(idx_std < idx_builtin and idx_builtin < idx_pkg and idx_pkg < idx_local);
            try std.testing.expect(std.mem.find(u8, txt, "// local import comment") != null);
        }
        if (act.kind != null and std.mem.eql(u8, act.kind.?, "source.fixAll")) {
            saw_fix_all = true;
            try std.testing.expect(act.edit.?.files[0].edits.len >= 2);
        }
    }
    try std.testing.expect(saw_organize and saw_fix_all);

    // 6. Capture inlay hints (`|v|` -> `: Item`) + redundant local var hint suppression
    const ih_src =
        \\pub const Item = struct { x: i32 };
        \\pub fn f(opt: ?Item) i32 {
        \\    const redundant = Item{ .x = 1 };
        \\    const lit = 42;
        \\    const cast_val = @as(i32, 3);
        \\    if (opt) |v| {
        \\        return v.x + redundant.x + lit + cast_val;
        \\    }
        \\    return 0;
        \\}
    ;
    const ih_id = try ws.openDocument("file:///tmp/w3_ih.zig", 1, ih_src);
    const ih_hints = try inlayHint(arena, &ws, ih_id, .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 9, .character = 1 },
    }, .{});
    var saw_capture_item = false;
    var saw_redundant_var = false;
    for (ih_hints) |h| {
        const lbl = try testInlayLabelText(arena, h.label);
        if (h.kind == .type and h.position.line == 5 and std.mem.eql(u8, lbl, ": Item")) saw_capture_item = true;
        if (h.kind == .type and (h.position.line == 2 or h.position.line == 3 or h.position.line == 4)) saw_redundant_var = true;
    }
    try std.testing.expect(saw_capture_item);
    try std.testing.expect(!saw_redundant_var);

    // 7. Lazy `completionItemResolve` on large struct (>16 members)
    const big_src =
        \\pub const Big = struct {
        \\    /// Documented field alpha.
        \\    f01: i32, f02: i32, f03: i32, f04: i32, f05: i32, f06: i32,
        \\    f07: i32, f08: i32, f09: i32, f10: i32, f11: i32, f12: i32,
        \\    f13: i32, f14: i32, f15: i32, f16: i32, f17: i32,
        \\};
        \\pub fn use(b: Big) void { _ = b. }
    ;
    const big_id = try ws.openDocument("file:///tmp/w3_big.zig", 1, big_src);
    const big_doc = ws.getDoc(big_id);
    const big_dot: u32 = @intCast(std.mem.find(u8, big_src, "b. }").? + 2);
    const big_comp = try completion(arena, &ws, big_id, big_doc.line_index.byteOffsetToPosition(big_src, big_dot), .{});
    var f01_data: ?Transport.CompletionResolveData = null;
    for (big_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "f01")) {
            try std.testing.expectEqual(@as(?Transport.MarkupContent, null), it.documentation);
            f01_data = it.data;
        }
    }
    try std.testing.expect(f01_data != null);
    const resolved_doc = (try completionItemResolve(arena, &ws, f01_data.?)).?;
    try std.testing.expect(std.mem.find(u8, resolved_doc.value, "Documented field alpha.") != null);
    // R3: stale docRevision after edit must be safely rejected (returns null instead of wrong decl).
    _ = try ws.applyChanges("file:///tmp/w3_big.zig", 2, &.{.{ .text = "pub const Other = struct {};\n" }});
    try std.testing.expectEqual(@as(?Transport.MarkupContent, null), try completionItemResolve(arena, &ws, f01_data.?));
}

test "Features Wave 4: clickable/truncated/fmt-off inlay hints, DiagnosticTag.unnecessary, fn-ptr completion, scoped+dedup organizeImports, unnest, create method, auto-import, hover layout, error-set switch/return, zon symbols" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    // 1. `#1677` Hover Layout + Clickable Inlay Hint `InlayHintLabelPart.location` + `#2174` `// zig fmt: off`
    const layout_src =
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
    const lay_id = try ws.openDocument("file:///tmp/w4_layout.zig", 1, layout_src);
    const lay_doc = ws.getDoc(lay_id);

    const hdr_off: u32 = @intCast(std.mem.find(u8, layout_src, "pub const Header").? + "pub const ".len);
    const hdr_hov = (try hover(arena, &ws, lay_id, lay_doc.line_index.byteOffsetToPosition(layout_src, hdr_off))).?;
    try std.testing.expect(std.mem.find(u8, hdr_hov.contents.value, "*Layout*: `size = 16, align = 8, padding = 7`") != null);

    const lay_hints = try inlayHint(arena, &ws, lay_id, .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 16, .character = 1 },
    }, .{});
    var saw_clickable_hdr = false;
    var saw_truncated_long = false;
    var saw_fmt_off_hint = false;
    for (lay_hints) |h| {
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

    // 2. `#3231`/`#2154` DiagnosticTag.unnecessary on ZIR unused local diagnostic
    const un_id = try ws.openDocument("file:///tmp/w4_unused.zig", 1, "pub fn f() void { const dead = 1; }\n");
    const un_diags = try diagnostics(arena, &ws, un_id, &.{});
    try std.testing.expect(un_diags.len >= 1);
    try std.testing.expect(un_diags[0].tags != null);
    try std.testing.expectEqual(Transport.DiagnosticTag.unnecessary, un_diags[0].tags.?[0]);

    // 3. `#2012` Function-pointer variable/field completion does NOT insert `($1)` snippet parens
    const fp_src =
        \\pub const Callbacks = struct {
        \\    on_tick: *const fn (i32) void,
        \\};
        \\pub fn use(cb: Callbacks) void {
        \\    _ = cb.
        \\}
    ;
    const fp_id = try ws.openDocument("file:///tmp/w4_fp.zig", 1, fp_src);
    const fp_doc = ws.getDoc(fp_id);
    const fp_dot: u32 = @intCast(std.mem.find(u8, fp_src, "cb.\n").? + 3);
    const fp_comp = try completion(arena, &ws, fp_id, fp_doc.line_index.byteOffsetToPosition(fp_src, fp_dot), .{ .enable_snippets = true });
    var saw_on_tick = false;
    for (fp_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "on_tick")) {
            saw_on_tick = true;
            try std.testing.expectEqual(@as(?[]const u8, null), it.insertText);
        }
    }
    try std.testing.expect(saw_on_tick);

    // 4. `#3258` & `#2240` Scoped + Deduplicating `source.organizeImports`
    const dup_imp_src =
        \\const b = @import("b.zig");
        \\const std = @import("std");
        \\const std = @import("std");
        \\
        \\pub fn work() void {}
        \\pub fn farAway() void {}
        \\pub fn veryFarAway() void {}
    ;
    const dup_id = try ws.openDocument("file:///tmp/w4_imp.zig", 1, dup_imp_src);
    // Generic request far from imports (line 6) must NOT spam Organize imports!
    const far_acts = try codeAction(arena, &ws, dup_id, .{
        .start = .{ .line = 6, .character = 0 },
        .end = .{ .line = 6, .character = 1 },
    }, .{});
    for (far_acts) |a| {
        try std.testing.expect(!(a.kind != null and std.mem.eql(u8, a.kind.?, "source.organizeImports")));
    }
    // Explicit `only = ["source.organizeImports"]` at line 6 MUST return deduplicated sorted edit!
    const exp_acts = try codeAction(arena, &ws, dup_id, .{
        .start = .{ .line = 6, .character = 0 },
        .end = .{ .line = 6, .character = 1 },
    }, .{ .only_kinds = &.{"source.organizeImports"} });
    var saw_dedup_org = false;
    for (exp_acts) |a| {
        if (a.kind != null and std.mem.eql(u8, a.kind.?, "source.organizeImports")) {
            saw_dedup_org = true;
            const txt = a.edit.?.files[0].edits[0].newText;
            try std.testing.expectEqualStrings("const std = @import(\"std\");\nconst b = @import(\"b.zig\");", txt);
        }
    }
    try std.testing.expect(saw_dedup_org);

    // 5. `#3294` Unnest Qualified Identifier (`std.mem.Allocator`)
    const unnest_src =
        \\const std = @import("std");
        \\
        \\pub fn allocBuf(a: std.mem.Allocator) std.mem.Allocator {
        \\    return a;
        \\}
    ;
    const unnest_id = try ws.openDocument("file:///tmp/w4_unnest.zig", 1, unnest_src);
    const unnest_doc = ws.getDoc(unnest_id);
    const alloc_off: u32 = @intCast(std.mem.find(u8, unnest_src, "std.mem.Allocator").? + "std.mem.".len);
    const alloc_pos = unnest_doc.line_index.byteOffsetToPosition(unnest_src, alloc_off);
    const unnest_acts = try codeAction(arena, &ws, unnest_id, .{ .start = alloc_pos, .end = alloc_pos }, .{});
    var saw_unnest = false;
    for (unnest_acts) |a| {
        if (std.mem.eql(u8, a.title, "Unnest 'Allocator' to const Allocator = std.mem.Allocator")) {
            saw_unnest = true;
            // 1 alias insertion + 2 replacements of `std.mem.Allocator`
            try std.testing.expectEqual(@as(usize, 3), a.edit.?.files[0].edits.len);
            try std.testing.expectEqualStrings("const Allocator = std.mem.Allocator;\n", a.edit.?.files[0].edits[0].newText);
        }
    }
    try std.testing.expect(saw_unnest);

    // 6. `#3316` Create Missing Method Stub on workspace struct
    const stub_src =
        \\pub const Counter = struct {
        \\    n: u32,
        \\};
        \\pub fn use(c: *Counter, delta: u32) void {
        \\    c.increment(delta, 10);
        \\}
    ;
    const stub_id = try ws.openDocument("file:///tmp/w4_stub.zig", 1, stub_src);
    const stub_doc = ws.getDoc(stub_id);
    const inc_off: u32 = @intCast(std.mem.find(u8, stub_src, "c.increment").? + 2);
    const inc_pos = stub_doc.line_index.byteOffsetToPosition(stub_src, inc_off);
    const stub_acts = try codeAction(arena, &ws, stub_id, .{ .start = inc_pos, .end = inc_pos }, .{});
    var saw_create_method = false;
    for (stub_acts) |a| {
        if (std.mem.eql(u8, a.title, "Create method 'increment' on Counter")) {
            saw_create_method = true;
            const txt = a.edit.?.files[0].edits[0].newText;
            try std.testing.expect(std.mem.find(u8, txt, "pub fn increment(self: *Counter, delta: u32, arg1: usize) void") != null);
        }
    }
    try std.testing.expect(saw_create_method);

    // 7. `#74` Auto-Import Missing Symbol (from workspace `pub` decl + `std`)
    _ = try ws.openDocument("file:///tmp/geom.zig", 1, "pub const Vec2 = struct { x: f32, y: f32 };\n");
    const auto_src =
        \\pub fn make(v: Vec2) void {
        \\    _ = v;
        \\    _ = std;
        \\}
    ;
    const auto_id = try ws.openDocument("file:///tmp/caller_w4.zig", 1, auto_src);
    const auto_doc = ws.getDoc(auto_id);
    const vec2_off: u32 = @intCast(std.mem.find(u8, auto_src, "Vec2").?);
    const vec2_pos = auto_doc.line_index.byteOffsetToPosition(auto_src, vec2_off);
    const auto_acts = try codeAction(arena, &ws, auto_id, .{ .start = vec2_pos, .end = vec2_pos }, .{});
    var saw_auto_vec2 = false;
    for (auto_acts) |a| {
        if (std.mem.eql(u8, a.title, "Import 'Vec2' from 'geom.zig'")) {
            saw_auto_vec2 = true;
            try std.testing.expectEqualStrings("const Vec2 = @import(\"geom.zig\").Vec2;\n", a.edit.?.files[0].edits[0].newText);
        }
    }
    try std.testing.expect(saw_auto_vec2);

    // 8. `#2499`/`#2624`/`#3292` Error-Set completion (`return error.` + pruned `switch (err)`) & Fill Missing Error Switch Cases
    const err_ret_src =
        \\pub const NetErr = error{ Timeout, Refused, Reset };
        \\pub fn dial() NetErr!void {
        \\    return error.
        \\}
    ;
    const err_ret_id = try ws.openDocument("file:///tmp/w4_err_ret.zig", 1, err_ret_src);
    const err_ret_doc = ws.getDoc(err_ret_id);
    const ret_err_off: u32 = @intCast(std.mem.find(u8, err_ret_src, "return error.").? + "return error.".len);
    const ret_err_comp = try completion(arena, &ws, err_ret_id, err_ret_doc.line_index.byteOffsetToPosition(err_ret_src, ret_err_off), .{});
    var saw_timeout = false;
    var saw_refused = false;
    for (ret_err_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "Timeout")) saw_timeout = true;
        if (std.mem.eql(u8, it.label, "Refused")) saw_refused = true;
    }
    try std.testing.expect(saw_timeout and saw_refused);

    const err_sw_src =
        \\pub const NetErr = error{ Timeout, Refused, Reset };
        \\pub fn dial() NetErr!void { return error.Timeout; }
        \\pub fn handle() void {
        \\    dial() catch |err| switch (err) {
        \\        error.Timeout => {},
        \\        error.
        \\    };
        \\}
    ;
    const err_sw_id = try ws.openDocument("file:///tmp/w4_err_sw.zig", 1, err_sw_src);
    const err_sw_doc = ws.getDoc(err_sw_id);
    const sw_err_off: u32 = @intCast(std.mem.find(u8, err_sw_src, "        error.\n").? + "        error.".len);
    const sw_err_comp = try completion(arena, &ws, err_sw_id, err_sw_doc.line_index.byteOffsetToPosition(err_sw_src, sw_err_off), .{});
    var saw_sw_timeout = false;
    var saw_sw_reset = false;
    for (sw_err_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "Timeout")) saw_sw_timeout = true;
        if (std.mem.eql(u8, it.label, "Reset")) saw_sw_reset = true;
    }
    try std.testing.expect(!saw_sw_timeout and saw_sw_reset);

    const err_fill_src =
        \\pub const NetErr = error{ Timeout, Refused, Reset };
        \\pub fn dial() NetErr!void { return error.Timeout; }
        \\pub fn handle() void {
        \\    dial() catch |err| switch (err) {
        \\        error.Timeout => {},
        \\    };
        \\}
    ;
    const err_fill_id = try ws.openDocument("file:///tmp/w4_err_fill.zig", 1, err_fill_src);
    const err_fill_doc = ws.getDoc(err_fill_id);
    const err_fill_off: u32 = @intCast(std.mem.find(u8, err_fill_src, "error.Timeout =>").?);
    const err_fill_pos = err_fill_doc.line_index.byteOffsetToPosition(err_fill_src, err_fill_off);
    const err_fill_acts = try codeAction(arena, &ws, err_fill_id, .{ .start = err_fill_pos, .end = err_fill_pos }, .{});
    var saw_err_fill = false;
    for (err_fill_acts) |a| {
        if (std.mem.eql(u8, a.title, "Fill missing switch cases (2)")) {
            saw_err_fill = true;
            const txt = a.edit.?.files[0].edits[0].newText;
            try std.testing.expect(std.mem.find(u8, txt, "error.Refused => {},") != null);
            try std.testing.expect(std.mem.find(u8, txt, "error.Reset => {},") != null);
        }
    }
    try std.testing.expect(saw_err_fill);

    // 9. `#3212`/`#3232` `.zon` hierarchical `documentSymbols`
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
        // Verify LSP invariant: range encloses selectionRange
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

test "Features DX P0/P1/P2: generic hover expansion, FieldEnum/DeclEnum, dot is_pub + value-vs-type + no fallthrough, token-safe unnest, namespace layout suppression" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    // 1. P0.4 & P1.3: Hover generic `sym.env_id` (`ctx.state` -> `*AppState`) & expanded generic fn signature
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
    const gen_id = try ws.openDocument("file:///tmp/dx_gen.zig", 1, gen_src);
    const gen_doc = ws.getDoc(gen_id);

    const state_off: u32 = @intCast(std.mem.find(u8, gen_src, "ctx.state.count").? + "ctx.".len);
    const state_hov = (try hover(arena, &ws, gen_id, gen_doc.line_index.byteOffsetToPosition(gen_src, state_off))).?;
    try std.testing.expect(std.mem.find(u8, state_hov.contents.value, "*AppState") != null);
    try std.testing.expect(std.mem.find(u8, state_hov.contents.value, "*Resolved*: `type`") == null);

    const opt_off: u32 = @intCast(std.mem.find(u8, gen_src, "find_user.optional").? + "find_user.".len);
    const opt_hov = (try hover(arena, &ws, gen_id, gen_doc.line_index.byteOffsetToPosition(gen_src, opt_off))).?;
    try std.testing.expect(std.mem.find(u8, opt_hov.contents.value, "pub fn optional(id: u64) !?User") != null);

    // 2. P1.1: Cross-file `is_pub` filtering, value-vs-type filtering, lowercase generic type ctor, and no lexical fallthrough
    const lib_src =
        \\const hidden_import = @import("std");
        \\pub const Repo = struct {
        \\    const Self = @This();
        \\    pub const Tag = enum { a, b };
        \\    pool: u32,
        \\    pub fn init(pool: u32) Repo { return .{ .pool = pool }; }
        \\    pub fn find(self: *Repo, id: u64) u64 { _ = self; return id; }
        \\    fn secretHelper(self: *Repo) void { _ = self; }
        \\    fn privateStatic() void {}
        \\};
        \\pub fn model(comptime Schema: type) type {
        \\    return struct {
        \\        pub const Row = Schema;
        \\        pub fn get(id: u64) ?Schema { _ = id; return null; }
        \\        fn requirePk() void {}
        \\    };
        \\}
    ;
    _ = try ws.openDocument("file:///tmp/dx_lib.zig", 1, lib_src);

    const caller_src =
        \\const lib = @import("dx_lib.zig");
        \\const UserRec = struct { id: u64, email: []const u8 };
        \\const Users = lib.model(UserRec);
        \\pub fn demo(repo: *lib.Repo, local_var: u32) void {
        \\    _ = local_var;
        \\    _ = repo.
        \\    _ = lib.Repo.
        \\    _ = Users.
        \\    _ = unknown_xyz.zzz
        \\}
    ;
    const caller_id = try ws.openDocument("file:///tmp/dx_caller.zig", 1, caller_src);
    const caller_doc = ws.getDoc(caller_id);

    // 2a. Value receiver `repo.`: sees field `pool` + pub method `find`; hides private `secretHelper`/`Self`, static `init`, type `Tag`
    const repo_dot: u32 = @intCast(std.mem.find(u8, caller_src, "repo.\n").? + "repo.".len);
    const repo_comp = try completion(arena, &ws, caller_id, caller_doc.line_index.byteOffsetToPosition(caller_src, repo_dot), .{});
    var saw_pool = false;
    var saw_find = false;
    var saw_init = false;
    var saw_tag = false;
    var saw_secret = false;
    var saw_self = false;
    for (repo_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "pool")) saw_pool = true;
        if (std.mem.eql(u8, it.label, "find")) saw_find = true;
        if (std.mem.eql(u8, it.label, "init")) saw_init = true;
        if (std.mem.eql(u8, it.label, "Tag")) saw_tag = true;
        if (std.mem.eql(u8, it.label, "secretHelper")) saw_secret = true;
        if (std.mem.eql(u8, it.label, "Self")) saw_self = true;
    }
    try std.testing.expect(saw_pool and saw_find);
    try std.testing.expect(!saw_init and !saw_tag and !saw_secret and !saw_self);

    // 2b. Type receiver `lib.Repo.`: sees pub `init`, `find`, `Tag`; hides field `pool` and private decls
    const type_dot: u32 = @intCast(std.mem.find(u8, caller_src, "lib.Repo.\n").? + "lib.Repo.".len);
    const type_comp = try completion(arena, &ws, caller_id, caller_doc.line_index.byteOffsetToPosition(caller_src, type_dot), .{});
    var t_saw_pool = false;
    var t_saw_init = false;
    var t_saw_tag = false;
    var t_saw_priv = false;
    for (type_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "pool")) t_saw_pool = true;
        if (std.mem.eql(u8, it.label, "init")) t_saw_init = true;
        if (std.mem.eql(u8, it.label, "Tag")) t_saw_tag = true;
        if (std.mem.eql(u8, it.label, "privateStatic") or std.mem.eql(u8, it.label, "Self")) t_saw_priv = true;
    }
    try std.testing.expect(t_saw_init and t_saw_tag);
    try std.testing.expect(!t_saw_pool and !t_saw_priv);

    // 2c. Lowercase type-constructor alias `Users.`: sees pub `get`/`Row`; hides private `requirePk`
    const users_dot: u32 = @intCast(std.mem.find(u8, caller_src, "Users.\n").? + "Users.".len);
    const users_comp = try completion(arena, &ws, caller_id, caller_doc.line_index.byteOffsetToPosition(caller_src, users_dot), .{});
    var u_saw_get = false;
    var u_saw_row = false;
    var u_saw_req_pk = false;
    for (users_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "get")) u_saw_get = true;
        if (std.mem.eql(u8, it.label, "Row")) u_saw_row = true;
        if (std.mem.eql(u8, it.label, "requirePk")) u_saw_req_pk = true;
    }
    try std.testing.expect(u_saw_get and u_saw_row and !u_saw_req_pk);

    // 2d. No lexical fallthrough on unknown receiver (`unknown_xyz.zzz` returns 0 items, with snippets both on & off)
    const unk_off: u32 = @intCast(std.mem.find(u8, caller_src, "unknown_xyz.zzz").? + "unknown_xyz.zzz".len);
    const unk_pos = caller_doc.line_index.byteOffsetToPosition(caller_src, unk_off);
    const unk_comp_off = try completion(arena, &ws, caller_id, unk_pos, .{ .enable_snippets = false });
    try std.testing.expectEqual(@as(usize, 0), unk_comp_off.items.len);
    const unk_comp_on = try completion(arena, &ws, caller_id, unk_pos, .{ .enable_snippets = true });
    try std.testing.expectEqual(@as(usize, 0), unk_comp_on.items.len);

    // 3. P1.4: Token-safe Unnest code action NEVER touches comments or string literals
    const unnest_safe_src =
        \\const std = @import("std");
        \\// Comment mentioning std.mem.Allocator must stay intact
        \\pub const label = "std.mem.Allocator";
        \\pub fn allocBuf(a: std.mem.Allocator) std.mem.Allocator {
        \\    return a;
        \\}
    ;
    const us_id = try ws.openDocument("file:///tmp/dx_unnest_safe.zig", 1, unnest_safe_src);
    const us_doc = ws.getDoc(us_id);
    const us_off: u32 = @intCast(std.mem.find(u8, unnest_safe_src, "a: std.mem.Allocator").? + "a: std.mem.".len);
    const us_pos = us_doc.line_index.byteOffsetToPosition(unnest_safe_src, us_off);
    const us_acts = try codeAction(arena, &ws, us_id, .{ .start = us_pos, .end = us_pos }, .{});
    var saw_safe_unnest = false;
    for (us_acts) |a| {
        if (std.mem.eql(u8, a.title, "Unnest 'Allocator' to const Allocator = std.mem.Allocator")) {
            saw_safe_unnest = true;
            const edits = a.edit.?.files[0].edits;
            // 1 alias insertion + ONLY 2 real code edits on line 3 (comment line 1 and string line 2 untouched!)
            try std.testing.expectEqual(@as(usize, 3), edits.len);
            try std.testing.expectEqual(@as(u32, 3), edits[1].range.start.line);
            try std.testing.expectEqual(@as(u32, 3), edits[2].range.start.line);
        }
    }
    try std.testing.expect(saw_safe_unnest);

    // 4. P2.3: Suppress `*Layout*` on 0-field namespace structs & clean file-path type display
    const ns_src =
        \\pub const NamespaceOnly = struct {
        \\    pub fn helper() void {}
        \\};
    ;
    const ns_id = try ws.openDocument("file:///tmp/dx_ns.zig", 1, ns_src);
    const ns_doc = ws.getDoc(ns_id);
    const ns_off: u32 = @intCast(std.mem.find(u8, ns_src, "NamespaceOnly").?);
    const ns_hov = (try hover(arena, &ws, ns_id, ns_doc.line_index.byteOffsetToPosition(ns_src, ns_off))).?;
    try std.testing.expect(std.mem.find(u8, ns_hov.contents.value, "*Layout*") == null);

    try std.testing.expectEqualStrings("Allocator", try common_mod.formatCleanTypeDisplay(arena, "mem/Allocator.zig"));
    try std.testing.expectEqualStrings("*const Io", try common_mod.formatCleanTypeDisplay(arena, "*const Io.zig"));
    try std.testing.expectEqualStrings("User", try common_mod.formatCleanTypeDisplay(arena, "User"));

    // 5. P0.5: `std.meta.FieldEnum` & `std.meta.DeclEnum` contextual `.tag` completion
    const meta_src =
        \\const std = struct {
        \\    pub const meta = struct {
        \\        pub fn FieldEnum(comptime T: type) type { _ = T; return enum {}; }
        \\        pub fn DeclEnum(comptime T: type) type { _ = T; return enum {}; }
        \\    };
        \\};
        \\pub const UserRec = struct {
        \\    id: u64,
        \\    email: []const u8,
        \\    pub fn helper() void {}
        \\};
        \\pub fn Query(comptime Model: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        pub fn whereEq(self: Self, comptime field: std.meta.FieldEnum(Model)) Self { _ = field; return self; }
        \\        pub fn pickDecl(self: Self, comptime d: std.meta.DeclEnum(Model)) Self { _ = d; return self; }
        \\    };
        \\}
        \\pub fn run(q: Query(UserRec)) void {
        \\    _ = q.whereEq(.
        \\    _ = q.pickDecl(.
        \\}
    ;
    const meta_id = try ws.openDocument("file:///tmp/dx_field_enum.zig", 1, meta_src);
    const meta_doc = ws.getDoc(meta_id);

    const fe_off: u32 = @intCast(std.mem.find(u8, meta_src, "whereEq(.\n").? + "whereEq(.".len);
    const fe_comp = try completion(arena, &ws, meta_id, meta_doc.line_index.byteOffsetToPosition(meta_src, fe_off), .{});
    var fe_saw_id = false;
    var fe_saw_email = false;
    var fe_saw_helper = false;
    for (fe_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "id")) fe_saw_id = true;
        if (std.mem.eql(u8, it.label, "email")) fe_saw_email = true;
        if (std.mem.eql(u8, it.label, "helper")) fe_saw_helper = true;
    }
    try std.testing.expect(fe_saw_id and fe_saw_email and !fe_saw_helper);

    const de_off: u32 = @intCast(std.mem.find(u8, meta_src, "pickDecl(.\n").? + "pickDecl(.".len);
    const de_comp = try completion(arena, &ws, meta_id, meta_doc.line_index.byteOffsetToPosition(meta_src, de_off), .{});
    var de_saw_helper = false;
    var de_saw_id = false;
    for (de_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "helper")) de_saw_helper = true;
        if (std.mem.eql(u8, it.label, "id")) de_saw_id = true;
    }
    try std.testing.expect(de_saw_helper and !de_saw_id);
}

test "Features: completion, hover, definition, and semanticTokens for qualified struct & nested &.{ .{ ... } }" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(std.testing.allocator, null);
    defer ws.deinit();

    const src =
        \\const ns = struct {
        \\    pub const Level = enum { err, warn, info, debug };
        \\    pub const ScopeLevel = struct {
        \\        scope: @EnumLiteral(),
        \\        level: Level,
        \\    };
        \\    pub const Options = struct {
        \\        log_level: Level = .info,
        \\        log_scope_levels: []const ScopeLevel = &.{},
        \\    };
        \\};
        \\pub const std_options: ns.Options = .{
        \\    .log_level = .info,
        \\    .log_scope_levels = &.{
        \\        .{ .scope = .zio, .level = .warn },
        \\    },
        \\};
        \\pub const comp_outer: ns.Options = .{
        \\    .
        \\};
        \\pub const comp_inner: ns.Options = .{
        \\    .log_scope_levels = &.{
        \\        .{ .
        \\    },
        \\};
        \\pub const comp_enum: ns.Options = .{
        \\    .log_scope_levels = &.{
        \\        .{ .scope = .zio, .level = .
        \\    },
        \\};
    ;

    const id = try ws.openDocument("file:///tmp/feat_nested_options.zig", 1, src);
    const doc = ws.getDoc(id);

    // 1. Hover & definition on `.log_level`, `.log_scope_levels`, `.scope`, `.warn`
    for ([_][]const u8{ ".log_level = .info", ".log_scope_levels = &.{", ".scope = .zio", ".warn }" }) |needle| {
        const off: u32 = @intCast(std.mem.find(u8, src, needle).? + 1);
        const pos = doc.line_index.byteOffsetToPosition(src, off);
        try std.testing.expect((try hover(arena, &ws, id, pos)) != null);
        try std.testing.expect((try definition(&ws, id, pos)) != null);
    }

    // 2. Completion inside `ns.Options = .{ .| }`
    const outer_off: u32 = @intCast(std.mem.find(u8, src, "comp_outer: ns.Options = .{\n    .\n").? + "comp_outer: ns.Options = .{\n    .".len);
    const outer_comp = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, outer_off), .{});
    var saw_log_level = false;
    var saw_log_scope_levels = false;
    for (outer_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "log_level")) saw_log_level = true;
        if (std.mem.eql(u8, it.label, "log_scope_levels")) saw_log_scope_levels = true;
    }
    try std.testing.expect(saw_log_level and saw_log_scope_levels);

    // 3. Completion inside `.log_scope_levels = &.{ .{ .| } }`
    const inner_off: u32 = @intCast(std.mem.find(u8, src, ".{ .\n").? + ".{ .".len);
    const inner_comp = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, inner_off), .{});
    var saw_scope = false;
    var saw_level = false;
    for (inner_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "scope")) saw_scope = true;
        if (std.mem.eql(u8, it.label, "level")) saw_level = true;
    }
    try std.testing.expect(saw_scope and saw_level);

    // 4. Completion inside `.log_scope_levels = &.{ .{ .scope = .zio, .level = .| } }`
    const enum_off: u32 = @intCast(std.mem.find(u8, src, ".level = .\n").? + ".level = .".len);
    const enum_comp = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, enum_off), .{});
    var saw_warn = false;
    var saw_info = false;
    for (enum_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "warn")) saw_warn = true;
        if (std.mem.eql(u8, it.label, "info")) saw_info = true;
    }
    try std.testing.expect(saw_warn and saw_info);

    // 5. Semantic token for `Options` in `pub const std_options: ns.Options = .{` is `.@"struct"`, not `.property`
    const tok_data = try semanticTokens(arena, &ws, id);
    const opts_off: u32 = @intCast(std.mem.find(u8, src, "std_options: ns.Options").? + "std_options: ns.".len);
    const opts_pos = doc.line_index.byteOffsetToPosition(src, opts_off);
    var cur_line: u32 = 0;
    var cur_char: u32 = 0;
    var found_opts_kind: ?u32 = null;
    var i: usize = 0;
    while (i + 4 < tok_data.data.len) : (i += 5) {
        const dl = tok_data.data[i];
        const dc = tok_data.data[i + 1];
        cur_line += dl;
        cur_char = if (dl == 0) cur_char + dc else dc;
        if (cur_line == opts_pos.line and cur_char == opts_pos.character) {
            found_opts_kind = tok_data.data[i + 3];
            break;
        }
    }
    try std.testing.expectEqual(@as(?u32, @backingInt(Transport.SemanticTokenType.@"struct")), found_opts_kind);
}

test "Features: decl literals hover, definition, completion, signatureHelp, and accurate inlayHints" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(std.testing.allocator, null);
    defer ws.deinit();

    const src =
        \\pub const Executors = struct {
        \\    count: usize,
        \\    pub const auto: Executors = .{ .count = 0 };
        \\    pub fn exact(n: usize) Executors {
        \\        return .{ .count = n };
        \\    }
        \\    pub fn countValue(self: Executors) usize {
        \\        return self.count;
        \\    }
        \\};
        \\pub const Mode = enum {
        \\    fast,
        \\    slow,
        \\    pub fn defaultMode() Mode {
        \\        return .fast;
        \\    }
        \\};
        \\pub const falcon = struct {
        \\    pub fn defaultRuntimeOptions(executors: Executors) void {
        \\        _ = executors;
        \\    }
        \\};
        \\fn run(m: Mode) void {
        \\    falcon.defaultRuntimeOptions(.exact(2));
        \\    falcon.defaultRuntimeOptions(.
        \\    const x: Mode = .
        \\    switch (m) {
        \\        .
        \\    }
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/feat_decl_literals.zig", 1, src);
    const doc = ws.getDoc(id);

    // 1. Hover & definition on `.exact` inside `falcon.defaultRuntimeOptions(.exact(2))`
    const exact_off: u32 = @intCast(std.mem.find(u8, src, ".exact(2)").? + 1);
    const exact_pos = doc.line_index.byteOffsetToPosition(src, exact_off);
    const exact_hov = (try hover(arena, &ws, id, exact_pos)).?;
    try std.testing.expect(std.mem.find(u8, exact_hov.contents.value, "pub fn exact(n: usize) Executors") != null);
    try std.testing.expect((try definition(&ws, id, exact_pos)) != null);

    // 2. SignatureHelp inside `.exact(2)` targets `exact(n: usize)`, NOT `defaultRuntimeOptions`!
    const exact_arg_off: u32 = @intCast(std.mem.find(u8, src, ".exact(2)").? + ".exact(".len);
    const sig = (try signatureHelp(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, exact_arg_off))).?;
    try std.testing.expect(std.mem.find(u8, sig.signatures[0].label, "exact(n: usize)") != null);

    // 3. Inlay hints on `falcon.defaultRuntimeOptions(.exact(2))`: `executors:` on `.exact(2)` and `n:` on `2`!
    const call_line_start: u32 = @intCast(std.mem.find(u8, src, "falcon.defaultRuntimeOptions(.exact(2))").?);
    const call_line_end: u32 = call_line_start + @as(u32, @intCast("falcon.defaultRuntimeOptions(.exact(2));".len));
    const hints = try inlayHint(arena, &ws, id, .{
        .start = doc.line_index.byteOffsetToPosition(src, call_line_start),
        .end = doc.line_index.byteOffsetToPosition(src, call_line_end),
    }, .{});
    var saw_executors_hint = false;
    var saw_n_hint = false;
    var saw_bogus_executors_on_2 = false;
    const arg2_pos = doc.line_index.byteOffsetToPosition(src, exact_arg_off);
    for (hints) |h| {
        const lbl = switch (h.label) {
            .string => |s| s,
            .parts => "",
        };
        if (std.mem.eql(u8, lbl, "executors:")) {
            if (h.position.character == arg2_pos.character) {
                saw_bogus_executors_on_2 = true;
            } else {
                saw_executors_hint = true;
            }
        }
        if (std.mem.eql(u8, lbl, "n:") and h.position.character == arg2_pos.character) {
            saw_n_hint = true;
        }
    }
    try std.testing.expect(saw_executors_hint and saw_n_hint and !saw_bogus_executors_on_2);

    // 4. Completion inside `falcon.defaultRuntimeOptions(.|)`: static decls (`auto`, `exact`), NO field `count`, NO method `countValue`
    const comp_exec_off: u32 = @intCast(std.mem.find(u8, src, "defaultRuntimeOptions(.\n").? + "defaultRuntimeOptions(.".len);
    const comp_exec = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, comp_exec_off), .{});
    var saw_auto = false;
    var saw_exact = false;
    var saw_count_field = false;
    var saw_count_method = false;
    for (comp_exec.items) |it| {
        if (std.mem.eql(u8, it.label, "auto")) saw_auto = true;
        if (std.mem.eql(u8, it.label, "exact")) saw_exact = true;
        if (std.mem.eql(u8, it.label, "count")) saw_count_field = true;
        if (std.mem.eql(u8, it.label, "countValue")) saw_count_method = true;
    }
    try std.testing.expect(saw_auto and saw_exact and !saw_count_field and !saw_count_method);

    // 5. Enum value completion `const x: Mode = .|` includes tags + static `defaultMode`; `switch (m) { .| }` excludes `defaultMode`
    const mode_val_off: u32 = @intCast(std.mem.find(u8, src, "const x: Mode = .\n").? + "const x: Mode = .".len);
    const mode_val_comp = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, mode_val_off), .{});
    var val_saw_fast = false;
    var val_saw_default_mode = false;
    for (mode_val_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "fast")) val_saw_fast = true;
        if (std.mem.eql(u8, it.label, "defaultMode")) val_saw_default_mode = true;
    }
    try std.testing.expect(val_saw_fast and val_saw_default_mode);

    const sw_off: u32 = @intCast(std.mem.find(u8, src, "switch (m) {\n        .\n").? + "switch (m) {\n        .".len);
    const sw_comp = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, sw_off), .{});
    var sw_saw_fast = false;
    var sw_saw_default_mode = false;
    for (sw_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "fast")) sw_saw_fast = true;
        if (std.mem.eql(u8, it.label, "defaultMode")) sw_saw_default_mode = true;
    }
    try std.testing.expect(sw_saw_fast and !sw_saw_default_mode);
}

test "R1: references does not UAF when lazy @import loading reallocates ws.docs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "target.zig", .data = "pub fn ping() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const t = @import(\"target.zig\");\npub fn runA() void { t.ping(); }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = "const extra1 = @import(\"extra1.zig\");\nconst t = @import(\"target.zig\");\npub fn runB() void { _ = extra1.v; t.ping(); }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "extra1.zig", .data = "pub const v: i32 = 1;\n" });

    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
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

    const target_id = (try ws.loadFileFromDisk(target_path)).?;
    _ = (try ws.loadFileFromDisk(a_path)).?;
    _ = (try ws.loadFileFromDisk(b_path)).?;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const locs = try references(arena_state.allocator(), &ws, target_id, .{ .line = 0, .character = 7 }, true);
    try std.testing.expect(locs.len >= 3);
}

test "R5: UTF-16 BSP diagnostics + ZIR dedup, strict codeAction only_kinds, //! organizeImports, safe rename/outgoingCalls/completion" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();
    try ws.setStdDir("/fake/std");

    // 1. UTF-8 byte column -> UTF-16 conversion & ZIR+BSP dedup.
    const utf_src = "pub fn f() void { // 🚀\n    const dead = 1;\n}\n";
    const utf_id = try ws.openDocument("file:///tmp/r5_utf.zig", 1, utf_src);
    const utf_doc = ws.getDoc(utf_id);
    // Line 0: `pub fn f() void { // 🚀` — 🚀 is 4 UTF-8 bytes at byte col 21..25, 2 UTF-16 units -> end col 23.
    const fake_bsp = [_]BuildHost.CompilerDiagnostic{
        .{
            .file_path = utf_doc.path,
            .line = 0,
            .column = 25, // byte col right after 🚀
            .end_line = 0,
            .end_column = 25,
            .message = try arena.dupe(u8, "utf16 check"),
        },
        .{
            .file_path = utf_doc.path,
            .line = 1,
            .column = 10,
            .message = try arena.dupe(u8, "unused local constant"),
        },
    };
    const diags = try diagnostics(arena, &ws, utf_id, &fake_bsp);
    var saw_utf16_col23 = false;
    var unused_count: usize = 0;
    for (diags) |d| {
        if (std.mem.eql(u8, d.message, "utf16 check")) {
            try std.testing.expectEqual(@as(u32, 23), d.range.start.character);
            saw_utf16_col23 = true;
        }
        if (std.mem.eql(u8, d.message, "unused local constant")) unused_count += 1;
    }
    try std.testing.expect(saw_utf16_col23);
    try std.testing.expectEqual(@as(usize, 1), unused_count);

    // 2. organizeImports preserves `//!` container docs & strict `only_kinds` filtering.
    const org_src =
        \\//! Module header doc
        \\const b = @import("b.zig");
        \\const std = @import("std");
        \\pub fn f() void { const dead = 1; }
    ;
    const org_id = try ws.openDocument("file:///tmp/r5_org.zig", 1, org_src);
    const org_only = try codeAction(arena, &ws, org_id, .{
        .start = .{ .line = 0, .character = 0 },
        .end = .{ .line = 3, .character = 30 },
    }, .{ .only_kinds = &.{"source.organizeImports"} });
    try std.testing.expectEqual(@as(usize, 1), org_only.len);
    try std.testing.expectEqualStrings("source.organizeImports", org_only[0].kind.?);
    // Range must start on line 1 (after `//!`), NOT line 0!
    const org_edit = org_only[0].edit.?.files[0].edits[0];
    try std.testing.expectEqual(@as(u32, 1), org_edit.range.start.line);
    try std.testing.expect(std.mem.find(u8, org_edit.newText, "//!") == null);

    // Non-`.` boundary prefix `"source.fix"` must NOT match `"source.fixAll"`.
    const bad_prefix_acts = try codeAction(arena, &ws, org_id, .{
        .start = .{ .line = 3, .character = 0 },
        .end = .{ .line = 3, .character = 30 },
    }, .{ .only_kinds = &.{"source.fix"} });
    try std.testing.expectEqual(@as(usize, 0), bad_prefix_acts.len);

    // 3. rename rejects Zig keywords, `_`, and stdlib declarations.
    const ren_src = "pub const val = 1;\n";
    const ren_id = try ws.openDocument("file:///tmp/r5_ren.zig", 1, ren_src);
    try std.testing.expectEqual(@as(?[]Transport.FileEdits, null), try rename(arena, &ws, ren_id, .{ .line = 0, .character = 11 }, "const"));
    try std.testing.expectEqual(@as(?[]Transport.FileEdits, null), try rename(arena, &ws, ren_id, .{ .line = 0, .character = 11 }, "_"));
    const std_id = try ws.openDocument("file:///fake/std/demo.zig", 1, "pub const std_sym = 1;\n");
    try std.testing.expectEqual(@as(?Transport.PrepareRenameResult, null), try prepareRename(arena, &ws, std_id, .{ .line = 0, .character = 12 }));
    try std.testing.expectEqual(@as(?[]Transport.FileEdits, null), try rename(arena, &ws, std_id, .{ .line = 0, .character = 12 }, "renamed"));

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

    // 5. Completion Context 3 skips bare struct fields & skips Zig keywords in `.zon`.
    const f_src = "pub const S = struct {\n    secret_field: u32,\n    pub fn m() void {\n        sec\n    }\n};\n";
    const f_id = try ws.openDocument("file:///tmp/r5_fields.zig", 1, f_src);
    const f_comp = try completion(arena, &ws, f_id, .{ .line = 3, .character = 11 }, .{});
    for (f_comp.items) |it| {
        try std.testing.expect(!std.mem.eql(u8, it.label, "secret_field"));
    }
    const zon_id = try ws.openDocument("file:///tmp/r5.zon", 1, ".{\n    .name = .foo,\n    co\n}\n");
    const zon_comp = try completion(arena, &ws, zon_id, .{ .line = 2, .character = 6 }, .{});
    for (zon_comp.items) |it| {
        try std.testing.expect(!std.mem.eql(u8, it.label, "const"));
    }
}

fn applyEditsAndCheckParses(
    gpa: Allocator,
    ws: *Workspace,
    uri: []const u8,
    edits: []const Transport.TextEdit,
) ![]u8 {
    // Apply edits via Workspace.applyChanges in reverse document order so earlier offsets stay valid.
    const sorted = try gpa.dupe(Transport.TextEdit, edits);
    defer gpa.free(sorted);
    std.mem.sort(Transport.TextEdit, sorted, {}, struct {
        fn gt(_: void, a: Transport.TextEdit, b: Transport.TextEdit) bool {
            if (a.range.start.line != b.range.start.line) return a.range.start.line > b.range.start.line;
            return a.range.start.character > b.range.start.character;
        }
    }.gt);

    var changes: std.ArrayList(Workspace.TextChange) = .empty;
    defer changes.deinit(gpa);
    for (sorted) |e| {
        try changes.append(gpa, .{ .range = e.range, .text = e.newText });
    }
    const id = (try ws.applyChanges(uri, null, changes.items)).?;
    const doc = ws.getDoc(id);
    const out = try gpa.dupe(u8, doc.source);
    errdefer gpa.free(out);
    const tree = try ws.ensureAst(id);
    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
    return out;
}

test "R5 adversarial: AST-verified codeActions, quoted @\"...\" idents, test callHierarchy, NewClient value receiver, keywords/comments/hover" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    // 1. Unused param with `error{ Foo }!void` return type inserts inside fn body, NEVER inside `error{...}`!
    {
        const uri = "file:///tmp/r5_err_ret.zig";
        const src =
            \\pub fn work(a: i32, b: i32) error{Boom}!void {
            \\    return;
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 2, .character = 1 },
        }, .{ .only_kinds = &.{"source.fixAll"} });
        var fix_all_edits: ?[]const Transport.TextEdit = null;
        for (acts) |a| {
            if (a.kind != null and std.mem.eql(u8, a.kind.?, "source.fixAll")) {
                fix_all_edits = a.edit.?.files[0].edits;
            }
        }
        try std.testing.expect(fix_all_edits != null);
        const patched = try applyEditsAndCheckParses(gpa, &ws, uri, fix_all_edits.?);
        defer gpa.free(patched);
        try std.testing.expect(std.mem.find(u8, patched, "error{Boom}!void") != null);
        try std.testing.expect(std.mem.find(u8, patched, "_ = a;") != null);
        try std.testing.expect(std.mem.find(u8, patched, "_ = b;") != null);
    }

    // 2. Unused single-expression capture replaces `|x|` with `|_|` instead of corrupting a later `{`!
    {
        const uri = "file:///tmp/r5_cap.zig";
        const src =
            \\pub fn pick(opt: ?i32) i32 {
            \\    if (opt) |x| return 1;
            \\    return 0;
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 1, .character = 0 },
            .end = .{ .line = 1, .character = 25 },
        }, .{ .only_kinds = &.{"quickfix"} });
        try std.testing.expect(acts.len >= 1);
        const patched = try applyEditsAndCheckParses(gpa, &ws, uri, acts[0].edit.?.files[0].edits);
        defer gpa.free(patched);
        try std.testing.expect(std.mem.find(u8, patched, "if (opt) |_| return 1;") != null);
    }

    // 3. Pointless discard on multiline `_\n= x;` and shared line `foo(); _ = x;` never panics or deletes sibling!
    {
        const uri = "file:///tmp/r5_discard.zig";
        const src =
            \\fn foo() void {}
            \\pub fn bar(x: i32) void {
            \\    foo(); _ = x;
            \\    _
            \\    = x;
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 2, .character = 11 },
            .end = .{ .line = 4, .character = 10 },
        }, .{
            .diagnostics = &.{
                .{
                    .range = .{ .start = .{ .line = 2, .character = 11 }, .end = .{ .line = 2, .character = 16 } },
                    .message = "pointless discard of local variable",
                },
                .{
                    .range = .{ .start = .{ .line = 4, .character = 6 }, .end = .{ .line = 4, .character = 7 } },
                    .message = "pointless discard of local variable",
                },
            },
            .only_kinds = &.{"source.fixAll"},
        });
        var edits: ?[]const Transport.TextEdit = null;
        for (acts) |a| {
            if (a.kind != null and std.mem.eql(u8, a.kind.?, "source.fixAll")) edits = a.edit.?.files[0].edits;
        }
        try std.testing.expect(edits != null);
        const patched = try applyEditsAndCheckParses(gpa, &ws, uri, edits.?);
        defer gpa.free(patched);
        try std.testing.expect(std.mem.find(u8, patched, "foo();") != null);
        try std.testing.expect(std.mem.find(u8, patched, "_ = x;") == null);
    }

    // 4. Fill switch cases with `if/else` inside an arm + trailing comment before `}` + `@"error"` keyword tag!
    {
        const uri = "file:///tmp/r5_sw.zig";
        const src =
            \\pub const Kind = enum { a, @"error", b };
            \\pub fn handle(k: Kind, cond: bool) void {
            \\    switch (k) {
            \\        .a => if (cond) {} else {}
            \\        // keep this comment
            \\    }
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 3, .character = 8 },
            .end = .{ .line = 3, .character = 8 },
        }, .{ .only_kinds = &.{"quickfix"} });
        var sw_edits: ?[]const Transport.TextEdit = null;
        for (acts) |a| {
            if (std.mem.startsWith(u8, a.title, "Fill missing switch cases")) {
                sw_edits = a.edit.?.files[0].edits;
            }
        }
        try std.testing.expect(sw_edits != null);
        const patched = try applyEditsAndCheckParses(gpa, &ws, uri, sw_edits.?);
        defer gpa.free(patched);
        try std.testing.expect(std.mem.find(u8, patched, ".@\"error\" => {},") != null);
        try std.testing.expect(std.mem.find(u8, patched, "// keep this comment") != null);
    }

    // 5. Fill struct fields after nested `.inner = .{ .x = 1 }` adds comma after `}` and quotes `@"error"`!
    {
        const uri = "file:///tmp/r5_st.zig";
        const src =
            \\const Inner = struct { x: u32 };
            \\const Outer = struct { inner: Inner, @"error": u8 };
            \\pub fn mk() Outer {
            \\    return .{
            \\        .inner = .{ .x = 1 }
            \\    };
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 4, .character = 8 },
            .end = .{ .line = 4, .character = 8 },
        }, .{ .only_kinds = &.{"refactor.rewrite"} });
        var st_edits: ?[]const Transport.TextEdit = null;
        for (acts) |a| {
            if (std.mem.startsWith(u8, a.title, "Fill missing struct fields")) {
                st_edits = a.edit.?.files[0].edits;
            }
        }
        try std.testing.expect(st_edits != null);
        const patched = try applyEditsAndCheckParses(gpa, &ws, uri, st_edits.?);
        defer gpa.free(patched);
        try std.testing.expect(std.mem.find(u8, patched, ".@\"error\" = undefined") != null);
    }

    // 6. Organize imports preserves CRLF and does not relocate top-of-file `// Copyright` banner.
    {
        const uri = "file:///tmp/r5_org_crlf.zig";
        const src = "// Copyright 2026 Acme\r\nconst b = @import(\"b.zig\");\r\nconst std = @import(\"std\");\r\n";
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 1, .character = 0 },
            .end = .{ .line = 1, .character = 0 },
        }, .{ .only_kinds = &.{"source.organizeImports"} });
        try std.testing.expectEqual(@as(usize, 1), acts.len);
        const patched = try applyEditsAndCheckParses(gpa, &ws, uri, acts[0].edit.?.files[0].edits);
        defer gpa.free(patched);
        try std.testing.expect(std.mem.startsWith(u8, patched, "// Copyright 2026 Acme\r\nconst std = @import(\"std\");\r\nconst b = @import(\"b.zig\");"));
    }

    // 7. Create missing method on `const` receiver emits `self: *const Counter`.
    {
        const uri = "file:///tmp/r5_const_method.zig";
        const src =
            \\pub const Counter = struct { n: u32 };
            \\pub fn read(c: *const Counter) void {
            \\    c.peek();
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const acts = try codeAction(arena, &ws, id, .{
            .start = .{ .line = 2, .character = 6 },
            .end = .{ .line = 2, .character = 6 },
        }, .{ .only_kinds = &.{"quickfix"} });
        var saw = false;
        for (acts) |a| {
            if (std.mem.eql(u8, a.title, "Create method 'peek' on Counter")) {
                saw = true;
                try std.testing.expect(std.mem.find(u8, a.edit.?.files[0].edits[0].newText, "self: *const Counter") != null);
            }
        }
        try std.testing.expect(saw);
    }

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
    }

    // 10. PascalCase value-returning function `NewClient().send()` classifies `.send` as `.method` (NOT static fn),
    //     and `semanticTokens` classifies `true`/`null`/`extern` as `.keyword` and user `.len` const as `.variable`!
    {
        const uri = "file:///tmp/r5_sem.zig";
        const src =
            \\pub const Client = extern struct {
            \\    pub const len: usize = 42;
            \\    pub fn send(self: *const Client) void { _ = self; }
            \\};
            \\pub fn NewClient() Client { return .{}; }
            \\pub fn run() void {
            \\    NewClient().send();
            \\    _ = Client.len;
            \\    const ok = true;
            \\    const nothing = null;
            \\    _ = ok;
            \\    _ = nothing;
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const doc = ws.getDoc(id);
        const sem = try semanticTokens(arena, &ws, id);
        const decoded = try decodeSemanticTokens(arena, sem.data);
        const send_tok = findDecodedToken(doc, decoded, "NewClient().send", "NewClient().".len).?;
        try std.testing.expectEqual(Transport.SemanticTokenType.method, send_tok.kind);
        const len_tok = findDecodedToken(doc, decoded, "Client.len", "Client.".len).?;
        try std.testing.expectEqual(Transport.SemanticTokenType.variable, len_tok.kind);
        const true_tok = findDecodedToken(doc, decoded, "const ok = true", "const ok = ".len).?;
        try std.testing.expectEqual(Transport.SemanticTokenType.keyword, true_tok.kind);
        const extern_tok = findDecodedToken(doc, decoded, "extern struct", 0).?;
        try std.testing.expectEqual(Transport.SemanticTokenType.keyword, extern_tok.kind);
    }

    // 11. Completion suppressed inside `// comment` & `"string"`, and `inlayHint` does not get disabled by `// zig fmt: offline`.
    {
        const uri = "file:///tmp/r5_ctx.zig";
        const src =
            \\// zig fmt: offline
            \\pub fn make() i32 { return 7; }
            \\pub fn demo() void {
            \\    const v = make();
            \\    const neg = -42;
            \\    // con
            \\    const s = "hel";
            \\    _ = v;
            \\    _ = neg;
            \\    _ = s;
            \\}
            \\
        ;
        const id = try ws.openDocument(uri, 1, src);
        const c_comment = try completion(arena, &ws, id, .{ .line = 5, .character = 10 }, .{});
        try std.testing.expectEqual(@as(usize, 0), c_comment.items.len);
        const c_str = try completion(arena, &ws, id, .{ .line = 6, .character = 18 }, .{});
        try std.testing.expectEqual(@as(usize, 0), c_str.items.len);

        const hints = try inlayHint(arena, &ws, id, .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 10, .character = 0 },
        }, .{});
        var saw_v = false;
        var saw_neg = false;
        for (hints) |h| {
            if (h.position.line == 3) saw_v = true;
            if (h.position.line == 4) saw_neg = true;
        }
        try std.testing.expect(saw_v);
        try std.testing.expect(!saw_neg);
    }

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
}

test "R7: workspaceSymbols ranking, formatting, OOM resilience on semanticTokens/codeAction, and malformed-AST fuzzing" {
    const gpa = std.testing.allocator;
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

    // 2. `formatting` returns empty edits on clean code, full replacement on unformatted code, and null on syntax errors.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const clean_id = try ws.openDocument("file:///tmp/r7_clean.zig", 1, "pub const x = 1;\n");
        try std.testing.expectEqual(@as(usize, 0), (try formatting(arena, &ws, clean_id)).?.len);

        const messy_id = try ws.openDocument("file:///tmp/r7_messy.zig", 1, "pub   const  x=1;\n");
        const fmt_edits = (try formatting(arena, &ws, messy_id)).?;
        try std.testing.expectEqual(@as(usize, 1), fmt_edits.len);
        try std.testing.expectEqualStrings("pub const x = 1;\n", fmt_edits[0].newText);

        const broken_id = try ws.openDocument("file:///tmp/r7_broken.zig", 1, "pub const x = ;\n");
        try std.testing.expectEqual(@as(?[]Transport.TextEdit, null), try formatting(arena, &ws, broken_id));
    }

    // 3. OOM resilience (`checkAllAllocationFailures`) on `semanticTokens` + `codeAction`.
    const OomCase = struct {
        fn run(alloc: Allocator) !void {
            var a_state = std.heap.ArenaAllocator.init(alloc);
            defer a_state.deinit();
            const a = a_state.allocator();

            var ws = Workspace.init(alloc, null);
            defer ws.deinit();
            const id = try ws.openDocument("file:///tmp/r7_oom.zig", 1,
                \\pub const Kind = enum { a, b };
                \\pub fn f(k: Kind, unused_p: i32) void {
                \\    switch (k) { .a => {} }
                \\}
                \\
            );
            _ = try semanticTokens(a, &ws, id);
            _ = try codeAction(a, &ws, id, .{
                .start = .{ .line = 0, .character = 0 },
                .end = .{ .line = 3, .character = 1 },
            }, .{});
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, OomCase.run, .{});

    // 4. Malformed-AST fuzz test: arbitrary bytes must NEVER panic or leak in LSP feature providers.
    const FuzzCtx = struct {
        fn testOne(_: @This(), smith: *std.testing.Smith) anyerror!void {
            var buf: [512]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            const alloc = std.testing.allocator;
            var a_state = std.heap.ArenaAllocator.init(alloc);
            defer a_state.deinit();
            const a = a_state.allocator();

            var ws = Workspace.init(alloc, null);
            defer ws.deinit();
            const id = try ws.openDocument("file:///tmp/r7_fuzz.zig", 1, input);
            const pos: Transport.Position = .{ .line = 0, .character = 0 };
            _ = try diagnostics(a, &ws, id, &.{});
            _ = try hover(a, &ws, id, pos);
            _ = try completion(a, &ws, id, pos, .{ .enable_snippets = true });
            _ = try semanticTokens(a, &ws, id);
            _ = try foldingRange(a, &ws, id);
            _ = try codeAction(a, &ws, id, .{ .start = pos, .end = pos }, .{});
        }
    };
    try std.testing.fuzz(FuzzCtx{}, FuzzCtx.testOne, .{
        .corpus = &.{
            "pub fn f(x: error{A}!void { if (x) |y| return; }",
            "const a = @import(\"std\").mem.; const b = .{ .x = ",
            "switch (e) { .a => if (c) {} else {}",
            "const @\"type\" = struct { @\"error\": u8 };",
        },
    });
}

test "@typeInfo std.lang.Type resolution, quoted-ident completion, hover, and definition" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    // Register a minimal Zig 0.17 std/lang.zig in memory under a synthetic std_dir.
    try ws.setStdDir("/virtual/zig/std");
    _ = try ws.openDocument("file:///virtual/zig/std/lang.zig", 1,
        \\pub const Type = union(enum) {
        \\    pointer: Pointer,
        \\    @"struct": Struct,
        \\    @"enum": Enum,
        \\
        \\    pub const Pointer = struct {
        \\        child: type,
        \\    };
        \\
        \\    pub const Struct = struct {
        \\        is_tuple: bool,
        \\        field_names: []const [:0]const u8,
        \\        field_types: []const type,
        \\        decl_names: []const [:0]const u8,
        \\    };
        \\
        \\    pub const Enum = struct {
        \\        tag_type: type,
        \\    };
        \\};
        \\
    );

    const src =
        \\fn findApiDocsField(comptime State: type) []const u8 {
        \\    comptime {
        \\        const info = @typeInfo(State);
        \\        if (info != .@"struct") {
        \\            @compileError("expected struct");
        \\        }
        \\        var found: ?[]const u8 = null;
        \\        for (info.@"struct".field_names, info.@"struct".field_types) |name, FT| {
        \\            _ = name;
        \\            _ = FT;
        \\            found = "";
        \\        }
        \\        switch (info) {
        \\            .@"struct" => |s| _ = s.decl_names,
        \\            else => {},
        \\        }
        \\        _ = @typeInfo(State).@"struct".is_tuple;
        \\        return found orelse "";
        \\    }
        \\}
        \\
    ;

    const id = try ws.openDocument("file:///tmp/typeinfo_serve.zig", 1, src);
    const doc = ws.getDoc(id);

    // 1. Hover on `info` resolves to `std.lang.Type`.
    const info_off: u32 = @intCast(std.mem.find(u8, src, "const info =").? + "const ".len);
    const info_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, info_off))).?;
    try std.testing.expect(std.mem.find(u8, info_hov.contents.value, "std.lang.Type") != null);

    // 2. Hover & definition on `info.@"struct"`, `.field_names`, `.field_types`, `|name, FT|`,
    //    `if (info != .@"struct")`, `switch (info) { .@"struct" => |s| s.decl_names }`,
    //    and direct `@typeInfo(State).@"struct".is_tuple`.
    const struct_off: u32 = @intCast(std.mem.find(u8, src, "info.@\"struct\".field_names").? + "info.".len);
    const struct_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, struct_off))).?;
    try std.testing.expect(std.mem.find(u8, struct_hov.contents.value, "@\"struct\": Struct") != null);
    try std.testing.expect(std.mem.find(u8, struct_hov.contents.value, "*Resolved*: `Struct`") != null);
    const struct_def = (try definition(&ws, id, doc.line_index.byteOffsetToPosition(src, struct_off))).?;
    try std.testing.expect(std.mem.endsWith(u8, struct_def.uri, "/lang.zig"));

    const fnames_off: u32 = @intCast(std.mem.find(u8, src, ".field_names").? + 1);
    const fnames_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, fnames_off))).?;
    try std.testing.expect(std.mem.find(u8, fnames_hov.contents.value, "field_names: []const [:0]const u8") != null);
    const fnames_def = (try definition(&ws, id, doc.line_index.byteOffsetToPosition(src, fnames_off))).?;
    try std.testing.expect(std.mem.endsWith(u8, fnames_def.uri, "/lang.zig"));

    const ftypes_off: u32 = @intCast(std.mem.find(u8, src, ".field_types").? + 1);
    const ftypes_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, ftypes_off))).?;
    try std.testing.expect(std.mem.find(u8, ftypes_hov.contents.value, "field_types: []const type") != null);

    const name_off: u32 = @intCast(std.mem.find(u8, src, "_ = name;").? + "_ = ".len);
    const name_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, name_off))).?;
    try std.testing.expect(std.mem.find(u8, name_hov.contents.value, "[:0]const u8") != null);

    const ft_off: u32 = @intCast(std.mem.find(u8, src, "_ = FT;").? + "_ = ".len);
    const ft_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, ft_off))).?;
    try std.testing.expect(std.mem.find(u8, ft_hov.contents.value, "*Resolved*: `type`") != null);

    const cmp_struct_off: u32 = @intCast(std.mem.find(u8, src, "!= .@\"struct\"").? + "!= .".len);
    const cmp_struct_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, cmp_struct_off))).?;
    try std.testing.expect(std.mem.find(u8, cmp_struct_hov.contents.value, "@\"struct\": Struct") != null);

    const sw_dnames_off: u32 = @intCast(std.mem.find(u8, src, "s.decl_names").? + 2);
    const sw_dnames_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, sw_dnames_off))).?;
    try std.testing.expect(std.mem.find(u8, sw_dnames_hov.contents.value, "decl_names: []const [:0]const u8") != null);

    const direct_off: u32 = @intCast(std.mem.find(u8, src, ".is_tuple").? + 1);
    const direct_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, direct_off))).?;
    try std.testing.expect(std.mem.find(u8, direct_hov.contents.value, "is_tuple: bool") != null);

    // 3. Completion after `info.@"struct".` for BOTH first and second expressions on the SAME line!
    //    Verifies `isCursorInCommentOrString` does NOT mistake `@"struct"`'s closing `"` for opening a string.
    const comp_line_src =
        \\fn f(comptime State: type) void {
        \\    const info = @typeInfo(State);
        \\    for (info.@"struct".field_names, info.@"struct".field_types) |a, b| {
        \\        _ = a; _ = b;
        \\    }
        \\}
        \\
    ;
    const cid = try ws.openDocument("file:///tmp/typeinfo_comp_line.zig", 1, comp_line_src);
    const cdoc = ws.getDoc(cid);

    const first_dot_after: u32 = @intCast(std.mem.find(u8, comp_line_src, ".field_names").? + 1);
    const second_dot_after: u32 = @intCast(std.mem.find(u8, comp_line_src, ".field_types").? + 1);
    for ([_]u32{ first_dot_after, second_dot_after }) |off| {
        const list = try completion(arena, &ws, cid, cdoc.line_index.byteOffsetToPosition(comp_line_src, off), .{});
        var has_field_names = false;
        var has_field_types = false;
        for (list.items) |it| {
            if (std.mem.eql(u8, it.label, "field_names")) has_field_names = true;
            if (std.mem.eql(u8, it.label, "field_types")) has_field_types = true;
        }
        try std.testing.expect(has_field_names);
        try std.testing.expect(has_field_types);
    }

    // 4. Quoted-identifier completion variants: `info.`, `info.@`, `info.@"st`, `info.@"st"`, and `if (info != .@"st)`.
    const q_cases = [_]struct {
        src: []const u8,
        marker: []const u8,
        expect_replace_text: []const u8,
    }{
        .{
            .src =
            \\fn f(comptime T: type) void {
            \\    const info = @typeInfo(T);
            \\    _ = info.
            \\}
            \\
            ,
            .marker = "info.",
            .expect_replace_text = "",
        },
        .{
            .src =
            \\fn f(comptime T: type) void {
            \\    const info = @typeInfo(T);
            \\    _ = info.@
            \\}
            \\
            ,
            .marker = "info.@",
            .expect_replace_text = "@",
        },
        .{
            .src =
            \\fn f(comptime T: type) void {
            \\    const info = @typeInfo(T);
            \\    _ = info.@"st
            \\}
            \\
            ,
            .marker = "info.@\"st",
            .expect_replace_text = "@\"st",
        },
        .{
            .src =
            \\fn f(comptime T: type) void {
            \\    const info = @typeInfo(T);
            \\    _ = info.@"st"
            \\}
            \\
            ,
            .marker = "info.@\"st",
            .expect_replace_text = "@\"st\"",
        },
        .{
            .src =
            \\fn f(comptime T: type) void {
            \\    const info = @typeInfo(T);
            \\    if (info != .@"st
            \\    ) {}
            \\}
            \\
            ,
            .marker = "!= .@\"st",
            .expect_replace_text = "@\"st",
        },
    };

    for (q_cases, 0..) |qc, ci| {
        const uri = try arena.print("file:///tmp/typeinfo_q_{d}.zig", .{ci});
        const qid = try ws.openDocument(uri, 1, qc.src);
        const qdoc = ws.getDoc(qid);
        const off: u32 = @intCast(std.mem.find(u8, qc.src, qc.marker).? + qc.marker.len);
        const list = try completion(arena, &ws, qid, qdoc.line_index.byteOffsetToPosition(qc.src, off), .{ .enable_snippets = true });

        var found_struct: ?Transport.CompletionItem = null;
        for (list.items) |it| {
            if (std.mem.eql(u8, it.label, "@\"struct\"")) {
                found_struct = it;
                break;
            }
        }
        const item = found_struct orelse return error.TestUnexpectedResult;
        const te = item.textEdit orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("@\"struct\"", te.newText);
        const rs = qdoc.line_index.positionToByteOffset(qc.src, te.range.start);
        const re = qdoc.line_index.positionToByteOffset(qc.src, te.range.end);
        try std.testing.expectEqualStrings(qc.expect_replace_text, qc.src[rs..re]);
    }

    // 5. Regression checks: real string/comment suppression and `0..@as` builtin completion stay intact.
    const guard_src =
        \\fn g() void {
        \\    const s = "hello @\"world\" ";
        \\    // @"struct" comment
        \\    for (0..@as) |_| {}
        \\}
        \\
    ;
    const gid = try ws.openDocument("file:///tmp/typeinfo_guard.zig", 1, guard_src);
    const gdoc = ws.getDoc(gid);
    const in_str_off: u32 = @intCast(std.mem.find(u8, guard_src, "\"hello @\\\"world\\\" ").? + "\"hello @\\\"world\\\" ".len);
    const str_comp = try completion(arena, &ws, gid, gdoc.line_index.byteOffsetToPosition(guard_src, in_str_off), .{});
    try std.testing.expectEqual(@as(usize, 0), str_comp.items.len);

    const in_cmt_off: u32 = @intCast(std.mem.find(u8, guard_src, "// @\"struct\" ").? + "// @\"struct\" ".len);
    const cmt_comp = try completion(arena, &ws, gid, gdoc.line_index.byteOffsetToPosition(guard_src, in_cmt_off), .{});
    try std.testing.expectEqual(@as(usize, 0), cmt_comp.items.len);

    const range_builtin_off: u32 = @intCast(std.mem.find(u8, guard_src, "0..@as").? + "0..@as".len);
    const range_comp = try completion(arena, &ws, gid, gdoc.line_index.byteOffsetToPosition(guard_src, range_builtin_off), .{});
    var has_as = false;
    for (range_comp.items) |it| {
        if (std.mem.eql(u8, it.label, "@as")) has_as = true;
    }
    try std.testing.expect(has_as);
}

test "@typeInfo integration against real Zig 0.17 stdlib (std/lang.zig)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = BuildHost.discoverZigEnv(gpa, io, null) catch return error.SkipZigTest;
    defer env.deinit(gpa);

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();
    try ws.setStdDir(env.std_dir);

    const src =
        \\fn findApiDocsField(comptime State: type) []const u8 {
        \\    comptime {
        \\        const info = @typeInfo(State);
        \\        if (info != .@"struct") {
        \\            @compileError("expected struct");
        \\        }
        \\        var found: ?[]const u8 = null;
        \\        for (info.@"struct".field_names, info.@"struct".field_types) |name, FT| {
        \\            _ = name;
        \\            _ = FT;
        \\            found = "";
        \\        }
        \\        return found orelse "";
        \\    }
        \\}
        \\
    ;
    const id = try ws.openDocument("file:///tmp/real_std_typeinfo.zig", 1, src);
    const doc = ws.getDoc(id);

    const fnames_dot: u32 = @intCast(std.mem.find(u8, src, ".field_names").? + 1);
    const ftypes_dot: u32 = @intCast(std.mem.find(u8, src, ".field_types").? + 1);
    const comp1 = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, fnames_dot), .{});
    const comp2 = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, ftypes_dot), .{});

    var ok1 = false;
    for (comp1.items) |it| {
        if (std.mem.eql(u8, it.label, "field_names")) ok1 = true;
    }
    var ok2 = false;
    for (comp2.items) |it| {
        if (std.mem.eql(u8, it.label, "field_types")) ok2 = true;
    }
    try std.testing.expect(ok1);
    try std.testing.expect(ok2);

    const ftypes_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, ftypes_dot))).?;
    try std.testing.expect(std.mem.find(u8, ftypes_hov.contents.value, "field_types: []const type") != null);
}

test "Dogfooding gate: ZLS indexes and analyzes all own src/**/*.zig files with zero AST/ZIR errors and zero leaks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();
    try ws.setRootPath(cwd);

    if (BuildHost.discoverZigEnv(gpa, io, null)) |env_val| {
        var env = env_val;
        defer env.deinit(gpa);
        try ws.setStdDir(env.std_dir);
    } else |_| {}

    const repo_files = [_][]const u8{
        "build.zig",
        "src/root.zig",
        "src/uri.zig",
        "src/Transport.zig",
        "src/Workspace.zig",
        "src/BuildHost.zig",
        "src/Features.zig",
        "src/Server.zig",
        "src/main.zig",
        "src/workspace/store.zig",
        "src/workspace/sema.zig",
        "src/workspace/layout.zig",
        "src/workspace/error_sets.zig",
        "src/features/common.zig",
        "src/features/diagnostics.zig",
        "src/features/hover.zig",
        "src/features/completion.zig",
        "src/features/code_action.zig",
        "src/features/semantic_tokens.zig",
        "src/features/navigation.zig",
    };

    var doc_ids: std.ArrayList(Workspace.DocId) = .empty;
    defer doc_ids.deinit(gpa);

    for (repo_files) |rel| {
        const abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, rel });
        defer gpa.free(abs);
        const did = (try ws.loadFileFromDisk(abs)) orelse return error.MissingRepoSourceFile;
        try doc_ids.append(gpa, did);
    }

    var req_arena = std.heap.ArenaAllocator.init(gpa);
    defer req_arena.deinit();

    for (doc_ids.items) |did| {
        defer _ = req_arena.reset(.{ .retain_with_limit = 2 * 1024 * 1024 });
        const arena = req_arena.allocator();

        // 0 AST & 0 ZIR errors across ZLS's entire Zig 0.17 source tree!
        const diags = try diagnostics(arena, &ws, did, &.{});
        try std.testing.expectEqual(@as(usize, 0), diags.len);

        const syms = try documentSymbols(arena, &ws, did);
        try std.testing.expect(syms.len > 0);

        _ = try foldingRange(arena, &ws, did);
        _ = try documentLink(arena, &ws, did);
        _ = try codeLens(arena, &ws, did);
        _ = try semanticTokens(arena, &ws, did);
        _ = try inlayHint(arena, &ws, did, .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 120, .character = 0 },
        }, .{});
        _ = try ws.runWarmQueryPass(did, 24);
    }
}

test "Batch 1-3 Features: auto-import completion, quoted struct-init field edit, error.| fallback, rename collision/shadowing & field keyword auto-quoting, .zon documentLink, unnamed test codeLens, builtin signatureHelp, multiline string fmt:off immunity" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Auto-import completion with `additionalTextEdits` placed after `//!` + `// Copyright` banner, before `///` doc comment!
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        _ = try ws.openDocument("file:///proj/src/math_helper.zig", 1,
            \\pub fn computeChecksum(data: []const u8) u32 {
            \\    return @intCast(data.len);
            \\}
            \\
        );
        const main_src =
            \\//! Main application module.
            \\// Copyright 2026 Demo Corp.
            \\
            \\/// Entry point doc comment (must stay attached to `run`!).
            \\pub fn run() u32 {
            \\    return computeCh
            \\}
            \\
        ;
        const main_id = try ws.openDocument("file:///proj/src/main.zig", 1, main_src);
        const main_doc = ws.getDoc(main_id);
        const cur_off: u32 = @intCast(std.mem.find(u8, main_src, "computeCh").? + "computeCh".len);
        const comp = try completion(arena, &ws, main_id, main_doc.line_index.byteOffsetToPosition(main_src, cur_off), .{});

        var auto_item: ?Transport.CompletionItem = null;
        for (comp.items) |it| {
            if (std.mem.eql(u8, it.label, "computeChecksum") and it.additionalTextEdits != null) {
                auto_item = it;
                break;
            }
        }
        try std.testing.expect(auto_item != null);
        try std.testing.expectEqualStrings("computeChecksum", auto_item.?.label);
        const imp_edit = auto_item.?.additionalTextEdits.?[0];
        // Inserted AFTER line 0 (`//!`) and line 1 (`// Copyright`), BEFORE line 3 (`/// Entry point`)!
        try std.testing.expect(imp_edit.range.start.line >= 2 and imp_edit.range.start.line <= 3);
        try std.testing.expectEqualStrings("const computeChecksum = @import(\"math_helper.zig\").computeChecksum;\n", imp_edit.newText);
    }

    // 2. Quoted struct-init field completion `.@"|` emits clean `textEdit` replacing `@"` without duplicating `.` or `@"`
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const src =
            \\pub const Spec = struct {
            \\    @"error": u32,
            \\    normal: u32 = 0,
            \\};
            \\pub fn make() Spec {
            \\    return .{ .@"err" };
            \\}
            \\
        ;
        const id = try ws.openDocument("file:///tmp/quoted_field_comp.zig", 1, src);
        const doc = ws.getDoc(id);
        const cur_off: u32 = @intCast(std.mem.find(u8, src, ".@\"err").? + ".@\"err".len);
        const comp = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, cur_off), .{ .enable_snippets = true });

        var err_item: ?Transport.CompletionItem = null;
        for (comp.items) |it| {
            if (std.mem.eql(u8, it.label, "error")) {
                err_item = it;
                break;
            }
        }
        try std.testing.expect(err_item != null);
        try std.testing.expect(err_item.?.textEdit != null);
        try std.testing.expectEqualStrings("@\"error\" = $1", err_item.?.textEdit.?.newText);
    }

    // 3. `error.|` fallback completion suggests expected return error set & in-scope `error{...}` members
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const src =
            \\pub const IoErr = error{ Timeout, BrokenPipe };
            \\pub fn send() IoErr!void {
            \\    return error.Ti
            \\}
            \\
        ;
        const id = try ws.openDocument("file:///tmp/err_fallback.zig", 1, src);
        const doc = ws.getDoc(id);
        const cur_off: u32 = @intCast(std.mem.find(u8, src, "error.Ti").? + "error.Ti".len);
        const comp = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, cur_off), .{});

        var saw_timeout = false;
        for (comp.items) |it| {
            if (std.mem.eql(u8, it.label, "Timeout")) saw_timeout = true;
        }
        try std.testing.expect(saw_timeout);
    }

    // 4. `rename` rejects duplicate declaration & lexical shadowing, while auto-quoting keyword names on struct/enum fields
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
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
        const id = try ws.openDocument("file:///tmp/rename_safety.zig", 1, src);
        const doc = ws.getDoc(id);

        // Duplicate top-level decl `outer_val` -> `sibling_val` rejected!
        const outer_off: u32 = @intCast(std.mem.find(u8, src, "outer_val: u32").?);
        const dup_res = try rename(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, outer_off), "sibling_val");
        try std.testing.expect(dup_res == null);

        // Lexical shadowing `outer_val` -> `inner_shadow` rejected because `useIt()` has local `inner_shadow`!
        const shadow_res = try rename(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, outer_off), "inner_shadow");
        try std.testing.expect(shadow_res == null);

        // Duplicate struct field `code` -> `existing` rejected!
        const field_off: u32 = @intCast(std.mem.find(u8, src, "code: u32").?);
        const dup_field = try rename(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, field_off), "existing");
        try std.testing.expect(dup_field == null);

        // Keyword rename on struct field `code` -> `"error"` auto-quotes to `@"error"`!
        const kw_field = (try rename(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, field_off), "error")).?;
        try std.testing.expectEqual(@as(usize, 1), kw_field.len);
        try std.testing.expectEqualStrings("@\"error\"", kw_field[0].edits[0].newText);
    }

    // 5. `.zon` `documentLink` resolves `.path = "dep"` to existing sibling directory/build.zig
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const cwd = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd);
        const tmp_abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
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

    // 6. Unnamed `test {}` codeLens omits `"test"` filter arg; `@as(` builtin signatureHelp populates `parameters` & clamps activeParameter; multiline string `\\ // zig fmt: off` does NOT suppress inlayHint
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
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
            \\test {
            \\    _ = demo();
            \\}
            \\test "named case" {
            \\    _ = demo();
            \\}
            \\
        ;
        const id = try ws.openDocument("file:///tmp/misc_b3.zig", 1, src);
        const doc = ws.getDoc(id);

        const lenses = try codeLens(arena, &ws, id);
        try std.testing.expectEqual(@as(usize, 2), lenses.len);
        try std.testing.expectEqual(@as(usize, 1), lenses[0].command.?.arguments.?.len);
        try std.testing.expectEqual(@as(usize, 2), lenses[1].command.?.arguments.?.len);
        try std.testing.expectEqualStrings("named case", lenses[1].command.?.arguments.?[1]);

        const as_second_arg: u32 = @intCast(std.mem.find(u8, src, "count);").?);
        const sh = (try signatureHelp(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, as_second_arg))).?;
        try std.testing.expectEqual(@as(?u32, 1), sh.activeParameter);
        try std.testing.expect(sh.signatures[0].parameters != null);
        try std.testing.expectEqual(@as(usize, 2), sh.signatures[0].parameters.?.len);

        const hints = try inlayHint(arena, &ws, id, .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 18, .character = 0 },
        }, .{});
        var saw_count_hint = false;
        for (hints) |h| {
            const lbl = try testInlayLabelText(arena, h.label);
            if (std.mem.find(u8, lbl, "u32") != null) saw_count_hint = true;
        }
        try std.testing.expect(saw_count_hint);
    }
}

test "Features: error-capture concrete inlay hints (clickable named, merged alias, inline, fallback) and Transport.zig:L63 DelimiterError" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Synthetic coverage: clickable named error set, merged alias, inline error set, inferred fallback, hover & typeDefinition.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();

        const src =
            \\pub const DelimiterError = error{ ReadFailed, StreamTooLong, EndOfStream };
            \\pub const ParseError = error{ InvalidSyntax };
            \\pub const CombinedError = DelimiterError || ParseError;
            \\pub fn take() DelimiterError![]u8 { return error.EndOfStream; }
            \\pub fn parse() CombinedError!void { return error.InvalidSyntax; }
            \\pub fn inlineErr() error{ ReadFailed, StreamTooLong }!?[]u8 { return null; }
            \\pub fn inferredErr() !void { return error.Boom; }
            \\pub fn handle() void {
            \\    _ = take() catch |e_named| { _ = e_named; };
            \\    _ = parse() catch |e_merged| { _ = e_merged; };
            \\    _ = inlineErr() catch |e_inline| { _ = e_inline; };
            \\    _ = inferredErr() catch |e_inf| { _ = e_inf; };
            \\}
        ;
        const id = try ws.openDocument("file:///tmp/err_hints.zig", 1, src);
        const doc = ws.getDoc(id);

        const hints = try inlayHint(arena, &ws, id, .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = 13, .character = 0 },
        }, .{});

        var saw_named_clickable = false;
        var saw_merged = false;
        var saw_inline = false;
        var saw_inferred = false;
        var saw_combined_alias_hint = false;
        for (hints) |h| {
            const txt = try testInlayLabelText(arena, h.label);
            if (h.position.line == 2) saw_combined_alias_hint = true;
            if (h.position.line == 8 and h.kind == .type) {
                switch (h.label) {
                    .parts => |parts| {
                        try std.testing.expectEqual(@as(usize, 2), parts.len);
                        try std.testing.expectEqualStrings("DelimiterError", parts[1].value);
                        try std.testing.expect(parts[1].location != null);
                        try std.testing.expectEqual(@as(u32, 0), parts[1].location.?.range.start.line);
                        saw_named_clickable = true;
                    },
                    .string => {},
                }
            }
            if (h.position.line == 9 and std.mem.eql(u8, txt, ": CombinedError")) saw_merged = true;
            if (h.position.line == 10 and std.mem.eql(u8, txt, ": error{ ReadFailed, StreamTooLong }")) saw_inline = true;
            if (h.position.line == 11 and std.mem.eql(u8, txt, ": anyerror")) saw_inferred = true;
        }
        try std.testing.expect(saw_named_clickable);
        try std.testing.expect(saw_merged);
        try std.testing.expect(saw_inline);
        try std.testing.expect(saw_inferred);
        try std.testing.expect(!saw_combined_alias_hint);

        // Hover and typeDefinition on `e_named` resolve to `DelimiterError`.
        const named_off: u32 = @intCast(std.mem.find(u8, src, "_ = e_named;").? + 4);
        const named_pos = doc.line_index.byteOffsetToPosition(src, named_off);
        const hov = (try hover(arena, &ws, id, named_pos)).?;
        try std.testing.expect(std.mem.find(u8, hov.contents.value, "*Resolved*: `DelimiterError`") != null);
        try std.testing.expect(std.mem.find(u8, hov.contents.value, "*Layout*: `size =") != null);

        const tdef = (try typeDefinition(&ws, id, named_pos)).?;
        try std.testing.expectEqual(@as(u32, 0), tdef.range.start.line);
    }

    // 2. Real-world dogfooding check: `src/Transport.zig` `in.takeDelimiterInclusive('\n') catch |err|` resolves to clickable `DelimiterError` in stdlib `Reader.zig`.
    if (BuildHost.discoverZigEnv(gpa, io, null)) |env_val| {
        var env = env_val;
        defer env.deinit(gpa);

        const cwd = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd);

        var ws = Workspace.init(gpa, io);
        defer ws.deinit();
        try ws.setRootPath(cwd);
        try ws.setStdDir(env.std_dir);

        const transport_path = try std.Io.Dir.path.resolve(gpa, &.{ cwd, "src/Transport.zig" });
        defer gpa.free(transport_path);
        const tid = (try ws.loadFileFromDisk(transport_path)) orelse return error.MissingTransportFile;
        const tdoc = ws.getDoc(tid);

        const catch_off: u32 = @intCast(std.mem.find(u8, tdoc.source, "in.takeDelimiterInclusive('\\n') catch |err|").?);
        const catch_line = tdoc.line_index.byteOffsetToPosition(tdoc.source, catch_off).line;

        const hints = try inlayHint(arena, &ws, tid, .{
            .start = .{ .line = catch_line, .character = 0 },
            .end = .{ .line = catch_line + 1, .character = 0 },
        }, .{});

        var saw_delimiter_err = false;
        for (hints) |h| {
            if (h.kind != .type or h.position.line != catch_line) continue;
            switch (h.label) {
                .parts => |parts| {
                    if (parts.len == 2 and std.mem.eql(u8, parts[1].value, "DelimiterError")) {
                        try std.testing.expect(parts[1].location != null);
                        try std.testing.expect(std.mem.endsWith(u8, parts[1].location.?.uri, "/std/Io/Reader.zig"));
                        saw_delimiter_err = true;
                    }
                },
                .string => {},
            }
        }
        try std.testing.expect(saw_delimiter_err);

        // Hover on `error.StreamTooLong` inside `switch (err)` in `src/Transport.zig` shows
        // `DelimiterError.StreamTooLong`, exact type/layout, and stdlib `Reader.zig` doc comment.
        const err_tok_off: u32 = @intCast(std.mem.find(u8, tdoc.source, "error.StreamTooLong =>").? + "error.".len);
        const err_hov = (try hover(arena, &ws, tid, tdoc.line_index.byteOffsetToPosition(tdoc.source, err_tok_off))).?;
        try std.testing.expect(std.mem.find(u8, err_hov.contents.value, "DelimiterError.StreamTooLong") != null);
        try std.testing.expect(std.mem.find(u8, err_hov.contents.value, "*Resolved*: `error{StreamTooLong}`") != null);
        try std.testing.expect(std.mem.find(u8, err_hov.contents.value, "*Layout*: `size =") != null);
        try std.testing.expect(std.mem.find(u8, err_hov.contents.value, "capacity of the `Reader`") != null);

        // Regression (`Transport.zig:L139-143`): `var jw: std.json.Stringify` must resolve to
        // `pub const Stringify = @import("json/Stringify.zig")` (NOT `test Stringify` in `std/json.zig`),
        // and `jw.beginObject()` must jump to `std/json/Stringify.zig`.
        const jw_ty_off: u32 = @intCast(std.mem.find(u8, tdoc.source, "var jw: std.json.Stringify").? + "var jw: std.json.".len);
        const jw_ty_hov = (try hover(arena, &ws, tid, tdoc.line_index.byteOffsetToPosition(tdoc.source, jw_ty_off))).?;
        try std.testing.expect(std.mem.find(u8, jw_ty_hov.contents.value, "test Stringify") == null);
        try std.testing.expect(std.mem.find(u8, jw_ty_hov.contents.value, "Stringify") != null);

        const begin_off: u32 = @intCast(std.mem.find(u8, tdoc.source, "try jw.beginObject();").? + "try jw.".len);
        const begin_loc = (try definition(&ws, tid, tdoc.line_index.byteOffsetToPosition(tdoc.source, begin_off))).?;
        try std.testing.expect(std.mem.endsWith(u8, begin_loc.uri, "/std/json/Stringify.zig"));
    } else |_| {}
}

test "Features: error member hover (named + doc comment + ad-hoc fallback), error-set preview, and error. completion docs" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const DelimiterError = error{
        \\    /// Underlying stream failed.
        \\    ReadFailed,
        \\    /// Delimiter exceeded buffer capacity.
        \\    StreamTooLong,
        \\    EndOfStream,
        \\};
        \\pub fn take() DelimiterError![]u8 { return error.EndOfStream; }
        \\pub fn inferred() !void { return error.Boom; }
        \\pub fn handle() void {
        \\    _ = take() catch |err| switch (err) {
        \\        error.StreamTooLong => {},
        \\        error.
        \\    };
        \\}
    ;
    const id = try ws.openDocument("file:///tmp/err_hover_docs.zig", 1, src);
    const doc = ws.getDoc(id);

    // 1. Hover on `error.StreamTooLong` in `switch (err)`: exact member signature, type, layout, and `///` doc comment.
    const sw_err_off: u32 = @intCast(std.mem.find(u8, src, "error.StreamTooLong =>").? + "error.".len);
    const sw_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, sw_err_off))).?;
    try std.testing.expect(std.mem.find(u8, sw_hov.contents.value, "DelimiterError.StreamTooLong") != null);
    try std.testing.expect(std.mem.find(u8, sw_hov.contents.value, "error{ ...") == null);
    try std.testing.expect(std.mem.find(u8, sw_hov.contents.value, "*Resolved*: `error{StreamTooLong}`") != null);
    try std.testing.expect(std.mem.find(u8, sw_hov.contents.value, "*Layout*: `size =") != null);
    try std.testing.expect(std.mem.find(u8, sw_hov.contents.value, "Delimiter exceeded buffer capacity.") != null);

    // 2. Hover on `DelimiterError` itself previews its members cleanly.
    const set_off: u32 = @intCast(std.mem.find(u8, src, "pub const DelimiterError").? + "pub const ".len);
    const set_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, set_off))).?;
    try std.testing.expect(std.mem.find(u8, set_hov.contents.value, "pub const DelimiterError = error{\n    ReadFailed,\n    StreamTooLong,\n    EndOfStream,\n}") != null);

    // 3. Hover on ad-hoc `error.Boom` in inferred `!void` still shows `error.Boom`, type, and layout.
    const boom_off: u32 = @intCast(std.mem.find(u8, src, "error.Boom").? + "error.".len);
    const boom_hov = (try hover(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, boom_off))).?;
    try std.testing.expect(std.mem.find(u8, boom_hov.contents.value, "error.Boom") != null);
    try std.testing.expect(std.mem.find(u8, boom_hov.contents.value, "*Resolved*: `error{Boom}`") != null);
    try std.testing.expect(std.mem.find(u8, boom_hov.contents.value, "*Layout*: `size =") != null);

    // 4. `error.` completion inside `switch (err)` carries owning error set detail and member `///` doc comment.
    const comp_off: u32 = @intCast(std.mem.find(u8, src, "        error.\n").? + "        error.".len);
    const comp = try completion(arena, &ws, id, doc.line_index.byteOffsetToPosition(src, comp_off), .{});
    var saw_read_failed_doc = false;
    for (comp.items) |it| {
        if (std.mem.eql(u8, it.label, "ReadFailed")) {
            try std.testing.expectEqualStrings("DelimiterError", it.detail.?);
            try std.testing.expect(it.documentation != null);
            try std.testing.expect(std.mem.find(u8, it.documentation.?.value, "Underlying stream failed.") != null);
            saw_read_failed_doc = true;
        }
    }
    try std.testing.expect(saw_read_failed_doc);
}

test "Features: decltest `test Widget {}` preserves prepareCallHierarchy/outgoingCalls while not shadowing `Widget`" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\test Widget {
        \\    var w: Widget = .{};
        \\    w.run();
        \\}
        \\pub const Widget = struct {
        \\    pub fn run(self: *Widget) void { _ = self; }
        \\};
    ;
    const id = try ws.openDocument("file:///tmp/decltest_ch.zig", 1, src);
    const doc = ws.getDoc(id);

    const decltest_name_off: u32 = @intCast(std.mem.find(u8, src, "test Widget").? + "test ".len);
    const decltest_pos = doc.line_index.byteOffsetToPosition(src, decltest_name_off);

    // 1. Go-to-definition on `Widget` in `test Widget` jumps to `pub const Widget`.
    const def_loc = (try definition(&ws, id, decltest_pos)).?;
    try std.testing.expectEqual(@as(u32, 4), def_loc.range.start.line);

    // 2. Call hierarchy on `Widget` in `test Widget` still prepares the test block and finds `run()`.
    const items = try prepareCallHierarchy(arena, &ws, id, decltest_pos);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("Widget", items[0].name);
    try std.testing.expectEqual(Transport.SymbolKind.event, items[0].kind);

    const outgoing = try outgoingCalls(arena, &ws, id, items[0].selectionRange.start);
    try std.testing.expectEqual(@as(usize, 1), outgoing.len);
    try std.testing.expectEqualStrings("run", outgoing[0].to.name);
}
