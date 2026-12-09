//! Deep module: LSP Session State Machine & Request Dispatcher.
//!
//! Coordinates `Transport`, `Workspace`, `BuildHost`, and `Features`.
//! Decoupled from OS stdio so full LSP protocol sessions can run in-memory.

const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Transport = @import("Transport.zig");
const Workspace = @import("Workspace.zig");
const BuildHost = @import("BuildHost.zig");
const Features = @import("Features.zig");

const Server = @This();

pub const Options = struct {
    zig_exe: ?[]const u8 = null,
    std_dir: ?[]const u8 = null,
    enable_bsp_on_save: bool = true,
};

/// Lean 8-knob runtime configuration (zero-config defaults, ZLS-compatible names).
/// Populated via `initialize.params.initializationOptions` and `workspace/didChangeConfiguration`.
pub const Config = struct {
    zig_exe_path: ?[]u8 = null,
    enable_bsp_on_save: bool = true,
    build_on_save_step: ?[]u8 = null,
    build_on_save_args: [][]u8 = &.{},
    enable_snippets: bool = true,
    inlay_hints_show_variable_type_hints: bool = true,
    inlay_hints_show_parameter_name: bool = true,
    inlay_hints_show_capture_types: bool = true,

    pub fn deinit(self: *Config, gpa: Allocator) void {
        if (self.zig_exe_path) |p| gpa.free(p);
        if (self.build_on_save_step) |s| gpa.free(s);
        for (self.build_on_save_args) |a| gpa.free(a);
        if (self.build_on_save_args.len > 0) gpa.free(self.build_on_save_args);
        self.* = .{};
    }

    pub fn stepName(self: *const Config) []const u8 {
        return self.build_on_save_step orelse "check";
    }
};

const max_bsp_sessions: usize = 4;

const BspSlot = struct {
    root_dir: []u8,
    session: BuildHost.PersistentSession,
    last_used: u64,
};

const RootCompilerDiags = struct {
    root_dir: []u8,
    diags: []BuildHost.CompilerDiagnostic,
};

gpa: Allocator,
io: ?Io,
transport: Transport,
workspace: Workspace,
options: Options,
config: Config = .{},

zig_exe: ?[]u8 = null,
lib_dir: ?[]u8 = null,
global_cache_dir: ?[]u8 = null,
initialize_received: bool = false,
initialized: bool = false,
shutdown_requested: bool = false,
should_exit: bool = false,
client_snippet_support: bool = false,
bsp_gen: u64 = 0,

cancelled_requests: std.ArrayList(Transport.RequestId) = .empty,
bsp_sessions: std.ArrayList(BspSlot) = .empty,
bsp_use_clock: u64 = 0,
compiler_diags_by_root: std.ArrayList(RootCompilerDiags) = .empty,

pub fn init(
    gpa: Allocator,
    io: ?Io,
    in: *Io.Reader,
    out: *Io.Writer,
    options: Options,
) !Server {
    var ws = Workspace.init(gpa, io);
    errdefer ws.deinit();

    var zig_exe_owned: ?[]u8 = null;
    errdefer if (zig_exe_owned) |p| gpa.free(p);
    var lib_dir_owned: ?[]u8 = null;
    errdefer if (lib_dir_owned) |p| gpa.free(p);
    var global_cache_owned: ?[]u8 = null;
    errdefer if (global_cache_owned) |p| gpa.free(p);

    if (options.zig_exe) |p| {
        zig_exe_owned = try gpa.dupe(u8, p);
    }
    if (options.std_dir) |sd| {
        try ws.setStdDir(sd);
    } else if (io) |live_io| {
        if (BuildHost.discoverZigEnv(gpa, live_io, options.zig_exe)) |env_val| {
            var env = env_val;
            defer env.deinit(gpa);
            try ws.setStdDir(env.std_dir);
            if (zig_exe_owned == null) {
                zig_exe_owned = try gpa.dupe(u8, env.zig_exe);
            }
            if (env.lib_dir.len > 0) {
                lib_dir_owned = try gpa.dupe(u8, env.lib_dir);
            }
            if (env.global_cache_dir.len > 0) {
                global_cache_owned = try gpa.dupe(u8, env.global_cache_dir);
            }
        } else |_| {}
    }

    return .{
        .gpa = gpa,
        .io = io,
        .transport = Transport.init(gpa, in, out),
        .workspace = ws,
        .options = options,
        .config = .{ .enable_bsp_on_save = options.enable_bsp_on_save },
        .zig_exe = zig_exe_owned,
        .lib_dir = lib_dir_owned,
        .global_cache_dir = global_cache_owned,
    };
}

pub fn deinit(self: *Server) void {
    self.clearBspSessions();
    self.bsp_sessions.deinit(self.gpa);
    for (self.cancelled_requests.items) |cid| cid.deinit(self.gpa);
    self.cancelled_requests.deinit(self.gpa);
    self.clearAllCompilerDiags();
    self.compiler_diags_by_root.deinit(self.gpa);
    self.config.deinit(self.gpa);
    if (self.zig_exe) |p| self.gpa.free(p);
    if (self.lib_dir) |p| self.gpa.free(p);
    if (self.global_cache_dir) |p| self.gpa.free(p);
    self.workspace.deinit();
    self.transport.deinit();
}

fn clearBspSessions(self: *Server) void {
    for (self.bsp_sessions.items) |*slot| {
        slot.session.deinit();
        self.gpa.free(slot.root_dir);
    }
    self.bsp_sessions.clearRetainingCapacity();
}

fn featureOptions(self: *const Server) Features.FeatureOptions {
    return .{
        .enable_snippets = self.config.enable_snippets and self.client_snippet_support,
        .inlay_hints_show_variable_type_hints = self.config.inlay_hints_show_variable_type_hints,
        .inlay_hints_show_parameter_name = self.config.inlay_hints_show_parameter_name,
        .inlay_hints_show_capture_types = self.config.inlay_hints_show_capture_types,
    };
}

fn effectiveZigExe(self: *const Server) []const u8 {
    return self.config.zig_exe_path orelse self.zig_exe orelse "zig";
}

/// Returns LSP-compliant process exit code: 0 if `shutdown` was received before `exit`, 1 otherwise.
pub fn exitCode(self: *const Server) u8 {
    return if (self.shutdown_requested) 0 else 1;
}

fn recordCancelRequest(self: *Server, id: Transport.RequestId) !void {
    for (self.cancelled_requests.items) |existing| {
        if (existing.eql(id)) return;
    }
    // Bound cancellation table so a misbehaving client cannot grow memory unboundedly.
    if (self.cancelled_requests.items.len >= 256) {
        const oldest = self.cancelled_requests.orderedRemove(0);
        oldest.deinit(self.gpa);
    }
    try self.cancelled_requests.append(self.gpa, try id.dupe(self.gpa));
}

fn consumeCancellation(self: *Server, id: Transport.RequestId) bool {
    for (self.cancelled_requests.items, 0..) |existing, i| {
        if (existing.eql(id)) {
            const removed = self.cancelled_requests.swapRemove(i);
            removed.deinit(self.gpa);
            return true;
        }
    }
    return false;
}

fn freeCompilerDiagSlice(gpa: Allocator, diags: []BuildHost.CompilerDiagnostic) void {
    for (diags) |*d| d.deinit(gpa);
    if (diags.len > 0) gpa.free(diags);
}

fn clearAllCompilerDiags(self: *Server) void {
    for (self.compiler_diags_by_root.items) |*entry| {
        freeCompilerDiagSlice(self.gpa, entry.diags);
        self.gpa.free(entry.root_dir);
    }
    self.compiler_diags_by_root.clearRetainingCapacity();
    self.bsp_gen += 1;
}

/// Replaces compiler diagnostics for `root_dir` only, preserving diagnostics from
/// other subprojects in a monorepo. Takes ownership of `new_diags`.
fn replaceCompilerDiagsForRoot(
    self: *Server,
    root_dir: []const u8,
    new_diags: []BuildHost.CompilerDiagnostic,
) void {
    for (self.compiler_diags_by_root.items) |*entry| {
        if (std.mem.eql(u8, entry.root_dir, root_dir)) {
            freeCompilerDiagSlice(self.gpa, entry.diags);
            entry.diags = new_diags;
            self.bsp_gen += 1;
            return;
        }
    }
    if (new_diags.len == 0) {
        self.bsp_gen += 1;
        return;
    }
    const root_dup = self.gpa.dupe(u8, root_dir) catch {
        freeCompilerDiagSlice(self.gpa, new_diags);
        return;
    };
    self.compiler_diags_by_root.append(self.gpa, .{
        .root_dir = root_dup,
        .diags = new_diags,
    }) catch {
        self.gpa.free(root_dup);
        freeCompilerDiagSlice(self.gpa, new_diags);
        return;
    };
    self.bsp_gen += 1;
}

fn compilerDiagsCountForRoot(self: *const Server, root_dir: []const u8) usize {
    for (self.compiler_diags_by_root.items) |entry| {
        if (std.mem.eql(u8, entry.root_dir, root_dir)) return entry.diags.len;
    }
    return 0;
}

fn allCompilerDiagsSlice(self: *const Server, arena: Allocator) Allocator.Error![]const BuildHost.CompilerDiagnostic {
    const roots = self.compiler_diags_by_root.items;
    if (roots.len == 0) return &.{};
    if (roots.len == 1) return roots[0].diags;

    var total: usize = 0;
    for (roots) |entry| total += entry.diags.len;
    if (total == 0) return &.{};

    const flat = try arena.alloc(BuildHost.CompilerDiagnostic, total);
    var offset: usize = 0;
    for (roots) |entry| {
        if (entry.diags.len == 0) continue;
        @memcpy(flat[offset .. offset + entry.diags.len], entry.diags);
        offset += entry.diags.len;
    }
    return flat;
}

/// Runs the blocking LSP read-dispatch-respond loop until `exit` or EOF.
pub fn run(self: *Server) !void {
    while (!self.should_exit) {
        const raw = (try self.transport.readRawMessage(self.gpa)) orelse break;
        defer self.gpa.free(raw);

        var req_arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer req_arena_state.deinit();
        const arena = req_arena_state.allocator();

        const parsed = std.json.parseFromSlice(std.json.Value, arena, raw, .{}) catch {
            try self.transport.writeError(null, .parse_error, "Invalid JSON");
            continue;
        };
        if (parsed.value != .object) {
            try self.transport.writeError(null, .invalid_request, "Message must be a JSON object");
            continue;
        }
        try self.dispatch(arena, parsed.value.object);
    }
}

fn dispatch(self: *Server, arena: Allocator, obj: std.json.ObjectMap) !void {
    const method_val = obj.get("method") orelse return; // ignore client responses
    if (method_val != .string) return;
    const method = method_val.string;

    const req_id: ?Transport.RequestId = if (obj.get("id")) |id_v| Transport.RequestId.fromJson(id_v) else null;
    const params = obj.get("params");

    if (std.mem.eql(u8, method, "exit")) {
        self.should_exit = true;
        return;
    }

    if (std.mem.eql(u8, method, "$/cancelRequest")) {
        if (params) |p| {
            if (p == .object) {
                if (p.object.get("id")) |cid_v| {
                    if (Transport.RequestId.fromJson(cid_v)) |cid| {
                        try self.recordCancelRequest(cid);
                    }
                }
            }
        }
        return;
    }

    if (std.mem.eql(u8, method, "$/setTrace")) {
        return;
    }

    if (std.mem.eql(u8, method, "initialize")) {
        if (self.shutdown_requested) {
            if (req_id) |id| try self.transport.writeError(id, .invalid_request, "Server is shutting down");
            return;
        }
        self.initialize_received = true;
        try self.handleInitialize(arena, req_id, params);
        return;
    }

    if (!self.initialize_received) {
        if (req_id) |id| {
            try self.transport.writeError(id, .server_not_initialized, "Server has not been initialized");
        }
        return;
    }

    if (std.mem.eql(u8, method, "shutdown")) {
        self.shutdown_requested = true;
        if (req_id) |id| try self.transport.writeResponse(id, null);
        return;
    }

    if (self.shutdown_requested) {
        if (req_id) |id| {
            try self.transport.writeError(id, .invalid_request, "Server is shutting down");
        }
        return;
    }

    if (std.mem.eql(u8, method, "initialized")) {
        self.initialized = true;
        if (self.io) |live_io| {
            // Load `@import("builtin")` source once from Zig 0.17 toolchain.
            if (BuildHost.fetchBuiltinSource(self.gpa, live_io, self.effectiveZigExe())) |builtin_src| {
                defer self.gpa.free(builtin_src);
                _ = self.workspace.setModuleSource("builtin", "/<zls-virtual>/builtin.zig", builtin_src) catch {};
            } else |_| {}
        }
        self.refreshBuildGraph(false, null);
        if (self.io != null) {
            if (self.workspace.root_path) |root| {
                _ = self.workspace.indexWorkspaceDir(root, 512) catch {};
            }
        }
        return;
    }

    // Notifications
    if (std.mem.eql(u8, method, "textDocument/didOpen")) {
        try self.handleDidOpen(arena, params);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/didChange")) {
        try self.handleDidChange(arena, params);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/didSave")) {
        try self.handleDidSave(arena, params);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/didClose")) {
        if (extractUriFromTextDocParam(params)) |uri| {
            self.workspace.closeDocument(uri);
        }
        return;
    }
    if (std.mem.eql(u8, method, "workspace/didChangeConfiguration")) {
        try self.handleDidChangeConfiguration(params);
        return;
    }
    if (std.mem.eql(u8, method, "workspace/didChangeWatchedFiles")) {
        try self.handleDidChangeWatchedFiles(arena, params);
        return;
    }

    // Requests requiring an id
    const id = req_id orelse return;
    if (self.consumeCancellation(id)) {
        try self.transport.writeError(id, .request_cancelled, "Request cancelled");
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/hover")) {
        const loc = extractTextDocPosition(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument/position");
            return;
        };
        const doc_id = self.workspace.findByUri(loc.uri) orelse {
            try self.transport.writeResponse(id, null);
            return;
        };
        const res = try Features.hover(arena, &self.workspace, doc_id, loc.pos);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/definition") or std.mem.eql(u8, method, "textDocument/declaration")) {
        const loc = extractTextDocPosition(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument/position");
            return;
        };
        const doc_id = self.workspace.findByUri(loc.uri) orelse {
            try self.transport.writeResponse(id, null);
            return;
        };
        const res = try Features.definition(arena, &self.workspace, doc_id, loc.pos);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/typeDefinition")) {
        const loc = extractTextDocPosition(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument/position");
            return;
        };
        const doc_id = self.workspace.findByUri(loc.uri) orelse {
            try self.transport.writeResponse(id, null);
            return;
        };
        const res = try Features.typeDefinition(arena, &self.workspace, doc_id, loc.pos);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/completion")) {
        const loc = extractTextDocPosition(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument/position");
            return;
        };
        const doc_id = self.workspace.findByUri(loc.uri) orelse {
            try self.transport.writeResponse(id, Transport.CompletionList{ .items = &.{} });
            return;
        };
        const res = try Features.completionWithOptions(arena, &self.workspace, doc_id, loc.pos, self.featureOptions());
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "completionItem/resolve")) {
        try self.handleCompletionItemResolve(arena, id, params);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/diagnostic")) {
        try self.handleDocumentDiagnostic(arena, id, params);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/signatureHelp")) {
        const loc = extractTextDocPosition(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument/position");
            return;
        };
        const doc_id = self.workspace.findByUri(loc.uri) orelse {
            try self.transport.writeResponse(id, null);
            return;
        };
        const res = try Features.signatureHelp(arena, &self.workspace, doc_id, loc.pos);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/inlayHint")) {
        const uri = extractUriFromTextDocParam(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument.uri");
            return;
        };
        const range = extractRangeParam(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing range");
            return;
        };
        const doc_id = self.workspace.findByUri(uri) orelse {
            try self.transport.writeResponse(id, &[_]Transport.InlayHint{});
            return;
        };
        const res = try Features.inlayHintWithOptions(arena, &self.workspace, doc_id, range, self.featureOptions());
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/documentHighlight")) {
        const loc = extractTextDocPosition(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument/position");
            return;
        };
        const doc_id = self.workspace.findByUri(loc.uri) orelse {
            try self.transport.writeResponse(id, &[_]Transport.DocumentHighlight{});
            return;
        };
        const res = try Features.documentHighlight(arena, &self.workspace, doc_id, loc.pos);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/foldingRange")) {
        const uri = extractUriFromTextDocParam(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument.uri");
            return;
        };
        const doc_id = self.workspace.findByUri(uri) orelse {
            try self.transport.writeResponse(id, &[_]Transport.FoldingRange{});
            return;
        };
        const res = try Features.foldingRange(arena, &self.workspace, doc_id);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/codeAction")) {
        const uri = extractUriFromTextDocParam(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument.uri");
            return;
        };
        const range = extractRangeParam(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing range");
            return;
        };
        const doc_id = self.workspace.findByUri(uri) orelse {
            try self.transport.writeResponse(id, &[_]Transport.CodeAction{});
            return;
        };
        const client_diags = try extractContextDiagnostics(arena, params);
        const only_kinds = try extractContextOnlyKinds(arena, params);
        const res = try Features.codeActionWithContext(arena, &self.workspace, doc_id, range, client_diags, only_kinds);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/documentSymbol")) {
        const uri = extractUriFromTextDocParam(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument.uri");
            return;
        };
        const doc_id = self.workspace.findByUri(uri) orelse {
            try self.transport.writeResponse(id, &[_]Transport.DocumentSymbol{});
            return;
        };
        const res = try Features.documentSymbols(arena, &self.workspace, doc_id);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "workspace/symbol")) {
        const query = if (params) |p| (if (p == .object) (if (p.object.get("query")) |q| (if (q == .string) q.string else "") else "") else "") else "";
        const res = try Features.workspaceSymbols(arena, &self.workspace, query);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/references")) {
        const loc = extractTextDocPosition(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument/position");
            return;
        };
        const doc_id = self.workspace.findByUri(loc.uri) orelse {
            try self.transport.writeResponse(id, &[_]Transport.Location{});
            return;
        };
        var include_decl = true;
        if (params) |p| {
            if (p == .object) {
                if (p.object.get("context")) |ctx| {
                    if (ctx == .object) {
                        if (ctx.object.get("includeDeclaration")) |inc| {
                            if (inc == .bool) include_decl = inc.bool;
                        }
                    }
                }
            }
        }
        const res = try Features.references(arena, &self.workspace, doc_id, loc.pos, include_decl);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/prepareRename")) {
        const loc = extractTextDocPosition(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument/position");
            return;
        };
        const doc_id = self.workspace.findByUri(loc.uri) orelse {
            try self.transport.writeResponse(id, null);
            return;
        };
        const res = try Features.prepareRename(arena, &self.workspace, doc_id, loc.pos);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/rename")) {
        const loc = extractTextDocPosition(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument/position");
            return;
        };
        const new_name = blk: {
            const p = params orelse break :blk null;
            if (p != .object) break :blk null;
            const nn = p.object.get("newName") orelse break :blk null;
            break :blk if (nn == .string) nn.string else null;
        } orelse {
            try self.transport.writeError(id, .invalid_params, "Missing newName");
            return;
        };

        const doc_id = self.workspace.findByUri(loc.uri) orelse {
            try self.transport.writeResponse(id, null);
            return;
        };
        const maybe_files = try Features.rename(arena, &self.workspace, doc_id, loc.pos, new_name);
        if (maybe_files) |files| {
            try self.transport.writeResponse(id, Transport.WorkspaceEdit{ .files = files });
        } else {
            try self.transport.writeResponse(id, null);
        }
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/formatting")) {
        const uri = extractUriFromTextDocParam(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument.uri");
            return;
        };
        const doc_id = self.workspace.findByUri(uri) orelse {
            try self.transport.writeResponse(id, null);
            return;
        };
        const res = try Features.formatting(arena, &self.workspace, doc_id);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/semanticTokens/full")) {
        const uri = extractUriFromTextDocParam(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument.uri");
            return;
        };
        const doc_id = self.workspace.findByUri(uri) orelse {
            try self.transport.writeResponse(id, Transport.SemanticTokens{ .data = &.{} });
            return;
        };
        const res = try Features.semanticTokens(arena, &self.workspace, doc_id);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/semanticTokens/range")) {
        const uri = extractUriFromTextDocParam(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument.uri");
            return;
        };
        const range = extractRangeParam(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing range");
            return;
        };
        const doc_id = self.workspace.findByUri(uri) orelse {
            try self.transport.writeResponse(id, Transport.SemanticTokens{ .data = &.{} });
            return;
        };
        const res = try Features.semanticTokensRange(arena, &self.workspace, doc_id, range);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/selectionRange")) {
        const uri = extractUriFromTextDocParam(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument.uri");
            return;
        };
        const positions = try extractPositionsParam(arena, params);
        const doc_id = self.workspace.findByUri(uri) orelse {
            try self.transport.writeResponse(id, &[_]Transport.SelectionRange{});
            return;
        };
        const res = try Features.selectionRange(arena, &self.workspace, doc_id, positions);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/documentLink")) {
        const uri = extractUriFromTextDocParam(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument.uri");
            return;
        };
        const doc_id = self.workspace.findByUri(uri) orelse {
            try self.transport.writeResponse(id, &[_]Transport.DocumentLink{});
            return;
        };
        const res = try Features.documentLink(arena, &self.workspace, doc_id);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/codeLens")) {
        const uri = extractUriFromTextDocParam(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument.uri");
            return;
        };
        const doc_id = self.workspace.findByUri(uri) orelse {
            try self.transport.writeResponse(id, &[_]Transport.CodeLens{});
            return;
        };
        const res = try Features.codeLens(arena, &self.workspace, doc_id);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "textDocument/prepareCallHierarchy")) {
        const loc = extractTextDocPosition(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing textDocument/position");
            return;
        };
        const doc_id = self.workspace.findByUri(loc.uri) orelse {
            try self.transport.writeResponse(id, &[_]Transport.CallHierarchyItem{});
            return;
        };
        const res = try Features.prepareCallHierarchy(arena, &self.workspace, doc_id, loc.pos);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "callHierarchy/incomingCalls")) {
        const item = extractCallHierarchyItemTarget(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing CallHierarchyItem");
            return;
        };
        const res = try Features.incomingCalls(arena, &self.workspace, item.uri, item.pos);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "callHierarchy/outgoingCalls")) {
        const item = extractCallHierarchyItemTarget(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing CallHierarchyItem");
            return;
        };
        const res = try Features.outgoingCalls(arena, &self.workspace, item.uri, item.pos);
        try self.transport.writeResponse(id, res);
        return;
    }

    if (std.mem.eql(u8, method, "workspace/executeCommand")) {
        const cmd = blk: {
            const p = params orelse break :blk null;
            if (p != .object) break :blk null;
            const c = p.object.get("command") orelse break :blk null;
            break :blk if (c == .string) c.string else null;
        } orelse {
            try self.transport.writeError(id, .invalid_params, "Missing command");
            return;
        };
        const target_path: ?[]const u8 = blk: {
            const p = params orelse break :blk null;
            if (p != .object) break :blk null;
            const args_v = p.object.get("arguments") orelse break :blk null;
            if (args_v != .array or args_v.array.items.len == 0) break :blk null;
            if (args_v.array.items[0] != .string) break :blk null;
            const uri = args_v.array.items[0].string;
            if (self.workspace.findByUri(uri)) |doc_id| {
                break :blk self.workspace.getDoc(doc_id).path;
            }
            break :blk Transport.uriToPath(arena, uri) catch null;
        };
        try self.handleExecuteCommand(arena, id, cmd, target_path);
        return;
    }

    try self.transport.writeError(id, .method_not_found, "Method not supported");
}

fn handleInitialize(self: *Server, arena: Allocator, req_id: ?Transport.RequestId, params: ?std.json.Value) !void {
    if (params) |p| {
        if (p == .object) {
            if (p.object.get("rootUri")) |ru| {
                if (ru == .string) {
                    const path = try Transport.uriToPath(arena, ru.string);
                    try self.workspace.setRootPath(path);
                }
            } else if (p.object.get("rootPath")) |rp| {
                if (rp == .string) {
                    try self.workspace.setRootPath(rp.string);
                }
            }
            // Negotiate client `snippetSupport` capability.
            self.client_snippet_support = parseClientSnippetSupport(p.object);
            // Apply optional `initializationOptions` into lean `Server.Config`.
            if (p.object.get("initializationOptions")) |init_opts| {
                _ = try self.applyConfigJson(init_opts);
            }
        }
    }

    const id = req_id orelse return;
    try self.transport.writeResponse(id, .{
        .capabilities = .{
            .positionEncoding = "utf-16",
            .textDocumentSync = .{
                .openClose = true,
                .change = @as(u8, 2), // Incremental sync!
                .save = .{ .includeText = false },
            },
            .hoverProvider = true,
            .definitionProvider = true,
            .declarationProvider = true,
            .typeDefinitionProvider = true,
            .referencesProvider = true,
            .documentHighlightProvider = true,
            .foldingRangeProvider = true,
            .inlayHintProvider = true,
            .renameProvider = .{
                .prepareProvider = true,
            },
            .codeActionProvider = .{
                .codeActionKinds = &[_][]const u8{
                    "quickfix",
                    "refactor.rewrite",
                    "source.fixAll",
                    "source.organizeImports",
                },
            },
            .diagnosticProvider = .{
                .interFileDependencies = true,
                .workspaceDiagnostics = false,
            },
            .signatureHelpProvider = .{
                .triggerCharacters = &[_][]const u8{ "(", "," },
            },
            .documentSymbolProvider = true,
            .workspaceSymbolProvider = true,
            .documentFormattingProvider = true,
            .selectionRangeProvider = true,
            .documentLinkProvider = .{
                .resolveProvider = false,
            },
            .codeLensProvider = .{
                .resolveProvider = false,
            },
            .callHierarchyProvider = true,
            .executeCommandProvider = .{
                .commands = &[_][]const u8{ "zls.runTest", "zls.runCheck" },
            },
            .completionProvider = .{
                .triggerCharacters = &[_][]const u8{ ".", "@", "\"" },
                .resolveProvider = true,
            },
            .semanticTokensProvider = .{
                .legend = .{
                    .tokenTypes = &Transport.semantic_token_types,
                    .tokenModifiers = &Transport.semantic_token_modifiers,
                },
                .full = true,
                .range = true,
            },
        },
        .serverInfo = .{
            .name = "zls",
            .version = build_options.version,
        },
    });
}

fn parseClientSnippetSupport(params_obj: std.json.ObjectMap) bool {
    const caps = params_obj.get("capabilities") orelse return false;
    if (caps != .object) return false;
    const td = caps.object.get("textDocument") orelse return false;
    if (td != .object) return false;
    const comp = td.object.get("completion") orelse return false;
    if (comp != .object) return false;
    const ci = comp.object.get("completionItem") orelse return false;
    if (ci != .object) return false;
    const ss = ci.object.get("snippetSupport") orelse return false;
    return ss == .bool and ss.bool;
}

fn handleDidChangeWatchedFiles(self: *Server, arena: Allocator, params: ?std.json.Value) !void {
    const p = params orelse return;
    if (p != .object) return;
    const changes_v = p.object.get("changes") orelse return;
    if (changes_v != .array) return;

    var manifest_path: ?[]const u8 = null;
    for (changes_v.array.items) |item| {
        if (item != .object) continue;
        const uri_v = item.object.get("uri") orelse continue;
        const type_v = item.object.get("type") orelse continue;
        if (uri_v != .string or type_v != .integer) continue;

        const kind: Workspace.WatchedFileKind = switch (type_v.integer) {
            1 => .created,
            2 => .changed,
            3 => .deleted,
            else => continue,
        };
        const abs_path = try Transport.uriToPath(arena, uri_v.string);
        self.workspace.handleWatchedFileChange(abs_path, kind) catch {};

        const base = std.fs.path.basename(abs_path);
        if (std.mem.eql(u8, base, "build.zig") or std.mem.eql(u8, base, "build.zig.zon")) {
            manifest_path = abs_path;
        }
    }

    if (manifest_path) |mp| {
        self.refreshBuildGraph(false, mp);
    }
}

fn handleDidChangeConfiguration(self: *Server, params: ?std.json.Value) !void {
    const p = params orelse return;
    if (p != .object) return;
    const settings = p.object.get("settings") orelse return;
    const bsp_changed = try self.applyConfigJson(settings);
    if (bsp_changed and (self.bsp_sessions.items.len > 0 or self.compiler_diags_by_root.items.len > 0)) {
        self.clearBspSessions();
        self.clearAllCompilerDiags();
        if (self.initialized) {
            self.refreshBuildGraph(false, null);
        }
    }
}

/// Applies supported ZLS-compatible settings from either top-level JSON object or nested `zls` object.
/// Returns `true` if BSP session parameters (`zig_exe_path`, `build_on_save_step`, `build_on_save_args`) changed.
fn applyConfigJson(self: *Server, raw: std.json.Value) !bool {
    if (raw != .object) return false;
    const obj = if (raw.object.get("zls")) |nested|
        (if (nested == .object) nested.object else raw.object)
    else
        raw.object;

    var bsp_changed = false;
    if (obj.get("zig_exe_path")) |v| {
        if (v == .string and v.string.len > 0) {
            const dup = try self.gpa.dupe(u8, v.string);
            if (self.config.zig_exe_path) |old| self.gpa.free(old);
            self.config.zig_exe_path = dup;
            bsp_changed = true;
        }
    }
    if (obj.get("enable_bsp_on_save") orelse obj.get("enable_build_on_save")) |v| {
        if (v == .bool) self.config.enable_bsp_on_save = v.bool;
    }
    if (obj.get("build_on_save_step")) |v| {
        if (v == .string and v.string.len > 0) {
            const dup = try self.gpa.dupe(u8, v.string);
            if (self.config.build_on_save_step) |old| self.gpa.free(old);
            self.config.build_on_save_step = dup;
            bsp_changed = true;
        }
    }
    if (obj.get("build_on_save_args")) |v| {
        if (v == .array) {
            var next_args: std.ArrayList([]u8) = .empty;
            errdefer {
                for (next_args.items) |a| self.gpa.free(a);
                next_args.deinit(self.gpa);
            }
            for (v.array.items) |item| {
                if (item == .string) {
                    try next_args.append(self.gpa, try self.gpa.dupe(u8, item.string));
                }
            }
            for (self.config.build_on_save_args) |a| self.gpa.free(a);
            if (self.config.build_on_save_args.len > 0) self.gpa.free(self.config.build_on_save_args);
            self.config.build_on_save_args = try next_args.toOwnedSlice(self.gpa);
            bsp_changed = true;
        }
    }
    if (obj.get("enable_snippets")) |v| {
        if (v == .bool) self.config.enable_snippets = v.bool;
    }
    if (obj.get("inlay_hints_show_variable_type_hints")) |v| {
        if (v == .bool) self.config.inlay_hints_show_variable_type_hints = v.bool;
    }
    if (obj.get("inlay_hints_show_parameter_name")) |v| {
        if (v == .bool) self.config.inlay_hints_show_parameter_name = v.bool;
    }
    if (obj.get("inlay_hints_show_capture_types")) |v| {
        if (v == .bool) self.config.inlay_hints_show_capture_types = v.bool;
    }
    return bsp_changed;
}

fn handleCompletionItemResolve(
    self: *Server,
    arena: Allocator,
    id: Transport.RequestId,
    params: ?std.json.Value,
) !void {
    const p = params orelse {
        try self.transport.writeError(id, .invalid_params, "Missing completion item");
        return;
    };
    if (p != .object) {
        try self.transport.writeError(id, .invalid_params, "Completion item must be an object");
        return;
    }

    var out_obj = p.object;
    if (out_obj.get("documentation") == null) {
        if (out_obj.get("data")) |data_v| {
            if (data_v == .object) {
                const did_v = data_v.object.get("docId");
                const idx_v = data_v.object.get("declIndex");
                if (did_v != null and idx_v != null and did_v.? == .integer and idx_v.? == .integer and
                    did_v.?.integer >= 0 and idx_v.?.integer >= 0)
                {
                    if (try Features.completionItemResolve(
                        arena,
                        &self.workspace,
                        @intCast(did_v.?.integer),
                        @intCast(idx_v.?.integer),
                    )) |markup| {
                        var doc_obj: std.json.ObjectMap = .empty;
                        try doc_obj.put(arena, "kind", .{ .string = markup.kind });
                        try doc_obj.put(arena, "value", .{ .string = markup.value });
                        try out_obj.put(arena, "documentation", .{ .object = doc_obj });
                    }
                }
            }
        }
    }
    try self.transport.writeResponse(id, std.json.Value{ .object = out_obj });
}

fn handleDocumentDiagnostic(
    self: *Server,
    arena: Allocator,
    id: Transport.RequestId,
    params: ?std.json.Value,
) !void {
    const uri = extractUriFromTextDocParam(params) orelse {
        try self.transport.writeError(id, .invalid_params, "Missing textDocument.uri");
        return;
    };
    const doc_id = self.workspace.findByUri(uri) orelse {
        try self.transport.writeResponse(id, Transport.DocumentDiagnosticReport{
            .full = .{ .resultId = "0:0", .items = &.{} },
        });
        return;
    };
    const doc = self.workspace.getDoc(doc_id);
    const result_id = try arena.print("{d}:{d}", .{ doc.revision, self.bsp_gen });

    if (params) |p| {
        if (p == .object) {
            if (p.object.get("previousResultId")) |prev_v| {
                if (prev_v == .string and std.mem.eql(u8, prev_v.string, result_id)) {
                    try self.transport.writeResponse(id, Transport.DocumentDiagnosticReport{
                        .unchanged = .{ .resultId = result_id },
                    });
                    return;
                }
            }
        }
    }

    const compiler_diags = try self.allCompilerDiagsSlice(arena);
    const diags = try Features.diagnostics(arena, &self.workspace, doc_id, compiler_diags);
    try self.transport.writeResponse(id, Transport.DocumentDiagnosticReport{
        .full = .{
            .resultId = result_id,
            .items = diags,
        },
    });
}

fn handleDidOpen(self: *Server, arena: Allocator, params: ?std.json.Value) !void {
    const p = params orelse return;
    if (p != .object) return;
    const td = p.object.get("textDocument") orelse return;
    if (td != .object) return;

    const uri_v = td.object.get("uri") orelse return;
    const text_v = td.object.get("text") orelse return;
    if (uri_v != .string or text_v != .string) return;

    const version: ?i64 = if (td.object.get("version")) |v| (if (v == .integer) v.integer else null) else null;
    const doc_id = try self.workspace.openDocument(uri_v.string, version, text_v.string);
    self.ensureBuildGraphForPath(self.workspace.getDoc(doc_id).path);
    try self.publishDiagnosticsFor(arena, doc_id);
}

fn handleDidChange(self: *Server, arena: Allocator, params: ?std.json.Value) !void {
    const p = params orelse return;
    if (p != .object) return;
    const td = p.object.get("textDocument") orelse return;
    if (td != .object) return;
    const uri_v = td.object.get("uri") orelse return;
    if (uri_v != .string) return;
    const version: ?i64 = if (td.object.get("version")) |v| (if (v == .integer) v.integer else null) else null;

    const changes_v = p.object.get("contentChanges") orelse return;
    if (changes_v != .array) return;

    var changes: std.ArrayList(Workspace.TextChange) = .empty;
    for (changes_v.array.items) |item| {
        if (item != .object) continue;
        const text_v = item.object.get("text") orelse continue;
        if (text_v != .string) continue;
        const range = if (item.object.get("range")) |rv| parseRange(rv) else null;
        try changes.append(arena, .{
            .range = range,
            .text = text_v.string,
        });
    }

    if (try self.workspace.applyChanges(uri_v.string, version, changes.items)) |doc_id| {
        try self.publishDiagnosticsFor(arena, doc_id);
    }
}

fn handleDidSave(self: *Server, arena: Allocator, params: ?std.json.Value) !void {
    const saved_uri = extractUriFromTextDocParam(params);
    const saved_path: ?[]const u8 = if (saved_uri) |uri|
        (if (self.workspace.findByUri(uri)) |doc_id| self.workspace.getDoc(doc_id).path else null)
    else
        null;

    if (self.config.enable_bsp_on_save) {
        self.refreshBuildGraph(true, saved_path);
        // Republish diagnostics across all open documents since compiler errors may span files.
        for (self.workspace.docs.items) |doc| {
            if (doc.is_open) {
                try self.publishDiagnosticsFor(arena, doc.id);
            }
        }
        return;
    }
    if (saved_uri) |uri| {
        if (self.workspace.findByUri(uri)) |doc_id| {
            try self.publishDiagnosticsFor(arena, doc_id);
        }
    }
}

fn buildSessionArgs(self: *const Server, scratch: *std.ArrayList([]const u8)) []const []const u8 {
    scratch.clearRetainingCapacity();
    for (self.config.build_on_save_args) |a| {
        scratch.append(self.gpa, a) catch break;
    }
    return scratch.items;
}

fn findBspSlotIndex(self: *const Server, root_dir: []const u8) ?usize {
    for (self.bsp_sessions.items, 0..) |slot, i| {
        if (std.mem.eql(u8, slot.root_dir, root_dir)) return i;
    }
    return null;
}

fn removeBspSlot(self: *Server, idx: usize) void {
    var removed = self.bsp_sessions.orderedRemove(idx);
    removed.session.deinit();
    self.gpa.free(removed.root_dir);
}

fn acquireBspSlot(
    self: *Server,
    io: Io,
    zig_exe: []const u8,
    build_root: []const u8,
    force_restart: bool,
) !usize {
    self.bsp_use_clock += 1;
    if (self.findBspSlotIndex(build_root)) |idx| {
        self.bsp_sessions.items[idx].last_used = self.bsp_use_clock;
        if (force_restart or !self.bsp_sessions.items[idx].session.isAlive()) {
            self.bsp_sessions.items[idx].session.restart() catch |err| {
                self.removeBspSlot(idx);
                return err;
            };
        }
        return idx;
    }

    // Evict least-recently-used subproject session if pool is at capacity (`max_bsp_sessions`).
    if (self.bsp_sessions.items.len >= max_bsp_sessions) {
        var lru_idx: usize = 0;
        var lru_time: u64 = self.bsp_sessions.items[0].last_used;
        for (self.bsp_sessions.items[1..], 1..) |slot, i| {
            if (slot.last_used < lru_time) {
                lru_time = slot.last_used;
                lru_idx = i;
            }
        }
        self.removeBspSlot(lru_idx);
    }

    var arg_scratch: std.ArrayList([]const u8) = .empty;
    defer arg_scratch.deinit(self.gpa);

    const root_dup = try self.gpa.dupe(u8, build_root);
    errdefer self.gpa.free(root_dup);

    var session = try BuildHost.PersistentSession.start(self.gpa, io, zig_exe, build_root, .{
        .zig_lib_dir = self.lib_dir,
        .global_cache_dir = self.global_cache_dir,
        .check_step_name = self.config.stepName(),
        .build_args = self.buildSessionArgs(&arg_scratch),
    });
    errdefer session.deinit();

    // Keep `bsp_sessions` sorted lexicographically by `root_dir` so `syncAllSessionModules`
    // is completely deterministic regardless of open/eviction history.
    var insert_idx: usize = self.bsp_sessions.items.len;
    for (self.bsp_sessions.items, 0..) |slot, i| {
        if (std.mem.order(u8, root_dup, slot.root_dir) == .lt) {
            insert_idx = i;
            break;
        }
    }

    try self.bsp_sessions.insert(self.gpa, insert_idx, .{
        .root_dir = root_dup,
        .session = session,
        .last_used = self.bsp_use_clock,
    });
    return insert_idx;
}

fn isPathUnderDir(file_path: []const u8, dir_path: []const u8) bool {
    if (dir_path.len == 0 or file_path.len < dir_path.len) return false;
    if (!std.mem.startsWith(u8, file_path, dir_path)) return false;
    if (file_path.len == dir_path.len) return true;
    if (dir_path[dir_path.len - 1] == std.fs.path.sep) return true;
    return file_path[dir_path.len] == std.fs.path.sep;
}

/// Resolves the normalized nearest enclosing directory containing `build.zig`.
/// Returns `null` when no `build.zig` exists (standalone files / non-project dirs stay in AST+ZIR mode).
fn resolveBuildRoot(self: *const Server, io: Io, target_path: ?[]const u8) ?[]u8 {
    if (target_path) |tp| {
        if (BuildHost.findNearestBuildRoot(io, self.gpa, tp, self.workspace.root_path)) |found| {
            if (found) |dir| return dir;
        } else |_| {}
    }
    const root = self.workspace.root_path orelse return null;
    if (!BuildHost.hasBuildZig(io, self.gpa, root)) return null;
    return std.fs.path.resolve(self.gpa, &.{root}) catch null;
}

/// On `textDocument/didOpen`, warms a monorepo subproject's BSP module graph once when
/// its nearest `build.zig` is not yet in the session pool. Never spawns sessions for
/// external files (stdlib / package cache) outside `workspace.root_path`.
fn ensureBuildGraphForPath(self: *Server, doc_path: []const u8) void {
    const io = self.io orelse return;
    if (!std.mem.endsWith(u8, doc_path, ".zig") and !std.mem.endsWith(u8, doc_path, ".zon")) return;

    if (self.workspace.root_path) |root| {
        const norm_doc = std.fs.path.resolve(self.gpa, &.{doc_path}) catch return;
        defer self.gpa.free(norm_doc);
        const norm_root = std.fs.path.resolve(self.gpa, &.{root}) catch return;
        defer self.gpa.free(norm_root);
        if (!isPathUnderDir(norm_doc, norm_root)) return;
    }

    const build_root = self.resolveBuildRoot(io, doc_path) orelse return;
    defer self.gpa.free(build_root);

    if (self.findBspSlotIndex(build_root) != null) return;
    self.refreshBuildGraph(false, doc_path);
}

fn refreshBuildGraph(self: *Server, run_check: bool, saved_path: ?[]const u8) void {
    const io = self.io orelse return;
    const build_root = self.resolveBuildRoot(io, saved_path) orelse return;
    defer self.gpa.free(build_root);
    const zig_exe = self.effectiveZigExe();

    const build_manifest_changed = if (saved_path) |p| blk: {
        const base = std.fs.path.basename(p);
        break :blk std.mem.eql(u8, base, "build.zig") or std.mem.eql(u8, base, "build.zig.zon");
    } else false;

    const slot_idx = self.acquireBspSlot(io, zig_exe, build_root, build_manifest_changed) catch {
        self.refreshBuildGraphFallback(io, zig_exe, build_root, run_check);
        return;
    };

    self.syncAllSessionModules();
    const session = &self.bsp_sessions.items[slot_idx].session;

    if (!session.configured) {
        self.replaceCompilerDiagsForRoot(
            build_root,
            cloneCompilerDiagnostics(self.gpa, session.config_diagnostics) catch &.{},
        );
        return;
    }

    if (!run_check) {
        // Warm targeted `.translate_c`/`.write_file` producers on startup without full `install`.
        if (session.hasUnwarmedGeneratedSteps()) {
            if (session.warmGeneratedSteps()) |warm_val| {
                var warm = warm_val;
                defer warm.deinit(self.gpa);
                if (warm.modules_updated) self.syncAllSessionModules();
            } else |_| {}
        }
        return;
    }

    var res = session.runCheck() catch blk: {
        // Recover once from a broken pipe / exited child by restarting the persistent BSP session.
        session.restart() catch {
            self.removeBspSlot(slot_idx);
            self.refreshBuildGraphFallback(io, zig_exe, build_root, true);
            return;
        };
        self.syncAllSessionModules();
        if (!session.configured) {
            self.replaceCompilerDiagsForRoot(
                build_root,
                cloneCompilerDiagnostics(self.gpa, session.config_diagnostics) catch &.{},
            );
            return;
        }
        break :blk session.runCheck() catch {
            self.refreshBuildGraphFallback(io, zig_exe, build_root, true);
            return;
        };
    };
    defer res.deinit(self.gpa);

    if (res.modules_updated) {
        self.syncAllSessionModules();
    }

    self.replaceCompilerDiagsForRoot(build_root, res.diagnostics);
    res.diagnostics = &.{};
}

fn syncAllSessionModules(self: *Server) void {
    self.workspace.clearModuleImportEdges();
    // `bsp_sessions` is maintained in sorted `root_dir` order, so sync order is deterministic.
    for (self.bsp_sessions.items) |*slot| {
        const session = &slot.session;
        for (session.inMemoryModuleSlice()) |im| {
            _ = self.workspace.setModuleSource(im.name, im.virtual_path, im.source) catch {};
        }
        for (session.moduleSlice()) |mod| {
            self.workspace.setModuleRoot(mod.name, mod.root_source_path) catch {};
        }
        for (session.scopedImportSlice()) |edge| {
            self.workspace.setModuleImportEdge(edge.owner_root_path, edge.import_name, edge.target_root_path) catch {};
        }
    }
}

fn refreshBuildGraphFallback(self: *Server, io: Io, zig_exe: []const u8, root: []const u8, run_check: bool) void {
    var snap = BuildHost.inspectAndCheck(self.gpa, io, zig_exe, root, run_check) catch return;
    defer snap.deinit(self.gpa);

    self.syncAllSessionModules();
    for (snap.in_memory_modules) |im| {
        _ = self.workspace.setModuleSource(im.name, im.virtual_path, im.source) catch {};
    }
    for (snap.modules) |mod| {
        self.workspace.setModuleRoot(mod.name, mod.root_source_path) catch {};
    }
    for (snap.scoped_imports) |edge| {
        self.workspace.setModuleImportEdge(edge.owner_root_path, edge.import_name, edge.target_root_path) catch {};
    }
    if (run_check) {
        self.replaceCompilerDiagsForRoot(root, snap.diagnostics);
        snap.diagnostics = &.{};
    }
}

fn cloneCompilerDiagnostics(gpa: Allocator, src: []const BuildHost.CompilerDiagnostic) ![]BuildHost.CompilerDiagnostic {
    if (src.len == 0) return &.{};
    const out = try gpa.alloc(BuildHost.CompilerDiagnostic, src.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |*d| d.deinit(gpa);
        gpa.free(out);
    }
    for (src) |d| {
        const file_path = try gpa.dupe(u8, d.file_path);
        errdefer gpa.free(file_path);
        const message = try gpa.dupe(u8, d.message);
        errdefer gpa.free(message);

        const notes: []BuildHost.DiagnosticNote = if (d.notes.len > 0) blk: {
            const ns = try gpa.alloc(BuildHost.DiagnosticNote, d.notes.len);
            var n_built: usize = 0;
            errdefer {
                for (ns[0..n_built]) |*n| n.deinit(gpa);
                gpa.free(ns);
            }
            for (d.notes) |n| {
                const nf: ?[]u8 = if (n.file_path) |p| try gpa.dupe(u8, p) else null;
                errdefer if (nf) |p| gpa.free(p);
                const nm = try gpa.dupe(u8, n.message);
                ns[n_built] = .{
                    .file_path = nf,
                    .line = n.line,
                    .column = n.column,
                    .end_line = n.end_line,
                    .end_column = n.end_column,
                    .span_start = n.span_start,
                    .span_main = n.span_main,
                    .span_end = n.span_end,
                    .message = nm,
                };
                n_built += 1;
            }
            break :blk ns;
        } else &.{};

        out[built] = .{
            .file_path = file_path,
            .line = d.line,
            .column = d.column,
            .end_line = d.end_line,
            .end_column = d.end_column,
            .span_start = d.span_start,
            .span_main = d.span_main,
            .span_end = d.span_end,
            .message = message,
            .severity = d.severity,
            .notes = notes,
        };
        built += 1;
    }
    return out;
}

fn publishDiagnosticsFor(self: *Server, arena: Allocator, doc_id: Workspace.DocId) !void {
    const doc = self.workspace.getDoc(doc_id);
    const compiler_diags = try self.allCompilerDiagsSlice(arena);
    const diags = try Features.diagnostics(arena, &self.workspace, doc_id, compiler_diags);
    try self.transport.writeNotification("textDocument/publishDiagnostics", Transport.PublishDiagnosticsParams{
        .uri = doc.uri,
        .version = doc.version,
        .diagnostics = diags,
    });
}

fn handleExecuteCommand(self: *Server, arena: Allocator, id: Transport.RequestId, cmd: []const u8, target_path: ?[]const u8) !void {
    const is_test = std.mem.eql(u8, cmd, "zls.runTest");
    const is_check = std.mem.eql(u8, cmd, "zls.runCheck");
    if (!is_test and !is_check) {
        try self.transport.writeError(id, .invalid_params, "Unknown command");
        return;
    }

    var ok = true;
    var duration_ms: f64 = 0.0;
    var diag_count: usize = 0;
    if (self.io) |io| {
        if (self.resolveBuildRoot(io, target_path)) |root| {
            defer self.gpa.free(root);
            const zig_exe = self.effectiveZigExe();
            const run_info = self.runPersistentBspStep(io, zig_exe, root, is_test);
            ok = run_info.ok;
            duration_ms = run_info.duration_ms;
            diag_count = self.compilerDiagsCountForRoot(root);
            for (self.workspace.docs.items) |doc| {
                if (doc.is_open) {
                    try self.publishDiagnosticsFor(arena, doc.id);
                }
            }
        }
    }

    try self.transport.writeResponse(id, .{
        .ok = ok,
        .command = cmd,
        .diagnostics = diag_count,
        .durationMs = duration_ms,
    });
}

const BspCommandOutcome = struct {
    ok: bool = false,
    duration_ms: f64 = 0.0,
};

fn runPersistentBspStep(self: *Server, io: Io, zig_exe: []const u8, root: []const u8, run_test: bool) BspCommandOutcome {
    const slot_idx = self.acquireBspSlot(io, zig_exe, root, false) catch return .{ .ok = false };
    self.syncAllSessionModules();
    const session = &self.bsp_sessions.items[slot_idx].session;

    if (!session.configured) {
        self.replaceCompilerDiagsForRoot(
            root,
            cloneCompilerDiagnostics(self.gpa, session.config_diagnostics) catch &.{},
        );
        return .{ .ok = false };
    }

    var res = (if (run_test) session.runTest() else session.runCheck()) catch blk: {
        session.restart() catch {
            self.removeBspSlot(slot_idx);
            return .{ .ok = false };
        };
        self.syncAllSessionModules();
        if (!session.configured) {
            self.replaceCompilerDiagsForRoot(
                root,
                cloneCompilerDiagnostics(self.gpa, session.config_diagnostics) catch &.{},
            );
            return .{ .ok = false };
        }
        break :blk (if (run_test) session.runTest() else session.runCheck()) catch return .{ .ok = false };
    };
    defer res.deinit(self.gpa);

    if (res.modules_updated) {
        self.syncAllSessionModules();
    }

    const ok = res.summary.ok();
    const dur_ms = @as(f64, @floatFromInt(res.summary.total_duration_ns)) / 1_000_000.0;

    self.replaceCompilerDiagsForRoot(root, res.diagnostics);
    res.diagnostics = &.{};
    return .{ .ok = ok, .duration_ms = dur_ms };
}

// -----------------------------------------------------------------------------
// Parameter Helpers
// -----------------------------------------------------------------------------

fn extractPositionsParam(arena: Allocator, params: ?std.json.Value) ![]Transport.Position {
    const p = params orelse return &.{};
    if (p != .object) return &.{};
    const arr = p.object.get("positions") orelse return &.{};
    if (arr != .array) return &.{};
    var out: std.ArrayList(Transport.Position) = .empty;
    for (arr.array.items) |item| {
        if (parsePosition(item)) |pos| {
            try out.append(arena, pos);
        }
    }
    return out.items;
}

fn extractCallHierarchyItemTarget(params: ?std.json.Value) ?TextDocPos {
    const p = params orelse return null;
    if (p != .object) return null;
    const item = p.object.get("item") orelse return null;
    if (item != .object) return null;
    const uri_v = item.object.get("uri") orelse return null;
    if (uri_v != .string) return null;
    const sel_v = item.object.get("selectionRange") orelse item.object.get("range") orelse return null;
    const range = parseRange(sel_v) orelse return null;
    return .{ .uri = uri_v.string, .pos = range.start };
}

fn extractRangeParam(params: ?std.json.Value) ?Transport.Range {
    const p = params orelse return null;
    if (p != .object) return null;
    const rv = p.object.get("range") orelse return null;
    return parseRange(rv);
}

fn extractContextOnlyKinds(arena: Allocator, params: ?std.json.Value) ![]const []const u8 {
    const p = params orelse return &.{};
    if (p != .object) return &.{};
    const ctx = p.object.get("context") orelse return &.{};
    if (ctx != .object) return &.{};
    const arr = ctx.object.get("only") orelse return &.{};
    if (arr != .array) return &.{};

    var out: std.ArrayList([]const u8) = .empty;
    for (arr.array.items) |item| {
        if (item == .string) try out.append(arena, item.string);
    }
    return out.items;
}

fn extractContextDiagnostics(arena: Allocator, params: ?std.json.Value) ![]Transport.Diagnostic {
    const p = params orelse return &.{};
    if (p != .object) return &.{};
    const ctx = p.object.get("context") orelse return &.{};
    if (ctx != .object) return &.{};
    const arr = ctx.object.get("diagnostics") orelse return &.{};
    if (arr != .array) return &.{};

    var out: std.ArrayList(Transport.Diagnostic) = .empty;
    for (arr.array.items) |item| {
        if (item != .object) continue;
        const rv = item.object.get("range") orelse continue;
        const msg_v = item.object.get("message") orelse continue;
        if (msg_v != .string) continue;
        const range = parseRange(rv) orelse continue;
        const source = if (item.object.get("source")) |sv| (if (sv == .string) sv.string else "zls") else "zls";
        try out.append(arena, .{
            .range = range,
            .source = source,
            .message = msg_v.string,
        });
    }
    return out.items;
}

fn extractUriFromTextDocParam(params: ?std.json.Value) ?[]const u8 {
    const p = params orelse return null;
    if (p != .object) return null;
    const td = p.object.get("textDocument") orelse return null;
    if (td != .object) return null;
    const uri = td.object.get("uri") orelse return null;
    return if (uri == .string) uri.string else null;
}

const TextDocPos = struct {
    uri: []const u8,
    pos: Transport.Position,
};

fn extractTextDocPosition(params: ?std.json.Value) ?TextDocPos {
    const p = params orelse return null;
    if (p != .object) return null;
    const uri = extractUriFromTextDocParam(params) orelse return null;
    const pos_v = p.object.get("position") orelse return null;
    const pos = parsePosition(pos_v) orelse return null;
    return .{ .uri = uri, .pos = pos };
}

fn parsePosition(v: std.json.Value) ?Transport.Position {
    if (v != .object) return null;
    const line_v = v.object.get("line") orelse return null;
    const char_v = v.object.get("character") orelse return null;
    if (line_v != .integer or char_v != .integer) return null;
    if (line_v.integer < 0 or char_v.integer < 0) return null;
    return .{
        .line = @intCast(line_v.integer),
        .character = @intCast(char_v.integer),
    };
}

fn parseRange(v: std.json.Value) ?Transport.Range {
    if (v != .object) return null;
    const start_v = v.object.get("start") orelse return null;
    const end_v = v.object.get("end") orelse return null;
    return .{
        .start = parsePosition(start_v) orelse return null,
        .end = parsePosition(end_v) orelse return null,
    };
}

// -----------------------------------------------------------------------------
// End-to-End In-Memory LSP Session Integration Test
// -----------------------------------------------------------------------------

fn appendFrame(buf: *std.ArrayList(u8), gpa: Allocator, json_body: []const u8) !void {
    const hdr = try gpa.print("Content-Length: {d}\r\n\r\n", .{json_body.len});
    defer gpa.free(hdr);
    try buf.appendSlice(gpa, hdr);
    try buf.appendSlice(gpa, json_body);
}

test "End-to-end LSP session: initialize -> didOpen -> hover -> completion -> format -> shutdown" {
    const gpa = std.testing.allocator;

    var client_stream: std.ArrayList(u8) = .empty;
    defer client_stream.deinit(gpa);

    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/e2e.zig","languageId":"zig","version":1,"text":"/// Adds two integers.\npub fn add(a: i32, b: i32) i32 {\n    return a+b;\n}\n"}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///tmp/e2e.zig"},"position":{"line":1,"character":8}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/formatting","params":{"textDocument":{"uri":"file:///tmp/e2e.zig"},"options":{"tabSize":4,"insertSpaces":true}}}
    );
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"shutdown\",\"params\":null}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    var in_reader: Io.Reader = .fixed(client_stream.items);
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, null, &in_reader, &out_buf.writer, .{
        .enable_bsp_on_save = false,
    });
    defer srv.deinit();

    try srv.run();
    try std.testing.expect(srv.initialized);
    try std.testing.expect(srv.shutdown_requested);
    try std.testing.expect(srv.should_exit);

    // Verify responses written by the server:
    // 1. initialize response
    // 2. publishDiagnostics notification
    // 3. hover response containing doc comment
    // 4. formatting response normalizing `a+b` -> `a + b`
    // 5. shutdown response
    var verify_reader: Io.Reader = .fixed(out_buf.written());
    var dummy_out: Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var vt = Transport.init(gpa, &verify_reader, &dummy_out.writer);
    defer vt.deinit();

    var count: usize = 0;
    var saw_hover_doc = false;
    var saw_fmt_fix = false;
    while (try vt.readRawMessage(gpa)) |msg| {
        defer gpa.free(msg);
        count += 1;
        if (std.mem.indexOf(u8, msg, "Adds two integers.") != null) saw_hover_doc = true;
        if (std.mem.indexOf(u8, msg, "return a + b;") != null) saw_fmt_fix = true;
    }

    try std.testing.expectEqual(@as(usize, 5), count);
    try std.testing.expect(saw_hover_doc);
    try std.testing.expect(saw_fmt_fix);
    try std.testing.expectEqual(@as(u8, 0), srv.exitCode());
}

test "End-to-end LSP session: full feature suite, $/cancelRequest, and lifecycle exit codes" {
    const gpa = std.testing.allocator;

    var client_stream: std.ArrayList(u8) = .empty;
    defer client_stream.deinit(gpa);

    // Request before initialize must return -32002 (server_not_initialized)
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"textDocument/hover\",\"params\":{}}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/suite.zig","languageId":"zig","version":1,"text":"// line 1\n// line 2\npub const Box = struct {\n    v: i32,\n};\npub fn make(val: i32) Box {\n    const unused = 1;\n    return .{ .v = val };\n}\npub fn use() i32 {\n    const b = make(7);\n    return b.v;\n}\n"}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/signatureHelp","params":{"textDocument":{"uri":"file:///tmp/suite.zig"},"position":{"line":10,"character":20}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/inlayHint","params":{"textDocument":{"uri":"file:///tmp/suite.zig"},"range":{"start":{"line":0,"character":0},"end":{"line":12,"character":0}}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":4,"method":"textDocument/prepareRename","params":{"textDocument":{"uri":"file:///tmp/suite.zig"},"position":{"line":10,"character":10}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":5,"method":"textDocument/documentHighlight","params":{"textDocument":{"uri":"file:///tmp/suite.zig"},"position":{"line":10,"character":10}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":6,"method":"textDocument/foldingRange","params":{"textDocument":{"uri":"file:///tmp/suite.zig"}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":7,"method":"textDocument/codeAction","params":{"textDocument":{"uri":"file:///tmp/suite.zig"},"range":{"start":{"line":6,"character":0},"end":{"line":7,"character":0}},"context":{"diagnostics":[]}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":8,"method":"textDocument/typeDefinition","params":{"textDocument":{"uri":"file:///tmp/suite.zig"},"position":{"line":11,"character":11}}}
    );
    // Cancel request id 9 before dispatching it
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":9}}");
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":9,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///tmp/suite.zig"},"position":{"line":10,"character":10}}}
    );
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"shutdown\",\"params\":null}");
    // Request after shutdown must return -32600 (invalid_request)
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":11,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///tmp/suite.zig"},"position":{"line":10,"character":10}}}
    );
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    var in_reader: Io.Reader = .fixed(client_stream.items);
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, null, &in_reader, &out_buf.writer, .{
        .enable_bsp_on_save = false,
    });
    defer srv.deinit();

    try srv.run();
    try std.testing.expectEqual(@as(u8, 0), srv.exitCode());

    var verify_reader: Io.Reader = .fixed(out_buf.written());
    var dummy_out: Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var vt = Transport.init(gpa, &verify_reader, &dummy_out.writer);
    defer vt.deinit();

    var saw_not_init = false;
    var saw_caps = false;
    var saw_sig = false;
    var saw_inlay = false;
    var saw_prep = false;
    var saw_hl = false;
    var saw_fold = false;
    var saw_action = false;
    var saw_typedef = false;
    var saw_cancelled = false;
    var saw_post_shutdown_err = false;

    while (try vt.readRawMessage(gpa)) |msg| {
        defer gpa.free(msg);
        if (std.mem.indexOf(u8, msg, "-32002") != null) saw_not_init = true;
        if (std.mem.indexOf(u8, msg, "\"signatureHelpProvider\"") != null and
            std.mem.indexOf(u8, msg, "\"inlayHintProvider\":true") != null and
            std.mem.indexOf(u8, msg, "\"typeDefinitionProvider\":true") != null)
        {
            saw_caps = true;
        }
        if (std.mem.indexOf(u8, msg, "\"id\":2") != null and std.mem.indexOf(u8, msg, "pub fn make(val: i32) Box") != null) saw_sig = true;
        if (std.mem.indexOf(u8, msg, "\"id\":3") != null and
            std.mem.indexOf(u8, msg, "\"value\":\"Box\"") != null and
            std.mem.indexOf(u8, msg, "\"location\":") != null) saw_inlay = true;
        if (std.mem.indexOf(u8, msg, "\"id\":4") != null and std.mem.indexOf(u8, msg, "\"placeholder\":\"b\"") != null) saw_prep = true;
        if (std.mem.indexOf(u8, msg, "\"id\":5") != null and std.mem.indexOf(u8, msg, "\"kind\":3") != null) saw_hl = true;
        if (std.mem.indexOf(u8, msg, "\"id\":6") != null and std.mem.indexOf(u8, msg, "\"kind\":\"comment\"") != null) saw_fold = true;
        if (std.mem.indexOf(u8, msg, "\"id\":7") != null and std.mem.indexOf(u8, msg, "_ = unused;") != null) saw_action = true;
        if (std.mem.indexOf(u8, msg, "\"id\":8") != null and std.mem.indexOf(u8, msg, "\"line\":2") != null) saw_typedef = true;
        if (std.mem.indexOf(u8, msg, "\"id\":9") != null and std.mem.indexOf(u8, msg, "-32800") != null) saw_cancelled = true;
        if (std.mem.indexOf(u8, msg, "\"id\":11") != null and std.mem.indexOf(u8, msg, "-32600") != null) saw_post_shutdown_err = true;
    }

    try std.testing.expect(saw_not_init);
    try std.testing.expect(saw_caps);
    try std.testing.expect(saw_sig);
    try std.testing.expect(saw_inlay);
    try std.testing.expect(saw_prep);
    try std.testing.expect(saw_hl);
    try std.testing.expect(saw_fold);
    try std.testing.expect(saw_action);
    try std.testing.expect(saw_typedef);
    try std.testing.expect(saw_cancelled);
    try std.testing.expect(saw_post_shutdown_err);
}

test "LSP exit without prior shutdown yields exit code 1" {
    const gpa = std.testing.allocator;
    var client_stream: std.ArrayList(u8) = .empty;
    defer client_stream.deinit(gpa);

    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    var in_reader: Io.Reader = .fixed(client_stream.items);
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, null, &in_reader, &out_buf.writer, .{
        .enable_bsp_on_save = false,
    });
    defer srv.deinit();

    try srv.run();
    try std.testing.expect(srv.should_exit);
    try std.testing.expect(!srv.shutdown_requested);
    try std.testing.expectEqual(@as(u8, 1), srv.exitCode());
}

test "End-to-end LSP Wave 2: semanticTokens/range, selectionRange, documentLink, codeLens, callHierarchy, executeCommand" {
    const gpa = std.testing.allocator;

    var client_stream: std.ArrayList(u8) = .empty;
    defer client_stream.deinit(gpa);

    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/w2.zig","languageId":"zig","version":1,"text":"const a = @import(\"other.zig\");\npub fn leaf(x: i32) i32 {\n    return x + 1;\n}\npub fn caller() i32 {\n    return leaf(5);\n}\ntest \"smoke\" {\n    _ = caller();\n}\n"}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/semanticTokens/range","params":{"textDocument":{"uri":"file:///tmp/w2.zig"},"range":{"start":{"line":1,"character":0},"end":{"line":3,"character":1}}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/selectionRange","params":{"textDocument":{"uri":"file:///tmp/w2.zig"},"positions":[{"line":2,"character":11}]}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":4,"method":"textDocument/documentLink","params":{"textDocument":{"uri":"file:///tmp/w2.zig"}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":5,"method":"textDocument/codeLens","params":{"textDocument":{"uri":"file:///tmp/w2.zig"}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":6,"method":"textDocument/prepareCallHierarchy","params":{"textDocument":{"uri":"file:///tmp/w2.zig"},"position":{"line":1,"character":8}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":7,"method":"callHierarchy/incomingCalls","params":{"item":{"name":"leaf","kind":12,"uri":"file:///tmp/w2.zig","range":{"start":{"line":1,"character":0},"end":{"line":3,"character":1}},"selectionRange":{"start":{"line":1,"character":7},"end":{"line":1,"character":11}}}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":8,"method":"callHierarchy/outgoingCalls","params":{"item":{"name":"caller","kind":12,"uri":"file:///tmp/w2.zig","range":{"start":{"line":4,"character":0},"end":{"line":6,"character":1}},"selectionRange":{"start":{"line":4,"character":7},"end":{"line":4,"character":13}}}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":9,"method":"workspace/executeCommand","params":{"command":"zls.runTest","arguments":["file:///tmp/w2.zig","smoke"]}}
    );
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"shutdown\",\"params\":null}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    var in_reader: Io.Reader = .fixed(client_stream.items);
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, null, &in_reader, &out_buf.writer, .{
        .enable_bsp_on_save = false,
    });
    defer srv.deinit();

    try srv.run();
    try std.testing.expectEqual(@as(u8, 0), srv.exitCode());

    var verify_reader: Io.Reader = .fixed(out_buf.written());
    var dummy_out: Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var vt = Transport.init(gpa, &verify_reader, &dummy_out.writer);
    defer vt.deinit();

    var saw_w2_caps = false;
    var saw_sem_range = false;
    var saw_sel_range = false;
    var saw_doc_link = false;
    var saw_code_lens = false;
    var saw_prep_ch = false;
    var saw_incoming = false;
    var saw_outgoing = false;
    var saw_exec_cmd = false;

    while (try vt.readRawMessage(gpa)) |msg| {
        defer gpa.free(msg);
        if (std.mem.indexOf(u8, msg, "\"selectionRangeProvider\":true") != null and
            std.mem.indexOf(u8, msg, "\"callHierarchyProvider\":true") != null and
            std.mem.indexOf(u8, msg, "\"range\":true") != null and
            std.mem.indexOf(u8, msg, "\"zls.runTest\"") != null)
        {
            saw_w2_caps = true;
        }
        if (std.mem.indexOf(u8, msg, "\"id\":2") != null and std.mem.indexOf(u8, msg, "\"data\":[1,") != null) saw_sem_range = true;
        if (std.mem.indexOf(u8, msg, "\"id\":3") != null and std.mem.indexOf(u8, msg, "\"parent\":") != null) saw_sel_range = true;
        if (std.mem.indexOf(u8, msg, "\"id\":4") != null and std.mem.indexOf(u8, msg, "file:///tmp/other.zig") != null) saw_doc_link = true;
        if (std.mem.indexOf(u8, msg, "\"id\":5") != null and std.mem.indexOf(u8, msg, "\"zls.runTest\"") != null) saw_code_lens = true;
        if (std.mem.indexOf(u8, msg, "\"id\":6") != null and std.mem.indexOf(u8, msg, "\"name\":\"leaf\"") != null) saw_prep_ch = true;
        if (std.mem.indexOf(u8, msg, "\"id\":7") != null and std.mem.indexOf(u8, msg, "\"name\":\"caller\"") != null) saw_incoming = true;
        if (std.mem.indexOf(u8, msg, "\"id\":8") != null and std.mem.indexOf(u8, msg, "\"name\":\"leaf\"") != null) saw_outgoing = true;
        if (std.mem.indexOf(u8, msg, "\"id\":9") != null and std.mem.indexOf(u8, msg, "\"command\":\"zls.runTest\"") != null) saw_exec_cmd = true;
    }

    try std.testing.expect(saw_w2_caps);
    try std.testing.expect(saw_sem_range);
    try std.testing.expect(saw_sel_range);
    try std.testing.expect(saw_doc_link);
    try std.testing.expect(saw_code_lens);
    try std.testing.expect(saw_prep_ch);
    try std.testing.expect(saw_incoming);
    try std.testing.expect(saw_outgoing);
    try std.testing.expect(saw_exec_cmd);
}

test "End-to-end LSP Wave 3: config, snippetSupport, declaration, pull diagnostics, completionItem/resolve, didChangeWatchedFiles" {
    const gpa = std.testing.allocator;

    var client_stream: std.ArrayList(u8) = .empty;
    defer client_stream.deinit(gpa);

    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"textDocument":{"completion":{"completionItem":{"snippetSupport":true}}}},"initializationOptions":{"build_on_save_step":"check","enable_snippets":true}}}
    );
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/w3.zig","languageId":"zig","version":1,"text":"/// Adds two values.\npub fn add(a: i32, b: i32) i32 { return a + b; }\npub fn main() void {\n    const x = add(1, 2);\n    _ = x;\n}\n"}}}
    );
    // 1. textDocument/declaration
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/declaration","params":{"textDocument":{"uri":"file:///tmp/w3.zig"},"position":{"line":3,"character":15}}}
    );
    // 2. textDocument/diagnostic (full pull)
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/diagnostic","params":{"textDocument":{"uri":"file:///tmp/w3.zig"}}}
    );
    // 3. textDocument/diagnostic (unchanged pull with matching previousResultId "1:0")
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":4,"method":"textDocument/diagnostic","params":{"textDocument":{"uri":"file:///tmp/w3.zig"},"previousResultId":"1:0"}}
    );
    // 4. completionItem/resolve for `add` (docId=0, declIndex=0)
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":5,"method":"completionItem/resolve","params":{"label":"add","kind":3,"data":{"docId":0,"declIndex":0}}}
    );
    // 5. workspace/didChangeConfiguration turning off variable type hints, then inlayHint
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":{"zls":{"inlay_hints_show_variable_type_hints":false}}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":6,"method":"textDocument/inlayHint","params":{"textDocument":{"uri":"file:///tmp/w3.zig"},"range":{"start":{"line":0,"character":0},"end":{"line":6,"character":0}}}}
    );
    // 6. workspace/didChangeWatchedFiles
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","method":"workspace/didChangeWatchedFiles","params":{"changes":[{"uri":"file:///tmp/w3.zig","type":2}]}}
    );
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"shutdown\",\"params\":null}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    var in_reader: Io.Reader = .fixed(client_stream.items);
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, null, &in_reader, &out_buf.writer, .{
        .enable_bsp_on_save = false,
    });
    defer srv.deinit();

    try srv.run();
    try std.testing.expect(srv.client_snippet_support);
    try std.testing.expect(!srv.config.inlay_hints_show_variable_type_hints);
    try std.testing.expectEqual(@as(u8, 0), srv.exitCode());

    var verify_reader: Io.Reader = .fixed(out_buf.written());
    var dummy_out: Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var vt = Transport.init(gpa, &verify_reader, &dummy_out.writer);
    defer vt.deinit();

    var saw_w3_caps = false;
    var saw_decl = false;
    var saw_diag_full = false;
    var saw_diag_unchanged = false;
    var saw_resolved_doc = false;
    var saw_no_var_hint = false;

    while (try vt.readRawMessage(gpa)) |msg| {
        defer gpa.free(msg);
        if (std.mem.indexOf(u8, msg, "\"declarationProvider\":true") != null and
            std.mem.indexOf(u8, msg, "\"diagnosticProvider\"") != null and
            std.mem.indexOf(u8, msg, "\"resolveProvider\":true") != null and
            std.mem.indexOf(u8, msg, "\"source.organizeImports\"") != null)
        {
            saw_w3_caps = true;
        }
        if (std.mem.indexOf(u8, msg, "\"id\":2") != null and std.mem.indexOf(u8, msg, "\"line\":1") != null) saw_decl = true;
        if (std.mem.indexOf(u8, msg, "\"id\":3") != null and std.mem.indexOf(u8, msg, "\"kind\":\"full\"") != null) saw_diag_full = true;
        if (std.mem.indexOf(u8, msg, "\"id\":4") != null and std.mem.indexOf(u8, msg, "\"kind\":\"unchanged\"") != null) saw_diag_unchanged = true;
        if (std.mem.indexOf(u8, msg, "\"id\":5") != null and std.mem.indexOf(u8, msg, "Adds two values.") != null) saw_resolved_doc = true;
        if (std.mem.indexOf(u8, msg, "\"id\":6") != null and std.mem.indexOf(u8, msg, "\": i32\"") == null) saw_no_var_hint = true;
    }

    try std.testing.expect(saw_w3_caps);
    try std.testing.expect(saw_decl);
    try std.testing.expect(saw_diag_full);
    try std.testing.expect(saw_diag_unchanged);
    try std.testing.expect(saw_resolved_doc);
    try std.testing.expect(saw_no_var_hint);
}

test "End-to-end LSP Wave 4: DiagnosticTag.unnecessary, clickable inlay hints, context.only organizeImports, unnest, create method, .zon documentSymbol" {
    const gpa = std.testing.allocator;

    var client_stream: std.ArrayList(u8) = .empty;
    defer client_stream.deinit(gpa);

    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/w4_e2e.zig","languageId":"zig","version":1,"text":"const b = @import(\"b.zig\");\nconst std = @import(\"std\");\nconst std = @import(\"std\");\npub const Item = extern struct { a: u8, b: u64 };\npub fn make() Item { return .{ .a = 1, .b = 2 }; }\npub fn use(alloc: std.mem.Allocator) void {\n    const it = make();\n    _ = it;\n    _ = alloc;\n}\n"}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/w4_unused.zig","languageId":"zig","version":1,"text":"pub fn f() void { const unused_x = 1; }\n"}}}
    );
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/build.zig.zon","languageId":"zig","version":1,"text":".{ .name = .app, .dependencies = .{ .dep_a = .{ .path = \"../a\" } } }\n"}}}
    );
    // 1. Hover on `Item` shows `*Layout*: size = 16, align = 8, padding = 7`
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///tmp/w4_e2e.zig"},"position":{"line":3,"character":11}}}
    );
    // 2. Clickable inlay hint on `const it = make();`
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/inlayHint","params":{"textDocument":{"uri":"file:///tmp/w4_e2e.zig"},"range":{"start":{"line":6,"character":0},"end":{"line":9,"character":0}}}}
    );
    // 3. Explicit `context.only: ["source.organizeImports"]` from line 9 deduplicates `std`
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":4,"method":"textDocument/codeAction","params":{"textDocument":{"uri":"file:///tmp/w4_e2e.zig"},"range":{"start":{"line":9,"character":0},"end":{"line":9,"character":1}},"context":{"diagnostics":[],"only":["source.organizeImports"]}}}
    );
    // 4. `.zon` hierarchical documentSymbol
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":5,"method":"textDocument/documentSymbol","params":{"textDocument":{"uri":"file:///tmp/build.zig.zon"}}}
    );
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"shutdown\",\"params\":null}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    var in_reader: Io.Reader = .fixed(client_stream.items);
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, null, &in_reader, &out_buf.writer, .{
        .enable_bsp_on_save = false,
    });
    defer srv.deinit();

    try srv.run();
    try std.testing.expectEqual(@as(u8, 0), srv.exitCode());

    var verify_reader: Io.Reader = .fixed(out_buf.written());
    var dummy_out: Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var vt = Transport.init(gpa, &verify_reader, &dummy_out.writer);
    defer vt.deinit();

    var saw_unnecessary_tag = false;
    var saw_layout_hover = false;
    var saw_clickable_inlay = false;
    var saw_org_dedup = false;
    var saw_zon_sym = false;

    while (try vt.readRawMessage(gpa)) |msg| {
        defer gpa.free(msg);
        if (std.mem.indexOf(u8, msg, "publishDiagnostics") != null and std.mem.indexOf(u8, msg, "\"tags\":[1]") != null) {
            saw_unnecessary_tag = true;
        }
        if (std.mem.indexOf(u8, msg, "\"id\":2") != null and std.mem.indexOf(u8, msg, "size = 16, align = 8, padding = 7") != null) {
            saw_layout_hover = true;
        }
        if (std.mem.indexOf(u8, msg, "\"id\":3") != null and
            std.mem.indexOf(u8, msg, "\"value\":\"Item\"") != null and
            std.mem.indexOf(u8, msg, "\"location\":") != null)
        {
            saw_clickable_inlay = true;
        }
        if (std.mem.indexOf(u8, msg, "\"id\":4") != null and std.mem.indexOf(u8, msg, "\"kind\":\"source.organizeImports\"") != null) {
            saw_org_dedup = true;
        }
        if (std.mem.indexOf(u8, msg, "\"id\":5") != null and std.mem.indexOf(u8, msg, "\"name\":\"dep_a\"") != null) {
            saw_zon_sym = true;
        }
    }

    try std.testing.expect(saw_unnecessary_tag);
    try std.testing.expect(saw_layout_hover);
    try std.testing.expect(saw_clickable_inlay);
    try std.testing.expect(saw_org_dedup);
    try std.testing.expect(saw_zon_sym);
}

test "End-to-end LSP: directory without build.zig stays alive cleanly in AST+ZIR mode" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const tmp_abs = try std.fs.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(tmp_abs);

    const file_abs = try std.fs.path.resolve(gpa, &.{ tmp_abs, "standalone.zig" });
    defer gpa.free(file_abs);
    try tmp.dir.writeFile(io, .{ .sub_path = "standalone.zig", .data = "pub fn f() void { const dead = 1; }\n" });

    const root_uri = try Transport.pathToUri(gpa, tmp_abs);
    defer gpa.free(root_uri);
    const file_uri = try Transport.pathToUri(gpa, file_abs);
    defer gpa.free(file_uri);

    var client_stream: std.ArrayList(u8) = .empty;
    defer client_stream.deinit(gpa);

    const init_msg = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"rootUri\":\"{s}\"}}}}",
        .{root_uri},
    );
    defer gpa.free(init_msg);
    try appendFrame(&client_stream, gpa, init_msg);
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");

    const open_msg = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\",\"languageId\":\"zig\",\"version\":1,\"text\":\"pub fn f() void {{ const dead = 1; }}\\n\"}}}}}}",
        .{file_uri},
    );
    defer gpa.free(open_msg);
    try appendFrame(&client_stream, gpa, open_msg);
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\",\"params\":null}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    var in_reader: Io.Reader = .fixed(client_stream.items);
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, io, &in_reader, &out_buf.writer, .{
        .enable_bsp_on_save = true,
    });
    defer srv.deinit();

    try srv.run();
    try std.testing.expectEqual(@as(u8, 0), srv.exitCode());
    try std.testing.expectEqual(@as(usize, 0), srv.bsp_sessions.items.len);

    var verify_reader: Io.Reader = .fixed(out_buf.written());
    var dummy_out: Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var vt = Transport.init(gpa, &verify_reader, &dummy_out.writer);
    defer vt.deinit();

    var saw_zir_diag = false;
    while (try vt.readRawMessage(gpa)) |msg| {
        defer gpa.free(msg);
        if (std.mem.indexOf(u8, msg, "publishDiagnostics") != null and
            std.mem.indexOf(u8, msg, "unused local constant") != null)
        {
            saw_zir_diag = true;
        }
    }
    try std.testing.expect(saw_zir_diag);
}

test "Server monorepo: compiler_diags partitioned per build root" {
    const gpa = std.testing.allocator;

    var in_reader: Io.Reader = .fixed("");
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, null, &in_reader, &out_buf.writer, .{
        .enable_bsp_on_save = false,
    });
    defer srv.deinit();

    // Populate subproject A diagnostics
    const diags_a = try gpa.alloc(BuildHost.CompilerDiagnostic, 1);
    diags_a[0] = .{
        .file_path = try gpa.dupe(u8, "/monorepo/pkg_a/src/a.zig"),
        .line = 1,
        .column = 1,
        .message = try gpa.dupe(u8, "error in pkg_a"),
    };
    srv.replaceCompilerDiagsForRoot("/monorepo/pkg_a", diags_a);

    // Populate subproject B diagnostics
    const diags_b = try gpa.alloc(BuildHost.CompilerDiagnostic, 1);
    diags_b[0] = .{
        .file_path = try gpa.dupe(u8, "/monorepo/pkg_b/src/b.zig"),
        .line = 2,
        .column = 3,
        .message = try gpa.dupe(u8, "error in pkg_b"),
    };
    srv.replaceCompilerDiagsForRoot("/monorepo/pkg_b", diags_b);

    try std.testing.expectEqual(@as(usize, 1), srv.compilerDiagsCountForRoot("/monorepo/pkg_a"));
    try std.testing.expectEqual(@as(usize, 1), srv.compilerDiagsCountForRoot("/monorepo/pkg_b"));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const both = try srv.allCompilerDiagsSlice(arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 2), both.len);

    // Clearing subproject B (e.g. clean save in pkg_b) must preserve subproject A's diagnostics!
    srv.replaceCompilerDiagsForRoot("/monorepo/pkg_b", &.{});
    try std.testing.expectEqual(@as(usize, 1), srv.compilerDiagsCountForRoot("/monorepo/pkg_a"));
    try std.testing.expectEqual(@as(usize, 0), srv.compilerDiagsCountForRoot("/monorepo/pkg_b"));

    const remaining = try srv.allCompilerDiagsSlice(arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 1), remaining.len);
    try std.testing.expectEqualStrings("error in pkg_a", remaining[0].message);
}

test "End-to-end LSP monorepo: didOpen warms nested subproject BSP graph in sorted order" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const mono_abs = try std.fs.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(mono_abs);

    // Monorepo root has NO build.zig; two nested subprojects `pkg_a` and `pkg_b` each have their own.
    try tmp.dir.createDirPath(io, "pkg_a/src");
    try tmp.dir.createDirPath(io, "pkg_b/src");
    const sub_build =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const helper = b.createModule(.{
        \\        .root_source_file = b.path("src/helper.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\    });
        \\    const exe = b.addExecutable(.{
        \\        .name = "app",
        \\        .root_module = b.createModule(.{
        \\            .root_source_file = b.path("src/main.zig"),
        \\            .target = target,
        \\            .optimize = optimize,
        \\            .imports = &.{.{ .name = "helper", .module = helper }},
        \\        }),
        \\    });
        \\    b.installArtifact(exe);
        \\}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg_a/build.zig", .data = sub_build });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg_a/src/helper.zig", .data = "pub const val_a: u32 = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg_a/src/main.zig", .data = "const h = @import(\"helper\");\npub fn main() void { _ = h.val_a; }\n" });

    try tmp.dir.writeFile(io, .{ .sub_path = "pkg_b/build.zig", .data = sub_build });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg_b/src/helper.zig", .data = "pub const val_b: u32 = 2;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg_b/src/main.zig", .data = "const h = @import(\"helper\");\npub fn main() void { _ = h.val_b; }\n" });

    const root_uri = try Transport.pathToUri(gpa, mono_abs);
    defer gpa.free(root_uri);

    const a_main_abs = try std.fs.path.resolve(gpa, &.{ mono_abs, "pkg_a", "src", "main.zig" });
    defer gpa.free(a_main_abs);
    const b_main_abs = try std.fs.path.resolve(gpa, &.{ mono_abs, "pkg_b", "src", "main.zig" });
    defer gpa.free(b_main_abs);

    const a_uri = try Transport.pathToUri(gpa, a_main_abs);
    defer gpa.free(a_uri);
    const b_uri = try Transport.pathToUri(gpa, b_main_abs);
    defer gpa.free(b_uri);

    var client_stream: std.ArrayList(u8) = .empty;
    defer client_stream.deinit(gpa);

    const init_msg = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"rootUri\":\"{s}\"}}}}",
        .{root_uri},
    );
    defer gpa.free(init_msg);
    try appendFrame(&client_stream, gpa, init_msg);
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");

    // Open `pkg_b` first, then `pkg_a`, with NO `didSave`!
    const open_b = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\",\"languageId\":\"zig\",\"version\":1,\"text\":\"const h = @import(\\\"helper\\\");\\npub fn main() void {{ _ = h.val_b; }}\\n\"}}}}}}",
        .{b_uri},
    );
    defer gpa.free(open_b);
    try appendFrame(&client_stream, gpa, open_b);

    const open_a = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\",\"languageId\":\"zig\",\"version\":1,\"text\":\"const h = @import(\\\"helper\\\");\\npub fn main() void {{ _ = h.val_a; }}\\n\"}}}}}}",
        .{a_uri},
    );
    defer gpa.free(open_a);
    try appendFrame(&client_stream, gpa, open_a);

    // Go-to-definition on `h.val_a` in `pkg_a/src/main.zig` must resolve to `pkg_a/src/helper.zig` immediately!
    const def_a = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/definition\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}},\"position\":{{\"line\":1,\"character\":28}}}}}}",
        .{a_uri},
    );
    defer gpa.free(def_a);
    try appendFrame(&client_stream, gpa, def_a);

    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\",\"params\":null}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    var in_reader: Io.Reader = .fixed(client_stream.items);
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, io, &in_reader, &out_buf.writer, .{
        .enable_bsp_on_save = true,
    });
    defer srv.deinit();

    try srv.run();
    try std.testing.expectEqual(@as(u8, 0), srv.exitCode());

    // Both subproject BSP slots warmed on `didOpen` and stored in canonical sorted order (`pkg_a` < `pkg_b`).
    try std.testing.expectEqual(@as(usize, 2), srv.bsp_sessions.items.len);
    try std.testing.expect(std.mem.endsWith(u8, srv.bsp_sessions.items[0].root_dir, "pkg_a"));
    try std.testing.expect(std.mem.endsWith(u8, srv.bsp_sessions.items[1].root_dir, "pkg_b"));

    var verify_reader: Io.Reader = .fixed(out_buf.written());
    var dummy_out: Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var vt = Transport.init(gpa, &verify_reader, &dummy_out.writer);
    defer vt.deinit();

    var saw_def_a = false;
    while (try vt.readRawMessage(gpa)) |msg| {
        defer gpa.free(msg);
        if (std.mem.indexOf(u8, msg, "\"id\":2") != null and
            std.mem.indexOf(u8, msg, "pkg_a/src/helper.zig") != null)
        {
            saw_def_a = true;
        }
    }
    try std.testing.expect(saw_def_a);
}
