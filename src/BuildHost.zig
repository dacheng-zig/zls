//! Deep module: Zig 0.17 Native Build System Protocol (BSP) Client.
//!
//! Talks directly to `zig build --listen=-` via `std.zig.Client` / `std.zig.Server`
//! binary framing and decodes `std.Build.Configuration` + `std.zig.ErrorBundle` +
//! trailing `GeneratedFile` paths with zero `build_runner.zig` injection hacks.
//!
//! Supports both:
//! - `PersistentSession`: keeps a `zig build --listen=-` child alive across repeated
//!   saves/checks so incremental rebuilds avoid cold configurer startup.
//! - `runOnce`: one-shot convenience built directly on `PersistentSession`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Configuration = std.Build.Configuration;
const ZigServer = std.zig.Server;
const ZigClient = std.zig.Client;
const ErrorBundle = std.zig.ErrorBundle;

const BuildHost = @This();

/// Hard upper bound for a single incoming BSP binary message payload (64 MiB).
const max_bsp_frame_bytes: usize = 64 * 1024 * 1024;
/// Bounded read chunk passed to `MultiReader.fill` so stderr cannot balloon to `max_bsp_frame_bytes`.
const multi_reader_fill_chunk: usize = 64 * 1024;
/// Hard cap on total notes decoded per compiler diagnostic (defeats note-graph zip bombs).
const max_notes_per_diagnostic: usize = 64;

// -----------------------------------------------------------------------------
// Public Types
// -----------------------------------------------------------------------------

pub const ZigEnv = struct {
    zig_exe: []u8,
    lib_dir: []u8,
    std_dir: []u8,
    version: []u8,
    global_cache_dir: []u8 = &.{},

    pub fn deinit(self: *ZigEnv, gpa: Allocator) void {
        gpa.free(self.zig_exe);
        gpa.free(self.lib_dir);
        gpa.free(self.std_dir);
        gpa.free(self.version);
        if (self.global_cache_dir.len > 0) gpa.free(self.global_cache_dir);
    }
};

pub const StepInfo = struct {
    index: Configuration.Step.Index,
    name: []u8,
    description: []u8,

    pub fn deinit(self: *StepInfo, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.description);
    }
};

pub const ModuleInfo = struct {
    name: []u8,
    root_source_path: []u8,

    pub fn deinit(self: *ModuleInfo, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.root_source_path);
    }

    pub fn cloneSlice(gpa: Allocator, src: []const ModuleInfo) Allocator.Error![]ModuleInfo {
        if (src.len == 0) return &.{};
        const out = try gpa.alloc(ModuleInfo, src.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |*m| m.deinit(gpa);
            gpa.free(out);
        }
        for (src, 0..) |m, i| {
            const name_dup = try gpa.dupe(u8, m.name);
            errdefer gpa.free(name_dup);
            const path_dup = try gpa.dupe(u8, m.root_source_path);
            out[i] = .{ .name = name_dup, .root_source_path = path_dup };
            filled = i + 1;
        }
        return out;
    }
};

/// A per-module scoped `@import("<import_name>")` edge extracted from Zig 0.17's
/// `std.Build.Configuration` module graph or `build.zig` package dependencies.
///
/// Allows two packages/modules to import different targets under the same alias
/// without colliding in a flat global map.
pub const ScopedModuleImport = struct {
    owner_root_path: []u8,
    import_name: []u8,
    target_root_path: []u8,

    pub fn deinit(self: *ScopedModuleImport, gpa: Allocator) void {
        gpa.free(self.owner_root_path);
        gpa.free(self.import_name);
        gpa.free(self.target_root_path);
    }

    pub fn cloneSlice(gpa: Allocator, src: []const ScopedModuleImport) Allocator.Error![]ScopedModuleImport {
        if (src.len == 0) return &.{};
        const out = try gpa.alloc(ScopedModuleImport, src.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |*s| s.deinit(gpa);
            gpa.free(out);
        }
        for (src, 0..) |s, i| {
            const owner_root = try gpa.dupe(u8, s.owner_root_path);
            errdefer gpa.free(owner_root);
            const import_name = try gpa.dupe(u8, s.import_name);
            errdefer gpa.free(import_name);
            const target_root = try gpa.dupe(u8, s.target_root_path);
            out[i] = .{
                .owner_root_path = owner_root,
                .import_name = import_name,
                .target_root_path = target_root,
            };
            filled = i + 1;
        }
        return out;
    }
};

const ZonDependency = struct {
    name: []u8,
    path: ?[]u8 = null,
    hash: ?[]u8 = null,

    fn deinit(self: *ZonDependency, gpa: Allocator) void {
        gpa.free(self.name);
        if (self.path) |p| gpa.free(p);
        if (self.hash) |h| gpa.free(h);
    }
};

pub const DiagnosticNote = struct {
    file_path: ?[]u8 = null,
    line: u32 = 0,
    column: u32 = 0,
    end_line: u32 = 0,
    end_column: u32 = 0,
    message: []u8,

    pub fn deinit(self: *DiagnosticNote, gpa: Allocator) void {
        if (self.file_path) |p| gpa.free(p);
        gpa.free(self.message);
    }
};

pub const CompilerDiagnostic = struct {
    file_path: []u8,
    line: u32,
    column: u32,
    end_line: u32 = 0,
    end_column: u32 = 0,
    message: []u8,
    notes: []DiagnosticNote = &.{},

    pub fn deinit(self: *CompilerDiagnostic, gpa: Allocator) void {
        gpa.free(self.file_path);
        gpa.free(self.message);
        for (self.notes) |*n| n.deinit(gpa);
        if (self.notes.len > 0) gpa.free(self.notes);
    }

    pub fn cloneSlice(gpa: Allocator, src: []const CompilerDiagnostic) Allocator.Error![]CompilerDiagnostic {
        return cloneDiagnostics(gpa, src);
    }
};

const StepStatus = ZigServer.Message.BuildStepCompleted.Status;

pub const StepResult = struct {
    index: Configuration.Step.Index,
    name: []u8,
    status: StepStatus,
    duration_ns: u64 = 0,
    diagnostic_count: u32 = 0,
    generated_file_count: u32 = 0,

    pub fn deinit(self: *StepResult, gpa: Allocator) void {
        gpa.free(self.name);
    }
};

pub const BuildSummary = struct {
    total_duration_ns: u64 = 0,
    steps_run: u32 = 0,
    steps_succeeded: u32 = 0,
    steps_failed: u32 = 0,
    steps_skipped: u32 = 0,
    generated_files_resolved: u32 = 0,
    step_results: []StepResult = &.{},

    pub fn deinit(self: *BuildSummary, gpa: Allocator) void {
        for (self.step_results) |*sr| sr.deinit(gpa);
        if (self.step_results.len > 0) gpa.free(self.step_results);
        self.* = .{};
    }

    pub fn ok(self: BuildSummary) bool {
        return self.steps_failed == 0;
    }
};

/// An in-memory Zig module source extracted directly from `std.Build.Configuration`
/// (e.g., `Step.Options.contents`) on cold startup with zero build execution.
pub const InMemoryModule = struct {
    name: []u8,
    virtual_path: []u8,
    source: []u8,

    pub fn deinit(self: *InMemoryModule, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.virtual_path);
        gpa.free(self.source);
    }

    pub fn cloneSlice(gpa: Allocator, src: []const InMemoryModule) Allocator.Error![]InMemoryModule {
        if (src.len == 0) return &.{};
        const out = try gpa.alloc(InMemoryModule, src.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |*m| m.deinit(gpa);
            gpa.free(out);
        }
        for (src, 0..) |m, i| {
            const name_dup = try gpa.dupe(u8, m.name);
            errdefer gpa.free(name_dup);
            const vp_dup = try gpa.dupe(u8, m.virtual_path);
            errdefer gpa.free(vp_dup);
            const src_dup = try gpa.dupe(u8, m.source);
            out[i] = .{
                .name = name_dup,
                .virtual_path = vp_dup,
                .source = src_dup,
            };
            filled = i + 1;
        }
        return out;
    }
};

/// Metadata for a user-configurable `-D<name>` build option declared in `build.zig`,
/// extracted directly from `std.Build.Configuration.available_options`.
pub const AvailableOptionInfo = struct {
    name: []u8,
    description: []u8,
    type: Configuration.AvailableOption.Type,
    enum_options: [][]u8 = &.{},

    pub fn deinit(self: *AvailableOptionInfo, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.description);
        for (self.enum_options) |opt| gpa.free(opt);
        if (self.enum_options.len > 0) gpa.free(self.enum_options);
    }
};

pub const Snapshot = struct {
    configured: bool = true,
    watch_supported: bool = false,
    test_step: ?Configuration.Step.Index = null,
    steps: []StepInfo = &.{},
    modules: []ModuleInfo = &.{},
    scoped_imports: []ScopedModuleImport = &.{},
    in_memory_modules: []InMemoryModule = &.{},
    available_options: []AvailableOptionInfo = &.{},
    diagnostics: []CompilerDiagnostic = &.{},
    summary: BuildSummary = .{},
    stderr: []u8 = &.{},

    pub fn deinit(self: *Snapshot, gpa: Allocator) void {
        for (self.steps) |*s| s.deinit(gpa);
        if (self.steps.len > 0) gpa.free(self.steps);
        for (self.modules) |*m| m.deinit(gpa);
        if (self.modules.len > 0) gpa.free(self.modules);
        for (self.scoped_imports) |*si| si.deinit(gpa);
        if (self.scoped_imports.len > 0) gpa.free(self.scoped_imports);
        for (self.in_memory_modules) |*im| im.deinit(gpa);
        if (self.in_memory_modules.len > 0) gpa.free(self.in_memory_modules);
        for (self.available_options) |*ao| ao.deinit(gpa);
        if (self.available_options.len > 0) gpa.free(self.available_options);
        for (self.diagnostics) |*d| d.deinit(gpa);
        if (self.diagnostics.len > 0) gpa.free(self.diagnostics);
        self.summary.deinit(gpa);
        if (self.stderr.len > 0) gpa.free(self.stderr);
        self.* = .{};
    }
};

/// Base directories used to resolve `std.zig.Server.Message.PathPrefix` and
/// `std.Build.Configuration.LazyPath.Relative` paths.
const BasePaths = struct {
    cwd: []const u8,
    build_root: []const u8,
    local_cache: []const u8,
    global_cache: ?[]const u8 = null,
    zig_lib: ?[]const u8 = null,

    fn prefixRoot(self: BasePaths, prefix: ZigServer.Message.PathPrefix) ?[]const u8 {
        return switch (prefix) {
            .cwd => self.cwd,
            .build_root => self.build_root,
            .local_cache => self.local_cache,
            .global_cache => self.global_cache,
            .zig_lib => self.zig_lib,
        };
    }

    fn resolvePrefixedPath(
        self: BasePaths,
        gpa: Allocator,
        prefix: ZigServer.Message.PathPrefix,
        sub_path: []const u8,
    ) Allocator.Error!?[]u8 {
        if (sub_path.len > 0 and std.Io.Dir.path.isAbsolute(sub_path)) {
            return try gpa.dupe(u8, sub_path);
        }
        const root = self.prefixRoot(prefix) orelse return null;
        if (sub_path.len == 0) return try gpa.dupe(u8, root);
        return try std.Io.Dir.path.resolve(gpa, &.{ root, sub_path });
    }
};

pub const SessionOptions = struct {
    zig_lib_dir: ?[]const u8 = null,
    global_cache_dir: ?[]const u8 = null,
    local_cache_dir: ?[]const u8 = null,
    /// Optional custom top-level step name for `.check` target
    /// (falls back to `"check"` -> reachable `.compile` steps -> `default_step`).
    check_step_name: ?[]const u8 = null,
    /// Extra CLI arguments forwarded to `zig build --listen=-` (e.g. `"-Doptimize=ReleaseSafe"`).
    build_args: []const []const u8 = &.{},
    /// Timeout (ms) for initial `build.zig` configure/handshake (0 = infinite).
    config_timeout_ms: u32 = 60_000,
    /// Timeout (ms) for a single `run(...)` build execution (0 = infinite).
    step_timeout_ms: u32 = 120_000,
    /// Timeout (ms) for polite `.exit` drain before `kill` on shutdown.
    shutdown_timeout_ms: u32 = 500,
    /// Optional cooperative cancellation flag polled every 100ms during `readFrame`.
    abort_flag: ?*const std.atomic.Value(bool) = null,
    /// Optional out-pointer receiving trimmed stderr when `start()` fails (e.g. `build.zig` panic).
    failure_stderr_out: ?*?[]u8 = null,
};

/// Unified target selector for `PersistentSession.run` and `runOnce`.
pub const RunTarget = union(enum) {
    inspect_only,
    check,
    @"test",
    named: []const u8,
};

/// Target selector for `PersistentSession.startWatch` (excludes illegal `.inspect_only` at compile time).
pub const WatchTarget = union(enum) {
    check,

    fn toRunTarget(self: WatchTarget) RunTarget {
        return switch (self) {
            .check => .check,
        };
    }
};

pub const RunResult = struct {
    diagnostics: []CompilerDiagnostic = &.{},
    summary: BuildSummary = .{},
    /// True if one or more `.generated` module paths were newly resolved or updated.
    modules_updated: bool = false,
    /// Bounded tail of trimmed child stderr captured during step execution (e.g. test runtime panics).
    stderr: []u8 = &.{},

    pub fn deinit(self: *RunResult, gpa: Allocator) void {
        for (self.diagnostics) |*d| d.deinit(gpa);
        if (self.diagnostics.len > 0) gpa.free(self.diagnostics);
        self.summary.deinit(gpa);
        if (self.stderr.len > 0) gpa.free(self.stderr);
        self.* = .{};
    }
};

/// Streaming event emitted by `PersistentSession.nextWatchEvent` while Zig 0.17
/// native BSP file watching (`watch = true`) is active.
pub const WatchEvent = union(enum) {
    build_started: void,
    step_completed: StepResult,
    build_completed: RunResult,
    configuration_updated: void,
    configuration_failed: []CompilerDiagnostic,

    pub fn deinit(self: *WatchEvent, gpa: Allocator) void {
        switch (self.*) {
            .build_started, .configuration_updated => {},
            .step_completed => |*sr| sr.deinit(gpa),
            .build_completed => |*rr| rr.deinit(gpa),
            .configuration_failed => |diags| {
                for (diags) |*d| d.deinit(gpa);
                if (diags.len > 0) gpa.free(diags);
            },
        }
        self.* = undefined;
    }
};

// -----------------------------------------------------------------------------
// Pure BSP Wire Decoders (module-private)
// -----------------------------------------------------------------------------

const DecodedHandshake = struct {
    version: u32,
    watch_supported: bool,
};

fn decodeHandshake(body: []const u8) error{ InvalidHandshake, UnsupportedBspVersion }!DecodedHandshake {
    if (body.len < @sizeOf(ZigServer.Message.Handshake)) return error.InvalidHandshake;
    var r: Io.Reader = .fixed(body);
    const hs = r.takeStruct(ZigServer.Message.Handshake, .little) catch return error.InvalidHandshake;
    if (hs.version != ZigServer.build_system_version) {
        return error.UnsupportedBspVersion;
    }
    return .{
        .version = hs.version,
        .watch_supported = hs.flags.file_system_watch_supported,
    };
}

const DecodedGeneratedFile = struct {
    index: Configuration.GeneratedFileIndex,
    prefix: ZigServer.Message.PathPrefix,
    /// Borrows directly from the `bsp_step_completed` message `body` slice.
    sub_path: []const u8,
};

const DecodedStepCompleted = struct {
    step_index: Configuration.Step.Index,
    status: StepStatus,
    error_bundle: ErrorBundle,
    generated_files: []DecodedGeneratedFile,

    fn deinit(self: *DecodedStepCompleted, gpa: Allocator) void {
        self.error_bundle.deinit(gpa);
        if (self.generated_files.len > 0) gpa.free(self.generated_files);
        self.* = undefined;
    }
};

/// Bounds-validated decoder for standalone `bsp_configuration_failed` `ErrorBundle` payloads.
/// Prevents OOM bombs from malformed `extra_len` / `string_bytes_len` headers before allocating.
fn safeAllocErrorBundle(gpa: Allocator, body: []const u8) error{ InvalidErrorBundle, OutOfMemory }!ErrorBundle {
    if (body.len < @sizeOf(ZigServer.Message.ErrorBundle)) return error.InvalidErrorBundle;
    var r: Io.Reader = .fixed(body);
    const hdr = r.takeStruct(ZigServer.Message.ErrorBundle, .little) catch return error.InvalidErrorBundle;
    const extra_bytes = std.math.mul(u64, hdr.extra_len, @sizeOf(u32)) catch return error.InvalidErrorBundle;
    const total_bytes = std.math.add(u64, extra_bytes, hdr.string_bytes_len) catch return error.InvalidErrorBundle;
    if (total_bytes > r.bufferedLen()) return error.InvalidErrorBundle;
    if (hdr.extra_len == 0 and hdr.string_bytes_len == 0) return .empty;
    return ErrorBundle.readAlloc(&r, gpa, hdr.extra_len, hdr.string_bytes_len) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidErrorBundle,
    };
}

/// Decodes a `bsp_step_completed` message body:
/// `[BuildStepCompleted][ErrorBundle extra + strings][GeneratedFile headers][PathPrefix + sub_path ...]`.
fn decodeBuildStepCompleted(gpa: Allocator, body: []const u8) !DecodedStepCompleted {
    if (body.len < @sizeOf(ZigServer.Message.BuildStepCompleted)) return error.InvalidStepCompleted;
    var r: Io.Reader = .fixed(body);
    // Decode fields explicitly so an invalid `Status` discriminant returns an error instead of UB.
    const raw_step_index = r.takeInt(u32, .little) catch return error.InvalidStepCompleted;
    const raw_status = r.takeInt(u32, .little) catch return error.InvalidStepCompleted;
    const status = std.enums.fromInt(StepStatus, raw_status) orelse return error.InvalidStepCompleted;
    const eb_hdr = r.takeStruct(ZigServer.Message.ErrorBundle, .little) catch return error.InvalidStepCompleted;
    const gf_count = r.takeInt(u32, .little) catch return error.InvalidStepCompleted;
    const step_index: Configuration.Step.Index = @fromBackingInt(raw_step_index);

    // Pre-validate ErrorBundle byte requirements before allocating.
    const eb_extra_bytes = std.math.mul(u64, eb_hdr.extra_len, @sizeOf(u32)) catch return error.InvalidStepCompleted;
    const eb_total_bytes = std.math.add(u64, eb_extra_bytes, eb_hdr.string_bytes_len) catch return error.InvalidStepCompleted;
    if (eb_total_bytes > r.bufferedLen()) return error.InvalidStepCompleted;

    var eb: ErrorBundle = .empty;
    if (eb_hdr.extra_len > 0 or eb_hdr.string_bytes_len > 0) {
        eb = ErrorBundle.readAlloc(
            &r,
            gpa,
            eb_hdr.extra_len,
            eb_hdr.string_bytes_len,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidStepCompleted,
        };
    }
    errdefer eb.deinit(gpa);

    if (gf_count == 0) {
        return .{
            .step_index = step_index,
            .status = status,
            .error_bundle = eb,
            .generated_files = &.{},
        };
    }

    // Pre-validate `gf_count` against remaining frame bytes to prevent OOM bombs.
    const min_bytes_per_gf: u64 = @sizeOf(ZigServer.Message.GeneratedFile) + 1;
    const min_gf_bytes = std.math.mul(u64, gf_count, min_bytes_per_gf) catch return error.InvalidStepCompleted;
    if (min_gf_bytes > r.bufferedLen()) return error.InvalidStepCompleted;

    const hdrs = try gpa.alloc(ZigServer.Message.GeneratedFile, gf_count);
    defer gpa.free(hdrs);
    for (hdrs) |*h| {
        h.* = r.takeStruct(ZigServer.Message.GeneratedFile, .little) catch return error.InvalidStepCompleted;
    }

    const gfs = try gpa.alloc(DecodedGeneratedFile, gf_count);
    errdefer gpa.free(gfs);

    for (hdrs, gfs) |h, *out| {
        const prefix_byte = r.takeByte() catch return error.InvalidStepCompleted;
        const prefix = std.enums.fromInt(ZigServer.Message.PathPrefix, prefix_byte) orelse return error.InvalidPathPrefix;
        const sub_path = r.take(h.path_len) catch return error.InvalidStepCompleted;
        out.* = .{
            .index = h.index,
            .prefix = prefix,
            .sub_path = sub_path,
        };
    }

    return .{
        .step_index = step_index,
        .status = status,
        .error_bundle = eb,
        .generated_files = gfs,
    };
}

/// Applies `Configuration.LazyPath.Generated`'s `up` directory traversals and
/// trailing `sub_path` to a resolved generated-file base path.
fn applyGeneratedLazyPath(
    gpa: Allocator,
    base_abs_path: []const u8,
    up: u24,
    sub_path: []const u8,
) Allocator.Error!?[]u8 {
    var current: []const u8 = base_abs_path;
    for (0..up) |_| {
        current = std.Io.Dir.path.dirname(current) orelse return null;
    }
    if (sub_path.len == 0) {
        return try gpa.dupe(u8, current);
    }
    return try std.Io.Dir.path.resolve(gpa, &.{ current, sub_path });
}

// -----------------------------------------------------------------------------
// Zig Environment Discovery (Native Zig 0.17 `std.zon.parse`)
// -----------------------------------------------------------------------------

const RawZigEnvZon = struct {
    zig_exe: []const u8,
    lib_dir: []const u8,
    std_dir: []const u8,
    version: []const u8,
    global_cache_dir: []const u8 = "",
};

fn parseZigEnvZon(gpa: Allocator, zon_text: []const u8) !ZigEnv {
    const zon_z = try gpa.dupeSentinel(u8, zon_text, 0);
    defer gpa.free(zon_z);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(RawZigEnvZon, .{
        .gpa = gpa,
        .arena = arena,
        .source = zon_z,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return error.InvalidZigEnv,
    };

    const zig_exe = try gpa.dupe(u8, parsed.zig_exe);
    errdefer gpa.free(zig_exe);
    const lib_dir = try gpa.dupe(u8, parsed.lib_dir);
    errdefer gpa.free(lib_dir);
    const std_dir = try gpa.dupe(u8, parsed.std_dir);
    errdefer gpa.free(std_dir);
    const version = try gpa.dupe(u8, parsed.version);
    errdefer gpa.free(version);
    const global_cache_dir: []u8 = if (parsed.global_cache_dir.len > 0)
        try gpa.dupe(u8, parsed.global_cache_dir)
    else
        &.{};

    return .{
        .zig_exe = zig_exe,
        .lib_dir = lib_dir,
        .std_dir = std_dir,
        .version = version,
        .global_cache_dir = global_cache_dir,
    };
}

/// Discovers `zig_exe`, `lib_dir`, `std_dir`, `version`, and `global_cache_dir`
/// by running `zig env` and decoding its ZON output via `std.zon.parse.fromSlice`.
pub fn discoverZigEnv(gpa: Allocator, io: Io, zig_exe_override: ?[]const u8) !ZigEnv {
    const exe = zig_exe_override orelse "zig";
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ exe, "env" },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    switch (res.term) {
        .exited => |code| if (code != 0) return error.InvalidZigEnv,
        else => return error.InvalidZigEnv,
    }
    return try parseZigEnvZon(gpa, res.stdout);
}

/// Fetches the synthesized Zig source for `@import("builtin")` by invoking
/// `zig build-exe --show-builtin` once so `Workspace.setModuleSource("builtin", ...)`
/// can resolve `builtin.target`, `builtin.mode`, `builtin.zig_version`, etc.
pub fn fetchBuiltinSource(gpa: Allocator, io: Io, zig_exe_override: ?[]const u8) ![]u8 {
    const exe = zig_exe_override orelse "zig";
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ exe, "build-exe", "--show-builtin" },
        .stdout_limit = .limited(2 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer gpa.free(res.stderr);
    errdefer gpa.free(res.stdout);

    switch (res.term) {
        .exited => |code| if (code != 0) return error.BuiltinFetchFailed,
        else => return error.BuiltinFetchFailed,
    }
    if (res.stdout.len == 0) return error.BuiltinFetchFailed;
    return res.stdout;
}

/// Walks upward from `path` (a file or directory) to find the nearest ancestor
/// directory containing `build.zig`, stopping after checking `stop_dir` (inclusive)
/// or at the filesystem root. Caller owns the returned normalized directory slice.
pub fn findNearestBuildRoot(
    gpa: Allocator,
    io: Io,
    path: []const u8,
    stop_dir: ?[]const u8,
) !?[]u8 {
    if (path.len == 0) return null;

    var cwd_buf: ?[]u8 = null;
    defer if (cwd_buf) |c| gpa.free(c);

    const need_cwd = !std.Io.Dir.path.isAbsolute(path) or
        (stop_dir != null and stop_dir.?.len > 0 and !std.Io.Dir.path.isAbsolute(stop_dir.?));
    if (need_cwd) {
        cwd_buf = try std.process.currentPathAlloc(io, gpa);
    }

    const norm_path = if (std.Io.Dir.path.isAbsolute(path))
        try std.Io.Dir.path.resolve(gpa, &.{path})
    else
        try std.Io.Dir.path.resolve(gpa, &.{ cwd_buf.?, path });
    defer gpa.free(norm_path);

    const norm_stop: ?[]u8 = if (stop_dir) |sd|
        (if (sd.len > 0)
            (if (std.Io.Dir.path.isAbsolute(sd))
                try std.Io.Dir.path.resolve(gpa, &.{sd})
            else
                try std.Io.Dir.path.resolve(gpa, &.{ cwd_buf.?, sd }))
        else
            null)
    else
        null;
    defer if (norm_stop) |sd| gpa.free(sd);

    // Start at `norm_path` if it is an existing directory, otherwise its parent dir.
    var cur: []const u8 = blk: {
        if (Io.Dir.cwd().openDir(io, norm_path, .{})) |d| {
            d.close(io);
            break :blk norm_path;
        } else |_| {
            break :blk std.Io.Dir.path.dirname(norm_path) orelse return null;
        }
    };

    const started_inside_stop = if (norm_stop) |sd| isPathUnderDir(cur, sd) else true;

    while (true) {
        if (hasBuildZig(gpa, io, cur)) {
            return try gpa.dupe(u8, cur);
        }

        if (norm_stop) |sd| {
            if (!started_inside_stop or std.mem.eql(u8, cur, sd)) return null;
        }

        const parent = std.Io.Dir.path.dirname(cur) orelse return null;
        if (std.mem.eql(u8, parent, cur)) return null;
        cur = parent;
    }
}

fn isPathUnderDir(file_path: []const u8, dir_path: []const u8) bool {
    if (dir_path.len == 0 or file_path.len < dir_path.len) return false;
    if (!std.mem.startsWith(u8, file_path, dir_path)) return false;
    if (file_path.len == dir_path.len) return true;
    if (dir_path[dir_path.len - 1] == std.Io.Dir.path.sep) return true;
    return file_path[dir_path.len] == std.Io.Dir.path.sep;
}

/// Returns true iff `dir_path` directly contains a readable `build.zig` file.
pub fn hasBuildZig(gpa: Allocator, io: Io, dir_path: []const u8) bool {
    if (dir_path.len == 0) return false;
    var stack_buf: [512]u8 = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&stack_buf, gpa);
    const alloc = bfa.allocator();
    const candidate = std.Io.Dir.path.resolve(alloc, &.{ dir_path, "build.zig" }) catch return false;
    defer alloc.free(candidate);
    return fileExists(io, candidate);
}

/// Parses `.dependencies = .{ ... }` entries from a `build.zig.zon` manifest
/// using Zig 0.17's native `std.zig.Ast` `.zon` parser and `std.zig.string_literal.parseAlloc`.
fn parseBuildZonDependencies(gpa: Allocator, zon_source: [:0]const u8) ![]ZonDependency {
    var tree = try std.zig.Ast.parse(gpa, zon_source, .{ .mode = .zon });
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) return &.{};

    const roots = tree.rootDecls();
    if (roots.len == 0) return &.{};

    var root_buf: [2]std.zig.Ast.Node.Index = undefined;
    const root_init = tree.fullStructInit(&root_buf, roots[0]) orelse return &.{};

    const deps_node = findStructInitField(tree, root_init, "dependencies") orelse return &.{};

    var deps_buf: [2]std.zig.Ast.Node.Index = undefined;
    const deps_init = tree.fullStructInit(&deps_buf, deps_node) orelse return &.{};

    var out: std.ArrayList(ZonDependency) = .empty;
    errdefer {
        for (out.items) |*d| d.deinit(gpa);
        out.deinit(gpa);
    }

    for (deps_init.ast.fields) |field_val_node| {
        const dep_name = structInitFieldName(tree, field_val_node) orelse continue;
        var entry_buf: [2]std.zig.Ast.Node.Index = undefined;
        const entry_init = tree.fullStructInit(&entry_buf, field_val_node) orelse continue;

        const name_copy = try gpa.dupe(u8, dep_name);
        errdefer gpa.free(name_copy);
        const path_copy: ?[]u8 = if (findStructInitField(tree, entry_init, "path")) |pn|
            try extractAstStringLiteralAlloc(gpa, tree, pn)
        else
            null;
        errdefer if (path_copy) |p| gpa.free(p);
        const hash_copy: ?[]u8 = if (findStructInitField(tree, entry_init, "hash")) |hn|
            try extractAstStringLiteralAlloc(gpa, tree, hn)
        else
            null;
        errdefer if (hash_copy) |h| gpa.free(h);

        try out.append(gpa, .{
            .name = name_copy,
            .path = path_copy,
            .hash = hash_copy,
        });
    }

    return try out.toOwnedSlice(gpa);
}

fn structInitFieldName(tree: std.zig.Ast, field_val_node: std.zig.Ast.Node.Index) ?[]const u8 {
    const first_tok = tree.firstToken(field_val_node);
    if (first_tok < 2) return null;
    const eq_tok = first_tok - 1;
    const name_tok = first_tok - 2;
    if (tree.tokenTag(eq_tok) != .equal) return null;
    if (tree.tokenTag(name_tok) != .identifier) return null;
    const slice = tree.tokenSlice(name_tok);
    if (slice.len >= 3 and std.mem.startsWith(u8, slice, "@\"") and slice[slice.len - 1] == '"') {
        return slice[2 .. slice.len - 1];
    }
    return slice;
}

fn findStructInitField(
    tree: std.zig.Ast,
    init: std.zig.Ast.full.StructInit,
    target_name: []const u8,
) ?std.zig.Ast.Node.Index {
    for (init.ast.fields) |field_val_node| {
        const name = structInitFieldName(tree, field_val_node) orelse continue;
        if (std.mem.eql(u8, name, target_name)) return field_val_node;
    }
    return null;
}

fn extractAstStringLiteralAlloc(gpa: Allocator, tree: std.zig.Ast, node: std.zig.Ast.Node.Index) Allocator.Error!?[]u8 {
    if (tree.nodeTag(node) != .string_literal) return null;
    const raw = tree.tokenSlice(tree.nodeMainToken(node));
    return std.zig.string_literal.parseAlloc(gpa, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidLiteral => return null,
    };
}

// -----------------------------------------------------------------------------
// Persistent Zig 0.17 BSP Session
// -----------------------------------------------------------------------------

const GeneratedModuleSpec = struct {
    name: []u8,
    index: Configuration.GeneratedFileIndex,
    up: u24,
    sub_path: []u8,

    fn deinit(self: *GeneratedModuleSpec, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.sub_path);
    }
};

const GeneratedScopedImportSpec = struct {
    owner_root_path: []u8,
    import_name: []u8,
    index: Configuration.GeneratedFileIndex,
    up: u24,
    sub_path: []u8,

    fn deinit(self: *GeneratedScopedImportSpec, gpa: Allocator) void {
        gpa.free(self.owner_root_path);
        gpa.free(self.import_name);
        gpa.free(self.sub_path);
    }
};

const ScopedImportKey = struct {
    owner_root_path: []const u8,
    import_name: []const u8,

    const Context = struct {
        pub fn hash(_: @This(), k: ScopedImportKey) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(k.owner_root_path);
            h.update(&.{0});
            h.update(k.import_name);
            return h.final();
        }

        pub fn eql(_: @This(), a: ScopedImportKey, b: ScopedImportKey) bool {
            return std.mem.eql(u8, a.owner_root_path, b.owner_root_path) and
                std.mem.eql(u8, a.import_name, b.import_name);
        }
    };
};

const BuildAccumulator = struct {
    build_start: ?Io.Timestamp = null,
    diags: std.ArrayList(CompilerDiagnostic) = .empty,
    step_results: std.ArrayList(StepResult) = .empty,
    step_starts: std.AutoHashMapUnmanaged(Configuration.Step.Index, Io.Timestamp) = .empty,
    summary: BuildSummary = .{},
    modules_updated: bool = false,

    fn reset(self: *BuildAccumulator, gpa: Allocator) void {
        for (self.diags.items) |*d| d.deinit(gpa);
        self.diags.clearRetainingCapacity();
        for (self.step_results.items) |*sr| sr.deinit(gpa);
        self.step_results.clearRetainingCapacity();
        self.step_starts.clearRetainingCapacity();
        self.summary = .{};
        self.modules_updated = false;
        self.build_start = null;
    }

    fn deinit(self: *BuildAccumulator, gpa: Allocator) void {
        for (self.diags.items) |*d| d.deinit(gpa);
        self.diags.deinit(gpa);
        for (self.step_results.items) |*sr| sr.deinit(gpa);
        self.step_results.deinit(gpa);
        self.step_starts.deinit(gpa);
        self.* = .{};
    }

    fn recordStepStarted(self: *BuildAccumulator, gpa: Allocator, io: Io, body: []const u8) !void {
        if (body.len < @sizeOf(Configuration.Step.Index)) return;
        var r: Io.Reader = .fixed(body);
        const raw_idx = r.takeInt(u32, .little) catch return;
        const step_idx: Configuration.Step.Index = @fromBackingInt(raw_idx);
        try self.step_starts.put(gpa, step_idx, Io.Timestamp.now(io, .awake));
    }

    fn recordStepCompleted(
        self: *BuildAccumulator,
        session: *SessionImpl,
        body: []const u8,
        emit_event_copy: bool,
    ) !?StepResult {
        const gpa = session.gpa;
        const now = Io.Timestamp.now(session.io, .awake);
        var decoded = try decodeBuildStepCompleted(gpa, body);
        defer decoded.deinit(gpa);

        const before_diags = self.diags.items.len;
        try appendErrorBundleDiagnostics(gpa, session.project_dir, decoded.error_bundle, &self.diags);
        const step_diag_count: u32 = @intCast(self.diags.items.len - before_diags);

        var step_gf_count: u32 = 0;
        for (decoded.generated_files) |gf| {
            if (try session.recordGeneratedFile(gf)) {
                step_gf_count += 1;
                self.summary.generated_files_resolved += 1;
                if (try session.resolveGeneratedModulesFor(gf.index)) {
                    self.modules_updated = true;
                }
            }
        }

        const duration_ns: u64 = if (self.step_starts.fetchRemove(decoded.step_index)) |kv|
            durationToU64(kv.value.durationTo(now))
        else
            0;

        self.summary.steps_run += 1;
        switch (decoded.status) {
            .success => self.summary.steps_succeeded += 1,
            .failure => self.summary.steps_failed += 1,
            .skipped, .skipped_oom => self.summary.steps_skipped += 1,
        }

        const name = session.stepName(decoded.step_index);
        const acc_name = try gpa.dupe(u8, name);
        errdefer gpa.free(acc_name);
        try self.step_results.ensureUnusedCapacity(gpa, 1);

        var event_copy: ?StepResult = null;
        if (emit_event_copy) {
            const event_name = try gpa.dupe(u8, name);
            event_copy = .{
                .index = decoded.step_index,
                .name = event_name,
                .status = decoded.status,
                .duration_ns = duration_ns,
                .diagnostic_count = step_diag_count,
                .generated_file_count = step_gf_count,
            };
        }

        self.step_results.appendAssumeCapacity(.{
            .index = decoded.step_index,
            .name = acc_name,
            .status = decoded.status,
            .duration_ns = duration_ns,
            .diagnostic_count = step_diag_count,
            .generated_file_count = step_gf_count,
        });
        return event_copy;
    }

    fn finishBuild(self: *BuildAccumulator, gpa: Allocator, io: Io) !RunResult {
        const now = Io.Timestamp.now(io, .awake);
        const total_ns: u64 = if (self.build_start) |t0|
            durationToU64(t0.durationTo(now))
        else
            0;

        try deduplicateDiagnostics(gpa, &self.diags);
        const owned_steps = try self.step_results.toOwnedSlice(gpa);
        errdefer {
            for (owned_steps) |*sr| sr.deinit(gpa);
            if (owned_steps.len > 0) gpa.free(owned_steps);
        }
        const owned_diags = try self.diags.toOwnedSlice(gpa);

        var summary = self.summary;
        summary.total_duration_ns = total_ns;
        summary.step_results = owned_steps;
        const modules_updated = self.modules_updated;
        self.step_starts.clearRetainingCapacity();
        self.summary = .{};
        self.modules_updated = false;
        self.build_start = null;

        return .{
            .diagnostics = owned_diags,
            .summary = summary,
            .modules_updated = modules_updated,
        };
    }
};

const DiscoveredPackage = struct {
    dep_prefix: []const u8,
    hash: []const u8,
    abs_root: []const u8,
};

/// Heap-allocated active BSP child process with stable addresses for Zig 0.17
/// `Io.File.MultiReader` (stdout + stderr simultaneously, zero deadlock, timeout-aware).
const ActiveProcess = struct {
    const max_stderr_tail_bytes: usize = 8 * 1024;

    child: std.process.Child,
    multi_buf: Io.File.MultiReader.Buffer(2),
    multi_reader: Io.File.MultiReader,
    stdin_writer: Io.File.Writer,
    out_buf: [4 * 1024]u8,
    stderr_buf: [max_stderr_tail_bytes]u8 = undefined,
    stderr_len: usize = 0,
    watch_supported: bool = false,

    fn create(gpa: Allocator, io: Io, child: std.process.Child) !*ActiveProcess {
        const proc = try gpa.create(ActiveProcess);
        proc.* = .{
            .child = child,
            .multi_buf = undefined,
            .multi_reader = undefined,
            .stdin_writer = undefined,
            .out_buf = undefined,
        };
        proc.stdin_writer = proc.child.stdin.?.writerStreaming(io, &proc.out_buf);
        const files = [_]Io.File{ proc.child.stdout.?, proc.child.stderr.? };
        proc.multi_reader.init(gpa, io, proc.multi_buf.toStreams(), &files);
        return proc;
    }

    fn stdoutReader(self: *ActiveProcess) *Io.Reader {
        return self.multi_reader.reader(0);
    }

    fn stderrReader(self: *ActiveProcess) *Io.Reader {
        return self.multi_reader.reader(1);
    }

    fn resetStderr(self: *ActiveProcess) void {
        self.stderr_len = 0;
    }

    fn drainStderr(self: *ActiveProcess) void {
        const r = self.stderrReader();
        const avail = r.buffered();
        if (avail.len == 0) return;
        if (avail.len >= self.stderr_buf.len) {
            @memcpy(&self.stderr_buf, avail[avail.len - self.stderr_buf.len ..]);
            self.stderr_len = self.stderr_buf.len;
        } else {
            const free_space = self.stderr_buf.len - self.stderr_len;
            if (avail.len > free_space) {
                const drop = avail.len - free_space;
                std.mem.copyForwards(u8, self.stderr_buf[0 .. self.stderr_len - drop], self.stderr_buf[drop..self.stderr_len]);
                self.stderr_len -= drop;
            }
            @memcpy(self.stderr_buf[self.stderr_len .. self.stderr_len + avail.len], avail);
            self.stderr_len += avail.len;
        }
        r.toss(avail.len);
    }

    fn takeStderrTrimmedAlloc(self: *ActiveProcess, gpa: Allocator) Allocator.Error![]u8 {
        self.drainStderr();
        const raw = self.stderr_buf[0..self.stderr_len];
        self.stderr_len = 0;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return &.{};
        return try gpa.dupe(u8, trimmed);
    }

    fn zigClient(self: *ActiveProcess) ZigClient {
        return .{
            .in = self.stdoutReader(),
            .out = &self.stdin_writer.interface,
        };
    }

    fn destroy(self: *ActiveProcess, gpa: Allocator, io: Io, polite: bool, shutdown_timeout_ms: u32) void {
        if (polite) {
            const client = self.zigClient();
            if (client.serveBodylessMessage(.exit)) |_| {
                const timeout: Io.Timeout = if (shutdown_timeout_ms > 0)
                    .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(shutdown_timeout_ms), .clock = .awake }) }
                else
                    .none;
                var needs_kill = false;
                while (true) {
                    self.multi_reader.fill(64, timeout) catch |err| switch (err) {
                        error.EndOfStream => break,
                        else => {
                            // Timeout, Canceled, or ConcurrencyUnavailable: never block indefinitely in `wait()`.
                            needs_kill = true;
                            break;
                        },
                    };
                    const out_r = self.stdoutReader();
                    out_r.toss(out_r.bufferedLen());
                    self.drainStderr();
                }
                self.multi_reader.deinit();
                if (needs_kill) {
                    self.child.kill(io);
                } else {
                    _ = self.child.wait(io) catch {
                        self.child.kill(io);
                    };
                }
                gpa.destroy(self);
                return;
            } else |_| {}
        }
        self.multi_reader.deinit();
        self.child.kill(io);
        gpa.destroy(self);
    }
};

/// Explicit tagged-union lifecycle carrying state-specific owned payloads.
/// Eliminates illegal states such as `.config_failed` with empty diagnostics.
const SessionState = union(enum) {
    closed,
    config_failed: []CompilerDiagnostic,
    ready: *ActiveProcess,
    watching: *ActiveProcess,
};

const ReceivedFrame = struct {
    tag: ZigServer.Message.Tag,
    body: []const u8,
};

/// Long-lived Zig 0.17 Build System Protocol (`zig build --listen=-`) session.
///
/// Encapsulates all process, framing, and `std.Build.Configuration` state behind
/// a narrow facade so internal data structures cannot be mutated directly.
pub const PersistentSession = struct {
    impl: SessionImpl,

    pub fn start(
        gpa: Allocator,
        io: Io,
        zig_exe: []const u8,
        project_dir: []const u8,
        options: SessionOptions,
    ) !PersistentSession {
        return .{ .impl = try SessionImpl.start(gpa, io, zig_exe, project_dir, options) };
    }

    pub fn deinit(self: *PersistentSession) void {
        self.impl.deinit();
        self.* = undefined;
    }

    pub fn restart(self: *PersistentSession) !void {
        try self.impl.restart();
    }

    pub fn isConfigured(self: *const PersistentSession) bool {
        return self.impl.isConfigured();
    }

    pub fn isWatching(self: *const PersistentSession) bool {
        return self.impl.isWatching();
    }

    pub fn watchSupported(self: *const PersistentSession) bool {
        return self.impl.watchSupported();
    }

    pub fn configDiagnostics(self: *const PersistentSession) []const CompilerDiagnostic {
        return self.impl.configDiagnostics();
    }

    pub fn lastStderr(self: *const PersistentSession) []const u8 {
        return self.impl.last_stderr;
    }

    pub fn moduleSlice(self: *const PersistentSession) []const ModuleInfo {
        return self.impl.modules.items;
    }

    pub fn scopedImportSlice(self: *const PersistentSession) []const ScopedModuleImport {
        return self.impl.scoped_imports.items;
    }

    pub fn inMemoryModuleSlice(self: *const PersistentSession) []const InMemoryModule {
        return self.impl.in_memory_modules.items;
    }

    pub fn availableOptionSlice(self: *const PersistentSession) []const AvailableOptionInfo {
        return self.impl.available_options;
    }

    pub fn hasUnwarmedGeneratedSteps(self: *const PersistentSession) bool {
        return self.impl.hasUnwarmedGeneratedSteps();
    }

    pub fn warmGeneratedSteps(self: *PersistentSession) !RunResult {
        return self.impl.warmGeneratedSteps();
    }

    pub fn generatedFilePath(self: *const PersistentSession, index: Configuration.GeneratedFileIndex) ?[]const u8 {
        return self.impl.generated_files.get(index);
    }

    pub fn findStep(self: *const PersistentSession, name: []const u8) ?Configuration.Step.Index {
        return self.impl.findStep(name);
    }

    pub fn run(self: *PersistentSession, target: RunTarget) !RunResult {
        return self.impl.run(target);
    }

    pub fn startWatch(self: *PersistentSession, target: WatchTarget) !void {
        try self.impl.startWatch(target);
    }

    pub fn nextWatchEvent(self: *PersistentSession) !?WatchEvent {
        return self.impl.nextWatchEvent();
    }
};

const SessionImpl = struct {
    gpa: Allocator,
    io: Io,
    zig_exe: []u8,
    project_dir: []u8,
    local_cache_dir: []u8,
    local_cache_explicit: bool = false,
    zig_lib_dir: ?[]u8 = null,
    global_cache_dir: ?[]u8 = null,
    check_step_name: ?[]u8 = null,
    build_args: [][]u8 = &.{},
    config_timeout_ms: u32 = 60_000,
    step_timeout_ms: u32 = 120_000,
    shutdown_timeout_ms: u32 = 500,
    abort_flag: ?*const std.atomic.Value(bool) = null,
    failure_stderr_out: ?*?[]u8 = null,
    last_stderr: []u8 = &.{},
    env_probed: bool = false,

    state: SessionState = .closed,

    default_step: ?Configuration.Step.Index = null,
    check_step: ?Configuration.Step.Index = null,
    test_step: ?Configuration.Step.Index = null,
    fallback_compile_steps: []Configuration.Step.Index = &.{},
    steps: []StepInfo = &.{},
    all_step_names: [][]u8 = &.{},
    modules: std.ArrayList(ModuleInfo) = .empty,
    module_indices: std.StringHashMapUnmanaged(usize) = .empty,
    scoped_imports: std.ArrayList(ScopedModuleImport) = .empty,
    scoped_import_indices: std.HashMapUnmanaged(ScopedImportKey, usize, ScopedImportKey.Context, std.hash_map.default_max_load_percentage) = .empty,
    in_memory_modules: std.ArrayList(InMemoryModule) = .empty,
    available_options: []AvailableOptionInfo = &.{},
    generated_modules: std.ArrayList(GeneratedModuleSpec) = .empty,
    generated_scoped_imports: std.ArrayList(GeneratedScopedImportSpec) = .empty,
    generated_producers: std.AutoHashMapUnmanaged(Configuration.GeneratedFileIndex, Configuration.Step.Index) = .empty,
    generated_files: std.AutoHashMapUnmanaged(Configuration.GeneratedFileIndex, []u8) = .empty,
    watch_acc: BuildAccumulator = .{},

    fn start(
        gpa: Allocator,
        io: Io,
        zig_exe: []const u8,
        project_dir: []const u8,
        options: SessionOptions,
    ) !SessionImpl {
        var self: SessionImpl = blk: {
            const zig_exe_owned = try gpa.dupe(u8, zig_exe);
            errdefer gpa.free(zig_exe_owned);

            const project_dir_owned = try gpa.dupe(u8, project_dir);
            errdefer gpa.free(project_dir_owned);

            const local_cache_owned = if (options.local_cache_dir) |d|
                try gpa.dupe(u8, d)
            else
                try std.Io.Dir.path.resolve(gpa, &.{ project_dir, ".zig-cache" });
            errdefer gpa.free(local_cache_owned);

            const zig_lib_owned: ?[]u8 = if (options.zig_lib_dir) |d| try gpa.dupe(u8, d) else null;
            errdefer if (zig_lib_owned) |d| gpa.free(d);

            const global_cache_owned: ?[]u8 = if (options.global_cache_dir) |d| try gpa.dupe(u8, d) else null;
            errdefer if (global_cache_owned) |d| gpa.free(d);

            const check_step_name_owned: ?[]u8 = if (options.check_step_name) |s|
                (if (s.len > 0) try gpa.dupe(u8, s) else null)
            else
                null;
            errdefer if (check_step_name_owned) |s| gpa.free(s);

            const build_args_owned: [][]u8 = if (options.build_args.len == 0) &.{} else args_blk: {
                const list = try gpa.alloc([]u8, options.build_args.len);
                var filled: usize = 0;
                errdefer {
                    for (list[0..filled]) |a| gpa.free(a);
                    gpa.free(list);
                }
                for (options.build_args, 0..) |arg, i| {
                    list[i] = try gpa.dupe(u8, arg);
                    filled = i + 1;
                }
                break :args_blk list;
            };
            errdefer {
                for (build_args_owned) |a| gpa.free(a);
                if (build_args_owned.len > 0) gpa.free(build_args_owned);
            }

            break :blk .{
                .gpa = gpa,
                .io = io,
                .zig_exe = zig_exe_owned,
                .project_dir = project_dir_owned,
                .local_cache_dir = local_cache_owned,
                .local_cache_explicit = options.local_cache_dir != null,
                .zig_lib_dir = zig_lib_owned,
                .global_cache_dir = global_cache_owned,
                .check_step_name = check_step_name_owned,
                .build_args = build_args_owned,
                .config_timeout_ms = options.config_timeout_ms,
                .step_timeout_ms = options.step_timeout_ms,
                .shutdown_timeout_ms = options.shutdown_timeout_ms,
                .abort_flag = options.abort_flag,
                .failure_stderr_out = options.failure_stderr_out,
            };
        };
        errdefer self.deinit();

        try self.spawnAndConfigure();
        self.failure_stderr_out = null;
        return self;
    }

    fn clearLastStderr(self: *SessionImpl) void {
        if (self.last_stderr.len > 0) {
            self.gpa.free(self.last_stderr);
            self.last_stderr = &.{};
        }
    }

    fn deinit(self: *SessionImpl) void {
        self.closeProcess(true);
        self.clearConfigState();
        if (self.failure_stderr_out) |out_ptr| {
            if (self.last_stderr.len > 0 and out_ptr.* == null) {
                out_ptr.* = self.last_stderr;
                self.last_stderr = &.{};
            }
        }
        self.clearLastStderr();
        self.gpa.free(self.zig_exe);
        self.gpa.free(self.project_dir);
        self.gpa.free(self.local_cache_dir);
        if (self.zig_lib_dir) |d| self.gpa.free(d);
        if (self.global_cache_dir) |d| self.gpa.free(d);
        if (self.check_step_name) |s| self.gpa.free(s);
        for (self.build_args) |a| self.gpa.free(a);
        if (self.build_args.len > 0) self.gpa.free(self.build_args);
        self.* = undefined;
    }

    fn restart(self: *SessionImpl) !void {
        self.closeProcess(true);
        self.clearConfigState();
        try self.spawnAndConfigure();
    }

    fn isConfigured(self: *const SessionImpl) bool {
        return switch (self.state) {
            .ready, .watching => true,
            .closed, .config_failed => false,
        };
    }

    fn isWatching(self: *const SessionImpl) bool {
        return self.state == .watching;
    }

    fn watchSupported(self: *const SessionImpl) bool {
        return switch (self.state) {
            .ready, .watching => |proc| proc.watch_supported,
            .closed, .config_failed => false,
        };
    }

    fn configDiagnostics(self: *const SessionImpl) []const CompilerDiagnostic {
        return switch (self.state) {
            .config_failed => |diags| diags,
            else => &.{},
        };
    }

    fn basePaths(self: *const SessionImpl) BasePaths {
        return .{
            .cwd = self.project_dir,
            .build_root = self.project_dir,
            .local_cache = self.local_cache_dir,
            .global_cache = self.global_cache_dir,
            .zig_lib = self.zig_lib_dir,
        };
    }

    fn hasUnwarmedGeneratedSteps(self: *const SessionImpl) bool {
        for (self.generated_modules.items) |spec| {
            if (self.generated_files.contains(spec.index)) continue;
            if (self.generated_producers.contains(spec.index)) return true;
        }
        for (self.generated_scoped_imports.items) |spec| {
            if (self.generated_files.contains(spec.index)) continue;
            if (self.generated_producers.contains(spec.index)) return true;
        }
        return false;
    }

    fn warmGeneratedSteps(self: *SessionImpl) !RunResult {
        switch (self.state) {
            .ready => {},
            .watching => return error.AlreadyWatching,
            .closed, .config_failed => return error.SessionNotAlive,
        }

        var steps_to_run: std.ArrayList(Configuration.Step.Index) = .empty;
        defer steps_to_run.deinit(self.gpa);
        var seen: std.AutoHashMapUnmanaged(Configuration.Step.Index, void) = .empty;
        defer seen.deinit(self.gpa);

        const addProducer = struct {
            fn call(
                s: *const SessionImpl,
                idx: Configuration.GeneratedFileIndex,
                seen_map: *std.AutoHashMapUnmanaged(Configuration.Step.Index, void),
                out_steps: *std.ArrayList(Configuration.Step.Index),
            ) !void {
                if (s.generated_files.contains(idx)) return;
                const producer_step = s.generated_producers.get(idx) orelse return;
                if (!seen_map.contains(producer_step)) {
                    try seen_map.put(s.gpa, producer_step, {});
                    try out_steps.append(s.gpa, producer_step);
                }
            }
        }.call;

        for (self.generated_modules.items) |spec| try addProducer(self, spec.index, &seen, &steps_to_run);
        for (self.generated_scoped_imports.items) |spec| try addProducer(self, spec.index, &seen, &steps_to_run);

        if (steps_to_run.items.len == 0) return .{};
        return self.runSteps(steps_to_run.items);
    }

    fn findStep(self: *const SessionImpl, name: []const u8) ?Configuration.Step.Index {
        for (self.steps) |s| {
            if (std.mem.eql(u8, s.name, name)) return s.index;
        }
        return null;
    }

    fn stepName(self: *const SessionImpl, index: Configuration.Step.Index) []const u8 {
        const raw: usize = @backingInt(index);
        if (raw < self.all_step_names.len) return self.all_step_names[raw];
        return "";
    }

    fn resolveTargetSteps(
        self: *const SessionImpl,
        target: RunTarget,
        single_buf: *[1]Configuration.Step.Index,
    ) error{ NoCheckStep, NoTestStep, StepNotFound }![]const Configuration.Step.Index {
        switch (target) {
            .inspect_only => return &.{},
            .check => {
                if (self.check_step_name) |custom_name| {
                    if (self.findStep(custom_name)) |idx| {
                        single_buf[0] = idx;
                        return single_buf[0..1];
                    }
                }
                if (self.check_step) |idx| {
                    single_buf[0] = idx;
                    return single_buf[0..1];
                }
                if (self.fallback_compile_steps.len > 0) {
                    return self.fallback_compile_steps;
                }
                if (self.default_step) |idx| {
                    single_buf[0] = idx;
                    return single_buf[0..1];
                }
                return error.NoCheckStep;
            },
            .@"test" => {
                const idx = self.test_step orelse return error.NoTestStep;
                single_buf[0] = idx;
                return single_buf[0..1];
            },
            .named => |name| {
                const idx = self.findStep(name) orelse return error.StepNotFound;
                single_buf[0] = idx;
                return single_buf[0..1];
            },
        }
    }

    fn run(self: *SessionImpl, target: RunTarget) !RunResult {
        switch (self.state) {
            .ready => {},
            .watching => return error.AlreadyWatching,
            .closed, .config_failed => return error.SessionNotAlive,
        }
        if (target == .inspect_only) return .{};
        var single_buf: [1]Configuration.Step.Index = undefined;
        const targets = try self.resolveTargetSteps(target, &single_buf);
        if (targets.len == 0) return .{};
        return self.runSteps(targets);
    }

    fn startWatch(self: *SessionImpl, target: WatchTarget) !void {
        const proc = switch (self.state) {
            .ready => |p| p,
            .watching => return error.AlreadyWatching,
            .closed, .config_failed => return error.SessionNotAlive,
        };
        if (!proc.watch_supported) return error.WatchNotSupported;

        var single_buf: [1]Configuration.Step.Index = undefined;
        const targets = try self.resolveTargetSteps(target.toRunTarget(), &single_buf);
        if (targets.len == 0) return error.NoCheckStep;

        const client = proc.zigClient();
        client.serveBuildSteps(targets, .{ .watch = true }) catch |err| {
            self.closeProcess(false);
            return err;
        };
        self.watch_acc.reset(self.gpa);
        self.state = .{ .watching = proc };
    }

    fn nextWatchEvent(self: *SessionImpl) !?WatchEvent {
        const proc = switch (self.state) {
            .watching => |p| p,
            .ready => return error.NotWatching,
            .closed, .config_failed => return null,
        };

        while (true) {
            const frame = self.readFrame(proc, 0) catch |err| switch (err) {
                error.EndOfStream => {
                    self.closeProcess(false);
                    return null;
                },
                else => {
                    self.closeProcess(false);
                    return err;
                },
            };
            const body_len = frame.body.len;
            const maybe_ev = self.processWatchFrame(frame.tag, frame.body) catch |err| {
                self.closeProcess(false);
                return err;
            };
            // Only toss from `proc` if `processWatchFrame` did not destroy `proc`.
            switch (self.state) {
                .ready, .watching => |alive_proc| alive_proc.stdoutReader().toss(body_len),
                .closed, .config_failed => {},
            }
            if (maybe_ev) |ev| return ev;
        }
    }

    fn computeStepTimeout(self: *const SessionImpl, start_ts: Io.Timestamp, timeout_ms: u32) error{ Canceled, Timeout }!Io.Timeout {
        if (self.abort_flag) |af| {
            if (af.load(.acquire)) return error.Canceled;
        }
        if (timeout_ms == 0) {
            if (self.abort_flag != null) {
                return .{ .deadline = .fromNow(self.io, .{ .raw = .fromMilliseconds(100), .clock = .awake }) };
            }
            return .none;
        }
        const now = Io.Timestamp.now(self.io, .awake);
        const elapsed_ns = start_ts.durationTo(now).nanoseconds;
        const elapsed_ms: u64 = if (elapsed_ns > 0) @intCast(@divTrunc(elapsed_ns, 1_000_000)) else 0;
        if (elapsed_ms >= timeout_ms) return error.Timeout;
        const rem_ms: u32 = timeout_ms - @as(u32, @intCast(elapsed_ms));
        const slice_ms: u32 = if (self.abort_flag != null) @min(rem_ms, 100) else rem_ms;
        return .{ .deadline = .fromNow(self.io, .{ .raw = .fromMilliseconds(slice_ms), .clock = .awake }) };
    }

    fn drainTrailingStderrOnEof(self: *SessionImpl, proc: *ActiveProcess) void {
        proc.drainStderr();
        if (proc.multi_reader.streams.contexts()[1].err != null) return;
        const tail_timeout: Io.Timeout = .{ .deadline = .fromNow(self.io, .{ .raw = .fromMilliseconds(25), .clock = .awake }) };
        while (proc.multi_reader.streams.contexts()[1].err == null) {
            proc.multi_reader.fill(256, tail_timeout) catch break;
            proc.drainStderr();
        }
    }

    /// Zero-copy bounded BSP frame reader over `MultiReader` (stdout + stderr).
    /// Returns a slice directly into `stdout_r.buffered()`; caller must toss `frame.body.len`
    /// before the next `readFrame` (unless the process is closed first).
    fn readFrame(self: *SessionImpl, proc: *ActiveProcess, timeout_ms: u32) !ReceivedFrame {
        const stdout_r = proc.stdoutReader();
        const hdr_size = @sizeOf(ZigServer.Message.Header);
        const start_ts = Io.Timestamp.now(self.io, .awake);

        while (stdout_r.bufferedLen() < hdr_size) {
            proc.drainStderr();
            if (proc.multi_reader.streams.contexts()[0].err) |e| {
                if (e == error.EndOfStream) self.drainTrailingStderrOnEof(proc);
                return e;
            }
            if (proc.multi_reader.streams.contexts()[1].err) |e| {
                if (e != error.EndOfStream) return e;
            }
            const step_timeout = try self.computeStepTimeout(start_ts, timeout_ms);
            const chunk = @min(hdr_size - stdout_r.bufferedLen(), multi_reader_fill_chunk);
            proc.multi_reader.fill(chunk, step_timeout) catch |err| {
                if (err == error.Timeout and self.abort_flag != null) continue;
                if (err == error.EndOfStream) self.drainTrailingStderrOnEof(proc);
                return err;
            };
            proc.drainStderr();
        }
        const hdr = stdout_r.takeStruct(ZigServer.Message.Header, .little) catch unreachable;
        if (hdr.bytes_len > max_bsp_frame_bytes) return error.FrameTooLarge;

        while (stdout_r.bufferedLen() < hdr.bytes_len) {
            proc.drainStderr();
            if (proc.multi_reader.streams.contexts()[0].err) |e| {
                if (e == error.EndOfStream) self.drainTrailingStderrOnEof(proc);
                return e;
            }
            if (proc.multi_reader.streams.contexts()[1].err) |e| {
                if (e != error.EndOfStream) return e;
            }
            const step_timeout = try self.computeStepTimeout(start_ts, timeout_ms);
            const chunk = @min(hdr.bytes_len - stdout_r.bufferedLen(), multi_reader_fill_chunk);
            proc.multi_reader.fill(chunk, step_timeout) catch |err| {
                if (err == error.Timeout and self.abort_flag != null) continue;
                if (err == error.EndOfStream) self.drainTrailingStderrOnEof(proc);
                return err;
            };
            proc.drainStderr();
        }

        return .{ .tag = hdr.tag, .body = stdout_r.buffered()[0..hdr.bytes_len] };
    }

    fn decodeAndStoreConfigFailed(self: *SessionImpl, body: []const u8) ![]CompilerDiagnostic {
        var eb = try safeAllocErrorBundle(self.gpa, body);
        defer eb.deinit(self.gpa);

        var cfg_diags: std.ArrayList(CompilerDiagnostic) = .empty;
        errdefer {
            for (cfg_diags.items) |*d| d.deinit(self.gpa);
            cfg_diags.deinit(self.gpa);
        }
        try appendErrorBundleDiagnostics(self.gpa, self.project_dir, eb, &cfg_diags);
        try deduplicateDiagnostics(self.gpa, &cfg_diags);
        return try cfg_diags.toOwnedSlice(self.gpa);
    }

    /// Decodes a single BSP message frame during watch mode, updating internal
    /// session/accumulator state and returning a `WatchEvent` when user-visible.
    fn processWatchFrame(
        self: *SessionImpl,
        tag: ZigServer.Message.Tag,
        body: []const u8,
    ) !?WatchEvent {
        switch (tag) {
            .bsp_build_started => {
                self.watch_acc.reset(self.gpa);
                self.watch_acc.build_start = Io.Timestamp.now(self.io, .awake);
                return .build_started;
            },

            .bsp_step_started => {
                try self.watch_acc.recordStepStarted(self.gpa, self.io, body);
                return null;
            },

            .bsp_step_completed => {
                const ev = (try self.watch_acc.recordStepCompleted(self, body, true)).?;
                return .{ .step_completed = ev };
            },

            .bsp_build_completed => {
                const rr = try self.watch_acc.finishBuild(self.gpa, self.io);
                return .{ .build_completed = rr };
            },

            .bsp_configuration => {
                const rel_cfg = std.mem.trimEnd(u8, body, "\x00");
                if (self.state == .watching) {
                    self.state = .{ .ready = self.state.watching };
                }
                try self.handleConfigurationMessage(rel_cfg);
                return .configuration_updated;
            },

            .bsp_configuration_failed => {
                const stored_diags = try self.decodeAndStoreConfigFailed(body);
                errdefer {
                    for (stored_diags) |*d| d.deinit(self.gpa);
                    if (stored_diags.len > 0) self.gpa.free(stored_diags);
                }
                const event_diags = try cloneDiagnostics(self.gpa, stored_diags);
                self.closeProcess(false);
                self.clearConfigState();
                self.state = .{ .config_failed = stored_diags };
                return .{ .configuration_failed = event_diags };
            },

            else => return null,
        }
    }

    /// Executes one or more build steps over the live BSP connection, collecting
    /// enriched diagnostics, step timings, and newly resolved `GeneratedFile` paths.
    fn runSteps(self: *SessionImpl, step_indices: []const Configuration.Step.Index) !RunResult {
        const proc = switch (self.state) {
            .ready => |p| p,
            .watching => return error.AlreadyWatching,
            .closed, .config_failed => return error.SessionNotAlive,
        };

        proc.resetStderr();
        self.clearLastStderr();

        const client = proc.zigClient();
        client.serveBuildSteps(step_indices, .{ .watch = false }) catch |err| {
            self.closeProcess(false);
            return err;
        };

        var acc: BuildAccumulator = .{ .build_start = Io.Timestamp.now(self.io, .awake) };
        defer acc.deinit(self.gpa);

        errdefer self.closeProcess(false);

        while (true) {
            const frame = self.readFrame(proc, self.step_timeout_ms) catch |err| switch (err) {
                error.EndOfStream => return error.SessionClosed,
                else => return err,
            };
            const body_len = frame.body.len;

            switch (frame.tag) {
                .bsp_build_started => {
                    acc.build_start = Io.Timestamp.now(self.io, .awake);
                    proc.stdoutReader().toss(body_len);
                },

                .bsp_step_started => {
                    try acc.recordStepStarted(self.gpa, self.io, frame.body);
                    proc.stdoutReader().toss(body_len);
                },

                .bsp_step_completed => {
                    _ = try acc.recordStepCompleted(self, frame.body, false);
                    proc.stdoutReader().toss(body_len);
                },

                .bsp_build_completed => {
                    proc.stdoutReader().toss(body_len);
                    break;
                },

                .bsp_configuration => {
                    const rel_cfg = std.mem.trimEnd(u8, frame.body, "\x00");
                    try self.handleConfigurationMessage(rel_cfg);
                    proc.stdoutReader().toss(body_len);
                    acc.modules_updated = true;
                    // Reconfiguration preempted the requested build steps; report explicitly.
                    return error.ConfigurationChanged;
                },

                .bsp_configuration_failed => {
                    const stored_diags = try self.decodeAndStoreConfigFailed(frame.body);
                    errdefer {
                        for (stored_diags) |*d| d.deinit(self.gpa);
                        if (stored_diags.len > 0) self.gpa.free(stored_diags);
                    }
                    const run_diags = try cloneDiagnostics(self.gpa, stored_diags);
                    errdefer {
                        for (run_diags) |*d| d.deinit(self.gpa);
                        if (run_diags.len > 0) self.gpa.free(run_diags);
                    }
                    const stderr_copy = try proc.takeStderrTrimmedAlloc(self.gpa);
                    errdefer if (stderr_copy.len > 0) self.gpa.free(stderr_copy);
                    self.closeProcess(false);
                    self.clearConfigState();
                    self.state = .{ .config_failed = stored_diags };
                    var summary = acc.summary;
                    summary.steps_failed += 1;
                    return .{
                        .diagnostics = run_diags,
                        .summary = summary,
                        .modules_updated = acc.modules_updated,
                        .stderr = stderr_copy,
                    };
                },

                else => {
                    proc.stdoutReader().toss(body_len);
                },
            }
        }

        if (acc.summary.steps_failed > 0 and acc.diags.items.len == 0 and proc.stderr_len == 0) {
            const short_timeout: Io.Timeout = .{ .deadline = .fromNow(self.io, .{ .raw = .fromMilliseconds(15), .clock = .awake }) };
            proc.multi_reader.fill(1, short_timeout) catch {};
            proc.drainStderr();
        }
        var out_res = try acc.finishBuild(self.gpa, self.io);
        errdefer out_res.deinit(self.gpa);
        out_res.stderr = try proc.takeStderrTrimmedAlloc(self.gpa);
        return out_res;
    }

    fn spawnAndConfigure(self: *SessionImpl) !void {
        self.clearLastStderr();
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        try argv.ensureTotalCapacity(self.gpa, 3 + self.build_args.len);
        argv.appendAssumeCapacity(self.zig_exe);
        argv.appendAssumeCapacity("build");
        argv.appendAssumeCapacity("--listen=-");
        for (self.build_args) |arg| argv.appendAssumeCapacity(arg);

        var child = try std.process.spawn(self.io, .{
            .argv = argv.items,
            .cwd = .{ .path = self.project_dir },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        const proc = ActiveProcess.create(self.gpa, self.io, child) catch |err| {
            child.kill(self.io);
            return err;
        };
        self.state = .{ .ready = proc };
        errdefer self.closeProcess(false);

        var saw_handshake = false;

        while (true) {
            const frame = self.readFrame(proc, self.config_timeout_ms) catch |err| switch (err) {
                error.EndOfStream => return error.UnexpectedBspEof,
                else => return err,
            };
            const body_len = frame.body.len;

            switch (frame.tag) {
                .bsp_handshake => {
                    const hs = try decodeHandshake(frame.body);
                    proc.watch_supported = hs.watch_supported;
                    saw_handshake = true;
                    proc.stdoutReader().toss(body_len);
                },

                .bsp_configuration => {
                    if (!saw_handshake) return error.MissingHandshake;
                    const rel_cfg = std.mem.trimEnd(u8, frame.body, "\x00");
                    try self.handleConfigurationMessage(rel_cfg);
                    proc.stdoutReader().toss(body_len);
                    break;
                },

                .bsp_configuration_failed => {
                    const stored_diags = try self.decodeAndStoreConfigFailed(frame.body);
                    self.closeProcess(false);
                    self.clearConfigState();
                    self.state = .{ .config_failed = stored_diags };
                    break;
                },

                else => {
                    proc.stdoutReader().toss(body_len);
                },
            }
        }
    }

    fn handleConfigurationMessage(self: *SessionImpl, rel_cfg: []const u8) !void {
        const abs_cfg = try std.Io.Dir.path.resolve(self.gpa, &.{ self.project_dir, rel_cfg });
        defer self.gpa.free(abs_cfg);

        // If the caller did not pin `local_cache_dir`, infer it from `<local_cache>/b/<hash>/configuration`.
        if (!self.local_cache_explicit) {
            if (inferLocalCacheFromConfigPath(abs_cfg)) |inferred| {
                const duped = try self.gpa.dupe(u8, inferred);
                self.gpa.free(self.local_cache_dir);
                self.local_cache_dir = duped;
            }
        }

        try self.loadConfigurationFile(abs_cfg);
    }

    fn loadConfigurationFile(self: *SessionImpl, cfg_path: []const u8) !void {
        self.clearConfigState();
        errdefer self.clearConfigState();

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const file = try Io.Dir.cwd().openFile(self.io, cfg_path, .{});
        defer file.close(self.io);

        const cfg = try Configuration.loadFile(arena, self.io, file);
        self.default_step = cfg.default_step;

        const all_names = try self.gpa.alloc([]u8, cfg.steps.len);
        var names_filled: usize = 0;
        errdefer {
            for (all_names[0..names_filled]) |n| self.gpa.free(n);
            self.gpa.free(all_names);
        }

        var steps_list: std.ArrayList(StepInfo) = .empty;
        errdefer {
            for (steps_list.items) |s| {
                self.gpa.free(s.name);
                self.gpa.free(s.description);
            }
            steps_list.deinit(self.gpa);
        }

        var seen_gen_mods: std.StringHashMapUnmanaged(void) = .empty;
        defer seen_gen_mods.deinit(arena);

        var seen_gen_scoped: std.HashMapUnmanaged(ScopedImportKey, void, ScopedImportKey.Context, std.hash_map.default_max_load_percentage) = .empty;
        defer seen_gen_scoped.deinit(arena);

        var expanded_mods: std.AutoHashMapUnmanaged(Configuration.Module.Index, void) = .empty;
        defer expanded_mods.deinit(arena);

        var pkg_by_prefix: std.StringHashMapUnmanaged(DiscoveredPackage) = .empty;
        defer pkg_by_prefix.deinit(arena);

        var options_contents: std.AutoHashMapUnmanaged(Configuration.GeneratedFileIndex, []const u8) = .empty;
        defer options_contents.deinit(arena);

        for (cfg.steps, 0..) |step, raw_idx| {
            const step_idx: Configuration.Step.Index = @fromBackingInt(@as(u32, @intCast(raw_idx)));
            const step_name = step.name.slice(&cfg);
            all_names[raw_idx] = try self.gpa.dupe(u8, step_name);
            names_filled = raw_idx + 1;

            try self.recordPackage(arena, &cfg, step.owner, &pkg_by_prefix);

            const tag = step.flags(&cfg).tag;
            switch (tag) {
                .top_level => {
                    const tl = step.extended.cast(&cfg, Configuration.Step.TopLevel) orelse return error.InvalidConfiguration;
                    const desc = tl.description.slice(&cfg);
                    if (std.mem.eql(u8, step_name, "check")) self.check_step = step_idx;
                    if (std.mem.eql(u8, step_name, "test")) self.test_step = step_idx;
                    const name_dup = try self.gpa.dupe(u8, step_name);
                    errdefer self.gpa.free(name_dup);
                    const desc_dup = try self.gpa.dupe(u8, desc);
                    errdefer self.gpa.free(desc_dup);
                    try steps_list.append(self.gpa, .{
                        .index = step_idx,
                        .name = name_dup,
                        .description = desc_dup,
                    });
                },
                .options => {
                    const opt = step.extended.cast(&cfg, Configuration.Step.Options) orelse return error.InvalidConfiguration;
                    try options_contents.put(arena, opt.generated_file, opt.contents.slice(&cfg));
                },
                .translate_c => {
                    const tc = step.extended.cast(&cfg, Configuration.Step.TranslateC) orelse return error.InvalidConfiguration;
                    try self.generated_producers.put(self.gpa, tc.output_file, step_idx);
                },
                .write_file => {
                    const wf = step.extended.cast(&cfg, Configuration.Step.WriteFile) orelse return error.InvalidConfiguration;
                    try self.generated_producers.put(self.gpa, wf.generated_directory, step_idx);
                },
                .run => {
                    const run_step = step.extended.cast(&cfg, Configuration.Step.Run) orelse return error.InvalidConfiguration;
                    if (run_step.captured_stdout.value) |cs| {
                        try self.generated_producers.put(self.gpa, cs.generated_file, step_idx);
                    }
                    if (run_step.captured_stderr.value) |cs| {
                        try self.generated_producers.put(self.gpa, cs.generated_file, step_idx);
                    }
                    for (run_step.args.slice) |arg_idx| {
                        const arg = arg_idx.get(&cfg);
                        if (arg.generated.value) |gf| {
                            try self.generated_producers.put(self.gpa, gf, step_idx);
                        }
                    }
                },
                .config_header => {
                    const ch = step.extended.cast(&cfg, Configuration.Step.ConfigHeader) orelse return error.InvalidConfiguration;
                    try self.generated_producers.put(self.gpa, ch.generated_dir, step_idx);
                },
                .compile => {
                    const compile = step.extended.cast(&cfg, Configuration.Step.Compile) orelse return error.InvalidConfiguration;
                    // Only `import_table` entries represent `@import("<name>")` edges;
                    // `compile.root_name` is the artifact name (e.g. "zls" exe or "test"), not an import alias.
                    try self.collectModuleGraph(
                        arena,
                        &cfg,
                        null,
                        null,
                        compile.root_module,
                        &seen_gen_mods,
                        &seen_gen_scoped,
                        &expanded_mods,
                        &pkg_by_prefix,
                        0,
                    );
                },
                else => {},
            }
        }

        // Populate cold-start in-memory modules from `Step.Options.contents` (zero build execution!).
        try self.populateInMemoryOptionsModules(arena, &options_contents);

        // Extract `cfg.available_options` metadata for CLI `--check` & tooling.
        const avail_opts = try extractAvailableOptions(self.gpa, &cfg);
        errdefer {
            for (avail_opts) |*ao| ao.deinit(self.gpa);
            if (avail_opts.len > 0) self.gpa.free(avail_opts);
        }

        try self.extractBuildZigDependencies(arena, &pkg_by_prefix);

        // Collect reachable `.compile` steps from `default_step` (falling back to all
        // `.compile` steps) so projects without a manual `"check"` step can run compile
        // diagnostics directly without executing `install` artifact copies.
        const fallback_compiles = try collectFallbackCompileSteps(self.gpa, arena, &cfg);
        errdefer if (fallback_compiles.len > 0) self.gpa.free(fallback_compiles);

        const owned_steps = try steps_list.toOwnedSlice(self.gpa);
        self.fallback_compile_steps = fallback_compiles;
        self.available_options = avail_opts;
        self.all_step_names = all_names;
        self.steps = owned_steps;
    }

    fn populateInMemoryOptionsModules(
        self: *SessionImpl,
        arena: Allocator,
        options_contents: *const std.AutoHashMapUnmanaged(Configuration.GeneratedFileIndex, []const u8),
    ) !void {
        if (options_contents.count() == 0) return;

        var seen_virtual_paths: std.StringHashMapUnmanaged(void) = .empty;
        defer seen_virtual_paths.deinit(arena);

        // 1. Global generated module entries
        for (self.generated_modules.items) |spec| {
            if (spec.up != 0 or spec.sub_path.len != 0) continue;
            const contents = options_contents.get(spec.index) orelse continue;
            const vpath = try self.formatOptionsVirtualPath(self.gpa, spec.index, spec.name);
            errdefer self.gpa.free(vpath);

            if (!seen_virtual_paths.contains(vpath)) {
                const name_copy = try self.gpa.dupe(u8, spec.name);
                errdefer self.gpa.free(name_copy);
                const src_copy = try self.gpa.dupe(u8, contents);
                errdefer self.gpa.free(src_copy);

                try self.in_memory_modules.ensureUnusedCapacity(self.gpa, 1);
                try seen_virtual_paths.put(arena, vpath, {});
                self.materializeOptionsFile(vpath, contents);
                self.in_memory_modules.appendAssumeCapacity(.{
                    .name = name_copy,
                    .virtual_path = vpath,
                    .source = src_copy,
                });
            } else {
                self.gpa.free(vpath);
            }
        }

        // 2. Scoped generated imports (e.g. `db` vs `mysql` having distinct `build_options`)
        for (self.generated_scoped_imports.items) |spec| {
            if (spec.up != 0 or spec.sub_path.len != 0) continue;
            const contents = options_contents.get(spec.index) orelse continue;
            const vpath = try self.formatOptionsVirtualPath(self.gpa, spec.index, spec.import_name);
            errdefer self.gpa.free(vpath);

            // Wire the scoped edge immediately to the virtual path; later `bsp_step_completed`
            // will transparently upgrade it to the on-disk cache path if a build runs.
            const scoped_target = try self.gpa.dupe(u8, vpath);
            _ = try self.upsertScopedImport(spec.owner_root_path, spec.import_name, scoped_target);

            if (!seen_virtual_paths.contains(vpath)) {
                const name_copy = try self.gpa.dupe(u8, spec.import_name);
                errdefer self.gpa.free(name_copy);
                const src_copy = try self.gpa.dupe(u8, contents);
                errdefer self.gpa.free(src_copy);

                try self.in_memory_modules.ensureUnusedCapacity(self.gpa, 1);
                try seen_virtual_paths.put(arena, vpath, {});
                self.materializeOptionsFile(vpath, contents);
                self.in_memory_modules.appendAssumeCapacity(.{
                    .name = name_copy,
                    .virtual_path = vpath,
                    .source = src_copy,
                });
            } else {
                self.gpa.free(vpath);
            }
        }
    }

    fn formatOptionsVirtualPath(
        self: *const SessionImpl,
        gpa: Allocator,
        index: Configuration.GeneratedFileIndex,
        mod_name: []const u8,
    ) ![]u8 {
        const safe_name = try gpa.alloc(u8, mod_name.len);
        defer gpa.free(safe_name);
        for (mod_name, 0..) |c, i| {
            safe_name[i] = if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') c else '_';
        }
        const fname = try gpa.print("{d}-{s}.zig", .{ @backingInt(index), safe_name });
        defer gpa.free(fname);
        return try std.Io.Dir.path.resolve(gpa, &.{ self.local_cache_dir, "bsp-options", fname });
    }

    /// Materializes `Step.Options.contents` into `<local_cache_dir>/bsp-options/`
    /// so LSP clients opening `file://` targets from `definition`/`typeDefinition`
    /// find a real on-disk file immediately on cold start (without running any build step).
    /// Skips writing when identical bytes are already on disk; falls back to in-memory-only
    /// mode if the cache directory is not writable.
    fn materializeOptionsFile(self: *const SessionImpl, vpath: []const u8, contents: []const u8) void {
        if (Io.Dir.cwd().readFileAlloc(self.io, vpath, self.gpa, .limited(16 * 1024 * 1024))) |existing| {
            defer self.gpa.free(existing);
            if (std.mem.eql(u8, existing, contents)) return;
        } else |_| {}

        if (std.Io.Dir.path.dirname(vpath)) |dir| {
            Io.Dir.cwd().createDirPath(self.io, dir) catch return;
        }
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = vpath, .data = contents }) catch return;
    }

    fn recordPackage(
        self: *SessionImpl,
        arena: Allocator,
        cfg: *const Configuration,
        pkg_idx: Configuration.Package.Index,
        pkg_by_prefix: *std.StringHashMapUnmanaged(DiscoveredPackage),
    ) !void {
        const pkg = pkg_idx.get(cfg) orelse return;
        const dep_prefix = pkg.dep_prefix.slice(cfg);
        if (dep_prefix.len == 0 or pkg_by_prefix.contains(dep_prefix)) return;

        const raw_root = pkg.root_path.slice(cfg);
        if (raw_root.len == 0) return;

        const abs_root = if (std.Io.Dir.path.isAbsolute(raw_root))
            try arena.dupe(u8, raw_root)
        else
            try std.Io.Dir.path.resolve(arena, &.{ self.project_dir, raw_root });

        try pkg_by_prefix.put(arena, dep_prefix, .{
            .dep_prefix = dep_prefix,
            .hash = pkg.hash.slice(cfg),
            .abs_root = abs_root,
        });
    }

    /// Extracts `@import("<dep>")` scoped edges for `build.zig` files from both
    /// `Configuration.Package` (`dep_prefix` + `root_path`) and `project_dir/build.zig.zon`.
    fn extractBuildZigDependencies(
        self: *SessionImpl,
        arena: Allocator,
        pkg_by_prefix: *const std.StringHashMapUnmanaged(DiscoveredPackage),
    ) !void {
        const root_build_zig = try std.Io.Dir.path.resolve(arena, &.{ self.project_dir, "build.zig" });

        // Index discovered packages by hash so `build.zig.zon` hash entries reuse exact roots.
        var pkg_by_hash: std.StringHashMapUnmanaged([]const u8) = .empty;
        defer pkg_by_hash.deinit(arena);

        // 1. Packages observed in Zig 0.17 Configuration (supports nested deps too).
        var it = pkg_by_prefix.valueIterator();
        while (it.next()) |pkg| {
            if (pkg.hash.len > 0) {
                try pkg_by_hash.put(arena, pkg.hash, pkg.abs_root);
            }

            const trimmed = std.mem.trimEnd(u8, pkg.dep_prefix, ".");
            if (trimmed.len == 0) continue;

            const target_build_zig = try std.Io.Dir.path.resolve(arena, &.{ pkg.abs_root, "build.zig" });
            if (!fileExists(self.io, target_build_zig)) continue;

            if (std.mem.findScalarLast(u8, trimmed, '.')) |dot| {
                const parent_prefix = pkg.dep_prefix[0 .. dot + 1];
                const dep_name = trimmed[dot + 1 ..];
                if (pkg_by_prefix.get(parent_prefix)) |parent_pkg| {
                    const parent_build_zig = try std.Io.Dir.path.resolve(arena, &.{ parent_pkg.abs_root, "build.zig" });
                    const target_copy = try self.gpa.dupe(u8, target_build_zig);
                    _ = try self.upsertScopedImport(parent_build_zig, dep_name, target_copy);
                }
            } else {
                const target_copy = try self.gpa.dupe(u8, target_build_zig);
                _ = try self.upsertScopedImport(root_build_zig, trimmed, target_copy);
            }
        }

        // 2. Direct `project_dir/build.zig.zon` dependencies (covers build-only / lazy deps
        //    such as `@import("translate_c")` even if no step is owned by that package).
        const zon_path = try std.Io.Dir.path.resolve(arena, &.{ self.project_dir, "build.zig.zon" });
        const zon_bytes = Io.Dir.cwd().readFileAlloc(self.io, zon_path, arena, .limited(2 * 1024 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        const zon_z = try arena.dupeSentinel(u8, zon_bytes, 0);

        const zon_deps = parseBuildZonDependencies(arena, zon_z) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };

        for (zon_deps) |dep| {
            var resolved_dir: ?[]const u8 = null;
            if (dep.path) |rel_path| {
                resolved_dir = if (std.Io.Dir.path.isAbsolute(rel_path))
                    rel_path
                else
                    try std.Io.Dir.path.resolve(arena, &.{ self.project_dir, rel_path });
            } else if (dep.hash) |hash| {
                if (pkg_by_hash.get(hash)) |pkg_root| {
                    resolved_dir = pkg_root;
                } else {
                    const local_pkg = try std.Io.Dir.path.resolve(arena, &.{ self.project_dir, "zig-pkg", hash });
                    const local_build = try std.Io.Dir.path.resolve(arena, &.{ local_pkg, "build.zig" });
                    if (fileExists(self.io, local_build)) {
                        resolved_dir = local_pkg;
                    } else {
                        self.ensureEnvProbed();
                        if (self.global_cache_dir) |gc| {
                            const global_pkg = try std.Io.Dir.path.resolve(arena, &.{ gc, "p", hash });
                            const global_build = try std.Io.Dir.path.resolve(arena, &.{ global_pkg, "build.zig" });
                            if (fileExists(self.io, global_build)) {
                                resolved_dir = global_pkg;
                            }
                        }
                    }
                }
            }

            if (resolved_dir) |pkg_dir| {
                const target_build_zig = try std.Io.Dir.path.resolve(arena, &.{ pkg_dir, "build.zig" });
                if (fileExists(self.io, target_build_zig)) {
                    const target_copy = try self.gpa.dupe(u8, target_build_zig);
                    _ = try self.upsertScopedImport(root_build_zig, dep.name, target_copy);
                }
            }
        }
    }

    fn collectModuleGraph(
        self: *SessionImpl,
        arena: Allocator,
        cfg: *const Configuration,
        parent_root_path: ?[]const u8,
        import_alias: ?[]const u8,
        mod_idx: Configuration.Module.Index,
        seen_gen_mods: *std.StringHashMapUnmanaged(void),
        seen_gen_scoped: *std.HashMapUnmanaged(ScopedImportKey, void, ScopedImportKey.Context, std.hash_map.default_max_load_percentage),
        expanded_mods: *std.AutoHashMapUnmanaged(Configuration.Module.Index, void),
        pkg_by_prefix: *std.StringHashMapUnmanaged(DiscoveredPackage),
        depth: u8,
    ) !void {
        if (depth > 16) return;
        const mod = mod_idx.get(cfg);

        var mod_root_arena: ?[]const u8 = null;

        if (mod.root_source_file.unwrap()) |lp_idx| {
            const lp = lp_idx.get(cfg);
            switch (lp) {
                .source_path, .relative => {
                    if (lp == .source_path) {
                        try self.recordPackage(arena, cfg, lp.source_path.owner, pkg_by_prefix);
                    }
                    if (try self.resolveNonGeneratedLazyPath(cfg, lp)) |abs_path| {
                        var abs_owned = true;
                        errdefer if (abs_owned) self.gpa.free(abs_path);
                        mod_root_arena = try arena.dupe(u8, abs_path);
                        if (import_alias) |mod_name| {
                            if (mod_name.len > 0) {
                                if (parent_root_path) |owner_root| {
                                    const scoped_target = try self.gpa.dupe(u8, abs_path);
                                    _ = try self.upsertScopedImport(owner_root, mod_name, scoped_target);
                                }
                                if (!self.module_indices.contains(mod_name)) {
                                    abs_owned = false;
                                    _ = try self.upsertModule(mod_name, abs_path);
                                }
                            }
                        }
                        if (abs_owned) {
                            self.gpa.free(abs_path);
                            abs_owned = false;
                        }
                    }
                },
                .generated => |gen| {
                    const gen_sub = gen.sub_path.slice(cfg);
                    var resolved_gen_arena: ?[]const u8 = null;
                    if (self.generated_files.get(gen.index)) |base_abs| {
                        if (try applyGeneratedLazyPath(self.gpa, base_abs, gen.flags.up, gen_sub)) |abs_path| {
                            defer self.gpa.free(abs_path);
                            resolved_gen_arena = try arena.dupe(u8, abs_path);
                        }
                    }
                    mod_root_arena = resolved_gen_arena;

                    if (import_alias) |mod_name| {
                        if (mod_name.len > 0) {
                            if (!seen_gen_mods.contains(mod_name)) {
                                const name_copy = try self.gpa.dupe(u8, mod_name);
                                errdefer self.gpa.free(name_copy);
                                const sub_copy = try self.gpa.dupe(u8, gen_sub);
                                errdefer self.gpa.free(sub_copy);

                                try self.generated_modules.ensureUnusedCapacity(self.gpa, 1);
                                try seen_gen_mods.put(arena, name_copy, {});
                                self.generated_modules.appendAssumeCapacity(.{
                                    .name = name_copy,
                                    .index = gen.index,
                                    .up = gen.flags.up,
                                    .sub_path = sub_copy,
                                });
                            }
                            if (parent_root_path) |owner_root| {
                                const skey: ScopedImportKey = .{
                                    .owner_root_path = owner_root,
                                    .import_name = mod_name,
                                };
                                if (!seen_gen_scoped.contains(skey)) {
                                    const owner_root_copy = try self.gpa.dupe(u8, owner_root);
                                    errdefer self.gpa.free(owner_root_copy);
                                    const name_copy = try self.gpa.dupe(u8, mod_name);
                                    errdefer self.gpa.free(name_copy);
                                    const sub_copy = try self.gpa.dupe(u8, gen_sub);
                                    errdefer self.gpa.free(sub_copy);

                                    try self.generated_scoped_imports.ensureUnusedCapacity(self.gpa, 1);
                                    try seen_gen_scoped.put(arena, .{
                                        .owner_root_path = owner_root_copy,
                                        .import_name = name_copy,
                                    }, {});
                                    self.generated_scoped_imports.appendAssumeCapacity(.{
                                        .owner_root_path = owner_root_copy,
                                        .import_name = name_copy,
                                        .index = gen.index,
                                        .up = gen.flags.up,
                                        .sub_path = sub_copy,
                                    });
                                }
                            }
                            if (resolved_gen_arena) |resolved| {
                                _ = try self.upsertModule(mod_name, try self.gpa.dupe(u8, resolved));
                                if (parent_root_path) |owner_root| {
                                    _ = try self.upsertScopedImport(owner_root, mod_name, try self.gpa.dupe(u8, resolved));
                                }
                            }
                        }
                    }
                },
            }
        }

        if (expanded_mods.contains(mod_idx)) return;
        try expanded_mods.put(arena, mod_idx, {});

        if (mod.import_table != .invalid) {
            const itable = mod.import_table.get(cfg);
            const names = itable.imports.mal.items(.name);
            const modules = itable.imports.mal.items(.module);
            for (names, modules) |imp_name_s, imp_mod_idx| {
                const imp_name = imp_name_s.slice(cfg);
                try self.collectModuleGraph(
                    arena,
                    cfg,
                    mod_root_arena,
                    imp_name,
                    imp_mod_idx,
                    seen_gen_mods,
                    seen_gen_scoped,
                    expanded_mods,
                    pkg_by_prefix,
                    depth + 1,
                );
            }
        }
    }

    fn resolveNonGeneratedLazyPath(
        self: *SessionImpl,
        cfg: *const Configuration,
        lp: Configuration.LazyPath,
    ) !?[]u8 {
        switch (lp) {
            .source_path => |sp| {
                const sub = sp.sub_path.slice(cfg);
                if (sp.owner.get(cfg)) |pkg| {
                    const pkg_root = pkg.root_path.slice(cfg);
                    if (pkg_root.len > 0) {
                        return try std.Io.Dir.path.resolve(self.gpa, &.{ self.project_dir, pkg_root, sub });
                    }
                }
                return try std.Io.Dir.path.resolve(self.gpa, &.{ self.project_dir, sub });
            },
            .relative => |rel| {
                const sub = rel.sub_path.slice(cfg);
                if (sub.len > 0 and std.Io.Dir.path.isAbsolute(sub)) {
                    return try self.gpa.dupe(u8, sub);
                }
                if (rel.flags.base == .global_cache or rel.flags.base == .zig_lib) {
                    self.ensureEnvProbed();
                }
                const base_dir: []const u8 = switch (rel.flags.base) {
                    .cwd, .build_root => self.project_dir,
                    .local_cache => self.local_cache_dir,
                    .global_cache => self.global_cache_dir orelse return null,
                    .zig_lib => self.zig_lib_dir orelse return null,
                    .zig_exe => return try self.gpa.dupe(u8, self.zig_exe),
                    else => return null,
                };
                if (sub.len == 0) return try self.gpa.dupe(u8, base_dir);
                return try std.Io.Dir.path.resolve(self.gpa, &.{ base_dir, sub });
            },
            .generated => return null,
        }
    }

    /// Takes ownership of `abs_path`. Returns true if the module was added or changed.
    fn upsertModule(self: *SessionImpl, mod_name: []const u8, abs_path: []u8) !bool {
        errdefer self.gpa.free(abs_path);
        if (self.module_indices.get(mod_name)) |idx| {
            const entry = &self.modules.items[idx];
            if (std.mem.eql(u8, entry.root_source_path, abs_path)) {
                self.gpa.free(abs_path);
                return false;
            }
            self.gpa.free(entry.root_source_path);
            entry.root_source_path = abs_path;
            return true;
        }

        const name_copy = try self.gpa.dupe(u8, mod_name);
        errdefer self.gpa.free(name_copy);

        const new_idx = self.modules.items.len;
        try self.modules.append(self.gpa, .{
            .name = name_copy,
            .root_source_path = abs_path,
        });
        errdefer _ = self.modules.pop();

        try self.module_indices.put(self.gpa, name_copy, new_idx);
        return true;
    }

    /// Takes ownership of `target_root_path`. Returns true if added or changed.
    fn upsertScopedImport(
        self: *SessionImpl,
        owner_root_path: []const u8,
        import_name: []const u8,
        target_root_path: []u8,
    ) !bool {
        errdefer self.gpa.free(target_root_path);
        const key: ScopedImportKey = .{
            .owner_root_path = owner_root_path,
            .import_name = import_name,
        };
        if (self.scoped_import_indices.get(key)) |idx| {
            const entry = &self.scoped_imports.items[idx];
            if (std.mem.eql(u8, entry.target_root_path, target_root_path)) {
                self.gpa.free(target_root_path);
                return false;
            }
            self.gpa.free(entry.target_root_path);
            entry.target_root_path = target_root_path;
            return true;
        }

        const owner_root_copy = try self.gpa.dupe(u8, owner_root_path);
        errdefer self.gpa.free(owner_root_copy);
        const name_copy = try self.gpa.dupe(u8, import_name);
        errdefer self.gpa.free(name_copy);

        const new_idx = self.scoped_imports.items.len;
        try self.scoped_imports.append(self.gpa, .{
            .owner_root_path = owner_root_copy,
            .import_name = name_copy,
            .target_root_path = target_root_path,
        });
        errdefer _ = self.scoped_imports.pop();

        try self.scoped_import_indices.put(self.gpa, .{
            .owner_root_path = owner_root_copy,
            .import_name = name_copy,
        }, new_idx);
        return true;
    }

    fn recordGeneratedFile(self: *SessionImpl, gf: DecodedGeneratedFile) !bool {
        if (gf.prefix == .global_cache or gf.prefix == .zig_lib) {
            self.ensureEnvProbed();
        }
        const abs_path = (try self.basePaths().resolvePrefixedPath(self.gpa, gf.prefix, gf.sub_path)) orelse return false;
        errdefer self.gpa.free(abs_path);

        const gop = try self.generated_files.getOrPut(self.gpa, gf.index);
        if (gop.found_existing) {
            self.gpa.free(gop.value_ptr.*);
        }
        gop.value_ptr.* = abs_path;
        return true;
    }

    fn resolveGeneratedModulesFor(self: *SessionImpl, index: Configuration.GeneratedFileIndex) !bool {
        const base_abs = self.generated_files.get(index) orelse return false;
        var updated = false;
        for (self.generated_modules.items) |spec| {
            if (spec.index != index) continue;
            const resolved = (try applyGeneratedLazyPath(self.gpa, base_abs, spec.up, spec.sub_path)) orelse continue;
            if (try self.upsertModule(spec.name, resolved)) {
                updated = true;
            }
        }
        for (self.generated_scoped_imports.items) |spec| {
            if (spec.index != index) continue;
            const resolved = (try applyGeneratedLazyPath(self.gpa, base_abs, spec.up, spec.sub_path)) orelse continue;
            if (try self.upsertScopedImport(spec.owner_root_path, spec.import_name, resolved)) {
                updated = true;
            }
        }
        return updated;
    }

    fn ensureEnvProbed(self: *SessionImpl) void {
        if (self.env_probed) return;
        if (self.zig_lib_dir != null and self.global_cache_dir != null) {
            self.env_probed = true;
            return;
        }

        var env = discoverZigEnv(self.gpa, self.io, self.zig_exe) catch return;
        defer env.deinit(self.gpa);

        if (self.zig_lib_dir == null and env.lib_dir.len > 0) {
            self.zig_lib_dir = self.gpa.dupe(u8, env.lib_dir) catch null;
        }
        if (self.global_cache_dir == null and env.global_cache_dir.len > 0) {
            self.global_cache_dir = self.gpa.dupe(u8, env.global_cache_dir) catch null;
        }
        self.env_probed = true;
    }

    fn closeProcess(self: *SessionImpl, polite: bool) void {
        switch (self.state) {
            .ready, .watching => |proc| {
                proc.drainStderr();
                if (self.last_stderr.len == 0 and proc.stderr_len > 0) {
                    self.last_stderr = proc.takeStderrTrimmedAlloc(self.gpa) catch &.{};
                }
                proc.destroy(self.gpa, self.io, polite, self.shutdown_timeout_ms);
                self.state = .closed;
            },
            .config_failed => |diags| {
                for (diags) |*d| d.deinit(self.gpa);
                if (diags.len > 0) self.gpa.free(diags);
                self.state = .closed;
            },
            .closed => {},
        }
    }

    fn clearConfigState(self: *SessionImpl) void {
        self.watch_acc.deinit(self.gpa);

        self.module_indices.deinit(self.gpa);
        self.module_indices = .empty;

        for (self.modules.items) |*m| m.deinit(self.gpa);
        self.modules.deinit(self.gpa);
        self.modules = .empty;

        self.scoped_import_indices.deinit(self.gpa);
        self.scoped_import_indices = .empty;

        for (self.scoped_imports.items) |*si| si.deinit(self.gpa);
        self.scoped_imports.deinit(self.gpa);
        self.scoped_imports = .empty;

        for (self.in_memory_modules.items) |*im| im.deinit(self.gpa);
        self.in_memory_modules.deinit(self.gpa);
        self.in_memory_modules = .empty;

        for (self.available_options) |*ao| ao.deinit(self.gpa);
        if (self.available_options.len > 0) self.gpa.free(self.available_options);
        self.available_options = &.{};

        for (self.generated_modules.items) |*gm| gm.deinit(self.gpa);
        self.generated_modules.deinit(self.gpa);
        self.generated_modules = .empty;

        for (self.generated_scoped_imports.items) |*gs| gs.deinit(self.gpa);
        self.generated_scoped_imports.deinit(self.gpa);
        self.generated_scoped_imports = .empty;

        self.generated_producers.deinit(self.gpa);
        self.generated_producers = .empty;

        var gf_it = self.generated_files.valueIterator();
        while (gf_it.next()) |path_ptr| self.gpa.free(path_ptr.*);
        self.generated_files.deinit(self.gpa);
        self.generated_files = .empty;

        for (self.steps) |*s| s.deinit(self.gpa);
        if (self.steps.len > 0) self.gpa.free(self.steps);
        self.steps = &.{};

        for (self.all_step_names) |n| self.gpa.free(n);
        if (self.all_step_names.len > 0) self.gpa.free(self.all_step_names);
        self.all_step_names = &.{};

        if (self.fallback_compile_steps.len > 0) self.gpa.free(self.fallback_compile_steps);
        self.fallback_compile_steps = &.{};

        self.default_step = null;
        self.check_step = null;
        self.test_step = null;
    }
};

fn collectFallbackCompileSteps(
    gpa: Allocator,
    arena: Allocator,
    cfg: *const Configuration,
) ![]Configuration.Step.Index {
    if (cfg.steps.len == 0) return &.{};

    var out: std.ArrayList(Configuration.Step.Index) = .empty;
    errdefer out.deinit(gpa);

    const visited = try arena.alloc(bool, cfg.steps.len);
    @memset(visited, false);

    var queue: std.ArrayList(Configuration.Step.Index) = .empty;
    defer queue.deinit(arena);

    const default_raw: usize = @backingInt(cfg.default_step);
    if (default_raw < cfg.steps.len) {
        visited[default_raw] = true;
        try queue.append(arena, cfg.default_step);
    }

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const cur_idx = queue.items[head];
        const cur_raw: usize = @backingInt(cur_idx);
        const step = &cfg.steps[cur_raw];
        if (step.flags(cfg).tag == .compile) {
            try out.append(gpa, cur_idx);
            continue;
        }
        for (step.deps.slice(cfg)) |dep_idx| {
            const dep_raw: usize = @backingInt(dep_idx);
            if (dep_raw < cfg.steps.len and !visited[dep_raw]) {
                visited[dep_raw] = true;
                try queue.append(arena, dep_idx);
            }
        }
    }

    // If `default_step` reaches no compile steps (e.g. library-only build.zig),
    // fall back to all `.compile` steps declared in the configuration.
    if (out.items.len == 0) {
        for (cfg.steps, 0..) |step, raw_idx| {
            if (step.flags(cfg).tag == .compile) {
                try out.append(gpa, @fromBackingInt(@as(u32, @intCast(raw_idx))));
            }
        }
    }

    return try out.toOwnedSlice(gpa);
}

const DiagDedupKey = struct {
    file_path: []const u8,
    line: u32,
    column: u32,
    message: []const u8,

    const Context = struct {
        pub fn hash(_: @This(), k: DiagDedupKey) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(k.file_path);
            h.update(&.{0});
            h.update(std.mem.asBytes(&k.line));
            h.update(std.mem.asBytes(&k.column));
            h.update(&.{0});
            h.update(k.message);
            return h.final();
        }

        pub fn eql(_: @This(), a: DiagDedupKey, b: DiagDedupKey) bool {
            return a.line == b.line and
                a.column == b.column and
                std.mem.eql(u8, a.file_path, b.file_path) and
                std.mem.eql(u8, a.message, b.message);
        }
    };
};

/// Deduplicates identical `(file_path, line, column, message)` diagnostics in-place,
/// preserving first-seen order and preferring the richer entry if one carries compiler notes.
fn deduplicateDiagnostics(
    gpa: Allocator,
    diags: *std.ArrayList(CompilerDiagnostic),
) Allocator.Error!void {
    if (diags.items.len <= 1) return;

    var seen: std.HashMapUnmanaged(
        DiagDedupKey,
        usize,
        DiagDedupKey.Context,
        std.hash_map.default_max_load_percentage,
    ) = .empty;
    defer seen.deinit(gpa);
    try seen.ensureTotalCapacity(gpa, @intCast(diags.items.len));

    var write_idx: usize = 0;
    for (diags.items, 0..) |*cand, read_idx| {
        const key: DiagDedupKey = .{
            .file_path = cand.file_path,
            .line = cand.line,
            .column = cand.column,
            .message = cand.message,
        };
        if (seen.getEntry(key)) |entry| {
            const kept_idx = entry.value_ptr.*;
            if (diags.items[kept_idx].notes.len == 0 and cand.notes.len > 0) {
                var old = diags.items[kept_idx];
                diags.items[kept_idx] = cand.*;
                // Refresh hash-map key pointers before freeing `old`.
                entry.key_ptr.* = .{
                    .file_path = diags.items[kept_idx].file_path,
                    .line = diags.items[kept_idx].line,
                    .column = diags.items[kept_idx].column,
                    .message = diags.items[kept_idx].message,
                };
                old.deinit(gpa);
            } else {
                cand.deinit(gpa);
            }
            continue;
        }
        if (write_idx != read_idx) {
            diags.items[write_idx] = cand.*;
        }
        const kept = &diags.items[write_idx];
        seen.putAssumeCapacity(.{
            .file_path = kept.file_path,
            .line = kept.line,
            .column = kept.column,
            .message = kept.message,
        }, write_idx);
        write_idx += 1;
    }
    diags.items.len = write_idx;
}

fn fileExists(io: Io, abs_path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, abs_path, .{}) catch return false;
    return st.kind == .file;
}

fn cloneDiagnostics(gpa: Allocator, src: []const CompilerDiagnostic) Allocator.Error![]CompilerDiagnostic {
    if (src.len == 0) return &.{};
    const out = try gpa.alloc(CompilerDiagnostic, src.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |*d| d.deinit(gpa);
        gpa.free(out);
    }
    for (src, 0..) |d, i| {
        const file_copy = try gpa.dupe(u8, d.file_path);
        errdefer gpa.free(file_copy);
        const msg_copy = try gpa.dupe(u8, d.message);
        errdefer gpa.free(msg_copy);

        const notes_copy: []DiagnosticNote = if (d.notes.len == 0) &.{} else blk: {
            const ns = try gpa.alloc(DiagnosticNote, d.notes.len);
            var n_filled: usize = 0;
            errdefer {
                for (ns[0..n_filled]) |*n| n.deinit(gpa);
                gpa.free(ns);
            }
            for (d.notes, 0..) |n, ni| {
                const nf: ?[]u8 = if (n.file_path) |p| try gpa.dupe(u8, p) else null;
                errdefer if (nf) |p| gpa.free(p);
                const nm = try gpa.dupe(u8, n.message);
                ns[ni] = .{
                    .file_path = nf,
                    .line = n.line,
                    .column = n.column,
                    .end_line = n.end_line,
                    .end_column = n.end_column,
                    .message = nm,
                };
                n_filled = ni + 1;
            }
            break :blk ns;
        };

        out[i] = .{
            .file_path = file_copy,
            .line = d.line,
            .column = d.column,
            .end_line = d.end_line,
            .end_column = d.end_column,
            .message = msg_copy,
            .notes = notes_copy,
        };
        filled = i + 1;
    }
    return out;
}

fn inferLocalCacheFromConfigPath(abs_cfg: []const u8) ?[]const u8 {
    // Expected Zig 0.17 layout: `<local_cache>/b/<digest>/configuration`
    const digest_dir = std.Io.Dir.path.dirname(abs_cfg) orelse return null;
    const b_dir = std.Io.Dir.path.dirname(digest_dir) orelse return null;
    if (!std.mem.eql(u8, std.Io.Dir.path.basename(b_dir), "b")) return null;
    return std.Io.Dir.path.dirname(b_dir);
}

fn durationToU64(dur: Io.Duration) u64 {
    return if (dur.nanoseconds > 0) @intCast(dur.nanoseconds) else 0;
}

// -----------------------------------------------------------------------------
// One-Shot Convenience Runner (Unified `runOnce` over `PersistentSession`)
// -----------------------------------------------------------------------------

/// Connects to `zig build --listen=-` in `project_dir` with `options`, performs the
/// Zig 0.17 BSP handshake, loads `std.Build.Configuration`, runs `target` (`.inspect_only`,
/// `.check`, `.@"test"`, `.named`, or `.steps`), and returns a self-contained `Snapshot`.
pub fn runOnce(
    gpa: Allocator,
    io: Io,
    zig_exe: []const u8,
    project_dir: []const u8,
    options: SessionOptions,
    target: RunTarget,
) !Snapshot {
    var session = try PersistentSession.start(gpa, io, zig_exe, project_dir, options);
    defer session.deinit();

    var snap: Snapshot = .{
        .configured = session.isConfigured(),
        .watch_supported = session.watchSupported(),
        .test_step = session.impl.test_step,
    };
    errdefer snap.deinit(gpa);

    if (!session.isConfigured()) {
        switch (session.impl.state) {
            .config_failed => |diags| {
                snap.diagnostics = diags;
                session.impl.state = .closed;
            },
            else => {},
        }
        if (session.impl.last_stderr.len > 0) {
            snap.stderr = session.impl.last_stderr;
            session.impl.last_stderr = &.{};
        }
        return snap;
    }

    if (target != .inspect_only) {
        var run_res = try session.run(target);
        errdefer run_res.deinit(gpa);
        snap.configured = session.isConfigured();
        snap.diagnostics = run_res.diagnostics;
        run_res.diagnostics = &.{};
        snap.summary = run_res.summary;
        run_res.summary = .{};
        snap.stderr = run_res.stderr;
        run_res.stderr = &.{};
    }

    // Move steps, modules, and scoped imports out of `session` after running the step
    // so `.generated` modules resolved during the build are included in `snap`.
    snap.steps = session.impl.steps;
    session.impl.steps = &.{};

    session.impl.module_indices.deinit(gpa);
    session.impl.module_indices = .empty;
    snap.modules = try session.impl.modules.toOwnedSlice(gpa);

    session.impl.scoped_import_indices.deinit(gpa);
    session.impl.scoped_import_indices = .empty;
    snap.scoped_imports = try session.impl.scoped_imports.toOwnedSlice(gpa);

    snap.in_memory_modules = try session.impl.in_memory_modules.toOwnedSlice(gpa);

    snap.available_options = session.impl.available_options;
    session.impl.available_options = &.{};

    return snap;
}

fn extractAvailableOptions(gpa: Allocator, cfg: *const Configuration) ![]AvailableOptionInfo {
    if (cfg.available_options.len == 0) return &.{};
    const out = try gpa.alloc(AvailableOptionInfo, cfg.available_options.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |*ao| ao.deinit(gpa);
        gpa.free(out);
    }

    for (cfg.available_options, 0..) |ao, i| {
        const name_copy = try gpa.dupe(u8, ao.name.slice(cfg));
        errdefer gpa.free(name_copy);
        const desc_copy = try gpa.dupe(u8, ao.description.slice(cfg));
        errdefer gpa.free(desc_copy);

        const enum_opts: [][]u8 = if (ao.enum_options.slice(cfg)) |str_list| blk: {
            if (str_list.len == 0) break :blk &.{};
            const list = try gpa.alloc([]u8, str_list.len);
            var e_filled: usize = 0;
            errdefer {
                for (list[0..e_filled]) |s| gpa.free(s);
                gpa.free(list);
            }
            for (str_list, 0..) |s, j| {
                list[j] = try gpa.dupe(u8, s.slice(cfg));
                e_filled = j + 1;
            }
            break :blk list;
        } else &.{};

        out[i] = .{
            .name = name_copy,
            .description = desc_copy,
            .type = ao.type,
            .enum_options = enum_opts,
        };
        filled = i + 1;
    }
    return out;
}

// -----------------------------------------------------------------------------
// ErrorBundle Fidelity: Spans & Compiler Notes
// -----------------------------------------------------------------------------

const ColumnSpan = struct {
    start_col: u32,
    end_col: u32,
};

fn computeColumnSpan(loc: ErrorBundle.SourceLocation, source_line: ?[]const u8) ColumnSpan {
    const before_caret = loc.span_main -| loc.span_start;
    const after_caret = loc.span_end -| loc.span_main;
    const start_col = loc.column -| before_caret;
    var end_col: u32 = if (loc.span_end > loc.span_start) blk: {
        // Measure end relative to `loc.column + after_caret` so multi-line spans
        // starting on an earlier line do not shift `end_col` rightward.
        const raw_end = loc.column +| after_caret;
        if (source_line) |sl| {
            const line_len: u32 = @intCast(@min(sl.len, std.math.maxInt(u32)));
            break :blk @max(start_col +| 1, @min(raw_end, line_len));
        }
        break :blk raw_end;
    } else start_col +| 1;

    if (end_col <= start_col) end_col = start_col +| 1;
    return .{ .start_col = start_col, .end_col = end_col };
}

/// Decodes all root error messages (with token spans and nested notes) from `eb`
/// with full bounds and NUL-terminator validation (never panics on malformed bundles).
fn decodeErrorBundleDiagnostics(
    gpa: Allocator,
    project_dir: []const u8,
    eb: ErrorBundle,
) ![]CompilerDiagnostic {
    var out: std.ArrayList(CompilerDiagnostic) = .empty;
    errdefer {
        for (out.items) |*d| d.deinit(gpa);
        out.deinit(gpa);
    }
    try appendErrorBundleDiagnostics(gpa, project_dir, eb, &out);
    return try out.toOwnedSlice(gpa);
}

fn safeNullTerminatedString(eb: ErrorBundle, index: ErrorBundle.String) error{InvalidErrorBundle}![:0]const u8 {
    if (index >= eb.string_bytes.len) return error.InvalidErrorBundle;
    const end = std.mem.findScalarPos(u8, eb.string_bytes, index, 0) orelse return error.InvalidErrorBundle;
    return eb.string_bytes[index..end :0];
}

fn safeMessages(eb: ErrorBundle) error{InvalidErrorBundle}![]const ErrorBundle.MessageIndex {
    if (eb.extra.len == 0) return &.{};
    const list_fields = @typeInfo(ErrorBundle.ErrorMessageList).@"struct".field_names.len;
    if (eb.extra.len < list_fields) return error.InvalidErrorBundle;
    const list = eb.getErrorMessageList();
    if (list.len == 0) return &.{};
    const end = std.math.add(usize, list.start, list.len) catch return error.InvalidErrorBundle;
    if (end > eb.extra.len) return error.InvalidErrorBundle;
    return @as([]const ErrorBundle.MessageIndex, @ptrCast(eb.extra[list.start..end]));
}

fn safeErrorMessage(eb: ErrorBundle, index: ErrorBundle.MessageIndex) error{InvalidErrorBundle}!ErrorBundle.ErrorMessage {
    const fields = @typeInfo(ErrorBundle.ErrorMessage).@"struct".field_names.len;
    const end = std.math.add(usize, @backingInt(index), fields) catch return error.InvalidErrorBundle;
    if (end > eb.extra.len) return error.InvalidErrorBundle;
    return eb.getErrorMessage(index);
}

fn safeSourceLocation(eb: ErrorBundle, index: ErrorBundle.SourceLocationIndex) error{InvalidErrorBundle}!ErrorBundle.SourceLocation {
    if (index == .none) return error.InvalidErrorBundle;
    const fields = @typeInfo(ErrorBundle.SourceLocation).@"struct".field_names.len;
    const end = std.math.add(usize, @backingInt(index), fields) catch return error.InvalidErrorBundle;
    if (end > eb.extra.len) return error.InvalidErrorBundle;
    return eb.getSourceLocation(index);
}

fn safeNotes(eb: ErrorBundle, index: ErrorBundle.MessageIndex, notes_len: u32) error{InvalidErrorBundle}![]const ErrorBundle.MessageIndex {
    if (notes_len == 0) return &.{};
    const fields = @typeInfo(ErrorBundle.ErrorMessage).@"struct".field_names.len;
    const start = std.math.add(usize, @backingInt(index), fields) catch return error.InvalidErrorBundle;
    const end = std.math.add(usize, start, notes_len) catch return error.InvalidErrorBundle;
    if (end > eb.extra.len) return error.InvalidErrorBundle;
    return @as([]const ErrorBundle.MessageIndex, @ptrCast(eb.extra[start..end]));
}

fn appendErrorBundleDiagnostics(
    gpa: Allocator,
    project_dir: []const u8,
    eb: ErrorBundle,
    out: *std.ArrayList(CompilerDiagnostic),
) !void {
    const messages = try safeMessages(eb);
    if (messages.len == 0) return;

    for (messages) |msg_idx| {
        const em = try safeErrorMessage(eb, msg_idx);
        const msg_text = try safeNullTerminatedString(eb, em.msg);

        var notes_list: std.ArrayList(DiagnosticNote) = .empty;
        errdefer {
            for (notes_list.items) |*n| n.deinit(gpa);
            notes_list.deinit(gpa);
        }
        var visited_notes: std.AutoHashMapUnmanaged(ErrorBundle.MessageIndex, void) = .empty;
        defer visited_notes.deinit(gpa);
        try visited_notes.put(gpa, msg_idx, {});
        try collectNotesRecursive(gpa, project_dir, eb, msg_idx, em.notes_len, &notes_list, &visited_notes, 0);

        if (em.src_loc == .none) {
            const empty_path = try gpa.dupe(u8, "");
            errdefer gpa.free(empty_path);
            const msg_copy = try gpa.dupe(u8, msg_text);
            errdefer gpa.free(msg_copy);
            const owned_notes = try notes_list.toOwnedSlice(gpa);
            errdefer {
                for (owned_notes) |*n| n.deinit(gpa);
                if (owned_notes.len > 0) gpa.free(owned_notes);
            }

            try out.append(gpa, .{
                .file_path = empty_path,
                .line = 0,
                .column = 0,
                .end_line = 0,
                .end_column = 0,
                .message = msg_copy,
                .notes = owned_notes,
            });
            continue;
        }

        const loc = try safeSourceLocation(eb, em.src_loc);
        const raw_path = try safeNullTerminatedString(eb, loc.src_path);
        const abs_path = try resolveDiagnosticPath(gpa, project_dir, raw_path);
        errdefer gpa.free(abs_path);

        const source_line: ?[]const u8 = if (loc.source_line != 0)
            try safeNullTerminatedString(eb, loc.source_line)
        else
            null;
        const span = computeColumnSpan(loc, source_line);

        const msg_copy = try gpa.dupe(u8, msg_text);
        errdefer gpa.free(msg_copy);
        const owned_notes = try notes_list.toOwnedSlice(gpa);
        errdefer {
            for (owned_notes) |*n| n.deinit(gpa);
            if (owned_notes.len > 0) gpa.free(owned_notes);
        }

        try out.append(gpa, .{
            .file_path = abs_path,
            .line = loc.line,
            .column = span.start_col,
            .end_line = loc.line,
            .end_column = span.end_col,
            .message = msg_copy,
            .notes = owned_notes,
        });
    }
}

fn collectNotesRecursive(
    gpa: Allocator,
    project_dir: []const u8,
    eb: ErrorBundle,
    parent_idx: ErrorBundle.MessageIndex,
    notes_len: u32,
    out: *std.ArrayList(DiagnosticNote),
    visited: *std.AutoHashMapUnmanaged(ErrorBundle.MessageIndex, void),
    depth: u8,
) !void {
    if (depth >= 4 or out.items.len >= max_notes_per_diagnostic) return;
    for (try safeNotes(eb, parent_idx, notes_len)) |note_idx| {
        if (out.items.len >= max_notes_per_diagnostic) return;
        const gop = try visited.getOrPut(gpa, note_idx);
        if (gop.found_existing) continue;

        const note_em = try safeErrorMessage(eb, note_idx);
        const note_text = try safeNullTerminatedString(eb, note_em.msg);

        if (note_em.src_loc != .none) {
            const loc = try safeSourceLocation(eb, note_em.src_loc);
            const raw_path = try safeNullTerminatedString(eb, loc.src_path);
            const abs_path = try resolveDiagnosticPath(gpa, project_dir, raw_path);
            errdefer gpa.free(abs_path);

            const source_line: ?[]const u8 = if (loc.source_line != 0)
                try safeNullTerminatedString(eb, loc.source_line)
            else
                null;
            const span = computeColumnSpan(loc, source_line);

            const msg_copy = try gpa.dupe(u8, note_text);
            errdefer gpa.free(msg_copy);

            try out.append(gpa, .{
                .file_path = abs_path,
                .line = loc.line,
                .column = span.start_col,
                .end_line = loc.line,
                .end_column = span.end_col,
                .message = msg_copy,
            });
        } else {
            const msg_copy = try gpa.dupe(u8, note_text);
            errdefer gpa.free(msg_copy);
            try out.append(gpa, .{
                .file_path = null,
                .message = msg_copy,
            });
        }

        if (note_em.notes_len > 0) {
            try collectNotesRecursive(gpa, project_dir, eb, note_idx, note_em.notes_len, out, visited, depth + 1);
        }
    }
}

fn resolveDiagnosticPath(gpa: Allocator, project_dir: []const u8, raw_path: []const u8) ![]u8 {
    if (std.Io.Dir.path.isAbsolute(raw_path)) {
        return try gpa.dupe(u8, raw_path);
    }
    return try std.Io.Dir.path.resolve(gpa, &.{ project_dir, raw_path });
}

// -----------------------------------------------------------------------------
// Unit & Live BSP Tests
// -----------------------------------------------------------------------------

test "parseZigEnvZon parses zig env ZON format including Windows escapes" {
    const gpa = std.testing.allocator;
    const sample =
        \\.{
        \\    .zig_exe = "C:\\zig\\zig.exe",
        \\    .lib_dir = "C:\\zig\\lib",
        \\    .std_dir = "C:\\zig\\lib\\std",
        \\    .global_cache_dir = "C:\\Users\\dev\\.cache\\zig",
        \\    .version = "0.17.1",
        \\    .target = "x86_64-windows-gnu",
        \\}
    ;
    var env = try parseZigEnvZon(gpa, sample);
    defer env.deinit(gpa);
    try std.testing.expectEqualStrings("C:\\zig\\zig.exe", env.zig_exe);
    try std.testing.expectEqualStrings("C:\\zig\\lib\\std", env.std_dir);
    try std.testing.expectEqualStrings("C:\\Users\\dev\\.cache\\zig", env.global_cache_dir);
    try std.testing.expectEqualStrings("0.17.1", env.version);
}

test "decodeHandshake validates BSP version and flags" {
    var buf: [@sizeOf(ZigServer.Message.Handshake)]u8 = undefined;
    {
        var w: Io.Writer = .fixed(&buf);
        try w.writeStruct(ZigServer.Message.Handshake{
            .version = ZigServer.build_system_version,
            .flags = .{ .file_system_watch_supported = true },
        }, .little);
        const hs = try decodeHandshake(&buf);
        try std.testing.expectEqual(ZigServer.build_system_version, hs.version);
        try std.testing.expect(hs.watch_supported);
    }
    {
        var w: Io.Writer = .fixed(&buf);
        try w.writeStruct(ZigServer.Message.Handshake{
            .version = 999,
            .flags = .{ .file_system_watch_supported = false },
        }, .little);
        try std.testing.expectError(error.UnsupportedBspVersion, decodeHandshake(&buf));
    }
    try std.testing.expectError(error.InvalidHandshake, decodeHandshake(buf[0..4]));
}

test "decodeErrorBundleDiagnostics extracts exact spans and compiler notes" {
    const gpa = std.testing.allocator;

    var wip: ErrorBundle.Wip = try .init(gpa);
    defer wip.deinit();

    const src_path = try wip.addString("src/demo.zig");
    const note_path = try wip.addString("src/defs.zig");
    const src_line = try wip.addString("const x: u8 = foo + bar;");
    const note_line = try wip.addString("pub const foo: u32 = 42;");

    const err_loc = try wip.addSourceLocation(.{
        .src_path = src_path,
        .line = 10,
        .column = 18, // caret at '+'
        .span_start = 14, // 'f' of foo
        .span_main = 18, // '+'
        .span_end = 23, // end of 'bar'
        .source_line = src_line,
    });
    const note_loc = try wip.addSourceLocation(.{
        .src_path = note_path,
        .line = 2,
        .column = 10,
        .span_start = 10,
        .span_main = 10,
        .span_end = 13,
        .source_line = note_line,
    });

    try wip.addRootErrorMessageWithNotes(.{
        .msg = try wip.addString("expected type 'u8', found 'u32'"),
        .src_loc = err_loc,
        .notes_len = 2,
    }, &.{
        .{
            .msg = try wip.addString("declared here"),
            .src_loc = note_loc,
        },
        .{
            .msg = try wip.addString("unsigned 8-bit int cannot represent all possible unsigned 32-bit values"),
            .src_loc = .none,
        },
    });

    var eb = try wip.toOwnedBundle("");
    defer eb.deinit(gpa);

    const diags = try decodeErrorBundleDiagnostics(gpa, "/workspace/proj", eb);
    defer {
        for (diags) |*d| d.deinit(gpa);
        gpa.free(diags);
    }

    try std.testing.expectEqual(@as(usize, 1), diags.len);
    const d = diags[0];
    try std.testing.expectEqualStrings("/workspace/proj/src/demo.zig", d.file_path);
    try std.testing.expectEqual(@as(u32, 10), d.line);
    try std.testing.expectEqual(@as(u32, 14), d.column);
    try std.testing.expectEqual(@as(u32, 10), d.end_line);
    try std.testing.expectEqual(@as(u32, 23), d.end_column);
    try std.testing.expectEqualStrings("expected type 'u8', found 'u32'", d.message);

    try std.testing.expectEqual(@as(usize, 2), d.notes.len);
    try std.testing.expectEqualStrings("/workspace/proj/src/defs.zig", d.notes[0].file_path.?);
    try std.testing.expectEqual(@as(u32, 2), d.notes[0].line);
    try std.testing.expectEqual(@as(u32, 10), d.notes[0].column);
    try std.testing.expectEqual(@as(u32, 13), d.notes[0].end_column);
    try std.testing.expectEqualStrings("declared here", d.notes[0].message);

    try std.testing.expect(d.notes[1].file_path == null);
    try std.testing.expectEqualStrings(
        "unsigned 8-bit int cannot represent all possible unsigned 32-bit values",
        d.notes[1].message,
    );
}

test "decodeBuildStepCompleted decodes ErrorBundle and trailing GeneratedFile paths" {
    const gpa = std.testing.allocator;

    var wip: ErrorBundle.Wip = try .init(gpa);
    defer wip.deinit();
    const err_loc = try wip.addSourceLocation(.{
        .src_path = try wip.addString("src/a.zig"),
        .line = 1,
        .column = 4,
        .span_start = 4,
        .span_main = 4,
        .span_end = 9,
    });
    try wip.addRootErrorMessage(.{
        .msg = try wip.addString("sample compile error"),
        .src_loc = err_loc,
    });
    var eb = try wip.toOwnedBundle("");
    defer eb.deinit(gpa);

    const sub_local = "c/abc123/options.zig";
    const sub_global = "o/def456/c.zig";
    const sub_lib = "std/std.zig";

    var wire: Io.Writer.Allocating = .init(gpa);
    defer wire.deinit();

    const step_idx: Configuration.Step.Index = @fromBackingInt(@as(u32, 7));
    try wire.writer.writeStruct(ZigServer.Message.BuildStepCompleted{
        .step_index = step_idx,
        .status = .failure,
        .error_bundle = .{
            .extra_len = @intCast(eb.extra.len),
            .string_bytes_len = @intCast(eb.string_bytes.len),
        },
        .generated_files_len = 3,
    }, .little);
    try wire.writer.writeSliceEndian(u32, eb.extra, .little);
    try wire.writer.writeAll(eb.string_bytes);

    // GeneratedFile headers
    try wire.writer.writeStruct(ZigServer.Message.GeneratedFile{
        .index = @fromBackingInt(@as(u32, 0)),
        .path_len = @intCast(sub_local.len),
    }, .little);
    try wire.writer.writeStruct(ZigServer.Message.GeneratedFile{
        .index = @fromBackingInt(@as(u32, 4)),
        .path_len = @intCast(sub_global.len),
    }, .little);
    try wire.writer.writeStruct(ZigServer.Message.GeneratedFile{
        .index = @fromBackingInt(@as(u32, 9)),
        .path_len = @intCast(sub_lib.len),
    }, .little);

    // GeneratedFile data: 1-byte PathPrefix + sub_path (no null terminator)
    try wire.writer.writeByte(@backingInt(ZigServer.Message.PathPrefix.local_cache));
    try wire.writer.writeAll(sub_local);
    try wire.writer.writeByte(@backingInt(ZigServer.Message.PathPrefix.global_cache));
    try wire.writer.writeAll(sub_global);
    try wire.writer.writeByte(@backingInt(ZigServer.Message.PathPrefix.zig_lib));
    try wire.writer.writeAll(sub_lib);

    var decoded = try decodeBuildStepCompleted(gpa, wire.written());
    defer decoded.deinit(gpa);

    try std.testing.expectEqual(step_idx, decoded.step_index);
    try std.testing.expectEqual(StepStatus.failure, decoded.status);
    try std.testing.expectEqual(@as(u32, 1), decoded.error_bundle.errorMessageCount());
    try std.testing.expectEqual(@as(usize, 3), decoded.generated_files.len);

    const bases: BasePaths = .{
        .cwd = "/proj",
        .build_root = "/proj",
        .local_cache = "/proj/.zig-cache",
        .global_cache = "/Users/dev/.cache/zig",
        .zig_lib = "/opt/zig/lib/zig",
    };

    const p0 = (try bases.resolvePrefixedPath(gpa, decoded.generated_files[0].prefix, decoded.generated_files[0].sub_path)).?;
    defer gpa.free(p0);
    try std.testing.expectEqualStrings("/proj/.zig-cache/c/abc123/options.zig", p0);

    const p1 = (try bases.resolvePrefixedPath(gpa, decoded.generated_files[1].prefix, decoded.generated_files[1].sub_path)).?;
    defer gpa.free(p1);
    try std.testing.expectEqualStrings("/Users/dev/.cache/zig/o/def456/c.zig", p1);

    const p2 = (try bases.resolvePrefixedPath(gpa, decoded.generated_files[2].prefix, decoded.generated_files[2].sub_path)).?;
    defer gpa.free(p2);
    try std.testing.expectEqualStrings("/opt/zig/lib/zig/std/std.zig", p2);
}

test "applyGeneratedLazyPath resolves directory traversal and sub_path" {
    const gpa = std.testing.allocator;

    const exact = (try applyGeneratedLazyPath(gpa, "/proj/.zig-cache/c/123/options.zig", 0, "")).?;
    defer gpa.free(exact);
    try std.testing.expectEqualStrings("/proj/.zig-cache/c/123/options.zig", exact);

    const joined = (try applyGeneratedLazyPath(gpa, "/proj/.zig-cache/o/456", 0, "gen/mod.zig")).?;
    defer gpa.free(joined);
    try std.testing.expectEqualStrings("/proj/.zig-cache/o/456/gen/mod.zig", joined);

    const up_sibling = (try applyGeneratedLazyPath(gpa, "/proj/.zig-cache/o/456/a.zig", 1, "b.zig")).?;
    defer gpa.free(up_sibling);
    try std.testing.expectEqualStrings("/proj/.zig-cache/o/456/b.zig", up_sibling);

    const too_far = try applyGeneratedLazyPath(gpa, "a.zig", 2, "");
    try std.testing.expect(too_far == null);
}

test "PersistentSession live BSP: generated addOptions module, incremental re-check with spans/notes, clean exit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = try discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const tmp_abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(tmp_abs);

    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig",
        .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const opts = b.addOptions();
        \\    opts.addOption(u32, "magic", 42);
        \\    const mod = b.createModule(.{
        \\        .root_source_file = b.path("src/main.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\        .imports = &.{
        \\            .{ .name = "build_options", .module = opts.createModule() },
        \\        },
        \\    });
        \\    const exe = b.addExecutable(.{ .name = "demo", .root_module = mod });
        \\    const check = b.step("check", "Check compilation");
        \\    check.dependOn(&exe.step);
        \\    b.installArtifact(exe);
        \\}
        \\
        ,
    });
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/main.zig",
        .data =
        \\const opts = @import("build_options");
        \\pub fn main() void {
        \\    const x: u32 = opts.magic;
        \\    _ = x;
        \\}
        \\
        ,
    });

    var session = try PersistentSession.start(gpa, io, env.zig_exe, tmp_abs, .{
        .zig_lib_dir = env.lib_dir,
        .global_cache_dir = if (env.global_cache_dir.len > 0) env.global_cache_dir else null,
    });
    defer session.deinit();

    try std.testing.expect(session.isConfigured());
    try std.testing.expect(session.impl.check_step != null);

    // 1st run: clean check should succeed and resolve the `.generated` `build_options` module!
    var run1 = try session.run(.check);
    defer run1.deinit(gpa);

    try std.testing.expect(run1.summary.ok());
    try std.testing.expect(run1.summary.steps_run > 0);
    try std.testing.expectEqual(@as(usize, 0), run1.diagnostics.len);
    try std.testing.expect(run1.modules_updated);

    var found_build_options: ?[]const u8 = null;
    for (session.moduleSlice()) |m| {
        if (std.mem.eql(u8, m.name, "build_options")) {
            found_build_options = m.root_source_path;
        }
    }
    try std.testing.expect(found_build_options != null);
    try std.testing.expect(std.mem.endsWith(u8, found_build_options.?, "options.zig"));

    // Verify the resolved generated file actually exists on disk.
    const opt_file = try Io.Dir.cwd().openFile(io, found_build_options.?, .{});
    opt_file.close(io);

    // 2nd run on the SAME persistent BSP session after introducing a type error with notes!
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/main.zig",
        .data =
        \\const opts = @import("build_options");
        \\fn takeByte(v: u8) void {
        \\    _ = v;
        \\}
        \\pub fn main() void {
        \\    var runtime_val: u32 = opts.magic;
        \\    _ = &runtime_val;
        \\    takeByte(runtime_val);
        \\}
        \\
        ,
    });

    var run2 = try session.run(.check);
    defer run2.deinit(gpa);

    try std.testing.expect(!run2.summary.ok());
    try std.testing.expect(run2.diagnostics.len >= 1);
    const diag = run2.diagnostics[0];
    try std.testing.expect(std.mem.endsWith(u8, diag.file_path, "src/main.zig"));
    try std.testing.expectEqual(@as(u32, 7), diag.line);
    try std.testing.expect(diag.end_column > diag.column);
    try std.testing.expect(diag.notes.len >= 1);
}

test "PersistentSession live BSP: bsp_configuration_failed captures build.zig diagnostics cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = try discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const tmp_abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(tmp_abs);

    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig",
        .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b;
        \\    const broken: u8 = "not a u8";
        \\    _ = broken;
        \\}
        \\
        ,
    });

    var session = try PersistentSession.start(gpa, io, env.zig_exe, tmp_abs, .{
        .zig_lib_dir = env.lib_dir,
        .global_cache_dir = if (env.global_cache_dir.len > 0) env.global_cache_dir else null,
    });
    defer session.deinit();

    try std.testing.expect(!session.isConfigured());
    try std.testing.expect(session.configDiagnostics().len >= 1);
    try std.testing.expect(std.mem.endsWith(u8, session.configDiagnostics()[0].file_path, "build.zig"));
    try std.testing.expectError(error.SessionNotAlive, session.run(.check));

    // Repair build.zig and verify `restart()` recovers the session cleanly.
    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig",
        .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.step("check", "noop");
        \\}
        \\
        ,
    });
    try session.restart();
    try std.testing.expect(session.isConfigured());
    try std.testing.expectEqual(@as(usize, 0), session.configDiagnostics().len);
    var ok_run = try session.run(.{ .named = "check" });
    defer ok_run.deinit(gpa);
    try std.testing.expect(ok_run.summary.ok());
}

test "PersistentSession live BSP: zls self-check across repeated checks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Only run self-check when invoked from the zls repository root.
    const build_zig = Io.Dir.cwd().openFile(io, "build.zig", .{}) catch return;
    build_zig.close(io);

    var env = try discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);

    var session = try PersistentSession.start(gpa, io, env.zig_exe, cwd, .{
        .zig_lib_dir = env.lib_dir,
        .global_cache_dir = if (env.global_cache_dir.len > 0) env.global_cache_dir else null,
    });
    defer session.deinit();

    try std.testing.expect(session.isConfigured());
    try std.testing.expect(session.impl.check_step != null);
    try std.testing.expect(session.impl.test_step != null);
    try std.testing.expect(session.findStep("check") != null);

    // Confirm zls's own `zls` module was discovered from Configuration.
    var saw_zls_mod = false;
    for (session.moduleSlice()) |m| {
        if (std.mem.eql(u8, m.name, "zls")) saw_zls_mod = true;
    }
    try std.testing.expect(saw_zls_mod);

    // Run `check` twice on the same live session.
    var r1 = try session.run(.check);
    defer r1.deinit(gpa);
    try std.testing.expect(r1.summary.steps_run > 0);

    var r2 = try session.run(.check);
    defer r2.deinit(gpa);
    try std.testing.expect(r2.summary.steps_run > 0);
}

test "parseBuildZonDependencies extracts path, hash, and escaped dependency names" {
    const gpa = std.testing.allocator;
    const zon: [:0]const u8 =
        \\.{
        \\    .name = .demo,
        \\    .version = "0.1.0",
        \\    // dependencies section
        \\    .dependencies = .{
        \\        .wing = .{
        \\            .path = "../wing",
        \\        },
        \\        .@"translate-c" = .{
        \\            .url = "https://example.invalid/tc.tar.gz",
        \\            .hash = "translate_c-0.1.0-abc123",
        \\        },
        \\    },
        \\}
    ;

    const deps = try parseBuildZonDependencies(gpa, zon);
    defer {
        for (deps) |*d| d.deinit(gpa);
        gpa.free(deps);
    }

    try std.testing.expectEqual(@as(usize, 2), deps.len);
    try std.testing.expectEqualStrings("wing", deps[0].name);
    try std.testing.expectEqualStrings("../wing", deps[0].path.?);
    try std.testing.expect(deps[0].hash == null);

    try std.testing.expectEqualStrings("translate-c", deps[1].name);
    try std.testing.expect(deps[1].path == null);
    try std.testing.expectEqualStrings("translate_c-0.1.0-abc123", deps[1].hash.?);
}

test "PersistentSession.processWatchFrame decodes watch build cycle and error events" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var session: PersistentSession = .{
        .impl = .{
            .gpa = gpa,
            .io = io,
            .zig_exe = try gpa.dupe(u8, "zig"),
            .project_dir = try gpa.dupe(u8, "/proj"),
            .local_cache_dir = try gpa.dupe(u8, "/proj/.zig-cache"),
            .all_step_names = blk: {
                const names = try gpa.alloc([]u8, 2);
                names[0] = try gpa.dupe(u8, "compile");
                names[1] = try gpa.dupe(u8, "check");
                break :blk names;
            },
            .state = .closed,
        },
    };
    defer session.deinit();

    // 1. bsp_build_started
    var ev1 = (try session.impl.processWatchFrame(.bsp_build_started, &.{})).?;
    defer ev1.deinit(gpa);
    try std.testing.expect(ev1 == .build_started);

    // 2. bsp_step_started (internal timestamp tracking, returns null)
    var step_idx_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &step_idx_bytes, 0, .little);
    const ev_start = try session.impl.processWatchFrame(.bsp_step_started, &step_idx_bytes);
    try std.testing.expect(ev_start == null);

    // 3. bsp_step_completed with an ErrorBundle + GeneratedFile
    var wip: ErrorBundle.Wip = try .init(gpa);
    defer wip.deinit();
    const loc = try wip.addSourceLocation(.{
        .src_path = try wip.addString("src/app.zig"),
        .line = 3,
        .column = 4,
        .span_start = 4,
        .span_main = 4,
        .span_end = 10,
    });
    try wip.addRootErrorMessage(.{
        .msg = try wip.addString("watch build type error"),
        .src_loc = loc,
    });
    var eb = try wip.toOwnedBundle("");
    defer eb.deinit(gpa);

    const gf_sub = "c/hash/options.zig";
    var wire: Io.Writer.Allocating = .init(gpa);
    defer wire.deinit();
    try wire.writer.writeStruct(ZigServer.Message.BuildStepCompleted{
        .step_index = @fromBackingInt(@as(u32, 0)),
        .status = .failure,
        .error_bundle = .{
            .extra_len = @intCast(eb.extra.len),
            .string_bytes_len = @intCast(eb.string_bytes.len),
        },
        .generated_files_len = 1,
    }, .little);
    try wire.writer.writeSliceEndian(u32, eb.extra, .little);
    try wire.writer.writeAll(eb.string_bytes);
    try wire.writer.writeStruct(ZigServer.Message.GeneratedFile{
        .index = @fromBackingInt(@as(u32, 2)),
        .path_len = @intCast(gf_sub.len),
    }, .little);
    try wire.writer.writeByte(@backingInt(ZigServer.Message.PathPrefix.local_cache));
    try wire.writer.writeAll(gf_sub);

    var ev2 = (try session.impl.processWatchFrame(.bsp_step_completed, wire.written())).?;
    defer ev2.deinit(gpa);
    try std.testing.expect(ev2 == .step_completed);
    try std.testing.expectEqualStrings("compile", ev2.step_completed.name);
    try std.testing.expectEqual(StepStatus.failure, ev2.step_completed.status);
    try std.testing.expectEqual(@as(u32, 1), ev2.step_completed.diagnostic_count);
    try std.testing.expectEqual(@as(u32, 1), ev2.step_completed.generated_file_count);
    try std.testing.expectEqualStrings(
        "/proj/.zig-cache/c/hash/options.zig",
        session.generatedFilePath(@fromBackingInt(@as(u32, 2))).?,
    );

    // 4. bsp_build_completed
    var ev3 = (try session.impl.processWatchFrame(.bsp_build_completed, &.{})).?;
    defer ev3.deinit(gpa);
    try std.testing.expect(ev3 == .build_completed);
    try std.testing.expect(!ev3.build_completed.summary.ok());
    try std.testing.expectEqual(@as(u32, 1), ev3.build_completed.summary.steps_failed);
    try std.testing.expectEqual(@as(usize, 1), ev3.build_completed.diagnostics.len);
    try std.testing.expectEqualStrings("watch build type error", ev3.build_completed.diagnostics[0].message);

    // 5. bsp_configuration_failed populates configDiagnostics() and ends watch stream cleanly (nextWatchEvent -> null)
    var cfg_wire: Io.Writer.Allocating = .init(gpa);
    defer cfg_wire.deinit();
    try cfg_wire.writer.writeStruct(ZigServer.Message.ErrorBundle{
        .extra_len = @intCast(eb.extra.len),
        .string_bytes_len = @intCast(eb.string_bytes.len),
    }, .little);
    try cfg_wire.writer.writeSliceEndian(u32, eb.extra, .little);
    try cfg_wire.writer.writeAll(eb.string_bytes);

    var ev4 = (try session.impl.processWatchFrame(.bsp_configuration_failed, cfg_wire.written())).?;
    defer ev4.deinit(gpa);
    try std.testing.expect(ev4 == .configuration_failed);
    try std.testing.expectEqual(@as(usize, 1), ev4.configuration_failed.len);
    try std.testing.expectEqual(@as(usize, 1), session.configDiagnostics().len);
    try std.testing.expectEqual(@as(?WatchEvent, null), try session.nextWatchEvent());
}

test "PersistentSession live BSP: scoped per-module import isolation and build.zig dependency edges" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = try discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const tmp_abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(tmp_abs);

    // Create a sibling local dependency package inside tmpDir: `dep_pkg/`
    const dep_fp: u64 = (@as(u64, std.hash.Crc32.hash("dep_pkg")) << 32) | 1;
    const app_fp: u64 = (@as(u64, std.hash.Crc32.hash("app")) << 32) | 2;
    const dep_zon = try gpa.print(
        \\.{{
        \\    .name = .dep_pkg,
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x{x},
        \\    .paths = .{{"build.zig", "build.zig.zon", "src"}},
        \\}}
        \\
    , .{dep_fp});
    defer gpa.free(dep_zon);
    const app_zon = try gpa.print(
        \\.{{
        \\    .name = .app,
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x{x},
        \\    .dependencies = .{{
        \\        .dep_pkg = .{{ .path = "../dep_pkg" }},
        \\    }},
        \\    .paths = .{{"build.zig", "build.zig.zon", "src"}},
        \\}}
        \\
    , .{app_fp});
    defer gpa.free(app_zon);

    try tmp.dir.createDirPath(io, "dep_pkg/src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "dep_pkg/build.zig.zon",
        .data = dep_zon,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "dep_pkg/build.zig",
        .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.addModule("dep_mod", .{ .root_source_file = b.path("src/lib.zig") });
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "dep_pkg/src/lib.zig",
        .data = "pub const val: u32 = 7;\n",
    });

    // Main project with two modules (`mod_a` and `mod_b`) that BOTH import `"shared"`
    // pointing to DIFFERENT source files, PLUS a `.generated` `build_options` module,
    // PLUS a `build.zig.zon` dependency `dep_pkg`.
    try tmp.dir.createDirPath(io, "app/src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "app/build.zig.zon",
        .data = app_zon,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "app/build.zig",
        .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const dep = b.dependency("dep_pkg", .{});
        \\    const opts = b.addOptions();
        \\    opts.addOption(u32, "n", 1);
        \\    const shared_a = b.createModule(.{ .root_source_file = b.path("src/shared_a.zig"), .target = target, .optimize = optimize });
        \\    const shared_b = b.createModule(.{ .root_source_file = b.path("src/shared_b.zig"), .target = target, .optimize = optimize });
        \\    const mod_a = b.createModule(.{
        \\        .root_source_file = b.path("src/mod_a.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\        .imports = &.{
        \\            .{ .name = "shared", .module = shared_a },
        \\            .{ .name = "build_options", .module = opts.createModule() },
        \\            .{ .name = "dep_mod", .module = dep.module("dep_mod") },
        \\        },
        \\    });
        \\    const mod_b = b.createModule(.{
        \\        .root_source_file = b.path("src/mod_b.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\        .imports = &.{
        \\            .{ .name = "shared", .module = shared_b },
        \\        },
        \\    });
        \\    const root = b.createModule(.{
        \\        .root_source_file = b.path("src/main.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\        .imports = &.{
        \\            .{ .name = "mod_a", .module = mod_a },
        \\            .{ .name = "mod_b", .module = mod_b },
        \\        },
        \\    });
        \\    const exe = b.addExecutable(.{ .name = "app", .root_module = root });
        \\    const check = b.step("check", "check");
        \\    check.dependOn(&exe.step);
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/src/shared_a.zig", .data = "pub const id = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/src/shared_b.zig", .data = "pub const id = 2;\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "app/src/mod_a.zig",
        .data = "pub const s = @import(\"shared\").id + @import(\"build_options\").n + @import(\"dep_mod\").val;\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "app/src/mod_b.zig",
        .data = "pub const s = @import(\"shared\").id;\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "app/src/main.zig",
        .data = "pub fn main() void { _ = @import(\"mod_a\").s + @import(\"mod_b\").s; }\n",
    });

    const app_abs = try std.Io.Dir.path.resolve(gpa, &.{ tmp_abs, "app" });
    defer gpa.free(app_abs);

    var snap = try runOnce(gpa, io, env.zig_exe, app_abs, .{
        .zig_lib_dir = env.lib_dir,
        .global_cache_dir = if (env.global_cache_dir.len > 0) env.global_cache_dir else null,
    }, .check);
    defer snap.deinit(gpa);

    try std.testing.expect(snap.configured);
    try std.testing.expect(snap.summary.ok());
    try std.testing.expectEqual(@as(usize, 0), snap.diagnostics.len);

    var saw_mod_a_shared_a = false;
    var saw_mod_b_shared_b = false;
    var saw_mod_a_options = false;
    var saw_build_zig_dep_pkg = false;

    for (snap.scoped_imports) |si| {
        if (std.mem.endsWith(u8, si.owner_root_path, "app/src/mod_a.zig") and
            std.mem.eql(u8, si.import_name, "shared") and
            std.mem.endsWith(u8, si.target_root_path, "app/src/shared_a.zig"))
        {
            saw_mod_a_shared_a = true;
        }
        if (std.mem.endsWith(u8, si.owner_root_path, "app/src/mod_b.zig") and
            std.mem.eql(u8, si.import_name, "shared") and
            std.mem.endsWith(u8, si.target_root_path, "app/src/shared_b.zig"))
        {
            saw_mod_b_shared_b = true;
        }
        if (std.mem.endsWith(u8, si.owner_root_path, "app/src/mod_a.zig") and
            std.mem.eql(u8, si.import_name, "build_options") and
            std.mem.endsWith(u8, si.target_root_path, "options.zig"))
        {
            saw_mod_a_options = true;
        }
        if (std.mem.endsWith(u8, si.owner_root_path, "app/build.zig") and
            std.mem.eql(u8, si.import_name, "dep_pkg") and
            std.mem.endsWith(u8, si.target_root_path, "dep_pkg/build.zig"))
        {
            saw_build_zig_dep_pkg = true;
        }
    }

    try std.testing.expect(saw_mod_a_shared_a);
    try std.testing.expect(saw_mod_b_shared_b);
    try std.testing.expect(saw_mod_a_options);
    try std.testing.expect(saw_build_zig_dep_pkg);
}

test "runOnce(.test) and PersistentSession.run(.test) execute Zig 0.17 test steps natively" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = try discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const tmp_abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(tmp_abs);

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig",
        .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const mod = b.createModule(.{
        \\        .root_source_file = b.path("src/math.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\    });
        \\    const tests = b.addTest(.{ .root_module = mod });
        \\    const run_tests = b.addRunArtifact(tests);
        \\    const test_step = b.step("test", "Run unit tests");
        \\    test_step.dependOn(&run_tests.step);
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/math.zig",
        .data =
        \\const std = @import("std");
        \\pub fn add(a: i32, b: i32) i32 { return a + b; }
        \\test "add" { try std.testing.expectEqual(@as(i32, 5), add(2, 3)); }
        \\
        ,
    });

    // 1. One-shot `runOnce(.test)` on passing project
    var snap = try runOnce(gpa, io, env.zig_exe, tmp_abs, .{
        .zig_lib_dir = env.lib_dir,
        .global_cache_dir = if (env.global_cache_dir.len > 0) env.global_cache_dir else null,
    }, .@"test");
    defer snap.deinit(gpa);
    try std.testing.expect(snap.test_step != null);
    try std.testing.expect(snap.summary.ok());
    try std.testing.expect(snap.summary.steps_run > 0);
    try std.testing.expectEqual(@as(usize, 0), snap.diagnostics.len);

    // 2. Persistent `runTest()` catching a compile error introduced after edit
    var session = try PersistentSession.start(gpa, io, env.zig_exe, tmp_abs, .{
        .zig_lib_dir = env.lib_dir,
        .global_cache_dir = if (env.global_cache_dir.len > 0) env.global_cache_dir else null,
    });
    defer session.deinit();

    var pass_run = try session.run(.@"test");
    defer pass_run.deinit(gpa);
    try std.testing.expect(pass_run.summary.ok());

    try tmp.dir.writeFile(io, .{
        .sub_path = "src/math.zig",
        .data =
        \\pub fn add(a: i32, b: i32) i32 { return a + b; }
        \\test "broken" { const x: u8 = "bad"; _ = x; }
        \\
        ,
    });

    var fail_run = try session.run(.@"test");
    defer fail_run.deinit(gpa);
    try std.testing.expect(!fail_run.summary.ok());
    try std.testing.expect(fail_run.diagnostics.len >= 1);
}

test "PersistentSession live BSP: native watch mode streams initial build and incremental rebuild" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = try discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const tmp_abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(tmp_abs);

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig",
        .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const exe = b.addExecutable(.{
        \\        .name = "watch_demo",
        \\        .root_module = b.createModule(.{
        \\            .root_source_file = b.path("src/main.zig"),
        \\            .target = target,
        \\            .optimize = optimize,
        \\        }),
        \\    });
        \\    const check = b.step("check", "check");
        \\    check.dependOn(&exe.step);
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/main.zig",
        .data = "pub fn main() void {}\n",
    });

    var session = try PersistentSession.start(gpa, io, env.zig_exe, tmp_abs, .{
        .zig_lib_dir = env.lib_dir,
        .global_cache_dir = if (env.global_cache_dir.len > 0) env.global_cache_dir else null,
    });
    defer session.deinit();

    if (!session.watchSupported()) return;

    // Calling `nextWatchEvent` before `startWatch` must return `error.NotWatching`, not hang!
    try std.testing.expectError(error.NotWatching, session.nextWatchEvent());

    try session.startWatch(.check);
    try std.testing.expect(session.isWatching());
    try std.testing.expectError(error.AlreadyWatching, session.run(.check));

    // Drain initial build cycle
    var saw_start1 = false;
    var saw_step1 = false;
    var saw_done1 = false;
    while (try session.nextWatchEvent()) |ev_val| {
        var ev = ev_val;
        defer ev.deinit(gpa);
        switch (ev) {
            .build_started => saw_start1 = true,
            .step_completed => saw_step1 = true,
            .build_completed => |rr| {
                try std.testing.expect(rr.summary.ok());
                try std.testing.expectEqual(@as(usize, 0), rr.diagnostics.len);
                saw_done1 = true;
                break;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_start1 and saw_step1 and saw_done1);

    // Give Zig 0.17 Maker a brief moment after `bsp_build_completed` to arm
    // OS file-system watching (`Watch.init` + `FSEventStreamStart` on macOS).
    try io.sleep(.fromMilliseconds(250), .awake);

    // Mutate source file and confirm Zig 0.17 native watcher automatically triggers rebuild
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/main.zig",
        .data =
        \\pub fn main() void {
        \\    const bad: u8 = "oops";
        \\    _ = bad;
        \\}
        \\
        ,
    });

    var saw_done2 = false;
    while (try session.nextWatchEvent()) |ev_val| {
        var ev = ev_val;
        defer ev.deinit(gpa);
        switch (ev) {
            .build_completed => |rr| {
                try std.testing.expect(!rr.summary.ok());
                try std.testing.expect(rr.diagnostics.len >= 1);
                saw_done2 = true;
                break;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_done2);
}

test "fetchBuiltinSource fetches live Zig 0.17 builtin module source" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const src = try fetchBuiltinSource(gpa, io, null);
    defer gpa.free(src);

    try std.testing.expect(src.len > 100);
    try std.testing.expect(std.mem.find(u8, src, "pub const zig_version_string =") != null);
    try std.testing.expect(std.mem.find(u8, src, "pub const target:") != null or
        std.mem.find(u8, src, "pub const target =") != null);
}

test "PersistentSession live BSP: cold-start Step.Options, available_options, build_args, check_step_name, warmGeneratedSteps" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = try discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const tmp_abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(tmp_abs);

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig",
        .data =
        \\const std = @import("std");
        \\const RunMode = enum { fast, safe };
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const feature_x = b.option(bool, "feature_x", "Enable feature X") orelse false;
        \\    const run_mode = b.option(RunMode, "run_mode", "Execution mode") orelse .fast;
        \\    _ = run_mode;
        \\    const opts = b.addOptions();
        \\    opts.addOption(bool, "feature_x", feature_x);
        \\    const wf = b.addWriteFiles();
        \\    const gen_zig = wf.add("gen.zig", "pub const answer: u32 = 99;\n");
        \\    const gen_mod = b.createModule(.{
        \\        .root_source_file = gen_zig,
        \\        .target = target,
        \\        .optimize = optimize,
        \\    });
        \\    const root_mod = b.createModule(.{
        \\        .root_source_file = b.path("src/main.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\        .imports = &.{
        \\            .{ .name = "build_options", .module = opts.createModule() },
        \\            .{ .name = "gen_mod", .module = gen_mod },
        \\        },
        \\    });
        \\    const exe = b.addExecutable(.{ .name = "wave3_demo", .root_module = root_mod });
        \\    const custom = b.step("custom-check", "Custom check step");
        \\    custom.dependOn(&exe.step);
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/main.zig",
        .data =
        \\const opts = @import("build_options");
        \\const gen = @import("gen_mod");
        \\pub fn main() void {
        \\    if (opts.feature_x) {
        \\        _ = gen.answer;
        \\    }
        \\}
        \\
        ,
    });

    var session = try PersistentSession.start(gpa, io, env.zig_exe, tmp_abs, .{
        .zig_lib_dir = env.lib_dir,
        .global_cache_dir = if (env.global_cache_dir.len > 0) env.global_cache_dir else null,
        .check_step_name = "custom-check",
        .build_args = &.{"-Dfeature_x=true"},
    });
    defer session.deinit();

    try std.testing.expect(session.isConfigured());

    // 1. Cold-start `Step.Options.contents` available BEFORE running any build step,
    //    AND materialized on disk so IDE clients can open `definition` `file://` targets!
    var saw_cold_opts = false;
    for (session.inMemoryModuleSlice()) |im| {
        if (std.mem.eql(u8, im.name, "build_options")) {
            try std.testing.expect(std.mem.find(u8, im.source, "pub const feature_x: bool = true;") != null);
            try std.testing.expect(fileExists(io, im.virtual_path));
            const disk_bytes = try Io.Dir.cwd().readFileAlloc(io, im.virtual_path, gpa, .limited(1024 * 1024));
            defer gpa.free(disk_bytes);
            try std.testing.expectEqualStrings(im.source, disk_bytes);
            saw_cold_opts = true;
        }
    }
    try std.testing.expect(saw_cold_opts);

    // 2. `available_options` extracted with types & enum variants
    var saw_feature_x_opt = false;
    var saw_run_mode_opt = false;
    for (session.availableOptionSlice()) |ao| {
        if (std.mem.eql(u8, ao.name, "feature_x")) {
            try std.testing.expectEqual(Configuration.AvailableOption.Type.bool, ao.type);
            try std.testing.expectEqualStrings("Enable feature X", ao.description);
            saw_feature_x_opt = true;
        }
        if (std.mem.eql(u8, ao.name, "run_mode")) {
            try std.testing.expectEqual(Configuration.AvailableOption.Type.@"enum", ao.type);
            try std.testing.expectEqual(@as(usize, 2), ao.enum_options.len);
            saw_run_mode_opt = true;
        }
    }
    try std.testing.expect(saw_feature_x_opt);
    try std.testing.expect(saw_run_mode_opt);

    // 3. Targeted `warmGeneratedSteps()` materializes only the WriteFile producer
    try std.testing.expect(session.hasUnwarmedGeneratedSteps());
    var warm1 = try session.warmGeneratedSteps();
    defer warm1.deinit(gpa);
    try std.testing.expect(warm1.summary.ok());
    try std.testing.expect(warm1.modules_updated);
    try std.testing.expect(!session.hasUnwarmedGeneratedSteps());

    var resolved_gen_path: ?[]const u8 = null;
    for (session.moduleSlice()) |m| {
        if (std.mem.eql(u8, m.name, "gen_mod")) resolved_gen_path = m.root_source_path;
    }
    try std.testing.expect(resolved_gen_path != null);
    try std.testing.expect(std.mem.endsWith(u8, resolved_gen_path.?, "gen.zig"));
    try std.testing.expect(fileExists(io, resolved_gen_path.?));

    // Second warm call is a zero-RPC no-op.
    var warm2 = try session.warmGeneratedSteps();
    defer warm2.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 0), warm2.summary.steps_run);

    // 4. `run(.check)` honors custom `check_step_name = "custom-check"`
    var check_run = try session.run(.check);
    defer check_run.deinit(gpa);
    try std.testing.expect(check_run.summary.ok());
    try std.testing.expectEqual(@as(usize, 0), check_run.diagnostics.len);
}

test "findNearestBuildRoot discovers nested subproject build.zig and respects stop_dir" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const root_abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root_abs);

    try tmp.dir.createDirPath(io, "packages/sub/src/deep");
    try tmp.dir.createDirPath(io, "other/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "pub fn build() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "packages/sub/build.zig", .data = "pub fn build() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "packages/sub/src/deep/mod.zig", .data = "pub const x = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other/src/main.zig", .data = "pub const y = 2;\n" });

    const sub_dir = try std.Io.Dir.path.resolve(gpa, &.{ root_abs, "packages", "sub" });
    defer gpa.free(sub_dir);
    const deep_file = try std.Io.Dir.path.resolve(gpa, &.{ sub_dir, "src", "deep", "mod.zig" });
    defer gpa.free(deep_file);
    const unsaved_file = try std.Io.Dir.path.resolve(gpa, &.{ sub_dir, "src", "deep", "unsaved.zig" });
    defer gpa.free(unsaved_file);
    const other_file = try std.Io.Dir.path.resolve(gpa, &.{ root_abs, "other", "src", "main.zig" });
    defer gpa.free(other_file);
    const stop_inside = try std.Io.Dir.path.resolve(gpa, &.{ sub_dir, "src" });
    defer gpa.free(stop_inside);

    // 1. Nested subproject file resolves to `packages/sub`
    const found_sub = (try findNearestBuildRoot(gpa, io, deep_file, root_abs)).?;
    defer gpa.free(found_sub);
    try std.testing.expectEqualStrings(sub_dir, found_sub);

    // 2. Directory input directly matching subproject root resolves immediately
    const found_dir = (try findNearestBuildRoot(gpa, io, sub_dir, root_abs)).?;
    defer gpa.free(found_dir);
    try std.testing.expectEqualStrings(sub_dir, found_dir);

    // 3. Unsaved (non-existent) file inside subproject still resolves to `packages/sub`
    const found_unsaved = (try findNearestBuildRoot(gpa, io, unsaved_file, root_abs)).?;
    defer gpa.free(found_unsaved);
    try std.testing.expectEqualStrings(sub_dir, found_unsaved);

    // 4. File outside subproject falls back to monorepo root (checking `stop_dir` inclusive)
    const found_root = (try findNearestBuildRoot(gpa, io, other_file, root_abs)).?;
    defer gpa.free(found_root);
    try std.testing.expectEqualStrings(root_abs, found_root);

    // 5. Tight `stop_dir` above no `build.zig` returns null cleanly
    const stopped = try findNearestBuildRoot(gpa, io, deep_file, stop_inside);
    try std.testing.expect(stopped == null);
}

test "deduplicateDiagnostics collapses duplicates while preferring entries with notes" {
    const gpa = std.testing.allocator;

    var list: std.ArrayList(CompilerDiagnostic) = .empty;
    defer {
        for (list.items) |*d| d.deinit(gpa);
        list.deinit(gpa);
    }

    // 1st occurrence: no notes
    try list.append(gpa, .{
        .file_path = try gpa.dupe(u8, "/proj/src/shared.zig"),
        .line = 4,
        .column = 10,
        .message = try gpa.dupe(u8, "expected type 'u8', found 'u32'"),
    });
    // Distinct diagnostic in between
    try list.append(gpa, .{
        .file_path = try gpa.dupe(u8, "/proj/src/other.zig"),
        .line = 1,
        .column = 2,
        .message = try gpa.dupe(u8, "undeclared identifier 'foo'"),
    });
    // 2nd occurrence of 1st diagnostic, WITH a compiler note (should upgrade kept entry)
    const notes = try gpa.alloc(DiagnosticNote, 1);
    notes[0] = .{
        .file_path = null,
        .message = try gpa.dupe(u8, "note: unsigned 8-bit int cannot represent all u32 values"),
    };
    try list.append(gpa, .{
        .file_path = try gpa.dupe(u8, "/proj/src/shared.zig"),
        .line = 4,
        .column = 10,
        .message = try gpa.dupe(u8, "expected type 'u8', found 'u32'"),
        .notes = notes,
    });
    // 3rd occurrence of 1st diagnostic (verifies map key stayed valid after upgrade!)
    try list.append(gpa, .{
        .file_path = try gpa.dupe(u8, "/proj/src/shared.zig"),
        .line = 4,
        .column = 10,
        .message = try gpa.dupe(u8, "expected type 'u8', found 'u32'"),
    });

    try deduplicateDiagnostics(gpa, &list);

    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqualStrings("/proj/src/shared.zig", list.items[0].file_path);
    try std.testing.expectEqual(@as(usize, 1), list.items[0].notes.len);
    try std.testing.expectEqualStrings("/proj/src/other.zig", list.items[1].file_path);
}

test "PersistentSession live BSP: smart compile-step fallback skips install copies and deduplicates shared errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = try discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const tmp_abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(tmp_abs);

    // Build with NO explicit "check" step and TWO installed executables sharing `src/shared.zig`.
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig",
        .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const shared = b.createModule(.{
        \\        .root_source_file = b.path("src/shared.zig"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\    });
        \\    const exe_a = b.addExecutable(.{
        \\        .name = "exe_a",
        \\        .root_module = b.createModule(.{
        \\            .root_source_file = b.path("src/a.zig"),
        \\            .target = target,
        \\            .optimize = optimize,
        \\            .imports = &.{.{ .name = "shared", .module = shared }},
        \\        }),
        \\    });
        \\    const exe_b = b.addExecutable(.{
        \\        .name = "exe_b",
        \\        .root_module = b.createModule(.{
        \\            .root_source_file = b.path("src/b.zig"),
        \\            .target = target,
        \\            .optimize = optimize,
        \\            .imports = &.{.{ .name = "shared", .module = shared }},
        \\        }),
        \\    });
        \\    b.installArtifact(exe_a);
        \\    b.installArtifact(exe_b);
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/shared.zig", .data = "pub const val: u32 = 42;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "pub fn main() void { _ = @import(\"shared\").val; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/b.zig", .data = "pub fn main() void { _ = @import(\"shared\").val; }\n" });

    var session = try PersistentSession.start(gpa, io, env.zig_exe, tmp_abs, .{
        .zig_lib_dir = env.lib_dir,
        .global_cache_dir = if (env.global_cache_dir.len > 0) env.global_cache_dir else null,
    });
    defer session.deinit();

    try std.testing.expect(session.impl.check_step == null);
    try std.testing.expectEqual(@as(usize, 2), session.impl.fallback_compile_steps.len);

    // 1. Clean check runs BOTH compile steps directly WITHOUT creating `zig-out/`!
    var run1 = try session.run(.check);
    defer run1.deinit(gpa);
    try std.testing.expect(run1.summary.ok());
    try std.testing.expectEqual(@as(u32, 2), run1.summary.steps_succeeded);

    const zig_out = try std.Io.Dir.path.resolve(gpa, &.{ tmp_abs, "zig-out" });
    defer gpa.free(zig_out);
    if (Io.Dir.cwd().openDir(io, zig_out, .{})) |d| {
        d.close(io);
        return error.UnexpectedInstallDirCreated;
    } else |_| {}

    // 2. Introduce a shared compile error: both `exe_a` and `exe_b` fail,
    //    yet `run2.diagnostics` collapses the duplicate error down to 1!
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/shared.zig",
        .data = "pub const val: u8 = \"not_a_u8\";\n",
    });

    var run2 = try session.run(.check);
    defer run2.deinit(gpa);
    try std.testing.expect(!run2.summary.ok());
    try std.testing.expectEqual(@as(u32, 2), run2.summary.steps_failed);
    try std.testing.expectEqual(@as(usize, 1), run2.diagnostics.len);
    try std.testing.expect(std.mem.endsWith(u8, run2.diagnostics[0].file_path, "src/shared.zig"));
}

test "PersistentSession.start cleans up without double-free or leak when build.zig is missing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = try discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Use a unique directory outside the repo so `zig build --listen=-` cannot walk up
    // past `.zig-cache/tmp` to `zls/build.zig`, forcing a real `UnexpectedBspEof` failure.
    const iso_dir = try gpa.print("/tmp/zls-nobuild-{s}", .{&tmp.sub_path});
    defer gpa.free(iso_dir);
    try Io.Dir.cwd().createDirPath(io, iso_dir);
    defer Io.Dir.cwd().deleteTree(io, iso_dir) catch {};

    try std.testing.expect(!hasBuildZig(gpa, io, iso_dir));

    // Populate every optional allocation field so all owned buffers are exercised on failure.
    if (PersistentSession.start(gpa, io, env.zig_exe, iso_dir, .{
        .local_cache_dir = iso_dir,
        .zig_lib_dir = env.lib_dir,
        .global_cache_dir = if (env.global_cache_dir.len > 0) env.global_cache_dir else iso_dir,
        .check_step_name = "check",
        .build_args = &.{"-Doptimize=Debug"},
    })) |s| {
        var owned = s;
        owned.deinit();
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.UnexpectedBspEof, err);
    }
}

test "R4: negative BSP decoder, ErrorBundle bounds, Windows ZON escapes, and OOM resilience" {
    const gpa = std.testing.allocator;

    // 1. OOM-bomb `generated_files_len = 0xFFFFFFFF` must fail cleanly before allocation!
    var bomb: [@sizeOf(ZigServer.Message.BuildStepCompleted)]u8 = undefined;
    {
        var w: Io.Writer = .fixed(&bomb);
        try w.writeStruct(ZigServer.Message.BuildStepCompleted{
            .step_index = @fromBackingInt(@as(u32, 0)),
            .status = .success,
            .error_bundle = .{ .extra_len = 0, .string_bytes_len = 0 },
            .generated_files_len = std.math.maxInt(u32),
        }, .little);
    }
    try std.testing.expectError(error.InvalidStepCompleted, decodeBuildStepCompleted(gpa, &bomb));

    // 1b. Invalid exhaustive `Status = 99` must return `InvalidStepCompleted` (never UB/panic).
    var bad_status: [@sizeOf(ZigServer.Message.BuildStepCompleted)]u8 = @splat(0);
    std.mem.writeInt(u32, bad_status[4..8], 99, .little);
    try std.testing.expectError(error.InvalidStepCompleted, decodeBuildStepCompleted(gpa, &bad_status));

    // 1c. 16-byte `bsp_configuration_failed` OOM bomb (`extra_len = 0xFFFFFFFF`) must reject before alloc.
    var eb_bomb: [@sizeOf(ZigServer.Message.ErrorBundle)]u8 = undefined;
    {
        var w: Io.Writer = .fixed(&eb_bomb);
        try w.writeStruct(ZigServer.Message.ErrorBundle{
            .extra_len = std.math.maxInt(u32),
            .string_bytes_len = 0,
        }, .little);
    }
    try std.testing.expectError(error.InvalidErrorBundle, safeAllocErrorBundle(gpa, &eb_bomb));

    // 1d. Cyclic `ErrorBundle` note graph must terminate cleanly via visited set (no zip bomb).
    // extra layout: [0..3]=ErrorMessageList{len=1, start=3, compile_log_text=0}, [3]=msg_idx(4),
    // [4..8]=ErrorMessage{msg=0, count=1, src_loc=0, notes_len=1}, [8]=note_idx(4) (self cycle!).
    const cyclic_extra = [_]u32{ 1, 3, 0, 4, 0, 1, 0, 1, 4 };
    const cyclic_diags = try decodeErrorBundleDiagnostics(gpa, "/proj", .{
        .extra = &cyclic_extra,
        .string_bytes = "cyclic\x00",
    });
    defer {
        for (cyclic_diags) |*d| d.deinit(gpa);
        gpa.free(cyclic_diags);
    }
    try std.testing.expectEqual(@as(usize, 1), cyclic_diags.len);
    try std.testing.expectEqual(@as(usize, 0), cyclic_diags[0].notes.len);

    // 1e. `computeColumnSpan` handles maxInt(u32) without overflow and multi-line spans accurately.
    const max_span = computeColumnSpan(.{
        .src_path = 0,
        .line = 0,
        .column = std.math.maxInt(u32),
        .source_line = 0,
        .span_start = 0,
        .span_main = 0,
        .span_end = 0,
    }, null);
    try std.testing.expectEqual(std.math.maxInt(u32), max_span.start_col);
    try std.testing.expectEqual(std.math.maxInt(u32), max_span.end_col);

    const multiline_span = computeColumnSpan(.{
        .src_path = 0,
        .line = 5,
        .column = 4,
        .source_line = 0,
        .span_start = 0,
        .span_main = 20, // started on an earlier line (before_caret = 20 > column = 4)
        .span_end = 25, // 5 bytes after caret on current line
    }, "    hello_world");
    try std.testing.expectEqual(@as(u32, 0), multiline_span.start_col);
    try std.testing.expectEqual(@as(u32, 9), multiline_span.end_col);

    // 2. Malformed ErrorBundle (truncated extra, OOB message index, unterminated string) must NOT panic!
    const truncated_extra = [_]u32{1};
    try std.testing.expectError(error.InvalidErrorBundle, decodeErrorBundleDiagnostics(gpa, "/proj", .{
        .extra = &truncated_extra,
        .string_bytes = &.{},
    }));
    const bad_msg_extra = [_]u32{ 1, 999, 0 };
    try std.testing.expectError(error.InvalidErrorBundle, decodeErrorBundleDiagnostics(gpa, "/proj", .{
        .extra = &bad_msg_extra,
        .string_bytes = "unterminated",
    }));
    const unterminated_str_extra = [_]u32{ 1, 3, 0, 4, 0, 1, 0, 0 };
    try std.testing.expectError(error.InvalidErrorBundle, decodeErrorBundleDiagnostics(gpa, "/proj", .{
        .extra = &unterminated_str_extra,
        .string_bytes = "no_nul_here",
    }));

    // 3. Windows escaped path in `build.zig.zon`
    const win_zon: [:0]const u8 =
        \\.{
        \\    .name = .demo,
        \\    .version = "0.1.0",
        \\    .dependencies = .{
        \\        .dep = .{ .path = "..\\shared\\dep" },
        \\    },
        \\}
    ;
    const deps = try parseBuildZonDependencies(gpa, win_zon);
    defer {
        for (deps) |*d| d.deinit(gpa);
        gpa.free(deps);
    }
    try std.testing.expectEqual(@as(usize, 1), deps.len);
    try std.testing.expectEqualStrings("..\\shared\\dep", deps[0].path.?);

    // 4. OOM resilience on ZON parsing & diagnostic cloning
    const OomCase = struct {
        fn run(alloc: Allocator) !void {
            const z =
                \\.{
                \\    .zig_exe = "/usr/bin/zig",
                \\    .lib_dir = "/usr/lib/zig",
                \\    .std_dir = "/usr/lib/zig/std",
                \\    .version = "0.17.1",
                \\}
            ;
            var env = try parseZigEnvZon(alloc, z);
            env.deinit(alloc);

            const d = try parseBuildZonDependencies(alloc, ".{ .dependencies = .{ .a = .{ .path = \"../a\" } } }");
            for (d) |*item| item.deinit(alloc);
            alloc.free(d);

            const sample_notes = [_]DiagnosticNote{.{
                .file_path = @constCast("/proj/b.zig"),
                .line = 1,
                .column = 2,
                .end_line = 1,
                .end_column = 5,
                .message = @constCast("declared here"),
            }};
            const sample = [_]CompilerDiagnostic{.{
                .file_path = @constCast("/proj/a.zig"),
                .line = 4,
                .column = 0,
                .end_line = 4,
                .end_column = 8,
                .message = @constCast("mismatch"),
                .notes = @constCast(&sample_notes),
            }};
            const cloned = try CompilerDiagnostic.cloneSlice(alloc, &sample);
            for (cloned) |*c| c.deinit(alloc);
            alloc.free(cloned);
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, OomCase.run, .{});

    // 5. Compile-time encapsulation guard: PersistentSession must only expose private `impl`.
    comptime {
        if (@typeInfo(PersistentSession).@"struct".field_names.len != 1) {
            @compileError("PersistentSession must encapsulate all state behind private `impl`");
        }
    }
}

test "R7: BuildHost fuzz firewall on BSP step decode, ErrorBundle decode, and build.zig.zon parsing" {
    const FuzzCtx = struct {
        fn testOne(_: @This(), smith: *std.testing.Smith) anyerror!void {
            var buf: [512]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            const alloc = std.testing.allocator;

            // 1. Fuzz `decodeBuildStepCompleted` on arbitrary frame bytes.
            if (decodeBuildStepCompleted(alloc, input)) |dec_val| {
                var dec = dec_val;
                dec.deinit(alloc);
            } else |_| {}

            // 2. Fuzz `decodeErrorBundleDiagnostics` directly with u32-aligned extra + string bytes.
            if (input.len >= 8) {
                const split = input.len / 2;
                const extra_count = split / 4;
                if (extra_count > 0) {
                    const extra = try alloc.alloc(u32, extra_count);
                    defer alloc.free(extra);
                    for (0..extra_count) |i| {
                        extra[i] = std.mem.readInt(u32, input[i * 4 ..][0..4], .little);
                    }
                    if (decodeErrorBundleDiagnostics(alloc, "/proj", .{
                        .extra = extra,
                        .string_bytes = input[split..],
                    })) |diags| {
                        for (diags) |*d| d.deinit(alloc);
                        alloc.free(diags);
                    } else |_| {}
                }
            }

            // 3. Fuzz `parseBuildZonDependencies` on NUL-terminated arbitrary bytes.
            var zbuf: [513]u8 = undefined;
            @memcpy(zbuf[0..input.len], input);
            zbuf[input.len] = 0;
            if (parseBuildZonDependencies(alloc, zbuf[0..input.len :0])) |deps| {
                for (deps) |*d| d.deinit(alloc);
                alloc.free(deps);
            } else |_| {}
        }
    };
    try std.testing.fuzz(FuzzCtx{}, FuzzCtx.testOne, .{
        .corpus = &.{
            ".{ .dependencies = .{ .foo = .{ .path = \"../foo\" } } }",
            "\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00",
        },
    });
}

test "PersistentSession captures bounded child stderr on inherited step failure and failure_stderr_out on build.zig panic" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = try discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    // 1. `build.zig` panicking during `pub fn build(b: *std.Build)` hands trimmed panic stderr to `failure_stderr_out`.
    {
        var tmp_panic = std.testing.tmpDir(.{});
        defer tmp_panic.cleanup();
        const cwd = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd);
        const panic_abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp_panic.sub_path });
        defer gpa.free(panic_abs);

        try tmp_panic.dir.writeFile(io, .{
            .sub_path = "build.zig",
            .data =
            \\const std = @import("std");
            \\pub fn build(_: *std.Build) void {
            \\    @panic("boom-from-build-zig");
            \\}
            \\
            ,
        });

        var captured_err: ?[]u8 = null;
        defer if (captured_err) |s| gpa.free(s);
        if (PersistentSession.start(gpa, io, env.zig_exe, panic_abs, .{
            .zig_lib_dir = env.lib_dir,
            .global_cache_dir = if (env.global_cache_dir.len > 0) env.global_cache_dir else null,
            .failure_stderr_out = &captured_err,
        })) |s| {
            var owned = s;
            owned.deinit();
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expectEqual(error.UnexpectedBspEof, err);
            try std.testing.expect(captured_err != null);
            try std.testing.expect(std.mem.find(u8, captured_err.?, "boom-from-build-zig") != null);
        }
    }

    // 2. Cooperative `abort_flag` cancels `readFrame` promptly without hanging.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const cwd = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd);
        const tmp_abs = try std.Io.Dir.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
        defer gpa.free(tmp_abs);

        try tmp.dir.writeFile(io, .{
            .sub_path = "build.zig",
            .data =
            \\const std = @import("std");
            \\pub fn build(_: *std.Build) void {}
            \\
            ,
        });

        var abort = std.atomic.Value(bool).init(true);
        if (PersistentSession.start(gpa, io, env.zig_exe, tmp_abs, .{
            .zig_lib_dir = env.lib_dir,
            .global_cache_dir = if (env.global_cache_dir.len > 0) env.global_cache_dir else null,
            .abort_flag = &abort,
        })) |s| {
            var owned = s;
            owned.deinit();
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expectEqual(error.Canceled, err);
        }
    }
}
