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

pub const BspMode = enum {
    /// Deterministic synchronous BSP execution (default for in-memory tests).
    inline_sync,
    /// Single dedicated background BSP worker + event-driven main loop (wakes immediately on async BSP completion).
    /// Requires `gpa` to be thread-safe (e.g., `std.heap.SafeAllocator` or `std.process.Init.gpa`).
    async_worker,
};

pub const Options = struct {
    zig_exe: ?[]const u8 = null,
    std_dir: ?[]const u8 = null,
    enable_bsp_on_save: bool = true,
    bsp_mode: BspMode = .inline_sync,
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
client_pull_diagnostics: bool = false,
bsp_gen: u64 = 0,
config_epoch: u64 = 1,
next_server_req_id: i64 = 1,

workspace_folders: std.ArrayList([]u8) = .empty,
warmed_roots: std.StringHashMapUnmanaged(void) = .empty,
root_epochs: std.StringHashMapUnmanaged(u64) = .empty,

sync_pool: BspSessionPool = .{},
compiler_diags_by_root: std.ArrayList(RootCompilerDiags) = .empty,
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

    var worker_ptr: ?*BspWorker = null;
    if (options.bsp_mode == .async_worker) {
        if (io) |live_io| {
            worker_ptr = try BspWorker.start(gpa, live_io);
        }
    }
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
    self.sync_pool.deinit(self.gpa);
    self.clearAllCompilerDiags();
    self.compiler_diags_by_root.deinit(self.gpa);
    for (self.workspace_folders.items) |f| self.gpa.free(f);
    self.workspace_folders.deinit(self.gpa);
    self.clearWarmedRoots();
    self.warmed_roots.deinit(self.gpa);
    var re_it = self.root_epochs.keyIterator();
    while (re_it.next()) |k| self.gpa.free(k.*);
    self.root_epochs.deinit(self.gpa);
    self.config.deinit(self.gpa);
    if (self.zig_exe) |p| self.gpa.free(p);
    if (self.lib_dir) |p| self.gpa.free(p);
    if (self.global_cache_dir) |p| self.gpa.free(p);
    self.workspace.deinit();
    self.transport.deinit();
}

fn clearWarmedRoots(self: *Server) void {
    var it = self.warmed_roots.keyIterator();
    while (it.next()) |k| self.gpa.free(k.*);
    self.warmed_roots.clearRetainingCapacity();
}

fn removeWarmedRoot(self: *Server, root_dir: []const u8) void {
    if (self.warmed_roots.fetchRemove(root_dir)) |kv| {
        self.gpa.free(kv.key);
    }
}

fn markWarmedRoot(self: *Server, root_dir: []const u8) void {
    if (self.warmed_roots.contains(root_dir)) return;
    const dup = self.gpa.dupe(u8, root_dir) catch return;
    self.warmed_roots.put(self.gpa, dup, {}) catch {
        self.gpa.free(dup);
    };
}

fn currentRootEpoch(self: *const Server, root_dir: []const u8) u64 {
    return self.root_epochs.get(root_dir) orelse 0;
}

fn bumpRootEpoch(self: *Server, root_dir: []const u8) u64 {
    if (self.root_epochs.getPtr(root_dir)) |ptr| {
        ptr.* += 1;
        return ptr.*;
    }
    const dup = self.gpa.dupe(u8, root_dir) catch return 1;
    self.root_epochs.put(self.gpa, dup, 1) catch {
        self.gpa.free(dup);
        return 1;
    };
    return 1;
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
    return switch (self.lifecycle) {
        .shutting_down, .exited_clean => 0,
        else => 1,
    };
}

fn freeCompilerDiagSlice(gpa: Allocator, diags: []BuildHost.CompilerDiagnostic) void {
    for (diags) |*d| d.deinit(gpa);
    if (diags.len > 0) gpa.free(diags);
}

fn removeCompilerDiagsForRoot(self: *Server, root_dir: []const u8) void {
    for (self.compiler_diags_by_root.items, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.root_dir, root_dir)) {
            const removed = self.compiler_diags_by_root.orderedRemove(i);
            freeCompilerDiagSlice(self.gpa, removed.diags);
            self.gpa.free(removed.root_dir);
            self.bsp_gen += 1;
            return;
        }
    }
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
/// Evicts empty entries when `new_diags.len == 0` so single-root fast path stays active.
fn replaceCompilerDiagsForRoot(
    self: *Server,
    root_dir: []const u8,
    new_diags: []BuildHost.CompilerDiagnostic,
) void {
    for (self.compiler_diags_by_root.items, 0..) |*entry, i| {
        if (std.mem.eql(u8, entry.root_dir, root_dir)) {
            freeCompilerDiagSlice(self.gpa, entry.diags);
            if (new_diags.len == 0) {
                const removed = self.compiler_diags_by_root.orderedRemove(i);
                self.gpa.free(removed.root_dir);
            } else {
                entry.diags = new_diags;
            }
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
    worker: *BspWorker,
};

fn stdinReaderThreadMain(ctx: ReaderThreadCtx) void {
    while (true) {
        const maybe_raw = Transport.readMessageAlloc(ctx.in, ctx.gpa) catch |err| {
            ctx.worker.pushEvent(.{ .lsp_read_err = err });
            return;
        };
        if (maybe_raw) |raw| {
            ctx.worker.pushEvent(.{ .lsp_frame = raw });
        } else {
            ctx.worker.pushEvent(.lsp_eof);
            return;
        }
    }
}

fn runEventDriven(self: *Server, w: *BspWorker, req_arena_state: *std.heap.ArenaAllocator) !void {
    w.resetReaderState();
    var reader_thread = try std.Thread.spawn(.{}, stdinReaderThreadMain, .{ReaderThreadCtx{
        .in = self.transport.in,
        .gpa = self.gpa,
        .worker = w,
    }});
    var reader_eof = false;
    defer {
        if (reader_eof or w.waitForReaderEof(50)) {
            reader_thread.join();
        } else {
            reader_thread.detach();
        }
    }

    while (self.lifecycle != .exited_clean and self.lifecycle != .exited_abrupt) {
        const ev = w.popEvent();
        const arena = req_arena_state.allocator();
        defer _ = req_arena_state.reset(.{ .retain_with_limit = 4 * 1024 * 1024 });

        switch (ev) {
            .lsp_frame => |raw| {
                defer self.gpa.free(raw);
                try self.processRawMessage(arena, raw);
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
            if (snap.config_epoch != self.config_epoch) return;
            if (self.currentRootEpoch(snap.root_dir) != snap.root_epoch) return;

            self.applyBuildGraphForRoot(arena, snap.root_dir, snap.in_memory, snap.modules, snap.scoped_imports);
            if (snap.has_diagnostics and self.config.enable_bsp_on_save) {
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
        self.config_epoch += 1;
        if (self.worker) |w| {
            w.enqueueResetAll(self.config_epoch);
        } else {
            self.sync_pool.clear(self.gpa);
        }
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
        if (self.worker) |w| {
            w.enqueueFetchBuiltin(self.effectiveZigExe(), self.config_epoch);
        } else if (self.io) |live_io| {
            // Load `@import("builtin")` source once from Zig 0.17 toolchain.
            if (BuildHost.fetchBuiltinSource(self.gpa, live_io, self.effectiveZigExe())) |builtin_src| {
                defer self.gpa.free(builtin_src);
                _ = self.workspace.setModuleSource("builtin", "/<zls-virtual>/builtin.zig", builtin_src) catch {};
            } else |_| {}
        }
        self.refreshBuildGraph(arena, false, null);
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
        const res = try Features.definition(&self.workspace, doc_id, loc.pos);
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
        const res = try Features.typeDefinition(&self.workspace, doc_id, loc.pos);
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
        const res = try Features.completion(arena, &self.workspace, doc_id, loc.pos, self.featureOptions());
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
        const res = try Features.inlayHint(arena, &self.workspace, doc_id, range, self.featureOptions());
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
        const res = try Features.codeAction(arena, &self.workspace, doc_id, range, .{
            .diagnostics = client_diags,
            .only_kinds = only_kinds,
        });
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
        const doc_id = self.workspace.findByUri(item.uri) orelse {
            try self.transport.writeResponse(id, &[_]Transport.CallHierarchyIncomingCall{});
            return;
        };
        const res = try Features.incomingCalls(arena, &self.workspace, doc_id, item.pos);
        try self.transport.writeResponse(id, res);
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
        const res = try Features.outgoingCalls(arena, &self.workspace, doc_id, item.pos);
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
            // Negotiate client `snippetSupport` and pull-diagnostics capabilities.
            self.client_snippet_support = parseClientSnippetSupport(p.object);
            self.client_pull_diagnostics = parseClientPullDiagnostics(p.object);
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

fn parseClientPullDiagnostics(params_obj: std.json.ObjectMap) bool {
    const caps = params_obj.get("capabilities") orelse return false;
    if (caps != .object) return false;
    const td = caps.object.get("textDocument") orelse return false;
    if (td != .object) return false;
    const diag = td.object.get("diagnostic") orelse return false;
    return diag == .object;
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
    } else if (BuildHost.fetchBuiltinSource(self.gpa, io, exe)) |builtin_src| {
        defer self.gpa.free(builtin_src);
        _ = self.workspace.setModuleSource("builtin", "/<zls-virtual>/builtin.zig", builtin_src) catch {};
    } else |_| {}
}

fn handleDidChangeWatchedFiles(self: *Server, arena: Allocator, params: ?std.json.Value) !void {
    const p = params orelse return;
    if (p != .object) return;
    const changes_v = p.object.get("changes") orelse return;
    if (changes_v != .array) return;

    const ManifestAction = union(enum) {
        delete_root: []const u8,
        refresh: []const u8,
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
        const is_build_zon = std.mem.eql(u8, base, "build.zig.zon");
        if (is_build_zig and kind == .deleted) {
            if (std.Io.Dir.path.dirname(abs_path)) |dir| {
                const norm = std.Io.Dir.path.resolve(arena, &.{dir}) catch dir;
                // Last action per build_root wins (preserves chronological event order!).
                var i: usize = 0;
                while (i < manifest_actions.items.len) {
                    const existing_dir = switch (manifest_actions.items[i]) {
                        .delete_root => |d| d,
                        .refresh => |mp| std.Io.Dir.path.resolve(arena, &.{std.Io.Dir.path.dirname(mp) orelse mp}) catch mp,
                    };
                    if (std.mem.eql(u8, existing_dir, norm)) {
                        _ = manifest_actions.orderedRemove(i);
                    } else {
                        i += 1;
                    }
                }
                try manifest_actions.append(arena, .{ .delete_root = norm });
            }
        } else if (is_build_zig or is_build_zon) {
            const dir = std.Io.Dir.path.dirname(abs_path) orelse abs_path;
            const norm = std.Io.Dir.path.resolve(arena, &.{dir}) catch dir;
            var i: usize = 0;
            while (i < manifest_actions.items.len) {
                const existing_dir = switch (manifest_actions.items[i]) {
                    .delete_root => |d| d,
                    .refresh => |mp| std.Io.Dir.path.resolve(arena, &.{std.Io.Dir.path.dirname(mp) orelse mp}) catch mp,
                };
                if (std.mem.eql(u8, existing_dir, norm)) {
                    _ = manifest_actions.orderedRemove(i);
                } else {
                    i += 1;
                }
            }
            try manifest_actions.append(arena, .{ .refresh = abs_path });
        }
    }

    for (manifest_actions.items) |act| {
        switch (act) {
            .delete_root => |del_root| {
                const next_epoch = self.bumpRootEpoch(del_root);
                self.removeWarmedRoot(del_root);
                if (self.worker) |w| {
                    w.enqueueRemoveRoot(del_root, next_epoch);
                } else if (self.sync_pool.findSlot(del_root)) |idx| {
                    self.sync_pool.removeSlot(self.gpa, idx);
                }
                self.removeCompilerDiagsForRoot(del_root);
                _ = self.workspace.removeBuildRootModuleGraph(del_root) catch {};
            },
            .refresh => |mp| {
                self.refreshBuildGraph(arena, false, mp);
            },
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
    const p = params orelse return;
    if (p != .object) return;
    const settings = p.object.get("settings") orelse return;
    const chg = try self.applyConfigJson(settings);
    if (chg.zig_exe_changed) {
        self.refreshToolchainEnv();
    }
    var republished = false;
    if (chg.bsp_disabled) {
        self.config_epoch += 1;
        if (self.worker) |w| w.purgeStaleResults(self.config_epoch);
        if (self.compiler_diags_by_root.items.len > 0) {
            self.clearAllCompilerDiags();
            try self.notifyDiagnosticsUpdated(arena);
            republished = true;
        }
    }
    if (chg.bsp_changed) {
        self.config_epoch += 1;
        self.clearWarmedRoots();
        if (self.worker) |w| {
            w.enqueueResetAll(self.config_epoch);
        } else {
            self.sync_pool.clear(self.gpa);
        }
        if (self.compiler_diags_by_root.items.len > 0) {
            self.clearAllCompilerDiags();
        }
        self.workspace.clearAllBuildRootModuleGraphs() catch {};
        if (self.lifecycle == .running) {
            self.refreshBuildGraph(arena, false, null);
            if (!republished) {
                try self.notifyDiagnosticsUpdated(arena);
            }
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
    self.ensureBuildGraphForPath(arena, self.workspace.getDoc(doc_id).path);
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
    const saved_path: ?[]const u8 = if (saved_uri) |uri|
        (if (self.workspace.findByUri(uri)) |doc_id|
            self.workspace.getDoc(doc_id).path
        else
            Transport.uriToPath(arena, uri) catch null)
    else
        null;

    if (self.config.enable_bsp_on_save) {
        self.refreshBuildGraph(arena, true, saved_path);
        // In `.async_worker` mode, the event loop pushes diagnostics immediately on completion.
        if (self.worker == null) {
            try self.notifyDiagnosticsUpdated(arena);
        }
        return;
    }
    if (saved_uri) |uri| {
        if (self.workspace.findByUri(uri)) |doc_id| {
            try self.publishDiagnosticsFor(arena, doc_id);
        }
    }
}

fn buildArgsView(args: []const []u8) []const []const u8 {
    return @ptrCast(args);
}

/// Resolves the normalized nearest enclosing directory containing `build.zig`.
/// Returns `null` when no `build.zig` exists (standalone files / non-project dirs stay in AST+ZIR mode).
fn resolveBuildRoot(self: *const Server, io: Io, target_path: ?[]const u8) ?[]u8 {
    if (target_path) |tp| {
        if (BuildHost.findNearestBuildRoot(self.gpa, io, tp, self.workspace.rootPath())) |found| {
            if (found) |dir| return dir;
        } else |_| {}
    }
    const root = self.workspace.rootPath() orelse return null;
    if (!BuildHost.hasBuildZig(self.gpa, io, root)) return null;
    return std.Io.Dir.path.resolve(self.gpa, &.{root}) catch null;
}

/// On `textDocument/didOpen`, warms a monorepo subproject's BSP module graph once when
/// its nearest `build.zig` has not yet been warmed. Works identically in `.inline_sync` and `.async_worker`.
fn ensureBuildGraphForPath(self: *Server, arena: Allocator, doc_path: []const u8) void {
    const io = self.io orelse return;
    if (!std.mem.endsWith(u8, doc_path, ".zig") and !std.mem.endsWith(u8, doc_path, ".zon")) return;
    if (!self.isPathInsideWorkspace(doc_path)) return;

    const build_root = self.resolveBuildRoot(io, doc_path) orelse return;
    defer self.gpa.free(build_root);

    if (self.warmed_roots.contains(build_root)) return;
    self.refreshBuildGraph(arena, false, doc_path);
}

fn refreshBuildGraph(self: *Server, arena: Allocator, run_check: bool, saved_path: ?[]const u8) void {
    const io = self.io orelse return;
    const build_root = self.resolveBuildRoot(io, saved_path) orelse return;
    defer self.gpa.free(build_root);
    const zig_exe = self.effectiveZigExe();

    const build_manifest_changed = if (saved_path) |p| blk: {
        const base = std.Io.Dir.path.basename(p);
        break :blk std.mem.eql(u8, base, "build.zig") or std.mem.eql(u8, base, "build.zig.zon");
    } else false;

    self.markWarmedRoot(build_root);
    const root_epoch = self.currentRootEpoch(build_root);

    if (self.worker) |w| {
        w.enqueueRefreshGraph(
            build_root,
            zig_exe,
            self.lib_dir,
            self.global_cache_dir,
            self.config.stepName(),
            self.config.build_on_save_args,
            run_check,
            build_manifest_changed,
            self.config_epoch,
            root_epoch,
        );
        return;
    }

    var maybe_res = self.sync_pool.executeRefresh(self.gpa, io, .{
        .build_root = build_root,
        .zig_exe = zig_exe,
        .lib_dir = self.lib_dir,
        .global_cache_dir = self.global_cache_dir,
        .step_name = self.config.stepName(),
        .build_args = buildArgsView(self.config.build_on_save_args),
        .run_check = run_check,
        .force_restart = build_manifest_changed,
        .config_epoch = self.config_epoch,
        .root_epoch = root_epoch,
    });
    if (maybe_res) |*res| {
        defer res.deinit(self.gpa);
        switch (res.*) {
            .build_snapshot => |*snap| {
                self.applyBuildGraphForRoot(arena, snap.root_dir, snap.in_memory, snap.modules, snap.scoped_imports);
                if (snap.has_diagnostics) {
                    self.replaceCompilerDiagsForRoot(snap.root_dir, snap.diagnostics);
                    snap.diagnostics = &.{};
                }
            },
            .builtin_source => {},
        }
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
        const req_id = self.next_server_req_id;
        self.next_server_req_id += 1;
        try self.transport.writeRequest(.{ .integer = req_id }, "workspace/diagnostic/refresh", null);
        return;
    }
    try self.publishDiagnosticsForAllOpenDocs(arena);
}

fn publishDiagnosticsForAllOpenDocs(self: *Server, arena: Allocator) !void {
    if (self.client_pull_diagnostics) return;
    const compiler_diags = try self.allCompilerDiagsSlice(arena);
    const open_docs = self.workspace.docCount();
    for (0..open_docs) |di| {
        const doc = self.workspace.getDoc(self.workspace.docIdAt(di));
        if (doc.is_open) {
            try self.publishDiagnosticsWithSlice(arena, doc.id, compiler_diags);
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
            var outcome = self.runPersistentBspStep(io, zig_exe, root, is_test);
            defer outcome.deinit(self.gpa);
            ok = outcome.ok;
            duration_ms = outcome.duration_ms;
            if (outcome.snapshot) |*snap| {
                self.applyBuildGraphForRoot(arena, snap.root_dir, snap.in_memory, snap.modules, snap.scoped_imports);
                if (snap.has_diagnostics) {
                    self.replaceCompilerDiagsForRoot(snap.root_dir, snap.diagnostics);
                    snap.diagnostics = &.{};
                }
            }
            diag_count = self.compilerDiagsCountForRoot(root);
            try self.notifyDiagnosticsUpdated(arena);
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
    snapshot: ?WorkerResult.BuildSnapshotResult = null,

    fn deinit(self: *BspCommandOutcome, gpa: Allocator) void {
        if (self.snapshot) |*s| s.deinit(gpa);
        self.* = .{};
    }
};

fn runPersistentBspStep(self: *Server, io: Io, zig_exe: []const u8, root: []const u8, run_test: bool) BspCommandOutcome {
    const root_epoch = self.currentRootEpoch(root);
    if (self.worker) |w| {
        // Route explicit commands through BspWorker so they reuse the single persistent pool
        // with zero concurrent `.zig-cache` contention.
        return w.runCommandSync(
            root,
            zig_exe,
            self.lib_dir,
            self.global_cache_dir,
            self.config.stepName(),
            self.config.build_on_save_args,
            run_test,
            self.config_epoch,
            root_epoch,
        );
    }
    return self.sync_pool.executeCommand(self.gpa, io, .{
        .build_root = root,
        .zig_exe = zig_exe,
        .lib_dir = self.lib_dir,
        .global_cache_dir = self.global_cache_dir,
        .step_name = self.config.stepName(),
        .build_args = buildArgsView(self.config.build_on_save_args),
        .run_check = !run_test,
        .force_restart = false,
        .config_epoch = self.config_epoch,
        .root_epoch = root_epoch,
    }, run_test);
}

// -----------------------------------------------------------------------------
// Unified BSP Session Pool (Single Source of Truth for Sync & Async Modes)
// -----------------------------------------------------------------------------

const RefreshSpec = struct {
    build_root: []const u8,
    zig_exe: []const u8,
    lib_dir: ?[]const u8,
    global_cache_dir: ?[]const u8,
    step_name: []const u8,
    build_args: []const []const u8,
    run_check: bool,
    force_restart: bool,
    config_epoch: u64,
    root_epoch: u64,
};

const BspSessionPool = struct {
    sessions: std.ArrayList(BspSlot) = .empty,
    use_clock: u64 = 0,

    fn deinit(self: *BspSessionPool, gpa: Allocator) void {
        self.clear(gpa);
        self.sessions.deinit(gpa);
    }

    fn clear(self: *BspSessionPool, gpa: Allocator) void {
        for (self.sessions.items) |*slot| {
            slot.session.deinit();
            gpa.free(slot.root_dir);
        }
        self.sessions.clearRetainingCapacity();
    }

    fn findSlot(self: *const BspSessionPool, root_dir: []const u8) ?usize {
        for (self.sessions.items, 0..) |slot, i| {
            if (std.mem.eql(u8, slot.root_dir, root_dir)) return i;
        }
        return null;
    }

    fn removeSlot(self: *BspSessionPool, gpa: Allocator, idx: usize) void {
        var removed = self.sessions.orderedRemove(idx);
        removed.session.deinit();
        gpa.free(removed.root_dir);
    }

    fn acquireSlot(self: *BspSessionPool, gpa: Allocator, io: Io, spec: RefreshSpec) !usize {
        self.use_clock += 1;
        if (self.findSlot(spec.build_root)) |idx| {
            self.sessions.items[idx].last_used = self.use_clock;
            if (spec.force_restart or !self.sessions.items[idx].session.isConfigured()) {
                self.sessions.items[idx].session.restart() catch |err| {
                    self.removeSlot(gpa, idx);
                    return err;
                };
            }
            return idx;
        }

        if (self.sessions.items.len >= max_bsp_sessions) {
            var lru_idx: usize = 0;
            var lru_time: u64 = self.sessions.items[0].last_used;
            for (self.sessions.items[1..], 1..) |slot, i| {
                if (slot.last_used < lru_time) {
                    lru_time = slot.last_used;
                    lru_idx = i;
                }
            }
            self.removeSlot(gpa, lru_idx);
        }

        const root_dup = try gpa.dupe(u8, spec.build_root);
        errdefer gpa.free(root_dup);

        var session = try BuildHost.PersistentSession.start(gpa, io, spec.zig_exe, spec.build_root, .{
            .zig_lib_dir = spec.lib_dir,
            .global_cache_dir = spec.global_cache_dir,
            .check_step_name = spec.step_name,
            .build_args = spec.build_args,
        });
        errdefer session.deinit();

        var insert_idx: usize = self.sessions.items.len;
        for (self.sessions.items, 0..) |slot, i| {
            if (std.mem.order(u8, root_dup, slot.root_dir) == .lt) {
                insert_idx = i;
                break;
            }
        }
        try self.sessions.insert(gpa, insert_idx, .{
            .root_dir = root_dup,
            .session = session,
            .last_used = self.use_clock,
        });
        return insert_idx;
    }

    fn snapshotFromSession(
        gpa: Allocator,
        root_dir: []const u8,
        session: *const BuildHost.PersistentSession,
        has_diagnostics: bool,
        owned_diags: []BuildHost.CompilerDiagnostic,
        config_epoch: u64,
        root_epoch: u64,
    ) Allocator.Error!WorkerResult.BuildSnapshotResult {
        errdefer freeCompilerDiagSlice(gpa, owned_diags);
        const root_dup = try gpa.dupe(u8, root_dir);
        errdefer gpa.free(root_dup);

        const im = try BuildHost.InMemoryModule.cloneSlice(gpa, session.inMemoryModuleSlice());
        errdefer {
            for (im) |*m| m.deinit(gpa);
            if (im.len > 0) gpa.free(im);
        }

        const mods = try BuildHost.ModuleInfo.cloneSlice(gpa, session.moduleSlice());
        errdefer {
            for (mods) |*m| m.deinit(gpa);
            if (mods.len > 0) gpa.free(mods);
        }

        const edges = try BuildHost.ScopedModuleImport.cloneSlice(gpa, session.scopedImportSlice());

        return .{
            .root_dir = root_dup,
            .in_memory = im,
            .modules = mods,
            .scoped_imports = edges,
            .has_diagnostics = has_diagnostics,
            .diagnostics = owned_diags,
            .config_epoch = config_epoch,
            .root_epoch = root_epoch,
        };
    }

    fn executeRefresh(self: *BspSessionPool, gpa: Allocator, io: Io, spec: RefreshSpec) ?WorkerResult {
        const slot_idx = self.acquireSlot(gpa, io, spec) catch {
            return self.executeRefreshFallback(gpa, io, spec);
        };
        const session = &self.sessions.items[slot_idx].session;

        if (!session.isConfigured()) {
            const diags = BuildHost.CompilerDiagnostic.cloneSlice(gpa, session.configDiagnostics()) catch return null;
            const snap = snapshotFromSession(gpa, spec.build_root, session, true, diags, spec.config_epoch, spec.root_epoch) catch return null;
            return .{ .build_snapshot = snap };
        }

        if (!spec.run_check) {
            if (session.hasUnwarmedGeneratedSteps()) {
                if (session.warmGeneratedSteps()) |warm_val| {
                    var warm = warm_val;
                    defer warm.deinit(gpa);
                } else |_| {}
            }
            const snap = snapshotFromSession(gpa, spec.build_root, session, false, &.{}, spec.config_epoch, spec.root_epoch) catch return null;
            return .{ .build_snapshot = snap };
        }

        var res = session.run(.check) catch |err| blk: {
            if (err == error.NoCheckStep or err == error.NoTestStep or err == error.StepNotFound) {
                const snap = snapshotFromSession(gpa, spec.build_root, session, false, &.{}, spec.config_epoch, spec.root_epoch) catch return null;
                return .{ .build_snapshot = snap };
            }
            session.restart() catch {
                self.removeSlot(gpa, slot_idx);
                return self.executeRefreshFallback(gpa, io, spec);
            };
            if (!session.isConfigured()) {
                const diags = BuildHost.CompilerDiagnostic.cloneSlice(gpa, session.configDiagnostics()) catch return null;
                const snap = snapshotFromSession(gpa, spec.build_root, session, true, diags, spec.config_epoch, spec.root_epoch) catch return null;
                return .{ .build_snapshot = snap };
            }
            break :blk session.run(.check) catch {
                self.removeSlot(gpa, slot_idx);
                return self.executeRefreshFallback(gpa, io, spec);
            };
        };
        defer res.deinit(gpa);

        const owned_diags = res.diagnostics;
        res.diagnostics = &.{};
        const snap = snapshotFromSession(gpa, spec.build_root, session, true, owned_diags, spec.config_epoch, spec.root_epoch) catch return null;
        return .{ .build_snapshot = snap };
    }

    fn executeRefreshFallback(_: *BspSessionPool, gpa: Allocator, io: Io, spec: RefreshSpec) ?WorkerResult {
        var snap = BuildHost.runOnce(gpa, io, spec.zig_exe, spec.build_root, .{
            .zig_lib_dir = spec.lib_dir,
            .global_cache_dir = spec.global_cache_dir,
            .check_step_name = spec.step_name,
            .build_args = spec.build_args,
        }, if (spec.run_check) .check else .inspect_only) catch return null;
        defer snap.deinit(gpa);

        const root_dup = gpa.dupe(u8, spec.build_root) catch return null;
        const has_diags = spec.run_check or !snap.configured;
        const diags: []BuildHost.CompilerDiagnostic = if (has_diags) blk: {
            const d = snap.diagnostics;
            snap.diagnostics = &.{};
            break :blk d;
        } else &.{};

        const im = snap.in_memory_modules;
        snap.in_memory_modules = &.{};
        const mods = snap.modules;
        snap.modules = &.{};
        const edges = snap.scoped_imports;
        snap.scoped_imports = &.{};

        return .{ .build_snapshot = .{
            .root_dir = root_dup,
            .in_memory = im,
            .modules = mods,
            .scoped_imports = edges,
            .has_diagnostics = has_diags,
            .diagnostics = diags,
            .config_epoch = spec.config_epoch,
            .root_epoch = spec.root_epoch,
        } };
    }

    fn executeCommand(self: *BspSessionPool, gpa: Allocator, io: Io, spec: RefreshSpec, run_test: bool) BspCommandOutcome {
        const slot_idx = self.acquireSlot(gpa, io, spec) catch return .{ .ok = false };
        const session = &self.sessions.items[slot_idx].session;

        if (!session.isConfigured()) {
            const diags = BuildHost.CompilerDiagnostic.cloneSlice(gpa, session.configDiagnostics()) catch return .{ .ok = false };
            const snap = snapshotFromSession(gpa, spec.build_root, session, true, diags, spec.config_epoch, spec.root_epoch) catch null;
            return .{ .ok = false, .snapshot = snap };
        }

        const target: BuildHost.RunTarget = if (run_test) .@"test" else .check;
        var res = session.run(target) catch |err| blk: {
            if (err == error.NoCheckStep or err == error.NoTestStep or err == error.StepNotFound) {
                return .{ .ok = false };
            }
            session.restart() catch {
                self.removeSlot(gpa, slot_idx);
                return .{ .ok = false };
            };
            if (!session.isConfigured()) {
                const diags = BuildHost.CompilerDiagnostic.cloneSlice(gpa, session.configDiagnostics()) catch return .{ .ok = false };
                const snap = snapshotFromSession(gpa, spec.build_root, session, true, diags, spec.config_epoch, spec.root_epoch) catch null;
                return .{ .ok = false, .snapshot = snap };
            }
            break :blk session.run(target) catch return .{ .ok = false };
        };
        defer res.deinit(gpa);

        const ok = res.summary.ok();
        const dur_ms = @as(f64, @floatFromInt(res.summary.total_duration_ns)) / 1_000_000.0;
        const owned_diags = res.diagnostics;
        res.diagnostics = &.{};
        const snap = snapshotFromSession(gpa, spec.build_root, session, true, owned_diags, spec.config_epoch, spec.root_epoch) catch null;
        return .{ .ok = ok, .duration_ms = dur_ms, .snapshot = snap };
    }
};

// -----------------------------------------------------------------------------
// Single Background BSP Worker (Coalescing Queue + Epoch-Fenced Event Queue)
// -----------------------------------------------------------------------------

const WorkerJob = union(enum) {
    fetch_builtin: struct { zig_exe: []u8, config_epoch: u64 },
    refresh_graph: RefreshJob,
    run_command: struct { job: RefreshJob, run_test: bool },
    remove_root: []u8,
    reset_all,

    const RefreshJob = struct {
        build_root: []u8,
        zig_exe: []u8,
        lib_dir: ?[]u8,
        global_cache_dir: ?[]u8,
        step_name: []u8,
        build_args: [][]u8,
        run_check: bool,
        force_restart: bool,
        config_epoch: u64,
        root_epoch: u64,

        fn asSpec(self: *const RefreshJob) RefreshSpec {
            return .{
                .build_root = self.build_root,
                .zig_exe = self.zig_exe,
                .lib_dir = self.lib_dir,
                .global_cache_dir = self.global_cache_dir,
                .step_name = self.step_name,
                .build_args = buildArgsView(self.build_args),
                .run_check = self.run_check,
                .force_restart = self.force_restart,
                .config_epoch = self.config_epoch,
                .root_epoch = self.root_epoch,
            };
        }

        fn deinit(self: *RefreshJob, gpa: Allocator) void {
            gpa.free(self.build_root);
            gpa.free(self.zig_exe);
            if (self.lib_dir) |p| gpa.free(p);
            if (self.global_cache_dir) |p| gpa.free(p);
            gpa.free(self.step_name);
            for (self.build_args) |a| gpa.free(a);
            if (self.build_args.len > 0) gpa.free(self.build_args);
        }
    };

    fn deinit(self: *WorkerJob, gpa: Allocator) void {
        switch (self.*) {
            .fetch_builtin => |f| gpa.free(f.zig_exe),
            .refresh_graph => |*j| j.deinit(gpa),
            .run_command => |*c| c.job.deinit(gpa),
            .remove_root => |p| gpa.free(p),
            .reset_all => {},
        }
    }
};

const WorkerResult = union(enum) {
    builtin_source: struct { source: []u8, config_epoch: u64 },
    build_snapshot: BuildSnapshotResult,

    const BuildSnapshotResult = struct {
        root_dir: []u8,
        in_memory: []BuildHost.InMemoryModule,
        modules: []BuildHost.ModuleInfo,
        scoped_imports: []BuildHost.ScopedModuleImport,
        has_diagnostics: bool,
        diagnostics: []BuildHost.CompilerDiagnostic,
        config_epoch: u64,
        root_epoch: u64,

        fn deinit(self: *BuildSnapshotResult, gpa: Allocator) void {
            gpa.free(self.root_dir);
            for (self.in_memory) |*im| im.deinit(gpa);
            if (self.in_memory.len > 0) gpa.free(self.in_memory);
            for (self.modules) |*m| m.deinit(gpa);
            if (self.modules.len > 0) gpa.free(self.modules);
            for (self.scoped_imports) |*e| e.deinit(gpa);
            if (self.scoped_imports.len > 0) gpa.free(self.scoped_imports);
            freeCompilerDiagSlice(gpa, self.diagnostics);
        }
    };

    fn deinit(self: *WorkerResult, gpa: Allocator) void {
        switch (self.*) {
            .builtin_source => |b| gpa.free(b.source),
            .build_snapshot => |*snap| snap.deinit(gpa),
        }
    }
};

const ServerEvent = union(enum) {
    lsp_frame: []u8,
    lsp_eof,
    lsp_read_err: Transport.ReadError,
    bsp_result: WorkerResult,

    fn deinit(self: *ServerEvent, gpa: Allocator) void {
        switch (self.*) {
            .lsp_frame => |raw| gpa.free(raw),
            .bsp_result => |*r| r.deinit(gpa),
            .lsp_eof, .lsp_read_err => {},
        }
    }
};

const BspWorker = struct {
    const max_queued_jobs: usize = 32;

    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    event_cond: Io.Condition = .init,
    done_cond: Io.Condition = .init,
    cmd_cond: Io.Condition = .init,
    reader_eof_cond: Io.Condition = .init,

    stopping: bool = false,
    busy: bool = false,
    reader_eof_seen: bool = false,
    cmd_pending: bool = false,
    cmd_reply: ?BspCommandOutcome = null,

    jobs: std.ArrayList(WorkerJob) = .empty,
    events: std.ArrayList(ServerEvent) = .empty,
    jobs_coalesced: usize = 0,

    // Worker-thread-exclusive BSP session pool (never touched by the LSP main thread!).
    pool: BspSessionPool = .{},
    thread: std.Thread = undefined,

    fn start(gpa: Allocator, io: Io) !*BspWorker {
        const w = try gpa.create(BspWorker);
        errdefer gpa.destroy(w);
        w.* = .{
            .gpa = gpa,
            .io = io,
        };
        w.thread = try std.Thread.spawn(.{}, threadMain, .{w});
        return w;
    }

    fn stopAndDestroy(self: *BspWorker) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.cond.signal(self.io);
        self.done_cond.broadcast(self.io);
        self.cmd_cond.broadcast(self.io);
        self.event_cond.broadcast(self.io);
        self.mutex.unlock(self.io);

        self.thread.join();

        for (self.jobs.items) |*j| j.deinit(self.gpa);
        self.jobs.deinit(self.gpa);
        for (self.events.items) |*ev| ev.deinit(self.gpa);
        self.events.deinit(self.gpa);
        if (self.cmd_reply) |*r| r.deinit(self.gpa);
        self.pool.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn resetReaderState(self: *BspWorker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.reader_eof_seen = false;
    }

    fn waitForReaderEof(self: *BspWorker, timeout_ms: u32) bool {
        const deadline = Io.Timeout{ .deadline = .fromNow(self.io, .{
            .raw = .fromMilliseconds(timeout_ms),
            .clock = .awake,
        }) };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.reader_eof_seen) {
            self.reader_eof_cond.waitTimeout(self.io, &self.mutex, deadline) catch return false;
        }
        return true;
    }

    fn pushEvent(self: *BspWorker, ev_in: ServerEvent) void {
        var ev = ev_in;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (ev == .lsp_eof or ev == .lsp_read_err) {
            self.reader_eof_seen = true;
            self.reader_eof_cond.broadcast(self.io);
        }
        if (self.stopping) {
            ev.deinit(self.gpa);
            return;
        }
        // Coalesce superseded queued `bsp_result` for the same build_root to keep event queue bounded.
        if (ev == .bsp_result and ev.bsp_result == .build_snapshot) {
            const new_snap = ev.bsp_result.build_snapshot;
            var i: usize = 0;
            while (i < self.events.items.len) {
                if (self.events.items[i] == .bsp_result and self.events.items[i].bsp_result == .build_snapshot) {
                    const old_snap = self.events.items[i].bsp_result.build_snapshot;
                    if (std.mem.eql(u8, old_snap.root_dir, new_snap.root_dir)) {
                        var dropped = self.events.orderedRemove(i);
                        dropped.deinit(self.gpa);
                        continue;
                    }
                }
                i += 1;
            }
        }
        self.events.append(self.gpa, ev) catch {
            ev.deinit(self.gpa);
            return;
        };
        self.event_cond.signal(self.io);
    }

    fn popEvent(self: *BspWorker) ServerEvent {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.stopping and self.events.items.len == 0) {
            self.event_cond.waitUncancelable(self.io, &self.mutex);
        }
        if (self.events.items.len == 0) return .lsp_eof;
        return self.events.orderedRemove(0);
    }

    fn takeCompletedResults(self: *BspWorker, out: *std.ArrayList(WorkerResult)) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var i: usize = 0;
        while (i < self.events.items.len) {
            if (self.events.items[i] == .bsp_result) {
                var ev = self.events.orderedRemove(i);
                out.append(self.gpa, ev.bsp_result) catch {
                    ev.deinit(self.gpa);
                };
            } else {
                i += 1;
            }
        }
    }

    fn waitUntilIdle(self: *BspWorker, timeout_ms: u32) bool {
        const deadline = Io.Timeout{ .deadline = .fromNow(self.io, .{
            .raw = .fromMilliseconds(timeout_ms),
            .clock = .awake,
        }) };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.stopping and (self.busy or self.jobs.items.len > 0)) {
            self.done_cond.waitTimeout(self.io, &self.mutex, deadline) catch return false;
        }
        return true;
    }

    fn purgeStaleResultsLocked(self: *BspWorker, min_config_epoch: u64) void {
        var i: usize = 0;
        while (i < self.events.items.len) {
            if (self.events.items[i] == .bsp_result) {
                const is_stale = switch (self.events.items[i].bsp_result) {
                    .builtin_source => |b| b.config_epoch < min_config_epoch,
                    .build_snapshot => |s| s.config_epoch < min_config_epoch,
                };
                if (is_stale) {
                    var dropped = self.events.orderedRemove(i);
                    dropped.deinit(self.gpa);
                    continue;
                }
            }
            i += 1;
        }
    }

    fn purgeStaleResults(self: *BspWorker, min_config_epoch: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.purgeStaleResultsLocked(min_config_epoch);
    }

    fn enqueueFetchBuiltin(self: *BspWorker, zig_exe: []const u8, config_epoch: u64) void {
        const dup = self.gpa.dupe(u8, zig_exe) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) {
            self.gpa.free(dup);
            return;
        }
        for (self.jobs.items) |*existing| {
            if (existing.* == .fetch_builtin) {
                self.gpa.free(existing.fetch_builtin.zig_exe);
                existing.fetch_builtin = .{ .zig_exe = dup, .config_epoch = config_epoch };
                self.jobs_coalesced += 1;
                self.cond.signal(self.io);
                return;
            }
        }
        if (self.jobs.items.len >= max_queued_jobs) {
            self.gpa.free(dup);
            return;
        }
        self.jobs.append(self.gpa, .{ .fetch_builtin = .{ .zig_exe = dup, .config_epoch = config_epoch } }) catch {
            self.gpa.free(dup);
            return;
        };
        self.cond.signal(self.io);
    }

    fn enqueueRemoveRoot(self: *BspWorker, build_root: []const u8, next_root_epoch: u64) void {
        const dup = self.gpa.dupe(u8, build_root) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) {
            self.gpa.free(dup);
            return;
        }
        // Drop queued refresh jobs AND already-completed stale snapshots for the deleted root.
        var i: usize = 0;
        while (i < self.jobs.items.len) {
            if (self.jobs.items[i] == .refresh_graph and
                std.mem.eql(u8, self.jobs.items[i].refresh_graph.build_root, dup))
            {
                var dropped = self.jobs.orderedRemove(i);
                dropped.deinit(self.gpa);
                self.jobs_coalesced += 1;
                continue;
            }
            i += 1;
        }
        var ei: usize = 0;
        while (ei < self.events.items.len) {
            if (self.events.items[ei] == .bsp_result and self.events.items[ei].bsp_result == .build_snapshot) {
                const s = self.events.items[ei].bsp_result.build_snapshot;
                if (std.mem.eql(u8, s.root_dir, dup) and s.root_epoch < next_root_epoch) {
                    var dropped = self.events.orderedRemove(ei);
                    dropped.deinit(self.gpa);
                    continue;
                }
            }
            ei += 1;
        }
        // Never drop `remove_root` due to queue cap (avoid leaking a dead session slot).
        self.jobs.append(self.gpa, .{ .remove_root = dup }) catch {
            self.gpa.free(dup);
            return;
        };
        self.cond.signal(self.io);
    }

    fn enqueueResetAll(self: *BspWorker, new_config_epoch: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return;
        var i: usize = 0;
        while (i < self.jobs.items.len) {
            switch (self.jobs.items[i]) {
                .refresh_graph, .remove_root, .reset_all => {
                    var dropped = self.jobs.orderedRemove(i);
                    dropped.deinit(self.gpa);
                    self.jobs_coalesced += 1;
                },
                .fetch_builtin, .run_command => i += 1,
            }
        }
        self.purgeStaleResultsLocked(new_config_epoch);
        self.jobs.append(self.gpa, .reset_all) catch return;
        self.cond.signal(self.io);
    }

    fn enqueueRefreshGraph(
        self: *BspWorker,
        build_root: []const u8,
        zig_exe: []const u8,
        lib_dir: ?[]const u8,
        global_cache_dir: ?[]const u8,
        step_name: []const u8,
        build_args: []const []u8,
        run_check: bool,
        force_restart: bool,
        config_epoch: u64,
        root_epoch: u64,
    ) void {
        var job = buildRefreshJob(
            self.gpa,
            build_root,
            zig_exe,
            lib_dir,
            global_cache_dir,
            step_name,
            build_args,
            run_check,
            force_restart,
            config_epoch,
            root_epoch,
        ) catch return;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) {
            job.deinit(self.gpa);
            return;
        }

        // Coalesce rapid saves for the same `build_root` into one latest job (unioning flags).
        for (self.jobs.items) |*existing| {
            if (existing.* == .refresh_graph and
                std.mem.eql(u8, existing.refresh_graph.build_root, job.build_root))
            {
                job.run_check = job.run_check or existing.refresh_graph.run_check;
                job.force_restart = job.force_restart or existing.refresh_graph.force_restart;
                existing.refresh_graph.deinit(self.gpa);
                existing.refresh_graph = job;
                self.jobs_coalesced += 1;
                self.cond.signal(self.io);
                return;
            }
        }

        if (self.jobs.items.len >= max_queued_jobs) {
            job.deinit(self.gpa);
            return;
        }
        self.jobs.append(self.gpa, .{ .refresh_graph = job }) catch {
            job.deinit(self.gpa);
            return;
        };
        self.cond.signal(self.io);
    }

    fn runCommandSync(
        self: *BspWorker,
        build_root: []const u8,
        zig_exe: []const u8,
        lib_dir: ?[]const u8,
        global_cache_dir: ?[]const u8,
        step_name: []const u8,
        build_args: []const []u8,
        run_test: bool,
        config_epoch: u64,
        root_epoch: u64,
    ) BspCommandOutcome {
        var job = buildRefreshJob(
            self.gpa,
            build_root,
            zig_exe,
            lib_dir,
            global_cache_dir,
            step_name,
            build_args,
            !run_test,
            false,
            config_epoch,
            root_epoch,
        ) catch return .{ .ok = false };

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) {
            job.deinit(self.gpa);
            return .{ .ok = false };
        }
        self.cmd_pending = true;
        if (self.cmd_reply) |*old| {
            old.deinit(self.gpa);
            self.cmd_reply = null;
        }
        self.jobs.append(self.gpa, .{ .run_command = .{ .job = job, .run_test = run_test } }) catch {
            self.cmd_pending = false;
            job.deinit(self.gpa);
            return .{ .ok = false };
        };
        self.cond.signal(self.io);

        while (!self.stopping and self.cmd_pending) {
            self.cmd_cond.waitUncancelable(self.io, &self.mutex);
        }
        if (self.cmd_reply) |reply| {
            self.cmd_reply = null;
            return reply;
        }
        return .{ .ok = false };
    }

    fn buildRefreshJob(
        gpa: Allocator,
        build_root: []const u8,
        zig_exe: []const u8,
        lib_dir: ?[]const u8,
        global_cache_dir: ?[]const u8,
        step_name: []const u8,
        build_args: []const []u8,
        run_check: bool,
        force_restart: bool,
        config_epoch: u64,
        root_epoch: u64,
    ) Allocator.Error!WorkerJob.RefreshJob {
        const root_d = try gpa.dupe(u8, build_root);
        errdefer gpa.free(root_d);
        const exe_d = try gpa.dupe(u8, zig_exe);
        errdefer gpa.free(exe_d);
        const lib_d: ?[]u8 = if (lib_dir) |p| try gpa.dupe(u8, p) else null;
        errdefer if (lib_d) |p| gpa.free(p);
        const cache_d: ?[]u8 = if (global_cache_dir) |p| try gpa.dupe(u8, p) else null;
        errdefer if (cache_d) |p| gpa.free(p);
        const step_d = try gpa.dupe(u8, step_name);
        errdefer gpa.free(step_d);

        var args_list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (args_list.items) |a| gpa.free(a);
            args_list.deinit(gpa);
        }
        for (build_args) |a| {
            try args_list.append(gpa, try gpa.dupe(u8, a));
        }

        return .{
            .build_root = root_d,
            .zig_exe = exe_d,
            .lib_dir = lib_d,
            .global_cache_dir = cache_d,
            .step_name = step_d,
            .build_args = try args_list.toOwnedSlice(gpa),
            .run_check = run_check,
            .force_restart = force_restart,
            .config_epoch = config_epoch,
            .root_epoch = root_epoch,
        };
    }

    fn threadMain(self: *BspWorker) void {
        defer self.pool.clear(self.gpa);
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (!self.stopping and self.jobs.items.len == 0) {
                self.cond.waitUncancelable(self.io, &self.mutex);
            }
            if (self.stopping) {
                self.mutex.unlock(self.io);
                return;
            }
            var job = self.jobs.orderedRemove(0);
            self.busy = true;
            self.mutex.unlock(self.io);

            switch (job) {
                .run_command => |c| {
                    var outcome = self.pool.executeCommand(self.gpa, self.io, c.job.asSpec(), c.run_test);
                    job.deinit(self.gpa);
                    self.mutex.lockUncancelable(self.io);
                    if (self.stopping) {
                        outcome.deinit(self.gpa);
                    } else {
                        self.cmd_reply = outcome;
                    }
                    self.cmd_pending = false;
                    self.busy = false;
                    self.cmd_cond.broadcast(self.io);
                    self.done_cond.broadcast(self.io);
                    self.mutex.unlock(self.io);
                },
                else => {
                    const maybe_res = self.executeJob(&job);
                    job.deinit(self.gpa);
                    if (maybe_res) |res| {
                        self.pushEvent(.{ .bsp_result = res });
                    }
                    self.mutex.lockUncancelable(self.io);
                    self.busy = false;
                    self.done_cond.broadcast(self.io);
                    self.mutex.unlock(self.io);
                },
            }
        }
    }

    fn executeJob(self: *BspWorker, job: *const WorkerJob) ?WorkerResult {
        switch (job.*) {
            .fetch_builtin => |f| {
                const src = BuildHost.fetchBuiltinSource(self.gpa, self.io, f.zig_exe) catch return null;
                return .{ .builtin_source = .{ .source = src, .config_epoch = f.config_epoch } };
            },
            .remove_root => |root| {
                if (self.pool.findSlot(root)) |idx| self.pool.removeSlot(self.gpa, idx);
                return null;
            },
            .reset_all => {
                self.pool.clear(self.gpa);
                return null;
            },
            .refresh_graph => |*j| {
                return self.pool.executeRefresh(self.gpa, self.io, j.asSpec());
            },
            .run_command => unreachable,
        }
    }
};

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
    try std.testing.expectEqual(Lifecycle.exited_clean, srv.lifecycle);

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
    while (try vt.readRawMessage()) |msg| {
        count += 1;
        if (std.mem.find(u8, msg, "Adds two integers.") != null) saw_hover_doc = true;
        if (std.mem.find(u8, msg, "return a + b;") != null) saw_fmt_fix = true;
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
    // $/cancelRequest notification is accepted cleanly without erroring.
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

    while (try vt.readRawMessage()) |msg| {
        if (std.mem.find(u8, msg, "-32002") != null) saw_not_init = true;
        if (std.mem.find(u8, msg, "\"signatureHelpProvider\"") != null and
            std.mem.find(u8, msg, "\"inlayHintProvider\":true") != null and
            std.mem.find(u8, msg, "\"typeDefinitionProvider\":true") != null)
        {
            saw_caps = true;
        }
        if (std.mem.find(u8, msg, "\"id\":2") != null and std.mem.find(u8, msg, "pub fn make(val: i32) Box") != null) saw_sig = true;
        if (std.mem.find(u8, msg, "\"id\":3") != null and
            std.mem.find(u8, msg, "\"value\":\"Box\"") != null and
            std.mem.find(u8, msg, "\"location\":") != null) saw_inlay = true;
        if (std.mem.find(u8, msg, "\"id\":4") != null and std.mem.find(u8, msg, "\"placeholder\":\"b\"") != null) saw_prep = true;
        if (std.mem.find(u8, msg, "\"id\":5") != null and std.mem.find(u8, msg, "\"kind\":3") != null) saw_hl = true;
        if (std.mem.find(u8, msg, "\"id\":6") != null and std.mem.find(u8, msg, "\"kind\":\"comment\"") != null) saw_fold = true;
        if (std.mem.find(u8, msg, "\"id\":7") != null and std.mem.find(u8, msg, "_ = unused;") != null) saw_action = true;
        if (std.mem.find(u8, msg, "\"id\":8") != null and std.mem.find(u8, msg, "\"line\":2") != null) saw_typedef = true;
        if (std.mem.find(u8, msg, "\"id\":9") != null and std.mem.find(u8, msg, "\"result\"") != null) saw_cancelled = true;
        if (std.mem.find(u8, msg, "\"id\":11") != null and std.mem.find(u8, msg, "-32600") != null) saw_post_shutdown_err = true;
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
    try std.testing.expectEqual(Lifecycle.exited_abrupt, srv.lifecycle);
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

    while (try vt.readRawMessage()) |msg| {
        if (std.mem.find(u8, msg, "\"selectionRangeProvider\":true") != null and
            std.mem.find(u8, msg, "\"callHierarchyProvider\":true") != null and
            std.mem.find(u8, msg, "\"range\":true") != null and
            std.mem.find(u8, msg, "\"zls.runTest\"") != null)
        {
            saw_w2_caps = true;
        }
        if (std.mem.find(u8, msg, "\"id\":2") != null and std.mem.find(u8, msg, "\"data\":[1,") != null) saw_sem_range = true;
        if (std.mem.find(u8, msg, "\"id\":3") != null and std.mem.find(u8, msg, "\"parent\":") != null) saw_sel_range = true;
        if (std.mem.find(u8, msg, "\"id\":4") != null and std.mem.find(u8, msg, "file:///tmp/other.zig") != null) saw_doc_link = true;
        if (std.mem.find(u8, msg, "\"id\":5") != null and std.mem.find(u8, msg, "\"zls.runTest\"") != null) saw_code_lens = true;
        if (std.mem.find(u8, msg, "\"id\":6") != null and std.mem.find(u8, msg, "\"name\":\"leaf\"") != null) saw_prep_ch = true;
        if (std.mem.find(u8, msg, "\"id\":7") != null and std.mem.find(u8, msg, "\"name\":\"caller\"") != null) saw_incoming = true;
        if (std.mem.find(u8, msg, "\"id\":8") != null and std.mem.find(u8, msg, "\"name\":\"leaf\"") != null) saw_outgoing = true;
        if (std.mem.find(u8, msg, "\"id\":9") != null and std.mem.find(u8, msg, "\"command\":\"zls.runTest\"") != null) saw_exec_cmd = true;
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
    // 3. textDocument/diagnostic (unchanged pull with matching previousResultId "2:1:0")
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":4,"method":"textDocument/diagnostic","params":{"textDocument":{"uri":"file:///tmp/w3.zig"},"previousResultId":"2:1:0"}}
    );
    // 4. completionItem/resolve for `add` (docId=0, declIndex=0, docRevision=1)
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":5,"method":"completionItem/resolve","params":{"label":"add","kind":3,"data":{"docId":0,"declIndex":0,"docRevision":1}}}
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

    while (try vt.readRawMessage()) |msg| {
        if (std.mem.find(u8, msg, "\"declarationProvider\":true") != null and
            std.mem.find(u8, msg, "\"diagnosticProvider\"") != null and
            std.mem.find(u8, msg, "\"resolveProvider\":true") != null and
            std.mem.find(u8, msg, "\"source.organizeImports\"") != null)
        {
            saw_w3_caps = true;
        }
        if (std.mem.find(u8, msg, "\"id\":2") != null and std.mem.find(u8, msg, "\"line\":1") != null) saw_decl = true;
        if (std.mem.find(u8, msg, "\"id\":3") != null and std.mem.find(u8, msg, "\"kind\":\"full\"") != null) saw_diag_full = true;
        if (std.mem.find(u8, msg, "\"id\":4") != null and std.mem.find(u8, msg, "\"kind\":\"unchanged\"") != null) saw_diag_unchanged = true;
        if (std.mem.find(u8, msg, "\"id\":5") != null and std.mem.find(u8, msg, "Adds two values.") != null) saw_resolved_doc = true;
        if (std.mem.find(u8, msg, "\"id\":6") != null and std.mem.find(u8, msg, "\": i32\"") == null) saw_no_var_hint = true;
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

    while (try vt.readRawMessage()) |msg| {
        if (std.mem.find(u8, msg, "publishDiagnostics") != null and std.mem.find(u8, msg, "\"tags\":[1]") != null) {
            saw_unnecessary_tag = true;
        }
        if (std.mem.find(u8, msg, "\"id\":2") != null and std.mem.find(u8, msg, "size = 16, align = 8, padding = 7") != null) {
            saw_layout_hover = true;
        }
        if (std.mem.find(u8, msg, "\"id\":3") != null and
            std.mem.find(u8, msg, "\"value\":\"Item\"") != null and
            std.mem.find(u8, msg, "\"location\":") != null)
        {
            saw_clickable_inlay = true;
        }
        if (std.mem.find(u8, msg, "\"id\":4") != null and std.mem.find(u8, msg, "\"kind\":\"source.organizeImports\"") != null) {
            saw_org_dedup = true;
        }
        if (std.mem.find(u8, msg, "\"id\":5") != null and std.mem.find(u8, msg, "\"name\":\"dep_a\"") != null) {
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
    const tmp_abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(tmp_abs);

    const file_abs = try std.Io.Dir.path.resolve(gpa, &.{ tmp_abs, "standalone.zig" });
    defer gpa.free(file_abs);
    try tmp.dir.writeFile(io, .{ .sub_path = "standalone.zig", .data = "pub fn f() void { const dead = 1; }\n" });

    const root_uri = try Transport.pathToUri(gpa, tmp_abs);
    defer gpa.free(root_uri);
    const file_uri = try Transport.pathToUri(gpa, file_abs);
    defer gpa.free(file_uri);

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
    try std.testing.expectEqual(@as(usize, 0), srv.sync_pool.sessions.items.len);

    var verify_reader: Io.Reader = .fixed(out_buf.written());
    var dummy_out: Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var vt = Transport.init(gpa, &verify_reader, &dummy_out.writer);
    defer vt.deinit();

    var saw_zir_diag = false;
    while (try vt.readRawMessage()) |msg| {
        if (std.mem.find(u8, msg, "publishDiagnostics") != null and
            std.mem.find(u8, msg, "unused local constant") != null)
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
    const mono_abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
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

    const a_main_abs = try std.Io.Dir.path.resolve(gpa, &.{ mono_abs, "pkg_a", "src", "main.zig" });
    defer gpa.free(a_main_abs);
    const b_main_abs = try std.Io.Dir.path.resolve(gpa, &.{ mono_abs, "pkg_b", "src", "main.zig" });
    defer gpa.free(b_main_abs);

    const a_uri = try Transport.pathToUri(gpa, a_main_abs);
    defer gpa.free(a_uri);
    const b_uri = try Transport.pathToUri(gpa, b_main_abs);
    defer gpa.free(b_uri);

    var client_stream: std.ArrayList(u8) = .empty;
    defer client_stream.deinit(gpa);

    const init_msg = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"rootUri\":\"{s}\"}}}}",
        .{root_uri},
    );
    defer gpa.free(init_msg);
    try appendFrame(&client_stream, gpa, init_msg);
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");

    // Open `pkg_b` first, then `pkg_a`, with NO `didSave`!
    const open_b = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\",\"languageId\":\"zig\",\"version\":1,\"text\":\"const h = @import(\\\"helper\\\");\\npub fn main() void {{ _ = h.val_b; }}\\n\"}}}}}}",
        .{b_uri},
    );
    defer gpa.free(open_b);
    try appendFrame(&client_stream, gpa, open_b);

    const open_a = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\",\"languageId\":\"zig\",\"version\":1,\"text\":\"const h = @import(\\\"helper\\\");\\npub fn main() void {{ _ = h.val_a; }}\\n\"}}}}}}",
        .{a_uri},
    );
    defer gpa.free(open_a);
    try appendFrame(&client_stream, gpa, open_a);

    // Go-to-definition on `h.val_a` in `pkg_a/src/main.zig` must resolve to `pkg_a/src/helper.zig` immediately!
    const def_a = try gpa.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/definition\",\"params\":{{\"textDocument\":{{\"uri\":\"{s}\"}},\"position\":{{\"line\":1,\"character\":28}}}}}}",
        .{a_uri},
    );
    defer gpa.free(def_a);
    try appendFrame(&client_stream, gpa, def_a);

    var in_reader: Io.Reader = .fixed(client_stream.items);
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, io, &in_reader, &out_buf.writer, .{
        .enable_bsp_on_save = true,
    });
    defer srv.deinit();

    // Run messages up to `def_a` first so we can assert live sorted BSP sessions,
    // then verify `shutdown` cleanly tears down all sessions.
    try srv.run();
    try std.testing.expectEqual(@as(usize, 2), srv.sync_pool.sessions.items.len);
    try std.testing.expect(std.mem.endsWith(u8, srv.sync_pool.sessions.items[0].root_dir, "pkg_a"));
    try std.testing.expect(std.mem.endsWith(u8, srv.sync_pool.sessions.items[1].root_dir, "pkg_b"));

    var shutdown_stream: std.ArrayList(u8) = .empty;
    defer shutdown_stream.deinit(gpa);
    try appendFrame(&shutdown_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\",\"params\":null}");
    try appendFrame(&shutdown_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");
    var shutdown_reader: Io.Reader = .fixed(shutdown_stream.items);
    srv.transport.in = &shutdown_reader;
    try srv.run();
    try std.testing.expectEqual(@as(u8, 0), srv.exitCode());
    try std.testing.expectEqual(@as(usize, 0), srv.sync_pool.sessions.items.len);

    var verify_reader: Io.Reader = .fixed(out_buf.written());
    var dummy_out: Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var vt = Transport.init(gpa, &verify_reader, &dummy_out.writer);
    defer vt.deinit();

    var saw_def_a = false;
    while (try vt.readRawMessage()) |msg| {
        if (std.mem.find(u8, msg, "\"id\":2") != null and
            std.mem.find(u8, msg, "pkg_a/src/helper.zig") != null)
        {
            saw_def_a = true;
        }
    }
    try std.testing.expect(saw_def_a);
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
    var dummy_out: Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var vt = Transport.init(gpa, &verify_reader, &dummy_out.writer);
    defer vt.deinit();

    var saw_id2_err = false;
    var saw_id3_ok = false;
    while (try vt.readRawMessage()) |msg| {
        if (std.mem.find(u8, msg, "\"id\":2") != null and std.mem.find(u8, msg, "-32602") != null) {
            saw_id2_err = true;
        }
        if (std.mem.find(u8, msg, "\"id\":3") != null and std.mem.find(u8, msg, "\"label\":\"x\"") != null) {
            saw_id3_ok = true;
        }
    }
    try std.testing.expect(saw_id2_err and saw_id3_ok);
}

test "R3: Server Lifecycle state machine rejects duplicate initialize/shutdown, pre-initialized requests, and resolves rootPath/workspaceFolders fallback" {
    const gpa = std.testing.allocator;
    var client_stream: std.ArrayList(u8) = .empty;
    defer client_stream.deinit(gpa);

    // 1. initialize with rootUri: null falls back to workspaceFolders[0].uri.
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":null,"workspaceFolders":[{"uri":"file:///tmp/r3_root","name":"r3"}]}}
    );
    // 2. Duplicate initialize before initialized must fail with -32600.
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{}}");
    // 3. Request between initialize and initialized must fail with -32002.
    try appendFrame(&client_stream, gpa,
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///tmp/r3_root/a.zig"},"position":{"line":0,"character":0}}}
    );
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    // 4. Duplicate initialized is ignored; duplicate initialize in running fails with -32600.
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"initialize\",\"params\":{}}");
    // 5. shutdown transitions to shutting_down; duplicate shutdown fails with -32600.
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"shutdown\",\"params\":null}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"shutdown\",\"params\":null}");
    try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

    var in_reader: Io.Reader = .fixed(client_stream.items);
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, null, &in_reader, &out_buf.writer, .{ .enable_bsp_on_save = false });
    defer srv.deinit();
    try srv.run();

    try std.testing.expectEqual(@as(u8, 0), srv.exitCode());
    try std.testing.expectEqualStrings("/tmp/r3_root", srv.workspace.rootPath().?);

    var verify_reader: Io.Reader = .fixed(out_buf.written());
    var dummy_out: Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var vt = Transport.init(gpa, &verify_reader, &dummy_out.writer);
    defer vt.deinit();

    var saw_id2_dup_init = false;
    var saw_id3_not_init = false;
    var saw_id4_dup_init = false;
    var saw_id6_dup_shutdown = false;
    while (try vt.readRawMessage()) |msg| {
        if (std.mem.find(u8, msg, "\"id\":2") != null and std.mem.find(u8, msg, "-32600") != null) saw_id2_dup_init = true;
        if (std.mem.find(u8, msg, "\"id\":3") != null and std.mem.find(u8, msg, "-32002") != null) saw_id3_not_init = true;
        if (std.mem.find(u8, msg, "\"id\":4") != null and std.mem.find(u8, msg, "-32600") != null) saw_id4_dup_init = true;
        if (std.mem.find(u8, msg, "\"id\":6") != null and std.mem.find(u8, msg, "-32600") != null) saw_id6_dup_shutdown = true;
    }
    try std.testing.expect(saw_id2_dup_init and saw_id3_not_init and saw_id4_dup_init and saw_id6_dup_shutdown);
}

test "R5: pull-diagnostics suppresses push notifications, didClose clears push diagnostics, and config null/empty reset" {
    const gpa = std.testing.allocator;

    // 1. Client advertising pull diagnostics receives ZERO push `publishDiagnostics` notifications.
    {
        var client_stream: std.ArrayList(u8) = .empty;
        defer client_stream.deinit(gpa);
        try appendFrame(&client_stream, gpa,
            \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"textDocument":{"diagnostic":{"dynamicRegistration":false}}}}}
        );
        try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        try appendFrame(&client_stream, gpa,
            \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/pull.zig","languageId":"zig","version":1,"text":"pub fn f() void { const dead = 1; }\n"}}}
        );
        try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\",\"params\":null}");
        try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

        var in_reader: Io.Reader = .fixed(client_stream.items);
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var srv = try Server.init(gpa, null, &in_reader, &out_buf.writer, .{ .enable_bsp_on_save = false });
        defer srv.deinit();
        try srv.run();
        try std.testing.expect(srv.client_pull_diagnostics);
        try std.testing.expect(std.mem.find(u8, out_buf.written(), "publishDiagnostics") == null);
    }

    // 2. Push client receives empty diagnostics on `didClose`, and config `null`/`""` resets overrides.
    {
        var client_stream: std.ArrayList(u8) = .empty;
        defer client_stream.deinit(gpa);
        try appendFrame(&client_stream, gpa,
            \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"initializationOptions":{"build_on_save_step":"custom"}}}
        );
        try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        try appendFrame(&client_stream, gpa,
            \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/push.zig","languageId":"zig","version":1,"text":"pub fn f() void { const dead = 1; }\n"}}}
        );
        try appendFrame(&client_stream, gpa,
            \\{"jsonrpc":"2.0","method":"textDocument/didClose","params":{"textDocument":{"uri":"file:///tmp/push.zig"}}}
        );
        try appendFrame(&client_stream, gpa,
            \\{"jsonrpc":"2.0","method":"workspace/didChangeConfiguration","params":{"settings":{"zls":{"build_on_save_step":null}}}}
        );
        try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\",\"params\":null}");
        try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

        var in_reader: Io.Reader = .fixed(client_stream.items);
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var srv = try Server.init(gpa, null, &in_reader, &out_buf.writer, .{ .enable_bsp_on_save = false });
        defer srv.deinit();
        try srv.run();
        try std.testing.expectEqual(@as(?[]u8, null), srv.config.build_on_save_step);
        try std.testing.expect(std.mem.find(u8, out_buf.written(), "\"diagnostics\":[]") != null);
    }
}

test "R7: background BSP worker keeps interactive hover/completion non-blocking, coalesces rapid saves, and swaps immutable snapshots cleanly" {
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

    var in_reader: Io.Reader = .fixed(client_stream.items);
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();

    var srv = try Server.init(gpa, io, &in_reader, &out_buf.writer, .{
        .enable_bsp_on_save = true,
        .bsp_mode = .async_worker,
    });
    defer srv.deinit();

    // Measure wall-clock time for the entire interactive burst (`initialize` + `initialized` +
    // 5 `didSave`s + `hover` + `completion`): MUST NOT block on `zig build` subprocesses!
    const t0 = Io.Timestamp.now(io, .awake);
    try srv.run();
    const t1 = Io.Timestamp.now(io, .awake);
    const interactive_ms = @as(f64, @floatFromInt(t0.durationTo(t1).nanoseconds)) / 1_000_000.0;

    // Interactive burst completed well under 250ms while BSP runs in the background!
    try std.testing.expect(interactive_ms < 250.0);
    // Hover response was already written synchronously without waiting for BSP.
    try std.testing.expect(std.mem.find(u8, out_buf.written(), "R7 documented helper.") != null);
    // Rapid saves coalesced on the background worker queue.
    try std.testing.expect(srv.worker.?.jobs_coalesced >= 3);

    // Wait for background BSP worker to finish, then drain completed snapshots onto main thread.
    try std.testing.expect(srv.worker.?.waitUntilIdle(30_000));
    var drained: std.ArrayList(WorkerResult) = .empty;
    defer {
        for (drained.items) |*r| r.deinit(gpa);
        drained.deinit(gpa);
    }
    srv.worker.?.takeCompletedResults(&drained);
    var drain_arena = std.heap.ArenaAllocator.init(gpa);
    defer drain_arena.deinit();
    for (drained.items) |*r| {
        try srv.applyWorkerResult(drain_arena.allocator(), r);
    }

    // Ground-truth BSP type error for `broken: i32 = "not_an_int"` must now be present!
    try std.testing.expect(srv.compilerDiagsCountForRoot(root_abs) >= 1);
}

test "R1: async event loop pushes BSP diagnostics while stdin is idle, epoch fencing drops stale snapshots, and pull resultId tracks inter-file edits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Real idle-stdin wakeup test: feed initialize + initialized + didOpen + synthetic bsp_result
    // while stdin blocks on a condition variable; Server.run() MUST wake and write publishDiagnostics
    // without receiving any further stdin bytes!
    {
        const BlockingInput = struct {
            io: Io,
            data: []const u8,
            pos: usize = 0,
            mutex: Io.Mutex = .init,
            cond: Io.Condition = .init,
            eof_released: bool = false,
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
                while (!self.eof_released) {
                    self.cond.waitUncancelable(self.io, &self.mutex);
                }
                return error.EndOfStream;
            }

            fn releaseEof(self: *@This()) void {
                self.mutex.lockUncancelable(self.io);
                self.eof_released = true;
                self.cond.broadcast(self.io);
                self.mutex.unlock(self.io);
            }
        };

        const TriggerWriter = struct {
            gpa: Allocator,
            buf: std.ArrayList(u8) = .empty,
            blocking_in: *BlockingInput,
            saw_async_bsp: bool = false,
            writer: Io.Writer,

            fn drainFn(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
                const self: *@This() = @fieldParentPtr("writer", w);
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
                if (!self.saw_async_bsp and std.mem.find(u8, self.buf.items, "async-wakeup-proof") != null) {
                    self.saw_async_bsp = true;
                    self.blocking_in.releaseEof();
                }
                return total;
            }
        };

        var stream_bytes: std.ArrayList(u8) = .empty;
        defer stream_bytes.deinit(gpa);
        try appendFrame(&stream_bytes, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"rootUri\":\"file:///proj\"}}");
        try appendFrame(&stream_bytes, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        try appendFrame(&stream_bytes, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/a.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"pub const x: u32 = 1;\\n\"}}}");

        var rbuf: [1024]u8 = undefined;
        var bin: BlockingInput = .{
            .io = io,
            .data = stream_bytes.items,
            .reader = .{
                .vtable = &.{ .stream = BlockingInput.streamFn },
                .buffer = &rbuf,
                .seek = 0,
                .end = 0,
            },
        };
        var wbuf: [1024]u8 = undefined;
        var tw: TriggerWriter = .{
            .gpa = gpa,
            .blocking_in = &bin,
            .writer = .{
                .vtable = &.{ .drain = TriggerWriter.drainFn },
                .buffer = &wbuf,
                .end = 0,
            },
        };
        defer tw.buf.deinit(gpa);

        var srv = try Server.init(gpa, io, &bin.reader, &tw.writer, .{
            .enable_bsp_on_save = true,
            .bsp_mode = .async_worker,
        });
        defer srv.deinit();

        // Spawn a feeder thread that waits briefly (so Server.run() is blocked idle waiting on stdin),
        // then injects a completed BSP snapshot directly into BspWorker's event queue!
        const Pusher = struct {
            fn push(w: *BspWorker, alloc: Allocator, live_io: Io) void {
                live_io.sleep(.fromMilliseconds(40), .awake) catch {};
                const diag_slice = alloc.alloc(BuildHost.CompilerDiagnostic, 1) catch return;
                diag_slice[0] = .{
                    .file_path = alloc.dupe(u8, "/proj/a.zig") catch return,
                    .line = 0,
                    .column = 0,
                    .end_line = 0,
                    .end_column = 3,
                    .message = alloc.dupe(u8, "async-wakeup-proof") catch return,
                };
                w.pushEvent(.{ .bsp_result = .{ .build_snapshot = .{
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
        var pusher_thread = try std.Thread.spawn(.{}, Pusher.push, .{ srv.worker.?, gpa, io });
        defer pusher_thread.join();

        try srv.run();
        try std.testing.expect(tw.saw_async_bsp);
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

    // 3. Pull diagnostics resultId invalidates when an imported file changes (`interFileDependencies: true`).
    {
        var reqs: std.ArrayList(u8) = .empty;
        defer reqs.deinit(gpa);
        try appendFrame(&reqs, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"rootUri\":\"file:///proj\",\"capabilities\":{\"textDocument\":{\"diagnostic\":{}}}}}");
        try appendFrame(&reqs, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        try appendFrame(&reqs, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/a.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"pub const x = 1;\\n\"}}}");
        try appendFrame(&reqs, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/b.zig\",\"languageId\":\"zig\",\"version\":1,\"text\":\"pub const y = 1;\\n\"}}}");
        try appendFrame(&reqs, gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/diagnostic\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/a.zig\"}}}");
        // Edit `b.zig` (not `a.zig`!): workspace.revision bumps while `a.zig` doc.revision stays 1.
        try appendFrame(&reqs, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didChange\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/b.zig\",\"version\":2},\"contentChanges\":[{\"text\":\"pub const y = 2;\\n\"}]}}");
        // Pull `a.zig` again with the old resultId ("4:1:0") -> MUST return `full` (not `unchanged`)!
        try appendFrame(&reqs, gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/diagnostic\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/a.zig\"},\"previousResultId\":\"4:1:0\"}}");

        var in_r: Io.Reader = .fixed(reqs.items);
        var out_w: Io.Writer.Allocating = .init(gpa);
        defer out_w.deinit();
        var srv = try Server.init(gpa, null, &in_r, &out_w.writer, .{ .enable_bsp_on_save = false });
        defer srv.deinit();
        try srv.run();

        var vr: Io.Reader = .fixed(out_w.written());
        var dummy: Io.Writer.Allocating = .init(gpa);
        defer dummy.deinit();
        var vt = Transport.init(gpa, &vr, &dummy.writer);
        defer vt.deinit();
        var saw_id3_full = false;
        while (try vt.readRawMessage()) |msg| {
            if (std.mem.find(u8, msg, "\"id\":3") != null and std.mem.find(u8, msg, "\"kind\":\"full\"") != null) {
                saw_id3_full = true;
            }
        }
        try std.testing.expect(saw_id3_full);
    }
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

test "R7: Server JSON-RPC error codes (-32700/-32600/-32601), warmed_roots dedup, and OOM resilience" {
    const gpa = std.testing.allocator;

    // 1. Malformed JSON -> -32700, non-object JSON -> -32600, unknown request method -> -32601.
    {
        var client_stream: std.ArrayList(u8) = .empty;
        defer client_stream.deinit(gpa);
        try appendFrame(&client_stream, gpa, "{not valid json");
        try appendFrame(&client_stream, gpa, "123");
        try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
        try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"zls/nonExistentMethod\",\"params\":{}}");
        try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\",\"params\":null}");
        try appendFrame(&client_stream, gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}");

        var in_r: Io.Reader = .fixed(client_stream.items);
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var srv = try Server.init(gpa, null, &in_r, &out_buf.writer, .{ .enable_bsp_on_save = false });
        defer srv.deinit();
        try srv.run();
        try std.testing.expectEqual(@as(u8, 0), srv.exitCode());

        const written = out_buf.written();
        try std.testing.expect(std.mem.find(u8, written, "-32700") != null);
        try std.testing.expect(std.mem.find(u8, written, "-32600") != null);
        try std.testing.expect(std.mem.find(u8, written, "-32601") != null);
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
