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

pub const FeatureOptions = common_mod.FeatureOptions;

pub const diagnostics = diagnostics_mod.diagnostics;
pub const compilerDiagToLsp = diagnostics_mod.compilerDiagToLsp;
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
pub const definitionLink = navigation_mod.definitionLink;
pub const typeDefinition = navigation_mod.typeDefinition;
pub const typeDefinitionLink = navigation_mod.typeDefinitionLink;
pub const DocumentSymbolOptions = navigation_mod.DocumentSymbolOptions;
pub const lsp_baseline_symbol_kind_mask = navigation_mod.lsp_baseline_symbol_kind_mask;
pub const documentSymbols = navigation_mod.documentSymbols;
pub const documentSymbolsWithOptions = navigation_mod.documentSymbolsWithOptions;
pub const documentSymbolsFlat = navigation_mod.documentSymbolsFlat;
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

test {
    std.testing.refAllDecls(common_mod);
    std.testing.refAllDecls(diagnostics_mod);
    std.testing.refAllDecls(hover_mod);
    std.testing.refAllDecls(completion_mod);
    std.testing.refAllDecls(code_action_mod);
    std.testing.refAllDecls(semantic_tokens_mod);
    std.testing.refAllDecls(navigation_mod);
}

test "R7: OOM resilience on semanticTokens/codeAction and malformed-AST fuzzing" {
    const gpa = std.testing.allocator;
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
    const test_util = @import("test_util.zig");
    try std.testing.fuzz(FuzzCtx{}, FuzzCtx.testOne, .{
        .corpus = &.{
            test_util.smithSliceCorpus("pub fn f(x: error{A}!void { if (x) |y| return; }"),
            test_util.smithSliceCorpus("const a = @import(\"std\").mem.; const b = .{ .x = "),
            test_util.smithSliceCorpus("switch (e) { .a => if (c) {} else {}"),
            test_util.smithSliceCorpus("const @\"type\" = struct { @\"error\": u8 };"),
        },
    });
}

test "Dogfooding gate: ZLS indexes and analyzes all own src/**/*.zig files with zero AST/ZIR errors and zero leaks" {
    try @import("test_util.zig").requireLiveTests();
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();
    try ws.setRootPath(cwd);

    var env = BuildHost.discoverZigEnv(gpa, io, null) catch return error.SkipZigTest;
    defer env.deinit(gpa);
    try ws.setStdDir(env.std_dir);

    const indexed_count = try ws.indexWorkspaceDir(cwd, 128);
    try std.testing.expect(indexed_count >= 15);

    var doc_ids: std.ArrayList(Workspace.DocId) = .empty;
    defer doc_ids.deinit(gpa);
    var saw_runtime = false;
    var saw_root = false;
    for (0..ws.docCount()) |di| {
        const did = ws.docIdAt(di);
        const doc = ws.getDoc(did);
        if (!std.mem.startsWith(u8, doc.path, cwd)) continue;
        if (std.mem.endsWith(u8, doc.path, "src/server/runtime.zig")) saw_runtime = true;
        if (std.mem.endsWith(u8, doc.path, "src/root.zig")) saw_root = true;
        try doc_ids.append(gpa, did);
    }
    try std.testing.expect(saw_root and saw_runtime);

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

    // Also verify `@typeInfo` resolves against real Zig 0.17 `std/lang.zig` using the already-discovered `std_dir`.
    const ti_src = "fn f(comptime T: type) void { _ = @typeInfo(T).@\"struct\".field_types; }\n";
    const ti_id = try ws.openDocument("file:///tmp/real_std_typeinfo.zig", 1, ti_src);
    const ti_pos = ws.getDoc(ti_id).line_index.byteOffsetToPosition(ti_src, @intCast(std.mem.find(u8, ti_src, "field_types").?));
    const ti_hov = (try hover(req_arena.allocator(), &ws, ti_id, ti_pos)).?;
    try std.testing.expect(std.mem.find(u8, ti_hov.contents.value, "field_types: []const type") != null);
}
