const std = @import("std");

// Both exes carry the same C core — miniaudio (via ma_shim) and reSID +
// its C ABI shim — wired in ONE place so the TUI and the GUI can never
// drift apart.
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

/// miniaudio: the 4MB header never goes through translate-c — a tiny C
/// shim (ma_shim.c) owns MA_IMPLEMENTATION and exposes a 4-function
/// surface. reSID 0.16 (C++, GPL-2+) rides behind sid_shim.cpp.
/// (.cc/.cpp are C++ to clang by extension; no -x needed)
fn wireAudioSid(b: *std.Build, mod: *std.Build.Module) void {
    mod.addIncludePath(b.path("vendor/miniaudio"));
    mod.addIncludePath(b.path("src/audio"));
    mod.addCSourceFile(.{
        .file = b.path("src/audio/ma_shim.c"),
        .flags = &.{"-std=c99"},
    });
    mod.addIncludePath(b.path("vendor/resid"));
    mod.addIncludePath(b.path("src/sid"));
    for (resid_sources) |src| {
        mod.addCSourceFile(.{ .file = b.path(src), .flags = &resid_flags });
    }
    mod.addCSourceFile(.{
        .file = b.path("src/sid/sid_shim.cpp"),
        .flags = &resid_flags,
    });
}

fn linkOsAudio(exe: *std.Build.Step.Compile, os_tag: std.Target.Os.Tag) void {
    switch (os_tag) {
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
        // windows: miniaudio's WASAPI backend needs nothing beyond the
        // default mingw libs (ole32/user32 come in via libc linking).
        else => {},
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // THE STANDARD OPTION (s129, m64's ruling): Debug unless
    // `-Doptimize=...` says otherwise, like any Zig project — so the
    // exes AND `zig build test` run with the safety checks and the
    // leak counting that a ReleaseFast default hid for years (s128b:
    // the container reader leaked every project it read, three test
    // fixtures passed by luck). `zig build -Doptimize=ReleaseFast` is
    // the fast build, for a live session with a heavy song and for a
    // release. The option used to be DUET's own, defaulting to
    // ReleaseFast; movy hard-coded the same for itself.
    const optimize = b.standardOptimizeOption(.{});

    // movy follows DUET's mode (it takes the standard options since its
    // s129 commit): a Debug duet gets a Debug movy, a fast one a fast one
    const dep_movy = b.dependency("movy", .{ .target = target, .optimize = optimize });
    const mod_movy = dep_movy.module("movy");

    // ---- duet (the terminal frontend) ------------------------------------
    // movy's terminal/input layer is termios-based, so this exe exists on
    // posix systems only; windows builds ship the GUI exe alone.
    const tui_supported = target.result.os.tag != .windows;
    if (tui_supported) {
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
        wireAudioSid(b, exe_mod);

        const exe = b.addExecutable(.{
            .name = "duet",
            .root_module = exe_mod,
        });
        // movy compiles its own lodepng (C) into the module; miniaudio needs libc too.
        exe.linkLibC();
        exe.linkLibCpp(); // reSID
        linkOsAudio(exe, target.result.os.tag);

        b.installArtifact(exe);

        const run_cmd = b.addRunArtifact(exe);
        run_cmd.step.dependOn(b.getInstallStep());
        if (b.args) |args| run_cmd.addArgs(args);
        b.step("run", "Run duet").dependOn(&run_cmd.step);

        const tui_step = b.step("tui", "Build only the terminal duet");
        tui_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }

    // ---- duet-gui (the SDL3 frontend) ------------------------------------
    // The SAME tracker core presented through a window: fake-terminal cell
    // grid + glyph atlas, movy.Frame as the software pixel/glow core, SDL
    // key events translated into movy-shaped keys. castholm/SDL
    // v0.4.2+3.4.4 is the newest release supporting zig 0.15.2 (v0.5.0
    // bumped to 0.16 — one zon line when DUET moves).
    const sdl_dep = b.dependency("sdl", .{ .target = target, .optimize = optimize });
    const gui_mod = b.createModule(.{
        .root_source_file = b.path("src/gui_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    gui_mod.addImport("movy", mod_movy);
    gui_mod.addAnonymousImport("duet_logo_png", .{
        .root_source_file = b.path("assets/duet.png"),
    });
    wireAudioSid(b, gui_mod);
    // stb_truetype bakes the embedded JetBrains Mono into the glyph atlas
    gui_mod.addIncludePath(b.path("vendor/stb"));
    gui_mod.addCSourceFile(.{
        .file = b.path("vendor/stb/stb_impl.c"),
        .flags = &.{"-std=c99"},
    });

    const gui_exe = b.addExecutable(.{
        .name = "duet-gui",
        .root_module = gui_mod,
    });
    gui_exe.linkLibC();
    gui_exe.linkLibCpp(); // reSID
    gui_exe.linkLibrary(sdl_dep.artifact("SDL3"));
    linkOsAudio(gui_exe, target.result.os.tag);

    b.installArtifact(gui_exe);

    const gui_step = b.step("gui", "Build only duet-gui");
    gui_step.dependOn(&b.addInstallArtifact(gui_exe, .{}).step);

    const run_gui_cmd = b.addRunArtifact(gui_exe);
    run_gui_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_gui_cmd.addArgs(args);
    b.step("run-gui", "Run duet-gui").dependOn(&run_gui_cmd.step);

    // loader tests run against tests/corpus/, so cwd must be the project root
    const test_step = b.step("test", "Run the three test roots over the corpus");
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
