//! Deep module: Incremental Document Store, DOD Symbol/Scope Index, Lazy ZIR,
//! Cross-File Module Graph, and Query-Driven Type/Symbol Resolution Engine.
//!
//! Strict acyclic internal layering (zero cycles, zero `*Internal` public escapes):
//!   store.zig          (leaf: Document, LineIndex, DocumentIndex, ModuleGraph, caches)
//!   sema.zig           (-> store: type/symbol resolution, comptime eval, @typeInfo/std.meta)
//!   error_sets.zig     (-> store, sema)
//!   layout.zig         (-> store, sema)
//!   Workspace.zig      (narrow public facade -> store, sema, error_sets, layout)

const std = @import("std");
const build_options = @import("build_options");
const Ast = std.zig.Ast;
const Zir = std.zig.Zir;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const uri_mod = @import("uri.zig");

const store_mod = @import("workspace/store.zig");
const sema_mod = @import("workspace/sema.zig");
const error_sets_mod = @import("workspace/error_sets.zig");
const layout_mod = @import("workspace/layout.zig");

const Workspace = @This();

// Narrow public domain types
pub const DocId = store_mod.DocId;
pub const ScopeIndex = store_mod.ScopeIndex;
pub const DeclIndex = store_mod.DeclIndex;
pub const ScopeKind = store_mod.ScopeKind;
pub const Scope = store_mod.Scope;
pub const DeclKind = store_mod.DeclKind;
pub const Decl = store_mod.Decl;
pub const DocumentIndex = store_mod.DocumentIndex;
pub const LineIndex = store_mod.LineIndex;
pub const TextChange = store_mod.TextChange;
pub const Document = store_mod.Document;
pub const TypeEnvId = store_mod.TypeEnvId;
pub const SymbolRef = store_mod.SymbolRef;
pub const ContainerTarget = store_mod.ContainerTarget;
pub const ExpectedEnumKind = store_mod.ExpectedEnumKind;
pub const ExpectedEnumTarget = store_mod.ExpectedEnumTarget;
pub const ResolvedType = store_mod.ResolvedType;
pub const BindingValue = store_mod.BindingValue;
pub const WatchedFileKind = store_mod.WatchedFileKind;
pub const ModuleRootInput = store_mod.ModuleRootInput;
pub const InMemoryModuleInput = store_mod.InMemoryModuleInput;
pub const ScopedImportInput = store_mod.ScopedImportInput;
pub const CursorTarget = store_mod.CursorTarget;
pub const ByteSpan = store_mod.ByteSpan;
pub const StructInitContext = store_mod.StructInitContext;
pub const SwitchContext = store_mod.SwitchContext;
pub const ErrorSetResult = store_mod.ErrorSetResult;
pub const TypeLayout = store_mod.TypeLayout;
pub const ParamInfo = store_mod.ParamInfo;
pub const FnSignatureInfo = store_mod.FnSignatureInfo;
pub const CallSiteInfo = store_mod.CallSiteInfo;
pub const BuiltinCallSite = store_mod.BuiltinCallSite;
pub const DotReceiverKind = store_mod.DotReceiverKind;
pub const DotReceiverInfo = store_mod.DotReceiverInfo;
pub const WarmQueryBenchStats = store_mod.WarmQueryBenchStats;
pub const ZirDiagnostic = store_mod.ZirDiagnostic;
pub const ImportSpec = store_mod.ImportSpec;
pub const ImportCandidate = store_mod.ImportCandidate;
pub const max_document_bytes = store_mod.max_document_bytes;

// Pure AST/Index/UTF-16 utility functions
pub const utf8ToUtf16Len = store_mod.utf8ToUtf16Len;
pub const cleanContainerDisplayName = store_mod.cleanContainerDisplayName;
pub const stripQuotedIdent = store_mod.stripQuotedIdent;
pub const extractImportSpecifier = store_mod.extractImportSpecifier;
pub const findScopeAt = store_mod.findScopeAt;
pub const lookupInScopeChain = store_mod.lookupInScopeChain;
pub const lookupMember = store_mod.lookupMember;
pub const declFnProto = store_mod.declFnProto;
pub const findDotReceiverSpan = store_mod.findDotReceiverSpan;
pub const findTokenAtOffset = store_mod.findTokenAtOffset;
pub const isErrorSetMember = store_mod.isErrorSetMember;
pub const findDeclOwningScope = store_mod.findDeclOwningScope;
pub const extractDeclDocComment = store_mod.extractDeclDocComment;
pub const isPathUnderDir = store_mod.isPathUnderDir;
pub const isContainerDeclTag = store_mod.isContainerDeclTag;

store: store_mod,

// -----------------------------------------------------------------------------
// Lifecycle, Configuration & Document Store
// -----------------------------------------------------------------------------

pub fn init(gpa: Allocator, io: ?Io) Workspace {
    return .{ .store = store_mod.init(gpa, io) };
}

pub fn deinit(self: *Workspace) void {
    self.store.deinit();
}

pub fn rootPath(self: *const Workspace) ?[]const u8 {
    return self.store.root_path;
}

pub fn currentRevision(self: *const Workspace) u64 {
    return self.store.revision;
}

pub fn setRootPath(self: *Workspace, path: []const u8) !void {
    try self.store.setRootPath(path);
}

pub fn setStdDir(self: *Workspace, path: []const u8) !void {
    try self.store.setStdDir(path);
}

pub fn setModuleRoot(self: *Workspace, name: []const u8, root_file_path: []const u8) !void {
    try self.store.setModuleRoot(name, root_file_path);
}

pub fn setModuleSource(self: *Workspace, name: []const u8, virtual_path: []const u8, source: []const u8) !DocId {
    return try self.store.setModuleSource(name, virtual_path, source);
}

pub fn setModuleImportEdge(self: *Workspace, owner_dir_or_root: []const u8, import_name: []const u8, target_root_path: []const u8) !void {
    try self.store.setModuleImportEdge(owner_dir_or_root, import_name, target_root_path);
}

pub fn setBuildRootModuleGraph(
    self: *Workspace,
    build_root: []const u8,
    in_memory: []const InMemoryModuleInput,
    modules: []const ModuleRootInput,
    scoped_imports: []const ScopedImportInput,
) !bool {
    return try self.store.setBuildRootModuleGraph(build_root, in_memory, modules, scoped_imports);
}

pub fn removeBuildRootModuleGraph(self: *Workspace, build_root: []const u8) !bool {
    return try self.store.removeBuildRootModuleGraph(build_root);
}

pub fn clearAllBuildRootModuleGraphs(self: *Workspace) !void {
    try self.store.clearAllBuildRootModuleGraphs();
}

pub fn indexWorkspaceDir(self: *Workspace, root_dir: []const u8, max_files: usize) !usize {
    return try self.store.indexWorkspaceDir(root_dir, max_files);
}

pub fn handleWatchedFileChange(self: *Workspace, abs_path: []const u8, kind: WatchedFileKind) !void {
    try self.store.handleWatchedFileChange(abs_path, kind);
}

pub fn docCount(self: *const Workspace) usize {
    return self.store.docCount();
}

pub fn docIdAt(self: *const Workspace, idx: usize) DocId {
    return self.store.docIdAt(idx);
}

pub fn getDoc(self: *const Workspace, id: DocId) *const Document {
    return self.store.getDoc(id);
}

pub fn findByUri(self: *const Workspace, uri: []const u8) ?DocId {
    return self.store.findByUri(uri);
}

pub fn findByPath(self: *const Workspace, path: []const u8) ?DocId {
    return self.store.findByPath(path);
}

pub fn isStdLibDoc(self: *const Workspace, id: DocId) bool {
    return self.store.isStdLibDoc(id);
}

pub fn openDocument(self: *Workspace, uri: []const u8, version: ?i64, text: []const u8) !DocId {
    return try self.store.openDocument(uri, version, text);
}

pub fn applyChanges(self: *Workspace, uri: []const u8, version: ?i64, changes: []const TextChange) !?DocId {
    return try self.store.applyChanges(uri, version, changes);
}

pub fn closeDocument(self: *Workspace, uri: []const u8) void {
    self.store.closeDocument(uri);
}

pub fn loadFileFromDisk(self: *Workspace, abs_path: []const u8) !?DocId {
    return try self.store.loadFileFromDisk(abs_path);
}

pub fn ensureAst(self: *Workspace, id: DocId) !*const Ast {
    return try self.store.ensureAst(id);
}

pub fn ensureIndex(self: *Workspace, id: DocId) !*const DocumentIndex {
    return try self.store.ensureIndex(id);
}

pub fn ensureZir(self: *Workspace, id: DocId) !?*const Zir {
    return try self.store.ensureZir(id);
}

pub fn collectZirDiagnostics(self: *Workspace, arena: Allocator, doc_id: DocId) ![]ZirDiagnostic {
    return try self.store.collectZirDiagnostics(arena, doc_id);
}

// -----------------------------------------------------------------------------
// Encapsulated Import & Module Graph Queries
// -----------------------------------------------------------------------------

pub fn resolveImport(self: *Workspace, from_doc_id: DocId, specifier: []const u8) !?DocId {
    return try self.store.resolveImport(from_doc_id, specifier);
}

pub fn resolveImportPath(self: *const Workspace, arena: Allocator, from_doc_id: DocId, specifier: []const u8, allow_any_relative: bool) !?[]u8 {
    return try self.store.resolveImportPath(arena, from_doc_id, specifier, allow_any_relative);
}

pub fn bestImportSpecifierForTarget(self: *const Workspace, arena: Allocator, from_doc_id: DocId, target_doc_id: DocId) !?[]const u8 {
    return try self.store.bestImportSpecifierForTarget(arena, from_doc_id, target_doc_id);
}

pub fn hasNamedImport(self: *const Workspace, from_doc_id: DocId, name: []const u8) bool {
    return self.store.hasNamedImport(from_doc_id, name);
}

pub fn listImportCandidates(self: *const Workspace, arena: Allocator, from_doc_id: DocId, prefix: []const u8) ![]ImportCandidate {
    return try self.store.listImportCandidates(arena, from_doc_id, prefix);
}

// -----------------------------------------------------------------------------
// Semantic Queries
// -----------------------------------------------------------------------------

pub fn lookupTypeEnvBinding(self: *const Workspace, env_id: TypeEnvId, name: []const u8) ?ResolvedType {
    return self.store.lookupTypeEnvBinding(env_id, name);
}

pub fn resolveExprType(self: *Workspace, doc_id: DocId, scope: ScopeIndex, node: Ast.Node.Index) Allocator.Error!ResolvedType {
    return try sema_mod.resolveExprType(&self.store, doc_id, scope, node, 0);
}

pub fn resolveDeclType(self: *Workspace, doc_id: DocId, decl_idx: DeclIndex) Allocator.Error!ResolvedType {
    return try sema_mod.resolveDeclType(&self.store, doc_id, decl_idx, 0);
}

pub fn resolveDeclTypeWithEnv(self: *Workspace, doc_id: DocId, decl_idx: DeclIndex, env_id: TypeEnvId) Allocator.Error!ResolvedType {
    return try sema_mod.resolveDeclTypeWithEnv(&self.store, doc_id, decl_idx, env_id, 0);
}

pub fn resolveSymbolAt(self: *Workspace, doc_id: DocId, byte_offset: u32) !?CursorTarget {
    const tree = try self.store.ensureAst(doc_id);
    const index = try self.store.ensureIndex(doc_id);

    // Check if cursor sits on an `@import("...")` string literal.
    for (index.imports) |imp| {
        const start = tree.tokenStart(imp.token);
        const end = start + @as(u32, @intCast(tree.tokenSlice(imp.token).len));
        if (byte_offset >= start and byte_offset <= end) {
            if (try self.store.resolveImport(doc_id, imp.specifier)) |target_doc| {
                return .{ .file_root = target_doc };
            }
        }
    }

    const tok = findTokenAtOffset(tree, byte_offset) orelse return null;
    return try self.resolveSymbolAtToken(doc_id, tok);
}

/// Fast-path symbol resolution when the caller already has an identifier `Ast.TokenIndex`
/// (skips linear `index.imports` scan and `findTokenAtOffset` binary search).
pub fn resolveSymbolAtToken(self: *Workspace, doc_id: DocId, tok: Ast.TokenIndex) Allocator.Error!?CursorTarget {
    const tree = try self.store.ensureAst(doc_id);
    const index = try self.store.ensureIndex(doc_id);
    if (tok >= tree.tokens.len or tree.tokenTag(tok) != .identifier) return null;

    const ident = stripQuotedIdent(tree.tokenSlice(tok));
    const byte_offset = tree.tokenStart(tok);
    const scope = findScopeAt(index, byte_offset);

    // Check if this identifier is preceded by `.` (member chain, `error.Name`, struct field init, or contextual enum tag).
    if (tok > 0 and tree.tokenTag(tok - 1) == .period) {
        // Error literal `error.<Name>`: resolve to the declaring `error{ Name }` member in
        // enclosing switch scrutinee or enclosing function's return error set.
        if (tok >= 2 and tree.tokenTag(tok - 2) == .keyword_error) {
            if (try error_sets_mod.resolveErrorDeclAt(&self.store, doc_id, scope, byte_offset, ident)) |err_sym| {
                return .{ .decl = err_sym };
            }
            return null;
        }
        if (try sema_mod.resolveDotChainBeforeToken(&self.store, doc_id, scope, tok - 1)) |target| {
            const target_idx = try self.store.ensureIndex(target.doc_id);
            if (lookupMember(target_idx, target.scope, ident)) |member_idx| {
                return .{ .decl = .{ .doc_id = target.doc_id, .decl_index = member_idx, .env_id = target.env_id } };
            }
        }
        // Struct field initializer `.field = value`
        if (tok + 1 < tree.tokens.len and tree.tokenTag(tok + 1) == .equal) {
            if (try sema_mod.resolveEnclosingStructInitContainer(&self.store, doc_id, scope, tok - 1, 0)) |st| {
                const st_idx = try self.store.ensureIndex(st.doc_id);
                if (lookupMember(st_idx, st.scope, ident)) |member_idx| {
                    return .{ .decl = .{ .doc_id = st.doc_id, .decl_index = member_idx, .env_id = st.env_id } };
                }
            }
        }
        // Contextual enum / tagged-union / `FieldEnum` / `DeclEnum` literal `.tag`
        if (try sema_mod.resolveExpectedEnumTarget(&self.store, doc_id, tree.tokenStart(tok - 1))) |enum_target| {
            const target_idx = try self.store.ensureIndex(enum_target.doc_id);
            if (sema_mod.lookupMemberForEnumTarget(target_idx, enum_target, ident)) |member_idx| {
                return .{ .decl = .{ .doc_id = enum_target.doc_id, .decl_index = member_idx, .env_id = enum_target.env_id } };
            }
        }
        // Never fall through to lexical scope for `.ident` (prevents `.id` jumping to local params!).
        return null;
    }

    if (lookupInScopeChain(index, scope, ident)) |decl_idx| {
        return .{ .decl = .{ .doc_id = doc_id, .decl_index = decl_idx } };
    }
    return null;
}

/// Single semantic source of truth for classifying the expression immediately preceding `dot_tok` (`.`).
pub fn classifyDotReceiver(self: *Workspace, doc_id: DocId, dot_tok: Ast.TokenIndex) Allocator.Error!DotReceiverInfo {
    return try sema_mod.classifyDotReceiver(&self.store, doc_id, dot_tok);
}

/// Returns whether `decl_idx` denotes a type or namespace (struct/enum/union/opaque, import alias,
/// type alias, or generic type constructor result) using the core semantic engine.
pub fn isDeclTypeOrNamespace(self: *Workspace, doc_id: DocId, decl_idx: DeclIndex) Allocator.Error!bool {
    const index = try self.store.ensureIndex(doc_id);
    return try sema_mod.isDeclTypeOrNamespace(&self.store, doc_id, index.decls[@backingInt(decl_idx)], 0);
}

pub fn resolveTypeTarget(self: *Workspace, ty: ResolvedType) Allocator.Error!?CursorTarget {
    return try sema_mod.resolveTypeTarget(&self.store, ty);
}

/// Resolves the type declaration target for `textDocument/typeDefinition`.
pub fn resolveTypeDefinitionAt(self: *Workspace, doc_id: DocId, byte_offset: u32) !?CursorTarget {
    const sym_target = (try self.resolveSymbolAt(doc_id, byte_offset)) orelse return null;
    switch (sym_target) {
        .file_root => |fdoc| return .{ .file_root = fdoc },
        .decl => |sym| {
            const tidx = try self.store.ensureIndex(sym.doc_id);
            const decl = tidx.decls[@backingInt(sym.decl_index)];
            switch (decl.kind) {
                .type_struct, .type_enum, .type_union, .type_opaque => return .{ .decl = sym },
                else => {},
            }

            var ty = try sema_mod.resolveDeclTypeWithEnv(&self.store, sym.doc_id, sym.decl_index, sym.env_id, 0);
            if (ty == .function) {
                const fsym = ty.function;
                ty = try sema_mod.resolveFnCallReturnTypeWithEnv(&self.store, fsym.doc_id, fsym.decl_index, fsym.env_id, 1);
            }
            return try sema_mod.resolveTypeTarget(&self.store, ty);
        },
    }
}

pub fn resolveExpectedStructInit(self: *Workspace, doc_id: DocId, byte_offset: u32) !?StructInitContext {
    return try sema_mod.resolveExpectedStructInit(&self.store, doc_id, byte_offset);
}

pub fn resolveSwitchContext(self: *Workspace, doc_id: DocId, byte_offset: u32) !?SwitchContext {
    return try error_sets_mod.resolveSwitchContext(&self.store, doc_id, byte_offset);
}

pub fn evalDeclComptimeValue(self: *Workspace, doc_id: DocId, decl_idx: DeclIndex) !?BindingValue {
    return try sema_mod.evalDeclComptimeValue(&self.store, doc_id, decl_idx);
}

pub fn containerSummaryDecls(self: *Workspace, doc_id: DocId, scope: ScopeIndex) ![]const Decl {
    return try sema_mod.containerSummaryDecls(&self.store, doc_id, scope);
}

pub fn resolveErrorSetForReturn(self: *Workspace, doc_id: DocId, byte_offset: u32) !?ErrorSetResult {
    return try error_sets_mod.resolveErrorSetForReturn(&self.store, doc_id, byte_offset);
}

pub fn computeTypeLayout(self: *Workspace, ty: ResolvedType) Allocator.Error!?TypeLayout {
    return try layout_mod.computeTypeLayout(&self.store, ty);
}

pub fn resolveExpectedEnumTarget(self: *Workspace, doc_id: DocId, byte_offset: u32) !?ExpectedEnumTarget {
    return try sema_mod.resolveExpectedEnumTarget(&self.store, doc_id, byte_offset);
}

pub fn resolveDotChainBeforeToken(self: *Workspace, doc_id: DocId, scope: ScopeIndex, dot_tok: Ast.TokenIndex) !?ContainerTarget {
    return try sema_mod.resolveDotChainBeforeToken(&self.store, doc_id, scope, dot_tok);
}

pub fn getFnSignatureInfo(self: *Workspace, arena: Allocator, sym: SymbolRef, is_method_call: bool) !?FnSignatureInfo {
    return try sema_mod.getFnSignatureInfo(&self.store, arena, sym, is_method_call);
}

pub fn resolveCallSiteAt(self: *Workspace, doc_id: DocId, byte_offset: u32) !?CallSiteInfo {
    return try sema_mod.resolveCallSiteAt(&self.store, doc_id, byte_offset);
}

pub fn resolveBuiltinCallSiteAt(self: *Workspace, doc_id: DocId, byte_offset: u32) Allocator.Error!?BuiltinCallSite {
    return try sema_mod.resolveBuiltinCallSiteAt(&self.store, doc_id, byte_offset);
}

/// Exercises warm-cache semantic queries (`findScopeAt`, `lookupInScopeChain`,
/// `resolveSymbolAt`, `resolveDeclType`) across up to `max_samples` identifier
/// tokens in `doc_id`. Assumes AST + Index are already warmed (or warms them first).
pub fn runWarmQueryPass(self: *Workspace, doc_id: DocId, max_samples: usize) !WarmQueryBenchStats {
    const tree = try self.store.ensureAst(doc_id);
    _ = try self.store.ensureIndex(doc_id);
    const starts = tree.tokens.items(.start);
    const step = @max(@as(usize, 1), tree.tokens.len / @max(@as(usize, 1), max_samples * 3));

    var queries_run: usize = 0;
    var resolved_count: usize = 0;
    var ti: usize = 0;
    while (ti < tree.tokens.len and queries_run < max_samples) : (ti += step) {
        const tok: Ast.TokenIndex = @intCast(ti);
        if (tree.tokenTag(tok) != .identifier) continue;
        queries_run += 1;
        if (try self.resolveSymbolAt(doc_id, starts[ti])) |target| {
            resolved_count += 1;
            if (target == .decl) {
                _ = try self.resolveDeclType(target.decl.doc_id, target.decl.decl_index);
            }
        }
    }
    return .{
        .queries_run = queries_run,
        .resolved_count = resolved_count,
        .cache_entries = self.store.expr_cache.count(),
    };
}

// -----------------------------------------------------------------------------
// Unit Tests
// -----------------------------------------------------------------------------

test "R2: Workspace internal submodules are wired and strictly acyclic" {
    // References all internal submodules so their unit tests run in `zig build test`
    // and enforces zero `*Internal` public leaks on `Workspace`.
    std.testing.refAllDecls(store_mod);
    std.testing.refAllDecls(sema_mod);
    std.testing.refAllDecls(error_sets_mod);
    std.testing.refAllDecls(layout_mod);
    comptime {
        if (@typeInfo(Workspace).@"struct".field_names.len != 1) {
            @compileError("Workspace facade must hold only the private `store` field");
        }
        for (@typeInfo(Workspace).@"struct".decl_names) |decl_name| {
            if (std.mem.endsWith(u8, decl_name, "Internal")) {
                @compileError("Workspace must not expose *Internal public symbol: " ++ decl_name);
            }
        }
    }
}

test "LineIndex UTF-16 conversion and incremental edits" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const uri = "file:///tmp/test_inc.zig";
    const id = try ws.openDocument(uri, 1, "const a = 1;\n// 你好🚀\nconst b = 2;\n");
    const doc = ws.getDoc(id);

    // Line 1: "// 你好🚀" -> '/' '/' ' ' (3) + 你(1) + 好(1) + 🚀(2 UTF-16 units) = 7
    const pos = doc.line_index.byteOffsetToPosition(doc.source, @intCast(doc.source.len - "const b = 2;\n".len - 1));
    try std.testing.expectEqual(@as(u32, 1), pos.line);
    try std.testing.expectEqual(@as(u32, 7), pos.character);

    // Apply incremental edit replacing `1` with `42`
    _ = try ws.applyChanges(uri, 2, &.{.{
        .range = .{
            .start = .{ .line = 0, .character = 10 },
            .end = .{ .line = 0, .character = 11 },
        },
        .text = "42",
    }});
    try std.testing.expectEqualStrings("const a = 42;\n// 你好🚀\nconst b = 2;\n", ws.getDoc(id).source);
}

test "Workspace resolves structs, generic type constructors, dot chains, and ZIR" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\/// A 2D point.
        \\pub const Point = struct {
        \\    x: i32,
        \\    y: i32,
        \\
        \\    pub fn origin() Point {
        \\        return .{ .x = 0, .y = 0 };
        \\    }
        \\};
        \\
        \\pub fn Box(comptime T: type) type {
        \\    return struct {
        \\        value: T,
        \\        pub fn unwrap(self: @This()) T {
        \\            return self.value;
        \\        }
        \\    };
        \\}
        \\
        \\pub fn demo() i32 {
        \\    const p: *const Point = &Point.origin();
        \\    const b: Box(i32) = .{ .value = 1 };
        \\    _ = b.unwrap();
        \\    return p.x;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/demo.zig", 1, src);
    const zir = (try ws.ensureZir(id)).?;
    try std.testing.expect(!zir.hasCompileErrors());

    // Cursor on `x` in `return p.x;`
    const px_offset: u32 = @intCast(std.mem.find(u8, src, "p.x").? + 2);
    const target = (try ws.resolveSymbolAt(id, px_offset)).?;
    const idx = try ws.ensureIndex(id);
    try std.testing.expectEqualStrings("x", idx.decls[@backingInt(target.decl.decl_index)].name);

    // Cursor on `unwrap` in `b.unwrap()` (generic type constructor resolution!)
    const bu_offset: u32 = @intCast(std.mem.find(u8, src, "b.unwrap").? + 2);
    const u_target = (try ws.resolveSymbolAt(id, bu_offset)).?;
    try std.testing.expectEqualStrings("unwrap", idx.decls[@backingInt(u_target.decl.decl_index)].name);
}

test "LineIndex.applyEdit matches full rebuild across multi-line, single-line, and UTF-16 edits" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const uri = "file:///tmp/line_inc.zig";
    const id = try ws.openDocument(uri, 1, "line0\nline1\nline2\nline3\n");
    const initial_rev = ws.currentRevision();

    // No-op edit does not bump revision.
    _ = try ws.applyChanges(uri, 2, &.{.{
        .range = .{
            .start = .{ .line = 1, .character = 0 },
            .end = .{ .line = 1, .character = 5 },
        },
        .text = "line1",
    }});
    try std.testing.expectEqual(initial_rev, ws.currentRevision());

    // Batch of incremental edits: insert multi-line block, then delete across newline, then add UTF-16 emoji.
    _ = try ws.applyChanges(uri, 3, &.{
        .{
            .range = .{
                .start = .{ .line = 1, .character = 2 },
                .end = .{ .line = 1, .character = 4 },
            },
            .text = "A\nB\nC",
        },
        .{
            .range = .{
                .start = .{ .line = 3, .character = 1 },
                .end = .{ .line = 4, .character = 4 },
            },
            .text = "_",
        },
        .{
            .range = .{
                .start = .{ .line = 0, .character = 5 },
                .end = .{ .line = 0, .character = 5 },
            },
            .text = "🚀",
        },
    });

    const doc = ws.getDoc(id);
    var expected_li = try LineIndex.build(gpa, doc.source);
    defer expected_li.deinit(gpa);
    try std.testing.expectEqualSlices(u32, expected_li.line_starts, doc.line_index.line_starts);

    // Verify UTF-16 round-trip on emoji line ("line0🚀" -> 5 + 2 = 7 UTF-16 units).
    const off_after_emoji = doc.line_index.positionToByteOffset(doc.source, .{ .line = 0, .character = 7 });
    try std.testing.expectEqual(@as(u32, 9), off_after_emoji);
    const roundtrip = doc.line_index.byteOffsetToPosition(doc.source, off_after_emoji);
    try std.testing.expectEqual(@as(u32, 0), roundtrip.line);
    try std.testing.expectEqual(@as(u32, 7), roundtrip.character);
}

test "Large scope hash index, O(depth*log k) findScopeAt, and warm query pass" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    var src_buf: std.ArrayList(u8) = .empty;
    defer src_buf.deinit(gpa);

    try src_buf.appendSlice(gpa, "pub const BigStruct = struct {\n");
    for (0..64) |i| {
        const line = try gpa.print("    field_{d}: i32,\n", .{i});
        defer gpa.free(line);
        try src_buf.appendSlice(gpa, line);
    }
    try src_buf.appendSlice(gpa, "};\n");

    for (0..128) |i| {
        const line = try gpa.print("pub const k_{d}: i32 = {d};\n", .{ i, i });
        defer gpa.free(line);
        try src_buf.appendSlice(gpa, line);
    }
    try src_buf.appendSlice(gpa, "pub fn probe(s: BigStruct) i32 {\n    return s.field_63 + k_127;\n}\n");

    const id = try ws.openDocument("file:///tmp/large_scope.zig", 1, src_buf.items);
    const idx = try ws.ensureIndex(id);
    try std.testing.expect(idx.scopes_strictly_nested);
    try std.testing.expect(idx.scopes[0].hash_mask > 0);
    try std.testing.expect(idx.decl_hash_table.len > 0);

    // Verify hash lookups match every generated declaration.
    try std.testing.expect(lookupInScopeChain(idx, .root, "k_0") != null);
    try std.testing.expect(lookupInScopeChain(idx, .root, "k_127") != null);
    try std.testing.expect(lookupInScopeChain(idx, .root, "nonexistent_decl") == null);

    const big_decl = lookupInScopeChain(idx, .root, "BigStruct").?;
    const big_scope = idx.decls[@backingInt(big_decl)].body_scope.unwrap().?;
    try std.testing.expect(idx.scopes[@backingInt(big_scope)].hash_mask > 0);
    try std.testing.expect(lookupMember(idx, big_scope, "field_0") != null);
    try std.testing.expect(lookupMember(idx, big_scope, "field_63") != null);
    try std.testing.expect(lookupMember(idx, big_scope, "field_64") == null);

    // Verify tree-descent `findScopeAt` matches linear scan at sampled byte offsets.
    var off: u32 = 0;
    while (off < src_buf.items.len) : (off += 37) {
        try std.testing.expectEqual(store_mod.findScopeAtLinear(idx, off), findScopeAt(idx, off));
    }

    // Verify warm-cache query helper resolves symbols and warms cache.
    const stats = try ws.runWarmQueryPass(id, 40);
    try std.testing.expect(stats.queries_run > 0);
    try std.testing.expect(stats.resolved_count > 0);
}

test "Capture type resolution: if, while, for, switch tagged union, and catch" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Point = struct {
        \\    x: i32,
        \\    y: i32,
        \\    pub fn next(self: Point) ?Point {
        \\        return self;
        \\    }
        \\};
        \\pub const Value = union(enum) {
        \\    pt: Point,
        \\    num: i64,
        \\    empty,
        \\};
        \\pub fn captures(
        \\    opt_p: ?Point,
        \\    eu_p: anyerror!Point,
        \\    pts: []const Point,
        \\    val: Value,
        \\) i32 {
        \\    if (opt_p) |p| {
        \\        _ = p.x;
        \\    }
        \\    var cur = opt_p;
        \\    while (cur) |w| : (cur = w.next()) {
        \\        _ = w.y;
        \\    }
        \\    for (pts, 0..) |item, idx| {
        \\        _ = item.x;
        \\        _ = idx;
        \\    }
        \\    for (pts) |*ptr_item| {
        \\        _ = ptr_item.y;
        \\    }
        \\    const sw = switch (val) {
        \\        .pt => |up| up.x,
        \\        .num => |n| @as(i32, @intCast(n)),
        \\        .empty => 0,
        \\    };
        \\    _ = sw;
        \\    const ok = eu_p catch |err| {
        \\        _ = err;
        \\        return 0;
        \\    };
        \\    return ok.x;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/captures.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    // `if (opt_p) |p| { _ = p.x; }`
    const if_px: u32 = @intCast(std.mem.find(u8, src, "p.x").? + 2);
    const if_res = (try ws.resolveSymbolAt(id, if_px)).?;
    try std.testing.expectEqualStrings("x", idx.decls[@backingInt(if_res.decl.decl_index)].name);

    // `while (cur) |w| : (cur = w.next()) { _ = w.y; }`
    const wh_next: u32 = @intCast(std.mem.find(u8, src, "w.next").? + 2);
    const wh_next_res = (try ws.resolveSymbolAt(id, wh_next)).?;
    try std.testing.expectEqualStrings("next", idx.decls[@backingInt(wh_next_res.decl.decl_index)].name);

    const wh_wy: u32 = @intCast(std.mem.find(u8, src, "w.y").? + 2);
    const wh_res = (try ws.resolveSymbolAt(id, wh_wy)).?;
    try std.testing.expectEqualStrings("y", idx.decls[@backingInt(wh_res.decl.decl_index)].name);

    // `for (pts, 0..) |item, idx|`: `item.x` -> `Point.x`, `idx` -> `usize`
    const for_ix: u32 = @intCast(std.mem.find(u8, src, "item.x").? + 5);
    const for_res = (try ws.resolveSymbolAt(id, for_ix)).?;
    try std.testing.expectEqualStrings("x", idx.decls[@backingInt(for_res.decl.decl_index)].name);

    const for_idx_off: u32 = @intCast(std.mem.find(u8, src, "_ = idx;").? + 4);
    const for_idx_sym = (try ws.resolveSymbolAt(id, for_idx_off)).?;
    const idx_ty = try ws.resolveDeclType(for_idx_sym.decl.doc_id, for_idx_sym.decl.decl_index);
    try std.testing.expectEqualStrings("usize", idx_ty.primitive);

    // `for (pts) |*ptr_item|`: `ptr_item.y` -> `Point.y`
    const for_ptr_y: u32 = @intCast(std.mem.find(u8, src, "ptr_item.y").? + 9);
    const for_ptr_res = (try ws.resolveSymbolAt(id, for_ptr_y)).?;
    try std.testing.expectEqualStrings("y", idx.decls[@backingInt(for_ptr_res.decl.decl_index)].name);

    // `switch (val) { .pt => |up| up.x, .num => |n| ... }`
    const sw_upx: u32 = @intCast(std.mem.find(u8, src, "up.x").? + 3);
    const sw_res = (try ws.resolveSymbolAt(id, sw_upx)).?;
    try std.testing.expectEqualStrings("x", idx.decls[@backingInt(sw_res.decl.decl_index)].name);

    const sw_n_off: u32 = @intCast(std.mem.find(u8, src, "@intCast(n)").? + 9);
    const sw_n_sym = (try ws.resolveSymbolAt(id, sw_n_off)).?;
    const sw_n_ty = try ws.resolveDeclType(sw_n_sym.decl.doc_id, sw_n_sym.decl.decl_index);
    try std.testing.expectEqualStrings("i64", sw_n_ty.primitive);

    // `catch |err|`: `err` -> `anyerror`
    const err_off: u32 = @intCast(std.mem.find(u8, src, "_ = err;").? + 4);
    const err_sym = (try ws.resolveSymbolAt(id, err_off)).?;
    const err_ty = try ws.resolveDeclType(err_sym.decl.doc_id, err_sym.decl.decl_index);
    try std.testing.expectEqualStrings("anyerror", err_ty.primitive);
}

test "Expected-type contextual enum literal resolution (complete & incomplete)" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Color = enum { red, green, blue };
        \\pub const Inner = struct { color: Color };
        \\pub const Outer = struct { inner: Inner };
        \\pub fn paint(c: Color) Color {
        \\    _ = c;
        \\    return .red;
        \\}
        \\pub fn demo(flag: bool) void {
        \\    var c: Color = .red;
        \\    const opt: ?Color = .green;
        \\    _ = opt;
        \\    c = .blue;
        \\    const cfg: Outer = .{ .inner = .{ .color = .green } };
        \\    _ = cfg;
        \\    _ = paint(.blue);
        \\    if (c == .red and .green == c and !flag) {}
        \\    const chosen: Color = if (flag) .red else .blue;
        \\    _ = switch (chosen) {
        \\        .red => 1,
        \\        .green, .blue => 2,
        \\    };
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/enums.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const color_decl = lookupInScopeChain(idx, .root, "Color").?;
    const color_scope = idx.decls[@backingInt(color_decl)].body_scope.unwrap().?;

    // Check every contextual `.tag` resolves both `resolveExpectedEnumTarget` AND `resolveSymbolAt`!
    const checks = [_]struct { needle: []const u8, delta: usize, tag: []const u8 }{
        .{ .needle = "return .red;", .delta = 8, .tag = "red" },
        .{ .needle = "var c: Color = .red;", .delta = 16, .tag = "red" },
        .{ .needle = "const opt: ?Color = .green;", .delta = 21, .tag = "green" },
        .{ .needle = "c = .blue;", .delta = 5, .tag = "blue" },
        .{ .needle = ".color = .green", .delta = 10, .tag = "green" },
        .{ .needle = "paint(.blue)", .delta = 7, .tag = "blue" },
        .{ .needle = "c == .red", .delta = 6, .tag = "red" },
        .{ .needle = ".green == c", .delta = 1, .tag = "green" },
        .{ .needle = "if (flag) .red", .delta = 11, .tag = "red" },
        .{ .needle = "else .blue;", .delta = 6, .tag = "blue" },
        .{ .needle = ".red => 1", .delta = 1, .tag = "red" },
        .{ .needle = ".green, .blue", .delta = 9, .tag = "blue" },
    };

    for (checks) |chk| {
        const off: u32 = @intCast(std.mem.find(u8, src, chk.needle).? + chk.delta);
        const ct = (try ws.resolveExpectedEnumTarget(id, off)).?;
        try std.testing.expectEqual(color_scope, ct.scope);

        const sym = (try ws.resolveSymbolAt(id, off)).?;
        try std.testing.expectEqualStrings(chk.tag, idx.decls[@backingInt(sym.decl.decl_index)].name);
    }

    // Incomplete code while typing `.` after `=`, `switch (c) {`, and `==`!
    const incomplete =
        \\pub const Color = enum { red, green };
        \\pub fn f(c: Color) void {
        \\    var a: Color = .
        \\    if (c == .) {}
        \\    switch (c) { . }
        \\}
    ;
    const inc_id = try ws.openDocument("file:///tmp/enums_inc.zig", 1, incomplete);
    const inc_idx = try ws.ensureIndex(inc_id);
    const inc_color_scope = inc_idx.decls[@backingInt(lookupInScopeChain(inc_idx, .root, "Color").?)].body_scope.unwrap().?;

    const off1: u32 = @intCast(std.mem.find(u8, incomplete, "var a: Color = .").? + "var a: Color = .".len);
    try std.testing.expectEqual(inc_color_scope, (try ws.resolveExpectedEnumTarget(inc_id, off1)).?.scope);

    const off2: u32 = @intCast(std.mem.find(u8, incomplete, "c == .").? + "c == .".len - 1);
    try std.testing.expectEqual(inc_color_scope, (try ws.resolveExpectedEnumTarget(inc_id, off2)).?.scope);

    const off3: u32 = @intCast(std.mem.find(u8, incomplete, "switch (c) { .").? + "switch (c) { .".len - 1);
    try std.testing.expectEqual(inc_color_scope, (try ws.resolveExpectedEnumTarget(inc_id, off3)).?.scope);
}

test "Richer expression types, typeDefinition, fn signature info, and call site resolution" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Vec = struct {
        \\    x: f32,
        \\    y: f32,
        \\
        \\    pub fn zero() Vec {
        \\        return .{ .x = 0.0, .y = 0.0 };
        \\    }
        \\
        \\    pub fn scale(self: *const Vec, factor: f32, comptime label: anytype) Vec {
        \\        _ = factor;
        \\        _ = label;
        \\        return self.*;
        \\    }
        \\};
        \\pub fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\pub fn demo(vs: []const Vec, raw: *const Vec, cond: bool) f32 {
        \\    const first = vs[0];
        \\    const cast_v = @as(Vec, first);
        \\    const mut_v = @constCast(raw);
        \\    const same_v = @TypeOf(first);
        \\    const picked = if (cond) first else Vec.zero();
        \\    const from_blk = blk: {
        \\        break :blk Vec.zero();
        \\    };
        \\    _ = same_v;
        \\    _ = cast_v.x;
        \\    _ = mut_v.y;
        \\    _ = picked.x;
        \\    _ = from_blk.y;
        \\    _ = vs[0].x;
        \\    _ = @constCast(raw).y;
        \\    _ = add(add(1, 2), 3);
        \\    _ = raw.scale(2.0, "hi");
        \\    return first.x;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/rich_expr.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const vec_decl = lookupInScopeChain(idx, .root, "Vec").?;

    // Check member resolution through indexing, @as, @constCast, if-expr, labeled block, and dot chains.
    for ([_][]const u8{ "cast_v.x", "mut_v.y", "picked.x", "from_blk.y", "vs[0].x", "@constCast(raw).y", "first.x" }) |expr| {
        const dot = std.mem.findScalarLast(u8, expr, '.').?;
        const off: u32 = @intCast(std.mem.find(u8, src, expr).? + dot + 1);
        const sym = (try ws.resolveSymbolAt(id, off)) orelse {
            std.debug.print("FAILED COMPTIME PROBE: {s}\n", .{expr});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(expr[dot + 1 ..], idx.decls[@backingInt(sym.decl.decl_index)].name);
    }

    // `resolveTypeDefinitionAt` on `first` jumps to `Vec`.
    const first_off: u32 = @intCast(std.mem.find(u8, src, "return first.x").? + "return ".len);
    const tdef = (try ws.resolveTypeDefinitionAt(id, first_off)).?;
    try std.testing.expectEqual(vec_decl, tdef.decl.decl_index);

    // `resolveCallSiteAt` + `getFnSignatureInfo` for nested free call `add(add(1, 2), 3)`.
    const outer_arg2_off: u32 = @intCast(std.mem.find(u8, src, "add(add(1, 2), 3)").? + "add(add(1, 2), ".len);
    const cs_free = (try ws.resolveCallSiteAt(id, outer_arg2_off)).?;
    try std.testing.expectEqual(@as(u32, 1), cs_free.active_arg);
    try std.testing.expect(!cs_free.is_method_call);
    const sig_free = (try ws.getFnSignatureInfo(arena, cs_free.callee, cs_free.is_method_call)).?;
    try std.testing.expectEqualStrings("add", sig_free.name);
    try std.testing.expectEqual(@as(usize, 2), sig_free.params.len);
    try std.testing.expectEqualStrings("b", sig_free.params[1].name.?);
    try std.testing.expectEqualStrings("i32", sig_free.params[1].type_text);

    // `resolveCallSiteAt` + `getFnSignatureInfo` for method call `raw.scale(2.0, "hi")`.
    const method_arg2_off: u32 = @intCast(std.mem.find(u8, src, "raw.scale(2.0, \"hi\")").? + "raw.scale(2.0, ".len);
    const cs_meth = (try ws.resolveCallSiteAt(id, method_arg2_off)).?;
    try std.testing.expectEqual(@as(u32, 1), cs_meth.active_arg);
    try std.testing.expect(cs_meth.is_method_call);
    const sig_meth = (try ws.getFnSignatureInfo(arena, cs_meth.callee, cs_meth.is_method_call)).?;
    try std.testing.expectEqualStrings("scale", sig_meth.name);
    try std.testing.expect(sig_meth.is_method_call);
    try std.testing.expectEqual(@as(usize, 3), sig_meth.params.len);
    try std.testing.expect(sig_meth.params[2].is_comptime);
    try std.testing.expect(sig_meth.params[2].is_anytype);
}

test "Generated & named modules registered via setModuleSource and setModuleRoot" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    try ws.setRootPath("/tmp/proj");
    const gen_doc = try ws.setModuleSource(
        "build_options",
        ".zig-cache/o/abc/options.zig",
        "pub const version = \"0.17.1\";\npub const enable_fast = true;\n",
    );

    const main_src =
        \\const opts = @import("build_options");
        \\pub fn check() bool {
        \\    return opts.enable_fast;
        \\}
    ;
    const main_id = try ws.openDocument("file:///tmp/proj/src/main.zig", 1, main_src);

    // `opts.enable_fast` resolves into the generated module file!
    const off: u32 = @intCast(std.mem.find(u8, main_src, "opts.enable_fast").? + 5);
    const sym = (try ws.resolveSymbolAt(main_id, off)).?;
    try std.testing.expectEqual(gen_doc, sym.decl.doc_id);
    const gen_idx = try ws.ensureIndex(gen_doc);
    try std.testing.expectEqualStrings("enable_fast", gen_idx.decls[@backingInt(sym.decl.decl_index)].name);

    // `resolveTypeDefinitionAt` on `opts` jumps to generated module file root.
    const opts_off: u32 = @intCast(std.mem.find(u8, main_src, "return opts.").? + "return ".len);
    const tdef = (try ws.resolveTypeDefinitionAt(main_id, opts_off)).?;
    try std.testing.expectEqual(gen_doc, tdef.file_root);

    // Updating the generated module refreshes declarations cleanly.
    const rev_before = ws.currentRevision();
    _ = try ws.setModuleSource(
        "build_options",
        ".zig-cache/o/abc/options.zig",
        "pub const version = \"0.17.1\";\npub const enable_fast = true;\npub const max_jobs: u32 = 8;\n",
    );
    try std.testing.expect(ws.currentRevision() > rev_before);
    const updated_idx = try ws.ensureIndex(gen_doc);
    try std.testing.expect(lookupMember(updated_idx, .root, "max_jobs") != null);
}

test "Indexing Zig 0.17 errdefer, defer, comptime, and self-indexing Workspace.zig" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub fn cleanup(ok: bool) !void {
        \\    defer {
        \\        const d = 1;
        \\        _ = d;
        \\    }
        \\    errdefer {
        \\        const e = 2;
        \\        _ = e;
        \\    }
        \\    comptime {
        \\        const c = 3;
        \\        _ = c;
        \\    }
        \\    if (!ok) return error.Fail;
        \\}
    ;
    const id = try ws.openDocument("file:///tmp/errdefer_017.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    try std.testing.expect(idx.scopes.len >= 5);
    const stats = try ws.runWarmQueryPass(id, 32);
    try std.testing.expect(stats.queries_run > 0);
}

test "Recursion depth stays bounded on unannotated enum-literal if/switch and cyclic decls" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub fn tricky(cond: bool) void {
        \\    const x = if (cond) .a else .b;
        \\    const y = switch (cond) {
        \\        true => .a,
        \\        false => .b,
        \\    };
        \\    const z = .c;
        \\    const cyc_a = cyc_b;
        \\    const cyc_b = cyc_a;
        \\    _ = .{ x, y, z, cyc_a, cyc_b };
        \\}
    ;
    const id = try ws.openDocument("file:///tmp/bounded_rec.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    for (idx.decls, 0..) |_, di| {
        const ty = try ws.resolveDeclType(id, @fromBackingInt(@as(u32, @intCast(di))));
        _ = ty;
    }
    const stats = try ws.runWarmQueryPass(id, 64);
    try std.testing.expect(stats.queries_run > 0);
}

test "Wave 2: Generic TypeEnv instantiation (ArrayList, Box, StringHashMapUnmanaged, nested)" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const User = struct {
        \\    name: []const u8,
        \\    age: u32,
        \\};
        \\pub const Point = struct {
        \\    x: i32,
        \\    y: i32,
        \\};
        \\pub const Config = struct {
        \\    host: []const u8,
        \\    port: u16,
        \\};
        \\pub fn Box(comptime T: type) type {
        \\    return struct {
        \\        value: T,
        \\        pub fn unwrap(self: @This()) T {
        \\            return self.value;
        \\        }
        \\    };
        \\}
        \\pub fn Aligned(comptime T: type, comptime alignment: ?u32) type {
        \\    if (alignment) |a| {
        \\        _ = a;
        \\        return Aligned(T, null);
        \\    }
        \\    return struct {
        \\        const Self = @This();
        \\        pub const Slice = if (alignment) |_| []const T else []T;
        \\        items: Slice,
        \\        pub fn initCapacity() !Self {
        \\            return .{ .items = &.{} };
        \\        }
        \\        pub fn last(self: Self) ?T {
        \\            return if (self.items.len > 0) self.items[self.items.len - 1] else null;
        \\        }
        \\        pub fn lastPtr(self: Self) ?*T {
        \\            return if (self.items.len > 0) &self.items[self.items.len - 1] else null;
        \\        }
        \\    };
        \\}
        \\pub fn ArrayList(comptime T: type) type {
        \\    return Aligned(T, null);
        \\}
        \\pub const HashMapUnmanaged = CustomMap;
        \\pub fn CustomMap(comptime K: type, comptime V: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        pub const Entry = struct {
        \\            key_ptr: *K,
        \\            value_ptr: *V,
        \\        };
        \\        pub fn get(self: Self, key: K) ?V {
        \\            _ = self;
        \\            _ = key;
        \\            return null;
        \\        }
        \\        pub fn getPtr(self: Self, key: K) ?*V {
        \\            _ = self;
        \\            _ = key;
        \\            return null;
        \\        }
        \\        pub fn getEntry(self: Self, key: K) ?Entry {
        \\            _ = self;
        \\            _ = key;
        \\            return null;
        \\        }
        \\    };
        \\}
        \\pub fn StringHashMapUnmanaged(comptime V: type) type {
        \\    return HashMapUnmanaged([]const u8, V);
        \\}
        \\pub fn demo() !void {
        \\    var list: ArrayList(User) = .{ .items = &.{} };
        \\    _ = list.items[0].name;
        \\    _ = list.last().?.age;
        \\    _ = list.lastPtr().?.name;
        \\    const list2 = try ArrayList(User).initCapacity();
        \\    _ = list2.items[0].age;
        \\    const direct = Box(Point).unwrap().x;
        \\    _ = direct;
        \\    var nested: ArrayList(Box(Point)) = .{ .items = &.{} };
        \\    _ = nested.items[0].unwrap().y;
        \\    var map: StringHashMapUnmanaged(Config) = .{};
        \\    _ = map.get("k").?.port;
        \\    _ = map.getPtr("k").?.host;
        \\    _ = map.getEntry("k").?.value_ptr.*.port;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/generics_w2.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    const probes = [_]struct { needle: []const u8, member: []const u8 }{
        .{ .needle = "list.items[0].name", .member = "name" },
        .{ .needle = "list.last().?.age", .member = "age" },
        .{ .needle = "list.lastPtr().?.name", .member = "name" },
        .{ .needle = "list2.items[0].age", .member = "age" },
        .{ .needle = "Box(Point).unwrap().x", .member = "x" },
        .{ .needle = "nested.items[0].unwrap().y", .member = "y" },
        .{ .needle = "map.get(\"k\").?.port", .member = "port" },
        .{ .needle = "map.getPtr(\"k\").?.host", .member = "host" },
        .{ .needle = "map.getEntry(\"k\").?.value_ptr.*.port", .member = "port" },
    };

    for (probes) |p| {
        const dot = std.mem.findScalarLast(u8, p.needle, '.').?;
        const off: u32 = @intCast(std.mem.find(u8, src, p.needle).? + dot + 1);
        const sym = (try ws.resolveSymbolAt(id, off)) orelse {
            std.debug.print("FAILED PROBE: {s}\n", .{p.needle});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(p.member, idx.decls[@backingInt(sym.decl.decl_index)].name);
    }

    // Verify interned TypeEnv deduplication stayed compact.
    try std.testing.expect(ws.store.type_envs.items.len > 0 and ws.store.type_envs.items.len < 32);
}

test "Wave 2: Bounded comptime evaluator and Zig 0.17 type reflection" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Profile = struct {
        \\    bio: []const u8,
        \\};
        \\pub const User = struct {
        \\    profile: Profile,
        \\    pub fn foo() void {}
        \\    const secret = 42;
        \\};
        \\pub const Plain = struct {
        \\    raw: u32,
        \\};
        \\pub const Status = enum(u16) { ok = 0, err = 1 };
        \\pub const MyTag = enum { alpha, beta };
        \\pub const MyUnion = union(MyTag) { alpha: i32, beta: Profile };
        \\pub const meta = struct {
        \\    pub fn Child(comptime T: type) type {
        \\        return @typeInfo(T).pointer.child;
        \\    }
        \\    pub fn Elem(comptime T: type) type {
        \\        return @typeInfo(T).array.child;
        \\    }
        \\    pub fn BackingInt(comptime T: type) type {
        \\        return @typeInfo(T).@"enum".tag_type;
        \\    }
        \\    pub fn Tag(comptime T: type) type {
        \\        return @typeInfo(T).@"union".tag_type.?;
        \\    }
        \\};
        \\pub fn PickByDecl(comptime T: type) type {
        \\    return if (@hasDecl(T, "foo")) Profile else Plain;
        \\}
        \\pub fn PickSecret(comptime T: type) type {
        \\    return if (@hasDecl(T, "secret")) Profile else Plain;
        \\}
        \\pub fn PickField(comptime T: type) type {
        \\    return if (@hasField(T, "profile")) Profile else Plain;
        \\}
        \\pub fn PickCeil() type {
        \\    return if (@divCeil(5, 3) == 2) Profile else Plain;
        \\}
        \\pub fn demo(u: User, st: Status) void {
        \\    const p1: PickByDecl(User) = .{ .bio = "a" };
        \\    const p2: PickByDecl(Plain) = .{ .raw = 1 };
        \\    const p3: PickSecret(User) = .{ .raw = 2 };
        \\    const p4: PickField(User) = .{ .bio = "b" };
        \\    const p5: PickCeil() = .{ .bio = "c" };
        \\    const ft: @FieldType(User, "profile") = .{ .bio = "d" };
        \\    const bi = @backingInt(st);
        \\    const splatted = @splat(u.profile);
        \\    const mc: meta.Child([]const Profile) = .{ .bio = "e" };
        \\    const me: meta.Elem([4]Profile) = .{ .bio = "f" };
        \\    const mbi: meta.BackingInt(Status) = 0;
        \\    const mt: meta.Tag(MyUnion) = .alpha;
        \\    const T1 = @TypeOf(u.profile);
        \\    const t2: @TypeOf(@as(T1, undefined)) = .{ .bio = "g" };
        \\    _ = .{ p1.bio, p2.raw, p3.raw, p4.bio, p5.bio, ft.bio, bi, splatted[0].bio, mc.bio, me.bio, mbi, mt, t2.bio };
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/comptime_w2.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    // `@hasDecl` true -> Profile.bio; false -> Plain.raw; private decl (`secret`) -> Plain.raw (Zig 0.17 rule!).
    for ([_][]const u8{
        "p1.bio",
        "p2.raw",
        "p3.raw",
        "p4.bio",
        "p5.bio",
        "ft.bio",
        "splatted[0].bio",
        "mc.bio",
        "me.bio",
        "t2.bio",
    }) |expr| {
        const dot = std.mem.findScalarLast(u8, expr, '.').?;
        const off: u32 = @intCast(std.mem.find(u8, src, expr).? + dot + 1);
        const sym = (try ws.resolveSymbolAt(id, off)) orelse {
            std.debug.print("FAILED COMPTIME PROBE: {s}\n", .{expr});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(expr[dot + 1 ..], idx.decls[@backingInt(sym.decl.decl_index)].name);
    }

    // `@backingInt(st)` and `meta.BackingInt(Status)` -> `u16`
    const bi_off: u32 = @intCast(std.mem.find(u8, src, "const bi =").? + "const ".len);
    const bi_sym = (try ws.resolveSymbolAt(id, bi_off)).?;
    const bi_ty = try ws.resolveDeclType(id, bi_sym.decl.decl_index);
    try std.testing.expectEqualStrings("u16", bi_ty.primitive);

    const mbi_off: u32 = @intCast(std.mem.find(u8, src, "const mbi:").? + "const ".len);
    const mbi_sym = (try ws.resolveSymbolAt(id, mbi_off)).?;
    const mbi_ty = try ws.resolveDeclType(id, mbi_sym.decl.decl_index);
    try std.testing.expectEqualStrings("u16", mbi_ty.primitive);

    // `meta.Tag(MyUnion)` -> `MyTag`, so `.alpha` resolves to `MyTag.alpha`!
    const mt_off: u32 = @intCast(std.mem.find(u8, src, "= .alpha;").? + 3);
    const mt_sym = (try ws.resolveSymbolAt(id, mt_off)).?;
    try std.testing.expectEqualStrings("alpha", idx.decls[@backingInt(mt_sym.decl.decl_index)].name);
}

test "Wave 2: Call-site anytype heuristic binding (intra-file, cross-file, cycle-safe)" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const lib_src =
        \\pub const ServerCtx = struct {
        \\    port: u16,
        \\    pub fn connect(self: *const ServerCtx) void {
        \\        _ = self;
        \\    }
        \\};
        \\fn process(ctx: anytype) u16 {
        \\    ctx.connect();
        \\    return ctx.port;
        \\}
        \\fn recurse(x: anytype) void {
        \\    recurse(x);
        \\}
        \\pub fn handleCrossFile(ctx: anytype) u16 {
        \\    return ctx.port;
        \\}
        \\fn caller() void {
        \\    const s: ServerCtx = .{ .port = 8080 };
        \\    _ = process(&s);
        \\}
    ;
    const caller_src =
        \\const lib = @import("lib.zig");
        \\pub fn run(s: lib.ServerCtx) u16 {
        \\    return lib.handleCrossFile(s);
        \\}
    ;

    const lib_id = try ws.openDocument("file:///tmp/anytype_proj/lib.zig", 1, lib_src);
    _ = try ws.openDocument("file:///tmp/anytype_proj/caller.zig", 1, caller_src);
    const lib_idx = try ws.ensureIndex(lib_id);

    // Intra-file `process(&s)` -> `ctx.connect` and `ctx.port` resolve to `ServerCtx` members!
    const conn_off: u32 = @intCast(std.mem.find(u8, lib_src, "ctx.connect").? + 4);
    const conn_sym = (try ws.resolveSymbolAt(lib_id, conn_off)).?;
    try std.testing.expectEqualStrings("connect", lib_idx.decls[@backingInt(conn_sym.decl.decl_index)].name);

    const port_off: u32 = @intCast(std.mem.find(u8, lib_src, "return ctx.port").? + "return ctx.".len);
    const port_sym = (try ws.resolveSymbolAt(lib_id, port_off)).?;
    try std.testing.expectEqualStrings("port", lib_idx.decls[@backingInt(port_sym.decl.decl_index)].name);

    // Cross-file `lib.handleCrossFile(s)` -> `ctx.port` inside `handleCrossFile` resolves!
    const cross_port_off: u32 = @intCast(std.mem.findLast(u8, lib_src, "return ctx.port").? + "return ctx.".len);
    const cross_sym = (try ws.resolveSymbolAt(lib_id, cross_port_off)).?;
    try std.testing.expectEqualStrings("port", lib_idx.decls[@backingInt(cross_sym.decl.decl_index)].name);

    // Recursive `fn recurse(x: anytype) { recurse(x); }` must terminate safely.
    const rec_x_off: u32 = @intCast(std.mem.find(u8, lib_src, "recurse(x)").? + "recurse(".len);
    const rec_sym = (try ws.resolveSymbolAt(lib_id, rec_x_off)).?;
    const rec_ty = try ws.resolveDeclType(lib_id, rec_sym.decl.decl_index);
    try std.testing.expect(rec_ty == .unknown);
}

test "Wave 2: Per-module scoped import isolation and build.zig dependency imports" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    try ws.setRootPath("/tmp/monorepo");

    const cfg_a = try ws.openDocument("file:///tmp/monorepo/pkg_a/config.zig", 1, "pub const a_only: i32 = 1;\n");
    const cfg_b = try ws.openDocument("file:///tmp/monorepo/pkg_b/config.zig", 1, "pub const b_only: i32 = 2;\n");
    const dep_build = try ws.openDocument("file:///tmp/monorepo/deps/dep/build.zig", 1, "pub const build_helper: i32 = 3;\n");
    const dep_root = try ws.openDocument("file:///tmp/monorepo/deps/dep/src/root.zig", 1, "pub const runtime_helper: i32 = 4;\n");

    const mod_a = try ws.openDocument(
        "file:///tmp/monorepo/pkg_a/src/a.zig",
        1,
        "const cfg = @import(\"config\");\npub fn f() i32 { return cfg.a_only; }\n",
    );
    const mod_b = try ws.openDocument(
        "file:///tmp/monorepo/pkg_b/src/b.zig",
        1,
        "const cfg = @import(\"config\");\npub fn f() i32 { return cfg.b_only; }\n",
    );
    const root_build = try ws.openDocument(
        "file:///tmp/monorepo/build.zig",
        1,
        "const dep = @import(\"dep\");\npub fn build() i32 { return dep.build_helper; }\n",
    );
    const app_main = try ws.openDocument(
        "file:///tmp/monorepo/src/main.zig",
        1,
        "const dep = @import(\"dep\");\npub fn main() i32 { return dep.runtime_helper; }\n",
    );

    try ws.setModuleImportEdge("/tmp/monorepo/pkg_a", "config", "/tmp/monorepo/pkg_a/config.zig");
    try ws.setModuleImportEdge("/tmp/monorepo/pkg_b", "config", "/tmp/monorepo/pkg_b/config.zig");
    try ws.setModuleImportEdge("/tmp/monorepo/build.zig", "dep", "/tmp/monorepo/deps/dep/build.zig");
    try ws.setModuleImportEdge("/tmp/monorepo/src", "dep", "/tmp/monorepo/deps/dep/src/root.zig");

    try std.testing.expectEqual(cfg_a, (try ws.resolveImport(mod_a, "config")).?);
    try std.testing.expectEqual(cfg_b, (try ws.resolveImport(mod_b, "config")).?);
    try std.testing.expectEqual(dep_build, (try ws.resolveImport(root_build, "dep")).?);
    try std.testing.expectEqual(dep_root, (try ws.resolveImport(app_main, "dep")).?);

    // Verify member resolution across isolated modules.
    const a_src = ws.getDoc(mod_a).source;
    const a_sym = (try ws.resolveSymbolAt(mod_a, @intCast(std.mem.find(u8, a_src, "cfg.a_only").? + 4))).?;
    try std.testing.expectEqual(cfg_a, a_sym.decl.doc_id);

    const b_src = ws.getDoc(mod_b).source;
    const b_sym = (try ws.resolveSymbolAt(mod_b, @intCast(std.mem.find(u8, b_src, "cfg.b_only").? + 4))).?;
    try std.testing.expectEqual(cfg_b, b_sym.decl.doc_id);

    const bld_src = ws.getDoc(root_build).source;
    const bld_sym = (try ws.resolveSymbolAt(root_build, @intCast(std.mem.find(u8, bld_src, "dep.build_helper").? + 4))).?;
    try std.testing.expectEqual(dep_build, bld_sym.decl.doc_id);
}

test "Wave 2: indexWorkspaceDir walks .zig files, skips caches, respects max_files, preserves open docs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ws = Workspace.init(gpa, io);
    defer ws.deinit();

    // Pre-open build.zig with unsaved content to confirm `indexWorkspaceDir` never clobbers open docs.
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const build_zig_path = try std.Io.Dir.path.join(gpa, &.{ cwd, "build.zig" });
    defer gpa.free(build_zig_path);
    const build_uri = try uri_mod.pathToUri(gpa, build_zig_path);
    defer gpa.free(build_uri);

    const open_id = try ws.openDocument(build_uri, 1, "// unsaved local buffer\n");

    const loaded = try ws.indexWorkspaceDir(cwd, 64);
    try std.testing.expect(loaded > 0);
    // Open doc must stay untouched!
    try std.testing.expectEqualStrings("// unsaved local buffer\n", ws.getDoc(open_id).source);

    var saw_workspace_zig = false;
    for (0..ws.docCount()) |di| {
        const doc = ws.getDoc(ws.docIdAt(di));
        try std.testing.expect(std.mem.find(u8, doc.path, ".zig-cache") == null);
        try std.testing.expect(std.mem.find(u8, doc.path, "zig-out") == null);
        try std.testing.expect(std.mem.find(u8, doc.path, "/.git/") == null);
        if (std.mem.endsWith(u8, doc.path, "src/Workspace.zig")) saw_workspace_zig = true;
    }
    try std.testing.expect(saw_workspace_zig);

    // Also test early-stop with `max_files = 2` (verifies `SelectiveWalker` drains open dir handles cleanly).
    var ws_small = Workspace.init(gpa, io);
    defer ws_small.deinit();
    const capped = try ws_small.indexWorkspaceDir(cwd, 2);
    try std.testing.expectEqual(@as(usize, 2), capped);
}

test "Wave 2: Live Zig 0.17 std.ArrayList(User) and std.StringHashMapUnmanaged(Config) resolution" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const std_dir = (try discoverTestStdDir(gpa, io)) orelse return error.SkipZigTest;
    defer gpa.free(std_dir);
    const std_root = try std.Io.Dir.path.join(gpa, &.{ std_dir, "std.zig" });
    defer gpa.free(std_root);
    Io.Dir.cwd().access(io, std_root, .{}) catch return;

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();
    try ws.setStdDir(std_dir);

    const src =
        \\const std = @import("std");
        \\pub const User = struct {
        \\    name: []const u8,
        \\    age: u32,
        \\};
        \\pub const Config = struct {
        \\    port: u16,
        \\};
        \\pub fn liveStd(gpa_alloc: std.mem.Allocator) !void {
        \\    var list: std.ArrayList(User) = .empty;
        \\    defer list.deinit(gpa_alloc);
        \\    _ = list.items[0].name;
        \\    _ = list.last().?.age;
        \\    _ = list.lastPtr().?.name;
        \\    var map: std.StringHashMapUnmanaged(Config) = .empty;
        \\    _ = map.get("k").?.port;
        \\    const u_elem: std.meta.Child([]const User) = .{ .name = "a", .age = 1 };
        \\    _ = u_elem.age;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/live_std_w2.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    for ([_]struct { needle: []const u8, member: []const u8 }{
        .{ .needle = "list.items[0].name", .member = "name" },
        .{ .needle = "list.last().?.age", .member = "age" },
        .{ .needle = "list.lastPtr().?.name", .member = "name" },
        .{ .needle = "map.get(\"k\").?.port", .member = "port" },
        .{ .needle = "u_elem.age", .member = "age" },
    }) |p| {
        const dot = std.mem.findScalarLast(u8, p.needle, '.').?;
        const off: u32 = @intCast(std.mem.find(u8, src, p.needle).? + dot + 1);
        const sym = (try ws.resolveSymbolAt(id, off)) orelse {
            std.debug.print("LIVE STD FAILED: {s}\n", .{p.needle});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(id, sym.decl.doc_id);
        try std.testing.expectEqualStrings(p.member, idx.decls[@backingInt(sym.decl.decl_index)].name);
    }
}

test "Wave 3: resolveExpectedStructInit covers typed, anonymous, nested, empty, and rejects fn bodies" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Color = enum { red, blue };
        \\pub const Inner = struct { a: i32, b: i32 = 0, c: Color = .red };
        \\pub const Outer = struct { inner: Inner, tag: u8 };
        \\pub fn make() Inner {
        \\    const typed = Inner{ .a = 1 };
        \\    const anon: Outer = .{ .inner = .{ .a = 2, .c = .red }, .tag = 3 };
        \\    const empty_s: Inner = .{};
        \\    _ = .{ typed, anon, empty_s };
        \\    return .{ .a = 0 };
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/struct_init_w3.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const inner_scope = idx.decls[@backingInt(lookupInScopeChain(idx, .root, "Inner").?)].body_scope.unwrap().?;
    const outer_scope = idx.decls[@backingInt(lookupInScopeChain(idx, .root, "Outer").?)].body_scope.unwrap().?;

    // Function body `{` must NOT be misclassified as a struct init.
    const fn_brace: u32 = @intCast(std.mem.find(u8, src, "Inner {").? + "Inner ".len);
    try std.testing.expect((try ws.resolveExpectedStructInit(id, fn_brace)) == null);

    // Typed struct init `Inner{ .a = 1 }`
    const typed_off: u32 = @intCast(std.mem.find(u8, src, "Inner{ .a = 1 }").? + "Inner{ ".len);
    const typed_ctx = (try ws.resolveExpectedStructInit(id, typed_off)).?;
    try std.testing.expectEqual(inner_scope, typed_ctx.container.scope);
    try std.testing.expect(!typed_ctx.is_empty);
    try std.testing.expect(!typed_ctx.has_trailing_comma);
    try std.testing.expect(typed_ctx.isFieldAssigned("a"));
    try std.testing.expect(!typed_ctx.isFieldAssigned("b"));
    try std.testing.expect(typed_ctx.in_field_name_pos);

    // Nested inner `.{ .a = 2, .c = .red }`: value position `.red` has `in_field_name_pos == false`.
    const nested_val_off: u32 = @intCast(std.mem.find(u8, src, ".c = .red").? + ".c = .".len);
    const nested_ctx = (try ws.resolveExpectedStructInit(id, nested_val_off)).?;
    try std.testing.expectEqual(inner_scope, nested_ctx.container.scope);
    try std.testing.expect(nested_ctx.isFieldAssigned("a"));
    try std.testing.expect(nested_ctx.isFieldAssigned("c"));
    try std.testing.expect(!nested_ctx.in_field_name_pos);

    // Outer `.{ .inner = ..., .tag = 3 }` at `.tag`: resolves to `Outer`, assigned `inner` & `tag`.
    const outer_off: u32 = @intCast(std.mem.find(u8, src, ", .tag = 3").? + 2);
    const outer_ctx = (try ws.resolveExpectedStructInit(id, outer_off)).?;
    try std.testing.expectEqual(outer_scope, outer_ctx.container.scope);
    try std.testing.expect(outer_ctx.isFieldAssigned("inner"));
    try std.testing.expect(outer_ctx.isFieldAssigned("tag"));
    try std.testing.expect(outer_ctx.in_field_name_pos);

    // Empty `.{}`
    const empty_off: u32 = @intCast(std.mem.find(u8, src, ".{};").? + 2);
    const empty_ctx = (try ws.resolveExpectedStructInit(id, empty_off)).?;
    try std.testing.expectEqual(inner_scope, empty_ctx.container.scope);
    try std.testing.expect(empty_ctx.is_empty);
    try std.testing.expect(empty_ctx.has_trailing_comma);
    try std.testing.expect(empty_ctx.in_field_name_pos);
}

test "Wave 3: resolveSwitchContext handles enums, tagged unions, block arms, else, and incomplete typing" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Color = enum { red, green, blue, alpha };
        \\pub const Value = union(enum) { int: i32, flag: bool, none };
        \\pub fn demo(c: Color, v: Value) i32 {
        \\    const a = switch (c) {
        \\        .red, .green => 1,
        \\        .blue => {
        \\            const x = 2;
        \\            break :blk x;
        \\        }
        \\        else => 0,
        \\    };
        \\    const b = switch (v) {
        \\        .int => |n| n,
        \\    };
        \\    return a + b;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/switch_w3.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const color_scope = idx.decls[@backingInt(lookupInScopeChain(idx, .root, "Color").?)].body_scope.unwrap().?;
    const val_scope = idx.decls[@backingInt(lookupInScopeChain(idx, .root, "Value").?)].body_scope.unwrap().?;

    // Cursor on `switch (c)` keyword: sees `red`, `green`, `blue`, `has_else == true`.
    const sw_c_off: u32 = @intCast(std.mem.find(u8, src, "switch (c)").?);
    const sw_c = (try ws.resolveSwitchContext(id, sw_c_off)).?;
    try std.testing.expect(sw_c.target == .@"enum");
    try std.testing.expectEqual(color_scope, sw_c.target.@"enum".scope);
    try std.testing.expect(sw_c.isTagCovered("red"));
    try std.testing.expect(sw_c.isTagCovered("green"));
    try std.testing.expect(sw_c.isTagCovered("blue"));
    try std.testing.expect(!sw_c.isTagCovered("alpha"));
    try std.testing.expect(sw_c.has_else);
    try std.testing.expect(!sw_c.in_case_pattern);
    try std.testing.expectEqual(@as(u8, '}'), src[sw_c.insert_offset]);

    // Cursor on `.red` pattern LHS: `in_case_pattern == true`.
    const pat_off: u32 = @intCast(std.mem.find(u8, src, ".red, .green").? + 1);
    const sw_pat = (try ws.resolveSwitchContext(id, pat_off)).?;
    try std.testing.expect(sw_pat.in_case_pattern);

    // Tagged union switch: `tagged_union`, `has_else == false`, `int` covered, `flag`/`none` missing.
    const sw_v_off: u32 = @intCast(std.mem.find(u8, src, "switch (v)").?);
    const sw_v = (try ws.resolveSwitchContext(id, sw_v_off)).?;
    try std.testing.expect(sw_v.target == .tagged_union);
    try std.testing.expectEqual(val_scope, sw_v.target.tagged_union.scope);
    try std.testing.expect(sw_v.isTagCovered("int"));
    try std.testing.expect(!sw_v.isTagCovered("flag"));
    try std.testing.expect(!sw_v.isTagCovered("none"));
    try std.testing.expect(!sw_v.has_else);
    try std.testing.expect(sw_v.has_trailing_comma);
}

test "Wave 3: evalDeclComptimeValue and containerSummaryDecls" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const buf_size = 1024 * 64;
        \\pub const is_valid = buf_size > 1000 and @divCeil(5, 3) == 2;
        \\pub const maybe_none = null;
        \\pub const Status = enum(u8) { ok = 0, failed = 7 };
        \\pub const Point = struct {
        \\    x: i32,
        \\    y: i32 = 0,
        \\    pub fn origin() Point {
        \\        return .{ .x = 0, .y = 0 };
        \\    }
        \\    pub fn scale(self: *const Point, factor: i32) Point {
        \\        return .{ .x = self.x * factor, .y = self.y * factor };
        \\    }
        \\};
    ;

    const id = try ws.openDocument("file:///tmp/comptime_val_w3.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    const bs_val = (try ws.evalDeclComptimeValue(id, lookupInScopeChain(idx, .root, "buf_size").?)).?;
    try std.testing.expectEqual(@as(i64, 65536), bs_val.int_val);

    const iv_val = (try ws.evalDeclComptimeValue(id, lookupInScopeChain(idx, .root, "is_valid").?)).?;
    try std.testing.expect(iv_val.bool_val);

    const mn_val = (try ws.evalDeclComptimeValue(id, lookupInScopeChain(idx, .root, "maybe_none").?)).?;
    try std.testing.expect(mn_val == .null_val);

    const st_scope = idx.decls[@backingInt(lookupInScopeChain(idx, .root, "Status").?)].body_scope.unwrap().?;
    const failed_decl = lookupMember(idx, st_scope, "failed").?;
    const failed_val = (try ws.evalDeclComptimeValue(id, failed_decl)).?;
    try std.testing.expectEqual(@as(i64, 7), failed_val.int_val);

    // `containerSummaryDecls`
    const pt_scope = idx.decls[@backingInt(lookupInScopeChain(idx, .root, "Point").?)].body_scope.unwrap().?;
    const summary = try ws.containerSummaryDecls(id, pt_scope);
    try std.testing.expectEqual(@as(usize, 4), summary.len);
}

test "Wave 3: findDotReceiverSpan extracts exact postfix receiver spans and rejects leading dots" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub fn f() void {
        \\    _ = foo.try;
        \\    _ = a.b.c.orelse;
        \\    _ = getUser(1, 2).catch;
        \\    _ = items[i + 1].if;
        \\    _ = ptr.*.while;
        \\    _ = opt.?.switch;
        \\    _ = (a + b).&;
        \\    _ = @as(i32, x).*;
        \\    _ = Point{ .x = 1 }.try;
        \\    _ = .{ .x = 1 }.try;
        \\    const leading = .red;
        \\    if (cond) .red else .blue;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/postfix_w3.zig", 1, src);
    const tree = try ws.ensureAst(id);

    const positive = [_]struct { needle: []const u8, dot_delta: usize, expected: []const u8 }{
        .{ .needle = "foo.try", .dot_delta = 3, .expected = "foo" },
        .{ .needle = "a.b.c.orelse", .dot_delta = 5, .expected = "a.b.c" },
        .{ .needle = "getUser(1, 2).catch", .dot_delta = "getUser(1, 2)".len, .expected = "getUser(1, 2)" },
        .{ .needle = "items[i + 1].if", .dot_delta = "items[i + 1]".len, .expected = "items[i + 1]" },
        .{ .needle = "ptr.*.while", .dot_delta = "ptr.*".len, .expected = "ptr.*" },
        .{ .needle = "opt.?.switch", .dot_delta = "opt.?".len, .expected = "opt.?" },
        .{ .needle = "(a + b).&", .dot_delta = "(a + b)".len, .expected = "(a + b)" },
        .{ .needle = "@as(i32, x).*", .dot_delta = "@as(i32, x)".len, .expected = "@as(i32, x)" },
        .{ .needle = "Point{ .x = 1 }.try", .dot_delta = "Point{ .x = 1 }".len, .expected = "Point{ .x = 1 }" },
        .{ .needle = ".{ .x = 1 }.try", .dot_delta = ".{ .x = 1 }".len, .expected = ".{ .x = 1 }" },
    };

    for (positive) |tc| {
        const dot_off: u32 = @intCast(std.mem.find(u8, src, tc.needle).? + tc.dot_delta);
        const dot_tok = findTokenAtOffset(tree, dot_off).?;
        const span = findDotReceiverSpan(tree, dot_tok).?;
        try std.testing.expectEqualStrings(tc.expected, src[span.start..span.end]);
    }

    // Leading dots must return null!
    const lead1: u32 = @intCast(std.mem.find(u8, src, "= .red").? + 2);
    try std.testing.expect(findDotReceiverSpan(tree, findTokenAtOffset(tree, lead1).?) == null);
    const lead2: u32 = @intCast(std.mem.find(u8, src, "if (cond) .red").? + "if (cond) ".len);
    try std.testing.expect(findDotReceiverSpan(tree, findTokenAtOffset(tree, lead2).?) == null);
}

test "Wave 3: handleWatchedFileChange reloads closed docs, protects open buffers, and evicts deleted files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const file_path = try std.Io.Dir.path.join(gpa, &.{ tmp_abs, "watched.zig" });
    defer gpa.free(file_path);

    try tmp.dir.writeFile(io, .{ .sub_path = "watched.zig", .data = "pub const v1: u32 = 1;\n" });

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();

    // 1. Created on disk -> loaded into workspace.
    try ws.handleWatchedFileChange(file_path, .created);
    const doc_id = ws.findByPath(file_path).?;
    const idx1 = try ws.ensureIndex(doc_id);
    try std.testing.expect(lookupMember(idx1, .root, "v1") != null);

    // 2. Modified on disk while closed -> reloaded & revision bumped.
    const rev1 = ws.currentRevision();
    try tmp.dir.writeFile(io, .{ .sub_path = "watched.zig", .data = "pub const v2: u32 = 2;\n" });
    try ws.handleWatchedFileChange(file_path, .changed);
    try std.testing.expect(ws.currentRevision() > rev1);
    const idx2 = try ws.ensureIndex(doc_id);
    try std.testing.expect(lookupMember(idx2, .root, "v2") != null);
    try std.testing.expect(lookupMember(idx2, .root, "v1") == null);

    // 3. Open in editor with unsaved changes -> watched disk change must NOT clobber open buffer!
    const uri = try uri_mod.pathToUri(gpa, file_path);
    defer gpa.free(uri);
    _ = try ws.openDocument(uri, 2, "pub const unsaved: u32 = 99;\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "watched.zig", .data = "pub const disk_only: u32 = 3;\n" });
    try ws.handleWatchedFileChange(file_path, .changed);
    try std.testing.expectEqualStrings("pub const unsaved: u32 = 99;\n", ws.getDoc(doc_id).source);

    // 4. Close buffer and delete file -> evicted from lookup maps and revision bumped.
    ws.closeDocument(uri);
    const rev2 = ws.currentRevision();
    try tmp.dir.deleteFile(io, "watched.zig");
    try ws.handleWatchedFileChange(file_path, .deleted);
    try std.testing.expect(ws.currentRevision() > rev2);
    try std.testing.expect(ws.findByPath(file_path) == null);
    try std.testing.expect(ws.findByUri(uri) == null);
}

test "Wave 4 (#1677): computeTypeLayout exact extern/packed, NPO optionals, auto estimate, and cycle safety" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const RealExtern = extern struct {
        a: u8,
        b: u32,
        c: u8,
        d: u64,
        e: u8,
    };
    const RealPacked = packed struct {
        a: u3,
        b: u5,
        c: u16,
    };

    const src =
        \\pub const Header = extern struct {
        \\    a: u8,
        \\    b: u32,
        \\    c: u8,
        \\    d: u64,
        \\    e: u8,
        \\};
        \\pub const Flags = packed struct {
        \\    a: u3,
        \\    b: u5,
        \\    c: u16,
        \\};
        \\pub const AutoPair = struct {
        \\    tag: u8,
        \\    val: u64,
        \\    flag: u8,
        \\};
        \\pub const Status = enum(u16) { ok = 0, err = 1 };
        \\pub const SmallEnum = enum { a, b, c };
        \\pub const Node = struct {
        \\    val: u64,
        \\    next: ?*Node,
        \\};
        \\pub const BadCycle = struct {
        \\    self_val: BadCycle,
        \\};
        \\pub const Tagged = union(enum) {
        \\    int: u64,
        \\    flag: bool,
        \\};
        \\pub const ArrWrap = extern struct {
        \\    buf: [4]u32,
        \\    opt_u32: ?u32,
        \\    opt_ptr: ?*u8,
        \\    opt_slice: ?[]const u8,
        \\};
    ;

    const id = try ws.openDocument("file:///tmp/layout_w4.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    // 1. Primitives & NPO optionals.
    const l_u24 = (try ws.computeTypeLayout(.{ .primitive = "u24" })).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(u24)), l_u24.size);
    try std.testing.expectEqual(@as(u64, @alignOf(u24)), l_u24.alignment);
    try std.testing.expect(l_u24.is_exact);

    const l_opt_ptr = (try ws.computeTypeLayout(.{ .primitive = "?*u8" })).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(?*u8)), l_opt_ptr.size);
    try std.testing.expectEqual(@as(u64, 0), l_opt_ptr.padding);
    try std.testing.expectEqual(TypeLayout.LayoutKind.optional, l_opt_ptr.layout_kind);

    const l_opt_slice = (try ws.computeTypeLayout(.{ .primitive = "?[]const u8" })).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(?[]const u8)), l_opt_slice.size);
    try std.testing.expectEqual(@as(u64, 0), l_opt_slice.padding);

    const l_opt_u32 = (try ws.computeTypeLayout(.{ .primitive = "?u32" })).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(?u32)), l_opt_u32.size);
    try std.testing.expectEqual(@as(u64, @alignOf(?u32)), l_opt_u32.alignment);
    try std.testing.expectEqual(@as(u64, 3), l_opt_u32.padding);

    // 2. Exact `extern struct` verified against Zig compiler `@sizeOf`/`@alignOf`.
    const header_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "Header").?);
    const l_header = (try ws.computeTypeLayout(header_ty)).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(RealExtern)), l_header.size);
    try std.testing.expectEqual(@as(u64, @alignOf(RealExtern)), l_header.alignment);
    // Padding: 3 (after a) + 7 (after c: off 9 -> 16) + 7 (trailing: off 25 -> 32) = 17 bytes.
    try std.testing.expectEqual(@as(u64, @sizeOf(RealExtern) - (1 + 4 + 1 + 8 + 1)), l_header.padding);
    try std.testing.expect(l_header.is_exact);
    try std.testing.expectEqual(TypeLayout.LayoutKind.struct_extern, l_header.layout_kind);

    // 3. Exact `packed struct`.
    const flags_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "Flags").?);
    const l_flags = (try ws.computeTypeLayout(flags_ty)).?;
    try std.testing.expectEqual(@as(u64, @sizeOf(RealPacked)), l_flags.size);
    try std.testing.expectEqual(@as(u64, @alignOf(RealPacked)), l_flags.alignment);
    try std.testing.expectEqual(@as(u64, 0), l_flags.padding);
    try std.testing.expect(l_flags.is_exact);
    try std.testing.expectEqual(TypeLayout.LayoutKind.struct_packed, l_flags.layout_kind);

    // 4. `auto` struct alignment-sorted estimate (`is_exact = false`).
    const auto_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "AutoPair").?);
    const l_auto = (try ws.computeTypeLayout(auto_ty)).?;
    try std.testing.expectEqual(@as(u64, 16), l_auto.size);
    try std.testing.expectEqual(@as(u64, 8), l_auto.alignment);
    try std.testing.expectEqual(@as(u64, 6), l_auto.padding);
    try std.testing.expect(!l_auto.is_exact);
    try std.testing.expectEqual(TypeLayout.LayoutKind.struct_auto, l_auto.layout_kind);

    // 5. Enums & tagged union.
    const st_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "Status").?);
    const l_st = (try ws.computeTypeLayout(st_ty)).?;
    try std.testing.expectEqual(@as(u64, 2), l_st.size);
    try std.testing.expectEqual(TypeLayout.LayoutKind.@"enum", l_st.layout_kind);

    const sm_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "SmallEnum").?);
    const l_sm = (try ws.computeTypeLayout(sm_ty)).?;
    try std.testing.expectEqual(@as(u64, 1), l_sm.size);

    const tg_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "Tagged").?);
    const l_tg = (try ws.computeTypeLayout(tg_ty)).?;
    try std.testing.expectEqual(@as(u64, 16), l_tg.size);
    try std.testing.expectEqual(@as(u64, 8), l_tg.alignment);
    try std.testing.expectEqual(TypeLayout.LayoutKind.@"union", l_tg.layout_kind);

    // 6. Self-referential `?*Node` succeeds (NPO pointer does not recurse), direct cycle returns null.
    const node_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "Node").?);
    const l_node = (try ws.computeTypeLayout(node_ty)).?;
    try std.testing.expectEqual(@as(u64, 16), l_node.size);
    try std.testing.expectEqual(@as(u64, 8), l_node.alignment);

    const bad_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "BadCycle").?);
    try std.testing.expect((try ws.computeTypeLayout(bad_ty)) == null);

    // 7. Nested array + NPO optionals in extern struct.
    const arr_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "ArrWrap").?);
    const l_arr = (try ws.computeTypeLayout(arr_ty)).?;
    try std.testing.expectEqual(@as(u64, 16 + 8 + 8 + 16), l_arr.size);
    try std.testing.expectEqual(@as(u64, 8), l_arr.alignment);
    try std.testing.expect(l_arr.is_exact);
}

test "Wave 4 (#2529, #2223, #3196): Live Zig 0.17 MultiArrayList, zeroInit, zeroes, and Allocator generic binding" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const std_dir = (try discoverTestStdDir(gpa, io)) orelse return error.SkipZigTest;
    defer gpa.free(std_dir);
    const std_root = try std.Io.Dir.path.join(gpa, &.{ std_dir, "std.zig" });
    defer gpa.free(std_root);
    Io.Dir.cwd().access(io, std_root, .{}) catch return;

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();
    try ws.setStdDir(std_dir);

    const src =
        \\const std = @import("std");
        \\pub const Profile = struct {
        \\    bio: []const u8,
        \\    score: u32,
        \\};
        \\pub const User = struct {
        \\    name: []const u8,
        \\    age: u32,
        \\    profile: Profile,
        \\};
        \\pub const Options = struct {
        \\    host: []const u8,
        \\    port: u16,
        \\};
        \\pub fn configure(opts: Options) void {
        \\    _ = opts;
        \\}
        \\pub fn demo(alloc: std.mem.Allocator) !void {
        \\    var mal: std.MultiArrayList(User) = .empty;
        \\    defer mal.deinit(alloc);
        \\    const profiles = mal.items(.profile);
        \\    _ = profiles[0].bio;
        \\    _ = mal.items(.profile)[0].score;
        \\    _ = mal.slice().items(.profile)[0].bio;
        \\    _ = mal.get(0).name;
        \\    _ = mal.pop().?.age;
        \\    const u_zero = std.mem.zeroInit(User, .{ .name = "alice", .age = 30 });
        \\    _ = u_zero.profile.bio;
        \\    const u_z = std.mem.zeroes(User);
        \\    _ = u_z.age;
        \\    const u_ptr = try alloc.create(User);
        \\    _ = u_ptr.name;
        \\    const u_slice = try alloc.alloc(User, 4);
        \\    _ = u_slice[0].age;
        \\    configure(.{ .host = "localhost", });
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/w4_live_std.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const user_scope = idx.decls[@backingInt(lookupMember(idx, .root, "User").?)].body_scope.unwrap().?;
    const opts_scope = idx.decls[@backingInt(lookupMember(idx, .root, "Options").?)].body_scope.unwrap().?;

    for ([_]struct { needle: []const u8, member: []const u8 }{
        .{ .needle = "profiles[0].bio", .member = "bio" },
        .{ .needle = "mal.items(.profile)[0].score", .member = "score" },
        .{ .needle = "mal.slice().items(.profile)[0].bio", .member = "bio" },
        .{ .needle = "mal.get(0).name", .member = "name" },
        .{ .needle = "mal.pop().?.age", .member = "age" },
        .{ .needle = "u_zero.profile.bio", .member = "bio" },
        .{ .needle = "u_z.age", .member = "age" },
        .{ .needle = "u_ptr.name", .member = "name" },
        .{ .needle = "u_slice[0].age", .member = "age" },
    }) |p| {
        const dot = std.mem.findScalarLast(u8, p.needle, '.').?;
        const off: u32 = @intCast(std.mem.find(u8, src, p.needle).? + dot + 1);
        const sym = (try ws.resolveSymbolAt(id, off)) orelse {
            std.debug.print("WAVE 4 LIVE STD FAILED: {s}\n", .{p.needle});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(id, sym.decl.doc_id);
        try std.testing.expectEqualStrings(p.member, idx.decls[@backingInt(sym.decl.decl_index)].name);
    }

    // Anonymous struct literal inside `configure(.{ .host = "localhost", })`.
    const cfg_pos: u32 = @intCast(std.mem.find(u8, src, "host = \"localhost\", ").? + "host = \"localhost\", ".len);
    const cfg_ctx = (try ws.resolveExpectedStructInit(id, cfg_pos)).?;
    try std.testing.expectEqual(opts_scope, cfg_ctx.container.scope);
    try std.testing.expect(cfg_ctx.isFieldAssigned("host"));
    try std.testing.expect(!cfg_ctx.isFieldAssigned("port"));
    try std.testing.expect(cfg_ctx.in_field_name_pos);

    // Anonymous struct literal inside `std.mem.zeroInit(User, .{ .name = "alice", .age = 30 })`.
    const zi_pos: u32 = @intCast(std.mem.find(u8, src, ".age = 30").?);
    const zi_ctx = (try ws.resolveExpectedStructInit(id, zi_pos)).?;
    try std.testing.expectEqual(user_scope, zi_ctx.container.scope);
    try std.testing.expect(zi_ctx.isFieldAssigned("name"));
    try std.testing.expect(zi_ctx.isFieldAssigned("age"));

    // Go-to-def on `.age` inside `std.mem.zeroInit(User, .{ ... })` jumps to `User.age`.
    const zi_age_sym = (try ws.resolveSymbolAt(id, zi_pos + 1)).?;
    try std.testing.expectEqualStrings("age", idx.decls[@backingInt(zi_age_sym.decl.decl_index)].name);
}

test "Wave 4 (#2499, #2624, #3292): error-set indexing, return set, switch context, and error.Name go-to-def" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const IoErr = error{
        \\    NotFound,
        \\    AccessDenied,
        \\};
        \\pub const ParseErr = error{
        \\    InvalidSyntax,
        \\    Overflow,
        \\};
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

    const id = try ws.openDocument("file:///tmp/err_sets_w4.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    // 1. Named error-set scope indexed with `.error_set` kind and `.enum_field` members.
    const io_err_decl = idx.decls[@backingInt(lookupMember(idx, .root, "IoErr").?)];
    const io_err_scope = io_err_decl.body_scope.unwrap().?;
    try std.testing.expectEqual(ScopeKind.error_set, idx.scopes[@backingInt(io_err_scope)].kind);
    try std.testing.expect(lookupMember(idx, io_err_scope, "NotFound") != null);
    try std.testing.expect(lookupMember(idx, io_err_scope, "AccessDenied") != null);

    // 2. `resolveErrorSetForReturn` inside merged `AppErr!void`.
    const ret_pos: u32 = @intCast(std.mem.find(u8, src, "return error.NotFound").? + "return error.".len);
    const ret_set = (try ws.resolveErrorSetForReturn(id, ret_pos)).?;
    try std.testing.expectEqual(@as(usize, 4), ret_set.entries().len);
    try std.testing.expect(ret_set.contains("NotFound"));
    try std.testing.expect(ret_set.contains("AccessDenied"));
    try std.testing.expect(ret_set.contains("InvalidSyntax"));
    try std.testing.expect(ret_set.contains("Overflow"));

    // 3. `resolveErrorSetForReturn` inside inferred `!void`.
    const inf_pos: u32 = @intCast(std.mem.find(u8, src, "return error.Boom").? + "return error.".len);
    const inf_set = (try ws.resolveErrorSetForReturn(id, inf_pos)).?;
    try std.testing.expect(inf_set.contains("Boom"));

    // 4. `resolveSwitchContext` on `run() catch |err| switch (err) { ... }`.
    const sw_pos: u32 = @intCast(std.mem.find(u8, src, "error.Overflow =>").?);
    const sw_ctx = (try ws.resolveSwitchContext(id, sw_pos)).?;
    try std.testing.expect(sw_ctx.target == .error_set);
    try std.testing.expect(sw_ctx.isTagCovered("NotFound"));
    try std.testing.expect(sw_ctx.isTagCovered("Overflow"));
    try std.testing.expect(!sw_ctx.isTagCovered("AccessDenied"));
    try std.testing.expect(sw_ctx.target.error_set.contains("AccessDenied"));
    try std.testing.expect(sw_ctx.target.error_set.contains("InvalidSyntax"));

    // 5. Go-to-definition on `error.NotFound` in return & switch jumps to `IoErr.NotFound`.
    const ret_sym = (try ws.resolveSymbolAt(id, ret_pos)).?;
    try std.testing.expectEqualStrings("NotFound", idx.decls[@backingInt(ret_sym.decl.decl_index)].name);
    const sw_nf_pos: u32 = @intCast(std.mem.find(u8, src, "error.NotFound =>").? + "error.".len);
    const sw_sym = (try ws.resolveSymbolAt(id, sw_nf_pos)).?;
    try std.testing.expectEqualStrings("NotFound", idx.decls[@backingInt(sw_sym.decl.decl_index)].name);

    // 6. Incomplete-AST mid-typing recovery (`dial() catch |err| switch (err) { error.Timeout => {}, error.| };`).
    const incomplete_src =
        \\pub const NetErr = error{ Timeout, Refused, Reset };
        \\pub fn dial() NetErr!void {
        \\    return error.Timeout;
        \\}
        \\pub fn connect() void {
        \\    dial() catch |err| switch (err) {
        \\        error.Timeout => {},
        \\        error.
        \\    };
        \\}
    ;
    const inc_id = try ws.openDocument("file:///tmp/err_incomplete_w4.zig", 1, incomplete_src);
    const inc_pos: u32 = @intCast(std.mem.find(u8, incomplete_src, "        error.\n").? + "        error.".len);
    const inc_sw = (try ws.resolveSwitchContext(inc_id, inc_pos)).?;
    try std.testing.expect(inc_sw.target == .error_set);
    try std.testing.expect(inc_sw.in_case_pattern);
    try std.testing.expect(inc_sw.isTagCovered("Timeout"));
    try std.testing.expect(!inc_sw.isTagCovered("Refused"));
    try std.testing.expect(inc_sw.target.error_set.contains("Timeout"));
    try std.testing.expect(inc_sw.target.error_set.contains("Refused"));
    try std.testing.expect(inc_sw.target.error_set.contains("Reset"));
}

test "Wave 4 (#3212, #3232): .zon indexing and @import(\"build.zig.zon\") field resolution" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const zon_src =
        \\.{
        \\    .name = .demo_pkg,
        \\    .version = "0.2.0",
        \\    .dependencies = .{
        \\        .foo = .{
        \\            .path = "libs/foo",
        \\        },
        \\    },
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = zon_src });
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const main_path = try std.Io.Dir.path.join(gpa, &.{ tmp_abs, "main.zig" });
    defer gpa.free(main_path);
    const main_uri = try uri_mod.pathToUri(gpa, main_path);
    defer gpa.free(main_uri);

    const main_src =
        \\const manifest = @import("build.zig.zon");
        \\pub fn info() []const u8 {
        \\    _ = manifest.version;
        \\    return manifest.dependencies.foo.path;
        \\}
    ;

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();
    const main_id = try ws.openDocument(main_uri, 1, main_src);

    // Resolve `manifest.version` -> `version` field in `build.zig.zon`.
    const ver_off: u32 = @intCast(std.mem.find(u8, main_src, "manifest.version").? + "manifest.".len);
    const ver_sym = (try ws.resolveSymbolAt(main_id, ver_off)).?;
    const zon_doc_id = ver_sym.decl.doc_id;
    try std.testing.expect(zon_doc_id != main_id);
    const zon_idx = try ws.ensureIndex(zon_doc_id);
    try std.testing.expectEqualStrings("version", zon_idx.decls[@backingInt(ver_sym.decl.decl_index)].name);

    // Resolve nested `manifest.dependencies.foo.path` -> `path` field inside nested `.zon` scope.
    const path_off: u32 = @intCast(std.mem.find(u8, main_src, "manifest.dependencies.foo.path").? + "manifest.dependencies.foo.".len);
    const path_sym = (try ws.resolveSymbolAt(main_id, path_off)).?;
    try std.testing.expectEqual(zon_doc_id, path_sym.decl.doc_id);
    try std.testing.expectEqualStrings("path", zon_idx.decls[@backingInt(path_sym.decl.decl_index)].name);

    // Verify hierarchical `.zon` scopes exist for `documentSymbols`.
    const deps_decl = zon_idx.decls[@backingInt(lookupMember(zon_idx, .root, "dependencies").?)];
    const deps_scope = deps_decl.body_scope.unwrap().?;
    const foo_decl = zon_idx.decls[@backingInt(lookupMember(zon_idx, deps_scope, "foo").?)];
    try std.testing.expect(foo_decl.body_scope != .none);
}

test "Wave 4 (#3329): Fixed-pattern Zig 0.17 SoA @typeInfo unwrapping" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const Profile = struct { bio: []const u8 };
        \\pub const User = struct {
        \\    profile: Profile,
        \\    age: u32,
        \\};
        \\pub const Status = enum(u16) { ok = 0, fail = 1 };
        \\pub const MyErr = error{ Failed };
        \\pub const PtrChild = @typeInfo(*User).pointer.child;
        \\pub const OptChild = @typeInfo(?User).optional.child;
        \\pub const EuPayload = @typeInfo(MyErr!User).error_union.payload;
        \\pub const EnumTag = @typeInfo(Status).@"enum".tag_type;
        \\pub const Field0 = @typeInfo(User).@"struct".field_types[0];
        \\pub const Field1 = @typeInfo(User).@"struct".field_types[1];
        \\pub fn use(a: PtrChild, b: OptChild, c: EuPayload, f0: Field0) void {
        \\    _ = a.age;
        \\    _ = b.profile;
        \\    _ = c.age;
        \\    _ = f0.bio;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/typeinfo_w4.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    const tag_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "EnumTag").?);
    try std.testing.expectEqualStrings("u16", tag_ty.primitive);

    const f1_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "Field1").?);
    try std.testing.expectEqualStrings("u32", f1_ty.primitive);

    for ([_]struct { needle: []const u8, member: []const u8 }{
        .{ .needle = "a.age", .member = "age" },
        .{ .needle = "b.profile", .member = "profile" },
        .{ .needle = "c.age", .member = "age" },
        .{ .needle = "f0.bio", .member = "bio" },
    }) |p| {
        const dot = std.mem.findScalarLast(u8, p.needle, '.').?;
        const off: u32 = @intCast(std.mem.find(u8, src, p.needle).? + dot + 1);
        const sym = (try ws.resolveSymbolAt(id, off)).?;
        try std.testing.expectEqualStrings(p.member, idx.decls[@backingInt(sym.decl.decl_index)].name);
    }
}

test "DX P0.2/P0.3: read-only loadFileFromDisk preserves TypeEnvId and depth-cap does not poison expr_cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "dep.zig", .data = "pub const Item = struct { x: u32 };\n" });
    const dep_abs = try tmp.dir.realPathFileAlloc(io, "dep.zig", gpa);
    defer gpa.free(dep_abs);

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();

    const main_id = try ws.openDocument("file:///tmp/p02_main.zig", 1,
        \\pub const A = struct { v: u32 };
        \\pub fn use() void {
        \\    const a: A = .{ .v = 1 };
        \\    _ = a;
        \\}
    );
    const rev_before = ws.currentRevision();

    // Intern a TypeEnv, then lazily load an untracked file from disk: revision & TypeEnv MUST remain intact!
    var env: store_mod.TypeEnv = .{};
    env.put("T", .{ .type_val = .{ .primitive = "u32" } });
    const env_id = try ws.store.internTypeEnv(env);
    try std.testing.expect(env_id != .none);

    const dep_id = (try ws.loadFileFromDisk(dep_abs)).?;
    try std.testing.expect(!ws.getDoc(dep_id).is_open);
    try std.testing.expectEqual(rev_before, ws.currentRevision());
    try std.testing.expectEqualStrings("u32", ws.lookupTypeEnvBinding(env_id, "T").?.primitive);

    // P0.3: calling resolveExprTypeWithEnv near `max_resolve_depth` must NOT poison `expr_cache` for depth 0!
    const idx = try ws.ensureIndex(main_id);
    const a_decl = lookupInScopeChain(idx, idx.scopes[idx.scopes.len - 1].parent.unwrap() orelse .root, "A") orelse
        lookupMember(idx, .root, "A").?;
    const a_node = idx.decls[@backingInt(a_decl)].init_node.unwrap().?;
    _ = try sema_mod.resolveExprTypeWithEnv(&ws.store, main_id, .root, a_node, .none, store_mod.max_resolve_depth - 1);
    const full_ty = try sema_mod.resolveExprTypeWithEnv(&ws.store, main_id, .root, a_node, .none, 0);
    try std.testing.expect(full_ty == .container);
}

test "DX P0.5: std.meta.FieldEnum and DeclEnum resolution, completion target, and go-to-def" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const meta = struct {
        \\    pub fn FieldEnum(comptime T: type) type { _ = T; return @Enum(u8, .exhaustive, &.{}, &.{}); }
        \\    pub fn DeclEnum(comptime T: type) type { _ = T; return @Enum(u8, .exhaustive, &.{}, &.{}); }
        \\};
        \\pub const UserRecord = struct {
        \\    id: u64,
        \\    password_hash: []const u8,
        \\    pub fn greet(self: @This()) void { _ = self; }
        \\};
        \\pub const Role = struct {
        \\    role_name: []const u8,
        \\};
        \\pub fn Query(comptime Model: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        pub fn whereEq(self: Self, comptime field: meta.FieldEnum(Model), val: anytype) Self { _ = field; _ = val; return self; }
        \\        pub fn whereJoined(self: Self, comptime Other: type, comptime field: meta.FieldEnum(Other)) Self { _ = field; return self; }
        \\    };
        \\}
        \\pub fn run(q: Query(UserRecord), id: u64) void {
        \\    const f: meta.FieldEnum(UserRecord) = .id;
        \\    const d: meta.DeclEnum(UserRecord) = .greet;
        \\    _ = q.whereEq(.password_hash, "x").whereJoined(Role, .role_name);
        \\    _ = q.whereEq(.id, id);
        \\    _ = q.whereEq(.nonexistent, id);
        \\    _ = f;
        \\    _ = d;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/field_enum_dx.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const user_scope = idx.decls[@backingInt(lookupMember(idx, .root, "UserRecord").?)].body_scope.unwrap().?;
    const role_scope = idx.decls[@backingInt(lookupMember(idx, .root, "Role").?)].body_scope.unwrap().?;

    // 1. Direct `meta.FieldEnum(UserRecord)` & `meta.DeclEnum(UserRecord)` targets.
    const f_dot: u32 = @intCast(std.mem.find(u8, src, "= .id;").? + 2);
    const f_et = (try ws.resolveExpectedEnumTarget(id, f_dot)).?;
    try std.testing.expectEqual(ExpectedEnumKind.field_enum, f_et.kind);
    try std.testing.expectEqual(user_scope, f_et.scope);

    const d_dot: u32 = @intCast(std.mem.find(u8, src, "= .greet;").? + 2);
    const d_et = (try ws.resolveExpectedEnumTarget(id, d_dot)).?;
    try std.testing.expectEqual(ExpectedEnumKind.decl_enum, d_et.kind);
    try std.testing.expectEqual(user_scope, d_et.scope);

    // 2. Generic `Query(UserRecord).whereEq(.password_hash, ...)` and `.whereJoined(Role, .role_name)`.
    const pw_dot: u32 = @intCast(std.mem.find(u8, src, ".password_hash").?);
    const pw_et = (try ws.resolveExpectedEnumTarget(id, pw_dot)).?;
    try std.testing.expectEqual(ExpectedEnumKind.field_enum, pw_et.kind);
    try std.testing.expectEqual(user_scope, pw_et.scope);
    const pw_sym = (try ws.resolveSymbolAt(id, pw_dot + 1)).?;
    try std.testing.expectEqual(lookupMember(idx, user_scope, "password_hash").?, pw_sym.decl.decl_index);

    const role_dot: u32 = @intCast(std.mem.find(u8, src, ".role_name").?);
    const role_et = (try ws.resolveExpectedEnumTarget(id, role_dot)).?;
    try std.testing.expectEqual(ExpectedEnumKind.field_enum, role_et.kind);
    try std.testing.expectEqual(role_scope, role_et.scope);
    const role_sym = (try ws.resolveSymbolAt(id, role_dot + 1)).?;
    try std.testing.expectEqual(lookupMember(idx, role_scope, "role_name").?, role_sym.decl.decl_index);

    // 3. `.id` jumps to `UserRecord.id` (NOT parameter `id`), and `.nonexistent` returns null (NOT local scope).
    const qid_dot: u32 = @intCast(std.mem.find(u8, src, "whereEq(.id, id)").? + "whereEq(".len);
    const qid_sym = (try ws.resolveSymbolAt(id, qid_dot + 1)).?;
    try std.testing.expectEqual(lookupMember(idx, user_scope, "id").?, qid_sym.decl.decl_index);

    const bad_dot: u32 = @intCast(std.mem.find(u8, src, ".nonexistent").?);
    try std.testing.expect((try ws.resolveSymbolAt(id, bad_dot + 1)) == null);
}

test "DX P1.2/P1.4/P2.1/P2.3: fn.return_type, spec.as, switch(@typeInfo), zeroInit scope, MAL guard, clean names & namespace layout" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const User = struct { id: u64, name: []const u8 };
        \\pub const UserRecord = struct { id: u64, name: []const u8, secret: []const u8 };
        \\pub const RichState = struct {
        \\    pub const Locals = struct { trace_id: u64 = 0 };
        \\    db_name: []const u8,
        \\};
        \\pub const PlainState = struct { db_name: []const u8 };
        \\pub const NamespaceOnly = struct {
        \\    pub fn helper() void {}
        \\};
        \\pub fn JoinHandle(comptime T: type) type {
        \\    return struct {
        \\        pub fn join(self: *@This()) T { _ = self; unreachable; }
        \\    };
        \\}
        \\pub fn ReturnType(func: anytype) type {
        \\    return if (@typeInfo(@TypeOf(func)).@"fn".return_type) |ret| ret else void;
        \\}
        \\pub fn spawnBlocking(func: anytype) !JoinHandle(ReturnType(func)) { _ = func; unreachable; }
        \\pub fn hashPw() ![]const u8 { return "h"; }
        \\pub fn verifyPw() bool { return true; }
        \\pub fn TxPayload(comptime BodyFn: type) type {
        \\    const ret = @typeInfo(BodyFn).@"fn".return_type.?;
        \\    return switch (@typeInfo(ret)) {
        \\        .error_union => |eu| eu.payload,
        \\        else => ret,
        \\    };
        \\}
        \\pub fn transact(comptime body: anytype) !TxPayload(@TypeOf(body)) { _ = body; unreachable; }
        \\pub fn txBody() !User { unreachable; }
        \\pub fn Compiled(comptime Model: type, comptime spec: anytype) type {
        \\    const SpecT = @TypeOf(spec);
        \\    const RowT: type = comptime if (@hasField(SpecT, "as")) spec.as else Model;
        \\    return struct {
        \\        pub fn optional() !?RowT { unreachable; }
        \\    };
        \\}
        \\pub fn ContextImpl(comptime State: type, comptime StateField: type, comptime LocalsT: type) type {
        \\    return struct {
        \\        pub const StateType = State;
        \\        state: StateField,
        \\        locals: LocalsT,
        \\    };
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
        \\    return struct {
        \\        pub fn items(self: @This(), comptime k: anytype) u32 { _ = self; _ = k; return 0; }
        \\    };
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
        \\    _ = hashed;
        \\    _ = verified;
        \\    _ = tx_user.name;
        \\    _ = u_as.name;
        \\    _ = u_def.secret;
        \\    _ = b_res;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/dx_p1_p2.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const user_scope = idx.decls[@backingInt(lookupMember(idx, .root, "User").?)].body_scope.unwrap().?;
    const rec_scope = idx.decls[@backingInt(lookupMember(idx, .root, "UserRecord").?)].body_scope.unwrap().?;
    const rich_scope = idx.decls[@backingInt(lookupMember(idx, .root, "RichState").?)].body_scope.unwrap().?;
    const locals_scope = idx.decls[@backingInt(lookupMember(idx, rich_scope, "Locals").?)].body_scope.unwrap().?;

    // P1.2: `zio.spawnBlocking` (`![]const u8` & `bool`) + `Session.transact` (`TxPayload` -> `User`).
    const hashed_sym = (try ws.resolveSymbolAt(id, @intCast(std.mem.find(u8, src, "_ = hashed;").? + 4))).?;
    try std.testing.expectEqualStrings("[]const u8", (try ws.resolveDeclType(id, hashed_sym.decl.decl_index)).primitive);

    const verified_sym = (try ws.resolveSymbolAt(id, @intCast(std.mem.find(u8, src, "_ = verified;").? + 4))).?;
    try std.testing.expectEqualStrings("bool", (try ws.resolveDeclType(id, verified_sym.decl.decl_index)).primitive);

    const tx_name_off: u32 = @intCast(std.mem.find(u8, src, "tx_user.name").? + "tx_user.".len);
    const tx_name_sym = (try ws.resolveSymbolAt(id, tx_name_off)).?;
    try std.testing.expectEqual(lookupMember(idx, user_scope, "name").?, tx_name_sym.decl.decl_index);

    // P2.1a: Anonymous struct `spec.as` projection (`QAs` -> `User`, `QDef` -> `UserRecord`).
    const u_as_off: u32 = @intCast(std.mem.find(u8, src, "u_as.name").? + "u_as.".len);
    try std.testing.expectEqual(lookupMember(idx, user_scope, "name").?, (try ws.resolveSymbolAt(id, u_as_off)).?.decl.decl_index);

    const u_def_off: u32 = @intCast(std.mem.find(u8, src, "u_def.secret").? + "u_def.".len);
    try std.testing.expectEqual(lookupMember(idx, rec_scope, "secret").?, (try ws.resolveSymbolAt(id, u_def_off)).?.decl.decl_index);

    // P2.1b & P0.4: `Context(RichState|PlainState|void)` via `switch (@typeInfo(State))` + env-aware hover type!
    const rich_state_off: u32 = @intCast(std.mem.find(u8, src, "ctx_rich.state").? + "ctx_rich.".len);
    const rich_state_sym = (try ws.resolveSymbolAt(id, rich_state_off)).?;
    const rich_state_ty = try ws.resolveDeclTypeWithEnv(rich_state_sym.decl.doc_id, rich_state_sym.decl.decl_index, rich_state_sym.decl.env_id);
    try std.testing.expectEqualStrings("*RichState", rich_state_ty.formatBrief(arena).?);

    const trace_off: u32 = @intCast(std.mem.find(u8, src, "ctx_rich.locals.trace_id").? + "ctx_rich.locals.".len);
    try std.testing.expectEqual(lookupMember(idx, locals_scope, "trace_id").?, (try ws.resolveSymbolAt(id, trace_off)).?.decl.decl_index);

    const plain_locals_off: u32 = @intCast(std.mem.find(u8, src, "ctx_plain.locals").? + "ctx_plain.".len);
    const plain_locals_sym = (try ws.resolveSymbolAt(id, plain_locals_off)).?;
    try std.testing.expectEqualStrings("void", (try ws.resolveDeclTypeWithEnv(plain_locals_sym.decl.doc_id, plain_locals_sym.decl.decl_index, plain_locals_sym.decl.env_id)).primitive);

    const void_state_off: u32 = @intCast(std.mem.find(u8, src, "ctx_void.state").? + "ctx_void.".len);
    const void_state_sym = (try ws.resolveSymbolAt(id, void_state_off)).?;
    try std.testing.expectEqualStrings("void", (try ws.resolveDeclTypeWithEnv(void_state_sym.decl.doc_id, void_state_sym.decl.decl_index, void_state_sym.decl.env_id)).primitive);

    // P1.4: `zeroInit` fallback must NOT fire on `Compiled(UserRecord, .{ .| })` and `Bucket.items` must NOT be hijacked by MultiArrayList!
    const compiled_dot: u32 = @intCast(std.mem.find(u8, src, ".{ .as = User }").? + 3);
    try std.testing.expect((try ws.resolveExpectedStructInit(id, compiled_dot)) == null);

    const b_res_sym = (try ws.resolveSymbolAt(id, @intCast(std.mem.find(u8, src, "_ = b_res;").? + 4))).?;
    try std.testing.expectEqualStrings("u32", (try ws.resolveDeclType(id, b_res_sym.decl.decl_index)).primitive);

    // P2.3: Clean display names (`mem/Allocator.zig` -> `Allocator`) & `null` layout on 0-field namespace structs.
    try std.testing.expectEqualStrings("Allocator", cleanContainerDisplayName("mem/Allocator.zig"));
    try std.testing.expectEqualStrings("Io", cleanContainerDisplayName("Io.zig"));
    const ns_ty = try ws.resolveDeclType(id, lookupMember(idx, .root, "NamespaceOnly").?);
    try std.testing.expect((try ws.computeTypeLayout(ns_ty)) == null);

    // P2.3: `resolveTypeTarget` directly maps `ResolvedType` to its container decl.
    const ttarget = (try ws.resolveTypeTarget(rich_state_ty)).?;
    try std.testing.expectEqual(lookupMember(idx, .root, "RichState").?, ttarget.decl.decl_index);
}

test "Expected type: qualified struct annotation, nested &.{ .{ ... } } slice/array literals, enum tags, and member assignment" {
    const alloc = std.testing.allocator;
    var ws = Workspace.init(alloc, null);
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
        \\        .{ .scope = .wing, .level = .info },
        \\    },
        \\};
        \\const ptr_sl: *const ns.ScopeLevel = &.{ .scope = .db, .level = .err };
        \\const slice_sl: []const ns.ScopeLevel = &.{ .{ .scope = .auth, .level = .info } };
        \\const enum_slice: []const ns.Level = &.{ .warn, .debug };
        \\const typed_arr = [_]ns.ScopeLevel{
        \\    .{ .scope = .jobs, .level = .debug },
        \\};
        \\fn assignMember(sl: *ns.ScopeLevel) void {
        \\    sl.level = .warn;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/expected_nested_slice.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const ns_scope = idx.decls[@backingInt(lookupMember(idx, .root, "ns").?)].body_scope.unwrap().?;
    const options_scope = idx.decls[@backingInt(lookupMember(idx, ns_scope, "Options").?)].body_scope.unwrap().?;
    const scope_level_scope = idx.decls[@backingInt(lookupMember(idx, ns_scope, "ScopeLevel").?)].body_scope.unwrap().?;
    const level_scope = idx.decls[@backingInt(lookupMember(idx, ns_scope, "Level").?)].body_scope.unwrap().?;

    // 1. Outer qualified type annotation `ns.Options = .{ .log_level = ..., .log_scope_levels = ... }`
    const log_level_off: u32 = @intCast(std.mem.find(u8, src, ".log_level = .info").? + 1);
    try std.testing.expectEqual(lookupMember(idx, options_scope, "log_level").?, (try ws.resolveSymbolAt(id, log_level_off)).?.decl.decl_index);
    const log_level_val_off: u32 = @intCast(std.mem.find(u8, src, ".log_level = .info").? + ".log_level = .".len);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "info").?, (try ws.resolveSymbolAt(id, log_level_val_off)).?.decl.decl_index);

    const log_scope_levels_off: u32 = @intCast(std.mem.find(u8, src, ".log_scope_levels = &.{").? + 1);
    try std.testing.expectEqual(lookupMember(idx, options_scope, "log_scope_levels").?, (try ws.resolveSymbolAt(id, log_scope_levels_off)).?.decl.decl_index);
    try std.testing.expectEqual(options_scope, (try ws.resolveExpectedStructInit(id, log_scope_levels_off)).?.container.scope);

    // Slice literal `&.{` itself must NOT be misclassified as a struct init of `ScopeLevel`.
    const slice_lbrace_off: u32 = @intCast(std.mem.find(u8, src, "&.{").? + 3);
    try std.testing.expect((try ws.resolveExpectedStructInit(id, slice_lbrace_off)) == null);

    // 2. Nested slice element struct literals `&.{ .{ .scope = ..., .level = .warn }, .{ .scope = ..., .level = .info } }`
    const first_elem = std.mem.find(u8, src, ".{ .scope = .zio, .level = .warn }").?;
    try std.testing.expectEqual(lookupMember(idx, scope_level_scope, "scope").?, (try ws.resolveSymbolAt(id, @intCast(first_elem + 4))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, scope_level_scope, "level").?, (try ws.resolveSymbolAt(id, @intCast(first_elem + 19))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "warn").?, (try ws.resolveSymbolAt(id, @intCast(first_elem + 28))).?.decl.decl_index);
    try std.testing.expectEqual(scope_level_scope, (try ws.resolveExpectedStructInit(id, @intCast(first_elem + 4))).?.container.scope);

    const second_elem = std.mem.find(u8, src, ".{ .scope = .wing, .level = .info }").?;
    try std.testing.expectEqual(lookupMember(idx, scope_level_scope, "scope").?, (try ws.resolveSymbolAt(id, @intCast(second_elem + 4))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "info").?, (try ws.resolveSymbolAt(id, @intCast(second_elem + 29))).?.decl.decl_index);

    // 3. Pointer-to-struct `&.{ .scope = ..., .level = .err }` and `[]const T` annotation
    const ptr_elem = std.mem.find(u8, src, "&.{ .scope = .db, .level = .err }").?;
    try std.testing.expectEqual(lookupMember(idx, scope_level_scope, "scope").?, (try ws.resolveSymbolAt(id, @intCast(ptr_elem + 5))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "err").?, (try ws.resolveSymbolAt(id, @intCast(ptr_elem + 28))).?.decl.decl_index);

    const slice_elem = std.mem.find(u8, src, ".{ .scope = .auth, .level = .info }").?;
    try std.testing.expectEqual(lookupMember(idx, scope_level_scope, "scope").?, (try ws.resolveSymbolAt(id, @intCast(slice_elem + 4))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "info").?, (try ws.resolveSymbolAt(id, @intCast(slice_elem + 29))).?.decl.decl_index);

    // 4. Slice of enums `&.{ .warn, .debug }` and typed array `[_]ns.ScopeLevel{ .{ ... } }`
    const enum_slice_pos = std.mem.find(u8, src, "&.{ .warn, .debug }").?;
    try std.testing.expectEqual(lookupMember(idx, level_scope, "warn").?, (try ws.resolveSymbolAt(id, @intCast(enum_slice_pos + 5))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "debug").?, (try ws.resolveSymbolAt(id, @intCast(enum_slice_pos + 12))).?.decl.decl_index);

    const typed_arr_elem = std.mem.find(u8, src, ".{ .scope = .jobs, .level = .debug }").?;
    try std.testing.expectEqual(lookupMember(idx, scope_level_scope, "scope").?, (try ws.resolveSymbolAt(id, @intCast(typed_arr_elem + 4))).?.decl.decl_index);
    try std.testing.expectEqual(lookupMember(idx, level_scope, "debug").?, (try ws.resolveSymbolAt(id, @intCast(typed_arr_elem + 29))).?.decl.decl_index);

    // 5. Member assignment `sl.level = .warn;` (Subcase 3 must not be hijacked by Subcase 1)
    const assign_pos = std.mem.find(u8, src, "sl.level = .warn;").?;
    try std.testing.expectEqual(lookupMember(idx, level_scope, "warn").?, (try ws.resolveSymbolAt(id, @intCast(assign_pos + "sl.level = .".len))).?.decl.decl_index);
}

test "Decl literals: struct/enum/union .decl and .fn(...) resolution, call site, and try .init(...)" {
    const alloc = std.testing.allocator;
    var ws = Workspace.init(alloc, null);
    defer ws.deinit();

    const src =
        \\pub const Executors = struct {
        \\    count: usize,
        \\    pub const auto: Executors = .{ .count = 0 };
        \\    pub fn exact(n: usize) Executors {
        \\        return .{ .count = n };
        \\    }
        \\    pub fn initChecked(limit: usize) !Executors {
        \\        return .{ .count = limit };
        \\    }
        \\    pub fn countValue(self: Executors) usize {
        \\        return self.count;
        \\    }
        \\};
        \\pub const Mode = union(enum) {
        \\    fast,
        \\    custom: usize,
        \\    pub fn customVal(v: usize) Mode {
        \\        return .{ .custom = v };
        \\    }
        \\};
        \\pub const falcon = struct {
        \\    pub fn defaultRuntimeOptions(executors: Executors) void {
        \\        _ = executors;
        \\    }
        \\    pub fn setMode(mode: Mode) void {
        \\        _ = mode;
        \\    }
        \\};
        \\fn run() !void {
        \\    falcon.defaultRuntimeOptions(.exact(2));
        \\    falcon.setMode(.customVal(4));
        \\    const a: Executors = .auto;
        \\    const b: Executors = try .initChecked(8);
        \\    _ = a;
        \\    _ = b;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/decl_literals.zig", 1, src);
    const idx = try ws.ensureIndex(id);
    const exec_scope = idx.decls[@backingInt(lookupMember(idx, .root, "Executors").?)].body_scope.unwrap().?;
    const mode_scope = idx.decls[@backingInt(lookupMember(idx, .root, "Mode").?)].body_scope.unwrap().?;

    // 1. `.exact(2)` inside `falcon.defaultRuntimeOptions(.exact(2))`
    const exact_pos = std.mem.find(u8, src, ".exact(2)").?;
    try std.testing.expectEqual(lookupMember(idx, exec_scope, "exact").?, (try ws.resolveSymbolAt(id, @intCast(exact_pos + 1))).?.decl.decl_index);
    const exact_cs = (try ws.resolveCallSiteAt(id, @intCast(exact_pos + ".exact(".len))).?;
    try std.testing.expectEqual(lookupMember(idx, exec_scope, "exact").?, exact_cs.callee.decl_index);
    try std.testing.expectEqual(@as(u32, 0), exact_cs.active_arg);
    try std.testing.expect(!exact_cs.is_method_call);

    // 2. `.customVal(4)` on `union(enum)`
    const custom_pos = std.mem.find(u8, src, ".customVal(4)").?;
    try std.testing.expectEqual(lookupMember(idx, mode_scope, "customVal").?, (try ws.resolveSymbolAt(id, @intCast(custom_pos + 1))).?.decl.decl_index);
    const custom_cs = (try ws.resolveCallSiteAt(id, @intCast(custom_pos + ".customVal(".len))).?;
    try std.testing.expectEqual(lookupMember(idx, mode_scope, "customVal").?, custom_cs.callee.decl_index);

    // 3. `.auto` const decl literal & `try .initChecked(8)`
    const auto_pos = std.mem.find(u8, src, "= .auto;").?;
    try std.testing.expectEqual(lookupMember(idx, exec_scope, "auto").?, (try ws.resolveSymbolAt(id, @intCast(auto_pos + 3))).?.decl.decl_index);

    const try_pos = std.mem.find(u8, src, "try .initChecked(8)").?;
    try std.testing.expectEqual(lookupMember(idx, exec_scope, "initChecked").?, (try ws.resolveSymbolAt(id, @intCast(try_pos + 5))).?.decl.decl_index);
    const try_cs = (try ws.resolveCallSiteAt(id, @intCast(try_pos + "try .initChecked(".len))).?;
    try std.testing.expectEqual(lookupMember(idx, exec_scope, "initChecked").?, try_cs.callee.decl_index);
}

test "R1: Workspace OOM resilience (checkAllAllocationFailures)" {
    const Case = struct {
        fn run(alloc: Allocator) !void {
            var ws = Workspace.init(alloc, null);
            defer ws.deinit();

            const src =
                \\pub const Point = extern struct { x: u32, y: u64 };
                \\pub fn add(a: i32, b: i32) i32 {
                \\    const p: Point = .{ .x = 1, .y = 2 };
                \\    _ = p;
                \\    return a + b;
                \\}
            ;
            const id = try ws.openDocument("file:///tmp/oom.zig", 1, src);
            _ = try ws.ensureAst(id);
            _ = try ws.ensureIndex(id);
            _ = try ws.ensureZir(id);

            _ = try ws.applyChanges("file:///tmp/oom.zig", 2, &.{.{
                .range = .{ .start = .{ .line = 1, .character = 0 }, .end = .{ .line = 1, .character = 0 } },
                .text = "// comment\n",
            }});
            _ = try ws.ensureIndex(id);
            _ = try ws.ensureZir(id);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "R1: Workspace eager cache clear, layout overflow/depth guards, and deep AST guard" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    // Deeply nested primitive text layout must terminate safely without stack overflow or u64 overflow.
    _ = try ws.openDocument("file:///tmp/guard.zig", 1, "pub const x = 1;\n");
    try std.testing.expectEqual(@as(?TypeLayout, null), try ws.computeTypeLayout(.{ .primitive = "????????????????????????u8" }));
    try std.testing.expectEqual(@as(?TypeLayout, null), try ws.computeTypeLayout(.{ .primitive = "[18446744073709551615:0]u8" }));

    // Deeply nested AST blocks must not stack-overflow `IndexBuilder`.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);
    try deep.appendSlice(gpa, "pub fn f() void ");
    for (0..120) |_| try deep.appendSlice(gpa, "{ ");
    try deep.appendSlice(gpa, "_ = 1;");
    for (0..120) |_| try deep.appendSlice(gpa, " }");
    const deep_id = try ws.openDocument("file:///tmp/deep.zig", 1, deep.items);
    const idx = try ws.ensureIndex(deep_id);
    try std.testing.expect(idx.scopes.len > 0);

    // Eager cache clear: editing a document immediately clears `type_envs`/`expr_cache`.
    const g_src =
        \\pub fn Box(comptime T: type) type {
        \\    return struct { val: T };
        \\}
        \\pub const Item = struct { a: u8, b: u32 };
        \\pub const B = Box(Item);
    ;
    const gid = try ws.openDocument("file:///tmp/eager.zig", 1, g_src);
    const off = std.mem.find(u8, g_src, "Box(Item)").?;
    _ = try ws.resolveSymbolAt(gid, @intCast(off));
    _ = try ws.applyChanges("file:///tmp/eager.zig", 2, &.{.{ .text = "pub const y = 2;\n" }});
    try std.testing.expectEqual(@as(usize, 0), ws.store.type_envs.items.len);
    try std.testing.expectEqual(@as(usize, 0), ws.store.expr_cache.count());
}

test "R1: fuzz LineIndex.applyEdit and IndexBuilder resilience" {
    const Context = struct {
        fn testOne(_: @This(), smith: *std.testing.Smith) anyerror!void {
            var buf: [256]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            const gpa = std.testing.allocator;
            var ws = Workspace.init(gpa, null);
            defer ws.deinit();
            const id = try ws.openDocument("file:///tmp/fuzz.zig", 1, input);
            _ = try ws.ensureAst(id);
            _ = try ws.ensureIndex(id);
            _ = try ws.applyChanges("file:///tmp/fuzz.zig", 2, &.{.{
                .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 1 } },
                .text = "a\nb",
            }});
            _ = try ws.ensureIndex(id);
        }
    };
    try std.testing.fuzz(Context{}, Context.testOne, .{});
}

test "R3: generation-tagged TypeEnvId prevents ABA, ZirState transitions, and ResolvedType slice/deref invariants" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    // 1. Generation-tagged TypeEnvId rejects stale handles even when slot index 0 is reused after an edit.
    const doc_id = try ws.openDocument("file:///tmp/r3_aba.zig", 1, "pub const x = 1;\n");
    var env_a: store_mod.TypeEnv = .{};
    env_a.put("T", .{ .type_val = .{ .primitive = "u32" } });
    const stale_id = try ws.store.internTypeEnv(env_a);
    try std.testing.expectEqualStrings("u32", ws.lookupTypeEnvBinding(stale_id, "T").?.primitive);

    // Edit document (bumps generation & clears type_envs), then intern a different TypeEnv into slot 0.
    _ = try ws.applyChanges("file:///tmp/r3_aba.zig", 2, &.{.{ .text = "pub const x = 2;\n" }});
    var env_b: store_mod.TypeEnv = .{};
    env_b.put("T", .{ .type_val = .{ .primitive = "i64" } });
    const fresh_id = try ws.store.internTypeEnv(env_b);
    try std.testing.expectEqual(stale_id.index(), fresh_id.index());
    try std.testing.expect(stale_id.generation() != fresh_id.generation());
    try std.testing.expectEqual(@as(?ResolvedType, null), ws.lookupTypeEnvBinding(stale_id, "T"));
    try std.testing.expectEqualStrings("i64", ws.lookupTypeEnvBinding(fresh_id, "T").?.primitive);

    // 2. ZirState transitions cleanly: uncomputed -> ready (clean .zig) and uncomputed -> skipped (broken .zig).
    try std.testing.expect(ws.getDoc(doc_id).zir == .uncomputed);
    try std.testing.expect((try ws.ensureZir(doc_id)) != null);
    try std.testing.expect(ws.getDoc(doc_id).zir == .ready);
    _ = try ws.applyChanges("file:///tmp/r3_aba.zig", 3, &.{.{ .text = "pub const broken = ;\n" }});
    try std.testing.expect(ws.getDoc(doc_id).zir == .uncomputed);
    try std.testing.expect((try ws.ensureZir(doc_id)) == null);
    try std.testing.expect(ws.getDoc(doc_id).zir == .skipped);

    // 3. ResolvedType invariants: deref rejects slices, sliceType preserves nested optional and handles [4]i32.
    const opt_elem: ResolvedType = (ResolvedType{ .container = .{ .doc_id = doc_id, .scope = .root } }).wrapOptional();
    const slice_ty: ResolvedType = opt_elem.wrapSlice(true);
    try std.testing.expect(slice_ty.deref() == .unknown);
    try std.testing.expect(slice_ty.sliceType().elemType().eql(opt_elem));
    const arr_slice = (ResolvedType{ .primitive = "[4]i32" }).sliceType();
    try std.testing.expectEqualStrings("[]i32", arr_slice.primitive);
    const const_arr_slice = (ResolvedType{ .primitive = "[4]const u64" }).sliceType();
    try std.testing.expectEqualStrings("[]const u64", const_arr_slice.primitive);
}

fn discoverTestStdDir(gpa: Allocator, io: Io) !?[]u8 {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ build_options.zig_exe, "env" },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return null;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return null;
    const src_z = try gpa.dupeSentinel(u8, res.stdout, 0);
    defer gpa.free(src_z);
    const Env = struct { std_dir: []const u8 = "" };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(Env, .{
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .source = src_z,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch return null;
    if (parsed.std_dir.len == 0) return null;
    return try gpa.dupe(u8, parsed.std_dir);
}

test "R5: closeDocument disk reload/eviction, per-root module graphs, quoted idents, and field_access imports" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "disk.zig", .data = "pub const saved = 1;\n" });
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const disk_path = try std.Io.Dir.path.resolve(gpa, &.{ tmp_abs, "disk.zig" });
    defer gpa.free(disk_path);
    const disk_uri = try uri_mod.pathToUri(gpa, disk_path);
    defer gpa.free(disk_uri);

    var ws = Workspace.init(gpa, io);
    defer ws.deinit();

    // 1. closeDocument reverts unsaved edits back to disk ground truth.
    const did = try ws.openDocument(disk_uri, 1, "pub const unsaved = 999;\n");
    try std.testing.expectEqualStrings("pub const unsaved = 999;\n", ws.getDoc(did).source);
    ws.closeDocument(disk_uri);
    try std.testing.expect(!ws.getDoc(did).is_open);
    try std.testing.expectEqualStrings("pub const saved = 1;\n", ws.getDoc(did).source);

    // 2. closeDocument evicts unsaved untitled/nonexistent file from lookup maps.
    const ghost_path = try std.Io.Dir.path.resolve(gpa, &.{ tmp_abs, "never_saved.zig" });
    defer gpa.free(ghost_path);
    const ghost_uri = try uri_mod.pathToUri(gpa, ghost_path);
    defer gpa.free(ghost_uri);
    _ = try ws.openDocument(ghost_uri, 1, "pub const ghost = 1;\n");
    try std.testing.expect(ws.findByUri(ghost_uri) != null);
    ws.closeDocument(ghost_uri);
    try std.testing.expectEqual(@as(?DocId, null), ws.findByUri(ghost_uri));

    // 3. Per-root BSP module graph: no-op refresh does NOT bump revision; removing one root preserves others.
    const changed1 = try ws.setBuildRootModuleGraph("/proj/a", &.{}, &.{
        .{ .name = "mod_a", .root_source_path = "/proj/a/src/a.zig" },
    }, &.{});
    try std.testing.expect(changed1);
    const rev_after_1 = ws.currentRevision();
    const changed_noop = try ws.setBuildRootModuleGraph("/proj/a", &.{}, &.{
        .{ .name = "mod_a", .root_source_path = "/proj/a/src/a.zig" },
    }, &.{});
    try std.testing.expect(!changed_noop);
    try std.testing.expectEqual(rev_after_1, ws.currentRevision());

    _ = try ws.setBuildRootModuleGraph("/proj/b", &.{}, &.{
        .{ .name = "mod_b", .root_source_path = "/proj/b/src/b.zig" },
    }, &.{});
    try std.testing.expect(try ws.removeBuildRootModuleGraph("/proj/a"));
    try std.testing.expectEqual(@as(usize, 1), ws.store.module_roots.count());
    try std.testing.expect(ws.store.module_roots.contains("mod_b"));

    // 4. Quoted identifiers `@"type"` normalize cleanly and `@import("foo.zig").Foo` records import.
    const q_src =
        \\const Foo = @import("foo.zig").Foo;
        \\pub const @"type" = u32;
        \\pub const alias = @"type";
    ;
    const qid = try ws.openDocument("file:///tmp/r5_q.zig", 1, q_src);
    const qidx = try ws.ensureIndex(qid);
    try std.testing.expectEqual(@as(usize, 1), qidx.imports.len);
    try std.testing.expectEqualStrings("foo.zig", qidx.imports[0].specifier);
    try std.testing.expect(lookupMember(qidx, .root, "type") != null);
    const use_off: u32 = @intCast(std.mem.find(u8, q_src, "= @\"type\"").? + 2);
    const resolved = (try ws.resolveSymbolAt(qid, use_off)).?;
    try std.testing.expectEqualStrings("type", qidx.decls[@backingInt(resolved.decl.decl_index)].name);
}

test "R6: zero-alloc in-place applyChanges, flat single-staging IndexBuilder, and two-tier std_expr_cache" {
    const Counter = struct {
        child: Allocator,
        allocs: usize = 0,

        fn allocator(self: *@This()) Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = aFn,
                    .resize = rFn,
                    .remap = mFn,
                    .free = fFn,
                },
            };
        }
        fn aFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.allocs += 1;
            return self.child.rawAlloc(len, alignment, ret_addr);
        }
        fn rFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawResize(memory, alignment, new_len, ret_addr);
        }
        fn mFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const res = self.child.rawRemap(memory, alignment, new_len, ret_addr);
            if (res != null and res.? != memory.ptr) self.allocs += 1;
            return res;
        }
        fn fFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(memory, alignment, ret_addr);
        }
    };

    const gpa = std.testing.allocator;
    var counter: Counter = .{ .child = gpa };
    var ws = Workspace.init(counter.allocator(), null);
    defer ws.deinit();

    // 1. Single-line in-place `applyChanges` performs ZERO heap allocations!
    const id = try ws.openDocument("file:///tmp/r6_inc.zig", 1, "pub const a: u32 = 1;\npub const b: u32 = 2;\n");
    counter.allocs = 0;
    for (0..20) |i| {
        const digit = if ((i & 1) == 0) "9" else "1";
        _ = try ws.applyChanges("file:///tmp/r6_inc.zig", @intCast(i + 2), &.{.{
            .range = .{
                .start = .{ .line = 0, .character = 19 },
                .end = .{ .line = 0, .character = 20 },
            },
            .text = digit,
        }});
    }
    try std.testing.expectEqual(@as(usize, 0), counter.allocs);
    try std.testing.expectEqualStrings("pub const a: u32 = 1;\npub const b: u32 = 2;\n", ws.getDoc(id).source);

    // 2. Flat single-staging `IndexBuilder` keeps cold index allocations bounded (<= 20 for 120 scopes!).
    var big_src: std.ArrayList(u8) = .empty;
    defer big_src.deinit(gpa);
    for (0..120) |i| {
        try big_src.print(gpa, "pub fn f{d}(x: u32) u32 {{ const y = x + 1; return y; }}\n", .{i});
    }
    const big_id = try ws.openDocument("file:///tmp/r6_many_scopes.zig", 1, big_src.items);
    _ = try ws.ensureAst(big_id);
    counter.allocs = 0;
    const big_idx = try ws.ensureIndex(big_id);
    try std.testing.expect(big_idx.scopes.len >= 240);
    try std.testing.expect(counter.allocs <= 20);

    // 3. Two-tier cache: user edits clear `expr_cache` while retaining `std_expr_cache`.
    try ws.setStdDir("/fake/std");
    const std_id = try ws.openDocument("file:///fake/std/vec.zig", 1, "pub const Vec = struct { x: u32 };\npub const V = Vec;\n");
    const std_idx = try ws.ensureIndex(std_id);
    const v_decl = lookupMember(std_idx, .root, "V").?;
    _ = try ws.resolveDeclType(std_id, v_decl);
    try std.testing.expect(ws.store.std_expr_cache.count() > 0);
    const std_count_before = ws.store.std_expr_cache.count();

    _ = try ws.applyChanges("file:///tmp/r6_inc.zig", 99, &.{.{ .text = "pub const edited = true;\n" }});
    try std.testing.expectEqual(std_count_before, ws.store.std_expr_cache.count());
    try std.testing.expectEqual(@as(usize, 0), ws.store.expr_cache.count());

    // Editing a file under `std_dir` must invalidate `std_expr_cache` (zero UAF / stale AST indices).
    _ = try ws.applyChanges("file:///fake/std/vec.zig", 2, &.{.{ .text = "pub const Vec = struct { y: i64 };\npub const V = Vec;\n" }});
    try std.testing.expectEqual(@as(usize, 0), ws.store.std_expr_cache.count());
}

test "R2: Workspace OOM safety on setBuildRootModuleGraph, std_expr_cache TypeEnvId safety, cycle termination, LineIndex UTF-8/CRLF, URI aliasing" {
    const gpa = std.testing.allocator;

    // 1. OOM safety: setBuildRootModuleGraph + removeBuildRootModuleGraph must never double-free or leak.
    const GraphOom = struct {
        fn run(alloc: Allocator) !void {
            var ws = Workspace.init(alloc, null);
            defer ws.deinit();
            try ws.setRootPath("/proj");
            _ = try ws.setBuildRootModuleGraph(
                "/proj",
                &.{.{ .name = "opts", .virtual_path = "/proj/.zig-cache/opts.zig", .source = "pub const x = 1;\n" }},
                &.{.{ .name = "app", .root_source_path = "/proj/src/main.zig" }},
                &.{.{ .owner_root_path = "/proj/src/main.zig", .import_name = "opts", .target_root_path = "/proj/.zig-cache/opts.zig" }},
            );
            _ = try ws.setBuildRootModuleGraph(
                "/proj",
                &.{.{ .name = "opts", .virtual_path = "/proj/.zig-cache/opts.zig", .source = "pub const x = 2;\n" }},
                &.{.{ .name = "app", .root_source_path = "/proj/src/main.zig" }},
                &.{},
            );
            _ = try ws.removeBuildRootModuleGraph("/proj");
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, GraphOom.run, .{});

    // 2. Cyclic call receiver (`const x = x.f();`) must terminate cleanly without stack overflow.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const cyc_src =
            \\pub fn demo() void {
            \\    const x = x.f();
            \\    _ = x;
            \\}
        ;
        const id = try ws.openDocument("file:///tmp/r2_cycle.zig", 1, cyc_src);
        const x_off: u32 = @intCast(std.mem.find(u8, cyc_src, "_ = x;").? + 4);
        const sym = (try ws.resolveSymbolAt(id, x_off)).?;
        const ty = try ws.resolveDeclType(sym.decl.doc_id, sym.decl.decl_index);
        try std.testing.expect(ty == .unknown);
    }

    // 3. `std_expr_cache` must not poison generic stdlib aliases with dead `TypeEnvId` across user edits.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        try ws.setStdDir("/fake/std");
        const std_src =
            \\pub fn Box(comptime T: type) type {
            \\    return struct { value: T };
            \\}
            \\pub const IntBox = Box(u32);
        ;
        const std_id = try ws.openDocument("file:///fake/std/box.zig", 1, std_src);
        const usr_id = try ws.openDocument("file:///tmp/user.zig", 1, "pub const a = 1;\n");
        _ = usr_id;
        const std_idx = try ws.ensureIndex(std_id);
        const alias_decl = lookupMember(std_idx, .root, "IntBox").?;

        const ty1 = try ws.resolveDeclType(std_id, alias_decl);
        try std.testing.expect(ty1 == .container);
        try std.testing.expect(ty1.container.env_id != .none);
        // No entry persisted in `std_expr_cache` may carry a revision-scoped TypeEnvId!
        var std_it = ws.store.std_expr_cache.valueIterator();
        while (std_it.next()) |val| {
            try std.testing.expect(!val.hasTypeEnv());
        }

        // Trigger a user edit (bumps revision & invalidates old env_generation).
        _ = try ws.applyChanges("file:///tmp/user.zig", 2, &.{.{ .text = "pub const a = 2;\n" }});
        const ty2 = try ws.resolveDeclType(std_id, alias_decl);
        try std.testing.expect(ty2 == .container);
        try std.testing.expect(ws.lookupTypeEnvBinding(ty2.container.env_id, "T") != null);
    }

    // 4. `LineIndex` malformed UTF-8 does not eat subsequent ASCII bytes, and CRLF round-trips.
    {
        const bad_utf8 = "\xF0abc\r\nline2";
        var li = try LineIndex.build(gpa, bad_utf8);
        defer li.deinit(gpa);
        // 0xF0 is 1 replacement unit + 'a'(1) + 'b'(1) + 'c'(1) = 4 UTF-16 units (NOT 1!).
        try std.testing.expectEqual(@as(u32, 4), utf8ToUtf16Len("\xF0abc"));
        try std.testing.expectEqual(@as(u32, 2), li.positionToByteOffset(bad_utf8, .{ .line = 0, .character = 2 }));
        // CRLF: byte offset 5 sits right between `\r` and `\n`, must round-trip to col 4 (not 5).
        const pos_crlf = li.byteOffsetToPosition(bad_utf8, 5);
        try std.testing.expectEqual(@as(u32, 0), pos_crlf.line);
        try std.testing.expectEqual(@as(u32, 4), pos_crlf.character);
    }

    // 5. URI aliasing: opening a path-matched doc under a differently-encoded URI registers the alias.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const id1 = try ws.openDocument("file:///tmp/my%20dir/a.zig", 1, "const a = 1;\n");
        const id2 = try ws.openDocument("file:///tmp/my dir/a.zig", 2, "const a = 2;\n");
        try std.testing.expectEqual(id1, id2);
        const applied = try ws.applyChanges("file:///tmp/my dir/a.zig", 3, &.{.{ .text = "const a = 3;\n" }});
        try std.testing.expectEqual(@as(?DocId, id1), applied);
        try std.testing.expectEqualStrings("const a = 3;\n", ws.getDoc(id1).source);
    }

    // 6. `DocumentIndex.imports` deduplication & touching scopes stay `scopes_strictly_nested`.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const src =
            \\const std = @import("std");
            \\pub fn f(ok: bool) void {
            \\    if (ok) {} else {}
            \\}
        ;
        const id = try ws.openDocument("file:///tmp/r2_idx.zig", 1, src);
        const idx = try ws.ensureIndex(id);
        try std.testing.expectEqual(@as(usize, 1), idx.imports.len);
        try std.testing.expect(idx.scopes_strictly_nested);
    }
}

test "R7: Differential fuzz test for LineIndex.applyEdit == build and findScopeAt == findScopeAtLinear" {
    const FuzzCtx = struct {
        fn testOne(_: @This(), smith: *std.testing.Smith) anyerror!void {
            var buf: [512]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            const alloc = std.testing.allocator;
            if (input.len == 0) return;

            // Split arbitrary fuzz bytes into initial doc, edit range, and replacement text.
            const split = input.len / 2;
            const initial = input[0..split];
            const replacement = input[split..];

            var ws = Workspace.init(alloc, null);
            defer ws.deinit();
            const id = try ws.openDocument("file:///tmp/r7_diff_fuzz.zig", 1, initial);
            const before_doc = ws.getDoc(id);
            const edit_start_byte: u32 = @intCast(if (initial.len > 0) input[0] % initial.len else 0);
            const edit_end_byte: u32 = @intCast(if (initial.len > 0) @max(edit_start_byte, input[input.len - 1] % (initial.len + 1)) else 0);
            const start_pos = before_doc.line_index.byteOffsetToPosition(before_doc.source, edit_start_byte);
            const end_pos = before_doc.line_index.byteOffsetToPosition(before_doc.source, edit_end_byte);

            _ = try ws.applyChanges("file:///tmp/r7_diff_fuzz.zig", 2, &.{.{
                .range = .{ .start = start_pos, .end = end_pos },
                .text = replacement,
            }});

            const after_doc = ws.getDoc(id);
            var fresh = try LineIndex.build(alloc, after_doc.source);
            defer fresh.deinit(alloc);
            try std.testing.expectEqualSlices(u32, fresh.line_starts, after_doc.line_index.line_starts);

            // Differential check: O(depth * log(branch)) `findScopeAt` MUST match `findScopeAtLinear` at sampled offsets.
            const idx = try ws.ensureIndex(id);
            const step = @max(@as(usize, 1), after_doc.source.len / 32);
            var off: usize = 0;
            while (off <= after_doc.source.len) : (off += step) {
                const o32: u32 = @intCast(off);
                try std.testing.expectEqual(
                    store_mod.findScopeAtLinear(idx, o32),
                    findScopeAt(idx, o32),
                );
            }
        }
    };
    try std.testing.fuzz(FuzzCtx{}, FuzzCtx.testOne, .{
        .corpus = &.{
            "const a = 1;\nconst b = 2;\nfn f() void { if (true) {} else {} }\n",
            "line1\r\nline2🚀\r\nline3\nconst x = 1;",
        },
    });
}

test "Batch 1-3 Workspace & Sema: orphan AST local recovery, 4-deep ModifiedType, sub-slice, fn-ptr fields, destructuring, @backingInt, expected types, and tombstone cleanup" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Orphan local & parameter recovery inside incomplete function with unclosed call `foo(local_u.`
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const incomplete_src =
            \\pub const User = struct {
            \\    id: u64,
            \\    name: []const u8,
            \\};
            \\pub fn helper(x: anytype) void { _ = x; }
            \\pub fn editMe(param_u: User) void {
            \\    const local_u = param_u;
            \\    helper(local_u.
        ;
        const doc_id = try ws.openDocument("file:///tmp/orphan_rec.zig", 1, incomplete_src);
        const tree = try ws.ensureAst(doc_id);
        try std.testing.expect(tree.errors.len > 0);
        const idx = try ws.ensureIndex(doc_id);

        const dot_off: u32 = @intCast(std.mem.findLast(u8, incomplete_src, ".").?);
        const dot_tok = findTokenAtOffset(tree, dot_off).?;
        const scope = findScopeAt(idx, dot_off);
        const target = (try ws.resolveDotChainBeforeToken(doc_id, scope, dot_tok)).?;
        const user_decl_idx = lookupMember(idx, target.scope, "name").?;
        try std.testing.expectEqualStrings("name", idx.decls[@backingInt(user_decl_idx)].name);
    }

    // 2. 4-deep ModifiedType, layout accuracy, sub-slice vs index, destructuring, tuple struct, @backingInt, packed union(T)
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const src =
            \\pub const User = extern struct { id: u64, flags: u32 };
            \\pub const SmallTag = enum { zero, one, two };
            \\pub const Tagged = union(SmallTag) { zero: void, one: u32, two: u64 };
            \\pub const PackedReg = packed union(u16) { raw: u16, bits: packed struct(u16) { lo: u8, hi: u8 } };
            \\pub const PairTuple = struct { User, u32 };
            \\
            \\pub fn GenericOpt(comptime T: type) ?T { return null; }
            \\pub fn GenericErr(comptime T: type) error{Boom}!T { return error.Boom; }
            \\
            \\pub fn probe(
            \\    c_ptr: [*c]User,
            \\    arr: [4]u64,
            \\    opt_ptr: ?*User,
            \\    users: []const User,
            \\    pair: PairTuple,
            \\) void {
            \\    const sub = users[1..3];
            \\    const elem = users[1..3][0];
            \\    const first_u, const second_n = pair;
            \\    const opt_n = GenericOpt(u32);
            \\    const err_n = GenericErr(u32);
            \\    const addr_n = &second_n;
            \\    const backing_e: @backingInt(SmallTag) = 0;
            \\    const backing_u: @backingInt(Tagged) = 1;
            \\    var reg: PackedReg = undefined;
            \\    for (users) |*u_ptr| {
            \\        _ = u_ptr.id;
            \\    }
            \\    _ = .{ c_ptr, arr, opt_ptr, sub, elem, first_u, addr_n, opt_n, err_n, backing_e, backing_u, reg };
            \\}
        ;
        const doc_id = try ws.openDocument("file:///tmp/mod4_sema.zig", 1, src);
        const idx = try ws.ensureIndex(doc_id);

        const findDecl = struct {
            fn call(d_idx: *const DocumentIndex, name: []const u8) DeclIndex {
                for (d_idx.decls, 0..) |d, i| {
                    if (std.mem.eql(u8, d.name, name)) return @fromBackingInt(@as(u32, @intCast(i)));
                }
                unreachable;
            }
        }.call;

        // `[*c]User` auto-dereferences to `User` container target
        const c_ptr_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "c_ptr"));
        try std.testing.expect(c_ptr_ty.containerTarget() != null);
        try std.testing.expectEqualStrings("[*c]User", c_ptr_ty.formatBrief(arena).?);

        // `[4]u64` layout has size 32, align 8 (NOT 16-byte slice!)
        const arr_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "arr"));
        const arr_layout = (try ws.computeTypeLayout(arr_ty)).?;
        try std.testing.expectEqual(@as(u64, 32), arr_layout.size);
        try std.testing.expectEqual(@as(u64, 8), arr_layout.alignment);

        // `?*User` honors null-pointer optimization (size 8, not 16)
        const opt_ptr_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "opt_ptr"));
        const opt_ptr_layout = (try ws.computeTypeLayout(opt_ptr_ty)).?;
        try std.testing.expectEqual(@as(u64, 8), opt_ptr_layout.size);

        // `packed union(u16)` honors explicit u16 backing integer layout (size 2, align 2)
        const reg_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "reg"));
        const reg_layout = (try ws.computeTypeLayout(reg_ty)).?;
        try std.testing.expectEqual(@as(u64, 2), reg_layout.size);
        try std.testing.expectEqual(@as(u64, 2), reg_layout.alignment);

        // `users[1..3]` stays a const slice `[]const User`, while `users[1..3][0]` is `User`
        const sub_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "sub"));
        try std.testing.expectEqualStrings("[]const User", sub_ty.formatBrief(arena).?);
        const elem_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "elem"));
        try std.testing.expectEqualStrings("User", elem_ty.formatBrief(arena).?);

        // Zig 0.17 destructuring `const first_u, const second_n = pair;` on tuple struct
        const first_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "first_u"));
        try std.testing.expectEqualStrings("User", first_ty.formatBrief(arena).?);
        const second_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "second_n"));
        try std.testing.expectEqualStrings("u32", second_ty.formatBrief(arena).?);

        // Generic `?u32`, `!u32`, `&u32` (`*u32`), and `|*u_ptr|` (`*const User` / `*User`)
        const opt_n_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "opt_n"));
        try std.testing.expectEqualStrings("?u32", opt_n_ty.formatBrief(arena).?);
        const err_n_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "err_n"));
        try std.testing.expectEqualStrings("!u32", err_n_ty.formatBrief(arena).?);
        const addr_n_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "addr_n"));
        try std.testing.expectEqualStrings("*u32", addr_n_ty.formatBrief(arena).?);
        const u_ptr_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "u_ptr"));
        const u_ptr_str = u_ptr_ty.formatBrief(arena).?;
        try std.testing.expect(std.mem.eql(u8, u_ptr_str, "*const User") or std.mem.eql(u8, u_ptr_str, "*User"));

        // `@backingInt` minimal unsigned width (`u2` for 3-variant enum & tagged union)
        const be_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "backing_e"));
        try std.testing.expectEqualStrings("u2", be_ty.formatBrief(arena).?);
        const bu_ty = try ws.resolveDeclType(doc_id, findDecl(idx, "backing_u"));
        try std.testing.expectEqualStrings("u2", bu_ty.formatBrief(arena).?);
    }

    // 3. Struct function-pointer field call (`vtable.alloc(ctx, 16)`) vs method call & generic TypeEnv signatureHelp
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const src =
            \\pub const User = struct { id: u64 };
            \\pub const VTable = struct {
            \\    alloc: *const fn (ctx: *anyopaque, n: usize) ?[*]u8,
            \\};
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
        const doc_id = try ws.openDocument("file:///tmp/fnptr_sig.zig", 1, src);
        _ = try ws.ensureIndex(doc_id);

        // `vt.alloc(p, |64)` is a field function-pointer call (`is_method_call == false`, active_arg == 1)
        const fp_off: u32 = @intCast(std.mem.find(u8, src, "64);").?);
        const fp_cs = (try ws.resolveCallSiteAt(doc_id, fp_off)).?;
        try std.testing.expect(!fp_cs.is_method_call);
        try std.testing.expectEqual(@as(u32, 1), fp_cs.active_arg);

        // `b.push(|u)` is a true container method call (`is_method_call == true`, active_arg == 0)
        // and its parameter type substitutes `T -> User` from `Box(User)`'s TypeEnv!
        const m_off: u32 = @intCast(std.mem.find(u8, src, "u);").?);
        const m_cs = (try ws.resolveCallSiteAt(doc_id, m_off)).?;
        try std.testing.expect(m_cs.is_method_call);
        try std.testing.expectEqual(@as(u32, 0), m_cs.active_arg);
        const sig_info = (try ws.getFnSignatureInfo(arena, m_cs.callee, m_cs.is_method_call)).?;
        try std.testing.expectEqual(@as(usize, 2), sig_info.params.len);
        try std.testing.expectEqualStrings("item", sig_info.params[1].name.?);
        try std.testing.expectEqualStrings("User", sig_info.params[1].type_text);
    }

    // 4. Contextual expected enum target across `orelse`, `catch`, `break :blk`, and `@fromBackingInt`
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const src =
            \\pub const Mode = enum(u8) { fast, safe };
            \\pub fn check(opt_m: ?Mode, err_m: error{Bad}!Mode) Mode {
            \\    const m1 = opt_m orelse .fast;
            \\    const m2 = err_m catch |err| blk: {
            \\        _ = err;
            \\        break :blk .safe;
            \\    };
            \\    const m3: Mode = @fromBackingInt(0);
            \\    _ = .{ m1, m2 };
            \\    return m3;
            \\}
        ;
        const doc_id = try ws.openDocument("file:///tmp/expected_enum.zig", 1, src);
        const idx = try ws.ensureIndex(doc_id);

        const orelse_dot: u32 = @intCast(std.mem.find(u8, src, ".fast").?);
        const t1 = (try ws.resolveExpectedEnumTarget(doc_id, orelse_dot)).?;
        try std.testing.expect(lookupMember(idx, t1.scope, "fast") != null);

        const break_dot: u32 = @intCast(std.mem.find(u8, src, ".safe").?);
        const t2 = (try ws.resolveExpectedEnumTarget(doc_id, break_dot)).?;
        try std.testing.expectEqual(t1.scope, t2.scope);

        var find_m3: ?DeclIndex = null;
        for (idx.decls, 0..) |d, i| {
            if (std.mem.eql(u8, d.name, "m3")) find_m3 = @fromBackingInt(@as(u32, @intCast(i)));
        }
        const m3_ty = try ws.resolveDeclType(doc_id, find_m3.?);
        try std.testing.expectEqualStrings("Mode", m3_ty.formatBrief(arena).?);
    }

    // 5. `evictDocument` via `handleWatchedFileChange(.deleted)` cleans `uri_to_id` without dangling tombstones,
    // and `resolve_exhausted` guard does not corrupt caches.
    {
        var ws = Workspace.init(gpa, null);
        defer ws.deinit();
        const id = try ws.openDocument("file:///tmp/tomb_clean.zig", 1, "pub const x = 1;\n");
        _ = id;
        ws.closeDocument("file:///tmp/tomb_clean.zig");
        try ws.handleWatchedFileChange("/tmp/tomb_clean.zig", .deleted);
        try std.testing.expect(ws.findByUri("file:///tmp/tomb_clean.zig") == null);
        try std.testing.expect(ws.findByPath("/tmp/tomb_clean.zig") == null);
    }
}

test "Error-capture type resolution: named, merged alias, inline, generic, if/while else, and fallbacks" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    const src =
        \\pub const DelimiterError = error{ ReadFailed, StreamTooLong, EndOfStream };
        \\pub const ParseError = error{ InvalidSyntax, Overflow };
        \\pub const CombinedError = DelimiterError || ParseError;
        \\pub const ReadResult = DelimiterError![]u8;
        \\pub const Reader = struct {
        \\    pub fn takeDelimiter(self: *Reader) DelimiterError![]u8 {
        \\        _ = self;
        \\        return error.EndOfStream;
        \\    }
        \\    pub fn takeInline(self: *Reader) error{ ReadFailed, StreamTooLong }!?[]u8 {
        \\        _ = self;
        \\        return error.ReadFailed;
        \\    }
        \\    pub fn nextItem(self: *Reader) DelimiterError!?u8 {
        \\        _ = self;
        \\        return null;
        \\    }
        \\};
        \\pub fn readAlias() ReadResult { return error.EndOfStream; }
        \\pub fn readCombined() CombinedError!void { return error.Overflow; }
        \\pub fn readInlineMerge() (DelimiterError || ParseError)!void { return error.Overflow; }
        \\pub fn readInferred() !void { return error.Boom; }
        \\pub fn readGeneric(comptime E: type) E!u8 { return 0; }
        \\pub fn demo(r: *Reader, param_eu: DelimiterError!u8, any_eu: anyerror!u8) void {
        \\    const line = r.takeDelimiter() catch |err_named| {
        \\        _ = err_named;
        \\        return;
        \\    };
        \\    _ = line;
        \\    if (r.takeDelimiter()) |_| {} else |err_if| {
        \\        _ = err_if;
        \\    }
        \\    while (r.nextItem()) |_| {} else |err_while| {
        \\        _ = err_while;
        \\    }
        \\    const local_res = r.takeDelimiter();
        \\    _ = local_res catch |err_local| { _ = err_local; };
        \\    _ = param_eu catch |err_param| { _ = err_param; };
        \\    _ = readAlias() catch |err_alias| { _ = err_alias; };
        \\    _ = readCombined() catch |err_combined| switch (err_combined) {
        \\        error.EndOfStream => {},
        \\        error.Overflow => {},
        \\        else => {},
        \\    };
        \\    _ = readInlineMerge() catch |err_inline_merge| { _ = err_inline_merge; };
        \\    _ = r.takeInline() catch |err_inline| { _ = err_inline; };
        \\    _ = readInferred() catch |err_inferred| { _ = err_inferred; };
        \\    _ = any_eu catch |err_any| { _ = err_any; };
        \\    _ = readGeneric(DelimiterError) catch |err_generic| { _ = err_generic; };
        \\    const inline_var: error{ A, B } = error.A;
        \\    _ = inline_var;
        \\}
    ;

    const id = try ws.openDocument("file:///tmp/err_cap_types.zig", 1, src);
    const idx = try ws.ensureIndex(id);

    const resolveCapture = struct {
        fn get(w: *Workspace, doc_id: DocId, source: []const u8, needle: []const u8) !ResolvedType {
            const off: u32 = @intCast(std.mem.find(u8, source, needle).?);
            const sym = (try w.resolveSymbolAt(doc_id, off)).?;
            return try w.resolveDeclType(sym.decl.doc_id, sym.decl.decl_index);
        }
    }.get;

    // 1. Named error set via method call (`catch`, `if ... else`, `while ... else`), local var, param, alias, generic.
    const named_ty = try resolveCapture(&ws, id, src, "err_named;");
    try std.testing.expect(named_ty == .container);
    try std.testing.expectEqualStrings("DelimiterError", named_ty.formatBrief(arena).?);
    const named_target = (try ws.resolveTypeTarget(named_ty)).?;
    try std.testing.expectEqualStrings("DelimiterError", idx.decls[@backingInt(named_target.decl.decl_index)].name);

    try std.testing.expectEqualStrings("DelimiterError", (try resolveCapture(&ws, id, src, "err_if;")).formatBrief(arena).?);
    try std.testing.expectEqualStrings("DelimiterError", (try resolveCapture(&ws, id, src, "err_while;")).formatBrief(arena).?);
    try std.testing.expectEqualStrings("DelimiterError", (try resolveCapture(&ws, id, src, "err_local;")).formatBrief(arena).?);
    try std.testing.expectEqualStrings("DelimiterError", (try resolveCapture(&ws, id, src, "err_param;")).formatBrief(arena).?);
    try std.testing.expectEqualStrings("DelimiterError", (try resolveCapture(&ws, id, src, "err_alias;")).formatBrief(arena).?);
    try std.testing.expectEqualStrings("DelimiterError", (try resolveCapture(&ws, id, src, "err_generic;")).formatBrief(arena).?);

    // 2. Named merged error set alias: displays alias name AND keeps full merged `switch (err)` resolution.
    const combined_ty = try resolveCapture(&ws, id, src, "err_combined)");
    try std.testing.expect(combined_ty == .primitive);
    try std.testing.expectEqualStrings("CombinedError", combined_ty.primitive);
    const sw_off: u32 = @intCast(std.mem.find(u8, src, "error.Overflow =>").?);
    const sw_ctx = (try ws.resolveSwitchContext(id, sw_off)).?;
    try std.testing.expect(sw_ctx.target == .error_set);
    try std.testing.expect(sw_ctx.target.error_set.contains("ReadFailed"));
    try std.testing.expect(sw_ctx.target.error_set.contains("InvalidSyntax"));

    // 3. Inline merged and inline anonymous error sets (never `"container"`).
    try std.testing.expectEqualStrings("DelimiterError || ParseError", (try resolveCapture(&ws, id, src, "err_inline_merge;")).formatBrief(arena).?);
    try std.testing.expectEqualStrings("error{ ReadFailed, StreamTooLong }", (try resolveCapture(&ws, id, src, "err_inline;")).formatBrief(arena).?);
    try std.testing.expectEqualStrings("error{ A, B }", (try resolveCapture(&ws, id, src, "inline_var;")).formatBrief(arena).?);

    // 4. Inferred `!T` and explicit `anyerror!T` fall back cleanly to `anyerror`.
    try std.testing.expectEqualStrings("anyerror", (try resolveCapture(&ws, id, src, "err_inferred;")).formatBrief(arena).?);
    try std.testing.expectEqualStrings("anyerror", (try resolveCapture(&ws, id, src, "err_any;")).formatBrief(arena).?);

    // 5. `CombinedError = DelimiterError || ParseError` is recognized as a type/namespace alias.
    const comb_decl = lookupMember(idx, .root, "CombinedError").?;
    try std.testing.expect(try ws.isDeclTypeOrNamespace(id, comb_decl));
}

test "Lookup skips decltest `test Foo {}` in both linear and hash-indexed scopes" {
    const gpa = std.testing.allocator;
    var ws = Workspace.init(gpa, null);
    defer ws.deinit();

    // 1. Small scope (linear scan, `decls_len <= 16`): `test Widget {}` precedes `pub const Widget`.
    const small_src =
        \\test Widget {
        \\    var w: Widget = .{};
        \\    w.run();
        \\}
        \\pub const Widget = struct {
        \\    pub fn run(self: *Widget) void { _ = self; }
        \\};
    ;
    const small_id = try ws.openDocument("file:///tmp/decltest_small.zig", 1, small_src);
    const small_idx = try ws.ensureIndex(small_id);
    const small_w = lookupMember(small_idx, .root, "Widget").?;
    try std.testing.expectEqual(DeclKind.type_struct, small_idx.decls[@backingInt(small_w)].kind);
    const small_run_off: u32 = @intCast(std.mem.find(u8, small_src, "w.run()").? + 2);
    const small_run_sym = (try ws.resolveSymbolAt(small_id, small_run_off)).?;
    try std.testing.expectEqualStrings("run", small_idx.decls[@backingInt(small_run_sym.decl.decl_index)].name);

    // 2. Large scope (hash table, `decls_len > 16`, mirroring `std/json.zig`'s `test Stringify` + `pub const Stringify`).
    const big_src =
        \\test Stringify {
        \\    var jw: Stringify = .{};
        \\    jw.beginObject();
        \\}
        \\pub const d01 = 1; pub const d02 = 2; pub const d03 = 3; pub const d04 = 4;
        \\pub const d05 = 5; pub const d06 = 6; pub const d07 = 7; pub const d08 = 8;
        \\pub const d09 = 9; pub const d10 = 10; pub const d11 = 11; pub const d12 = 12;
        \\pub const d13 = 13; pub const d14 = 14; pub const d15 = 15; pub const d16 = 16;
        \\pub const d17 = 17;
        \\pub const Stringify = struct {
        \\    pub fn beginObject(self: *Stringify) void { _ = self; }
        \\};
        \\pub fn use() void {
        \\    var jw: Stringify = .{};
        \\    jw.beginObject();
        \\}
    ;
    const big_id = try ws.openDocument("file:///tmp/decltest_big.zig", 1, big_src);
    const big_idx = try ws.ensureIndex(big_id);
    try std.testing.expect(big_idx.scopes[0].hash_mask != 0);
    const big_s = lookupMember(big_idx, .root, "Stringify").?;
    try std.testing.expectEqual(DeclKind.type_struct, big_idx.decls[@backingInt(big_s)].kind);

    const use_begin_off: u32 = @intCast(std.mem.findLast(u8, big_src, "jw.beginObject()").? + 3);
    const use_begin_sym = (try ws.resolveSymbolAt(big_id, use_begin_off)).?;
    try std.testing.expectEqualStrings("beginObject", big_idx.decls[@backingInt(use_begin_sym.decl.decl_index)].name);
}
