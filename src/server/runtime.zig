//! Internal BSP concurrency runtime: persistent session pool, ref-counted event inbox,
//! and background BSP worker thread.
//!
//! Strict acyclic submodule of `Server`: imports ONLY `std`, `../BuildHost.zig`, and `../Transport.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const BuildHost = @import("../BuildHost.zig");
const Transport = @import("../Transport.zig");

fn buildArgsView(args: []const []u8) []const []const u8 {
    return @ptrCast(args);
}

const max_bsp_sessions: usize = 4;

const BspSlot = struct {
    root_dir: []u8,
    session: BuildHost.PersistentSession,
    last_used: u64,
};

pub fn freeCompilerDiagSlice(gpa: Allocator, diags: []BuildHost.CompilerDiagnostic) void {
    for (diags) |*d| d.deinit(gpa);
    if (diags.len > 0) gpa.free(diags);
}

pub const BspCommandOutcome = struct {
    ok: bool = false,
    duration_ms: f64 = 0.0,
    snapshot: ?WorkerResult.BuildSnapshotResult = null,

    pub fn deinit(self: *BspCommandOutcome, gpa: Allocator) void {
        if (self.snapshot) |*s| s.deinit(gpa);
        self.* = .{};
    }
};

// -----------------------------------------------------------------------------
// Unified BSP Session Pool (Single Source of Truth for Sync & Async Modes)
// -----------------------------------------------------------------------------

pub const RefreshSpec = struct {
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
    save_seq: u64 = 0,
};

const BspSessionPool = struct {
    sessions: std.ArrayList(BspSlot) = .empty,
    use_clock: u64 = 0,

    pub fn deinit(self: *BspSessionPool, gpa: Allocator) void {
        self.clear(gpa);
        self.sessions.deinit(gpa);
    }

    pub fn clear(self: *BspSessionPool, gpa: Allocator) void {
        for (self.sessions.items) |*slot| {
            slot.session.deinit();
            gpa.free(slot.root_dir);
        }
        self.sessions.clearRetainingCapacity();
    }

    pub fn findSlot(self: *const BspSessionPool, root_dir: []const u8) ?usize {
        for (self.sessions.items, 0..) |slot, i| {
            if (std.mem.eql(u8, slot.root_dir, root_dir)) return i;
        }
        return null;
    }

    pub fn removeSlot(self: *BspSessionPool, gpa: Allocator, idx: usize) void {
        var removed = self.sessions.orderedRemove(idx);
        removed.session.deinit();
        gpa.free(removed.root_dir);
    }

    fn acquireSlot(
        self: *BspSessionPool,
        gpa: Allocator,
        io: Io,
        spec: RefreshSpec,
        abort_flag: ?*const std.atomic.Value(bool),
        failure_stderr_out: ?*?[]u8,
    ) !usize {
        self.use_clock += 1;
        if (self.findSlot(spec.build_root)) |idx| {
            self.sessions.items[idx].last_used = self.use_clock;
            if (spec.force_restart or !self.sessions.items[idx].session.isConfigured()) {
                self.sessions.items[idx].session.restart() catch |err| {
                    if (failure_stderr_out) |out_ptr| {
                        const s = self.sessions.items[idx].session.lastStderr();
                        if (s.len > 0 and out_ptr.* == null) {
                            out_ptr.* = gpa.dupe(u8, s) catch null;
                        }
                    }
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
            .abort_flag = abort_flag,
            .failure_stderr_out = failure_stderr_out,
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
        spec: RefreshSpec,
        session: *const BuildHost.PersistentSession,
        has_diagnostics: bool,
        owned_diags: []BuildHost.CompilerDiagnostic,
        owned_stderr: ?[]u8,
    ) Allocator.Error!WorkerResult.BuildSnapshotResult {
        errdefer freeCompilerDiagSlice(gpa, owned_diags);
        errdefer if (owned_stderr) |s| gpa.free(s);
        const root_dup = try gpa.dupe(u8, spec.build_root);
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
            .stderr_message = owned_stderr,
            .config_epoch = spec.config_epoch,
            .root_epoch = spec.root_epoch,
            .save_seq = spec.save_seq,
        };
    }

    fn unconfiguredSnapshot(
        gpa: Allocator,
        spec: RefreshSpec,
        session: *const BuildHost.PersistentSession,
    ) ?WorkerResult.BuildSnapshotResult {
        const diags = BuildHost.CompilerDiagnostic.cloneSlice(gpa, session.configDiagnostics()) catch return null;
        const stderr_dup: ?[]u8 = if (session.lastStderr().len > 0) (gpa.dupe(u8, session.lastStderr()) catch null) else null;
        return snapshotFromSession(gpa, spec, session, true, diags, stderr_dup) catch null;
    }

    fn takeRunSnapshot(
        gpa: Allocator,
        spec: RefreshSpec,
        session: *const BuildHost.PersistentSession,
        ok: bool,
        diags_ptr: *[]BuildHost.CompilerDiagnostic,
        stderr_ptr: *[]u8,
    ) ?WorkerResult.BuildSnapshotResult {
        const owned_diags = diags_ptr.*;
        diags_ptr.* = &.{};
        const owned_stderr: ?[]u8 = if (!ok and stderr_ptr.*.len > 0) blk: {
            const s = stderr_ptr.*;
            stderr_ptr.* = &.{};
            break :blk s;
        } else null;
        return snapshotFromSession(gpa, spec, session, true, owned_diags, owned_stderr) catch null;
    }

    fn failureSnapshotFromStderr(
        gpa: Allocator,
        spec: RefreshSpec,
        owned_stderr: ?[]u8,
    ) ?WorkerResult {
        const msg = owned_stderr orelse return null;
        const root_dup = gpa.dupe(u8, spec.build_root) catch {
            gpa.free(msg);
            return null;
        };
        return .{ .build_snapshot = .{
            .root_dir = root_dup,
            .in_memory = &.{},
            .modules = &.{},
            .scoped_imports = &.{},
            .has_diagnostics = true,
            .diagnostics = &.{},
            .stderr_message = msg,
            .config_epoch = spec.config_epoch,
            .root_epoch = spec.root_epoch,
            .save_seq = spec.save_seq,
        } };
    }

    pub fn executeRefresh(
        self: *BspSessionPool,
        gpa: Allocator,
        io: Io,
        spec: RefreshSpec,
        abort_flag: ?*const std.atomic.Value(bool),
    ) ?WorkerResult {
        var failure_stderr: ?[]u8 = null;
        const slot_idx = self.acquireSlot(gpa, io, spec, abort_flag, &failure_stderr) catch {
            return failureSnapshotFromStderr(gpa, spec, failure_stderr);
        };
        if (failure_stderr) |s| gpa.free(s);
        const session = &self.sessions.items[slot_idx].session;

        if (!session.isConfigured()) {
            const snap = unconfiguredSnapshot(gpa, spec, session) orelse return null;
            return .{ .build_snapshot = snap };
        }

        if (!spec.run_check) {
            if (session.hasUnwarmedGeneratedSteps()) {
                if (session.warmGeneratedSteps()) |warm_val| {
                    var warm = warm_val;
                    defer warm.deinit(gpa);
                } else |_| {}
            }
            const snap = snapshotFromSession(gpa, spec, session, false, &.{}, null) catch return null;
            return .{ .build_snapshot = snap };
        }

        var res = session.run(.check) catch |err| blk: {
            if (err == error.NoCheckStep) {
                const snap = snapshotFromSession(gpa, spec, session, false, &.{}, null) catch return null;
                return .{ .build_snapshot = snap };
            }
            if (err == error.Canceled) {
                self.removeSlot(gpa, slot_idx);
                return null;
            }
            session.restart() catch {
                const err_stderr: ?[]u8 = if (session.lastStderr().len > 0) (gpa.dupe(u8, session.lastStderr()) catch null) else null;
                self.removeSlot(gpa, slot_idx);
                return failureSnapshotFromStderr(gpa, spec, err_stderr);
            };
            if (!session.isConfigured()) {
                const snap = unconfiguredSnapshot(gpa, spec, session) orelse return null;
                return .{ .build_snapshot = snap };
            }
            break :blk session.run(.check) catch {
                const err_stderr: ?[]u8 = if (session.lastStderr().len > 0) (gpa.dupe(u8, session.lastStderr()) catch null) else null;
                self.removeSlot(gpa, slot_idx);
                return failureSnapshotFromStderr(gpa, spec, err_stderr);
            };
        };
        defer res.deinit(gpa);

        const snap = takeRunSnapshot(gpa, spec, session, res.summary.ok(), &res.diagnostics, &res.stderr) orelse return null;
        return .{ .build_snapshot = snap };
    }

    fn findFilterOptionName(session: *const BuildHost.PersistentSession) ?[]const u8 {
        for (session.availableOptionSlice()) |opt| {
            if (std.mem.eql(u8, opt.name, "test-filter") or std.mem.eql(u8, opt.name, "filter")) {
                return opt.name;
            }
        }
        return null;
    }

    pub fn executeCommand(
        self: *BspSessionPool,
        gpa: Allocator,
        io: Io,
        spec: RefreshSpec,
        run_test: bool,
        test_filter: ?[]const u8,
        abort_flag: ?*const std.atomic.Value(bool),
    ) BspCommandOutcome {
        var failure_stderr: ?[]u8 = null;
        const slot_idx = self.acquireSlot(gpa, io, spec, abort_flag, &failure_stderr) catch {
            if (failure_stderr) |msg| {
                if (failureSnapshotFromStderr(gpa, spec, msg)) |wr| {
                    return .{ .ok = false, .snapshot = wr.build_snapshot };
                }
            }
            return .{ .ok = false };
        };
        if (failure_stderr) |s| gpa.free(s);
        const session = &self.sessions.items[slot_idx].session;

        if (!session.isConfigured()) {
            return .{ .ok = false, .snapshot = unconfiguredSnapshot(gpa, spec, session) };
        }

        // If running a single CodeLens test and `build.zig` exposes `-Dtest-filter` or `-Dfilter`,
        // run a targeted one-shot BSP test session forwarding `-D<opt>=<filter>`.
        if (run_test) {
            if (test_filter) |filter| {
                if (findFilterOptionName(session)) |opt_name| {
                    if (gpa.print("-D{s}={s}", .{ opt_name, filter }) catch null) |owned_arg| {
                        defer gpa.free(owned_arg);
                        var extra_args: std.ArrayList([]const u8) = .empty;
                        defer extra_args.deinit(gpa);
                        for (spec.build_args) |a| extra_args.append(gpa, a) catch {};
                        extra_args.append(gpa, owned_arg) catch {};

                        var filtered_err: ?[]u8 = null;
                        if (BuildHost.runOnce(gpa, io, spec.zig_exe, spec.build_root, .{
                            .zig_lib_dir = spec.lib_dir,
                            .global_cache_dir = spec.global_cache_dir,
                            .check_step_name = spec.step_name,
                            .build_args = extra_args.items,
                            .abort_flag = abort_flag,
                            .failure_stderr_out = &filtered_err,
                        }, .@"test")) |snap_val| {
                            if (filtered_err) |fe| gpa.free(fe);
                            var one_snap = snap_val;
                            defer one_snap.deinit(gpa);
                            const ok = one_snap.configured and one_snap.summary.ok();
                            const dur_ms = @as(f64, @floatFromInt(one_snap.summary.total_duration_ns)) / 1_000_000.0;
                            const out_snap = takeRunSnapshot(gpa, spec, session, ok, &one_snap.diagnostics, &one_snap.stderr);
                            return .{ .ok = ok, .duration_ms = dur_ms, .snapshot = out_snap };
                        } else |_| {
                            if (filtered_err) |fe| {
                                if (failureSnapshotFromStderr(gpa, spec, fe)) |wr| {
                                    return .{ .ok = false, .snapshot = wr.build_snapshot };
                                }
                            }
                            return .{ .ok = false };
                        }
                    }
                }
            }
        }

        const target: BuildHost.RunTarget = if (run_test) .@"test" else .check;
        var res = session.run(target) catch |err| blk: {
            if (err == error.NoCheckStep or err == error.NoTestStep or err == error.Canceled) {
                return .{ .ok = false };
            }
            session.restart() catch {
                self.removeSlot(gpa, slot_idx);
                return .{ .ok = false };
            };
            if (!session.isConfigured()) {
                return .{ .ok = false, .snapshot = unconfiguredSnapshot(gpa, spec, session) };
            }
            break :blk session.run(target) catch return .{ .ok = false };
        };
        defer res.deinit(gpa);

        const ok = res.summary.ok();
        const dur_ms = @as(f64, @floatFromInt(res.summary.total_duration_ns)) / 1_000_000.0;
        const snap = takeRunSnapshot(gpa, spec, session, ok, &res.diagnostics, &res.stderr);
        return .{ .ok = ok, .duration_ms = dur_ms, .snapshot = snap };
    }
};

// -----------------------------------------------------------------------------
// Single Background BSP Worker (Coalescing Queue + Epoch-Fenced Event Queue)
// -----------------------------------------------------------------------------

const WorkerJob = union(enum) {
    fetch_builtin: struct { zig_exe: []u8, config_epoch: u64 },
    refresh_graph: RefreshJob,
    run_command: struct { job: RefreshJob, run_test: bool, test_filter: ?[]u8 },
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
        save_seq: u64,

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
                .save_seq = self.save_seq,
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
            .run_command => |*c| {
                c.job.deinit(gpa);
                if (c.test_filter) |f| gpa.free(f);
            },
            .remove_root => |p| gpa.free(p),
            .reset_all => {},
        }
    }
};

pub const WorkerResult = union(enum) {
    builtin_source: struct { source: []u8, config_epoch: u64 },
    build_snapshot: BuildSnapshotResult,

    pub const BuildSnapshotResult = struct {
        root_dir: []u8,
        in_memory: []BuildHost.InMemoryModule,
        modules: []BuildHost.ModuleInfo,
        scoped_imports: []BuildHost.ScopedModuleImport,
        has_diagnostics: bool,
        diagnostics: []BuildHost.CompilerDiagnostic,
        stderr_message: ?[]u8 = null,
        config_epoch: u64,
        root_epoch: u64,
        save_seq: u64 = 0,

        pub fn deinit(self: *BuildSnapshotResult, gpa: Allocator) void {
            gpa.free(self.root_dir);
            for (self.in_memory) |*im| im.deinit(gpa);
            if (self.in_memory.len > 0) gpa.free(self.in_memory);
            for (self.modules) |*m| m.deinit(gpa);
            if (self.modules.len > 0) gpa.free(self.modules);
            for (self.scoped_imports) |*e| e.deinit(gpa);
            if (self.scoped_imports.len > 0) gpa.free(self.scoped_imports);
            freeCompilerDiagSlice(gpa, self.diagnostics);
            if (self.stderr_message) |s| gpa.free(s);
        }
    };

    pub fn deinit(self: *WorkerResult, gpa: Allocator) void {
        switch (self.*) {
            .builtin_source => |b| gpa.free(b.source),
            .build_snapshot => |*snap| snap.deinit(gpa),
        }
    }
};

pub const OwnedRequestId = union(enum) {
    integer: i64,
    string: []u8,

    pub fn deinit(self: *OwnedRequestId, gpa: Allocator) void {
        switch (self.*) {
            .integer => {},
            .string => |s| gpa.free(s),
        }
    }

    pub fn asRequestId(self: OwnedRequestId) Transport.RequestId {
        return switch (self) {
            .integer => |n| .{ .integer = n },
            .string => |s| .{ .string = s },
        };
    }

    fn eqlJson(self: OwnedRequestId, v: std.json.Value) bool {
        return switch (self) {
            .integer => |n| v == .integer and v.integer == n,
            .string => |s| v == .string and std.mem.eql(u8, v.string, s),
        };
    }
};

fn tryExtractCancelRequestId(gpa: Allocator, raw: []const u8) ?OwnedRequestId {
    if (std.mem.find(u8, raw, "$/cancelRequest") == null) return null;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const val = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), raw, .{}) catch return null;
    if (val != .object) return null;
    if (val.object.get("id") != null) return null;
    const method_v = val.object.get("method") orelse return null;
    if (method_v != .string or !std.mem.eql(u8, method_v.string, "$/cancelRequest")) return null;
    const params_v = val.object.get("params") orelse return null;
    if (params_v != .object) return null;
    const id_v = params_v.object.get("id") orelse return null;
    return switch (id_v) {
        .integer => |n| .{ .integer = n },
        .string => |s| .{ .string = gpa.dupe(u8, s) catch return null },
        else => null,
    };
}

fn frameMatchesRequestId(gpa: Allocator, raw: []const u8, target: OwnedRequestId) bool {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const val = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), raw, .{}) catch return false;
    if (val != .object) return false;
    const method_v = val.object.get("method") orelse return false;
    if (method_v != .string) return false;
    const id_v = val.object.get("id") orelse return false;
    return target.eqlJson(id_v);
}

pub const ServerEvent = union(enum) {
    lsp_frame: []u8,
    lsp_cancelled: OwnedRequestId,
    lsp_eof,
    lsp_read_err: Transport.ReadError,
    bsp_result: WorkerResult,

    pub fn deinit(self: *ServerEvent, gpa: Allocator) void {
        switch (self.*) {
            .lsp_frame => |raw| gpa.free(raw),
            .lsp_cancelled => |*cid| cid.deinit(gpa),
            .bsp_result => |*r| r.deinit(gpa),
            .lsp_eof, .lsp_read_err => {},
        }
    }
};

/// Reference-counted cross-thread event inbox shared between `Server` / `BspWorker`
/// and `stdinReaderThreadMain`. Guarantees zero Use-After-Free even if the client
/// sends `"exit"` without closing stdin (forcing `reader_thread.detach()`), and bounds
/// queued LSP frames with backpressure.
pub const EventInbox = struct {
    const max_queued_lsp_frames: usize = 1024;

    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    event_cond: Io.Condition = .init,
    backpressure_cond: Io.Condition = .init,
    reader_eof_cond: Io.Condition = .init,

    refs: usize = 1,
    closed: bool = false,
    reader_eof_seen: bool = false,
    lsp_frame_count: usize = 0,
    events: std.ArrayList(ServerEvent) = .empty,

    fn create(gpa: Allocator, io: Io) !*EventInbox {
        const inbox = try gpa.create(EventInbox);
        inbox.* = .{ .gpa = gpa, .io = io };
        return inbox;
    }

    pub fn retain(self: *EventInbox) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.refs += 1;
    }

    pub fn release(self: *EventInbox) void {
        self.mutex.lockUncancelable(self.io);
        self.refs -= 1;
        const last = self.refs == 0;
        if (!last) self.reader_eof_cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        if (last) {
            const gpa = self.gpa;
            for (self.events.items) |*ev| ev.deinit(gpa);
            self.events.deinit(gpa);
            gpa.destroy(self);
        }
    }

    pub fn reopenForRun(self: *EventInbox) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closed = false;
        self.reader_eof_seen = false;
    }

    pub fn isClosed(self: *EventInbox) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.closed;
    }

    pub fn close(self: *EventInbox) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closed = true;
        self.event_cond.broadcast(self.io);
        self.backpressure_cond.broadcast(self.io);
        self.reader_eof_cond.broadcast(self.io);
    }

    pub fn waitForReaderEof(self: *EventInbox, timeout_ms: u32) bool {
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

    pub fn pushLspFrame(self: *EventInbox, raw: []u8) void {
        if (tryExtractCancelRequestId(self.gpa, raw)) |cancel_id_val| {
            var cancel_id = cancel_id_val;
            self.gpa.free(raw);
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.closed) {
                for (self.events.items) |*slot| {
                    if (slot.* == .lsp_frame and frameMatchesRequestId(self.gpa, slot.lsp_frame, cancel_id)) {
                        self.gpa.free(slot.lsp_frame);
                        slot.* = .{ .lsp_cancelled = cancel_id };
                        self.lsp_frame_count -|= 1;
                        self.backpressure_cond.signal(self.io);
                        self.event_cond.signal(self.io);
                        return;
                    }
                }
            }
            cancel_id.deinit(self.gpa);
            return;
        }

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.closed and self.lsp_frame_count >= max_queued_lsp_frames) {
            self.backpressure_cond.waitUncancelable(self.io, &self.mutex);
        }
        if (self.closed) {
            self.gpa.free(raw);
            return;
        }
        self.events.append(self.gpa, .{ .lsp_frame = raw }) catch {
            self.gpa.free(raw);
            return;
        };
        self.lsp_frame_count += 1;
        self.event_cond.signal(self.io);
    }

    pub fn pushEvent(self: *EventInbox, ev_in: ServerEvent) void {
        var ev = ev_in;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (ev == .lsp_eof or ev == .lsp_read_err) {
            self.reader_eof_seen = true;
            self.reader_eof_cond.broadcast(self.io);
        }
        if (self.closed) {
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
        if (ev == .lsp_frame) self.lsp_frame_count += 1;
        self.events.append(self.gpa, ev) catch {
            if (ev == .lsp_frame) self.lsp_frame_count -|= 1;
            ev.deinit(self.gpa);
            return;
        };
        self.event_cond.signal(self.io);
    }

    pub fn popEvent(self: *EventInbox) ServerEvent {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.closed and self.events.items.len == 0) {
            self.event_cond.waitUncancelable(self.io, &self.mutex);
        }
        if (self.events.items.len == 0) return .lsp_eof;
        const ev = self.events.orderedRemove(0);
        if (ev == .lsp_frame) {
            self.lsp_frame_count -|= 1;
            self.backpressure_cond.signal(self.io);
        }
        return ev;
    }

    fn purgeStaleResults(self: *EventInbox, min_config_epoch: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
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

    fn purgeRootResults(self: *EventInbox, root_dir: []const u8, next_root_epoch: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var ei: usize = 0;
        while (ei < self.events.items.len) {
            if (self.events.items[ei] == .bsp_result and self.events.items[ei].bsp_result == .build_snapshot) {
                const s = self.events.items[ei].bsp_result.build_snapshot;
                if (std.mem.eql(u8, s.root_dir, root_dir) and s.root_epoch < next_root_epoch) {
                    var dropped = self.events.orderedRemove(ei);
                    dropped.deinit(self.gpa);
                    continue;
                }
            }
            ei += 1;
        }
    }
};

pub const BspWorker = struct {
    const max_queued_jobs: usize = 32;

    gpa: Allocator,
    io: Io,
    inbox: *EventInbox,
    abort_flag: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    cmd_cond: Io.Condition = .init,

    stopping: bool = false,
    cmd_pending: bool = false,
    cmd_reply: ?BspCommandOutcome = null,

    jobs: std.ArrayList(WorkerJob) = .empty,

    // Worker-thread-exclusive BSP session pool (never touched by the LSP main thread!).
    pool: BspSessionPool = .{},
    thread: std.Thread = undefined,

    pub fn start(gpa: Allocator, io: Io) !*BspWorker {
        const inbox = try EventInbox.create(gpa, io);
        errdefer inbox.release();
        const w = try gpa.create(BspWorker);
        errdefer gpa.destroy(w);
        w.* = .{
            .gpa = gpa,
            .io = io,
            .inbox = inbox,
        };
        w.thread = try std.Thread.spawn(.{}, threadMain, .{w});
        return w;
    }

    pub fn stopAndDestroy(self: *BspWorker) void {
        self.abort_flag.store(true, .release);
        self.inbox.close();

        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.cond.signal(self.io);
        self.cmd_cond.broadcast(self.io);
        self.mutex.unlock(self.io);

        self.thread.join();

        for (self.jobs.items) |*j| j.deinit(self.gpa);
        self.jobs.deinit(self.gpa);
        if (self.cmd_reply) |*r| r.deinit(self.gpa);
        self.pool.deinit(self.gpa);
        self.inbox.release();
        self.gpa.destroy(self);
    }

    pub fn purgeStaleResults(self: *BspWorker, min_config_epoch: u64) void {
        self.inbox.purgeStaleResults(min_config_epoch);
    }

    pub fn enqueueFetchBuiltin(self: *BspWorker, zig_exe: []const u8, config_epoch: u64) void {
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

    pub fn enqueueRemoveRoot(self: *BspWorker, build_root: []const u8, next_root_epoch: u64) void {
        const dup = self.gpa.dupe(u8, build_root) catch return;
        self.inbox.purgeRootResults(build_root, next_root_epoch);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) {
            self.gpa.free(dup);
            return;
        }
        // Drop queued refresh jobs for the deleted root.
        var i: usize = 0;
        while (i < self.jobs.items.len) {
            if (self.jobs.items[i] == .refresh_graph and
                std.mem.eql(u8, self.jobs.items[i].refresh_graph.build_root, dup))
            {
                var dropped = self.jobs.orderedRemove(i);
                dropped.deinit(self.gpa);
                continue;
            }
            i += 1;
        }
        // Never drop `remove_root` due to queue cap (avoid leaking a dead session slot).
        self.jobs.append(self.gpa, .{ .remove_root = dup }) catch {
            self.gpa.free(dup);
            return;
        };
        self.cond.signal(self.io);
    }

    pub fn enqueueResetAll(self: *BspWorker, new_config_epoch: u64) void {
        self.inbox.purgeStaleResults(new_config_epoch);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return;
        var i: usize = 0;
        while (i < self.jobs.items.len) {
            switch (self.jobs.items[i]) {
                .refresh_graph, .remove_root, .reset_all => {
                    var dropped = self.jobs.orderedRemove(i);
                    dropped.deinit(self.gpa);
                },
                .fetch_builtin, .run_command => i += 1,
            }
        }
        self.jobs.append(self.gpa, .reset_all) catch return;
        self.cond.signal(self.io);
    }

    pub fn enqueueRefreshGraph(self: *BspWorker, spec: RefreshSpec) bool {
        var job = buildRefreshJob(self.gpa, spec) catch return false;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) {
            job.deinit(self.gpa);
            return false;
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
                self.cond.signal(self.io);
                return true;
            }
        }

        if (self.jobs.items.len >= max_queued_jobs) {
            job.deinit(self.gpa);
            return false;
        }
        self.jobs.append(self.gpa, .{ .refresh_graph = job }) catch {
            job.deinit(self.gpa);
            return false;
        };
        self.cond.signal(self.io);
        return true;
    }

    pub fn runCommandSync(
        self: *BspWorker,
        spec: RefreshSpec,
        run_test: bool,
        test_filter: ?[]const u8,
    ) BspCommandOutcome {
        var job = buildRefreshJob(self.gpa, spec) catch return .{ .ok = false };
        const filter_dup: ?[]u8 = if (test_filter) |f| (self.gpa.dupe(u8, f) catch {
            job.deinit(self.gpa);
            return .{ .ok = false };
        }) else null;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) {
            job.deinit(self.gpa);
            if (filter_dup) |f| self.gpa.free(f);
            return .{ .ok = false };
        }
        self.cmd_pending = true;
        if (self.cmd_reply) |*old| {
            old.deinit(self.gpa);
            self.cmd_reply = null;
        }
        self.jobs.append(self.gpa, .{ .run_command = .{ .job = job, .run_test = run_test, .test_filter = filter_dup } }) catch {
            self.cmd_pending = false;
            job.deinit(self.gpa);
            if (filter_dup) |f| self.gpa.free(f);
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

    fn buildRefreshJob(gpa: Allocator, spec: RefreshSpec) Allocator.Error!WorkerJob.RefreshJob {
        const root_d = try gpa.dupe(u8, spec.build_root);
        errdefer gpa.free(root_d);
        const exe_d = try gpa.dupe(u8, spec.zig_exe);
        errdefer gpa.free(exe_d);
        const lib_d: ?[]u8 = if (spec.lib_dir) |p| try gpa.dupe(u8, p) else null;
        errdefer if (lib_d) |p| gpa.free(p);
        const cache_d: ?[]u8 = if (spec.global_cache_dir) |p| try gpa.dupe(u8, p) else null;
        errdefer if (cache_d) |p| gpa.free(p);
        const step_d = try gpa.dupe(u8, spec.step_name);
        errdefer gpa.free(step_d);

        var args_list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (args_list.items) |a| gpa.free(a);
            args_list.deinit(gpa);
        }
        for (spec.build_args) |a| {
            try args_list.append(gpa, try gpa.dupe(u8, a));
        }

        return .{
            .build_root = root_d,
            .zig_exe = exe_d,
            .lib_dir = lib_d,
            .global_cache_dir = cache_d,
            .step_name = step_d,
            .build_args = try args_list.toOwnedSlice(gpa),
            .run_check = spec.run_check,
            .force_restart = spec.force_restart,
            .config_epoch = spec.config_epoch,
            .root_epoch = spec.root_epoch,
            .save_seq = spec.save_seq,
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
            self.mutex.unlock(self.io);

            switch (job) {
                .run_command => |c| {
                    var outcome = self.pool.executeCommand(self.gpa, self.io, c.job.asSpec(), c.run_test, c.test_filter, &self.abort_flag);
                    job.deinit(self.gpa);
                    self.mutex.lockUncancelable(self.io);
                    if (self.stopping) {
                        outcome.deinit(self.gpa);
                    } else {
                        self.cmd_reply = outcome;
                    }
                    self.cmd_pending = false;
                    self.cmd_cond.broadcast(self.io);
                    self.mutex.unlock(self.io);
                },
                else => {
                    const maybe_res = self.executeJob(&job);
                    job.deinit(self.gpa);
                    if (maybe_res) |res| {
                        self.inbox.pushEvent(.{ .bsp_result = res });
                    }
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
                return self.pool.executeRefresh(self.gpa, self.io, j.asSpec(), &self.abort_flag);
            },
            .run_command => unreachable,
        }
    }
};

test "server.runtime: EventInbox cancels queued integer/string requests, coalesces bsp_results per root, and purges stale epochs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const inbox = try EventInbox.create(gpa, io);
    defer inbox.release();

    // 1. In-place cancellation works for both integer and string RequestIds.
    inbox.pushLspFrame(try gpa.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"textDocument/hover\",\"params\":{}}"));
    inbox.pushLspFrame(try gpa.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":\"req-str-7\",\"method\":\"textDocument/completion\",\"params\":{}}"));
    inbox.pushLspFrame(try gpa.dupe(u8, "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":42}}"));
    inbox.pushLspFrame(try gpa.dupe(u8, "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancelRequest\",\"params\":{\"id\":\"req-str-7\"}}"));

    var ev1 = inbox.popEvent();
    defer ev1.deinit(gpa);
    try std.testing.expect(ev1 == .lsp_cancelled);
    try std.testing.expectEqual(@as(i64, 42), ev1.lsp_cancelled.integer);

    var ev2 = inbox.popEvent();
    defer ev2.deinit(gpa);
    try std.testing.expect(ev2 == .lsp_cancelled);
    try std.testing.expectEqualStrings("req-str-7", ev2.lsp_cancelled.string);

    // 2. Coalescing: pushing two `build_snapshot` results for the same root replaces the older one in-place.
    inbox.pushEvent(.{ .bsp_result = .{ .build_snapshot = .{
        .root_dir = try gpa.dupe(u8, "/proj/a"),
        .in_memory = &.{},
        .modules = &.{},
        .scoped_imports = &.{},
        .has_diagnostics = true,
        .diagnostics = &.{},
        .config_epoch = 2,
        .root_epoch = 1,
        .save_seq = 1,
    } } });
    inbox.pushEvent(.{ .bsp_result = .{ .build_snapshot = .{
        .root_dir = try gpa.dupe(u8, "/proj/a"),
        .in_memory = &.{},
        .modules = &.{},
        .scoped_imports = &.{},
        .has_diagnostics = true,
        .diagnostics = &.{},
        .config_epoch = 2,
        .root_epoch = 1,
        .save_seq = 2,
    } } });
    try std.testing.expectEqual(@as(usize, 1), inbox.events.items.len);
    var coalesced = inbox.popEvent();
    defer coalesced.deinit(gpa);
    try std.testing.expect(coalesced == .bsp_result);
    try std.testing.expectEqualStrings("/proj/a", coalesced.bsp_result.build_snapshot.root_dir);
    try std.testing.expectEqual(@as(u64, 2), coalesced.bsp_result.build_snapshot.save_seq);

    // 3. purgeStaleResults(2) drops epoch 1 while keeping epoch 2.
    inbox.pushEvent(.{ .bsp_result = .{ .build_snapshot = .{
        .root_dir = try gpa.dupe(u8, "/proj/stale"),
        .in_memory = &.{},
        .modules = &.{},
        .scoped_imports = &.{},
        .has_diagnostics = true,
        .diagnostics = &.{},
        .config_epoch = 1,
        .root_epoch = 1,
        .save_seq = 1,
    } } });
    inbox.pushEvent(.{ .bsp_result = .{ .build_snapshot = .{
        .root_dir = try gpa.dupe(u8, "/proj/b"),
        .in_memory = &.{},
        .modules = &.{},
        .scoped_imports = &.{},
        .has_diagnostics = true,
        .diagnostics = &.{},
        .config_epoch = 2,
        .root_epoch = 1,
        .save_seq = 1,
    } } });

    inbox.purgeStaleResults(2);
    try std.testing.expectEqual(@as(usize, 1), inbox.events.items.len);
    var kept = inbox.popEvent();
    defer kept.deinit(gpa);
    try std.testing.expect(kept == .bsp_result);
    try std.testing.expectEqualStrings("/proj/b", kept.bsp_result.build_snapshot.root_dir);

    // 4. purgeRootResults drops only matching root with older root_epoch.
    inbox.pushEvent(.{ .bsp_result = .{ .build_snapshot = .{
        .root_dir = try gpa.dupe(u8, "/proj/c"),
        .in_memory = &.{},
        .modules = &.{},
        .scoped_imports = &.{},
        .has_diagnostics = false,
        .diagnostics = &.{},
        .config_epoch = 3,
        .root_epoch = 1,
    } } });
    inbox.pushEvent(.{ .bsp_result = .{ .build_snapshot = .{
        .root_dir = try gpa.dupe(u8, "/proj/d"),
        .in_memory = &.{},
        .modules = &.{},
        .scoped_imports = &.{},
        .has_diagnostics = false,
        .diagnostics = &.{},
        .config_epoch = 3,
        .root_epoch = 1,
    } } });
    inbox.purgeRootResults("/proj/c", 2);
    try std.testing.expectEqual(@as(usize, 1), inbox.events.items.len);
    var kept_d = inbox.popEvent();
    defer kept_d.deinit(gpa);
    try std.testing.expectEqualStrings("/proj/d", kept_d.bsp_result.build_snapshot.root_dir);
}

test "server.runtime: BspWorker coalesces queued refresh jobs per root and stops cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Test job queue coalescing deterministically without spawning live `zig build` subprocesses.
    const inbox = try EventInbox.create(gpa, io);
    defer inbox.release();
    var w: BspWorker = .{
        .gpa = gpa,
        .io = io,
        .inbox = inbox,
    };
    defer {
        for (w.jobs.items) |*j| j.deinit(gpa);
        w.jobs.deinit(gpa);
    }
    try std.testing.expect(w.enqueueRefreshGraph(.{ .build_root = "/proj/a", .zig_exe = "zig", .lib_dir = null, .global_cache_dir = null, .step_name = "check", .build_args = &.{}, .run_check = false, .force_restart = false, .config_epoch = 1, .root_epoch = 1, .save_seq = 10 }));
    try std.testing.expect(w.enqueueRefreshGraph(.{ .build_root = "/proj/a", .zig_exe = "zig", .lib_dir = null, .global_cache_dir = null, .step_name = "check", .build_args = &.{}, .run_check = true, .force_restart = false, .config_epoch = 1, .root_epoch = 1, .save_seq = 11 }));
    try std.testing.expect(w.enqueueRefreshGraph(.{ .build_root = "/proj/a", .zig_exe = "zig", .lib_dir = null, .global_cache_dir = null, .step_name = "check", .build_args = &.{}, .run_check = false, .force_restart = false, .config_epoch = 1, .root_epoch = 1, .save_seq = 12 }));
    try std.testing.expect(w.enqueueRefreshGraph(.{ .build_root = "/proj/b", .zig_exe = "zig", .lib_dir = null, .global_cache_dir = null, .step_name = "check", .build_args = &.{}, .run_check = true, .force_restart = false, .config_epoch = 1, .root_epoch = 1, .save_seq = 1 }));

    try std.testing.expectEqual(@as(usize, 2), w.jobs.items.len);
    const job_a = w.jobs.items[0].refresh_graph;
    try std.testing.expectEqualStrings("/proj/a", job_a.build_root);
    // Latest save_seq preserved AND `run_check = true` from earlier job is OR-preserved!
    try std.testing.expectEqual(@as(u64, 12), job_a.save_seq);
    try std.testing.expect(job_a.run_check);

    // Live worker thread start + clean shutdown.
    const live_w = try BspWorker.start(gpa, io);
    live_w.enqueueResetAll(1);
    live_w.enqueueRemoveRoot("/nonexistent/root", 1);
    live_w.stopAndDestroy();
}
