//! Deep module: Zig 0.17 Native Build System Protocol (BSP) Client.
//!
//! Talks directly to `zig build --listen=-` via `std.zig.Client` / `std.zig.Server`
//! binary framing and decodes `std.Build.Configuration` + `std.zig.ErrorBundle` +
//! trailing `GeneratedFile` paths with zero `build_runner.zig` injection hacks.
//!
//! Supports both:
//! - `PersistentSession`: keeps a `zig build --listen=-` child alive across repeated
//!   saves/checks so incremental rebuilds avoid cold configurer startup.
//! - `inspectAndCheck`: one-shot convenience built directly on `PersistentSession`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Configuration = std.Build.Configuration;
const ZigServer = std.zig.Server;
const ZigClient = std.zig.Client;
const ErrorBundle = std.zig.ErrorBundle;

const Transport = @import("Transport.zig");

const BuildHost = @This();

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
};

pub const ModuleInfo = struct {
    name: []u8,
    root_source_path: []u8,
};

/// A per-module scoped `@import("<import_name>")` edge extracted from Zig 0.17's
/// `std.Build.Configuration` module graph or `build.zig` package dependencies.
///
/// Allows two packages/modules to import different targets under the same alias
/// without colliding in a flat global map.
pub const ScopedModuleImport = struct {
    owner_root_path: []u8,
    owner_dir: []u8,
    import_name: []u8,
    target_root_path: []u8,

    pub fn deinit(self: *ScopedModuleImport, gpa: Allocator) void {
        gpa.free(self.owner_root_path);
        gpa.free(self.owner_dir);
        gpa.free(self.import_name);
        gpa.free(self.target_root_path);
    }
};

pub const ZonDependency = struct {
    name: []u8,
    path: ?[]u8 = null,
    hash: ?[]u8 = null,

    pub fn deinit(self: *ZonDependency, gpa: Allocator) void {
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
    span_start: u32 = 0,
    span_main: u32 = 0,
    span_end: u32 = 0,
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
    span_start: u32 = 0,
    span_main: u32 = 0,
    span_end: u32 = 0,
    message: []u8,
    severity: Transport.DiagnosticSeverity = .@"error",
    notes: []DiagnosticNote = &.{},

    pub fn deinit(self: *CompilerDiagnostic, gpa: Allocator) void {
        gpa.free(self.file_path);
        gpa.free(self.message);
        for (self.notes) |*n| n.deinit(gpa);
        if (self.notes.len > 0) gpa.free(self.notes);
    }
};

pub const StepStatus = ZigServer.Message.BuildStepCompleted.Status;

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
    generated_file: Configuration.GeneratedFileIndex,
    /// Optional owning file path when this generated module was discovered as a
    /// scoped import (e.g. two packages with distinct `build_options`).
    owner_root_path: ?[]u8 = null,

    pub fn deinit(self: *InMemoryModule, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.virtual_path);
        gpa.free(self.source);
        if (self.owner_root_path) |p| gpa.free(p);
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
    default_step: ?Configuration.Step.Index = null,
    check_step: ?Configuration.Step.Index = null,
    test_step: ?Configuration.Step.Index = null,
    fallback_compile_steps: []Configuration.Step.Index = &.{},
    steps: []StepInfo = &.{},
    modules: []ModuleInfo = &.{},
    scoped_imports: []ScopedModuleImport = &.{},
    in_memory_modules: []InMemoryModule = &.{},
    available_options: []AvailableOptionInfo = &.{},
    diagnostics: []CompilerDiagnostic = &.{},
    summary: BuildSummary = .{},

    pub fn deinit(self: *Snapshot, gpa: Allocator) void {
        for (self.steps) |s| {
            gpa.free(s.name);
            gpa.free(s.description);
        }
        gpa.free(self.steps);
        for (self.modules) |m| {
            gpa.free(m.name);
            gpa.free(m.root_source_path);
        }
        gpa.free(self.modules);
        for (self.scoped_imports) |*si| si.deinit(gpa);
        if (self.scoped_imports.len > 0) gpa.free(self.scoped_imports);
        for (self.in_memory_modules) |*im| im.deinit(gpa);
        if (self.in_memory_modules.len > 0) gpa.free(self.in_memory_modules);
        for (self.available_options) |*ao| ao.deinit(gpa);
        if (self.available_options.len > 0) gpa.free(self.available_options);
        for (self.diagnostics) |*d| d.deinit(gpa);
        gpa.free(self.diagnostics);
        self.summary.deinit(gpa);
        self.* = .{};
    }
};

/// Base directories used to resolve `std.zig.Server.Message.PathPrefix` and
/// `std.Build.Configuration.LazyPath.Relative` paths.
pub const BasePaths = struct {
    cwd: []const u8,
    build_root: []const u8,
    local_cache: []const u8,
    global_cache: ?[]const u8 = null,
    zig_lib: ?[]const u8 = null,
    zig_exe: ?[]const u8 = null,

    pub fn prefixRoot(self: BasePaths, prefix: ZigServer.Message.PathPrefix) ?[]const u8 {
        return switch (prefix) {
            .cwd => self.cwd,
            .build_root => self.build_root,
            .local_cache => self.local_cache,
            .global_cache => self.global_cache,
            .zig_lib => self.zig_lib,
        };
    }

    pub fn resolvePrefixedPath(
        self: BasePaths,
        gpa: Allocator,
        prefix: ZigServer.Message.PathPrefix,
        sub_path: []const u8,
    ) Allocator.Error!?[]u8 {
        if (sub_path.len > 0 and std.fs.path.isAbsolute(sub_path)) {
            return try gpa.dupe(u8, sub_path);
        }
        const root = self.prefixRoot(prefix) orelse return null;
        if (sub_path.len == 0) return try gpa.dupe(u8, root);
        return try std.fs.path.resolve(gpa, &.{ root, sub_path });
    }
};

pub const SessionOptions = struct {
    zig_lib_dir: ?[]const u8 = null,
    global_cache_dir: ?[]const u8 = null,
    local_cache_dir: ?[]const u8 = null,
    /// Optional custom top-level step name for `runCheck()` / `startWatchCheck()`
    /// (falls back to `"check"` -> `default_step` when null or absent).
    check_step_name: ?[]const u8 = null,
    /// Extra CLI arguments forwarded to `zig build --listen=-` (e.g. `"-Doptimize=ReleaseSafe"`).
    build_args: []const []const u8 = &.{},
};

pub const RunResult = struct {
    diagnostics: []CompilerDiagnostic = &.{},
    summary: BuildSummary = .{},
    /// True if one or more `.generated` module paths were newly resolved or updated.
    modules_updated: bool = false,

    pub fn deinit(self: *RunResult, gpa: Allocator) void {
        for (self.diagnostics) |*d| d.deinit(gpa);
        if (self.diagnostics.len > 0) gpa.free(self.diagnostics);
        self.summary.deinit(gpa);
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
    eof: void,

    pub fn deinit(self: *WatchEvent, gpa: Allocator) void {
        switch (self.*) {
            .build_started, .configuration_updated, .eof => {},
            .step_completed => |*sr| sr.deinit(gpa),
            .build_completed => |*rr| rr.deinit(gpa),
            .configuration_failed => |diags| {
                for (diags) |*d| d.deinit(gpa);
                if (diags.len > 0) gpa.free(diags);
            },
        }
        self.* = .eof;
    }
};

// -----------------------------------------------------------------------------
// Pure BSP Wire Decoders
// -----------------------------------------------------------------------------

pub const DecodedHandshake = struct {
    version: u32,
    watch_supported: bool,
};

pub fn decodeHandshake(body: []const u8) error{ InvalidHandshake, UnsupportedBspVersion }!DecodedHandshake {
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

pub const DecodedGeneratedFile = struct {
    index: Configuration.GeneratedFileIndex,
    prefix: ZigServer.Message.PathPrefix,
    /// Borrows directly from the `bsp_step_completed` message `body` slice.
    sub_path: []const u8,
};

pub const DecodedStepCompleted = struct {
    step_index: Configuration.Step.Index,
    status: StepStatus,
    error_bundle: ErrorBundle,
    generated_files: []DecodedGeneratedFile,

    pub fn deinit(self: *DecodedStepCompleted, gpa: Allocator) void {
        self.error_bundle.deinit(gpa);
        if (self.generated_files.len > 0) gpa.free(self.generated_files);
        self.* = undefined;
    }
};

/// Decodes a `bsp_step_completed` message body:
/// `[BuildStepCompleted][ErrorBundle extra + strings][GeneratedFile headers][PathPrefix + sub_path ...]`.
pub fn decodeBuildStepCompleted(gpa: Allocator, body: []const u8) !DecodedStepCompleted {
    if (body.len < @sizeOf(ZigServer.Message.BuildStepCompleted)) return error.InvalidStepCompleted;
    var r: Io.Reader = .fixed(body);
    const completed = r.takeStruct(ZigServer.Message.BuildStepCompleted, .little) catch return error.InvalidStepCompleted;

    var eb: ErrorBundle = .empty;
    if (completed.error_bundle.extra_len > 0 or completed.error_bundle.string_bytes_len > 0) {
        eb = ErrorBundle.readAlloc(
            &r,
            gpa,
            completed.error_bundle.extra_len,
            completed.error_bundle.string_bytes_len,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidStepCompleted,
        };
    }
    errdefer eb.deinit(gpa);

    const gf_count = completed.generated_files_len;
    if (gf_count == 0) {
        return .{
            .step_index = completed.step_index,
            .status = completed.status,
            .error_bundle = eb,
            .generated_files = &.{},
        };
    }

    const hdrs = try gpa.alloc(ZigServer.Message.GeneratedFile, gf_count);
    defer gpa.free(hdrs);
    for (hdrs) |*h| {
        h.* = r.takeStruct(ZigServer.Message.GeneratedFile, .little) catch return error.InvalidStepCompleted;
    }

    const gfs = try gpa.alloc(DecodedGeneratedFile, gf_count);
    errdefer gpa.free(gfs);

    for (hdrs, gfs) |h, *out| {
        const prefix_byte = r.takeByte() catch return error.InvalidStepCompleted;
        const prefix = try decodePathPrefix(prefix_byte);
        const sub_path = r.take(h.path_len) catch return error.InvalidStepCompleted;
        out.* = .{
            .index = h.index,
            .prefix = prefix,
            .sub_path = sub_path,
        };
    }

    return .{
        .step_index = completed.step_index,
        .status = completed.status,
        .error_bundle = eb,
        .generated_files = gfs,
    };
}

fn decodePathPrefix(raw: u8) error{InvalidPathPrefix}!ZigServer.Message.PathPrefix {
    return switch (raw) {
        @backingInt(ZigServer.Message.PathPrefix.cwd) => .cwd,
        @backingInt(ZigServer.Message.PathPrefix.zig_lib) => .zig_lib,
        @backingInt(ZigServer.Message.PathPrefix.local_cache) => .local_cache,
        @backingInt(ZigServer.Message.PathPrefix.global_cache) => .global_cache,
        @backingInt(ZigServer.Message.PathPrefix.build_root) => .build_root,
        else => error.InvalidPathPrefix,
    };
}

/// Applies `Configuration.LazyPath.Generated`'s `up` directory traversals and
/// trailing `sub_path` to a resolved generated-file base path.
pub fn applyGeneratedLazyPath(
    gpa: Allocator,
    base_abs_path: []const u8,
    up: u24,
    sub_path: []const u8,
) Allocator.Error!?[]u8 {
    var current: []const u8 = base_abs_path;
    for (0..up) |_| {
        current = std.fs.path.dirname(current) orelse return null;
    }
    if (sub_path.len == 0) {
        return try gpa.dupe(u8, current);
    }
    return try std.fs.path.resolve(gpa, &.{ current, sub_path });
}

// -----------------------------------------------------------------------------
// Zig Environment Discovery
// -----------------------------------------------------------------------------

/// Discovers `zig_exe`, `lib_dir`, `std_dir`, `version`, and `global_cache_dir`
/// by running `zig env`.
pub fn discoverZigEnv(gpa: Allocator, io: Io, zig_exe_override: ?[]const u8) !ZigEnv {
    const exe = zig_exe_override orelse "zig";
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ exe, "env" },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    const zig_exe = try extractZonStringField(gpa, res.stdout, ".zig_exe");
    errdefer gpa.free(zig_exe);
    const lib_dir = try extractZonStringField(gpa, res.stdout, ".lib_dir");
    errdefer gpa.free(lib_dir);
    const std_dir = try extractZonStringField(gpa, res.stdout, ".std_dir");
    errdefer gpa.free(std_dir);
    const version = try extractZonStringField(gpa, res.stdout, ".version");
    errdefer gpa.free(version);
    const global_cache_dir: []u8 = extractZonStringField(gpa, res.stdout, ".global_cache_dir") catch &.{};

    return .{
        .zig_exe = zig_exe,
        .lib_dir = lib_dir,
        .std_dir = std_dir,
        .version = version,
        .global_cache_dir = global_cache_dir,
    };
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
    io: Io,
    gpa: Allocator,
    path: []const u8,
    stop_dir: ?[]const u8,
) !?[]u8 {
    if (path.len == 0) return null;

    const norm_path = try std.fs.path.resolve(gpa, &.{path});
    defer gpa.free(norm_path);

    const norm_stop: ?[]u8 = if (stop_dir) |sd|
        (if (sd.len > 0) try std.fs.path.resolve(gpa, &.{sd}) else null)
    else
        null;
    defer if (norm_stop) |sd| gpa.free(sd);

    // Start at `norm_path` if it is an existing directory, otherwise its parent dir.
    var cur: []const u8 = blk: {
        if (Io.Dir.cwd().openDir(io, norm_path, .{})) |d| {
            d.close(io);
            break :blk norm_path;
        } else |_| {
            break :blk std.fs.path.dirname(norm_path) orelse return null;
        }
    };

    while (true) {
        const candidate = try std.fs.path.resolve(gpa, &.{ cur, "build.zig" });
        const exists = fileExists(io, candidate);
        gpa.free(candidate);
        if (exists) {
            return try gpa.dupe(u8, cur);
        }

        if (norm_stop) |sd| {
            if (std.mem.eql(u8, cur, sd)) return null;
        }

        const parent = std.fs.path.dirname(cur) orelse return null;
        if (std.mem.eql(u8, parent, cur)) return null;
        cur = parent;
    }
}

/// Returns true iff `dir_path` directly contains a readable `build.zig` file.
pub fn hasBuildZig(io: Io, gpa: Allocator, dir_path: []const u8) bool {
    if (dir_path.len == 0) return false;
    const candidate = std.fs.path.resolve(gpa, &.{ dir_path, "build.zig" }) catch return false;
    defer gpa.free(candidate);
    return fileExists(io, candidate);
}

fn extractZonStringField(gpa: Allocator, zon: []const u8, field_name: []const u8) ![]u8 {
    var needle_buf: [64]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "{s} = \"", .{field_name}) catch return error.InvalidZigEnv;
    const pos = std.mem.indexOf(u8, zon, needle) orelse return error.InvalidZigEnv;
    const start = pos + needle.len;
    const end = std.mem.indexOfScalarPos(u8, zon, start, '"') orelse return error.InvalidZigEnv;
    return try gpa.dupe(u8, zon[start..end]);
}

/// Parses `.dependencies = .{ ... }` entries from a `build.zig.zon` manifest
/// using Zig 0.17's native `std.zig.Ast` `.zon` parser.
pub fn parseBuildZonDependencies(gpa: Allocator, zon_source: [:0]const u8) ![]ZonDependency {
    var tree = try std.zig.Ast.parse(gpa, zon_source, .{ .mode = .zon });
    defer tree.deinit(gpa);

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

        const raw_path = if (findStructInitField(tree, entry_init, "path")) |pn|
            extractAstStringLiteral(tree, pn)
        else
            null;
        const raw_hash = if (findStructInitField(tree, entry_init, "hash")) |hn|
            extractAstStringLiteral(tree, hn)
        else
            null;

        const name_copy = try gpa.dupe(u8, dep_name);
        errdefer gpa.free(name_copy);
        const path_copy: ?[]u8 = if (raw_path) |p| try gpa.dupe(u8, p) else null;
        errdefer if (path_copy) |p| gpa.free(p);
        const hash_copy: ?[]u8 = if (raw_hash) |h| try gpa.dupe(u8, h) else null;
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

fn extractAstStringLiteral(tree: std.zig.Ast, node: std.zig.Ast.Node.Index) ?[]const u8 {
    if (tree.nodeTag(node) != .string_literal) return null;
    const raw = tree.tokenSlice(tree.nodeMainToken(node));
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
    return raw[1 .. raw.len - 1];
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
    owner_dir: []u8,
    import_name: []u8,
    index: Configuration.GeneratedFileIndex,
    up: u24,
    sub_path: []u8,

    fn deinit(self: *GeneratedScopedImportSpec, gpa: Allocator) void {
        gpa.free(self.owner_root_path);
        gpa.free(self.owner_dir);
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

const WatchAccumulator = struct {
    build_start: ?Io.Timestamp = null,
    diags: std.ArrayList(CompilerDiagnostic) = .empty,
    step_results: std.ArrayList(StepResult) = .empty,
    step_starts: std.AutoHashMapUnmanaged(Configuration.Step.Index, Io.Timestamp) = .empty,
    summary: BuildSummary = .{},
    modules_updated: bool = false,

    fn reset(self: *WatchAccumulator, gpa: Allocator) void {
        for (self.diags.items) |*d| d.deinit(gpa);
        self.diags.clearRetainingCapacity();
        for (self.step_results.items) |*sr| sr.deinit(gpa);
        self.step_results.clearRetainingCapacity();
        self.step_starts.clearRetainingCapacity();
        self.summary = .{};
        self.modules_updated = false;
        self.build_start = null;
    }

    fn deinit(self: *WatchAccumulator, gpa: Allocator) void {
        for (self.diags.items) |*d| d.deinit(gpa);
        self.diags.deinit(gpa);
        for (self.step_results.items) |*sr| sr.deinit(gpa);
        self.step_results.deinit(gpa);
        self.step_starts.deinit(gpa);
        self.* = .{};
    }
};

const DiscoveredPackage = struct {
    dep_prefix: []const u8,
    hash: []const u8,
    abs_root: []const u8,
};

/// Long-lived Zig 0.17 Build System Protocol (`zig build --listen=-`) session.
///
/// Keeps the Maker server process alive after initial configuration so repeated
/// `runCheck()` / `runTest()` / `runStep()` invocations skip cold configurer
/// startup and incrementally resolve generated files (`addOptions`, `WriteFile`,
/// `translate-c`, etc.) and compiler diagnostics.
pub const PersistentSession = struct {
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
    env_probed: bool = false,

    child: ?std.process.Child = null,
    in_buf: []u8,
    out_buf: []u8,
    stdout_reader: Io.File.Reader = undefined,
    stdin_writer: Io.File.Writer = undefined,
    pipes_ready: bool = false,

    watch_supported: bool = false,
    watching: bool = false,
    configured: bool = false,
    alive: bool = false,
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
    config_diagnostics: []CompilerDiagnostic = &.{},
    watch_acc: WatchAccumulator = .{},

    const in_buf_len: usize = 16 * 1024;
    const out_buf_len: usize = 4 * 1024;

    /// Spawns `zig build --listen=-` in `project_dir`, validates the BSP handshake,
    /// and waits for the initial `bsp_configuration` (or `bsp_configuration_failed`).
    ///
    /// If `build.zig` itself fails to compile, `start` still returns a valid
    /// `PersistentSession` with `configured == false`, `alive == false`, and
    /// `config_diagnostics` populated so callers can surface `build.zig` errors.
    pub fn start(
        gpa: Allocator,
        io: Io,
        zig_exe: []const u8,
        project_dir: []const u8,
        options: SessionOptions,
    ) !PersistentSession {
        // Scope initial allocation `errdefer`s inside `blk` so once ownership transfers
        // into `self`, only `errdefer self.deinit()` runs if `spawnAndConfigure()` fails
        // (avoiding a double-free on startup failure).
        var self: PersistentSession = blk: {
            const zig_exe_owned = try gpa.dupe(u8, zig_exe);
            errdefer gpa.free(zig_exe_owned);

            const project_dir_owned = try gpa.dupe(u8, project_dir);
            errdefer gpa.free(project_dir_owned);

            const local_cache_owned = if (options.local_cache_dir) |d|
                try gpa.dupe(u8, d)
            else
                try std.fs.path.resolve(gpa, &.{ project_dir, ".zig-cache" });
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

            const in_buf = try gpa.alloc(u8, in_buf_len);
            errdefer gpa.free(in_buf);

            const out_buf = try gpa.alloc(u8, out_buf_len);
            errdefer gpa.free(out_buf);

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
                .in_buf = in_buf,
                .out_buf = out_buf,
            };
        };
        errdefer self.deinit();

        try self.spawnAndConfigure();
        return self;
    }

    /// Politely sends `exit` to `zig build --listen=-`, waits for clean termination
    /// (falling back to `kill` if needed), and frees all session resources.
    pub fn deinit(self: *PersistentSession) void {
        self.shutdownProcess();
        self.clearConfigState();
        self.gpa.free(self.in_buf);
        self.gpa.free(self.out_buf);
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

    /// Shuts down the existing child process (if any), resets configuration state,
    /// and starts a fresh `zig build --listen=-` process (e.g. after `build.zig` edits).
    pub fn restart(self: *PersistentSession) !void {
        self.shutdownProcess();
        self.clearConfigState();
        try self.spawnAndConfigure();
    }

    pub fn isAlive(self: *const PersistentSession) bool {
        return self.alive and self.configured;
    }

    pub fn isWatching(self: *const PersistentSession) bool {
        return self.watching and self.alive;
    }

    pub fn basePaths(self: *const PersistentSession) BasePaths {
        return .{
            .cwd = self.project_dir,
            .build_root = self.project_dir,
            .local_cache = self.local_cache_dir,
            .global_cache = self.global_cache_dir,
            .zig_lib = self.zig_lib_dir,
            .zig_exe = self.zig_exe,
        };
    }

    pub fn moduleSlice(self: *const PersistentSession) []const ModuleInfo {
        return self.modules.items;
    }

    pub fn scopedImportSlice(self: *const PersistentSession) []const ScopedModuleImport {
        return self.scoped_imports.items;
    }

    pub fn inMemoryModuleSlice(self: *const PersistentSession) []const InMemoryModule {
        return self.in_memory_modules.items;
    }

    pub fn availableOptionSlice(self: *const PersistentSession) []const AvailableOptionInfo {
        return self.available_options;
    }

    /// Returns true if any `.generated` module backed by a `.translate_c` or `.write_file`
    /// step has not yet been materialized on disk.
    pub fn hasUnwarmedGeneratedSteps(self: *const PersistentSession) bool {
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

    /// Materializes only unresolved `.translate_c` / `.write_file` producer steps
    /// referenced by `.generated` modules, without triggering a full `install` build.
    /// Returns an empty `RunResult` with zero RPCs if nothing needs warming.
    pub fn warmGeneratedSteps(self: *PersistentSession) !RunResult {
        if (!self.isAlive()) return error.SessionNotAlive;
        if (self.watching) return error.AlreadyWatching;

        var steps_to_run: std.ArrayList(Configuration.Step.Index) = .empty;
        defer steps_to_run.deinit(self.gpa);
        var seen: std.AutoHashMapUnmanaged(Configuration.Step.Index, void) = .empty;
        defer seen.deinit(self.gpa);

        for (self.generated_modules.items) |spec| {
            if (self.generated_files.contains(spec.index)) continue;
            if (self.generated_producers.get(spec.index)) |producer_step| {
                if (!seen.contains(producer_step)) {
                    try seen.put(self.gpa, producer_step, {});
                    try steps_to_run.append(self.gpa, producer_step);
                }
            }
        }
        for (self.generated_scoped_imports.items) |spec| {
            if (self.generated_files.contains(spec.index)) continue;
            if (self.generated_producers.get(spec.index)) |producer_step| {
                if (!seen.contains(producer_step)) {
                    try seen.put(self.gpa, producer_step, {});
                    try steps_to_run.append(self.gpa, producer_step);
                }
            }
        }

        if (steps_to_run.items.len == 0) return .{};
        return self.runSteps(steps_to_run.items);
    }

    pub fn generatedFilePath(self: *const PersistentSession, index: Configuration.GeneratedFileIndex) ?[]const u8 {
        return self.generated_files.get(index);
    }

    pub fn findStep(self: *const PersistentSession, name: []const u8) ?Configuration.Step.Index {
        for (self.steps) |s| {
            if (std.mem.eql(u8, s.name, name)) return s.index;
        }
        return null;
    }

    pub fn stepName(self: *const PersistentSession, index: Configuration.Step.Index) []const u8 {
        const raw: usize = @backingInt(index);
        if (raw < self.all_step_names.len) return self.all_step_names[raw];
        return "";
    }

    pub fn fallbackCompileSteps(self: *const PersistentSession) []const Configuration.Step.Index {
        return self.fallback_compile_steps;
    }

    /// Resolves the ordered check step(s) for `runCheck()` / `startWatchCheck()`:
    /// 1. Explicit `check_step_name` (if configured and present)
    /// 2. Explicit `"check"` top-level step
    /// 3. Smart fallback: reachable `.compile` steps (avoids heavy `install` artifact copies!)
    /// 4. `default_step` (only when no compile steps exist)
    pub fn checkTargetSteps(
        self: *const PersistentSession,
        single_buf: *[1]Configuration.Step.Index,
    ) []const Configuration.Step.Index {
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
        return &.{};
    }

    /// Executes the configured `check_step_name` step (falling back to `"check"` ->
    /// reachable `.compile` steps -> `default_step`).
    pub fn runCheck(self: *PersistentSession) !RunResult {
        if (!self.isAlive()) return error.SessionNotAlive;
        var single_buf: [1]Configuration.Step.Index = undefined;
        const targets = self.checkTargetSteps(&single_buf);
        if (targets.len == 0) return error.NoCheckStep;
        return self.runSteps(targets);
    }

    /// Executes the project's `test` step.
    pub fn runTest(self: *PersistentSession) !RunResult {
        if (!self.isAlive()) return error.SessionNotAlive;
        const target = self.test_step orelse return error.NoTestStep;
        return self.runStep(target);
    }

    /// Executes a top-level step by name (e.g. `"check"`, `"test"`, `"install"`).
    pub fn runNamedStep(self: *PersistentSession, name: []const u8) !RunResult {
        if (!self.isAlive()) return error.SessionNotAlive;
        const idx = self.findStep(name) orelse return error.StepNotFound;
        return self.runStep(idx);
    }

    /// Executes a single build step index over the live BSP connection.
    pub fn runStep(self: *PersistentSession, step_idx: Configuration.Step.Index) !RunResult {
        return self.runSteps(&.{step_idx});
    }

    /// Starts Zig 0.17 native BSP file-watching (`watch = true`) on `check_step_name`
    /// (falling back to `"check"` -> reachable `.compile` steps -> `default_step`).
    /// After calling this, consume live streaming rebuild events via `nextWatchEvent(gpa)`.
    pub fn startWatchCheck(self: *PersistentSession) !void {
        if (!self.isAlive()) return error.SessionNotAlive;
        var single_buf: [1]Configuration.Step.Index = undefined;
        const targets = self.checkTargetSteps(&single_buf);
        if (targets.len == 0) return error.NoCheckStep;
        return self.startWatchSteps(targets);
    }

    /// Starts Zig 0.17 native BSP file-watching (`watch = true`) on a single step.
    pub fn startWatch(self: *PersistentSession, step_idx: Configuration.Step.Index) !void {
        return self.startWatchSteps(&.{step_idx});
    }

    /// Starts Zig 0.17 native BSP file-watching (`watch = true`) on one or more steps.
    pub fn startWatchSteps(self: *PersistentSession, step_indices: []const Configuration.Step.Index) !void {
        if (!self.alive or !self.configured or !self.pipes_ready) return error.SessionNotAlive;
        if (!self.watch_supported) return error.WatchNotSupported;
        if (self.watching) return error.AlreadyWatching;

        const client = self.zigClient();
        client.serveBuildSteps(step_indices, .{ .watch = true }) catch |err| {
            self.alive = false;
            return err;
        };
        self.watch_acc.reset(self.gpa);
        self.watching = true;
    }

    /// Blocks until the next streaming Zig 0.17 BSP watch event arrives.
    /// Returns `null` on clean EOF (server exited). Caller owns the returned
    /// `WatchEvent` and must call `event.deinit(gpa)`.
    pub fn nextWatchEvent(self: *PersistentSession, gpa: Allocator) !?WatchEvent {
        if (!self.alive or !self.pipes_ready) return null;

        const client = self.zigClient();
        while (true) {
            const hdr = client.receiveMessage() catch |err| switch (err) {
                error.EndOfStream => {
                    self.alive = false;
                    self.watching = false;
                    return null;
                },
                else => {
                    self.alive = false;
                    self.watching = false;
                    return err;
                },
            };

            const body = try self.gpa.alloc(u8, hdr.bytes_len);
            defer self.gpa.free(body);
            if (hdr.bytes_len > 0) {
                client.in.readSliceAll(body) catch |err| {
                    self.alive = false;
                    self.watching = false;
                    return err;
                };
            }

            if (try self.processWatchFrame(gpa, hdr.tag, body)) |ev| {
                return ev;
            }
        }
    }

    /// Decodes a single BSP message frame during watch mode, updating internal
    /// session/accumulator state and returning a `WatchEvent` when user-visible.
    fn processWatchFrame(
        self: *PersistentSession,
        gpa: Allocator,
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
                if (body.len >= @sizeOf(Configuration.Step.Index)) {
                    var r: Io.Reader = .fixed(body);
                    const raw_idx = r.takeInt(u32, .little) catch return null;
                    const step_idx: Configuration.Step.Index = @fromBackingInt(raw_idx);
                    try self.watch_acc.step_starts.put(self.gpa, step_idx, Io.Timestamp.now(self.io, .awake));
                }
                return null;
            },

            .bsp_step_completed => {
                const now = Io.Timestamp.now(self.io, .awake);
                var decoded = try decodeBuildStepCompleted(self.gpa, body);
                defer decoded.deinit(self.gpa);

                const before_diags = self.watch_acc.diags.items.len;
                try appendErrorBundleDiagnostics(self.gpa, self.project_dir, decoded.error_bundle, &self.watch_acc.diags);
                const step_diag_count: u32 = @intCast(self.watch_acc.diags.items.len - before_diags);

                var step_gf_count: u32 = 0;
                for (decoded.generated_files) |gf| {
                    if (try self.recordGeneratedFile(gf)) {
                        step_gf_count += 1;
                        self.watch_acc.summary.generated_files_resolved += 1;
                        if (try self.resolveGeneratedModulesFor(gf.index)) {
                            self.watch_acc.modules_updated = true;
                        }
                    }
                }

                const duration_ns: u64 = if (self.watch_acc.step_starts.fetchRemove(decoded.step_index)) |kv|
                    durationToU64(kv.value.durationTo(now))
                else
                    0;

                self.watch_acc.summary.steps_run += 1;
                switch (decoded.status) {
                    .success => self.watch_acc.summary.steps_succeeded += 1,
                    .failure => self.watch_acc.summary.steps_failed += 1,
                    .skipped, .skipped_oom => self.watch_acc.summary.steps_skipped += 1,
                }

                const name = self.stepName(decoded.step_index);
                try self.watch_acc.step_results.append(self.gpa, .{
                    .index = decoded.step_index,
                    .name = try self.gpa.dupe(u8, name),
                    .status = decoded.status,
                    .duration_ns = duration_ns,
                    .diagnostic_count = step_diag_count,
                    .generated_file_count = step_gf_count,
                });

                return .{
                    .step_completed = .{
                        .index = decoded.step_index,
                        .name = try gpa.dupe(u8, name),
                        .status = decoded.status,
                        .duration_ns = duration_ns,
                        .diagnostic_count = step_diag_count,
                        .generated_file_count = step_gf_count,
                    },
                };
            },

            .bsp_build_completed => {
                const now = Io.Timestamp.now(self.io, .awake);
                const total_ns: u64 = if (self.watch_acc.build_start) |t0|
                    durationToU64(t0.durationTo(now))
                else
                    0;

                try deduplicateDiagnostics(self.gpa, &self.watch_acc.diags);
                const diags_copy = try cloneDiagnostics(gpa, self.watch_acc.diags.items);
                errdefer {
                    for (diags_copy) |*d| d.deinit(gpa);
                    if (diags_copy.len > 0) gpa.free(diags_copy);
                }

                const steps_copy = try cloneStepResults(gpa, self.watch_acc.step_results.items);
                errdefer {
                    for (steps_copy) |*sr| sr.deinit(gpa);
                    if (steps_copy.len > 0) gpa.free(steps_copy);
                }

                var summary = self.watch_acc.summary;
                summary.total_duration_ns = total_ns;
                summary.step_results = steps_copy;
                const modules_updated = self.watch_acc.modules_updated;
                self.watch_acc.reset(self.gpa);

                return .{
                    .build_completed = .{
                        .diagnostics = diags_copy,
                        .summary = summary,
                        .modules_updated = modules_updated,
                    },
                };
            },

            .bsp_configuration => {
                const rel_cfg = std.mem.trimEnd(u8, body, "\x00");
                self.watching = false;
                try self.handleConfigurationMessage(rel_cfg);
                return .configuration_updated;
            },

            .bsp_configuration_failed => {
                var eb = try ZigServer.allocErrorBundle(self.gpa, body);
                defer eb.deinit(self.gpa);
                const diags = try decodeErrorBundleDiagnostics(gpa, self.project_dir, eb);
                self.configured = false;
                self.watching = false;
                self.alive = false;
                self.shutdownProcess();
                return .{ .configuration_failed = diags };
            },

            else => return null,
        }
    }

    /// Executes one or more build steps over the live BSP connection, collecting
    /// enriched diagnostics, step timings, and newly resolved `GeneratedFile` paths.
    pub fn runSteps(self: *PersistentSession, step_indices: []const Configuration.Step.Index) !RunResult {
        if (!self.alive or !self.configured or !self.pipes_ready) return error.SessionNotAlive;
        if (self.watching) return error.AlreadyWatching;

        const client = self.zigClient();
        client.serveBuildSteps(step_indices, .{ .watch = false }) catch |err| {
            self.alive = false;
            return err;
        };

        var diags: std.ArrayList(CompilerDiagnostic) = .empty;
        errdefer {
            for (diags.items) |*d| d.deinit(self.gpa);
            diags.deinit(self.gpa);
        }

        var step_results: std.ArrayList(StepResult) = .empty;
        errdefer {
            for (step_results.items) |*sr| sr.deinit(self.gpa);
            step_results.deinit(self.gpa);
        }

        var step_starts: std.AutoHashMapUnmanaged(Configuration.Step.Index, Io.Timestamp) = .empty;
        defer step_starts.deinit(self.gpa);

        var t_build_start = Io.Timestamp.now(self.io, .awake);
        var summary: BuildSummary = .{};
        var modules_updated = false;

        while (true) {
            const hdr = client.receiveMessage() catch |err| switch (err) {
                error.EndOfStream => {
                    self.alive = false;
                    return error.SessionClosed;
                },
                else => {
                    self.alive = false;
                    return err;
                },
            };

            const body = try self.gpa.alloc(u8, hdr.bytes_len);
            defer self.gpa.free(body);
            if (hdr.bytes_len > 0) {
                client.in.readSliceAll(body) catch |err| {
                    self.alive = false;
                    return err;
                };
            }

            switch (hdr.tag) {
                .bsp_build_started => {
                    t_build_start = Io.Timestamp.now(self.io, .awake);
                },

                .bsp_step_started => {
                    if (body.len >= @sizeOf(Configuration.Step.Index)) {
                        var r: Io.Reader = .fixed(body);
                        const raw_idx = r.takeInt(u32, .little) catch continue;
                        const step_idx: Configuration.Step.Index = @fromBackingInt(raw_idx);
                        try step_starts.put(self.gpa, step_idx, Io.Timestamp.now(self.io, .awake));
                    }
                },

                .bsp_step_completed => {
                    const now = Io.Timestamp.now(self.io, .awake);
                    var decoded = try decodeBuildStepCompleted(self.gpa, body);
                    defer decoded.deinit(self.gpa);

                    const before_diags = diags.items.len;
                    try appendErrorBundleDiagnostics(self.gpa, self.project_dir, decoded.error_bundle, &diags);
                    const step_diag_count: u32 = @intCast(diags.items.len - before_diags);

                    var step_gf_count: u32 = 0;
                    for (decoded.generated_files) |gf| {
                        if (try self.recordGeneratedFile(gf)) {
                            step_gf_count += 1;
                            summary.generated_files_resolved += 1;
                            if (try self.resolveGeneratedModulesFor(gf.index)) {
                                modules_updated = true;
                            }
                        }
                    }

                    const duration_ns: u64 = if (step_starts.fetchRemove(decoded.step_index)) |kv|
                        durationToU64(kv.value.durationTo(now))
                    else
                        0;

                    summary.steps_run += 1;
                    switch (decoded.status) {
                        .success => summary.steps_succeeded += 1,
                        .failure => summary.steps_failed += 1,
                        .skipped, .skipped_oom => summary.steps_skipped += 1,
                    }

                    try step_results.append(self.gpa, .{
                        .index = decoded.step_index,
                        .name = try self.gpa.dupe(u8, self.stepName(decoded.step_index)),
                        .status = decoded.status,
                        .duration_ns = duration_ns,
                        .diagnostic_count = step_diag_count,
                        .generated_file_count = step_gf_count,
                    });
                },

                .bsp_build_completed => {
                    const now = Io.Timestamp.now(self.io, .awake);
                    summary.total_duration_ns = durationToU64(t_build_start.durationTo(now));
                    break;
                },

                .bsp_configuration => {
                    const rel_cfg = std.mem.trimEnd(u8, body, "\x00");
                    try self.handleConfigurationMessage(rel_cfg);
                    modules_updated = true;
                },

                .bsp_configuration_failed => {
                    var eb = try ZigServer.allocErrorBundle(self.gpa, body);
                    defer eb.deinit(self.gpa);
                    try appendErrorBundleDiagnostics(self.gpa, self.project_dir, eb, &diags);
                    self.configured = false;
                    self.alive = false;
                    self.shutdownProcess();
                    break;
                },

                else => {},
            }
        }

        try deduplicateDiagnostics(self.gpa, &diags);
        summary.step_results = try step_results.toOwnedSlice(self.gpa);
        return .{
            .diagnostics = try diags.toOwnedSlice(self.gpa),
            .summary = summary,
            .modules_updated = modules_updated,
        };
    }

    fn zigClient(self: *PersistentSession) ZigClient {
        return .{
            .in = &self.stdout_reader.interface,
            .out = &self.stdin_writer.interface,
        };
    }

    fn spawnAndConfigure(self: *PersistentSession) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        try argv.ensureTotalCapacity(self.gpa, 3 + self.build_args.len);
        argv.appendAssumeCapacity(self.zig_exe);
        argv.appendAssumeCapacity("build");
        argv.appendAssumeCapacity("--listen=-");
        for (self.build_args) |arg| argv.appendAssumeCapacity(arg);

        self.child = try std.process.spawn(self.io, .{
            .argv = argv.items,
            .cwd = .{ .path = self.project_dir },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        errdefer {
            self.alive = false;
            self.shutdownProcess();
        }

        self.stdout_reader = self.child.?.stdout.?.readerStreaming(self.io, self.in_buf);
        self.stdin_writer = self.child.?.stdin.?.writerStreaming(self.io, self.out_buf);
        self.pipes_ready = true;
        self.alive = true;

        const client = self.zigClient();

        while (true) {
            const hdr = client.receiveMessage() catch |err| switch (err) {
                error.EndOfStream => {
                    self.alive = false;
                    return error.UnexpectedBspEof;
                },
                else => {
                    self.alive = false;
                    return err;
                },
            };

            const body = try self.gpa.alloc(u8, hdr.bytes_len);
            defer self.gpa.free(body);
            if (hdr.bytes_len > 0) {
                client.in.readSliceAll(body) catch |err| {
                    self.alive = false;
                    return err;
                };
            }

            switch (hdr.tag) {
                .bsp_handshake => {
                    const hs = try decodeHandshake(body);
                    self.watch_supported = hs.watch_supported;
                },

                .bsp_configuration => {
                    const rel_cfg = std.mem.trimEnd(u8, body, "\x00");
                    try self.handleConfigurationMessage(rel_cfg);
                    break;
                },

                .bsp_configuration_failed => {
                    var eb = try ZigServer.allocErrorBundle(self.gpa, body);
                    defer eb.deinit(self.gpa);

                    var cfg_diags: std.ArrayList(CompilerDiagnostic) = .empty;
                    errdefer {
                        for (cfg_diags.items) |*d| d.deinit(self.gpa);
                        cfg_diags.deinit(self.gpa);
                    }
                    try appendErrorBundleDiagnostics(self.gpa, self.project_dir, eb, &cfg_diags);
                    try deduplicateDiagnostics(self.gpa, &cfg_diags);
                    self.clearConfigDiagnostics();
                    self.config_diagnostics = try cfg_diags.toOwnedSlice(self.gpa);
                    self.configured = false;
                    self.alive = false;
                    self.shutdownProcess();
                    break;
                },

                else => {},
            }
        }
    }

    fn handleConfigurationMessage(self: *PersistentSession, rel_cfg: []const u8) !void {
        const abs_cfg = try std.fs.path.resolve(self.gpa, &.{ self.project_dir, rel_cfg });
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

    fn loadConfigurationFile(self: *PersistentSession, cfg_path: []const u8) !void {
        self.clearConfigState();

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
                    const tl = step.extended.cast(&cfg, Configuration.Step.TopLevel).?;
                    const desc = tl.description.slice(&cfg);
                    if (std.mem.eql(u8, step_name, "check")) self.check_step = step_idx;
                    if (std.mem.eql(u8, step_name, "test")) self.test_step = step_idx;
                    try steps_list.append(self.gpa, .{
                        .index = step_idx,
                        .name = try self.gpa.dupe(u8, step_name),
                        .description = try self.gpa.dupe(u8, desc),
                    });
                },
                .options => {
                    const opt = step.extended.cast(&cfg, Configuration.Step.Options).?;
                    try options_contents.put(arena, opt.generated_file, opt.contents.slice(&cfg));
                },
                .translate_c => {
                    const tc = step.extended.cast(&cfg, Configuration.Step.TranslateC).?;
                    try self.generated_producers.put(self.gpa, tc.output_file, step_idx);
                },
                .write_file => {
                    const wf = step.extended.cast(&cfg, Configuration.Step.WriteFile).?;
                    try self.generated_producers.put(self.gpa, wf.generated_directory, step_idx);
                },
                .compile => {
                    const compile = step.extended.cast(&cfg, Configuration.Step.Compile).?;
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

        self.fallback_compile_steps = fallback_compiles;
        self.available_options = avail_opts;
        self.all_step_names = all_names;
        self.steps = try steps_list.toOwnedSlice(self.gpa);
        self.configured = true;
    }

    fn populateInMemoryOptionsModules(
        self: *PersistentSession,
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

                try self.in_memory_modules.append(self.gpa, .{
                    .name = name_copy,
                    .virtual_path = vpath,
                    .source = src_copy,
                    .generated_file = spec.index,
                    .owner_root_path = null,
                });
                try seen_virtual_paths.put(arena, vpath, {});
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
            _ = try self.upsertScopedImport(spec.owner_root_path, spec.owner_dir, spec.import_name, scoped_target);

            if (!seen_virtual_paths.contains(vpath)) {
                const name_copy = try self.gpa.dupe(u8, spec.import_name);
                errdefer self.gpa.free(name_copy);
                const src_copy = try self.gpa.dupe(u8, contents);
                errdefer self.gpa.free(src_copy);
                const owner_copy = try self.gpa.dupe(u8, spec.owner_root_path);
                errdefer self.gpa.free(owner_copy);

                try self.in_memory_modules.append(self.gpa, .{
                    .name = name_copy,
                    .virtual_path = vpath,
                    .source = src_copy,
                    .generated_file = spec.index,
                    .owner_root_path = owner_copy,
                });
                try seen_virtual_paths.put(arena, vpath, {});
            } else {
                self.gpa.free(vpath);
            }
        }
    }

    fn formatOptionsVirtualPath(
        self: *const PersistentSession,
        gpa: Allocator,
        index: Configuration.GeneratedFileIndex,
        mod_name: []const u8,
    ) ![]u8 {
        const fname = try gpa.print("{d}-{s}.zig", .{ @backingInt(index), mod_name });
        defer gpa.free(fname);
        return try std.fs.path.resolve(gpa, &.{ self.local_cache_dir, "bsp-options", fname });
    }

    fn recordPackage(
        self: *PersistentSession,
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

        const abs_root = if (std.fs.path.isAbsolute(raw_root))
            try arena.dupe(u8, raw_root)
        else
            try std.fs.path.resolve(arena, &.{ self.project_dir, raw_root });

        try pkg_by_prefix.put(arena, dep_prefix, .{
            .dep_prefix = dep_prefix,
            .hash = pkg.hash.slice(cfg),
            .abs_root = abs_root,
        });
    }

    /// Extracts `@import("<dep>")` scoped edges for `build.zig` files from both
    /// `Configuration.Package` (`dep_prefix` + `root_path`) and `project_dir/build.zig.zon`.
    fn extractBuildZigDependencies(
        self: *PersistentSession,
        arena: Allocator,
        pkg_by_prefix: *const std.StringHashMapUnmanaged(DiscoveredPackage),
    ) !void {
        const root_build_zig = try std.fs.path.resolve(arena, &.{ self.project_dir, "build.zig" });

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

            const target_build_zig = try std.fs.path.resolve(arena, &.{ pkg.abs_root, "build.zig" });
            if (!fileExists(self.io, target_build_zig)) continue;

            if (std.mem.lastIndexOfScalar(u8, trimmed, '.')) |dot| {
                const parent_prefix = pkg.dep_prefix[0 .. dot + 1];
                const dep_name = trimmed[dot + 1 ..];
                if (pkg_by_prefix.get(parent_prefix)) |parent_pkg| {
                    const parent_build_zig = try std.fs.path.resolve(arena, &.{ parent_pkg.abs_root, "build.zig" });
                    const target_copy = try self.gpa.dupe(u8, target_build_zig);
                    _ = try self.upsertScopedImport(parent_build_zig, parent_pkg.abs_root, dep_name, target_copy);
                }
            } else {
                const target_copy = try self.gpa.dupe(u8, target_build_zig);
                _ = try self.upsertScopedImport(root_build_zig, self.project_dir, trimmed, target_copy);
            }
        }

        // 2. Direct `project_dir/build.zig.zon` dependencies (covers build-only / lazy deps
        //    such as `@import("translate_c")` even if no step is owned by that package).
        const zon_path = try std.fs.path.resolve(arena, &.{ self.project_dir, "build.zig.zon" });
        const zon_bytes = Io.Dir.cwd().readFileAlloc(self.io, zon_path, arena, .limited(2 * 1024 * 1024)) catch return;
        const zon_z = try arena.dupeSentinel(u8, zon_bytes, 0);

        const zon_deps = parseBuildZonDependencies(self.gpa, zon_z) catch return;
        defer {
            for (zon_deps) |*d| d.deinit(self.gpa);
            if (zon_deps.len > 0) self.gpa.free(zon_deps);
        }

        for (zon_deps) |dep| {
            var resolved_dir: ?[]const u8 = null;
            if (dep.path) |rel_path| {
                resolved_dir = if (std.fs.path.isAbsolute(rel_path))
                    rel_path
                else
                    try std.fs.path.resolve(arena, &.{ self.project_dir, rel_path });
            } else if (dep.hash) |hash| {
                if (pkg_by_hash.get(hash)) |pkg_root| {
                    resolved_dir = pkg_root;
                } else {
                    const local_pkg = try std.fs.path.resolve(arena, &.{ self.project_dir, "zig-pkg", hash });
                    const local_build = try std.fs.path.resolve(arena, &.{ local_pkg, "build.zig" });
                    if (fileExists(self.io, local_build)) {
                        resolved_dir = local_pkg;
                    } else {
                        self.ensureEnvProbed();
                        if (self.global_cache_dir) |gc| {
                            const global_pkg = try std.fs.path.resolve(arena, &.{ gc, "p", hash });
                            const global_build = try std.fs.path.resolve(arena, &.{ global_pkg, "build.zig" });
                            if (fileExists(self.io, global_build)) {
                                resolved_dir = global_pkg;
                            }
                        }
                    }
                }
            }

            if (resolved_dir) |pkg_dir| {
                const target_build_zig = try std.fs.path.resolve(arena, &.{ pkg_dir, "build.zig" });
                if (fileExists(self.io, target_build_zig)) {
                    const target_copy = try self.gpa.dupe(u8, target_build_zig);
                    _ = try self.upsertScopedImport(root_build_zig, self.project_dir, dep.name, target_copy);
                }
            }
        }
    }

    fn collectModuleGraph(
        self: *PersistentSession,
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
                .source_path => |sp| {
                    try self.recordPackage(arena, cfg, sp.owner, pkg_by_prefix);
                    if (try self.resolveNonGeneratedLazyPath(cfg, lp)) |abs_path| {
                        mod_root_arena = try arena.dupe(u8, abs_path);
                        if (import_alias) |mod_name| {
                            if (mod_name.len > 0) {
                                if (parent_root_path) |owner_root| {
                                    const owner_dir = std.fs.path.dirname(owner_root) orelse self.project_dir;
                                    const scoped_target = try self.gpa.dupe(u8, abs_path);
                                    _ = try self.upsertScopedImport(owner_root, owner_dir, mod_name, scoped_target);
                                }
                                if (!self.module_indices.contains(mod_name)) {
                                    _ = try self.upsertModule(mod_name, abs_path);
                                } else {
                                    self.gpa.free(abs_path);
                                }
                            } else {
                                self.gpa.free(abs_path);
                            }
                        } else {
                            self.gpa.free(abs_path);
                        }
                    }
                },
                .relative => {
                    if (try self.resolveNonGeneratedLazyPath(cfg, lp)) |abs_path| {
                        mod_root_arena = try arena.dupe(u8, abs_path);
                        if (import_alias) |mod_name| {
                            if (mod_name.len > 0) {
                                if (parent_root_path) |owner_root| {
                                    const owner_dir = std.fs.path.dirname(owner_root) orelse self.project_dir;
                                    const scoped_target = try self.gpa.dupe(u8, abs_path);
                                    _ = try self.upsertScopedImport(owner_root, owner_dir, mod_name, scoped_target);
                                }
                                if (!self.module_indices.contains(mod_name)) {
                                    _ = try self.upsertModule(mod_name, abs_path);
                                } else {
                                    self.gpa.free(abs_path);
                                }
                            } else {
                                self.gpa.free(abs_path);
                            }
                        } else {
                            self.gpa.free(abs_path);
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

                                try self.generated_modules.append(self.gpa, .{
                                    .name = name_copy,
                                    .index = gen.index,
                                    .up = gen.flags.up,
                                    .sub_path = sub_copy,
                                });
                                try seen_gen_mods.put(arena, name_copy, {});
                            }
                            if (parent_root_path) |owner_root| {
                                const skey: ScopedImportKey = .{
                                    .owner_root_path = owner_root,
                                    .import_name = mod_name,
                                };
                                if (!seen_gen_scoped.contains(skey)) {
                                    const owner_dir = std.fs.path.dirname(owner_root) orelse self.project_dir;
                                    const owner_root_copy = try self.gpa.dupe(u8, owner_root);
                                    errdefer self.gpa.free(owner_root_copy);
                                    const owner_dir_copy = try self.gpa.dupe(u8, owner_dir);
                                    errdefer self.gpa.free(owner_dir_copy);
                                    const name_copy = try self.gpa.dupe(u8, mod_name);
                                    errdefer self.gpa.free(name_copy);
                                    const sub_copy = try self.gpa.dupe(u8, gen_sub);
                                    errdefer self.gpa.free(sub_copy);

                                    try self.generated_scoped_imports.append(self.gpa, .{
                                        .owner_root_path = owner_root_copy,
                                        .owner_dir = owner_dir_copy,
                                        .import_name = name_copy,
                                        .index = gen.index,
                                        .up = gen.flags.up,
                                        .sub_path = sub_copy,
                                    });
                                    try seen_gen_scoped.put(arena, .{
                                        .owner_root_path = owner_root_copy,
                                        .import_name = name_copy,
                                    }, {});
                                }
                            }
                            if (resolved_gen_arena) |resolved| {
                                _ = try self.upsertModule(mod_name, try self.gpa.dupe(u8, resolved));
                                if (parent_root_path) |owner_root| {
                                    const owner_dir = std.fs.path.dirname(owner_root) orelse self.project_dir;
                                    _ = try self.upsertScopedImport(owner_root, owner_dir, mod_name, try self.gpa.dupe(u8, resolved));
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
        self: *PersistentSession,
        cfg: *const Configuration,
        lp: Configuration.LazyPath,
    ) !?[]u8 {
        switch (lp) {
            .source_path => |sp| {
                const sub = sp.sub_path.slice(cfg);
                if (sp.owner.get(cfg)) |pkg| {
                    const pkg_root = pkg.root_path.slice(cfg);
                    if (pkg_root.len > 0) {
                        return try std.fs.path.resolve(self.gpa, &.{ self.project_dir, pkg_root, sub });
                    }
                }
                return try std.fs.path.resolve(self.gpa, &.{ self.project_dir, sub });
            },
            .relative => |rel| {
                const sub = rel.sub_path.slice(cfg);
                if (sub.len > 0 and std.fs.path.isAbsolute(sub)) {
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
                    else => self.project_dir,
                };
                if (sub.len == 0) return try self.gpa.dupe(u8, base_dir);
                return try std.fs.path.resolve(self.gpa, &.{ base_dir, sub });
            },
            .generated => return null,
        }
    }

    /// Takes ownership of `abs_path`. Returns true if the module was added or changed.
    fn upsertModule(self: *PersistentSession, mod_name: []const u8, abs_path: []u8) !bool {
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
        self: *PersistentSession,
        owner_root_path: []const u8,
        owner_dir: []const u8,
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
        const owner_dir_copy = try self.gpa.dupe(u8, owner_dir);
        errdefer self.gpa.free(owner_dir_copy);
        const name_copy = try self.gpa.dupe(u8, import_name);
        errdefer self.gpa.free(name_copy);

        const new_idx = self.scoped_imports.items.len;
        try self.scoped_imports.append(self.gpa, .{
            .owner_root_path = owner_root_copy,
            .owner_dir = owner_dir_copy,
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

    fn recordGeneratedFile(self: *PersistentSession, gf: DecodedGeneratedFile) !bool {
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

    fn resolveGeneratedModulesFor(self: *PersistentSession, index: Configuration.GeneratedFileIndex) !bool {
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
            if (try self.upsertScopedImport(spec.owner_root_path, spec.owner_dir, spec.import_name, resolved)) {
                updated = true;
            }
        }
        return updated;
    }

    fn ensureEnvProbed(self: *PersistentSession) void {
        if (self.env_probed) return;
        self.env_probed = true;
        if (self.zig_lib_dir != null and self.global_cache_dir != null) return;

        var env = discoverZigEnv(self.gpa, self.io, self.zig_exe) catch return;
        defer env.deinit(self.gpa);

        if (self.zig_lib_dir == null and env.lib_dir.len > 0) {
            self.zig_lib_dir = self.gpa.dupe(u8, env.lib_dir) catch null;
        }
        if (self.global_cache_dir == null and env.global_cache_dir.len > 0) {
            self.global_cache_dir = self.gpa.dupe(u8, env.global_cache_dir) catch null;
        }
    }

    fn shutdownProcess(self: *PersistentSession) void {
        if (self.child) |*child| {
            if (self.alive and self.pipes_ready) {
                const client = self.zigClient();
                if (client.serveBodylessMessage(.exit)) |_| {
                    _ = child.wait(self.io) catch {
                        child.kill(self.io);
                    };
                } else |_| {
                    child.kill(self.io);
                }
            } else {
                child.kill(self.io);
            }
            self.child = null;
        }
        self.alive = false;
        self.watching = false;
        self.pipes_ready = false;
    }

    fn clearConfigDiagnostics(self: *PersistentSession) void {
        for (self.config_diagnostics) |*d| d.deinit(self.gpa);
        if (self.config_diagnostics.len > 0) self.gpa.free(self.config_diagnostics);
        self.config_diagnostics = &.{};
    }

    fn clearConfigState(self: *PersistentSession) void {
        self.watch_acc.deinit(self.gpa);

        self.module_indices.deinit(self.gpa);
        self.module_indices = .empty;

        for (self.modules.items) |m| {
            self.gpa.free(m.name);
            self.gpa.free(m.root_source_path);
        }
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

        for (self.steps) |s| {
            self.gpa.free(s.name);
            self.gpa.free(s.description);
        }
        if (self.steps.len > 0) self.gpa.free(self.steps);
        self.steps = &.{};

        for (self.all_step_names) |n| self.gpa.free(n);
        if (self.all_step_names.len > 0) self.gpa.free(self.all_step_names);
        self.all_step_names = &.{};

        self.clearConfigDiagnostics();

        if (self.fallback_compile_steps.len > 0) self.gpa.free(self.fallback_compile_steps);
        self.fallback_compile_steps = &.{};

        self.default_step = null;
        self.check_step = null;
        self.test_step = null;
        self.configured = false;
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
pub fn deduplicateDiagnostics(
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
    const f = Io.Dir.cwd().openFile(io, abs_path, .{}) catch return false;
    f.close(io);
    return true;
}

fn cloneStepResults(gpa: Allocator, src: []const StepResult) Allocator.Error![]StepResult {
    if (src.len == 0) return &.{};
    const out = try gpa.alloc(StepResult, src.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |*sr| sr.deinit(gpa);
        gpa.free(out);
    }
    for (src, 0..) |sr, i| {
        out[i] = .{
            .index = sr.index,
            .name = try gpa.dupe(u8, sr.name),
            .status = sr.status,
            .duration_ns = sr.duration_ns,
            .diagnostic_count = sr.diagnostic_count,
            .generated_file_count = sr.generated_file_count,
        };
        filled = i + 1;
    }
    return out;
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
                    .span_start = n.span_start,
                    .span_main = n.span_main,
                    .span_end = n.span_end,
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
            .span_start = d.span_start,
            .span_main = d.span_main,
            .span_end = d.span_end,
            .message = msg_copy,
            .severity = d.severity,
            .notes = notes_copy,
        };
        filled = i + 1;
    }
    return out;
}

fn inferLocalCacheFromConfigPath(abs_cfg: []const u8) ?[]const u8 {
    // Expected Zig 0.17 layout: `<local_cache>/b/<digest>/configuration`
    const digest_dir = std.fs.path.dirname(abs_cfg) orelse return null;
    const b_dir = std.fs.path.dirname(digest_dir) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(b_dir), "b")) return null;
    return std.fs.path.dirname(b_dir);
}

fn durationToU64(dur: Io.Duration) u64 {
    return if (dur.nanoseconds > 0) @intCast(dur.nanoseconds) else 0;
}

// -----------------------------------------------------------------------------
// One-Shot Convenience Wrappers (Backwards-Compatible Public APIs)
// -----------------------------------------------------------------------------

const InspectMode = enum {
    inspect_only,
    check_step,
    test_step,
};

/// Connects to `zig build --listen=-` in `project_dir`, performs the Zig 0.17 BSP
/// handshake, loads the serialized `std.Build.Configuration`, optionally executes
/// `check` (or `default_step`), and returns the full module graph + scoped imports +
/// compiler diagnostics.
pub fn inspectAndCheck(
    gpa: Allocator,
    io: Io,
    zig_exe: []const u8,
    project_dir: []const u8,
    run_check_step: bool,
) !Snapshot {
    return inspectAndRun(gpa, io, zig_exe, project_dir, if (run_check_step) .check_step else .inspect_only);
}

/// Connects to `zig build --listen=-` in `project_dir`, loads the build configuration,
/// executes the project's `test` step natively over Zig 0.17 BSP, and returns the
/// module graph, scoped imports, step summary/timing, and diagnostics.
pub fn inspectAndTest(
    gpa: Allocator,
    io: Io,
    zig_exe: []const u8,
    project_dir: []const u8,
) !Snapshot {
    return inspectAndRun(gpa, io, zig_exe, project_dir, .test_step);
}

fn inspectAndRun(
    gpa: Allocator,
    io: Io,
    zig_exe: []const u8,
    project_dir: []const u8,
    mode: InspectMode,
) !Snapshot {
    var session = try PersistentSession.start(gpa, io, zig_exe, project_dir, .{});
    defer session.deinit();

    var snap: Snapshot = .{
        .watch_supported = session.watch_supported,
        .default_step = session.default_step,
        .check_step = session.check_step,
        .test_step = session.test_step,
    };
    errdefer snap.deinit(gpa);

    if (!session.configured) {
        snap.configured = false;
        snap.diagnostics = session.config_diagnostics;
        session.config_diagnostics = &.{};
        return snap;
    }

    switch (mode) {
        .inspect_only => {},
        .check_step => {
            var single_buf: [1]Configuration.Step.Index = undefined;
            const targets = session.checkTargetSteps(&single_buf);
            if (targets.len > 0) {
                var run = try session.runSteps(targets);
                errdefer run.deinit(gpa);
                snap.diagnostics = run.diagnostics;
                run.diagnostics = &.{};
                snap.summary = run.summary;
                run.summary = .{};
            }
        },
        .test_step => {
            const step_idx = session.test_step orelse return error.NoTestStep;
            var run = try session.runStep(step_idx);
            errdefer run.deinit(gpa);
            snap.diagnostics = run.diagnostics;
            run.diagnostics = &.{};
            snap.summary = run.summary;
            run.summary = .{};
        },
    }

    // Move steps, modules, and scoped imports out of `session` after running the step
    // so `.generated` modules resolved during the build are included in `snap`.
    snap.steps = session.steps;
    session.steps = &.{};

    session.module_indices.deinit(gpa);
    session.module_indices = .empty;
    snap.modules = try session.modules.toOwnedSlice(gpa);

    session.scoped_import_indices.deinit(gpa);
    session.scoped_import_indices = .empty;
    snap.scoped_imports = try session.scoped_imports.toOwnedSlice(gpa);

    snap.in_memory_modules = try session.in_memory_modules.toOwnedSlice(gpa);

    snap.available_options = session.available_options;
    session.available_options = &.{};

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
    const start_col = loc.column -| before_caret;
    var end_col: u32 = if (loc.span_end > loc.span_start) blk: {
        const span_len = loc.span_end - loc.span_start;
        const raw_end = start_col +| span_len;
        if (source_line) |sl| {
            const line_len: u32 = @intCast(@min(sl.len, std.math.maxInt(u32)));
            break :blk @max(start_col + 1, @min(raw_end, line_len));
        }
        break :blk raw_end;
    } else start_col + 1;

    if (end_col <= start_col) end_col = start_col + 1;
    return .{ .start_col = start_col, .end_col = end_col };
}

/// Decodes all root error messages (with token spans and nested notes) from `eb`.
pub fn decodeErrorBundleDiagnostics(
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

fn appendErrorBundleDiagnostics(
    gpa: Allocator,
    project_dir: []const u8,
    eb: ErrorBundle,
    out: *std.ArrayList(CompilerDiagnostic),
) !void {
    if (eb.errorMessageCount() == 0) return;

    for (eb.getMessages()) |msg_idx| {
        const em = eb.getErrorMessage(msg_idx);
        const msg_text = eb.nullTerminatedString(em.msg);

        var notes_list: std.ArrayList(DiagnosticNote) = .empty;
        errdefer {
            for (notes_list.items) |*n| n.deinit(gpa);
            notes_list.deinit(gpa);
        }
        try collectNotesRecursive(gpa, project_dir, eb, msg_idx, &notes_list, 0);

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
                .severity = .@"error",
                .notes = owned_notes,
            });
            continue;
        }

        const loc = eb.getSourceLocation(em.src_loc);
        const raw_path = eb.nullTerminatedString(loc.src_path);
        const abs_path = try resolveDiagnosticPath(gpa, project_dir, raw_path);
        errdefer gpa.free(abs_path);

        const source_line: ?[]const u8 = if (loc.source_line != 0)
            eb.nullTerminatedString(loc.source_line)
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
            .span_start = loc.span_start,
            .span_main = loc.span_main,
            .span_end = loc.span_end,
            .message = msg_copy,
            .severity = .@"error",
            .notes = owned_notes,
        });
    }
}

fn collectNotesRecursive(
    gpa: Allocator,
    project_dir: []const u8,
    eb: ErrorBundle,
    parent_idx: ErrorBundle.MessageIndex,
    out: *std.ArrayList(DiagnosticNote),
    depth: u8,
) !void {
    if (depth >= 4) return;
    for (eb.getNotes(parent_idx)) |note_idx| {
        const note_em = eb.getErrorMessage(note_idx);
        const note_text = eb.nullTerminatedString(note_em.msg);

        if (note_em.src_loc != .none) {
            const loc = eb.getSourceLocation(note_em.src_loc);
            const raw_path = eb.nullTerminatedString(loc.src_path);
            const abs_path = try resolveDiagnosticPath(gpa, project_dir, raw_path);
            errdefer gpa.free(abs_path);

            const source_line: ?[]const u8 = if (loc.source_line != 0)
                eb.nullTerminatedString(loc.source_line)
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
                .span_start = loc.span_start,
                .span_main = loc.span_main,
                .span_end = loc.span_end,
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
            try collectNotesRecursive(gpa, project_dir, eb, note_idx, out, depth + 1);
        }
    }
}

fn resolveDiagnosticPath(gpa: Allocator, project_dir: []const u8, raw_path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(raw_path)) {
        return try gpa.dupe(u8, raw_path);
    }
    return try std.fs.path.resolve(gpa, &.{ project_dir, raw_path });
}

// -----------------------------------------------------------------------------
// Unit & Live BSP Tests
// -----------------------------------------------------------------------------

test "extractZonStringField parses zig env ZON format" {
    const gpa = std.testing.allocator;
    const sample =
        \\.{
        \\    .zig_exe = "/opt/homebrew/bin/zig",
        \\    .std_dir = "/opt/homebrew/lib/zig/std",
        \\    .global_cache_dir = "/Users/dev/.cache/zig",
        \\}
    ;
    const exe = try extractZonStringField(gpa, sample, ".zig_exe");
    defer gpa.free(exe);
    try std.testing.expectEqualStrings("/opt/homebrew/bin/zig", exe);

    const std_dir = try extractZonStringField(gpa, sample, ".std_dir");
    defer gpa.free(std_dir);
    try std.testing.expectEqualStrings("/opt/homebrew/lib/zig/std", std_dir);

    const global_cache = try extractZonStringField(gpa, sample, ".global_cache_dir");
    defer gpa.free(global_cache);
    try std.testing.expectEqualStrings("/Users/dev/.cache/zig", global_cache);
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
    try std.testing.expectEqual(@as(u32, 14), d.span_start);
    try std.testing.expectEqual(@as(u32, 18), d.span_main);
    try std.testing.expectEqual(@as(u32, 23), d.span_end);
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
    const tmp_abs = try std.fs.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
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

    try std.testing.expect(session.isAlive());
    try std.testing.expect(session.check_step != null);

    // 1st run: clean check should succeed and resolve the `.generated` `build_options` module!
    var run1 = try session.runCheck();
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

    var run2 = try session.runCheck();
    defer run2.deinit(gpa);

    try std.testing.expect(!run2.summary.ok());
    try std.testing.expect(run2.diagnostics.len >= 1);
    const diag = run2.diagnostics[0];
    try std.testing.expect(std.mem.endsWith(u8, diag.file_path, "src/main.zig"));
    try std.testing.expectEqual(@as(u32, 7), diag.line);
    try std.testing.expect(diag.end_column > diag.column);
    try std.testing.expect(diag.span_end > diag.span_start);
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
    const tmp_abs = try std.fs.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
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

    try std.testing.expect(!session.configured);
    try std.testing.expect(!session.isAlive());
    try std.testing.expect(session.config_diagnostics.len >= 1);
    try std.testing.expect(std.mem.endsWith(u8, session.config_diagnostics[0].file_path, "build.zig"));
    try std.testing.expectError(error.SessionNotAlive, session.runCheck());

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
    try std.testing.expect(session.isAlive());
    try std.testing.expectEqual(@as(usize, 0), session.config_diagnostics.len);
    var ok_run = try session.runNamedStep("check");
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

    try std.testing.expect(session.isAlive());
    try std.testing.expect(session.check_step != null);
    try std.testing.expect(session.test_step != null);
    try std.testing.expect(session.findStep("check") != null);

    // Confirm zls's own `zls` module was discovered from Configuration.
    var saw_zls_mod = false;
    for (session.moduleSlice()) |m| {
        if (std.mem.eql(u8, m.name, "zls")) saw_zls_mod = true;
    }
    try std.testing.expect(saw_zls_mod);

    // Run `check` twice on the same live session.
    var r1 = try session.runCheck();
    defer r1.deinit(gpa);
    try std.testing.expect(r1.summary.steps_run > 0);

    var r2 = try session.runCheck();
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
        .gpa = gpa,
        .io = io,
        .zig_exe = try gpa.dupe(u8, "zig"),
        .project_dir = try gpa.dupe(u8, "/proj"),
        .local_cache_dir = try gpa.dupe(u8, "/proj/.zig-cache"),
        .in_buf = try gpa.alloc(u8, 64),
        .out_buf = try gpa.alloc(u8, 64),
        .all_step_names = blk: {
            const names = try gpa.alloc([]u8, 2);
            names[0] = try gpa.dupe(u8, "compile");
            names[1] = try gpa.dupe(u8, "check");
            break :blk names;
        },
        .configured = true,
        .alive = true,
        .watching = true,
    };
    defer session.deinit();

    // 1. bsp_build_started
    var ev1 = (try session.processWatchFrame(gpa, .bsp_build_started, &.{})).?;
    defer ev1.deinit(gpa);
    try std.testing.expect(ev1 == .build_started);

    // 2. bsp_step_started (internal timestamp tracking, returns null)
    var step_idx_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &step_idx_bytes, 0, .little);
    const ev_start = try session.processWatchFrame(gpa, .bsp_step_started, &step_idx_bytes);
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

    var ev2 = (try session.processWatchFrame(gpa, .bsp_step_completed, wire.written())).?;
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
    var ev3 = (try session.processWatchFrame(gpa, .bsp_build_completed, &.{})).?;
    defer ev3.deinit(gpa);
    try std.testing.expect(ev3 == .build_completed);
    try std.testing.expect(!ev3.build_completed.summary.ok());
    try std.testing.expectEqual(@as(u32, 1), ev3.build_completed.summary.steps_failed);
    try std.testing.expectEqual(@as(usize, 1), ev3.build_completed.diagnostics.len);
    try std.testing.expectEqualStrings("watch build type error", ev3.build_completed.diagnostics[0].message);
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
    const tmp_abs = try std.fs.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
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

    const app_abs = try std.fs.path.resolve(gpa, &.{ tmp_abs, "app" });
    defer gpa.free(app_abs);

    var snap = try inspectAndCheck(gpa, io, env.zig_exe, app_abs, true);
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

test "inspectAndTest and PersistentSession.runTest execute Zig 0.17 test steps natively" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = try discoverZigEnv(gpa, io, null);
    defer env.deinit(gpa);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const tmp_abs = try std.fs.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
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

    // 1. One-shot `inspectAndTest` on passing project
    var snap = try inspectAndTest(gpa, io, env.zig_exe, tmp_abs);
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

    var pass_run = try session.runTest();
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

    var fail_run = try session.runTest();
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
    const tmp_abs = try std.fs.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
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

    if (!session.watch_supported) return;

    try session.startWatchCheck();
    try std.testing.expect(session.isWatching());
    try std.testing.expectError(error.AlreadyWatching, session.runCheck());

    // Drain initial build cycle
    var saw_start1 = false;
    var saw_step1 = false;
    var saw_done1 = false;
    while (try session.nextWatchEvent(gpa)) |ev_val| {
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
    while (try session.nextWatchEvent(gpa)) |ev_val| {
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
    try std.testing.expect(std.mem.indexOf(u8, src, "pub const zig_version_string =") != null);
    try std.testing.expect(std.mem.indexOf(u8, src, "pub const target:") != null or
        std.mem.indexOf(u8, src, "pub const target =") != null);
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
    const tmp_abs = try std.fs.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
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

    try std.testing.expect(session.isAlive());

    // 1. Cold-start `Step.Options.contents` available BEFORE running any build step!
    var saw_cold_opts = false;
    for (session.inMemoryModuleSlice()) |im| {
        if (std.mem.eql(u8, im.name, "build_options")) {
            try std.testing.expect(std.mem.indexOf(u8, im.source, "pub const feature_x: bool = true;") != null);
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

    // 4. `runCheck()` honors custom `check_step_name = "custom-check"`
    var check_run = try session.runCheck();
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
    const root_abs = try std.fs.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(root_abs);

    try tmp.dir.createDirPath(io, "packages/sub/src/deep");
    try tmp.dir.createDirPath(io, "other/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "pub fn build() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "packages/sub/build.zig", .data = "pub fn build() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "packages/sub/src/deep/mod.zig", .data = "pub const x = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other/src/main.zig", .data = "pub const y = 2;\n" });

    const sub_dir = try std.fs.path.resolve(gpa, &.{ root_abs, "packages", "sub" });
    defer gpa.free(sub_dir);
    const deep_file = try std.fs.path.resolve(gpa, &.{ sub_dir, "src", "deep", "mod.zig" });
    defer gpa.free(deep_file);
    const unsaved_file = try std.fs.path.resolve(gpa, &.{ sub_dir, "src", "deep", "unsaved.zig" });
    defer gpa.free(unsaved_file);
    const other_file = try std.fs.path.resolve(gpa, &.{ root_abs, "other", "src", "main.zig" });
    defer gpa.free(other_file);
    const stop_inside = try std.fs.path.resolve(gpa, &.{ sub_dir, "src" });
    defer gpa.free(stop_inside);

    // 1. Nested subproject file resolves to `packages/sub`
    const found_sub = (try findNearestBuildRoot(io, gpa, deep_file, root_abs)).?;
    defer gpa.free(found_sub);
    try std.testing.expectEqualStrings(sub_dir, found_sub);

    // 2. Directory input directly matching subproject root resolves immediately
    const found_dir = (try findNearestBuildRoot(io, gpa, sub_dir, root_abs)).?;
    defer gpa.free(found_dir);
    try std.testing.expectEqualStrings(sub_dir, found_dir);

    // 3. Unsaved (non-existent) file inside subproject still resolves to `packages/sub`
    const found_unsaved = (try findNearestBuildRoot(io, gpa, unsaved_file, root_abs)).?;
    defer gpa.free(found_unsaved);
    try std.testing.expectEqualStrings(sub_dir, found_unsaved);

    // 4. File outside subproject falls back to monorepo root (checking `stop_dir` inclusive)
    const found_root = (try findNearestBuildRoot(io, gpa, other_file, root_abs)).?;
    defer gpa.free(found_root);
    try std.testing.expectEqualStrings(root_abs, found_root);

    // 5. Tight `stop_dir` above no `build.zig` returns null cleanly
    const stopped = try findNearestBuildRoot(io, gpa, deep_file, stop_inside);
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
    const tmp_abs = try std.fs.path.resolve(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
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

    try std.testing.expect(session.check_step == null);
    try std.testing.expectEqual(@as(usize, 2), session.fallbackCompileSteps().len);

    // 1. Clean check runs BOTH compile steps directly WITHOUT creating `zig-out/`!
    var run1 = try session.runCheck();
    defer run1.deinit(gpa);
    try std.testing.expect(run1.summary.ok());
    try std.testing.expectEqual(@as(u32, 2), run1.summary.steps_succeeded);

    const zig_out = try std.fs.path.resolve(gpa, &.{ tmp_abs, "zig-out" });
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

    var run2 = try session.runCheck();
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
    const iso_dir = try std.fmt.allocPrint(gpa, "/tmp/zls-nobuild-{s}", .{&tmp.sub_path});
    defer gpa.free(iso_dir);
    try Io.Dir.cwd().createDirPath(io, iso_dir);
    defer Io.Dir.cwd().deleteTree(io, iso_dir) catch {};

    try std.testing.expect(!hasBuildZig(io, gpa, iso_dir));

    // Populate every optional allocation field so all 9 owned buffers are exercised on failure.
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
