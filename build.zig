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

    // the splash logo rides inside the binary: logoview @embedFile's it
    exe_mod.addAnonymousImport("duet_logo_png", .{
        .root_source_file = b.path("assets/duet.png"),
    });

    // miniaudio: the 4MB header never goes through translate-c — a tiny C shim
    // (ma_shim.c) owns MA_IMPLEMENTATION and exposes a 4-function surface.
    exe_mod.addIncludePath(b.path("vendor/miniaudio"));
    exe_mod.addIncludePath(b.path("src/audio"));
    exe_mod.addCSourceFile(.{
        .file = b.path("src/audio/ma_shim.c"),
        .flags = &.{"-std=c99"},
    });

    // reSID 0.16 (C++, GPL-2+) + our minimal C ABI shim.
    // (.cc/.cpp are C++ to clang by extension; no -x needed)
    const resid_flags = [_][]const u8{"-DVERSION=\"0.16\""};
    const resid_sources = [_][]const u8{
        "vendor/resid/envelope.cc",  "vendor/resid/extfilt.cc",
        "vendor/resid/filter.cc",    "vendor/resid/pot.cc",
        "vendor/resid/sid.cc",       "vendor/resid/version.cc",
        "vendor/resid/voice.cc",     "vendor/resid/wave.cc",
        "vendor/resid/wave6581_PS_.cc", "vendor/resid/wave6581_PST.cc",
        "vendor/resid/wave6581_P_T.cc", "vendor/resid/wave6581__ST.cc",
        "vendor/resid/wave8580_PS_.cc", "vendor/resid/wave8580_PST.cc",
        "vendor/resid/wave8580_P_T.cc", "vendor/resid/wave8580__ST.cc",
    };
    exe_mod.addIncludePath(b.path("vendor/resid"));
    exe_mod.addIncludePath(b.path("src/sid"));
    inline for (resid_sources) |src| {
        exe_mod.addCSourceFile(.{ .file = b.path(src), .flags = &resid_flags });
    }
    exe_mod.addCSourceFile(.{
        .file = b.path("src/sid/sid_shim.cpp"),
        .flags = &resid_flags,
    });

    const exe = b.addExecutable(.{
        .name = "duetracker",
        .root_module = exe_mod,
    });
    // movy compiles its own lodepng (C) into the module; miniaudio needs libc too.
    exe.linkLibC();
    exe.linkLibCpp(); // reSID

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
    b.step("run", "Run duetracker").dependOn(&run_cmd.step);

    // loader tests run against tests/corpus/, so cwd must be the project root
    const test_step = b.step("test", "Run IT + SWI tests over the corpus");
    const test_roots = [_][]const u8{
        "src/it/tests.zig",
        "src/sid/tests.zig",
        "src/player_tests.zig", // pitch math + M7 hybrid scheduling tests
    };
    for (test_roots) |root| {
        const test_mod = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = optimize,
        });
        // The reducers are movy-free on purpose, but TextCanvas is not —
        // it borrows movy's Rgb — so any test that draws needs the
        // module in scope. Zig analyses imports lazily, so the roots
        // that never touch a canvas pay nothing for this.
        test_mod.addImport("movy", mod_movy);
        const unit_tests = b.addTest(.{ .root_module = test_mod });
        // The player root carries render.zig (THE BOUNCE, M18), whose
        // glue reaches sid/engine.zig -> the reSID C++ shim. Only this
        // root pays for it; no miniaudio, no frameworks (the job never
        // touches the device).
        if (std.mem.eql(u8, root, "src/player_tests.zig")) {
            test_mod.addIncludePath(b.path("vendor/resid"));
            test_mod.addIncludePath(b.path("src/sid"));
            inline for (resid_sources) |src| {
                test_mod.addCSourceFile(.{ .file = b.path(src), .flags = &resid_flags });
            }
            test_mod.addCSourceFile(.{
                .file = b.path("src/sid/sid_shim.cpp"),
                .flags = &resid_flags,
            });
            unit_tests.linkLibC();
            unit_tests.linkLibCpp();
        }
        const run_tests = b.addRunArtifact(unit_tests);
        run_tests.setCwd(b.path("."));
        test_step.dependOn(&run_tests.step);
    }
}
