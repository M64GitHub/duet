const std = @import("std");

// THE LIBRARY (XXI.c THE MODULE BOUNDARY, s130): the module `duet` IS
// the engine — formats, players, synths, room, probe, bounce — rooted
// at src/duet.zig. It CARRIES reSID (16 .cc + sid_shim.cpp, GPL-2+),
// so anything that imports it gets the chips compiled and linked, and
// it carries NO miniaudio: the device is the app's. A file belongs to
// ONE module, so the app (src/app/) reaches every engine name through
// `@import("duet")` and the compiler enforces the boundary. Three
// artifacts leave `zig build`: `duet`, `duet-gui`, and libduet (static
// + shared, over src/capi.zig — the C ABI, XXI.e).
const resid_flags = [_][]const u8{"-DVERSION=\"0.16\""}; // version.cc will not compile without it
const resid_sources = [_][]const u8{
    "vendor/resid/envelope.cc",     "vendor/resid/extfilt.cc",
    "vendor/resid/filter.cc",       "vendor/resid/pot.cc",
    "vendor/resid/sid.cc",          "vendor/resid/version.cc",
    "vendor/resid/voice.cc",        "vendor/resid/wave.cc",
    "vendor/resid/wave6581_PS_.cc", "vendor/resid/wave6581_PST.cc",
    "vendor/resid/wave6581_P_T.cc", "vendor/resid/wave6581__ST.cc",
    "vendor/resid/wave8580_PS_.cc", "vendor/resid/wave8580_PST.cc",
    "vendor/resid/wave8580_P_T.cc", "vendor/resid/wave8580__ST.cc",
};

/// The `duet` module: the engine's root plus the reSID core it wraps
/// (engine.zig's `SidBackend` is the tree's only reSID @cImport, so the
/// include path and the C++ sources ride the module, never a consumer).
fn duetModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const mod = b.addModule("duet", .{
        .root_source_file = b.path("src/duet.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true, // reSID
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
    return mod;
}

/// miniaudio: the 4MB header never goes through translate-c — a tiny C
/// shim (ma_shim.c) owns MA_IMPLEMENTATION and exposes a 4-function
/// surface. The DEVICE is the app's (the library never opens one), so
/// the shim rides the two exe modules and never `duet`.
/// (.cc/.cpp are C++ to clang by extension; no -x needed)
fn wireMiniaudio(b: *std.Build, mod: *std.Build.Module) void {
    mod.addIncludePath(b.path("vendor/miniaudio"));
    mod.addIncludePath(b.path("src/app"));
    mod.addCSourceFile(.{
        .file = b.path("src/app/ma_shim.c"),
        .flags = &.{"-std=c99"},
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
    // s129 commit): a Debug duet gets a Debug movy, a fast one a fast one.
    // movy stays OUT of the library: it is the presenters' dependency.
    const dep_movy = b.dependency("movy", .{ .target = target, .optimize = optimize });
    const mod_movy = dep_movy.module("movy");

    const mod_duet = duetModule(b, target, optimize);

    // ---- duet (the terminal frontend) ------------------------------------
    // movy's terminal/input layer is termios-based, so this exe exists on
    // posix systems only; windows builds ship the GUI exe alone.
    const tui_supported = target.result.os.tag != .windows;
    if (tui_supported) {
        const exe_mod = b.createModule(.{
            .root_source_file = b.path("src/app/main.zig"),
            .target = target,
            .optimize = optimize,
        });
        exe_mod.addImport("duet", mod_duet);
        exe_mod.addImport("movy", mod_movy);
        // the splash logo rides inside the binary: logoview @embedFile's it
        exe_mod.addAnonymousImport("duet_logo_png", .{
            .root_source_file = b.path("assets/duet.png"),
        });
        wireMiniaudio(b, exe_mod);

        const exe = b.addExecutable(.{
            .name = "duet",
            .root_module = exe_mod,
        });
        // movy compiles its own lodepng (C) into the module; miniaudio needs libc too.
        exe.linkLibC();
        exe.linkLibCpp(); // reSID, through the module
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
        .root_source_file = b.path("src/app/gui_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    gui_mod.addImport("duet", mod_duet);
    gui_mod.addImport("movy", mod_movy);
    gui_mod.addAnonymousImport("duet_logo_png", .{
        .root_source_file = b.path("assets/duet.png"),
    });
    wireMiniaudio(b, gui_mod);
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
    gui_exe.linkLibCpp(); // reSID, through the module
    gui_exe.linkLibrary(sdl_dep.artifact("SDL3"));
    linkOsAudio(gui_exe, target.result.os.tag);

    b.installArtifact(gui_exe);

    const gui_step = b.step("gui", "Build only duet-gui");
    gui_step.dependOn(&b.addInstallArtifact(gui_exe, .{}).step);

    const run_gui_cmd = b.addRunArtifact(gui_exe);
    run_gui_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_gui_cmd.addArgs(args);
    b.step("run-gui", "Run duet-gui").dependOn(&run_gui_cmd.step);

    // ---- libduet (the C ABI artifact) ------------------------------------
    // Static + shared over src/capi.zig (THE C ABI, XXI.e: the exports
    // behind include/duet.h, installed beside them as zig-out/include/
    // duet.h): the artifact, its link line (reSID + libc++, no
    // miniaudio, no movy) and the module boundary are proven by every
    // `zig build`; the C example below is the header's compile test.
    const capi_mod = b.createModule(.{
        .root_source_file = b.path("src/capi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    capi_mod.addImport("duet", mod_duet);
    const lib_static = b.addLibrary(.{
        // windows spells a static lib AND a DLL's import lib `duet.lib`,
        // so the static one takes the usual `_static` suffix there (the
        // 1.5 KB import lib silently won the name in s130's first cross
        // build); everywhere else it is libduet.a beside libduet.so|dylib
        .name = if (target.result.os.tag == .windows) "duet_static" else "duet",
        .root_module = capi_mod,
        .linkage = .static,
    });
    // The archive carries compiler-rt (s134): a foreign toolchain links
    // it without Zig's runtime beside it — the `.zon` parser's f128
    // arithmetic (`__divtf3`, `__eqtf2`) otherwise comes up undefined
    // against a libc's builtins. A Zig-driven link (the examples, `zig
    // cc`) never needed it; a shared library bundles it by default.
    lib_static.bundle_compiler_rt = true;
    const lib_shared = b.addLibrary(.{
        .name = "duet",
        .root_module = capi_mod,
        .linkage = .dynamic,
    });
    lib_static.installHeader(b.path("include/duet.h"), "duet.h");
    b.installArtifact(lib_static);
    b.installArtifact(lib_shared);
    const lib_step = b.step("lib", "Build only libduet (static + shared) over the C ABI");
    lib_step.dependOn(&b.addInstallArtifact(lib_static, .{}).step);
    lib_step.dependOn(&b.addInstallArtifact(lib_shared, .{}).step);

    // ---- the examples (XXI.e) --------------------------------------------
    // Two clients of the library, one per surface, both installed by the
    // default step so the surfaces cannot drift unnoticed: examples/
    // cplay.c is a C player over include/duet.h + miniaudio, linked
    // against libduet.a — COMPILING IT IS THE HEADER'S TEST; examples/
    // zigplay.zig is the same program over the Zig module, with the
    // app's four-function miniaudio shim for a device. Each bounces to
    // a wav with -o, and tools/capi-ab.sh cmp's those against --render.
    const examples_step = b.step("examples", "Build the two library examples (cplay over the C ABI, zigplay over the Zig module)");
    {
        const cplay_mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true, // reSID rides inside libduet.a
        });
        cplay_mod.addIncludePath(b.path("include"));
        cplay_mod.addIncludePath(b.path("vendor/miniaudio"));
        cplay_mod.addCSourceFile(.{
            .file = b.path("examples/cplay.c"),
            .flags = &.{"-std=c99"},
        });
        cplay_mod.linkLibrary(lib_static);
        const cplay = b.addExecutable(.{ .name = "cplay", .root_module = cplay_mod });
        linkOsAudio(cplay, target.result.os.tag);
        b.installArtifact(cplay);
        examples_step.dependOn(&b.addInstallArtifact(cplay, .{}).step);
    }
    {
        const zigplay_mod = b.createModule(.{
            .root_source_file = b.path("examples/zigplay.zig"),
            .target = target,
            .optimize = optimize,
        });
        zigplay_mod.addImport("duet", mod_duet);
        wireMiniaudio(b, zigplay_mod);
        const zigplay = b.addExecutable(.{ .name = "zigplay", .root_module = zigplay_mod });
        zigplay.linkLibC();
        zigplay.linkLibCpp();
        linkOsAudio(zigplay, target.result.os.tag);
        b.installArtifact(zigplay);
        examples_step.dependOn(&b.addInstallArtifact(zigplay, .{}).step);
    }

    // ---- the tests: three roots -------------------------------------------
    // THE LIBRARY TESTS ITSELF: src/duet.zig's `test` block reaches the
    // three library roots (it/tests.zig, sid/tests.zig, tests.zig), so
    // the very module the exes import is what runs — reSID linked
    // through it, no miniaudio, no movy. THE C ABI TESTS ITSELF (XXI.e):
    // src/capi.zig's own tests drive the REAL exports (a dependency
    // module's tests never run from a consumer's root, so the library's
    // are not counted twice). THE APP'S ROOT (src/app/tests.zig) holds
    // the movy-free reducers and the app's own pieces; it imports `duet`
    // the way the app does. All read tests/corpus/ cwd-relative, so cwd
    // is the project root.
    const test_step = b.step("test", "Run the library's, the C ABI's and the app's test roots over the corpus");
    {
        const lib_tests = b.addTest(.{ .root_module = mod_duet });
        const run = b.addRunArtifact(lib_tests);
        run.setCwd(b.path("."));
        test_step.dependOn(&run.step);
    }
    {
        const capi_tests = b.addTest(.{ .root_module = capi_mod });
        const run = b.addRunArtifact(capi_tests);
        run.setCwd(b.path("."));
        test_step.dependOn(&run.step);
    }
    {
        const app_mod = b.createModule(.{
            .root_source_file = b.path("src/app/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
        });
        app_mod.addImport("duet", mod_duet);
        // The reducers are movy-free on purpose, but TextCanvas is not —
        // it borrows movy's Rgb — so any test that draws needs the
        // module in scope. Zig analyses imports lazily, so the tests
        // that never touch a canvas pay nothing for this.
        app_mod.addImport("movy", mod_movy);
        const app_tests = b.addTest(.{ .root_module = app_mod });
        const run = b.addRunArtifact(app_tests);
        run.setCwd(b.path("."));
        test_step.dependOn(&run.step);
    }
}
