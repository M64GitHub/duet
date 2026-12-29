//! How DUET is built. `zig build -l` lists every step, the usual ones are:
//!
//!   zig build                          everything but the web player, with safety checks
//!   zig build -Doptimize=ReleaseFast   the same, fast: for playing
//!   zig build test                     all tests
//!   zig build serve                    the web player, on http://localhost:8000
//!
//! The engine is one Zig module, `duet` (src/duet.zig): the file formats, the players,
//! the synths and the mixer. It opens no file and no sound device. Everything else here
//! is a client of it: the two programs, the C library, the examples and the web player.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // `standardOptimizeOption`, read by hand: the web player wants to know if it was given.
    const optimize_given = b.option(std.builtin.OptimizeMode, "optimize", "Prioritize performance, safety, or binary size (-O flag)");
    const optimize: std.builtin.OptimizeMode = optimize_given orelse switch (b.release_mode) {
        .off => .Debug,
        .fast, .any => .ReleaseFast,
        .safe => .ReleaseSafe,
        .small => .ReleaseSmall,
    };
    // Debug info holds the names of the folders it was built in.
    const strip = b.option(bool, "strip", "Build duet and duet-gui without debug info");

    const movy = b.dependency("movy", .{ .target = target, .optimize = optimize });
    const sizes = engineSizes(b);
    const p: Parts = .{
        .b = b,
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .movy = movy.module("movy"),
        .duet = engine(b, target, optimize, .{}, sizes),
        .sidmaker = b.createModule(.{ .root_source_file = b.path("src/sidmaker/sidmaker.zig"), .target = target, .optimize = optimize }),
    };
    addSidMaker(p);

    addTerminal(p);
    addWindow(p);
    const lib = addLibrary(p);
    addExamples(p, lib.static);
    addWebPlayer(b, sizes, if (optimize_given != null or b.release_mode != .off) optimize else .ReleaseSmall);
    addTests(p, lib.module);
}

/// What every native part needs.
const Parts = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: ?bool,
    movy: *std.Build.Module, // draws the terminal, and the glow in both programs
    duet: *std.Build.Module, // the engine
    sidmaker: *std.Build.Module, // a module becomes a .sid

    fn os(p: Parts) std.Target.Os.Tag {
        return p.target.result.os.tag;
    }
};

// ---------------------------------------------------------------- the engine

const resid_flags = [_][]const u8{"-DVERSION=\"0.16\""}; // version.cc needs it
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

/// A package that uses DUET gets the public module: `b.dependency("duet", .{}).module("duet")`.
/// The web player builds a second one for itself, for one thread.
const Shape = struct { public: bool = true, single_threaded: ?bool = null };

/// The module `duet`, with reSID, the SID chip, inside.
fn engine(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, shape: Shape, sizes: *std.Build.Module) *std.Build.Module {
    const options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/duet.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true, // reSID
        .single_threaded = shape.single_threaded,
    };
    const mod = if (shape.public) b.addModule("duet", options) else b.createModule(options);
    mod.addImport("duet_options", sizes);
    mod.addIncludePath(b.path("vendor/resid"));
    mod.addIncludePath(b.path("src/sid"));
    for (resid_sources) |src| mod.addCSourceFile(.{ .file = b.path(src), .flags = &resid_flags });
    mod.addCSourceFile(.{ .file = b.path("src/sid/sid_shim.cpp"), .flags = &resid_flags });
    return mod;
}

/// Buffer sizes for small machines, also as arguments of `b.dependency("duet", .{ .span_frames = 128 })`.
/// Without them the defaults in src/options.zig hold.
fn engineSizes(b: *std.Build) *std.Build.Module {
    const sizes = [_]struct { []const u8, []const u8 }{
        .{ "span_frames", "Frames per render span: the Engine slices longer host blocks, and every span buffer is this big (default 4096)" },
        .{ "tap_ring_frames", "Stereo frames in each of the tap feed's two rings, the visualizer's and the scope's (power of two, default 8192)" },
        .{ "event_ring_cap", "Events the event ring holds before it drops (power of two, default 4096)" },
        .{ "song_end_table_len", "Entries in the song-end map's key table; a .once render ends where it fills (power of two, default 16384)" },
    };
    const given = b.addOptions();
    for (sizes) |s| if (b.option(usize, s[0], s[1])) |v| given.addOption(usize, s[0], v);
    return given.createModule();
}

// -------------------------------------------------------------- the programs

/// `duet`, for the terminal. Windows has the window only.
fn addTerminal(p: Parts) void {
    if (p.os() == .windows) return;
    const b = p.b;
    const exe = b.addExecutable(.{ .name = "duet", .root_module = program(p, "src/app/main.zig") });
    linkProgram(p, exe);
    b.installArtifact(exe);
    addRunStep(b, exe, "run", "Run duet");
    b.step("tui", "Build only the terminal duet").dependOn(&b.addInstallArtifact(exe, .{}).step);
}

/// `duet-gui`: the same program in a window of its own, with SDL3.
fn addWindow(p: Parts) void {
    const b = p.b;
    const sdl = b.dependency("sdl", .{ .target = p.target, .optimize = p.optimize });
    const mod = program(p, "src/app/gui_main.zig");
    // draws the font
    mod.addIncludePath(b.path("vendor/stb"));
    mod.addCSourceFile(.{ .file = b.path("vendor/stb/stb_impl.c"), .flags = &.{"-std=c99"} });
    switch (p.os()) {
        .windows => {
            mod.addCSourceFile(.{ .file = b.path("src/app/win_console.c"), .flags = &.{"-std=c99"} });
            mod.addWin32ResourceFile(.{ .file = b.path("assets/icon/duet.rc") });
        },
        .linux => mod.addAnonymousImport("duet_icon_ico", .{ .root_source_file = b.path("assets/icon/duet.ico") }),
        else => {},
    }
    const exe = b.addExecutable(.{ .name = "duet-gui", .root_module = mod });
    exe.linkLibrary(sdl.artifact("SDL3"));
    linkProgram(p, exe);
    b.installArtifact(exe);
    b.step("gui", "Build only duet-gui").dependOn(&b.addInstallArtifact(exe, .{}).step);
    addRunStep(b, exe, "run-gui", "Run duet-gui");
}

/// What both programs are made of. The logo is inside the binary.
fn program(p: Parts, root: []const u8) *std.Build.Module {
    const mod = p.b.createModule(.{
        .root_source_file = p.b.path(root),
        .target = p.target,
        .optimize = p.optimize,
        .strip = p.strip,
    });
    mod.addImport("duet", p.duet);
    mod.addImport("movy", p.movy);
    mod.addImport("sidmaker", p.sidmaker);
    mod.addAnonymousImport("duet_logo_png", .{ .root_source_file = p.b.path("assets/duet.png") });
    mod.addAnonymousImport("keymap_sidwizard", .{ .root_source_file = p.b.path("keymaps/sidwizard.zon") });
    addSoundDevice(p.b, mod);
    return mod;
}

/// SID-Maker, Hermit's four C64 programs, and zig64, the 6510 they run on.
fn addSidMaker(p: Parts) void {
    const b = p.b;
    p.sidmaker.addImport("duet", p.duet);
    p.sidmaker.addImport("zig64", b.dependency("zig64", .{ .target = p.target, .optimize = p.optimize }).module("zig64"));
    for ([_][]const u8{ "SID-Maker", "SID-Maker-2SID", "SID-Maker-3SID", "SID-Maker-4SID" }, 1..) |name, n| {
        p.sidmaker.addAnonymousImport(b.fmt("sid-maker-{d}", .{n}), .{ .root_source_file = b.path(b.fmt("vendor/sid-maker/{s}.prg", .{name})) });
    }
}

fn linkProgram(p: Parts, exe: *std.Build.Step.Compile) void {
    exe.linkLibC();
    exe.linkLibCpp(); // reSID
    linkSystemSound(p, exe);
}

fn addRunStep(b: *std.Build, exe: *std.Build.Step.Compile, name: []const u8, about: []const u8) void {
    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    if (b.args) |args| run.addArgs(args);
    b.step(name, about).dependOn(&run.step);
}

/// miniaudio, behind four functions of our own.
fn addSoundDevice(b: *std.Build, mod: *std.Build.Module) void {
    mod.addIncludePath(b.path("vendor/miniaudio"));
    mod.addIncludePath(b.path("src/app"));
    mod.addCSourceFile(.{ .file = b.path("src/app/ma_shim.c"), .flags = &.{"-std=c99"} });
}

fn linkSystemSound(p: Parts, exe: *std.Build.Step.Compile) void {
    switch (p.os()) {
        .macos => {
            // For an older macOS or the other chip, `--sysroot` says where Apple's files are.
            if (p.b.sysroot) |root| {
                exe.root_module.addSystemFrameworkPath(.{ .cwd_relative = p.b.pathJoin(&.{ root, "System/Library/Frameworks" }) });
                exe.root_module.addSystemIncludePath(.{ .cwd_relative = p.b.pathJoin(&.{ root, "usr/include" }) });
            }
            for ([_][]const u8{ "CoreFoundation", "CoreAudio", "AudioToolbox", "AudioUnit" }) |f| exe.linkFramework(f);
        },
        // ALSA, PulseAudio and JACK are looked for when DUET starts, none is needed to build
        .linux => for ([_][]const u8{ "pthread", "m", "dl" }) |l| exe.linkSystemLibrary(l),
        else => {},
    }
}

// ------------------------------------------------------------- the C library

const Library = struct { static: *std.Build.Step.Compile, module: *std.Build.Module };

/// libduet, static and shared, with include/duet.h.
fn addLibrary(p: Parts) Library {
    const b = p.b;
    const mod = b.createModule(.{
        .root_source_file = b.path("src/capi.zig"),
        .target = p.target,
        .optimize = p.optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    mod.addImport("duet", p.duet);
    const static = b.addLibrary(.{
        // on Windows `duet.lib` is the DLL's own
        .name = if (p.os() == .windows) "duet_static" else "duet",
        .root_module = mod,
        .linkage = .static,
    });
    static.bundle_compiler_rt = true; // so that a compiler other than Zig can link it
    static.installHeader(b.path("include/duet.h"), "duet.h");
    const shared = b.addLibrary(.{ .name = "duet", .root_module = mod, .linkage = .dynamic });

    const step = b.step("lib", "Build only libduet (static + shared) over the C ABI");
    for ([_]*std.Build.Step.Compile{ static, shared }) |lib| {
        b.installArtifact(lib);
        step.dependOn(&b.addInstallArtifact(lib, .{}).step);
    }
    return .{ .static = static, .module = mod };
}

/// Two small players: `cplay` in C over the header, `zigplay` in Zig over the module.
fn addExamples(p: Parts, libduet: *std.Build.Step.Compile) void {
    const b = p.b;
    const cplay_mod = b.createModule(.{ .target = p.target, .optimize = p.optimize, .link_libc = true, .link_libcpp = true });
    cplay_mod.addIncludePath(b.path("include"));
    cplay_mod.addIncludePath(b.path("vendor/miniaudio"));
    cplay_mod.addCSourceFile(.{ .file = b.path("examples/cplay.c"), .flags = &.{"-std=c99"} });
    cplay_mod.linkLibrary(libduet);
    const cplay = b.addExecutable(.{ .name = "cplay", .root_module = cplay_mod });
    linkSystemSound(p, cplay);

    const zigplay_mod = b.createModule(.{ .root_source_file = b.path("examples/zigplay.zig"), .target = p.target, .optimize = p.optimize });
    zigplay_mod.addImport("duet", p.duet);
    addSoundDevice(b, zigplay_mod);
    const zigplay = b.addExecutable(.{ .name = "zigplay", .root_module = zigplay_mod });
    linkProgram(p, zigplay);

    const step = b.step("examples", "Build the two library examples (cplay over the C ABI, zigplay over the Zig module)");
    for ([_]*std.Build.Step.Compile{ cplay, zigplay }) |exe| {
        b.installArtifact(exe);
        step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
}

// ------------------------------------------------------------ the web player

/// The engine as WebAssembly, with its page and the songs of gallery/. ReleaseSmall unless
/// told otherwise: a Debug module is too slow to play.
fn addWebPlayer(b: *std.Build, sizes: *std.Build.Module, optimize: std.builtin.OptimizeMode) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const mod = b.createModule(.{
        .root_source_file = b.path("src/wasm.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .single_threaded = true,
    });
    mod.addImport("duet", engine(b, target, optimize, .{ .public = false, .single_threaded = true }, sizes));
    const wasm = b.addExecutable(.{ .name = "duet", .root_module = mod });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    wasm.wasi_exec_model = .reactor;

    // The page asks for its scripts and the module by a hash of their bytes, so that a
    // browser never pairs a new page with an old script (tools/webstamp.zig).
    const stamp = b.addRunArtifact(b.addExecutable(.{
        .name = "webstamp",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/webstamp.zig"), .target = b.graph.host, .optimize = .ReleaseSafe }),
    }));
    stamp.addFileArg(b.path("examples/webplay/index.html"));
    const index = stamp.addOutputFileArg("index.html");
    stamp.addFileArg(wasm.getEmittedBin());
    for ([_][]const u8{ "duet-player.js", "duet-web.js", "duet-worklet.js" }) |f| stamp.addFileArg(b.path(b.fmt("examples/webplay/{s}", .{f})));

    const songs = b.path("gallery/songs.json");
    const page: std.Build.InstallDir = .{ .custom = "web" };
    const step = b.step("wasm", "Build the web player into zig-out/web (duet.wasm + the page + the gallery)");
    installPage(b, step, page, wasm, index, songs, null);

    // `web-dist`: the same as a zip, from a folder that is emptied first
    const dist: std.Build.InstallDir = .{ .custom = "web-dist/duet-web" };
    const dist_step = b.step("web-dist", "The web player as zig-out/duet-web-<version>.zip (a clean install into zig-out/web-dist/duet-web first)");
    const clean = b.addRemoveDirTree(.{ .cwd_relative = b.getInstallPath(dist, "") });
    const zip = b.addSystemCommand(&.{ "python3", "tools/web-dist.py", b.getInstallPath(dist, ""), b.install_path });
    installPage(b, &zip.step, dist, wasm, index, songs, &clean.step);
    dist_step.dependOn(&zip.step);

    // `wasm-local`: the same with your own songs out of local/, a folder git ignores
    const local: std.Build.InstallDir = .{ .custom = "web-local" };
    const local_step = b.step("wasm-local", "The web player + the gallery + local/ (the songs that never ship) into zig-out/web-local");
    const merge = b.addSystemCommand(&.{ "python3", "tools/web-local.py" });
    merge.addFileArg(songs);
    merge.addArg("local/songs.json");
    const both = merge.addOutputFileArg("songs.json");
    merge.has_side_effects = true; // local/songs.json may not be there
    installPage(b, local_step, local, wasm, index, both, null);
    local_step.dependOn(&b.addInstallDirectory(.{ .source_dir = b.path("local"), .install_dir = local, .install_subdir = "songs/local", .exclude_extensions = &.{ ".json", ".md", ".DS_Store" } }).step);

    addServeStep(b, "serve-local", "Serve zig-out/web-local on http://localhost:8001 (builds wasm-local first)", local, "8001", local_step);
    addServeStep(b, "serve", "Serve zig-out/web on http://localhost:8000 (builds the web player first)", page, "8000", step);
}

/// Everything the page needs in one folder: the player, the font, the gallery, the licences.
fn installPage(b: *std.Build, step: *std.Build.Step, dir: std.Build.InstallDir, wasm: *std.Build.Step.Compile, index: std.Build.LazyPath, songs: std.Build.LazyPath, after: ?*std.Build.Step) void {
    const steps = [_]*std.Build.Step{
        &b.addInstallArtifact(wasm, .{ .dest_dir = .{ .override = dir } }).step,
        &b.addInstallFileWithDir(index, dir, "index.html").step,
        &b.addInstallDirectory(.{ .source_dir = b.path("examples/webplay"), .install_dir = dir, .install_subdir = "", .exclude_extensions = &.{ "index.html", ".DS_Store" } }).step,
        &b.addInstallFileWithDir(b.path("src/app/gui/assets/JetBrainsMono-Regular.ttf"), dir, "JetBrainsMono-Regular.ttf").step,
        &b.addInstallFileWithDir(b.path("src/app/gui/assets/OFL.txt"), dir, "OFL.txt").step,
        &b.addInstallDirectory(.{ .source_dir = b.path("gallery"), .install_dir = dir, .install_subdir = "songs", .exclude_extensions = &.{ ".json", ".DS_Store" } }).step,
        &b.addInstallFileWithDir(songs, dir, "songs.json").step,
        &b.addInstallFileWithDir(b.path("LICENSE"), dir, "LICENSES/GPL-2.0.txt").step,
        &b.addInstallFileWithDir(b.path("src/app/gui/assets/OFL.txt"), dir, "LICENSES/OFL-1.1.txt").step,
    };
    for (steps) |s| {
        if (after) |a| s.dependOn(a);
        step.dependOn(s);
    }
}

/// For this machine only: a page with a sound worklet needs http, a file:// address is not enough.
fn addServeStep(b: *std.Build, name: []const u8, about: []const u8, dir: std.Build.InstallDir, port: []const u8, needs: *std.Build.Step) void {
    const serve = b.addSystemCommand(&.{ "python3", "-m", "http.server", "-b", "127.0.0.1", "-d", b.getInstallPath(dir, ""), port });
    serve.step.dependOn(needs);
    b.step(name, about).dependOn(&serve.step);
}

// ----------------------------------------------------------------- the tests

/// Four sets: the engine's, the C library's, SID-Maker's and the programs'. They read tests/ and gallery/.
fn addTests(p: Parts, capi: *std.Build.Module) void {
    const b = p.b;
    const app = b.createModule(.{
        .root_source_file = b.path("src/app/tests.zig"),
        .target = p.target,
        .optimize = p.optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    app.addImport("duet", p.duet);
    app.addImport("movy", p.movy);
    app.addAnonymousImport("keymap_sidwizard", .{ .root_source_file = b.path("keymaps/sidwizard.zon") });
    app.addImport("sidmaker", p.sidmaker);

    const step = b.step("test", "Run the library's, the C ABI's, SID-Maker's and the app's test roots over the corpus");
    for ([_]*std.Build.Module{ p.duet, capi, p.sidmaker, app }) |root| {
        const run = b.addRunArtifact(b.addTest(.{ .root_module = root }));
        run.setCwd(b.path("."));
        step.dependOn(&run.step);
    }
}
