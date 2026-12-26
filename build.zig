const std = @import("std");
const manifest = @import("build.zig.zon");

fn createLibModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: ?bool,
    run_live_tests: bool,
) *std.Build.Module {
    const opts = b.addOptions();
    opts.addOption([]const u8, "version", manifest.version);
    opts.addOption(bool, "run_live_tests", run_live_tests);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    mod.addOptions("build_options", opts);
    return mod;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Omit debug information");

    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Skip tests that do not match any filter",
    ) orelse &.{};

    const lib_mod = createLibModule(b, target, optimize, strip, true);
    const lib_unit_mod = createLibModule(b, target, optimize, strip, false);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "zls", .module = lib_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "zls",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the zls language server");
    run_step.dependOn(&run_cmd.step);

    const lib_tests = b.addTest(.{
        .root_module = lib_mod,
        .filters = test_filters,
    });
    const run_lib_tests = b.addRunArtifact(lib_tests);

    const lib_unit_tests = b.addTest(.{
        .root_module = lib_unit_mod,
        .filters = test_filters,
    });
    const run_lib_unit_tests = b.addRunArtifact(lib_unit_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe_mod,
        .filters = test_filters,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run all unit and integration tests");
    test_step.dependOn(&run_lib_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    const test_unit_step = b.step("test-unit", "Run fast deterministic unit tests (skip live BSP/stdlib/dogfooding)");
    test_unit_step.dependOn(&run_lib_unit_tests.step);
    test_unit_step.dependOn(&run_exe_tests.step);

    const check_step = b.step("check", "Type-check without emitting binaries");
    check_step.dependOn(&exe.step);
    check_step.dependOn(&lib_tests.step);
    check_step.dependOn(&lib_unit_tests.step);
    check_step.dependOn(&exe_tests.step);

    const fmt_step = b.step("fmt", "Format Zig source files");
    const fmt = b.addFmt(.{
        .paths = b.pathList(&.{ "src", "build.zig", "build.zig.zon", "rig.zon" }),
    });
    fmt_step.dependOn(&fmt.step);
}
