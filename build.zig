const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "optimization mode (default: ReleaseFast)",
    ) orelse .ReleaseFast;

    const dep_movy = b.dependency("movy", .{});
    const mod_movy = dep_movy.module("movy");

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("movy", mod_movy);

    // miniaudio: the 4MB header never goes through translate-c — a tiny C shim
    // (ma_shim.c) owns MA_IMPLEMENTATION and exposes a 4-function surface.
    exe_mod.addIncludePath(b.path("vendor/miniaudio"));
    exe_mod.addIncludePath(b.path("src/audio"));
    exe_mod.addCSourceFile(.{
        .file = b.path("src/audio/ma_shim.c"),
        .flags = &.{"-std=c99"},
    });

    const exe = b.addExecutable(.{
        .name = "sid-movy",
        .root_module = exe_mod,
    });
    // movy compiles its own lodepng (C) into the module; miniaudio needs libc too.
    exe.linkLibC();

    switch (target.result.os.tag) {
        .macos => {
            // MA_NO_RUNTIME_LINKING in the shim -> link Apple frameworks directly.
            exe.linkFramework("CoreFoundation");
            exe.linkFramework("CoreAudio");
            exe.linkFramework("AudioToolbox");
            exe.linkFramework("AudioUnit");
        },
        .linux => {
            // miniaudio dlopens ALSA/PulseAudio at runtime — no dev packages needed.
            exe.linkSystemLibrary("pthread");
            exe.linkSystemLibrary("m");
            exe.linkSystemLibrary("dl");
        },
        else => {},
    }

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    b.step("run", "Run sid-movy").dependOn(&run_cmd.step);

    // loader tests run against tests/corpus/, so cwd must be the project root
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/it/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(unit_tests);
    run_tests.setCwd(b.path("."));
    b.step("test", "Run IT loader tests over the corpus").dependOn(&run_tests.step);
}
