//! `zls` CLI & LSP Server Entrypoint (Zig 0.17 Juicy Main).
//!
//! Modes:
//!   zls                   Run LSP server over stdio
//!   zls --version         Print zls and discovered Zig version
//!   zls --check [dir]     Inspect Zig 0.17 BSP build graph & run check diagnostics
//!   zls --test [dir]      Run project tests natively via Zig 0.17 BSP
//!   zls --watch [dir]     Stream live Zig 0.17 BSP incremental rebuilds (`watch: true`)
//!   zls --bench <file>    Micro-benchmark cold AST/Index/ZIR & warm LSP query latency

const std = @import("std");
const Io = std.Io;
const zls = @import("zls");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);

    if (args.len >= 2) {
        if (std.mem.eql(u8, args[1], "--version") or std.mem.eql(u8, args[1], "version")) {
            try runVersion(gpa, io);
            return 0;
        }
        if (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
            try printUsage(io);
            return 0;
        }
        if (std.mem.eql(u8, args[1], "--check")) {
            const dir = if (args.len >= 3) args[2] else ".";
            return try runCheck(gpa, io, dir);
        }
        if (std.mem.eql(u8, args[1], "--test")) {
            const dir = if (args.len >= 3) args[2] else ".";
            return try runTest(gpa, io, dir);
        }
        if (std.mem.eql(u8, args[1], "--watch")) {
            const dir = if (args.len >= 3) args[2] else ".";
            return try runWatch(gpa, io, dir);
        }
        if (std.mem.eql(u8, args[1], "--bench")) {
            if (args.len < 3) {
                try Io.File.stderr().writeStreamingAll(io, "usage: zls --bench <file.zig>\n");
                return 1;
            }
            try runBench(gpa, io, args[2]);
            return 0;
        }
    }

    return try runLspServer(gpa, io);
}

fn runLspServer(gpa: std.mem.Allocator, io: Io) !u8 {
    var stdin_buf: [64 * 1024]u8 = undefined;
    var stdout_buf: [64 * 1024]u8 = undefined;
    var stdin_reader = Io.File.stdin().reader(io, &stdin_buf);
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buf);

    var server = try zls.Server.init(gpa, io, &stdin_reader.interface, &stdout_writer.interface, .{});
    defer server.deinit();

    try server.run();
    return server.exitCode();
}

fn runVersion(gpa: std.mem.Allocator, io: Io) !void {
    var stdout_buf: [1024]u8 = undefined;
    var w = Io.File.stdout().writer(io, &stdout_buf);
    if (zls.BuildHost.discoverZigEnv(gpa, io, null)) |env_val| {
        var env = env_val;
        defer env.deinit(gpa);
        try w.interface.print("zls {s} (zig {s}, std: {s})\n", .{ zls.version, env.version, env.std_dir });
    } else |_| {
        try w.interface.print("zls {s}\n", .{zls.version});
    }
    try w.interface.flush();
}

fn printUsage(io: Io) !void {
    const text =
        \\zls — Zig 0.17 Native Deep-Module Language Server
        \\
        \\Usage:
        \\  zls                   Start LSP server over stdio
        \\  zls --version         Show zls & discovered Zig toolchain versions
        \\  zls --check [dir]     Connect via Zig 0.17 BSP (--listen=-), print module graph & diagnostics
        \\  zls --test [dir]      Run project tests natively via Zig 0.17 BSP (exit 0 pass / 1 fail)
        \\  zls --watch [dir]     Stream live incremental rebuilds via Zig 0.17 BSP watch mode
        \\  zls --bench <file>    Benchmark cold AST/Index/ZIR & warm LSP query latency (incl. viewport range)
        \\
    ;
    try Io.File.stdout().writeStreamingAll(io, text);
}

fn resolveProjectDir(gpa: std.mem.Allocator, io: Io, raw_dir: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(raw_dir)) {
        return try gpa.dupe(u8, raw_dir);
    }
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    return try std.fs.path.resolve(gpa, &.{ cwd, raw_dir });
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

fn runCheck(gpa: std.mem.Allocator, io: Io, raw_dir: []const u8) !u8 {
    var env = try zls.BuildHost.discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    const project_dir = try resolveProjectDir(gpa, io, raw_dir);
    defer gpa.free(project_dir);

    var snap = try zls.BuildHost.inspectAndCheck(gpa, io, env.zig_exe, project_dir, true);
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
    var env = try zls.BuildHost.discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    const project_dir = try resolveProjectDir(gpa, io, raw_dir);
    defer gpa.free(project_dir);

    var snap = try zls.BuildHost.inspectAndTest(gpa, io, env.zig_exe, project_dir);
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
    var env = try zls.BuildHost.discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    const project_dir = try resolveProjectDir(gpa, io, raw_dir);
    defer gpa.free(project_dir);

    var session = try zls.BuildHost.PersistentSession.start(gpa, io, env.zig_exe, project_dir, .{
        .zig_lib_dir = env.lib_dir,
        .global_cache_dir = env.global_cache_dir,
    });
    defer session.deinit();

    var out_buf: [4096]u8 = undefined;
    var w = Io.File.stdout().writer(io, &out_buf);

    if (!session.configured) {
        try w.interface.print("Watch failed to configure {s} ({d} diagnostics):\n", .{
            project_dir,
            session.config_diagnostics.len,
        });
        try writeDiagnostics(&w.interface, session.config_diagnostics);
        try w.interface.flush();
        return 1;
    }

    try w.interface.print(
        "Watching {s} (Zig 0.17 BSP watch_supported={}, modules={d}, scoped_imports={d})\n",
        .{
            project_dir,
            session.watch_supported,
            session.moduleSlice().len,
            session.scopedImportSlice().len,
        },
    );
    try w.interface.flush();

    try session.startWatchCheck();

    while (try session.nextWatchEvent(gpa)) |ev_val| {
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
                session.startWatchCheck() catch {};
            },
            .configuration_failed => |diags| {
                try w.interface.print("[watch] configuration failed ({d} diagnostics):\n", .{diags.len});
                try writeDiagnostics(&w.interface, diags);
                try w.interface.flush();
            },
            .eof => break,
        }
    }
    return 0;
}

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
        _ = try zls.Features.definition(arena_state.allocator(), &ws, doc_id, probe_pos);
        _ = arena_state.reset(.retain_capacity);
    }
    const d1 = Io.Timestamp.now(io, .awake);
    const def_us = @as(f64, @floatFromInt(d0.durationTo(d1).nanoseconds)) / @as(f64, @floatFromInt(warm_iters)) / 1000.0;

    const c0 = Io.Timestamp.now(io, .awake);
    for (0..warm_iters) |_| {
        _ = try zls.Features.completion(arena_state.allocator(), &ws, doc_id, probe_pos);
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
            "  cold (AST + DOD Index + ZIR): {d:.1} us/iter ({d} iters)\n" ++
            "  warm hover:                   {d:.1} us/iter ({d} iters)\n" ++
            "  warm definition:              {d:.1} us/iter ({d} iters)\n" ++
            "  warm completion:              {d:.1} us/iter ({d} iters)\n" ++
            "  warm semanticTokens/full:     {d:.1} us/iter ({d} iters)\n" ++
            "  warm semanticTokens/range:    {d:.1} us/iter (100-line viewport, {d:.1}x vs full, {d} iters)\n" ++
            "  warm resolve+type sweep:      {d:.2} us/query ({d} queries, {d} resolved, {d} cache entries)\n",
        .{
            file_path,            bytes.len,  total_scopes,       total_decls,
            cold_us,              cold_iters, hover_us,           warm_iters,
            def_us,               warm_iters, comp_us,            warm_iters,
            sem_us,               sem_iters,  sem_range_us,       sem_speedup,
            warm_iters,           q_avg_us,   qstats.queries_run, qstats.resolved_count,
            qstats.cache_entries,
        },
    );
    try w.interface.flush();
}

test "main module compiles" {
    const parsed = try std.SemanticVersion.parse(zls.version);
    try std.testing.expect(zls.version.len > 0);
    _ = parsed;
}
