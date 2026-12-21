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
const runtime = @import("server/runtime.zig");

const WorkerResult = runtime.WorkerResult;
const EventInbox = runtime.EventInbox;
const BspWorker = runtime.BspWorker;
const RefreshSpec = runtime.RefreshSpec;
const freeCompilerDiagSlice = runtime.freeCompilerDiagSlice;

const Server = @This();

pub const Options = struct {
    enable_bsp_on_save: bool = true,
    discover_toolchain: bool = true,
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

const RootState = struct {
    warmed: bool = false,
    epoch: u64 = 0,
    save_seq: u64 = 0,
    progress_token: ?u64 = null,
    diags: []BuildHost.CompilerDiagnostic = &.{},
};

const Lifecycle = enum {
    uninitialized,
    initializing,
    running,
    shutting_down,
    exited_clean,
    exited_abrupt,
};

gpa: Allocator,
io: ?Io,
transport: Transport,
workspace: Workspace,
config: Config = .{},

zig_exe: ?[]u8 = null,
lib_dir: ?[]u8 = null,
global_cache_dir: ?[]u8 = null,
lifecycle: Lifecycle = .uninitialized,
client_snippet_support: bool = false,
client_definition_link_support: bool = false,
client_declaration_link_support: bool = false,
client_type_definition_link_support: bool = false,
client_pull_diagnostics: bool = false,
client_diag_refresh_support: bool = false,
client_work_done_progress: bool = false,
client_hierarchical_document_symbol: bool = false,
client_document_symbol_kinds_mask: u32 = Features.lsp_baseline_symbol_kind_mask,
client_document_symbol_deprecated_tag: bool = false,
bsp_gen: u64 = 0,
config_epoch: u64 = 1,
next_server_req_id: i64 = 1,
next_progress_token: u64 = 1,

workspace_folders: std.ArrayList([]u8) = .empty,
roots: std.StringArrayHashMapUnmanaged(RootState) = .{},
saved_doc_hashes: std.AutoHashMapUnmanaged(Workspace.DocId, u64) = .empty,
published_closed_uris: std.StringHashMapUnmanaged(void) = .empty,
worker: ?*BspWorker = null,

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

    if (options.discover_toolchain) {
        if (io) |live_io| {
            if (BuildHost.discoverZigEnv(gpa, live_io, null)) |env_val| {
                var env = env_val;
                defer env.deinit(gpa);
                try ws.setStdDir(env.std_dir);
                zig_exe_owned = try gpa.dupe(u8, env.zig_exe);
                if (env.lib_dir.len > 0) lib_dir_owned = try gpa.dupe(u8, env.lib_dir);
                if (env.global_cache_dir.len > 0) global_cache_owned = try gpa.dupe(u8, env.global_cache_dir);
            } else |_| {}
        }
    }

    const worker_ptr: ?*BspWorker = if (io) |live_io| try BspWorker.start(gpa, live_io) else null;
    errdefer if (worker_ptr) |w| w.stopAndDestroy();

    return .{
        .gpa = gpa,
        .io = io,
        .transport = Transport.init(gpa, in, out),
        .workspace = ws,
        .config = .{ .enable_bsp_on_save = options.enable_bsp_on_save },
        .zig_exe = zig_exe_owned,
        .lib_dir = lib_dir_owned,
        .global_cache_dir = global_cache_owned,
        .worker = worker_ptr,
    };
}

pub fn deinit(self: *Server) void {
    if (self.worker) |w| {
        w.stopAndDestroy();
        self.worker = null;
    }
    for (self.roots.keys(), self.roots.values()) |k, *rs| {
        freeCompilerDiagSlice(self.gpa, rs.diags);
        self.gpa.free(k);
    }
    self.roots.deinit(self.gpa);
    for (self.workspace_folders.items) |f| self.gpa.free(f);
    self.workspace_folders.deinit(self.gpa);
    self.saved_doc_hashes.deinit(self.gpa);
    var pcu_it = self.published_closed_uris.keyIterator();
    while (pcu_it.next()) |k| self.gpa.free(k.*);
    self.published_closed_uris.deinit(self.gpa);
    self.config.deinit(self.gpa);
    if (self.zig_exe) |p| self.gpa.free(p);
    if (self.lib_dir) |p| self.gpa.free(p);
    if (self.global_cache_dir) |p| self.gpa.free(p);
    self.workspace.deinit();
    self.transport.deinit();
}

fn ensureRootState(self: *Server, root_dir: []const u8) ?*RootState {
    if (self.roots.getPtr(root_dir)) |ptr| return ptr;
    const dup = self.gpa.dupe(u8, root_dir) catch return null;
    self.roots.put(self.gpa, dup, .{}) catch {
        self.gpa.free(dup);
        return null;
    };
    return self.roots.getPtr(dup);
}

fn currentRootEpoch(self: *const Server, root_dir: []const u8) u64 {
    return if (self.roots.get(root_dir)) |rs| rs.epoch else 0;
}

fn bumpRootEpoch(self: *Server, root_dir: []const u8) u64 {
    const rs = self.ensureRootState(root_dir) orelse return 1;
    rs.epoch += 1;
    return rs.epoch;
}

fn currentRootSaveSeq(self: *const Server, root_dir: []const u8) u64 {
    return if (self.roots.get(root_dir)) |rs| rs.save_seq else 0;
}

fn bumpRootSaveSeq(self: *Server, root_dir: []const u8) u64 {
    const rs = self.ensureRootState(root_dir) orelse return 1;
    rs.save_seq += 1;
    return rs.save_seq;
}

fn beginWorkDoneProgress(self: *Server, title: []const u8, message: ?[]const u8) ?u64 {
    if (!self.client_work_done_progress) return null;
    const tok = self.next_progress_token;
    self.next_progress_token += 1;
    const req_id = self.next_server_req_id;
    self.next_server_req_id += 1;
    self.transport.writeRequest(.{ .integer = req_id }, "window/workDoneProgress/create", .{
        .token = tok,
    }) catch return null;
    self.transport.writeNotification("$/progress", .{
        .token = tok,
        .value = .{
            .kind = "begin",
            .title = title,
            .message = message,
        },
    }) catch {};
    return tok;
}

fn endWorkDoneProgress(self: *Server, token: ?u64, message: ?[]const u8) void {
    const tok = token orelse return;
    self.transport.writeNotification("$/progress", .{
        .token = tok,
        .value = .{
            .kind = "end",
            .message = message,
        },
    }) catch {};
}

fn startRootProgress(self: *Server, root_dir: []const u8, run_check: bool) void {
    if (!self.client_work_done_progress) return;
    if (self.roots.get(root_dir)) |rs| {
        if (rs.progress_token != null) return;
    }
    const title = if (run_check) "zig build check" else "zig build configure";
    const tok = self.beginWorkDoneProgress(title, std.Io.Dir.path.basename(root_dir)) orelse return;
    if (self.ensureRootState(root_dir)) |rs| {
        rs.progress_token = tok;
    } else {
        self.endWorkDoneProgress(tok, null);
    }
}

fn finishRootProgress(self: *Server, root_dir: []const u8) void {
    if (self.roots.getPtr(root_dir)) |rs| {
        if (rs.progress_token) |tok| {
            rs.progress_token = null;
            self.endWorkDoneProgress(tok, null);
        }
    }
}

fn finishAllRootProgress(self: *Server) void {
    for (self.roots.values()) |*rs| {
        if (rs.progress_token) |tok| {
            rs.progress_token = null;
            self.endWorkDoneProgress(tok, null);
        }
    }
}

fn purgeBuildRoot(self: *Server, del_root: []const u8) void {
    self.finishRootProgress(del_root);
    const next_epoch = self.bumpRootEpoch(del_root);
    if (self.roots.getPtr(del_root)) |rs| {
        rs.warmed = false;
        if (rs.diags.len > 0) {
            freeCompilerDiagSlice(self.gpa, rs.diags);
            rs.diags = &.{};
            self.bsp_gen += 1;
        }
    }
    if (self.worker) |w| w.enqueueRemoveRoot(del_root, next_epoch);
    _ = self.workspace.removeBuildRootModuleGraph(del_root) catch {};
}

fn emitBuildFailureNotice(
    self: *Server,
    arena: Allocator,
    diags: []const BuildHost.CompilerDiagnostic,
    stderr_msg: ?[]const u8,
) void {
    for (diags) |cd| {
        if (cd.file_path.len == 0 and cd.message.len > 0) {
            const text = arena.print("zig build: {s}", .{cd.message}) catch return;
            self.transport.writeNotification("window/showMessage", .{
                .type = @as(u8, 1),
                .message = text,
            }) catch {};
            return;
        }
    }
    if (diags.len == 0) {
        if (stderr_msg) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) {
                const first_line_end = std.mem.findScalar(u8, trimmed, '\n') orelse @min(trimmed.len, 240);
                const snippet = trimmed[0..@min(first_line_end, 240)];
                const text = arena.print("zig build failed: {s}", .{snippet}) catch return;
                self.transport.writeNotification("window/showMessage", .{
                    .type = @as(u8, 1),
                    .message = text,
                }) catch {};
            }
        }
    }
}

fn isDocDirtySinceSave(self: *const Server, doc: *const Workspace.Document) bool {
    if (!doc.is_open) return false;
    const saved_hash = self.saved_doc_hashes.get(doc.id) orelse return false;
    return doc.content_hash != saved_hash;
}

fn compilerDiagsMentionPath(self: *const Server, abs_path: []const u8) bool {
    for (self.roots.values()) |rs| {
        for (rs.diags) |cd| {
            if (std.mem.eql(u8, cd.file_path, abs_path)) return true;
        }
    }
    return false;
}

fn featureOptions(self: *const Server) Features.FeatureOptions {
    return .{
        .enable_snippets = self.config.enable_snippets and self.client_snippet_support,
        .inlay_hints_show_variable_type_hints = self.config.inlay_hints_show_variable_type_hints,
        .inlay_hints_show_parameter_name = self.config.inlay_hints_show_parameter_name,
        .inlay_hints_show_capture_types = self.config.inlay_hints_show_capture_types,
    };
}

fn hasToolchain(self: *const Server) bool {
    return self.zig_exe != null or self.config.zig_exe_path != null;
}

fn effectiveZigExe(self: *const Server) []const u8 {
    return self.config.zig_exe_path orelse self.zig_exe orelse "zig";
}

/// Returns LSP-compliant process exit code: 0 if `shutdown` was received before `exit`, 1 otherwise.
pub fn exitCode(self: *const Server) u8 {
    return switch (self.lifecycle) {
        .shutting_down, .exited_clean => 0,
        else => 1,
    };
}

fn hasAnyCompilerDiags(self: *const Server) bool {
    for (self.roots.values()) |rs| {
        if (rs.diags.len > 0) return true;
    }
    return false;
}

fn clearAllCompilerDiags(self: *Server) void {
    for (self.roots.values()) |*rs| {
        freeCompilerDiagSlice(self.gpa, rs.diags);
        rs.diags = &.{};
    }
    self.bsp_gen += 1;
}

/// Replaces compiler diagnostics for `root_dir` only, preserving diagnostics from
/// other subprojects in a monorepo. Takes ownership of `new_diags`.
fn replaceCompilerDiagsForRoot(
    self: *Server,
    root_dir: []const u8,
    new_diags: []BuildHost.CompilerDiagnostic,
) void {
    if (new_diags.len == 0) {
        if (self.roots.getPtr(root_dir)) |rs| {
            freeCompilerDiagSlice(self.gpa, rs.diags);
            rs.diags = &.{};
        }
        self.bsp_gen += 1;
        return;
    }
    const rs = self.ensureRootState(root_dir) orelse {
        freeCompilerDiagSlice(self.gpa, new_diags);
        return;
    };
    freeCompilerDiagSlice(self.gpa, rs.diags);
    rs.diags = new_diags;
    self.bsp_gen += 1;
}

fn compilerDiagsCountForRoot(self: *const Server, root_dir: []const u8) usize {
    return if (self.roots.get(root_dir)) |rs| rs.diags.len else 0;
}

fn allCompilerDiagsSlice(self: *const Server, arena: Allocator) Allocator.Error![]const BuildHost.CompilerDiagnostic {
    var single: ?[]const BuildHost.CompilerDiagnostic = null;
    var non_empty: usize = 0;
    var total: usize = 0;
    for (self.roots.values()) |rs| {
        if (rs.diags.len == 0) continue;
        single = rs.diags;
        non_empty += 1;
        total += rs.diags.len;
    }
    if (non_empty == 0) return &.{};
    if (non_empty == 1) return single.?;

    const flat = try arena.alloc(BuildHost.CompilerDiagnostic, total);
    var offset: usize = 0;
    for (self.roots.values()) |rs| {
        if (rs.diags.len == 0) continue;
        @memcpy(flat[offset .. offset + rs.diags.len], rs.diags);
        offset += rs.diags.len;
    }
    return flat;
}

/// Runs the single-writer LSP event loop until `exit` or EOF.
/// - In `.inline_sync` mode: reads directly with zero per-message heap allocations and reusable `req_arena`.
/// - In `.async_worker` mode: merges incoming LSP frames (from a thin reader thread) and completed
///   background BSP results onto one event queue so async diagnostics are pushed IMMEDIATELY even
///   while stdin is completely idle.
pub fn run(self: *Server) !void {
    var req_arena_state = std.heap.ArenaAllocator.init(self.gpa);
    defer req_arena_state.deinit();

    if (self.worker) |w| {
        try self.runEventDriven(w, &req_arena_state);
        return;
    }

    while (self.lifecycle != .exited_clean and self.lifecycle != .exited_abrupt) {
        const raw = (self.transport.readRawMessage() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        }) orelse break;

        try self.processRawMessage(req_arena_state.allocator(), raw);
        _ = req_arena_state.reset(.{ .retain_with_limit = 4 * 1024 * 1024 });
    }
}

const ReaderThreadCtx = struct {
    in: *Io.Reader,
    gpa: Allocator,
    inbox: *EventInbox,
};

fn stdinReaderThreadMain(ctx: ReaderThreadCtx) void {
    defer ctx.inbox.release();
    while (!ctx.inbox.isClosed()) {
        const maybe_raw = Transport.readMessageAlloc(ctx.in, ctx.gpa) catch |err| {
            ctx.inbox.pushEvent(.{ .lsp_read_err = err });
            return;
        };
        if (maybe_raw) |raw| {
            ctx.inbox.pushLspFrame(raw);
        } else {
            ctx.inbox.pushEvent(.lsp_eof);
            return;
        }
    }
}

fn runEventDriven(self: *Server, w: *BspWorker, req_arena_state: *std.heap.ArenaAllocator) !void {
    const inbox = w.inbox;
    inbox.reopenForRun();
    inbox.retain();
    var reader_thread = std.Thread.spawn(.{}, stdinReaderThreadMain, .{ReaderThreadCtx{
        .in = self.transport.in,
        .gpa = self.gpa,
        .inbox = inbox,
    }}) catch |err| {
        inbox.release();
        return err;
    };
    var reader_eof = false;
    defer {
        if (reader_eof or inbox.waitForReaderEof(50)) {
            reader_thread.join();
        } else {
            inbox.close();
            reader_thread.detach();
        }
    }

    while (self.lifecycle != .exited_clean and self.lifecycle != .exited_abrupt) {
        const ev = inbox.popEvent();
        const arena = req_arena_state.allocator();
        defer _ = req_arena_state.reset(.{ .retain_with_limit = 4 * 1024 * 1024 });

        switch (ev) {
            .lsp_frame => |raw| {
                defer self.gpa.free(raw);
                try self.processRawMessage(arena, raw);
            },
            .lsp_cancelled => |cid_val| {
                var cid = cid_val;
                defer cid.deinit(self.gpa);
                self.transport.writeError(cid.asRequestId(), .request_cancelled, "Request cancelled") catch {};
            },
            .bsp_result => |res_val| {
                var res = res_val;
                defer res.deinit(self.gpa);
                try self.applyWorkerResult(arena, &res);
            },
            .lsp_eof => {
                reader_eof = true;
                break;
            },
            .lsp_read_err => |err| {
                reader_eof = true;
                if (err == error.EndOfStream) break;
                return err;
            },
        }
    }
}

fn processRawMessage(self: *Server, arena: Allocator, raw: []const u8) !void {
    const val = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err| {
        if (err == error.OutOfMemory) {
            self.transport.writeError(null, .internal_error, "Out of memory") catch {};
        } else {
            try self.transport.writeError(null, .parse_error, "Invalid JSON");
        }
        return;
    };
    if (val != .object) {
        try self.transport.writeError(null, .invalid_request, "Message must be a JSON object");
        return;
    }
    const req_id: ?Transport.RequestId = if (val.object.get("id")) |id_v|
        Transport.RequestId.fromJson(id_v)
    else
        null;

    self.dispatch(arena, val.object, req_id) catch |err| switch (err) {
        error.WriteFailed => return err,
        else => {
            if (req_id) |id| {
                self.transport.writeError(id, .internal_error, @errorName(err)) catch {};
            }
        },
    };
}

/// Applies an epoch-fenced completed BSP snapshot on the single-writer main thread.
/// Silently drops stale results from superseded configs or deleted build roots.
fn applyWorkerResult(self: *Server, arena: Allocator, res: *WorkerResult) !void {
    switch (res.*) {
        .builtin_source => |b| {
            if (b.config_epoch != self.config_epoch) return;
            _ = self.workspace.setModuleSource("builtin", "/<zls-virtual>/builtin.zig", b.source) catch {};
        },
        .build_snapshot => |*snap| {
            if (snap.config_epoch != self.config_epoch) {
                self.finishRootProgress(snap.root_dir);
                return;
            }
            if (self.currentRootEpoch(snap.root_dir) != snap.root_epoch) {
                self.finishRootProgress(snap.root_dir);
                return;
            }

            self.applyBuildGraphForRoot(arena, snap.root_dir, snap.in_memory, snap.modules, snap.scoped_imports);
            const is_latest_save = snap.save_seq == self.currentRootSaveSeq(snap.root_dir);
            if (is_latest_save) {
                self.finishRootProgress(snap.root_dir);
            }
            if (snap.has_diagnostics and self.config.enable_bsp_on_save and is_latest_save) {
                self.emitBuildFailureNotice(arena, snap.diagnostics, snap.stderr_message);
                self.replaceCompilerDiagsForRoot(snap.root_dir, snap.diagnostics);
                snap.diagnostics = &.{};
                try self.notifyDiagnosticsUpdated(arena);
            }
        },
    }
}

fn dispatch(self: *Server, arena: Allocator, obj: std.json.ObjectMap, req_id: ?Transport.RequestId) !void {
    const method_val = obj.get("method") orelse return; // ignore client responses
    if (method_val != .string) {
        if (req_id) |id| try self.transport.writeError(id, .invalid_request, "Method must be a string");
        return;
    }
    const method = method_val.string;
    const params = obj.get("params");

    if (std.mem.eql(u8, method, "exit")) {
        self.lifecycle = if (self.lifecycle == .shutting_down) .exited_clean else .exited_abrupt;
        return;
    }

    if (std.mem.eql(u8, method, "$/cancelRequest") or std.mem.eql(u8, method, "$/setTrace")) {
        return;
    }

    if (std.mem.eql(u8, method, "initialize")) {
        if (self.lifecycle != .uninitialized) {
            if (req_id) |id| try self.transport.writeError(id, .invalid_request, "Server already initialized or shutting down");
            return;
        }
        try self.handleInitialize(arena, req_id, params);
        return;
    }

    if (self.lifecycle == .uninitialized) {
        if (req_id) |id| {
            try self.transport.writeError(id, .server_not_initialized, "Server has not been initialized");
        }
        return;
    }

    if (std.mem.eql(u8, method, "shutdown")) {
        if (self.lifecycle == .shutting_down) {
            if (req_id) |id| try self.transport.writeError(id, .invalid_request, "Server is already shutting down");
            return;
        }
        self.lifecycle = .shutting_down;
        // Proactively release persistent BSP child processes during shutdown.
        self.finishAllRootProgress();
        self.config_epoch += 1;
        if (self.worker) |w| w.enqueueResetAll(self.config_epoch);
        if (req_id) |id| try self.transport.writeResponse(id, null);
        return;
    }

    if (self.lifecycle == .shutting_down) {
        if (req_id) |id| {
            try self.transport.writeError(id, .invalid_request, "Server is shutting down");
        }
        return;
    }

    if (std.mem.eql(u8, method, "initialized")) {
        if (self.lifecycle != .initializing) return; // Ignore duplicate `initialized`
        self.lifecycle = .running;
        if (self.hasToolchain()) {
            if (self.worker) |w| w.enqueueFetchBuiltin(self.effectiveZigExe(), self.config_epoch);
        }
        self.refreshBuildGraph(false, null);
        if (self.io != null) {
            var budget: usize = 512;
            if (self.workspace_folders.items.len > 0) {
                for (self.workspace_folders.items) |folder| {
                    if (budget == 0) break;
                    const loaded = self.workspace.indexWorkspaceDir(folder, budget) catch 0;
                    budget -|= loaded;
                }
            } else if (self.workspace.rootPath()) |root| {
                _ = self.workspace.indexWorkspaceDir(root, budget) catch {};
            }
        }
        return;
    }

    if (self.lifecycle == .initializing) {
        if (req_id) |id| {
            try self.transport.writeError(id, .server_not_initialized, "Waiting for initialized notification");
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
            if (self.workspace.findByUri(uri)) |doc_id| {
                _ = self.saved_doc_hashes.remove(doc_id);
            }
            self.workspace.closeDocument(uri);
            if (!self.client_pull_diagnostics) {
                try self.transport.writeNotification("textDocument/publishDiagnostics", Transport.PublishDiagnosticsParams{
                    .uri = uri,
                    .diagnostics = &.{},
                });
            }
        }
        return;
    }
    if (std.mem.eql(u8, method, "workspace/didChangeWorkspaceFolders")) {
        try self.handleDidChangeWorkspaceFolders(arena, params);
        return;
    }
    if (std.mem.eql(u8, method, "workspace/didChangeConfiguration")) {
        try self.handleDidChangeConfiguration(arena, params);
        return;
    }
    if (std.mem.eql(u8, method, "workspace/didChangeWatchedFiles")) {
        try self.handleDidChangeWatchedFiles(arena, params);
        return;
    }

    // Requests requiring an id
    const id = req_id orelse return;

    if (std.mem.eql(u8, method, "textDocument/hover")) {
        const dp = (try self.requireDocPos(id, params, null)) orelse return;
        try self.transport.writeResponse(id, try Features.hover(arena, &self.workspace, dp.doc_id, dp.pos));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/definition") or std.mem.eql(u8, method, "textDocument/declaration")) {
        const want_link = if (std.mem.eql(u8, method, "textDocument/definition"))
            self.client_definition_link_support
        else
            self.client_declaration_link_support;
        if (want_link) {
            const dp = (try self.requireDocPos(id, params, &[_]Transport.LocationLink{})) orelse return;
            if (try Features.definitionLink(&self.workspace, dp.doc_id, dp.pos)) |link| {
                try self.transport.writeResponse(id, &[_]Transport.LocationLink{link});
            } else {
                try self.transport.writeResponse(id, &[_]Transport.LocationLink{});
            }
        } else {
            const dp = (try self.requireDocPos(id, params, &[_]Transport.Location{})) orelse return;
            if (try Features.definition(&self.workspace, dp.doc_id, dp.pos)) |loc| {
                try self.transport.writeResponse(id, &[_]Transport.Location{loc});
            } else {
                try self.transport.writeResponse(id, &[_]Transport.Location{});
            }
        }
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/typeDefinition")) {
        if (self.client_type_definition_link_support) {
            const dp = (try self.requireDocPos(id, params, &[_]Transport.LocationLink{})) orelse return;
            if (try Features.typeDefinitionLink(&self.workspace, dp.doc_id, dp.pos)) |link| {
                try self.transport.writeResponse(id, &[_]Transport.LocationLink{link});
            } else {
                try self.transport.writeResponse(id, &[_]Transport.LocationLink{});
            }
        } else {
            const dp = (try self.requireDocPos(id, params, &[_]Transport.Location{})) orelse return;
            if (try Features.typeDefinition(&self.workspace, dp.doc_id, dp.pos)) |loc| {
                try self.transport.writeResponse(id, &[_]Transport.Location{loc});
            } else {
                try self.transport.writeResponse(id, &[_]Transport.Location{});
            }
        }
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/completion")) {
        const dp = (try self.requireDocPos(id, params, Transport.CompletionList{ .items = &.{} })) orelse return;
        try self.transport.writeResponse(id, try Features.completion(arena, &self.workspace, dp.doc_id, dp.pos, self.featureOptions()));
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
        const dp = (try self.requireDocPos(id, params, null)) orelse return;
        try self.transport.writeResponse(id, try Features.signatureHelp(arena, &self.workspace, dp.doc_id, dp.pos));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/inlayHint")) {
        const dr = (try self.requireDocRange(id, params, &[_]Transport.InlayHint{})) orelse return;
        try self.transport.writeResponse(id, try Features.inlayHint(arena, &self.workspace, dr.doc_id, dr.range, self.featureOptions()));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/documentHighlight")) {
        const dp = (try self.requireDocPos(id, params, &[_]Transport.DocumentHighlight{})) orelse return;
        try self.transport.writeResponse(id, try Features.documentHighlight(arena, &self.workspace, dp.doc_id, dp.pos));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/foldingRange")) {
        const doc_id = (try self.requireDoc(id, params, &[_]Transport.FoldingRange{})) orelse return;
        try self.transport.writeResponse(id, try Features.foldingRange(arena, &self.workspace, doc_id));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/codeAction")) {
        const dr = (try self.requireDocRange(id, params, &[_]Transport.CodeAction{})) orelse return;
        const res = try Features.codeAction(arena, &self.workspace, dr.doc_id, dr.range, .{
            .diagnostics = try extractContextDiagnostics(arena, params),
            .only_kinds = try extractContextOnlyKinds(arena, params),
        });
        try self.transport.writeResponse(id, res);
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/documentSymbol")) {
        const doc_id = (try self.requireDoc(id, params, &[_]Transport.DocumentSymbol{})) orelse return;
        const sym_opts: Features.DocumentSymbolOptions = .{
            .supported_kinds_mask = self.client_document_symbol_kinds_mask,
            .support_deprecated_tag = self.client_document_symbol_deprecated_tag,
        };
        if (self.client_hierarchical_document_symbol) {
            try self.transport.writeResponse(id, try Features.documentSymbolsWithOptions(arena, &self.workspace, doc_id, sym_opts));
        } else {
            try self.transport.writeResponse(id, try Features.documentSymbolsFlat(arena, &self.workspace, doc_id, sym_opts));
        }
        return;
    }
    if (std.mem.eql(u8, method, "workspace/symbol")) {
        const query = jsonStringPath(params, &.{"query"}) orelse "";
        try self.transport.writeResponse(id, try Features.workspaceSymbols(arena, &self.workspace, query));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/references")) {
        const dp = (try self.requireDocPos(id, params, &[_]Transport.Location{})) orelse return;
        const include_decl = jsonBoolPath(params, &.{ "context", "includeDeclaration" }) orelse true;
        try self.transport.writeResponse(id, try Features.references(arena, &self.workspace, dp.doc_id, dp.pos, include_decl));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/prepareRename")) {
        const dp = (try self.requireDocPos(id, params, null)) orelse return;
        try self.transport.writeResponse(id, try Features.prepareRename(arena, &self.workspace, dp.doc_id, dp.pos));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/rename")) {
        const dp = (try self.requireDocPos(id, params, null)) orelse return;
        const new_name = jsonStringPath(params, &.{"newName"}) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing newName");
            return;
        };
        if (try Features.rename(arena, &self.workspace, dp.doc_id, dp.pos, new_name)) |files| {
            try self.transport.writeResponse(id, Transport.WorkspaceEdit{ .files = files });
        } else {
            try self.transport.writeResponse(id, null);
        }
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/formatting")) {
        const doc_id = (try self.requireDoc(id, params, null)) orelse return;
        try self.transport.writeResponse(id, try Features.formatting(arena, &self.workspace, doc_id));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/semanticTokens/full")) {
        const doc_id = (try self.requireDoc(id, params, Transport.SemanticTokens{ .data = &.{} })) orelse return;
        try self.transport.writeResponse(id, try Features.semanticTokens(arena, &self.workspace, doc_id));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/semanticTokens/range")) {
        const dr = (try self.requireDocRange(id, params, Transport.SemanticTokens{ .data = &.{} })) orelse return;
        try self.transport.writeResponse(id, try Features.semanticTokensRange(arena, &self.workspace, dr.doc_id, dr.range));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/selectionRange")) {
        const positions = try extractPositionsParam(arena, params);
        const doc_id = (try self.requireDoc(id, params, &[_]Transport.SelectionRange{})) orelse return;
        try self.transport.writeResponse(id, try Features.selectionRange(arena, &self.workspace, doc_id, positions));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/documentLink")) {
        const doc_id = (try self.requireDoc(id, params, &[_]Transport.DocumentLink{})) orelse return;
        try self.transport.writeResponse(id, try Features.documentLink(arena, &self.workspace, doc_id));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/codeLens")) {
        const doc_id = (try self.requireDoc(id, params, &[_]Transport.CodeLens{})) orelse return;
        try self.transport.writeResponse(id, try Features.codeLens(arena, &self.workspace, doc_id));
        return;
    }
    if (std.mem.eql(u8, method, "textDocument/prepareCallHierarchy")) {
        const dp = (try self.requireDocPos(id, params, &[_]Transport.CallHierarchyItem{})) orelse return;
        try self.transport.writeResponse(id, try Features.prepareCallHierarchy(arena, &self.workspace, dp.doc_id, dp.pos));
        return;
    }
    if (std.mem.eql(u8, method, "callHierarchy/incomingCalls")) {
        const item = extractCallHierarchyItemTarget(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing CallHierarchyItem");
            return;
        };
        const doc_id = self.workspace.findByUri(item.uri) orelse {
            try self.transport.writeResponse(id, &[_]Transport.CallHierarchyIncomingCall{});
            return;
        };
        try self.transport.writeResponse(id, try Features.incomingCalls(arena, &self.workspace, doc_id, item.pos));
        return;
    }
    if (std.mem.eql(u8, method, "callHierarchy/outgoingCalls")) {
        const item = extractCallHierarchyItemTarget(params) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing CallHierarchyItem");
            return;
        };
        const doc_id = self.workspace.findByUri(item.uri) orelse {
            try self.transport.writeResponse(id, &[_]Transport.CallHierarchyOutgoingCall{});
            return;
        };
        try self.transport.writeResponse(id, try Features.outgoingCalls(arena, &self.workspace, doc_id, item.pos));
        return;
    }
    if (std.mem.eql(u8, method, "workspace/executeCommand")) {
        const cmd = jsonStringPath(params, &.{"command"}) orelse {
            try self.transport.writeError(id, .invalid_params, "Missing command");
            return;
        };
        const args_items: []const std.json.Value = if (jsonGetPath(params, &.{"arguments"})) |av|
            (if (av == .array) av.array.items else &.{})
        else
            &.{};
        const target_path: ?[]const u8 = if (args_items.len >= 1 and args_items[0] == .string) blk: {
            const uri = args_items[0].string;
            if (self.workspace.findByUri(uri)) |doc_id| break :blk self.workspace.getDoc(doc_id).path;
            break :blk Transport.uriToPath(arena, uri) catch null;
        } else null;
        const test_filter: ?[]const u8 = if (args_items.len >= 2 and args_items[1] == .string and args_items[1].string.len > 0)
            args_items[1].string
        else
            null;
        try self.handleExecuteCommand(arena, id, cmd, target_path, test_filter);
        return;
    }

    try self.transport.writeError(id, .method_not_found, "Method not supported");
}

fn handleInitialize(self: *Server, arena: Allocator, req_id: ?Transport.RequestId, params: ?std.json.Value) !void {
    if (params) |p| {
        if (p == .object) {
            var root_set = false;
            if (p.object.get("rootUri")) |ru| {
                if (ru == .string and ru.string.len > 0) {
                    if (Transport.uriToPath(arena, ru.string)) |path| {
                        try self.workspace.setRootPath(path);
                        try self.addWorkspaceFolder(path);
                        root_set = true;
                    } else |_| {}
                }
            }
            if (!root_set) {
                if (p.object.get("rootPath")) |rp| {
                    if (rp == .string and rp.string.len > 0) {
                        try self.workspace.setRootPath(rp.string);
                        try self.addWorkspaceFolder(rp.string);
                        root_set = true;
                    }
                }
            }
            if (p.object.get("workspaceFolders")) |wf| {
                if (wf == .array) {
                    for (wf.array.items) |folder| {
                        if (folder != .object) continue;
                        if (folder.object.get("uri")) |u| {
                            if (u == .string and u.string.len > 0) {
                                const path = Transport.uriToPath(arena, u.string) catch continue;
                                try self.addWorkspaceFolder(path);
                                if (!root_set) {
                                    try self.workspace.setRootPath(path);
                                    root_set = true;
                                }
                            }
                        }
                    }
                }
            }
            // Negotiate client `snippetSupport`, pull-diagnostics, refreshSupport, and workDoneProgress.
            self.client_snippet_support = jsonBoolPath(p, &.{ "capabilities", "textDocument", "completion", "completionItem", "snippetSupport" }) orelse false;
            self.client_definition_link_support = jsonBoolPath(p, &.{ "capabilities", "textDocument", "definition", "linkSupport" }) orelse false;
            self.client_declaration_link_support = jsonBoolPath(p, &.{ "capabilities", "textDocument", "declaration", "linkSupport" }) orelse false;
            self.client_type_definition_link_support = jsonBoolPath(p, &.{ "capabilities", "textDocument", "typeDefinition", "linkSupport" }) orelse false;
            self.client_pull_diagnostics = if (jsonGetPath(p, &.{ "capabilities", "textDocument", "diagnostic" })) |d| d == .object else false;
            self.client_diag_refresh_support = jsonBoolPath(p, &.{ "capabilities", "workspace", "diagnostics", "refreshSupport" }) orelse false;
            self.client_work_done_progress = jsonBoolPath(p, &.{ "capabilities", "window", "workDoneProgress" }) orelse false;
            self.client_hierarchical_document_symbol = jsonBoolPath(p, &.{ "capabilities", "textDocument", "documentSymbol", "hierarchicalDocumentSymbolSupport" }) orelse false;
            self.client_document_symbol_kinds_mask = blk: {
                if (jsonGetPath(p, &.{ "capabilities", "textDocument", "documentSymbol", "symbolKind", "valueSet" })) |vs| {
                    if (vs == .array) {
                        var mask: u32 = 0;
                        for (vs.array.items) |item| {
                            if (item == .integer and item.integer >= 1 and item.integer <= 26) {
                                mask |= @as(u32, 1) << @intCast(item.integer);
                            }
                        }
                        break :blk if (mask != 0) mask else Features.lsp_baseline_symbol_kind_mask;
                    }
                }
                break :blk Features.lsp_baseline_symbol_kind_mask;
            };
            self.client_document_symbol_deprecated_tag = blk: {
                if (jsonGetPath(p, &.{ "capabilities", "textDocument", "documentSymbol", "tagSupport", "valueSet" })) |vs| {
                    if (vs == .array) {
                        for (vs.array.items) |item| {
                            if (item == .integer and item.integer == @backingInt(Transport.SymbolTag.deprecated)) {
                                break :blk true;
                            }
                        }
                    }
                }
                break :blk false;
            };
            // Apply optional `initializationOptions` into lean `Server.Config`.
            if (p.object.get("initializationOptions")) |init_opts| {
                const cfg_chg = try self.applyConfigJson(init_opts);
                if (cfg_chg.zig_exe_changed) {
                    self.refreshToolchainEnv();
                }
            }
        }
    }

    // Transition lifecycle ONLY after all fallible initialization steps succeed (prevents wedging).
    self.lifecycle = .initializing;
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
            .workspace = .{
                .workspaceFolders = .{
                    .supported = true,
                    .changeNotifications = true,
                },
            },
        },
        .serverInfo = .{
            .name = "zls",
            .version = build_options.version,
        },
    });
}

fn handleDidChangeWorkspaceFolders(self: *Server, arena: Allocator, params: ?std.json.Value) !void {
    const p = params orelse return;
    if (p != .object) return;
    const ev = p.object.get("event") orelse return;
    if (ev != .object) return;

    var any_removed = false;
    if (ev.object.get("removed")) |rem_v| {
        if (rem_v == .array) {
            for (rem_v.array.items) |folder| {
                if (folder != .object) continue;
                const u = folder.object.get("uri") orelse continue;
                if (u != .string or u.string.len == 0) continue;
                const path = Transport.uriToPath(arena, u.string) catch continue;
                const norm = std.Io.Dir.path.resolve(arena, &.{path}) catch path;

                var fi: usize = 0;
                while (fi < self.workspace_folders.items.len) {
                    if (std.mem.eql(u8, self.workspace_folders.items[fi], norm)) {
                        const old = self.workspace_folders.orderedRemove(fi);
                        self.gpa.free(old);
                        any_removed = true;
                    } else {
                        fi += 1;
                    }
                }

                // Tear down any BSP roots, module graphs, and diagnostics inside the removed folder.
                var roots_to_purge: std.ArrayList([]const u8) = .empty;
                for (self.roots.keys()) |k| {
                    if (Workspace.isPathUnderDir(k, norm)) {
                        try roots_to_purge.append(arena, try arena.dupe(u8, k));
                    }
                }
                try roots_to_purge.append(arena, norm);

                for (roots_to_purge.items) |del_root| {
                    self.purgeBuildRoot(del_root);
                }

                if (self.workspace.rootPath()) |cur_root| {
                    const norm_cur = std.Io.Dir.path.resolve(arena, &.{cur_root}) catch cur_root;
                    if (std.mem.eql(u8, norm_cur, norm)) {
                        if (self.workspace_folders.items.len > 0) {
                            try self.workspace.setRootPath(self.workspace_folders.items[0]);
                        }
                    }
                }
            }
        }
    }

    if (ev.object.get("added")) |add_v| {
        if (add_v == .array) {
            for (add_v.array.items) |folder| {
                if (folder != .object) continue;
                const u = folder.object.get("uri") orelse continue;
                if (u != .string or u.string.len == 0) continue;
                const path = Transport.uriToPath(arena, u.string) catch continue;
                try self.addWorkspaceFolder(path);
                if (self.workspace.rootPath() == null) {
                    try self.workspace.setRootPath(path);
                }
                if (self.io != null) {
                    _ = self.workspace.indexWorkspaceDir(path, 256) catch {};
                    self.refreshBuildGraph(false, path);
                }
            }
        }
    }

    if (any_removed) {
        try self.notifyDiagnosticsUpdated(arena);
    }
}

fn addWorkspaceFolder(self: *Server, raw_path: []const u8) !void {
    const norm = try std.Io.Dir.path.resolve(self.gpa, &.{raw_path});
    errdefer self.gpa.free(norm);
    for (self.workspace_folders.items) |existing| {
        if (std.mem.eql(u8, existing, norm)) {
            self.gpa.free(norm);
            return;
        }
    }
    try self.workspace_folders.append(self.gpa, norm);
}

fn isPathInsideWorkspace(self: *const Server, doc_path: []const u8) bool {
    if (self.workspace_folders.items.len == 0 and self.workspace.rootPath() == null) return true;
    const norm_doc = std.Io.Dir.path.resolve(self.gpa, &.{doc_path}) catch return false;
    defer self.gpa.free(norm_doc);
    for (self.workspace_folders.items) |folder| {
        if (Workspace.isPathUnderDir(norm_doc, folder)) return true;
    }
    if (self.workspace.rootPath()) |root| {
        const norm_root = std.Io.Dir.path.resolve(self.gpa, &.{root}) catch return false;
        defer self.gpa.free(norm_root);
        if (Workspace.isPathUnderDir(norm_doc, norm_root)) return true;
    }
    return false;
}

fn refreshToolchainEnv(self: *Server) void {
    const io = self.io orelse return;
    const exe = self.effectiveZigExe();
    if (BuildHost.discoverZigEnv(self.gpa, io, exe)) |env_val| {
        var env = env_val;
        defer env.deinit(self.gpa);
        self.workspace.setStdDir(env.std_dir) catch {};
        if (env.lib_dir.len > 0) {
            if (self.gpa.dupe(u8, env.lib_dir)) |dup| {
                if (self.lib_dir) |old| self.gpa.free(old);
                self.lib_dir = dup;
            } else |_| {}
        }
        if (env.global_cache_dir.len > 0) {
            if (self.gpa.dupe(u8, env.global_cache_dir)) |dup| {
                if (self.global_cache_dir) |old| self.gpa.free(old);
                self.global_cache_dir = dup;
            } else |_| {}
        }
    } else |_| {}
    if (self.worker) |w| {
        w.enqueueFetchBuiltin(exe, self.config_epoch);
    }
}

fn handleDidChangeWatchedFiles(self: *Server, arena: Allocator, params: ?std.json.Value) !void {
    const changes_v = jsonGetPath(params, &.{"changes"}) orelse return;
    if (changes_v != .array) return;

    const ManifestAction = struct {
        dir: []const u8,
        refresh_path: ?[]const u8,
    };
    var manifest_actions: std.ArrayList(ManifestAction) = .empty;
    var any_change = false;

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
        // Skip non-file:// URIs individually rather than aborting the whole batch.
        const abs_path = Transport.uriToPath(arena, uri_v.string) catch continue;
        self.workspace.handleWatchedFileChange(abs_path, kind) catch {};
        any_change = true;

        const base = std.Io.Dir.path.basename(abs_path);
        const is_build_zig = std.mem.eql(u8, base, "build.zig");
        if (is_build_zig or std.mem.eql(u8, base, "build.zig.zon")) {
            const dir = std.Io.Dir.path.dirname(abs_path) orelse abs_path;
            const norm = std.Io.Dir.path.resolve(arena, &.{dir}) catch dir;
            // Last action per build_root wins (preserves chronological event order!).
            var i: usize = 0;
            while (i < manifest_actions.items.len) {
                if (std.mem.eql(u8, manifest_actions.items[i].dir, norm)) {
                    _ = manifest_actions.orderedRemove(i);
                } else {
                    i += 1;
                }
            }
            try manifest_actions.append(arena, .{
                .dir = norm,
                .refresh_path = if (is_build_zig and kind == .deleted) null else abs_path,
            });
        }
    }

    for (manifest_actions.items) |act| {
        if (act.refresh_path) |mp| {
            if (self.io) |io| {
                if (self.resolveBuildRoot(io, mp)) |br| {
                    defer self.gpa.free(br);
                    _ = self.bumpRootSaveSeq(br);
                }
            }
            self.refreshBuildGraph(false, mp);
        } else {
            self.purgeBuildRoot(act.dir);
        }
    }

    if (any_change) {
        try self.notifyDiagnosticsUpdated(arena);
    }
}

const ConfigChange = struct {
    bsp_changed: bool = false,
    zig_exe_changed: bool = false,
    bsp_disabled: bool = false,
};

fn handleDidChangeConfiguration(self: *Server, arena: Allocator, params: ?std.json.Value) !void {
    const settings = jsonGetPath(params, &.{"settings"}) orelse return;
    const chg = try self.applyConfigJson(settings);
    if (chg.zig_exe_changed) {
        self.refreshToolchainEnv();
    }
    if (chg.bsp_changed) {
        self.finishAllRootProgress();
        self.config_epoch += 1;
        for (self.roots.values()) |*rs| rs.warmed = false;
        if (self.worker) |w| w.enqueueResetAll(self.config_epoch);
        if (self.hasAnyCompilerDiags()) self.clearAllCompilerDiags();
        self.workspace.clearAllBuildRootModuleGraphs() catch {};
        if (self.lifecycle == .running) {
            self.refreshBuildGraph(false, null);
            try self.notifyDiagnosticsUpdated(arena);
        }
    } else if (chg.bsp_disabled) {
        self.finishAllRootProgress();
        self.config_epoch += 1;
        if (self.worker) |w| w.purgeStaleResults(self.config_epoch);
        if (self.hasAnyCompilerDiags()) {
            self.clearAllCompilerDiags();
            try self.notifyDiagnosticsUpdated(arena);
        }
    }
}

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

/// Applies supported ZLS-compatible settings from either top-level JSON object or nested `zls` object.
/// Only flags `bsp_changed` when values genuinely differ, and supports `null`/`""` reset.
fn applyConfigJson(self: *Server, raw: std.json.Value) !ConfigChange {
    if (raw != .object) return .{};
    const obj = if (raw.object.get("zls")) |nested|
        (if (nested == .object) nested.object else raw.object)
    else
        raw.object;

    var chg: ConfigChange = .{};
    if (obj.get("zig_exe_path")) |v| {
        if (v == .null or (v == .string and v.string.len == 0)) {
            if (self.config.zig_exe_path) |old| {
                self.gpa.free(old);
                self.config.zig_exe_path = null;
                chg.bsp_changed = true;
                chg.zig_exe_changed = true;
            }
        } else if (v == .string) {
            if (!optStrEql(self.config.zig_exe_path, v.string)) {
                const dup = try self.gpa.dupe(u8, v.string);
                if (self.config.zig_exe_path) |old| self.gpa.free(old);
                self.config.zig_exe_path = dup;
                if (!optStrEql(self.zig_exe, v.string)) {
                    chg.bsp_changed = true;
                    chg.zig_exe_changed = true;
                }
            }
        }
    }
    if (obj.get("zig_lib_path")) |v| {
        if (v == .string and v.string.len > 0) {
            if (!optStrEql(self.lib_dir, v.string)) {
                const lib_dup = try self.gpa.dupe(u8, v.string);
                if (self.lib_dir) |old| self.gpa.free(old);
                self.lib_dir = lib_dup;
                const std_joined = try std.Io.Dir.path.join(self.gpa, &.{ v.string, "std" });
                defer self.gpa.free(std_joined);
                try self.workspace.setStdDir(std_joined);
                chg.bsp_changed = true;
            }
        }
    }
    const enable_bsp_val: ?std.json.Value = blk: {
        if (obj.get("enable_bsp_on_save")) |v| {
            if (v == .bool) break :blk v;
        }
        if (obj.get("enable_build_on_save")) |v| {
            if (v == .bool) break :blk v;
        }
        break :blk null;
    };
    if (enable_bsp_val) |v| {
        if (self.config.enable_bsp_on_save and !v.bool) {
            chg.bsp_disabled = true;
        }
        self.config.enable_bsp_on_save = v.bool;
    }
    if (obj.get("build_on_save_step")) |v| {
        const prev_effective = self.config.stepName();
        if (v == .null or (v == .string and v.string.len == 0)) {
            if (self.config.build_on_save_step) |old| {
                const was_non_default = !std.mem.eql(u8, old, "check");
                self.gpa.free(old);
                self.config.build_on_save_step = null;
                if (was_non_default) chg.bsp_changed = true;
            }
        } else if (v == .string) {
            if (!optStrEql(self.config.build_on_save_step, v.string)) {
                const effective_changed = !std.mem.eql(u8, prev_effective, v.string);
                const dup = try self.gpa.dupe(u8, v.string);
                if (self.config.build_on_save_step) |old| self.gpa.free(old);
                self.config.build_on_save_step = dup;
                if (effective_changed) chg.bsp_changed = true;
            }
        }
    }
    if (obj.get("build_on_save_args")) |v| {
        if (v == .null) {
            if (self.config.build_on_save_args.len > 0) {
                for (self.config.build_on_save_args) |a| self.gpa.free(a);
                self.gpa.free(self.config.build_on_save_args);
                self.config.build_on_save_args = &.{};
                chg.bsp_changed = true;
            }
        } else if (v == .array) {
            var next_args: std.ArrayList([]u8) = .empty;
            errdefer {
                for (next_args.items) |a| self.gpa.free(a);
                next_args.deinit(self.gpa);
            }
            try next_args.ensureTotalCapacity(self.gpa, v.array.items.len);
            for (v.array.items) |item| {
                if (item == .string) {
                    next_args.appendAssumeCapacity(try self.gpa.dupe(u8, item.string));
                }
            }
            var same = next_args.items.len == self.config.build_on_save_args.len;
            if (same) {
                for (next_args.items, self.config.build_on_save_args) |a, b| {
                    if (!std.mem.eql(u8, a, b)) {
                        same = false;
                        break;
                    }
                }
            }
            if (same) {
                for (next_args.items) |a| self.gpa.free(a);
                next_args.deinit(self.gpa);
            } else {
                for (self.config.build_on_save_args) |a| self.gpa.free(a);
                if (self.config.build_on_save_args.len > 0) self.gpa.free(self.config.build_on_save_args);
                self.config.build_on_save_args = try next_args.toOwnedSlice(self.gpa);
                chg.bsp_changed = true;
            }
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
    return chg;
}

/// Parses a ZLS-compatible JSON configuration payload (e.g. loaded from `--config-path`)
/// and applies recognized settings prior to serving LSP requests.
pub fn applyConfigJsonBytes(self: *Server, json_bytes: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, self.gpa, json_bytes, .{});
    defer parsed.deinit();

    const chg = try self.applyConfigJson(parsed.value);
    if (chg.zig_exe_changed and !optStrEql(self.zig_exe, self.effectiveZigExe())) {
        self.refreshToolchainEnv();
    }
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
                const rev_v = data_v.object.get("docRevision");
                if (did_v != null and idx_v != null and rev_v != null and
                    did_v.? == .integer and idx_v.? == .integer and rev_v.? == .integer)
                {
                    const doc_id_u32 = std.math.cast(u32, did_v.?.integer);
                    const decl_idx_u32 = std.math.cast(u32, idx_v.?.integer);
                    const doc_rev_u64 = std.math.cast(u64, rev_v.?.integer);
                    if (doc_id_u32 != null and decl_idx_u32 != null and doc_rev_u64 != null) {
                        if (try Features.completionItemResolve(
                            arena,
                            &self.workspace,
                            .{
                                .docId = doc_id_u32.?,
                                .declIndex = decl_idx_u32.?,
                                .docRevision = doc_rev_u64.?,
                            },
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
            .full = .{ .resultId = "0:0:0", .items = &.{} },
        });
        return;
    };
    const doc = self.workspace.getDoc(doc_id);
    // Include `workspace.currentRevision()` so inter-file changes invalidate `unchanged` (honoring `interFileDependencies: true`).
    const result_id = try arena.print("{d}:{d}:{d}", .{ self.workspace.currentRevision(), doc.revision, self.bsp_gen });

    if (jsonStringPath(params, &.{"previousResultId"})) |prev_id| {
        if (std.mem.eql(u8, prev_id, result_id)) {
            try self.transport.writeResponse(id, Transport.DocumentDiagnosticReport{
                .unchanged = .{ .resultId = result_id },
            });
            return;
        }
    }

    const compiler_diags: []const BuildHost.CompilerDiagnostic = if (self.isDocDirtySinceSave(doc))
        &.{}
    else
        try self.allCompilerDiagsSlice(arena);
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
    const doc = self.workspace.getDoc(doc_id);
    if (self.published_closed_uris.fetchRemove(doc.uri)) |kv| {
        self.gpa.free(kv.key);
    }
    const saved_hash: u64 = blk: {
        if (self.io) |io| {
            if (self.compilerDiagsMentionPath(doc.path)) {
                if (Io.Dir.cwd().readFileAlloc(io, doc.path, arena, .limited(Workspace.max_document_bytes))) |disk_bytes| {
                    break :blk std.hash.Wyhash.hash(0, disk_bytes);
                } else |_| {}
            }
        }
        break :blk doc.content_hash;
    };
    self.saved_doc_hashes.put(self.gpa, doc_id, saved_hash) catch {};
    self.ensureBuildGraphForPath(doc.path);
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
        const range: ?Transport.Range = if (item.object.get("range")) |rv| blk: {
            if (rv == .null) break :blk null;
            // Reject malformed incremental range rather than silently replacing the entire document!
            const parsed_range = parseRange(rv) orelse return;
            break :blk parsed_range;
        } else null;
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
    var saved_doc_id: ?Workspace.DocId = null;
    const saved_path: ?[]const u8 = if (saved_uri) |uri|
        (if (self.workspace.findByUri(uri)) |doc_id| blk: {
            saved_doc_id = doc_id;
            const doc = self.workspace.getDoc(doc_id);
            self.saved_doc_hashes.put(self.gpa, doc_id, doc.content_hash) catch {};
            break :blk doc.path;
        } else Transport.uriToPath(arena, uri) catch null)
    else
        null;

    if (self.config.enable_bsp_on_save) {
        if (self.io) |io| {
            if (self.resolveBuildRoot(io, saved_path)) |br| {
                defer self.gpa.free(br);
                _ = self.bumpRootSaveSeq(br);
            }
        }
        self.refreshBuildGraph(true, saved_path);
        return;
    }
    if (saved_doc_id) |doc_id| {
        try self.publishDiagnosticsFor(arena, doc_id);
    }
}

fn matchingWorkspaceFolder(self: *const Server, norm_target: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (self.workspace_folders.items) |folder| {
        if (Workspace.isPathUnderDir(norm_target, folder)) {
            if (best == null or folder.len > best.?.len) {
                best = folder;
            }
        }
    }
    return best orelse self.workspace.rootPath();
}

/// Resolves the normalized nearest enclosing directory containing `build.zig`.
/// Returns `null` when no `build.zig` exists (standalone files / non-project dirs stay in AST+ZIR mode).
fn resolveBuildRoot(self: *const Server, io: Io, target_path: ?[]const u8) ?[]u8 {
    if (target_path) |tp| {
        const norm_tp = if (std.Io.Dir.path.isAbsolute(tp))
            std.Io.Dir.path.resolve(self.gpa, &.{tp}) catch null
        else
            null;
        defer if (norm_tp) |p| self.gpa.free(p);
        const stop_dir = self.matchingWorkspaceFolder(norm_tp orelse tp);
        if (BuildHost.findNearestBuildRoot(self.gpa, io, tp, stop_dir)) |found| {
            if (found) |dir| return dir;
        } else |_| {}
        if (stop_dir != null) return null;
    }
    if (self.workspace.rootPath()) |root| {
        if (BuildHost.hasBuildZig(self.gpa, io, root)) {
            return std.Io.Dir.path.resolve(self.gpa, &.{root}) catch null;
        }
    }
    for (self.workspace_folders.items) |folder| {
        if (BuildHost.hasBuildZig(self.gpa, io, folder)) {
            return std.Io.Dir.path.resolve(self.gpa, &.{folder}) catch null;
        }
    }
    return null;
}

/// On `textDocument/didOpen`, warms a monorepo subproject's BSP module graph once when
/// its nearest `build.zig` has not yet been warmed.
fn ensureBuildGraphForPath(self: *Server, doc_path: []const u8) void {
    const io = self.io orelse return;
    if (!std.mem.endsWith(u8, doc_path, ".zig") and !std.mem.endsWith(u8, doc_path, ".zon")) return;
    if (!self.isPathInsideWorkspace(doc_path)) return;

    const build_root = self.resolveBuildRoot(io, doc_path) orelse return;
    defer self.gpa.free(build_root);

    if (self.roots.get(build_root)) |rs| {
        if (rs.warmed) return;
    }
    self.refreshBuildGraph(false, doc_path);
}

fn makeRefreshSpec(self: *const Server, build_root: []const u8, run_check: bool, force_restart: bool) RefreshSpec {
    return .{
        .build_root = build_root,
        .zig_exe = self.effectiveZigExe(),
        .lib_dir = self.lib_dir,
        .global_cache_dir = self.global_cache_dir,
        .step_name = self.config.stepName(),
        .build_args = @ptrCast(self.config.build_on_save_args),
        .run_check = run_check,
        .force_restart = force_restart,
        .config_epoch = self.config_epoch,
        .root_epoch = self.currentRootEpoch(build_root),
        .save_seq = self.currentRootSaveSeq(build_root),
    };
}

fn refreshBuildGraph(self: *Server, run_check: bool, saved_path: ?[]const u8) void {
    const io = self.io orelse return;
    const w = self.worker orelse return;
    if (!self.hasToolchain()) return;
    const build_root = self.resolveBuildRoot(io, saved_path) orelse return;
    defer self.gpa.free(build_root);

    const build_manifest_changed = if (saved_path) |p| blk: {
        const base = std.Io.Dir.path.basename(p);
        break :blk std.mem.eql(u8, base, "build.zig") or std.mem.eql(u8, base, "build.zig.zon");
    } else false;

    if (w.enqueueRefreshGraph(self.makeRefreshSpec(build_root, run_check, build_manifest_changed))) {
        if (self.ensureRootState(build_root)) |rs| rs.warmed = true;
        self.startRootProgress(build_root, run_check);
    }
}

fn applyBuildGraphForRoot(
    self: *Server,
    arena: Allocator,
    root_dir: []const u8,
    in_memory: []const BuildHost.InMemoryModule,
    modules: []const BuildHost.ModuleInfo,
    scoped_imports: []const BuildHost.ScopedModuleImport,
) void {
    const im_in = arena.alloc(Workspace.InMemoryModuleInput, in_memory.len) catch return;
    for (in_memory, 0..) |im, i| {
        im_in[i] = .{ .name = im.name, .virtual_path = im.virtual_path, .source = im.source };
    }
    const mod_in = arena.alloc(Workspace.ModuleRootInput, modules.len) catch return;
    for (modules, 0..) |m, i| {
        mod_in[i] = .{ .name = m.name, .root_source_path = m.root_source_path };
    }
    const edge_in = arena.alloc(Workspace.ScopedImportInput, scoped_imports.len) catch return;
    for (scoped_imports, 0..) |e, i| {
        edge_in[i] = .{
            .owner_root_path = e.owner_root_path,
            .import_name = e.import_name,
            .target_root_path = e.target_root_path,
        };
    }

    _ = self.workspace.setBuildRootModuleGraph(root_dir, im_in, mod_in, edge_in) catch {};
}

fn notifyDiagnosticsUpdated(self: *Server, arena: Allocator) !void {
    if (self.client_pull_diagnostics) {
        if (self.client_diag_refresh_support) {
            const req_id = self.next_server_req_id;
            self.next_server_req_id += 1;
            try self.transport.writeRequest(.{ .integer = req_id }, "workspace/diagnostic/refresh", null);
        }
        return;
    }
    try self.publishDiagnosticsForAllOpenDocs(arena);
}

fn publishDiagnosticsForAllOpenDocs(self: *Server, arena: Allocator) !void {
    if (self.client_pull_diagnostics) return;
    const compiler_diags = try self.allCompilerDiagsSlice(arena);
    var open_paths: std.StringHashMapUnmanaged(void) = .empty;
    const total_docs = self.workspace.docCount();
    for (0..total_docs) |di| {
        const doc = self.workspace.getDoc(self.workspace.docIdAt(di));
        if (doc.is_open) {
            try open_paths.put(arena, doc.path, {});
            try self.publishDiagnosticsWithSlice(arena, doc.id, compiler_diags);
        }
    }

    // Publish compiler diagnostics for closed files (e.g. broken unopened `build.zig` or closed modules)
    // and clear any previously-published closed file URIs whose errors have resolved.
    var closed_by_uri: std.StringArrayHashMapUnmanaged(std.ArrayList(Transport.Diagnostic)) = .empty;
    for (compiler_diags) |cd| {
        if (cd.file_path.len == 0 or open_paths.contains(cd.file_path)) continue;
        const maybe_doc: ?*const Workspace.Document = if (self.workspace.findByPath(cd.file_path)) |did|
            self.workspace.getDoc(did)
        else
            null;
        const uri = if (maybe_doc) |d| d.uri else (Transport.pathToUri(arena, cd.file_path) catch continue);
        const gop = try closed_by_uri.getOrPut(arena, uri);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(arena, try Features.compilerDiagToLsp(arena, &self.workspace, maybe_doc, uri, cd));
    }

    for (closed_by_uri.keys(), closed_by_uri.values()) |uri, diags_list| {
        try self.transport.writeNotification("textDocument/publishDiagnostics", Transport.PublishDiagnosticsParams{
            .uri = uri,
            .diagnostics = diags_list.items,
        });
        if (!self.published_closed_uris.contains(uri)) {
            if (self.gpa.dupe(u8, uri)) |dup| {
                self.published_closed_uris.put(self.gpa, dup, {}) catch self.gpa.free(dup);
            } else |_| {}
        }
    }

    var stale_uris: std.ArrayList([]const u8) = .empty;
    var pcu_it = self.published_closed_uris.keyIterator();
    while (pcu_it.next()) |k| {
        if (!closed_by_uri.contains(k.*)) try stale_uris.append(arena, k.*);
    }
    for (stale_uris.items) |stale_uri| {
        if (self.published_closed_uris.fetchRemove(stale_uri)) |kv| {
            defer self.gpa.free(kv.key);
            if (self.workspace.findByUri(kv.key)) |did| {
                if (self.workspace.getDoc(did).is_open) continue;
            }
            try self.transport.writeNotification("textDocument/publishDiagnostics", Transport.PublishDiagnosticsParams{
                .uri = kv.key,
                .diagnostics = &.{},
            });
        }
    }
}

fn publishDiagnosticsFor(self: *Server, arena: Allocator, doc_id: Workspace.DocId) !void {
    if (self.client_pull_diagnostics) return;
    const compiler_diags = try self.allCompilerDiagsSlice(arena);
    try self.publishDiagnosticsWithSlice(arena, doc_id, compiler_diags);
}

fn publishDiagnosticsWithSlice(
    self: *Server,
    arena: Allocator,
    doc_id: Workspace.DocId,
    compiler_diags: []const BuildHost.CompilerDiagnostic,
) !void {
    const doc = self.workspace.getDoc(doc_id);
    const effective_bsp: []const BuildHost.CompilerDiagnostic = if (self.isDocDirtySinceSave(doc))
        &.{}
    else
        compiler_diags;
    const diags = try Features.diagnostics(arena, &self.workspace, doc_id, effective_bsp);
    try self.transport.writeNotification("textDocument/publishDiagnostics", Transport.PublishDiagnosticsParams{
        .uri = doc.uri,
        .version = doc.version,
        .diagnostics = diags,
    });
}

fn handleExecuteCommand(
    self: *Server,
    arena: Allocator,
    id: Transport.RequestId,
    cmd: []const u8,
    target_path: ?[]const u8,
    test_filter: ?[]const u8,
) !void {
    const is_test = std.mem.eql(u8, cmd, "zls.runTest");
    const is_check = std.mem.eql(u8, cmd, "zls.runCheck");
    if (!is_test and !is_check) {
        try self.transport.writeError(id, .invalid_params, "Unknown command");
        return;
    }

    var ok = false;
    var duration_ms: f64 = 0.0;
    var diag_count: usize = 0;
    if (self.io) |io| {
        const zig_exe = self.effectiveZigExe();
        const prog_tok = self.beginWorkDoneProgress(cmd, if (test_filter) |f| f else null);
        defer self.endWorkDoneProgress(prog_tok, null);

        if (self.resolveBuildRoot(io, target_path)) |root| {
            defer self.gpa.free(root);
            var outcome = if (self.worker) |w|
                w.runCommandSync(self.makeRefreshSpec(root, !is_test, false), is_test, test_filter)
            else
                runtime.BspCommandOutcome{};
            defer outcome.deinit(self.gpa);
            ok = outcome.ok;
            duration_ms = outcome.duration_ms;
            if (outcome.snapshot) |*snap| {
                self.applyBuildGraphForRoot(arena, snap.root_dir, snap.in_memory, snap.modules, snap.scoped_imports);
                if (snap.has_diagnostics) {
                    if (!ok) {
                        self.emitBuildFailureNotice(arena, snap.diagnostics, snap.stderr_message);
                    }
                    self.replaceCompilerDiagsForRoot(snap.root_dir, snap.diagnostics);
                    snap.diagnostics = &.{};
                }
            }
            diag_count = self.compilerDiagsCountForRoot(root);
            try self.notifyDiagnosticsUpdated(arena);
        } else if (target_path) |tp| {
            // Standalone `.zig` file without `build.zig`: invoke `zig test` / `zig ast-check` directly.
            const t0 = Io.Timestamp.now(io, .awake);
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.append(arena, zig_exe);
            if (is_test) {
                try argv.append(arena, "test");
                if (test_filter) |f| {
                    try argv.append(arena, "--test-filter");
                    try argv.append(arena, f);
                }
            } else {
                try argv.append(arena, "ast-check");
            }
            try argv.append(arena, tp);

            if (std.process.run(self.gpa, io, .{
                .argv = argv.items,
                .stdout_limit = .limited(256 * 1024),
                .stderr_limit = .limited(256 * 1024),
            })) |res| {
                defer self.gpa.free(res.stdout);
                defer self.gpa.free(res.stderr);
                const t1 = Io.Timestamp.now(io, .awake);
                const ns = t0.durationTo(t1).nanoseconds;
                duration_ms = if (ns > 0) @as(f64, @floatFromInt(ns)) / 1_000_000.0 else 0.0;
                ok = switch (res.term) {
                    .exited => |code| code == 0,
                    else => false,
                };
                if (!ok and res.stderr.len > 0) {
                    self.emitBuildFailureNotice(arena, &.{}, res.stderr);
                }
            } else |_| {}
        }
    }

    try self.transport.writeResponse(id, .{
        .ok = ok,
        .command = cmd,
        .diagnostics = diag_count,
        .durationMs = duration_ms,
    });
}

// -----------------------------------------------------------------------------
// Parameter Helpers
// -----------------------------------------------------------------------------

const DocPos = struct { doc_id: Workspace.DocId, pos: Transport.Position };
const DocRange = struct { doc_id: Workspace.DocId, range: Transport.Range };

fn requireDoc(self: *Server, id: Transport.RequestId, params: ?std.json.Value, empty_reply: anytype) !?Workspace.DocId {
    const uri = extractUriFromTextDocParam(params) orelse {
        try self.transport.writeError(id, .invalid_params, "Missing textDocument.uri");
        return null;
    };
    return self.workspace.findByUri(uri) orelse {
        try self.transport.writeResponse(id, empty_reply);
        return null;
    };
}

fn requireDocPos(self: *Server, id: Transport.RequestId, params: ?std.json.Value, empty_reply: anytype) !?DocPos {
    const loc = extractTextDocPosition(params) orelse {
        try self.transport.writeError(id, .invalid_params, "Missing textDocument/position");
        return null;
    };
    const doc_id = self.workspace.findByUri(loc.uri) orelse {
        try self.transport.writeResponse(id, empty_reply);
        return null;
    };
    return .{ .doc_id = doc_id, .pos = loc.pos };
}

fn requireDocRange(self: *Server, id: Transport.RequestId, params: ?std.json.Value, empty_reply: anytype) !?DocRange {
    const uri = extractUriFromTextDocParam(params) orelse {
        try self.transport.writeError(id, .invalid_params, "Missing textDocument.uri");
        return null;
    };
    const range = extractRangeParam(params) orelse {
        try self.transport.writeError(id, .invalid_params, "Missing range");
        return null;
    };
    const doc_id = self.workspace.findByUri(uri) orelse {
        try self.transport.writeResponse(id, empty_reply);
        return null;
    };
    return .{ .doc_id = doc_id, .range = range };
}

fn jsonGetPath(root: ?std.json.Value, path: []const []const u8) ?std.json.Value {
    var cur = root orelse return null;
    for (path) |seg| {
        if (cur != .object) return null;
        cur = cur.object.get(seg) orelse return null;
    }
    return cur;
}

fn jsonBoolPath(root: ?std.json.Value, path: []const []const u8) ?bool {
    const v = jsonGetPath(root, path) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn jsonStringPath(root: ?std.json.Value, path: []const []const u8) ?[]const u8 {
    const v = jsonGetPath(root, path) orelse return null;
    return if (v == .string) v.string else null;
}

fn extractPositionsParam(arena: Allocator, params: ?std.json.Value) ![]Transport.Position {
    const arr = jsonGetPath(params, &.{"positions"}) orelse return &.{};
    if (arr != .array) return &.{};
    var out: std.ArrayList(Transport.Position) = .empty;
    for (arr.array.items) |item| {
        if (parsePosition(item)) |pos| try out.append(arena, pos);
    }
    return out.items;
}

fn extractCallHierarchyItemTarget(params: ?std.json.Value) ?TextDocPos {
    const item = jsonGetPath(params, &.{"item"}) orelse return null;
    if (item != .object) return null;
    const uri = jsonStringPath(item, &.{"uri"}) orelse return null;
    const sel_v = item.object.get("selectionRange") orelse item.object.get("range") orelse return null;
    const range = parseRange(sel_v) orelse return null;
    return .{ .uri = uri, .pos = range.start };
}

fn extractRangeParam(params: ?std.json.Value) ?Transport.Range {
    return parseRange(jsonGetPath(params, &.{"range"}) orelse return null);
}

fn extractContextOnlyKinds(arena: Allocator, params: ?std.json.Value) ![]const []const u8 {
    const arr = jsonGetPath(params, &.{ "context", "only" }) orelse return &.{};
    if (arr != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (arr.array.items) |item| {
        if (item == .string) try out.append(arena, item.string);
    }
    return out.items;
}

fn extractContextDiagnostics(arena: Allocator, params: ?std.json.Value) ![]Transport.Diagnostic {
    const arr = jsonGetPath(params, &.{ "context", "diagnostics" }) orelse return &.{};
    if (arr != .array) return &.{};
    var out: std.ArrayList(Transport.Diagnostic) = .empty;
    for (arr.array.items) |item| {
        if (item != .object) continue;
        const rv = item.object.get("range") orelse continue;
        const msg = jsonStringPath(item, &.{"message"}) orelse continue;
        const range = parseRange(rv) orelse continue;
        try out.append(arena, .{
            .range = range,
            .source = jsonStringPath(item, &.{"source"}) orelse "zls",
            .message = msg,
        });
    }
    return out.items;
}

fn extractUriFromTextDocParam(params: ?std.json.Value) ?[]const u8 {
    return jsonStringPath(params, &.{ "textDocument", "uri" });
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
    const line = std.math.cast(u32, line_v.integer) orelse return null;
    const character = std.math.cast(u32, char_v.integer) orelse return null;
    return .{
        .line = line,
        .character = character,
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
    try buf.print(gpa, "Content-Length: {d}\r\n\r\n{s}", .{ json_body.len, json_body });
}

/// Reusable deterministic pipe reader for async `Server.run()` tests:
/// - Streams initial frames, then blocks until `closePipe()` (with a bounded timeout so regressions never hang CI).
/// - Signals `waitUntilBlocked()` so producer threads never rely on blind `sleep(...)`.
const TestPipeReader = struct {
    io: Io,
    data: []const u8,
    pos: usize = 0,
    timeout_ms: u32 = 30_000,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    blocked: bool = false,
    allow_eof: bool = false,
    reader: Io.Reader,

    fn streamFn(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *@This() = @fieldParentPtr("reader", r);
        if (self.pos < self.data.len) {
            const rem = self.data[self.pos..];
            const n = @min(rem.len, limit.toInt() orelse rem.len);
            try w.writeAll(rem[0..n]);
            self.pos += n;
            return n;
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.blocked = true;
        self.cond.broadcast(self.io);
        const deadline: Io.Timeout = .{ .deadline = .fromNow(self.io, .{
            .raw = .fromMilliseconds(self.timeout_ms),
            .clock = .awake,
        }) };
        while (!self.allow_eof) {
            self.cond.waitTimeout(self.io, &self.mutex, deadline) catch break;
        }
        return error.EndOfStream;
    }

    fn waitUntilBlocked(self: *TestPipeReader, timeout_ms: u32) bool {
        const deadline: Io.Timeout = .{ .deadline = .fromNow(self.io, .{
            .raw = .fromMilliseconds(timeout_ms),
            .clock = .awake,
        }) };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.blocked and !self.allow_eof) {
            self.cond.waitTimeout(self.io, &self.mutex, deadline) catch return false;
        }
        return self.blocked;
    }

    fn closePipe(self: *TestPipeReader) void {
        self.mutex.lockUncancelable(self.io);
        self.allow_eof = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }
};

/// Structured in-memory LSP session harness that parses every emitted JSON-RPC frame into `std.json.Value`.
const LspTestSession = struct {
    gpa: Allocator,
    arena_state: std.heap.ArenaAllocator,
    frames: std.ArrayList(u8) = .empty,
    parsed_msgs: std.ArrayList(std.json.Value) = .empty,
    exit_code: u8 = 0,

    fn init(gpa: Allocator) LspTestSession {
        return .{
            .gpa = gpa,
            .arena_state = std.heap.ArenaAllocator.init(gpa),
        };
    }

    fn deinit(self: *LspTestSession) void {
        self.frames.deinit(self.gpa);
        self.parsed_msgs.deinit(self.gpa);
        self.arena_state.deinit();
    }

    fn sendRaw(self: *LspTestSession, json_body: []const u8) !void {
        try appendFrame(&self.frames, self.gpa, json_body);
    }

    fn run(self: *LspTestSession, io: ?Io, opts: Options) !void {
        var in_reader: Io.Reader = .fixed(self.frames.items);
        var out_buf: Io.Writer.Allocating = .init(self.gpa);
        defer out_buf.deinit();

        var srv = try Server.init(self.gpa, io, &in_reader, &out_buf.writer, opts);
        defer srv.deinit();
        try srv.run();
        self.exit_code = srv.exitCode();

        var verify_r: Io.Reader = .fixed(out_buf.written());
        const arena = self.arena_state.allocator();
        while (try Transport.readMessageAlloc(&verify_r, arena)) |raw| {
            try self.parsed_msgs.append(self.gpa, try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}));
        }
    }

    fn responseById(self: *const LspTestSession, id: i64) ?std.json.ObjectMap {
        for (self.parsed_msgs.items) |msg| {
            if (msg != .object) continue;
            const id_val = msg.object.get("id") orelse continue;
            if (id_val == .integer and id_val.integer == id) return msg.object;
        }
        return null;
    }

    fn lastNotificationParams(self: *const LspTestSession, method: []const u8) ?std.json.Value {
        var found: ?std.json.Value = null;
        for (self.parsed_msgs.items) |msg| {
            if (msg != .object) continue;
            if (msg.object.get("id") != null) continue;
            const m = msg.object.get("method") orelse continue;
            if (m == .string and std.mem.eql(u8, m.string, method)) {
                found = msg.object.get("params");
            }
        }
        return found;
    }
};

const TriggerWriter = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,
    pipe: *TestPipeReader,
    on_write: *const fn (*TriggerWriter) void,
    saw_hover: bool = false,
    saw_comp: bool = false,
    saw_bsp_diag: bool = false,
    hover_before_bsp: bool = false,
    comp_before_bsp: bool = false,
    writer: Io.Writer,

    fn drainFn(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *TriggerWriter = @fieldParentPtr("writer", w);
        var total: usize = 0;
        const buffered = w.buffered();
        if (buffered.len > 0) {
            self.buf.appendSlice(self.gpa, buffered) catch return error.WriteFailed;
            _ = w.consumeAll();
        }
        for (data[0 .. data.len - 1]) |s| {
            self.buf.appendSlice(self.gpa, s) catch return error.WriteFailed;
            total += s.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            self.buf.appendSlice(self.gpa, last) catch return error.WriteFailed;
            total += last.len;
        }
        self.on_write(self);
        return total;
    }
};

test {
    std.testing.refAllDecls(runtime);
}

test "Server LSP lifecycle: state machine rejections, capabilities, workspaceFolders fallback, and exit codes" {
    const gpa = std.testing.allocator;

    // 1. Pre-init (-32002), rootUri:null -> workspaceFolders[0], dup init (-32600), pre-initialized (-32002),
    //    dup initialized ignored, post-shutdown (-32600), dup shutdown (-32600), clean exit (0).
    {
        var sess = LspTestSession.init(gpa);
        defer sess.deinit();

        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"textDocument/hover\",\"params\":{}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"rootUri\":null,\"workspaceFolders\":[{\"uri\":\"file:///tmp/r3_root\",\"name\":\"r3\"}]}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/hover\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/r3_root/a.zig\"},\"position\":{\"line\":0,\"character\":0}}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"initialize\",\"params\":{}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"shutdown\",\"params\":null}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"shutdown\",\"params\":null}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"textDocument/hover\",\"params\":{}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

        var in_r: Io.Reader = .fixed(sess.frames.items);
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var srv = try Server.init(gpa, null, &in_r, &out_buf.writer, .{ .enable_bsp_on_save = false });
        defer srv.deinit();
        try srv.run();
        try std.testing.expectEqual(@as(u8, 0), srv.exitCode());
        try std.testing.expectEqualStrings("/tmp/r3_root", srv.workspace.rootPath().?);

        var verify_r: Io.Reader = .fixed(out_buf.written());
        const arena = sess.arena_state.allocator();
        while (try Transport.readMessageAlloc(&verify_r, arena)) |raw| {
            try sess.parsed_msgs.append(gpa, try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}));
        }

        try std.testing.expectEqual(@as(i64, -32002), sess.responseById(0).?.get("error").?.object.get("code").?.integer);
        const caps = sess.responseById(1).?.get("result").?.object.get("capabilities").?.object;
        try std.testing.expect(caps.get("signatureHelpProvider") != null and caps.get("diagnosticProvider") != null);
        try std.testing.expect(caps.get("inlayHintProvider").?.bool and caps.get("typeDefinitionProvider").?.bool);
        try std.testing.expect(caps.get("declarationProvider").?.bool and caps.get("selectionRangeProvider").?.bool);
        try std.testing.expect(caps.get("callHierarchyProvider").?.bool);
        try std.testing.expect(caps.get("completionProvider").?.object.get("resolveProvider").?.bool);
        try std.testing.expect(caps.get("semanticTokensProvider").?.object.get("range").?.bool);
        try std.testing.expectEqual(@as(i64, -32600), sess.responseById(2).?.get("error").?.object.get("code").?.integer);
        try std.testing.expectEqual(@as(i64, -32002), sess.responseById(3).?.get("error").?.object.get("code").?.integer);
        try std.testing.expectEqual(@as(i64, -32600), sess.responseById(4).?.get("error").?.object.get("code").?.integer);
        try std.testing.expectEqual(@as(i64, -32600), sess.responseById(6).?.get("error").?.object.get("code").?.integer);
        try std.testing.expectEqual(@as(i64, -32600), sess.responseById(7).?.get("error").?.object.get("code").?.integer);
    }

    // 2. Exit without prior shutdown yields exit code 1.
    {
        var sess = LspTestSession.init(gpa);
        defer sess.deinit();
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");
        try sess.run(null, .{ .enable_bsp_on_save = false });
        try std.testing.expectEqual(@as(u8, 1), sess.exit_code);
    }
}

test "Server LSP JSON-RPC dispatch & wire contracts across all methods" {
    const gpa = std.testing.allocator;
    var sess = LspTestSession.init(gpa);
    defer sess.deinit();

    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"rootUri\":\"file:///tmp\",\"capabilities\":{\"textDocument\":{\"completion\":{\"completionItem\":{\"snippetSupport\":true}}}},\"initializationOptions\":{\"enable_snippets\":true}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"$/setTrace\",\"params\":{\"value\":\"verbose\"}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":999}}");
    try sess.sendRaw(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/suite.zig","languageId":"zig","version":1,"text":"// line 1\n// line 2\nconst std = @import(\"std\");\nconst std = @import(\"std\");\nconst data = @embedFile(\"data.txt\");\npub const Box = struct {\n    v: i32,\n};\n/// Builds a Box.\npub fn make(val: i32) Box {\n    const unused = 1;\n    return .{ .v = val+0 };\n}\npub fn use() i32 {\n    const b = make(7);\n    return b.v;\n}\ntest \"smoke\" {\n    _ = use();\n}\n"}}}
    );
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/hover\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"position\":{\"line\":9,\"character\":8}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/formatting\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"textDocument/signatureHelp\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"position\":{\"line\":14,\"character\":20}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"textDocument/inlayHint\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":20,\"character\":0}}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"textDocument/prepareRename\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"position\":{\"line\":14,\"character\":10}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"textDocument/documentHighlight\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"position\":{\"line\":14,\"character\":10}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"textDocument/foldingRange\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"textDocument/codeAction\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"range\":{\"start\":{\"line\":18,\"character\":0},\"end\":{\"line\":18,\"character\":1}},\"context\":{\"diagnostics\":[],\"only\":[\"source.organizeImports\"]}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"textDocument/typeDefinition\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"position\":{\"line\":15,\"character\":11}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"textDocument/declaration\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"position\":{\"line\":14,\"character\":15}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"textDocument/semanticTokens/full\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"textDocument/semanticTokens/range\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"range\":{\"start\":{\"line\":9,\"character\":0},\"end\":{\"line\":12,\"character\":1}}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"textDocument/selectionRange\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"positions\":[{\"line\":15,\"character\":11}]}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"textDocument/documentLink\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":16,\"method\":\"textDocument/codeLens\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":17,\"method\":\"textDocument/documentSymbol\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":18,\"method\":\"workspace/symbol\",\"params\":{\"query\":\"make\"}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":19,\"method\":\"textDocument/references\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"position\":{\"line\":9,\"character\":8},\"context\":{\"includeDeclaration\":false}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"textDocument/rename\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"position\":{\"line\":9,\"character\":8},\"newName\":\"create\"}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"textDocument/rename\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"position\":{\"line\":9,\"character\":8}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":22,\"method\":\"textDocument/prepareCallHierarchy\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"position\":{\"line\":9,\"character\":8}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":23,\"method\":\"callHierarchy/incomingCalls\",\"params\":{\"item\":{\"name\":\"make\",\"kind\":12,\"uri\":\"file:///tmp/suite.zig\",\"range\":{\"start\":{\"line\":9,\"character\":0},\"end\":{\"line\":12,\"character\":1}},\"selectionRange\":{\"start\":{\"line\":9,\"character\":7},\"end\":{\"line\":9,\"character\":11}}}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":24,\"method\":\"callHierarchy/outgoingCalls\",\"params\":{\"item\":{\"name\":\"use\",\"kind\":12,\"uri\":\"file:///tmp/suite.zig\",\"range\":{\"start\":{\"line\":13,\"character\":0},\"end\":{\"line\":16,\"character\":1}},\"selectionRange\":{\"start\":{\"line\":13,\"character\":7},\"end\":{\"line\":13,\"character\":10}}}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":25,\"method\":\"textDocument/completion\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"position\":{\"line\":14,\"character\":17}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeConfiguration\",\"params\":{\"settings\":{\"zls\":{\"inlay_hints_show_variable_type_hints\":false}}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":26,\"method\":\"textDocument/inlayHint\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":20,\"character\":0}}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\",\"version\":2},\"contentChanges\":[{\"range\":{\"start\":{\"line\":9,\"character\":7},\"end\":{\"line\":9,\"character\":11}},\"text\":\"buildBox\"}]}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":27,\"method\":\"textDocument/hover\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/suite.zig\"},\"position\":{\"line\":9,\"character\":8}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":28,\"method\":\"workspace/executeCommand\",\"params\":{\"command\":\"zls.runTest\",\"arguments\":[\"file:///tmp/suite.zig\",\"smoke\"]}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":29,\"method\":\"workspace/executeCommand\",\"params\":{\"command\":\"zls.unknownCmd\"}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":30,\"method\":\"shutdown\",\"params\":null}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    try sess.run(null, .{ .enable_bsp_on_save = false });
    try std.testing.expectEqual(@as(u8, 0), sess.exit_code);

    try std.testing.expect(std.mem.find(u8, sess.responseById(2).?.get("result").?.object.get("contents").?.object.get("value").?.string, "Builds a Box.") != null);
    try std.testing.expect(std.mem.find(u8, sess.responseById(3).?.get("result").?.array.items[0].object.get("newText").?.string, "val + 0") != null);
    try std.testing.expect(sess.responseById(4).?.get("result").?.object.get("signatures").?.array.items.len == 1);
    try std.testing.expect(sess.responseById(5).?.get("result").?.array.items.len >= 1);
    try std.testing.expectEqualStrings("b", sess.responseById(6).?.get("result").?.object.get("placeholder").?.string);
    try std.testing.expect(sess.responseById(7).?.get("result").?.array.items.len >= 2);
    try std.testing.expect(sess.responseById(8).?.get("result").?.array.items.len >= 2);
    try std.testing.expectEqualStrings("source.organizeImports", sess.responseById(9).?.get("result").?.array.items[0].object.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 5), sess.responseById(10).?.get("result").?.array.items[0].object.get("range").?.object.get("start").?.object.get("line").?.integer);
    try std.testing.expectEqual(@as(i64, 9), sess.responseById(11).?.get("result").?.array.items[0].object.get("range").?.object.get("start").?.object.get("line").?.integer);
    try std.testing.expect(sess.responseById(12).?.get("result").?.object.get("data").?.array.items.len >= 10);
    try std.testing.expectEqual(@as(i64, 9), sess.responseById(13).?.get("result").?.object.get("data").?.array.items[0].integer);
    try std.testing.expect(sess.responseById(14).?.get("result").?.array.items[0].object.get("parent") != null);
    try std.testing.expectEqualStrings("file:///tmp/data.txt", sess.responseById(15).?.get("result").?.array.items[0].object.get("target").?.string);
    try std.testing.expectEqualStrings("zls.runTest", sess.responseById(16).?.get("result").?.array.items[0].object.get("command").?.object.get("command").?.string);
    try std.testing.expect(sess.responseById(17).?.get("result").?.array.items.len >= 3);
    try std.testing.expectEqualStrings("make", sess.responseById(18).?.get("result").?.array.items[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(usize, 1), sess.responseById(19).?.get("result").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 2), sess.responseById(20).?.get("result").?.object.get("changes").?.object.get("file:///tmp/suite.zig").?.array.items.len);
    try std.testing.expectEqual(@as(i64, -32602), sess.responseById(21).?.get("error").?.object.get("code").?.integer);
    try std.testing.expectEqualStrings("make", sess.responseById(22).?.get("result").?.array.items[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("use", sess.responseById(23).?.get("result").?.array.items[0].object.get("from").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("make", sess.responseById(24).?.get("result").?.array.items[0].object.get("to").?.object.get("name").?.string);

    var make_data: ?std.json.ObjectMap = null;
    for (sess.responseById(25).?.get("result").?.object.get("items").?.array.items) |it| {
        if (std.mem.eql(u8, it.object.get("label").?.string, "make")) make_data = it.object.get("data").?.object;
    }
    try std.testing.expect(make_data != null);
    for (sess.responseById(26).?.get("result").?.array.items) |h| {
        if (h.object.get("kind")) |k| try std.testing.expect(k.integer != 1);
    }
    try std.testing.expect(std.mem.find(u8, sess.responseById(27).?.get("result").?.object.get("contents").?.object.get("value").?.string, "pub fn buildBox") != null);
    try std.testing.expectEqualStrings("zls.runTest", sess.responseById(28).?.get("result").?.object.get("command").?.string);
    try std.testing.expectEqual(@as(i64, -32602), sess.responseById(29).?.get("error").?.object.get("code").?.integer);
    try std.testing.expectEqualStrings("file:///tmp/suite.zig", sess.lastNotificationParams("textDocument/publishDiagnostics").?.object.get("uri").?.string);

    // Round-trip `completionItem/resolve` using real `data` payload.
    var sess2 = LspTestSession.init(gpa);
    defer sess2.deinit();
    try sess2.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    try sess2.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try sess2.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/r.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"/// Doc text.\\npub fn add(a: i32) i32 { return a; }\\n\"}}}");
    try sess2.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"completionItem/resolve\",\"params\":{\"label\":\"add\",\"kind\":3,\"data\":{\"docId\":0,\"declIndex\":0,\"docRevision\":1}}}");
    try sess2.run(null, .{ .enable_bsp_on_save = false });
    try std.testing.expect(std.mem.find(u8, sess2.responseById(2).?.get("result").?.object.get("documentation").?.object.get("value").?.string, "Doc text.") != null);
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

test "R1: Server boundary safety (>u32 coords, malformed didChange range, error isolation)" {
    const gpa = std.testing.allocator;

    var client_stream: std.ArrayList(u8) = .empty;
    defer client_stream.deinit(gpa);

    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/b.zig","languageId":"zig","version":1,"text":"pub const keep_me = 42;\n"}}}
    );
    // 1. Out-of-range >u32 line/character must return invalid_params, NOT panic!
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///tmp/b.zig"},"position":{"line":5000000000,"character":0}}}
    );
    // 2. Out-of-range >u32 docId/declIndex in completionItem/resolve must NOT panic!
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":3,"method":"completionItem/resolve","params":{"label":"x","data":{"docId":5000000000,"declIndex":9000000000}}}
    );
    // 3. Malformed incremental `range` in `didChange` must NOT wipe the document!
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///tmp/b.zig","version":2},"contentChanges":[{"range":{"start":{"line":-1,"character":0},"end":{"line":0,"character":0}},"text":"WIPED"}]}}
    );
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"shutdown\",\"params\":null}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    var in_reader: Io.Reader = .fixed(client_stream.items);
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, null, &in_reader, &out_buf.writer, .{ .enable_bsp_on_save = false });
    defer srv.deinit();
    try srv.run();
    try std.testing.expectEqual(@as(u8, 0), srv.exitCode());

    // Document must still contain original text, NOT "WIPED"!
    const doc_id = srv.workspace.findByUri("file:///tmp/b.zig").?;
    try std.testing.expectEqualStrings("pub const keep_me = 42;\n", srv.workspace.getDoc(doc_id).source);

    var verify_reader: Io.Reader = .fixed(out_buf.written());
    var arena_s = std.heap.ArenaAllocator.init(gpa);
    defer arena_s.deinit();
    var saw_id2_err = false;
    var saw_id3_ok = false;
    while (try Transport.readMessageAlloc(&verify_reader, arena_s.allocator())) |msg| {
        if (std.mem.find(u8, msg, "\"id\":2") != null and std.mem.find(u8, msg, "-32602") != null) saw_id2_err = true;
        if (std.mem.find(u8, msg, "\"id\":3") != null and std.mem.find(u8, msg, "\"label\":\"x\"") != null) saw_id3_ok = true;
    }
    try std.testing.expect(saw_id2_err and saw_id3_ok);
}

test "R7: background BSP worker keeps interactive hover/completion non-blocking, coalesces rapid saves, and swaps immutable snapshots cleanly" {
    try @import("test_util.zig").requireLiveTests();
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig",
        .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const mod = b.createModule(.{
        \\        .root_source_file = b.path("src/main.zig"),
        \\        .target = target,
        \\    });
        \\    const exe = b.addExecutable(.{ .name = "r7_demo", .root_module = mod });
        \\    const check = b.step("check", "Check");
        \\    check.dependOn(&exe.step);
        \\}
        ,
    });
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/main.zig",
        .data =
        \\/// R7 documented helper.
        \\pub fn greet(x: i32) i32 {
        \\    return x + 1;
        \\}
        \\pub fn main() void {
        \\    const broken: i32 = "not_an_int";
        \\    _ = greet(broken);
        \\}
        ,
    });

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_abs);
    const main_abs = try std.Io.Dir.path.resolve(gpa, &.{ root_abs, "src", "main.zig" });
    defer gpa.free(main_abs);
    const root_uri = try Transport.pathToUri(gpa, root_abs);
    defer gpa.free(root_uri);
    const main_uri = try Transport.pathToUri(gpa, main_abs);
    defer gpa.free(main_uri);

    var client_stream: std.ArrayList(u8) = .empty;
    defer client_stream.deinit(gpa);

    const init_msg = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"rootUri\":\"{s}\"}}}}",
        .{root_uri},
    );
    defer gpa.free(init_msg);
    try appendFrame(&client_stream, gpa, init_msg);
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");

    const open_msg = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\",\"languageId\":\"zig\",\"version\":1,\"text\":\"/// R7 documented helper.\\npub fn greet(x: i32) i32 {{ return x + 1; }}\\npub fn main() void {{ const broken: i32 = \\\"not_an_int\\\"; _ = greet(broken); }}\\n\"}}}}}}",
        .{main_uri},
    );
    defer gpa.free(open_msg);
    try appendFrame(&client_stream, gpa, open_msg);

    // Fire 5 rapid saves followed immediately by interactive hover + completion!
    const save_msg = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didSave\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}}}}}}",
        .{main_uri},
    );
    defer gpa.free(save_msg);
    for (0..5) |_| try appendFrame(&client_stream, gpa, save_msg);

    const hover_msg = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/hover\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}},\"position\":{{\"line\":2,\"character\":60}}}}}}",
        .{main_uri},
    );
    defer gpa.free(hover_msg);
    try appendFrame(&client_stream, gpa, hover_msg);

    const comp_msg = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/completion\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}},\"position\":{{\"line\":2,\"character\":60}}}}}}",
        .{main_uri},
    );
    defer gpa.free(comp_msg);
    try appendFrame(&client_stream, gpa, comp_msg);

    var rbuf: [2048]u8 = undefined;
    var pipe_in: TestPipeReader = .{
        .io = io,
        .data = client_stream.items,
        .timeout_ms = 30_000,
        .reader = .{
            .vtable = &.{ .stream = TestPipeReader.streamFn },
            .buffer = &rbuf,
            .seek = 0,
            .end = 0,
        },
    };
    var wbuf: [2048]u8 = undefined;
    var tw: TriggerWriter = .{
        .gpa = gpa,
        .pipe = &pipe_in,
        .on_write = struct {
            fn check(self: *TriggerWriter) void {
                if (!self.saw_hover and std.mem.find(u8, self.buf.items, "R7 documented helper.") != null) {
                    self.saw_hover = true;
                    self.hover_before_bsp = !self.saw_bsp_diag;
                }
                if (!self.saw_comp and std.mem.find(u8, self.buf.items, "\"id\":3,\"result\":{") != null) {
                    self.saw_comp = true;
                    self.comp_before_bsp = !self.saw_bsp_diag;
                }
                if (!self.saw_bsp_diag and std.mem.find(u8, self.buf.items, "expected type 'i32'") != null) {
                    self.saw_bsp_diag = true;
                }
                if (self.saw_hover and self.saw_comp and self.saw_bsp_diag) {
                    self.pipe.closePipe();
                }
            }
        }.check,
        .writer = .{
            .vtable = &.{ .drain = TriggerWriter.drainFn },
            .buffer = &wbuf,
            .end = 0,
        },
    };
    defer tw.buf.deinit(gpa);

    var srv = try Server.init(gpa, io, &pipe_in.reader, &tw.writer, .{ .enable_bsp_on_save = true });
    defer srv.deinit();

    // Run full async event loop: interactive hover/completion MUST respond BEFORE background BSP completes,
    // and background BSP subsequently pushes ground-truth diagnostics while stdin is idle!
    try srv.run();
    try std.testing.expect(tw.saw_hover and tw.hover_before_bsp);
    try std.testing.expect(tw.saw_comp and tw.comp_before_bsp);
    try std.testing.expect(tw.saw_bsp_diag);
    try std.testing.expect(srv.compilerDiagsCountForRoot(root_abs) >= 1);
}

test "R1: async event loop pushes BSP diagnostics while stdin is idle and epoch fencing drops stale snapshots" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Real idle-stdin wakeup test: feed initialize + initialized + didOpen + synthetic bsp_result
    // while stdin blocks on `TestPipeReader` (explicit handshake + bounded timeout, zero sleep/deadlock).
    {
        var stream_bytes: std.ArrayList(u8) = .empty;
        defer stream_bytes.deinit(gpa);
        try appendFrame(&stream_bytes, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"rootUri\":\"file:///proj\"}}");
        try appendFrame(&stream_bytes, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        try appendFrame(&stream_bytes, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/a.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"pub const x: u32 = 1;\\n\"}}}");

        var rbuf: [1024]u8 = undefined;
        var bin: TestPipeReader = .{
            .io = io,
            .data = stream_bytes.items,
            .reader = .{
                .vtable = &.{ .stream = TestPipeReader.streamFn },
                .buffer = &rbuf,
                .seek = 0,
                .end = 0,
            },
        };
        var wbuf: [1024]u8 = undefined;
        var tw: TriggerWriter = .{
            .gpa = gpa,
            .pipe = &bin,
            .on_write = struct {
                fn check(self: *TriggerWriter) void {
                    if (!self.saw_bsp_diag and std.mem.find(u8, self.buf.items, "async-wakeup-proof") != null) {
                        self.saw_bsp_diag = true;
                        self.pipe.closePipe();
                    }
                }
            }.check,
            .writer = .{
                .vtable = &.{ .drain = TriggerWriter.drainFn },
                .buffer = &wbuf,
                .end = 0,
            },
        };
        defer tw.buf.deinit(gpa);

        var srv = try Server.init(gpa, io, &bin.reader, &tw.writer, .{
            .enable_bsp_on_save = true,
            .discover_toolchain = false,
        });
        defer srv.deinit();

        // Wait deterministically until the stdin reader thread is blocked idle on `bin`, then inject a BSP result.
        const Pusher = struct {
            fn push(w: *BspWorker, pipe: *TestPipeReader, alloc: Allocator) void {
                if (!pipe.waitUntilBlocked(5_000)) return;
                const diag_slice = alloc.alloc(BuildHost.CompilerDiagnostic, 1) catch return;
                diag_slice[0] = .{
                    .file_path = alloc.dupe(u8, "/proj/a.zig") catch return,
                    .line = 0,
                    .column = 0,
                    .end_line = 0,
                    .end_column = 3,
                    .message = alloc.dupe(u8, "async-wakeup-proof") catch return,
                };
                w.inbox.pushEvent(.{ .bsp_result = .{ .build_snapshot = .{
                    .root_dir = alloc.dupe(u8, "/proj") catch return,
                    .in_memory = &.{},
                    .modules = &.{},
                    .scoped_imports = &.{},
                    .has_diagnostics = true,
                    .diagnostics = diag_slice,
                    .config_epoch = 1,
                    .root_epoch = 0,
                } } });
            }
        };
        var pusher_thread = try std.Thread.spawn(.{}, Pusher.push, .{ srv.worker.?, &bin, gpa });
        defer pusher_thread.join();
        defer bin.closePipe();

        try srv.run();
        try std.testing.expect(tw.saw_bsp_diag);
    }

    // 2. Epoch fencing: stale config_epoch, stale root_epoch, and disabled BSP results are dropped.
    {
        var in_r: Io.Reader = .fixed("");
        var out_w: Io.Writer.Allocating = .init(gpa);
        defer out_w.deinit();
        var srv = try Server.init(gpa, null, &in_r, &out_w.writer, .{ .enable_bsp_on_save = true });
        defer srv.deinit();

        var arena_s = std.heap.ArenaAllocator.init(gpa);
        defer arena_s.deinit();

        // Advance config_epoch and root_epoch.
        srv.config_epoch = 2;
        _ = srv.bumpRootEpoch("/proj");

        // Stale config_epoch=1 snapshot must be ignored.
        var stale_cfg: WorkerResult = .{ .build_snapshot = .{
            .root_dir = try gpa.dupe(u8, "/proj"),
            .in_memory = &.{},
            .modules = &.{},
            .scoped_imports = &.{},
            .has_diagnostics = true,
            .diagnostics = blk: {
                const ds = try gpa.alloc(BuildHost.CompilerDiagnostic, 1);
                ds[0] = .{
                    .file_path = try gpa.dupe(u8, "/proj/a.zig"),
                    .line = 0,
                    .column = 0,
                    .message = try gpa.dupe(u8, "stale cfg"),
                };
                break :blk ds;
            },
            .config_epoch = 1,
            .root_epoch = 1,
        } };
        defer stale_cfg.deinit(gpa);
        try srv.applyWorkerResult(arena_s.allocator(), &stale_cfg);
        try std.testing.expectEqual(@as(usize, 0), srv.compilerDiagsCountForRoot("/proj"));

        // Stale root_epoch=0 (deleted build.zig) must NOT resurrect diagnostics.
        var stale_root: WorkerResult = .{ .build_snapshot = .{
            .root_dir = try gpa.dupe(u8, "/proj"),
            .in_memory = &.{},
            .modules = &.{},
            .scoped_imports = &.{},
            .has_diagnostics = true,
            .diagnostics = blk: {
                const ds = try gpa.alloc(BuildHost.CompilerDiagnostic, 1);
                ds[0] = .{
                    .file_path = try gpa.dupe(u8, "/proj/a.zig"),
                    .line = 0,
                    .column = 0,
                    .message = try gpa.dupe(u8, "resurrected"),
                };
                break :blk ds;
            },
            .config_epoch = 2,
            .root_epoch = 0,
        } };
        defer stale_root.deinit(gpa);
        try srv.applyWorkerResult(arena_s.allocator(), &stale_root);
        try std.testing.expectEqual(@as(usize, 0), srv.compilerDiagsCountForRoot("/proj"));
    }
}

test "Server pull diagnostics: DiagnosticTag.unnecessary, unchanged report, and inter-file invalidation" {
    const gpa = std.testing.allocator;

    // 1. Fetch initial resultId for `a.zig`, verify `DiagnosticTag.unnecessary` (1) and `unchanged` on same revision.
    var s1 = LspTestSession.init(gpa);
    defer s1.deinit();
    try s1.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"rootUri\":\"file:///proj\",\"capabilities\":{\"textDocument\":{\"diagnostic\":{}}}}}");
    try s1.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try s1.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/a.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"pub fn f() void { const dead = 9; }\\n\"}}}");
    try s1.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/b.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"pub const y = 1;\\n\"}}}");
    try s1.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/diagnostic\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/a.zig\"}}}");
    try s1.run(null, .{ .enable_bsp_on_save = false });
    const full_a = s1.responseById(2).?.get("result").?.object;
    const old_result_id = full_a.get("resultId").?.string;
    try std.testing.expectEqual(@as(i64, 1), full_a.get("items").?.array.items[0].object.get("tags").?.array.items[0].integer);
    try std.testing.expect(s1.lastNotificationParams("textDocument/publishDiagnostics") == null);

    // 2. Replay with `old_result_id` BEFORE editing `b.zig` -> `unchanged`, then AFTER editing `b.zig` -> `full`!
    var s2 = LspTestSession.init(gpa);
    defer s2.deinit();
    try s2.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"rootUri\":\"file:///proj\",\"capabilities\":{\"textDocument\":{\"diagnostic\":{}}}}}");
    try s2.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try s2.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/a.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"pub fn f() void { const dead = 9; }\\n\"}}}");
    try s2.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/b.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"pub const y = 1;\\n\"}}}");
    const pull_req2 = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/diagnostic\",\"params\":{{\"textDocument\":{{\"uri\":\"file:///proj/a.zig\"}},\"previousResultId\":\"{s}\"}}}}",
        .{old_result_id},
    );
    defer gpa.free(pull_req2);
    try s2.sendRaw(pull_req2);
    try s2.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/b.zig\",\"version\":2},\"contentChanges\":[{\"text\":\"pub const y = 2;\\n\"}]}}");
    const pull_req = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/diagnostic\",\"params\":{{\"textDocument\":{{\"uri\":\"file:///proj/a.zig\"}},\"previousResultId\":\"{s}\"}}}}",
        .{old_result_id},
    );
    defer gpa.free(pull_req);
    try s2.sendRaw(pull_req);
    try s2.run(null, .{ .enable_bsp_on_save = false });

    try std.testing.expectEqualStrings("unchanged", s2.responseById(2).?.get("result").?.object.get("kind").?.string);
    const res3 = s2.responseById(3).?.get("result").?.object;
    try std.testing.expectEqualStrings("full", res3.get("kind").?.string);
    try std.testing.expect(!std.mem.eql(u8, old_result_id, res3.get("resultId").?.string));
}

test "Server applyConfigJsonBytes loads ZigBrains --config-path JSON" {
    const gpa = std.testing.allocator;
    var in_reader: Io.Reader = .fixed("");
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, null, &in_reader, &out_buf.writer, .{
        .enable_bsp_on_save = false,
    });
    defer srv.deinit();

    try srv.applyConfigJsonBytes(
        \\{"enable_build_on_save":true,"zig_lib_path":"/opt/zig/lib/zig","zig_exe_path":"/opt/zig/bin/zig","build_on_save_step":"check"}
    );

    try std.testing.expect(srv.config.enable_bsp_on_save);
    try std.testing.expectEqualStrings("/opt/zig/bin/zig", srv.effectiveZigExe());
    try std.testing.expectEqualStrings("/opt/zig/lib/zig", srv.lib_dir.?);
    try std.testing.expectEqualStrings("check", srv.config.stepName());
}

test "Server JSON-RPC error codes (-32700/-32600/-32601) and OOM resilience" {
    const gpa = std.testing.allocator;

    // 1. Malformed JSON -> -32700, non-object JSON -> -32600, unknown request method -> -32601.
    {
        var sess = LspTestSession.init(gpa);
        defer sess.deinit();
        try sess.sendRaw("{not valid json");
        try sess.sendRaw("123");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"zls/nonExistentMethod\",\"params\":{}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\",\"params\":null}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

        try sess.run(null, .{ .enable_bsp_on_save = false });
        try std.testing.expectEqual(@as(u8, 0), sess.exit_code);

        var saw_parse_err = false;
        var saw_invalid_req = false;
        for (sess.parsed_msgs.items) |msg| {
            if (msg != .object) continue;
            if (msg.object.get("error")) |e| {
                const code = e.object.get("code").?.integer;
                if (code == -32700) saw_parse_err = true;
                if (code == -32600) saw_invalid_req = true;
            }
        }
        try std.testing.expect(saw_parse_err);
        try std.testing.expect(saw_invalid_req);
        try std.testing.expectEqual(@as(i64, -32601), sess.responseById(99).?.get("error").?.object.get("code").?.integer);
    }

    // 2. OOM resilience on `Server.init` + `applyConfigJsonBytes` (strict propagation + zero leaks).
    const OomConfigCase = struct {
        fn run(alloc: Allocator) !void {
            var in_r: Io.Reader = .fixed("");
            var out_buf: Io.Writer.Allocating = .init(alloc);
            defer out_buf.deinit();
            var srv = try Server.init(alloc, null, &in_r, &out_buf.writer, .{ .enable_bsp_on_save = false });
            defer srv.deinit();

            try srv.applyConfigJsonBytes(
                \\{"enable_build_on_save":false,"zig_exe_path":"/opt/zig/bin/zig","build_on_save_args":["-Doptimize=Debug"]}
            );
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, OomConfigCase.run, .{});

    // 3. OOM leak-freedom on `processRawMessage` across every failure index (request error isolation never leaks).
    for (0..32) |fail_idx| {
        var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_idx });
        const alloc = fa.allocator();
        var in_r: Io.Reader = .fixed("");
        var out_buf: Io.Writer.Allocating = .init(alloc);
        defer out_buf.deinit();
        var srv = Server.init(alloc, null, &in_r, &out_buf.writer, .{ .enable_bsp_on_save = false }) catch continue;
        defer srv.deinit();
        var req_arena = std.heap.ArenaAllocator.init(alloc);
        defer req_arena.deinit();
        srv.processRawMessage(req_arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}") catch {};
        _ = req_arena.reset(.retain_capacity);
        srv.processRawMessage(req_arena.allocator(), "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/oom.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"pub const a = 1;\\n\"}}}") catch {};
    }
}

test "Server BSP diagnostics: unsaved didChange fencing, closed-file publish/clear, and stderr showMessage" {
    const gpa = std.testing.allocator;

    var reqs: std.ArrayList(u8) = .empty;
    defer reqs.deinit(gpa);
    try appendFrame(&reqs, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"rootUri\":\"file:///proj\"}}");
    try appendFrame(&reqs, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try appendFrame(&reqs, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/src/a.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"pub const x: u32 = 1;\\n\"}}}");

    var in_r: Io.Reader = .fixed(reqs.items);
    var out_w: Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();
    var srv = try Server.init(gpa, null, &in_r, &out_w.writer, .{ .enable_bsp_on_save = true });
    defer srv.deinit();
    try srv.run();
    out_w.clearRetainingCapacity();

    var arena_s = std.heap.ArenaAllocator.init(gpa);
    defer arena_s.deinit();
    const arena = arena_s.allocator();

    // Inject BSP diagnostics for both open `/proj/src/a.zig` AND closed `/proj/build.zig`
    const diags = try gpa.alloc(BuildHost.CompilerDiagnostic, 2);
    diags[0] = .{
        .file_path = try gpa.dupe(u8, "/proj/src/a.zig"),
        .line = 0,
        .column = 4,
        .message = try gpa.dupe(u8, "on-disk-type-mismatch"),
    };
    diags[1] = .{
        .file_path = try gpa.dupe(u8, "/proj/build.zig"),
        .line = 2,
        .column = 0,
        .message = try gpa.dupe(u8, "closed-build-zig-error"),
    };
    srv.replaceCompilerDiagsForRoot("/proj", diags);
    try srv.notifyDiagnosticsUpdated(arena);

    try std.testing.expect(std.mem.find(u8, out_w.written(), "on-disk-type-mismatch") != null);
    try std.testing.expect(std.mem.find(u8, out_w.written(), "file:///proj/build.zig") != null);
    try std.testing.expect(std.mem.find(u8, out_w.written(), "closed-build-zig-error") != null);

    // User edits `a.zig` in-memory (`version: 2`, unsaved): stale `on-disk-type-mismatch` MUST be suppressed!
    out_w.clearRetainingCapacity();
    var edit_reqs: std.ArrayList(u8) = .empty;
    defer edit_reqs.deinit(gpa);
    try appendFrame(&edit_reqs, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/src/a.zig\",\"version\":2},\"contentChanges\":[{\"text\":\"// inserted top line\\npub const x: u32 = 1;\\n\"}]}}");
    var edit_r: Io.Reader = .fixed(edit_reqs.items);
    srv.transport.in = &edit_r;
    try srv.run();
    try std.testing.expect(std.mem.find(u8, out_w.written(), "publishDiagnostics") != null);
    try std.testing.expect(std.mem.find(u8, out_w.written(), "on-disk-type-mismatch") == null);

    // When build errors resolve, previously-published closed `file:///proj/build.zig` receives empty `diagnostics:[]`!
    out_w.clearRetainingCapacity();
    srv.replaceCompilerDiagsForRoot("/proj", &.{});
    try srv.notifyDiagnosticsUpdated(arena);
    try std.testing.expect(std.mem.find(u8, out_w.written(), "\"uri\":\"file:///proj/build.zig\",\"diagnostics\":[]") != null);

    // Stderr failure with 0 ErrorBundle diagnostics surfaces `window/showMessage`
    out_w.clearRetainingCapacity();
    srv.emitBuildFailureNotice(arena, &.{}, "thread 123 panic: runtime boom\nstack trace...");
    try std.testing.expect(std.mem.find(u8, out_w.written(), "window/showMessage") != null);
    try std.testing.expect(std.mem.find(u8, out_w.written(), "runtime boom") != null);
}

test "Server LSP 3.17 capabilities: workspace/diagnostic/refresh gate and $/progress" {
    const gpa = std.testing.allocator;
    var a1 = std.heap.ArenaAllocator.init(gpa);
    defer a1.deinit();

    // 1. Pull client WITHOUT `refreshSupport: true` gets ZERO `workspace/diagnostic/refresh` requests.
    {
        var reqs_no_rs: std.ArrayList(u8) = .empty;
        defer reqs_no_rs.deinit(gpa);
        try appendFrame(&reqs_no_rs, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"capabilities\":{\"textDocument\":{\"diagnostic\":{}}}}}");
        try appendFrame(&reqs_no_rs, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        var in1: Io.Reader = .fixed(reqs_no_rs.items);
        var out1: Io.Writer.Allocating = .init(gpa);
        defer out1.deinit();
        var srv1 = try Server.init(gpa, null, &in1, &out1.writer, .{ .enable_bsp_on_save = false });
        defer srv1.deinit();
        try srv1.run();
        try std.testing.expect(srv1.client_pull_diagnostics and !srv1.client_diag_refresh_support);
        out1.clearRetainingCapacity();
        try srv1.notifyDiagnosticsUpdated(a1.allocator());
        try std.testing.expectEqual(@as(usize, 0), out1.written().len);
    }

    // 2. Pull client WITH `refreshSupport: true` + `workDoneProgress: true` receives both!
    {
        var reqs_rs: std.ArrayList(u8) = .empty;
        defer reqs_rs.deinit(gpa);
        try appendFrame(&reqs_rs, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"capabilities\":{\"textDocument\":{\"diagnostic\":{}},\"workspace\":{\"diagnostics\":{\"refreshSupport\":true}},\"window\":{\"workDoneProgress\":true}}}}");
        try appendFrame(&reqs_rs, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        var in2: Io.Reader = .fixed(reqs_rs.items);
        var out2: Io.Writer.Allocating = .init(gpa);
        defer out2.deinit();
        var srv2 = try Server.init(gpa, null, &in2, &out2.writer, .{ .enable_bsp_on_save = false });
        defer srv2.deinit();
        try srv2.run();
        try std.testing.expect(srv2.client_diag_refresh_support and srv2.client_work_done_progress);
        out2.clearRetainingCapacity();
        try srv2.notifyDiagnosticsUpdated(a1.allocator());
        const tok = srv2.beginWorkDoneProgress("zig build check", "demo");
        srv2.endWorkDoneProgress(tok, "done");
        try std.testing.expect(std.mem.find(u8, out2.written(), "workspace/diagnostic/refresh") != null);
        try std.testing.expect(std.mem.find(u8, out2.written(), "window/workDoneProgress/create") != null);
        try std.testing.expect(std.mem.find(u8, out2.written(), "\"kind\":\"begin\"") != null);
        try std.testing.expect(std.mem.find(u8, out2.written(), "\"kind\":\"end\"") != null);
    }

    // 3. Push client receives empty diagnostics on `didClose`, and config `null` resets `build_on_save_step`.
    {
        var reqs_push: std.ArrayList(u8) = .empty;
        defer reqs_push.deinit(gpa);
        try appendFrame(&reqs_push, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"initializationOptions\":{\"build_on_save_step\":\"custom\"}}}");
        try appendFrame(&reqs_push, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        try appendFrame(&reqs_push, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/push.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"pub fn f() void { const dead = 1; }\\n\"}}}");
        try appendFrame(&reqs_push, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didClose\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/push.zig\"}}}");
        try appendFrame(&reqs_push, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeConfiguration\",\"params\":{\"settings\":{\"zls\":{\"build_on_save_step\":null}}}}");
        var in3: Io.Reader = .fixed(reqs_push.items);
        var out3: Io.Writer.Allocating = .init(gpa);
        defer out3.deinit();
        var srv3 = try Server.init(gpa, null, &in3, &out3.writer, .{ .enable_bsp_on_save = false });
        defer srv3.deinit();
        try srv3.run();
        try std.testing.expectEqual(@as(?[]u8, null), srv3.config.build_on_save_step);
        try std.testing.expect(std.mem.find(u8, out3.written(), "\"diagnostics\":[]") != null);
    }
}

test "Server async_worker: detached-stdin shutdown exits cleanly without UAF or leaks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var frames: std.ArrayList(u8) = .empty;
    defer frames.deinit(gpa);
    try appendFrame(&frames, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    try appendFrame(&frames, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try appendFrame(&frames, gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\",\"params\":null}");
    try appendFrame(&frames, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    var rbuf: [1024]u8 = undefined;
    var open_in: TestPipeReader = .{
        .io = io,
        .data = frames.items,
        .reader = .{
            .vtable = &.{ .stream = TestPipeReader.streamFn },
            .buffer = &rbuf,
            .seek = 0,
            .end = 0,
        },
    };
    var out_w: Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();

    var held_inbox: *EventInbox = undefined;
    {
        var srv = try Server.init(gpa, io, &open_in.reader, &out_w.writer, .{
            .enable_bsp_on_save = false,
            .discover_toolchain = false,
        });
        held_inbox = srv.worker.?.inbox;
        held_inbox.retain();
        try srv.run();
        try std.testing.expectEqual(@as(u8, 0), srv.exitCode());
        srv.deinit();
    }
    defer held_inbox.release();

    open_in.closePipe();
    const deadline: Io.Timeout = .{ .deadline = .fromNow(io, .{
        .raw = .fromMilliseconds(2_000),
        .clock = .awake,
    }) };
    held_inbox.mutex.lockUncancelable(io);
    defer held_inbox.mutex.unlock(io);
    while (held_inbox.refs > 1) {
        held_inbox.reader_eof_cond.waitTimeout(io, &held_inbox.mutex, deadline) catch return error.TestUnexpectedResult;
    }
}

test "Server live: standalone CodeLens single-test filter via workspace/executeCommand" {
    const test_util = @import("test_util.zig");
    try test_util.requireLiveTests();
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base_abs = try test_util.tmpDirRealPath(gpa, io, &tmp);
    defer gpa.free(base_abs);

    try tmp.dir.writeFile(io, .{
        .sub_path = "single_test.zig",
        .data =
        \\const std = @import("std");
        \\test "pass_one" {
        \\    try std.testing.expectEqual(@as(u32, 4), 2 + 2);
        \\}
        \\test "fail_two" {
        \\    return error.IntentionalTestFailure;
        \\}
        \\
        ,
    });

    const standalone_file = try std.Io.Dir.path.resolve(gpa, &.{ base_abs, "single_test.zig" });
    defer gpa.free(standalone_file);
    const uri_base = try Transport.pathToUri(gpa, base_abs);
    defer gpa.free(uri_base);
    const uri_standalone = try Transport.pathToUri(gpa, standalone_file);
    defer gpa.free(uri_standalone);

    var sess = LspTestSession.init(gpa);
    defer sess.deinit();
    const init_msg = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"rootUri\":\"{s}\"}}}}",
        .{uri_base},
    );
    defer gpa.free(init_msg);
    try sess.sendRaw(init_msg);
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    const cmd_pass = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"workspace/executeCommand\",\"params\":{{\"command\":\"zls.runTest\",\"arguments\":[\"{s}\",\"pass_one\"]}}}}",
        .{uri_standalone},
    );
    defer gpa.free(cmd_pass);
    try sess.sendRaw(cmd_pass);
    const cmd_fail = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"workspace/executeCommand\",\"params\":{{\"command\":\"zls.runTest\",\"arguments\":[\"{s}\",\"fail_two\"]}}}}",
        .{uri_standalone},
    );
    defer gpa.free(cmd_fail);
    try sess.sendRaw(cmd_fail);
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"shutdown\",\"params\":null}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    try sess.run(io, .{ .enable_bsp_on_save = false });
    try std.testing.expect(sess.responseById(2).?.get("result").?.object.get("ok").?.bool);
    try std.testing.expect(!sess.responseById(3).?.get("result").?.object.get("ok").?.bool);
}

test "Server workspace management: didChangeWatchedFiles reload, multi-root workspaceFolders add/remove, and BSP disable" {
    const test_util = @import("test_util.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_abs = try test_util.tmpDirRealPath(gpa, io, &tmp);
    defer gpa.free(root_abs);

    try tmp.dir.createDirPath(io, "pkg_b/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg_b/build.zig", .data = "pub fn build() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dep.zig", .data = "pub const val: u32 = 10;\n" });
    const dep_abs = try std.Io.Dir.path.join(gpa, &.{ root_abs, "dep.zig" });
    defer gpa.free(dep_abs);
    const dep_uri = try Transport.pathToUri(gpa, dep_abs);
    defer gpa.free(dep_uri);
    const root_uri = try Transport.pathToUri(gpa, root_abs);
    defer gpa.free(root_uri);
    const pkg_b_abs = try std.Io.Dir.path.join(gpa, &.{ root_abs, "pkg_b" });
    defer gpa.free(pkg_b_abs);
    const pkg_b_file = try std.Io.Dir.path.join(gpa, &.{ pkg_b_abs, "src", "mod.zig" });
    defer gpa.free(pkg_b_file);
    const pkg_b_uri = try Transport.pathToUri(gpa, pkg_b_abs);
    defer gpa.free(pkg_b_uri);

    var in_stream: std.ArrayList(u8) = .empty;
    defer in_stream.deinit(gpa);
    var out_w: Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();

    const init_msg = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"rootUri\":\"{s}\"}}}}",
        .{root_uri},
    );
    defer gpa.free(init_msg);
    try appendFrame(&in_stream, gpa, init_msg);
    try appendFrame(&in_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    const add_wf = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeWorkspaceFolders\",\"params\":{{\"event\":{{\"added\":[{{\"uri\":\"{s}\",\"name\":\"pkg_b\"}}],\"removed\":[]}}}}}}",
        .{pkg_b_uri},
    );
    defer gpa.free(add_wf);
    try appendFrame(&in_stream, gpa, add_wf);

    const watched = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeWatchedFiles\",\"params\":{{\"changes\":[{{\"uri\":\"untitled:scratch\",\"type\":2}},{{\"uri\":\"{s}\",\"type\":2}}]}}}}",
        .{dep_uri},
    );
    defer gpa.free(watched);
    try appendFrame(&in_stream, gpa, watched);
    try appendFrame(&in_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeConfiguration\",\"params\":{\"settings\":{\"zls\":{\"enable_bsp_on_save\":false}}}}");

    var in_r: Io.Reader = .fixed(in_stream.items);
    var srv = try Server.init(gpa, io, &in_r, &out_w.writer, .{
        .enable_bsp_on_save = true,
        .discover_toolchain = false,
    });
    defer srv.deinit();

    // 1. Pre-load old `dep.zig` into Workspace (closed disk doc) and confirm old content before mutating disk!
    _ = try srv.workspace.indexWorkspaceDir(root_abs, 16);
    const pre_id = srv.workspace.findByPath(dep_abs).?;
    try std.testing.expectEqualStrings("pub const val: u32 = 10;\n", srv.workspace.getDoc(pre_id).source);

    // 2. Mutate `dep.zig` on disk AFTER Workspace cached the old version, and seed a compiler diagnostic.
    try tmp.dir.writeFile(io, .{ .sub_path = "dep.zig", .data = "pub const val: u64 = 99;\n" });
    const diag_slice = try gpa.alloc(BuildHost.CompilerDiagnostic, 1);
    diag_slice[0] = .{
        .file_path = try gpa.dupe(u8, dep_abs),
        .line = 0,
        .column = 0,
        .end_line = 0,
        .end_column = 3,
        .message = try gpa.dupe(u8, "stale-bsp-error"),
    };
    srv.replaceCompilerDiagsForRoot(root_abs, diag_slice);
    try std.testing.expectEqual(@as(usize, 1), srv.compilerDiagsCountForRoot(root_abs));

    try srv.run();

    // 3. Assert watched-file reload refreshed `dep.zig`, multi-root `resolveBuildRoot` finds `pkg_b`, and BSP disable cleared diags!
    const reloaded_id = srv.workspace.findByPath(dep_abs).?;
    try std.testing.expectEqualStrings("pub const val: u64 = 99;\n", srv.workspace.getDoc(reloaded_id).source);
    try std.testing.expectEqual(@as(usize, 2), srv.workspace_folders.items.len);
    const resolved_b = srv.resolveBuildRoot(io, pkg_b_file).?;
    defer gpa.free(resolved_b);
    try std.testing.expectEqualStrings(pkg_b_abs, resolved_b);
    try std.testing.expect(!srv.config.enable_bsp_on_save);
    try std.testing.expectEqual(@as(usize, 0), srv.compilerDiagsCountForRoot(root_abs));

    // 4. Removing `pkg_b` workspace folder purges it cleanly.
    var rem_stream: std.ArrayList(u8) = .empty;
    defer rem_stream.deinit(gpa);
    const rem_wf = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"workspace/didChangeWorkspaceFolders\",\"params\":{{\"event\":{{\"added\":[],\"removed\":[{{\"uri\":\"{s}\",\"name\":\"pkg_b\"}}]}}}}}}",
        .{pkg_b_uri},
    );
    defer gpa.free(rem_wf);
    try appendFrame(&rem_stream, gpa, rem_wf);
    var rem_r: Io.Reader = .fixed(rem_stream.items);
    srv.transport.in = &rem_r;
    try srv.run();
    try std.testing.expectEqual(@as(usize, 1), srv.workspace_folders.items.len);
}

test "Server: definition/declaration/typeDefinition honor linkSupport with LocationLink[] and always return arrays" {
    const gpa = std.testing.allocator;
    var sess = LspTestSession.init(gpa);
    defer sess.deinit();

    try sess.sendRaw(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":"file:///tmp","capabilities":{"textDocument":{"definition":{"linkSupport":true},"declaration":{"linkSupport":false},"typeDefinition":{"linkSupport":true}}}}}
    );
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try sess.sendRaw(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/links.zig","languageId":"zig","version":1,"text":"pub const Box = struct {\n    v: i32,\n};\npub fn make() Box {\n    const b: Box = .{ .v = 1 };\n    return b;\n}\n"}}}
    );
    // id=2: definition with linkSupport=true on `Box` return type (line 3, char 15) -> LocationLink[]
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/definition\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/links.zig\"},\"position\":{\"line\":3,\"character\":15}}}");
    // id=3: declaration with linkSupport=false on `Box` return type -> Location[]
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/declaration\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/links.zig\"},\"position\":{\"line\":3,\"character\":15}}}");
    // id=4: typeDefinition with linkSupport=true on `b` (line 5, char 11) -> LocationLink[]
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"textDocument/typeDefinition\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/links.zig\"},\"position\":{\"line\":5,\"character\":11}}}");
    // id=5: unresolved position -> empty JSON array []
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"textDocument/definition\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/links.zig\"},\"position\":{\"line\":1,\"character\":0}}}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"shutdown\",\"params\":null}");
    try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    try sess.run(null, .{ .enable_bsp_on_save = false });
    try std.testing.expectEqual(@as(u8, 0), sess.exit_code);

    const def_links = sess.responseById(2).?.get("result").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), def_links.len);
    const link = def_links[0].object;
    try std.testing.expectEqualStrings("file:///tmp/links.zig", link.get("targetUri").?.string);
    try std.testing.expectEqual(@as(i64, 3), link.get("originSelectionRange").?.object.get("start").?.object.get("line").?.integer);
    try std.testing.expectEqual(@as(i64, 0), link.get("targetRange").?.object.get("start").?.object.get("line").?.integer);
    try std.testing.expectEqual(@as(i64, 2), link.get("targetRange").?.object.get("end").?.object.get("line").?.integer);
    try std.testing.expectEqual(@as(i64, 0), link.get("targetSelectionRange").?.object.get("start").?.object.get("line").?.integer);
    try std.testing.expectEqual(@as(i64, 10), link.get("targetSelectionRange").?.object.get("start").?.object.get("character").?.integer);

    const decl_locs = sess.responseById(3).?.get("result").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), decl_locs.len);
    try std.testing.expectEqualStrings("file:///tmp/links.zig", decl_locs[0].object.get("uri").?.string);
    try std.testing.expectEqual(@as(i64, 0), decl_locs[0].object.get("range").?.object.get("start").?.object.get("line").?.integer);

    const tdef_links = sess.responseById(4).?.get("result").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), tdef_links.len);
    try std.testing.expectEqual(@as(i64, 5), tdef_links[0].object.get("originSelectionRange").?.object.get("start").?.object.get("line").?.integer);
    try std.testing.expectEqual(@as(i64, 0), tdef_links[0].object.get("targetSelectionRange").?.object.get("start").?.object.get("line").?.integer);

    try std.testing.expectEqual(@as(usize, 0), sess.responseById(5).?.get("result").?.array.items.len);
}

test "Server: textDocument/documentSymbol negotiates hierarchicalDocumentSymbolSupport, symbolKind.valueSet, and tagSupport" {
    const gpa = std.testing.allocator;
    const sample_text =
        \\const std = @import(\"std\");\npub const Box = struct {\n    v: i32,\n};\n/// Deprecated: use Box.\npub fn old() void {}\n
    ;

    // 1. Modern client (VS Code / CLion): hierarchical=true, full valueSet (1..26), tagSupport=[1].
    {
        var sess = LspTestSession.init(gpa);
        defer sess.deinit();

        try sess.sendRaw(
            \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":"file:///tmp","capabilities":{"textDocument":{"documentSymbol":{"hierarchicalDocumentSymbolSupport":true,"symbolKind":{"valueSet":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26]},"tagSupport":{"valueSet":[1]}}}}}}
        );
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        try sess.sendRaw(
            "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/cap.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"" ++ sample_text ++ "\"}}}",
        );
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/documentSymbol\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/cap.zig\"}}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\",\"params\":null}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

        try sess.run(null, .{ .enable_bsp_on_save = false });
        try std.testing.expectEqual(@as(u8, 0), sess.exit_code);

        const items = sess.responseById(2).?.get("result").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), items.len);
        // `std` -> Package (4)
        try std.testing.expectEqual(@as(i64, 4), items[0].object.get("kind").?.integer);
        // `Box` -> Struct (23) with nested child `v`
        try std.testing.expectEqual(@as(i64, 23), items[1].object.get("kind").?.integer);
        try std.testing.expectEqualStrings("v", items[1].object.get("children").?.array.items[0].object.get("name").?.string);
        // `old` -> Deprecated tag [1]
        try std.testing.expectEqual(@as(i64, 1), items[2].object.get("tags").?.array.items[0].integer);
    }

    // 2. Legacy client: hierarchical=false, omitted symbolKind.valueSet (baseline 1..18), no tagSupport.
    {
        var sess = LspTestSession.init(gpa);
        defer sess.deinit();

        try sess.sendRaw(
            \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":"file:///tmp","capabilities":{"textDocument":{"documentSymbol":{"hierarchicalDocumentSymbolSupport":false}}}}}
        );
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        try sess.sendRaw(
            "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/cap_flat.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"" ++ sample_text ++ "\"}}}",
        );
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/documentSymbol\",\"params\":{\"textDocument\":{\"uri\":\"file:///tmp/cap_flat.zig\"}}}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\",\"params\":null}");
        try sess.sendRaw("{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

        try sess.run(null, .{ .enable_bsp_on_save = false });
        try std.testing.expectEqual(@as(u8, 0), sess.exit_code);

        const items = sess.responseById(2).?.get("result").?.array.items;
        // Flat SymbolInformation[]: `std`, `Box`, `v` (with containerName="Box"), `old`
        try std.testing.expectEqual(@as(usize, 4), items.len);
        // `Box` downgraded from Struct (23) -> Class (5) under baseline 1..18
        try std.testing.expectEqual(@as(i64, 5), items[1].object.get("kind").?.integer);
        try std.testing.expect(items[1].object.get("location") != null);
        try std.testing.expectEqualStrings("v", items[2].object.get("name").?.string);
        try std.testing.expectEqualStrings("Box", items[2].object.get("containerName").?.string);
        // No `tags` when client doesn't advertise `tagSupport`
        try std.testing.expect(items[3].object.get("tags") == null);
    }
}
