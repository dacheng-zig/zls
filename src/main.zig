//! `zls` CLI & LSP Server Entrypoint (Zig 0.17 Juicy Main).
//!
//! Modes:
//!   zls [--config-path <file>] Run LSP server over stdio
//!   zls --version              Print zls version (SemVer)
//!   zls --check [dir]          Inspect Zig 0.17 BSP build graph & run check diagnostics
//!   zls --test [dir]           Run project tests natively via Zig 0.17 BSP
//!   zls --watch [dir]          Stream live Zig 0.17 BSP incremental rebuilds (`watch: true`)
//!   zls --bench <file>         Micro-benchmark cold AST/Index/ZIR & warm LSP query latency

const std = @import("std");
const Io = std.Io;
const zls = @import("zls");

const LspFlags = struct {
    config_path: ?[]const u8 = null,
    log_level: ?[]const u8 = null,
    log_file: ?[]const u8 = null,
    enable_debug_log: bool = false,
};

const ParseLspFlagsResult = union(enum) {
    ok: LspFlags,
    missing_value: []const u8,
    unknown_arg: []const u8,
};

fn takeFlagValue(args: []const []const u8, idx: *usize, comptime name: []const u8, out: *?[]const u8) ?[]const u8 {
    const arg = args[idx.*];
    if (std.mem.eql(u8, arg, name)) {
        if (idx.* + 1 >= args.len) return name;
        idx.* += 1;
        out.* = args[idx.*];
        return null;
    }
    const eq_prefix = name ++ "=";
    if (std.mem.startsWith(u8, arg, eq_prefix)) {
        const val = arg[eq_prefix.len..];
        if (val.len == 0) return name;
        out.* = val;
        return null;
    }
    return "";
}

fn parseLspFlags(args: []const []const u8) ParseLspFlagsResult {
    var flags: LspFlags = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (takeFlagValue(args, &i, "--config-path", &flags.config_path)) |missing| {
            if (missing.len > 0) return .{ .missing_value = missing };
        } else continue;
        if (takeFlagValue(args, &i, "--log-level", &flags.log_level)) |missing| {
            if (missing.len > 0) return .{ .missing_value = missing };
        } else continue;
        if (takeFlagValue(args, &i, "--log-file", &flags.log_file)) |missing| {
            if (missing.len > 0) return .{ .missing_value = missing };
        } else continue;
        if (std.mem.eql(u8, arg, "--enable-debug-log")) {
            flags.enable_debug_log = true;
        } else {
            return .{ .unknown_arg = arg };
        }
    }
    return .{ .ok = flags };
}

const CliCommand = union(enum) {
    version,
    help,
    check: []const u8,
    @"test": []const u8,
    watch: []const u8,
    bench: []const u8,
    lsp: LspFlags,
};

const ParseCliResult = union(enum) {
    ok: CliCommand,
    missing_value: []const u8,
    missing_bench_file,
    unknown_arg: []const u8,
};

fn parseCliArgs(args: []const []const u8) ParseCliResult {
    if (args.len == 0) return .{ .ok = .{ .lsp = .{} } };

    if (std.mem.eql(u8, args[0], "--version") or std.mem.eql(u8, args[0], "version")) {
        return .{ .ok = .version };
    }
    if (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
        return .{ .ok = .help };
    }
    if (std.mem.eql(u8, args[0], "--check")) {
        return .{ .ok = .{ .check = if (args.len >= 2) args[1] else "." } };
    }
    if (std.mem.eql(u8, args[0], "--test")) {
        return .{ .ok = .{ .@"test" = if (args.len >= 2) args[1] else "." } };
    }
    if (std.mem.eql(u8, args[0], "--watch")) {
        return .{ .ok = .{ .watch = if (args.len >= 2) args[1] else "." } };
    }
    if (std.mem.eql(u8, args[0], "--bench")) {
        if (args.len < 2) return .missing_bench_file;
        return .{ .ok = .{ .bench = args[1] } };
    }

    return switch (parseLspFlags(args)) {
        .ok => |flags| .{ .ok = .{ .lsp = flags } },
        .missing_value => |flag| .{ .missing_value = flag },
        .unknown_arg => |bad| .{ .unknown_arg = bad },
    };
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    const cli_args = if (args.len >= 2) args[1..] else &.{};

    switch (parseCliArgs(cli_args)) {
        .ok => |cmd| switch (cmd) {
            .version => {
                try runVersion(io);
                return 0;
            },
            .help => {
                try printUsage(io);
                return 0;
            },
            .check => |dir| return try runCheck(gpa, io, dir),
            .@"test" => |dir| return try runTest(gpa, io, dir),
            .watch => |dir| return try runWatch(gpa, io, dir),
            .bench => |file_path| {
                try runBench(gpa, io, file_path);
                return 0;
            },
            .lsp => |flags| return try runLspServer(gpa, arena, io, flags),
        },
        .missing_bench_file => {
            try Io.File.stderr().writeStreamingAll(io, "usage: zls --bench <file.zig>\n");
            return 2;
        },
        .missing_value => |flag| {
            printStderr(io, "error: option '{s}' requires a value (run 'zls --help' for usage)\n", .{flag});
            return 2;
        },
        .unknown_arg => |bad| {
            printStderr(io, "error: unknown argument '{s}' (run 'zls --help' for usage)\n", .{bad});
            return 2;
        },
    }
}

fn printStderr(io: Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    var w = Io.File.stderr().writer(io, &buf);
    w.interface.print(fmt, args) catch return;
    w.interface.flush() catch {};
}

const LspStdioState = struct {
    stdin_buf: [64 * 1024]u8 = undefined,
    stdout_buf: [64 * 1024]u8 = undefined,
    stdin_reader: Io.File.Reader = undefined,
    stdout_writer: Io.File.Writer = undefined,
};

fn writeLspFlagNotes(w: *Io.Writer, flags: LspFlags) void {
    if (flags.log_file) |lf| {
        w.print("zls: note: --log-file '{s}' is accepted for client compatibility; file logging is disabled (stderr only)\n", .{lf}) catch {};
    }
    if (flags.log_level) |lvl| {
        const valid = std.mem.eql(u8, lvl, "err") or std.mem.eql(u8, lvl, "error") or
            std.mem.eql(u8, lvl, "warn") or std.mem.eql(u8, lvl, "info") or
            std.mem.eql(u8, lvl, "debug");
        if (!valid) {
            w.print("zls: warning: unrecognized --log-level '{s}' (expected err|warn|info|debug)\n", .{lvl}) catch {};
        }
    } else if (flags.enable_debug_log) {
        w.print("zls: note: --enable-debug-log accepted for legacy client compatibility\n", .{}) catch {};
    }
}

fn runLspServer(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: Io, flags: LspFlags) !u8 {
    // Allocate stdio buffers in process-lifetime `init.arena` so a detached stdin reader
    // thread (when the client sends `exit` without closing its pipe) never touches popped stack memory.
    const stdio = try arena.create(LspStdioState);
    stdio.stdin_reader = Io.File.stdin().reader(io, &stdio.stdin_buf);
    stdio.stdout_writer = Io.File.stdout().writer(io, &stdio.stdout_buf);

    var server = try zls.Server.init(gpa, io, &stdio.stdin_reader.interface, &stdio.stdout_writer.interface, .{});
    defer server.deinit();

    // Honest CLI diagnostics on stderr (never pollutes LSP stdio JSON-RPC on stdout).
    {
        var note_buf: [1024]u8 = undefined;
        var note_w = Io.File.stderr().writer(io, &note_buf);
        writeLspFlagNotes(&note_w.interface, flags);
        note_w.interface.flush() catch {};
    }

    if (flags.config_path) |cfg_path| {
        if (Io.Dir.cwd().readFileAlloc(io, cfg_path, arena, .limited(1024 * 1024))) |cfg_bytes| {
            server.applyConfigJsonBytes(cfg_bytes) catch |err| {
                printStderr(io, "warning: failed to parse config '{s}': {s}\n", .{ cfg_path, @errorName(err) });
            };
        } else |err| {
            printStderr(io, "warning: failed to read config '{s}': {s}\n", .{ cfg_path, @errorName(err) });
        }
    }

    try server.run();
    return server.exitCode();
}

fn writeVersion(w: *Io.Writer) !void {
    try w.print("{s}\n", .{zls.version});
}

fn runVersion(io: Io) !void {
    var stdout_buf: [256]u8 = undefined;
    var w = Io.File.stdout().writer(io, &stdout_buf);
    try writeVersion(&w.interface);
    try w.interface.flush();
}

fn printUsage(io: Io) !void {
    const text =
        \\zls — Zig 0.17 Native Deep-Module Language Server
        \\
        \\Usage:
        \\  zls [--config-path <file>]  Start LSP server over stdio (accepts --log-level, --log-file, --enable-debug-log)
        \\  zls --version               Print zls version (SemVer)
        \\  zls --check [dir]     Connect via Zig 0.17 BSP (--listen=-), print module graph & diagnostics
        \\  zls --test [dir]      Run project tests natively via Zig 0.17 BSP (exit 0 pass / 1 fail)
        \\  zls --watch [dir]     Stream live incremental rebuilds via Zig 0.17 BSP watch mode
        \\  zls --bench <file>    Benchmark cold AST/Index/ZIR & warm LSP query latency (incl. viewport range)
        \\
    ;
    try Io.File.stdout().writeStreamingAll(io, text);
}

fn resolveProjectDir(gpa: std.mem.Allocator, io: Io, raw_dir: []const u8) ![]u8 {
    if (std.Io.Dir.path.isAbsolute(raw_dir)) {
        return try gpa.dupe(u8, raw_dir);
    }
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    return try std.Io.Dir.path.resolve(gpa, &.{ cwd, raw_dir });
}

fn writeDiagnostics(w: *Io.Writer, diagnostics: []const zls.BuildHost.CompilerDiagnostic) !void {
    for (diagnostics) |d| {
        const has_span = d.end_line > d.line or (d.end_line == d.line and d.end_column > d.column);
        if (has_span) {
            try w.print("  diag: {s}:{d}:{d}-{d}:{d}: {s}\n", .{
                d.file_path,
                d.line + 1,
                d.column + 1,
                d.end_line + 1,
                d.end_column + 1,
                d.message,
            });
        } else {
            try w.print("  diag: {s}:{d}:{d}: {s}\n", .{
                d.file_path,
                d.line + 1,
                d.column + 1,
                d.message,
            });
        }
        for (d.notes) |n| {
            if (n.file_path) |np| {
                try w.print("    note: {s}:{d}:{d}: {s}\n", .{ np, n.line + 1, n.column + 1, n.message });
            } else {
                try w.print("    note: {s}\n", .{n.message});
            }
        }
    }
}

const ProjectBootstrap = struct {
    env: zls.BuildHost.ZigEnv,
    project_dir: []u8,

    fn init(gpa: std.mem.Allocator, io: Io, raw_dir: []const u8) !ProjectBootstrap {
        var env = try zls.BuildHost.discoverZigEnv(gpa, io, null);
        errdefer env.deinit(gpa);
        const project_dir = try resolveProjectDir(gpa, io, raw_dir);
        return .{ .env = env, .project_dir = project_dir };
    }

    fn deinit(self: *ProjectBootstrap, gpa: std.mem.Allocator) void {
        gpa.free(self.project_dir);
        self.env.deinit(gpa);
    }

    fn sessionOptions(self: *const ProjectBootstrap) zls.BuildHost.SessionOptions {
        return .{
            .zig_lib_dir = self.env.lib_dir,
            .global_cache_dir = if (self.env.global_cache_dir.len > 0) self.env.global_cache_dir else null,
        };
    }
};

fn runCheck(gpa: std.mem.Allocator, io: Io, raw_dir: []const u8) !u8 {
    var boot = try ProjectBootstrap.init(gpa, io, raw_dir);
    defer boot.deinit(gpa);
    const project_dir = boot.project_dir;

    var snap = try zls.BuildHost.runOnce(gpa, io, boot.env.zig_exe, project_dir, boot.sessionOptions(), .check);
    defer snap.deinit(gpa);

    var out_buf: [4096]u8 = undefined;
    var w = Io.File.stdout().writer(io, &out_buf);
    const dur_ms = @as(f64, @floatFromInt(snap.summary.total_duration_ns)) / 1_000_000.0;
    const ok = snap.configured and snap.summary.ok();
    try w.interface.print("Project: {s}\n", .{project_dir});
    try w.interface.print(
        "Zig 0.17 BSP: watch_supported={}, steps={d}, modules={d}, scoped_imports={d}, in_memory={d}, options={d}, generated={d}, diagnostics={d}, check={s} ({d:.1}ms)\n",
        .{
            snap.watch_supported,
            snap.steps.len,
            snap.modules.len,
            snap.scoped_imports.len,
            snap.in_memory_modules.len,
            snap.available_options.len,
            snap.summary.generated_files_resolved,
            snap.diagnostics.len,
            if (ok) "ok" else "failed",
            dur_ms,
        },
    );
    for (snap.steps) |s| {
        try w.interface.print("  step: {s} — {s}\n", .{ s.name, s.description });
    }
    for (snap.available_options) |opt| {
        try w.interface.print("  option: -D{s} ({t})", .{ opt.name, opt.type });
        if (opt.enum_options.len > 0) {
            try w.interface.writeAll(" [");
            for (opt.enum_options, 0..) |eo, ei| {
                if (ei > 0) try w.interface.writeAll("|");
                try w.interface.writeAll(eo);
            }
            try w.interface.writeAll("]");
        }
        if (opt.description.len > 0) {
            try w.interface.print(" — {s}", .{opt.description});
        }
        try w.interface.writeByte('\n');
    }
    for (snap.modules) |m| {
        try w.interface.print("  module: {s} -> {s}\n", .{ m.name, m.root_source_path });
    }
    try writeDiagnostics(&w.interface, snap.diagnostics);
    try w.interface.flush();
    return if (ok) 0 else 1;
}

fn runTest(gpa: std.mem.Allocator, io: Io, raw_dir: []const u8) !u8 {
    var boot = try ProjectBootstrap.init(gpa, io, raw_dir);
    defer boot.deinit(gpa);
    const project_dir = boot.project_dir;

    var snap = try zls.BuildHost.runOnce(gpa, io, boot.env.zig_exe, project_dir, boot.sessionOptions(), .@"test");
    defer snap.deinit(gpa);

    var out_buf: [4096]u8 = undefined;
    var w = Io.File.stdout().writer(io, &out_buf);
    const dur_ms = @as(f64, @floatFromInt(snap.summary.total_duration_ns)) / 1_000_000.0;
    const ok = snap.configured and snap.summary.ok() and snap.diagnostics.len == 0;
    try w.interface.print("Project: {s}\n", .{project_dir});
    try w.interface.print(
        "Zig 0.17 BSP Test: status={s}, duration={d:.1}ms, steps_run={d} (ok={d}, failed={d}, skipped={d}), diagnostics={d}\n",
        .{
            if (ok) "pass" else "fail",
            dur_ms,
            snap.summary.steps_run,
            snap.summary.steps_succeeded,
            snap.summary.steps_failed,
            snap.summary.steps_skipped,
            snap.diagnostics.len,
        },
    );
    for (snap.summary.step_results) |sr| {
        const s_ms = @as(f64, @floatFromInt(sr.duration_ns)) / 1_000_000.0;
        try w.interface.print("  step: {s} [{t}] ({d:.1}ms, diags={d})\n", .{
            sr.name,
            sr.status,
            s_ms,
            sr.diagnostic_count,
        });
    }
    try writeDiagnostics(&w.interface, snap.diagnostics);
    try w.interface.flush();
    return if (ok) 0 else 1;
}

fn runWatch(gpa: std.mem.Allocator, io: Io, raw_dir: []const u8) !u8 {
    var boot = try ProjectBootstrap.init(gpa, io, raw_dir);
    defer boot.deinit(gpa);
    const project_dir = boot.project_dir;

    var session = try zls.BuildHost.PersistentSession.start(gpa, io, boot.env.zig_exe, project_dir, boot.sessionOptions());
    defer session.deinit();

    var out_buf: [4096]u8 = undefined;
    var w = Io.File.stdout().writer(io, &out_buf);

    if (!session.isConfigured()) {
        const cfg_diags = session.configDiagnostics();
        try w.interface.print("Watch failed to configure {s} ({d} diagnostics):\n", .{
            project_dir,
            cfg_diags.len,
        });
        try writeDiagnostics(&w.interface, cfg_diags);
        try w.interface.flush();
        return 1;
    }

    try w.interface.print(
        "Watching {s} (Zig 0.17 BSP watch_supported={}, modules={d}, scoped_imports={d})\n",
        .{
            project_dir,
            session.watchSupported(),
            session.moduleSlice().len,
            session.scopedImportSlice().len,
        },
    );
    try w.interface.flush();

    try session.startWatch(.check);

    while (try session.nextWatchEvent()) |ev_val| {
        var ev = ev_val;
        defer ev.deinit(gpa);

        switch (ev) {
            .build_started => {
                try w.interface.writeAll("[watch] rebuilding...\n");
                try w.interface.flush();
            },
            .step_completed => |sr| {
                const s_ms = @as(f64, @floatFromInt(sr.duration_ns)) / 1_000_000.0;
                try w.interface.print("[watch] step '{s}': {t} ({d:.1}ms, diags={d})\n", .{
                    sr.name,
                    sr.status,
                    s_ms,
                    sr.diagnostic_count,
                });
                try w.interface.flush();
            },
            .build_completed => |rr| {
                const dur_ms = @as(f64, @floatFromInt(rr.summary.total_duration_ns)) / 1_000_000.0;
                try w.interface.print(
                    "[watch] build {s} ({d:.1}ms, steps={d}, generated={d}, diagnostics={d})\n",
                    .{
                        if (rr.summary.ok()) "ok" else "failed",
                        dur_ms,
                        rr.summary.steps_run,
                        rr.summary.generated_files_resolved,
                        rr.diagnostics.len,
                    },
                );
                try writeDiagnostics(&w.interface, rr.diagnostics);
                try w.interface.flush();
            },
            .configuration_updated => {
                try w.interface.print(
                    "[watch] configuration updated (modules={d}, scoped_imports={d})\n",
                    .{ session.moduleSlice().len, session.scopedImportSlice().len },
                );
                try w.interface.flush();
                session.startWatch(.check) catch |err| {
                    try w.interface.print("[watch] failed to resume watch: {s}\n", .{@errorName(err)});
                    try w.interface.flush();
                    return 1;
                };
            },
            .configuration_failed => |diags| {
                try w.interface.print("[watch] configuration failed ({d} diagnostics):\n", .{diags.len});
                try writeDiagnostics(&w.interface, diags);
                try w.interface.flush();
            },
        }
    }
    return 0;
}

const CountingAllocator = struct {
    child: std.mem.Allocator,
    alloc_count: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.alloc_count += 1;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawRemap(memory, alignment, new_len, ret_addr);
        if (res != null and res.? != memory.ptr) self.alloc_count += 1;
        return res;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn runBench(gpa: std.mem.Allocator, io: Io, file_path: []const u8) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, file_path, gpa, .limited(32 * 1024 * 1024));
    defer gpa.free(bytes);

    // 1. Cold benchmark: AST parse + DOD Index + ZIR AstGen from scratch.
    const cold_iters: usize = 25;
    const t0 = Io.Timestamp.now(io, .awake);

    var total_decls: usize = 0;
    var total_scopes: usize = 0;
    for (0..cold_iters) |_| {
        var ws = zls.Workspace.init(gpa, null);
        defer ws.deinit();
        const id = try ws.openDocument("file:///bench.zig", 1, bytes);
        _ = try ws.ensureAst(id);
        const idx = try ws.ensureIndex(id);
        _ = try ws.ensureZir(id);
        total_decls = idx.decls.len;
        total_scopes = idx.scopes.len;
    }

    const t1 = Io.Timestamp.now(io, .awake);
    const cold_us = @as(f64, @floatFromInt(t0.durationTo(t1).nanoseconds)) / @as(f64, @floatFromInt(cold_iters)) / 1000.0;

    // Measure exact allocation count of a single cold `ensureIndex` pass.
    var idx_allocs: usize = 0;
    {
        var counting: CountingAllocator = .{ .child = gpa };
        var cws = zls.Workspace.init(counting.allocator(), null);
        defer cws.deinit();
        const cid = try cws.openDocument("file:///bench_alloc.zig", 1, bytes);
        _ = try cws.ensureAst(cid);
        counting.alloc_count = 0;
        _ = try cws.ensureIndex(cid);
        idx_allocs = counting.alloc_count;
    }

    // Measure incremental single-line `applyChanges` latency & allocation count.
    const edit_iters: usize = 200;
    var edit_us: f64 = 0.0;
    var edit_allocs: usize = 0;
    {
        var counting: CountingAllocator = .{ .child = gpa };
        var ews = zls.Workspace.init(counting.allocator(), null);
        defer ews.deinit();
        _ = try ews.openDocument("file:///bench_edit.zig", 1, bytes);
        counting.alloc_count = 0;
        const e0 = Io.Timestamp.now(io, .awake);
        var ver: i64 = 2;
        for (0..edit_iters) |ei| {
            const repl = if ((ei & 1) == 0) "x" else " ";
            _ = try ews.applyChanges("file:///bench_edit.zig", ver, &.{.{
                .range = .{
                    .start = .{ .line = 0, .character = 0 },
                    .end = .{ .line = 0, .character = 1 },
                },
                .text = repl,
            }});
            ver += 1;
        }
        const e1 = Io.Timestamp.now(io, .awake);
        edit_us = @as(f64, @floatFromInt(e0.durationTo(e1).nanoseconds)) / @as(f64, @floatFromInt(edit_iters)) / 1000.0;
        edit_allocs = counting.alloc_count;
    }

    // 2. Warm cached query benchmark on an already-parsed & indexed Workspace.
    var ws = zls.Workspace.init(gpa, null);
    defer ws.deinit();
    const doc_id = try ws.openDocument("file:///bench.zig", 1, bytes);
    const tree = try ws.ensureAst(doc_id);
    const idx = try ws.ensureIndex(doc_id);
    _ = try ws.ensureZir(doc_id);
    const doc = ws.getDoc(doc_id);

    // Pick a representative identifier near the middle of the file (prefer a declared symbol).
    const probe_pos: zls.Transport.Position = blk: {
        if (idx.decls.len > 0) {
            const sample_decl = idx.decls[idx.decls.len / 2];
            break :blk doc.tokenRange(sample_decl.name_token).start;
        }
        for (0..tree.tokens.len) |ti| {
            if (tree.tokenTag(@intCast(ti)) == .identifier) {
                break :blk doc.tokenRange(@intCast(ti)).start;
            }
        }
        break :blk .{ .line = 0, .character = 0 };
    };

    const warm_iters: usize = 200;
    const sem_iters: usize = 25;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    // Warm up caches once.
    _ = try zls.Features.hover(arena_state.allocator(), &ws, doc_id, probe_pos);
    _ = arena_state.reset(.retain_capacity);

    const h0 = Io.Timestamp.now(io, .awake);
    for (0..warm_iters) |_| {
        _ = try zls.Features.hover(arena_state.allocator(), &ws, doc_id, probe_pos);
        _ = arena_state.reset(.retain_capacity);
    }
    const h1 = Io.Timestamp.now(io, .awake);
    const hover_us = @as(f64, @floatFromInt(h0.durationTo(h1).nanoseconds)) / @as(f64, @floatFromInt(warm_iters)) / 1000.0;

    const d0 = Io.Timestamp.now(io, .awake);
    for (0..warm_iters) |_| {
        _ = try zls.Features.definition(&ws, doc_id, probe_pos);
        _ = arena_state.reset(.retain_capacity);
    }
    const d1 = Io.Timestamp.now(io, .awake);
    const def_us = @as(f64, @floatFromInt(d0.durationTo(d1).nanoseconds)) / @as(f64, @floatFromInt(warm_iters)) / 1000.0;

    const c0 = Io.Timestamp.now(io, .awake);
    for (0..warm_iters) |_| {
        _ = try zls.Features.completion(arena_state.allocator(), &ws, doc_id, probe_pos, .{});
        _ = arena_state.reset(.retain_capacity);
    }
    const c1 = Io.Timestamp.now(io, .awake);
    const comp_us = @as(f64, @floatFromInt(c0.durationTo(c1).nanoseconds)) / @as(f64, @floatFromInt(warm_iters)) / 1000.0;

    const s0 = Io.Timestamp.now(io, .awake);
    for (0..sem_iters) |_| {
        _ = try zls.Features.semanticTokens(arena_state.allocator(), &ws, doc_id);
        _ = arena_state.reset(.retain_capacity);
    }
    const s1 = Io.Timestamp.now(io, .awake);
    const sem_us = @as(f64, @floatFromInt(s0.durationTo(s1).nanoseconds)) / @as(f64, @floatFromInt(sem_iters)) / 1000.0;

    // 100-line viewport semanticTokens/range benchmark (centered around middle of file).
    const total_lines = doc.line_index.lineCount();
    const vp_start: u32 = if (total_lines > 100) (total_lines - 100) / 2 else 0;
    const vp_end: u32 = @min(total_lines, vp_start + 100);
    const vp_range: zls.Transport.Range = .{
        .start = .{ .line = vp_start, .character = 0 },
        .end = .{ .line = vp_end, .character = 0 },
    };
    const sr0 = Io.Timestamp.now(io, .awake);
    for (0..warm_iters) |_| {
        _ = try zls.Features.semanticTokensRange(arena_state.allocator(), &ws, doc_id, vp_range);
        _ = arena_state.reset(.retain_capacity);
    }
    const sr1 = Io.Timestamp.now(io, .awake);
    const sem_range_us = @as(f64, @floatFromInt(sr0.durationTo(sr1).nanoseconds)) / @as(f64, @floatFromInt(warm_iters)) / 1000.0;
    const sem_speedup = if (sem_range_us > 0.0) sem_us / sem_range_us else 1.0;

    const ih0 = Io.Timestamp.now(io, .awake);
    for (0..warm_iters) |_| {
        _ = try zls.Features.inlayHint(arena_state.allocator(), &ws, doc_id, vp_range, .{});
        _ = arena_state.reset(.retain_capacity);
    }
    const ih1 = Io.Timestamp.now(io, .awake);
    const inlay_us = @as(f64, @floatFromInt(ih0.durationTo(ih1).nanoseconds)) / @as(f64, @floatFromInt(warm_iters)) / 1000.0;

    const q0 = Io.Timestamp.now(io, .awake);
    const qstats = try ws.runWarmQueryPass(doc_id, 200);
    const q1 = Io.Timestamp.now(io, .awake);
    const q_avg_us = if (qstats.queries_run > 0)
        @as(f64, @floatFromInt(q0.durationTo(q1).nanoseconds)) / @as(f64, @floatFromInt(qstats.queries_run)) / 1000.0
    else
        0.0;

    var out_buf: [2048]u8 = undefined;
    var w = Io.File.stdout().writer(io, &out_buf);
    try w.interface.print(
        "Bench {s} ({d} bytes, {d} scopes, {d} decls):\n" ++
            "  cold (AST + DOD Index + ZIR): {d:.1} us/iter ({d} iters, index allocs={d})\n" ++
            "  incremental single-line edit: {d:.2} us/iter ({d} iters, total allocs={d})\n" ++
            "  warm hover:                   {d:.1} us/iter ({d} iters)\n" ++
            "  warm definition:              {d:.1} us/iter ({d} iters)\n" ++
            "  warm completion:              {d:.1} us/iter ({d} iters)\n" ++
            "  warm semanticTokens/full:     {d:.1} us/iter ({d} iters)\n" ++
            "  warm semanticTokens/range:    {d:.1} us/iter (100-line viewport, {d:.1}x vs full, {d} iters)\n" ++
            "  warm inlayHint/viewport:      {d:.1} us/iter (100-line viewport, {d} iters)\n" ++
            "  warm resolve+type sweep:      {d:.2} us/query ({d} queries, {d} resolved, {d} cache entries)\n",
        .{
            file_path,          bytes.len,             total_scopes,         total_decls,
            cold_us,            cold_iters,            idx_allocs,           edit_us,
            edit_iters,         edit_allocs,           hover_us,             warm_iters,
            def_us,             warm_iters,            comp_us,              warm_iters,
            sem_us,             sem_iters,             sem_range_us,         sem_speedup,
            warm_iters,         inlay_us,              warm_iters,           q_avg_us,
            qstats.queries_run, qstats.resolved_count, qstats.cache_entries,
        },
    );
    try w.interface.flush();
}

test {
    std.testing.refAllDecls(@This());
}

test "parseCliArgs dispatches all subcommands, LSP flags, and error cases" {
    const empty = parseCliArgs(&.{});
    try std.testing.expect(empty == .ok and empty.ok == .lsp);
    try std.testing.expect(empty.ok.lsp.config_path == null and !empty.ok.lsp.enable_debug_log);

    try std.testing.expectEqual(CliCommand.version, parseCliArgs(&.{"--version"}).ok);
    try std.testing.expectEqual(CliCommand.version, parseCliArgs(&.{"version"}).ok);
    try std.testing.expectEqual(CliCommand.help, parseCliArgs(&.{"--help"}).ok);
    try std.testing.expectEqual(CliCommand.help, parseCliArgs(&.{"-h"}).ok);

    try std.testing.expectEqualStrings(".", parseCliArgs(&.{"--check"}).ok.check);
    try std.testing.expectEqualStrings("sub/pkg", parseCliArgs(&.{ "--check", "sub/pkg" }).ok.check);
    try std.testing.expectEqualStrings(".", parseCliArgs(&.{"--test"}).ok.@"test");
    try std.testing.expectEqualStrings("/proj", parseCliArgs(&.{ "--test", "/proj" }).ok.@"test");
    try std.testing.expectEqualStrings(".", parseCliArgs(&.{"--watch"}).ok.watch);
    try std.testing.expectEqualStrings("app", parseCliArgs(&.{ "--watch", "app" }).ok.watch);

    try std.testing.expect(parseCliArgs(&.{"--bench"}) == .missing_bench_file);
    try std.testing.expectEqualStrings("src/main.zig", parseCliArgs(&.{ "--bench", "src/main.zig" }).ok.bench);

    const r1 = parseCliArgs(&.{ "--config-path", "/tmp/zls.json", "--log-level", "debug", "--log-file", "/tmp/out.log", "--enable-debug-log" }).ok.lsp;
    try std.testing.expectEqualStrings("/tmp/zls.json", r1.config_path.?);
    try std.testing.expectEqualStrings("debug", r1.log_level.?);
    try std.testing.expectEqualStrings("/tmp/out.log", r1.log_file.?);
    try std.testing.expect(r1.enable_debug_log);

    const r2 = parseCliArgs(&.{ "--config-path=/tmp/alt.json", "--log-level=warn", "--log-file=/tmp/zls.log" }).ok.lsp;
    try std.testing.expectEqualStrings("/tmp/alt.json", r2.config_path.?);
    try std.testing.expectEqualStrings("warn", r2.log_level.?);
    try std.testing.expectEqualStrings("/tmp/zls.log", r2.log_file.?);

    for (
        [_][]const []const u8{ &.{"--config-path"}, &.{"--config-path="}, &.{"--log-level"}, &.{"--log-level="}, &.{"--log-file"}, &.{"--log-file="} },
        [_][]const u8{ "--config-path", "--config-path", "--log-level", "--log-level", "--log-file", "--log-file" },
    ) |args, exp| {
        const res = parseCliArgs(args);
        try std.testing.expectEqualStrings(exp, res.missing_value);
    }

    try std.testing.expectEqualStrings("--nope", parseCliArgs(&.{"--nope"}).unknown_arg);
}

test "writeVersion emits a single-line valid SemVer string" {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    try writeVersion(&out.writer);
    const raw = out.written();
    try std.testing.expectEqualStrings(zls.version ++ "\n", raw);

    const trimmed = std.mem.trimEnd(u8, raw, "\r\n");
    const parsed = try std.SemanticVersion.parse(trimmed);
    try std.testing.expectEqualStrings(zls.version, trimmed);
    _ = parsed;
}

test "writeDiagnostics formats single-point, span, and note entries as 1-based" {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var p_note = "src/a.zig".*;
    var m_note1 = "declared here".*;
    var m_note2 = "general note".*;
    var p_d1 = "src/main.zig".*;
    var m_d1 = "type mismatch".*;
    var p_d2 = "src/b.zig".*;
    var m_d2 = "unused local".*;

    var notes = [_]zls.BuildHost.DiagnosticNote{
        .{ .file_path = &p_note, .line = 9, .column = 3, .message = &m_note1 },
        .{ .file_path = null, .line = 0, .column = 0, .message = &m_note2 },
    };
    const diags = [_]zls.BuildHost.CompilerDiagnostic{
        .{
            .file_path = &p_d1,
            .line = 0,
            .column = 4,
            .end_line = 0,
            .end_column = 10,
            .message = &m_d1,
            .notes = &notes,
        },
        .{
            .file_path = &p_d2,
            .line = 2,
            .column = 0,
            .end_line = 2,
            .end_column = 0,
            .message = &m_d2,
        },
    };
    try writeDiagnostics(&out.writer, &diags);
    try std.testing.expectEqualStrings(
        "  diag: src/main.zig:1:5-1:11: type mismatch\n" ++
            "    note: src/a.zig:10:4: declared here\n" ++
            "    note: general note\n" ++
            "  diag: src/b.zig:3:1: unused local\n",
        out.written(),
    );
}
