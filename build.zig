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
/// `shape` (XXII.b): the tracker's module is PUBLIC — `b.dependency(..)
/// .module("duet")` is a consumer's road — and threaded; the web player's
/// is a private SECOND instance for wasm32, SINGLE-THREADED by design
/// (src/atomic.zig's law: the worklet renders and takes its verbs on one
/// thread). A second `addModule("duet")` would silently replace the
/// public one, so the wasm instance is `createModule`d.
const ModuleShape = struct { public: bool = true, single_threaded: ?bool = null };

/// THE COMPILE-TIME SIZES (XXIX.B5, src/options.zig): the module's
/// `duet_options` import, ONE for every instance this file builds. It
/// carries only the sizes `-D` named, so a plain `zig build` (the app,
/// the tests, the C ABI, the web player, the examples) and a
/// `b.dependency("duet", …)` that names none get a module with nothing
/// in it, and the library's own defaults stand. A package consumer sizes
/// its Engine with dependency args of the same names
/// (`b.dependency("duet", .{ .span_frames = 128 })`); a program that
/// builds the module from the tree by path adds this import itself
/// (DUET POCKET's build does). The names, defaults and laws (a span of at
/// least one frame, the three capacities powers of two) are
/// src/options.zig's, which refuses anything else at compile time.
const size_options = [_]struct { []const u8, []const u8 }{
    .{ "span_frames", "Frames per render span: the Engine slices longer host blocks, and every span buffer is this big (default 4096)" },
    .{ "tap_ring_frames", "Stereo frames in each of the tap feed's two rings, the visualizer's and the scope's (power of two, default 8192)" },
    .{ "event_ring_cap", "Events the event ring holds before it drops (power of two, default 4096)" },
    .{ "song_end_table_len", "Entries in the song-end map's key table; a .once render ends where it fills (power of two, default 16384)" },
};

fn duetOptions(b: *std.Build) *std.Build.Module {
    const o = b.addOptions();
    for (size_options) |k| {
        if (b.option(usize, k[0], k[1])) |v| o.addOption(usize, k[0], v);
    }
    return o.createModule();
}

fn duetModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, shape: ModuleShape, options: *std.Build.Module) *std.Build.Module {
    const opts: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/duet.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true, // reSID
        .single_threaded = shape.single_threaded,
    };
    const mod = if (shape.public) b.addModule("duet", opts) else b.createModule(opts);
    mod.addImport("duet_options", options);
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

/// THE GALLERY moved OUT of this file in s137 (XXIII.b): it is `gallery/` in
/// the tree now — the songs the web player ships, with `gallery/songs.json`
/// (written by `tools/gallery-manifest.mjs` from the files' own headers) and
/// `gallery/MANIFEST.md` for the provenance. The wasm step below installs the
/// folder wholesale; nothing about the gallery is compiled in any more.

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

fn linkOsAudio(b: *std.Build, exe: *std.Build.Step.Compile, os_tag: std.Target.Os.Tag) void {
    switch (os_tag) {
        .macos => {
            // `-Dtarget=x86_64-macos.13.0`: Zig looks for Apple's files by itself
            // only when it builds for the Mac it runs on. For another chip or an
            // older system they are where `--sysroot` says (tools/package.sh).
            if (b.sysroot) |root| {
                exe.root_module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ root, "System/Library/Frameworks" }) });
                exe.root_module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ root, "usr/include" }) });
            }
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

/// THE WEB DIRECTORY (XXII.d, XXIII.e): everything that serves as the player
/// — the module, the page (its index.html the STAMPED one), the font with its
/// OFL beside it, THE GALLERY wholesale as songs/ (its layout is load-bearing:
/// a project's song files are fetched from where its own spelling says) with
/// songs.json one level up because the page fetches `songs.json` then
/// `songs/<main>`, and the licences the page hands
/// out (the module is a distributed reSID build, so the GPL text travels
/// with it). Installed twice: into zig-out/web for `zig build wasm` / `serve`
/// (incremental — an install never prunes), and into the dist's staging dir,
/// which `web-dist` empties first (`after`) so the zip and the deploy ship no
/// ghost — and a third time into zig-out/web-local for `wasm-local` (s145), where
/// `songs` is the gallery's list MERGED with local/'s. `step` is what the
/// installs hang on.
fn installWeb(b: *std.Build, step: *std.Build.Step, dir: std.Build.InstallDir, wasm: *std.Build.Step.Compile, index: std.Build.LazyPath, songs: std.Build.LazyPath, after: ?*std.Build.Step) void {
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
    // The same option `standardOptimizeOption` declares, read by hand so
    // its ABSENCE is visible (s136b): the web player's default is
    // ReleaseSmall — `zig build serve` at Debug served an 11 MB module
    // that could not keep up — while `-Doptimize=…` / `--release=…`,
    // when given, still reach every artifact including the module.
    const optimize_opt = b.option(std.builtin.OptimizeMode, "optimize", "Prioritize performance, safety, or binary size (-O flag)");
    const optimize: std.builtin.OptimizeMode = optimize_opt orelse switch (b.release_mode) {
        .off => .Debug,
        .fast, .any => .ReleaseFast,
        .safe => .ReleaseSafe,
        .small => .ReleaseSmall,
    };

    // For a package: duet and duet-gui without debug info, which holds the names
    // of this machine's folders (Windows: the .pdb's path). Not given, they are
    // built as always.
    const strip = b.option(bool, "strip", "Build duet and duet-gui without debug info");

    // movy follows DUET's mode (it takes the standard options since its
    // s129 commit): a Debug duet gets a Debug movy, a fast one a fast one.
    // movy stays OUT of the library: it is the presenters' dependency.
    const dep_movy = b.dependency("movy", .{ .target = target, .optimize = optimize });
    const mod_movy = dep_movy.module("movy");

    // THE COMPILE-TIME SIZES (XXIX.B5): one options module, both instances
    const duet_options = duetOptions(b);
    const mod_duet = duetModule(b, target, optimize, .{}, duet_options);

    // ---- duet (the terminal frontend) ------------------------------------
    // movy's terminal/input layer is termios-based, so this exe exists on
    // posix systems only; windows builds ship the GUI exe alone.
    const tui_supported = target.result.os.tag != .windows;
    if (tui_supported) {
        const exe_mod = b.createModule(.{
            .root_source_file = b.path("src/app/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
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
        linkOsAudio(b, exe, target.result.os.tag);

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
        .strip = strip,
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
    if (target.result.os.tag == .windows) {
        // the console window beside a double-clicked duet-gui.exe
        gui_mod.addCSourceFile(.{ .file = b.path("src/app/win_console.c"), .flags = &.{"-std=c99"} });
        // ... and its icon, the window's as well: SDL takes the first one in it
        gui_mod.addWin32ResourceFile(.{ .file = b.path("assets/icon/duet.rc") });
    }
    // Linux: the program hands its window the icon itself (frontend/sdl.zig)
    if (target.result.os.tag == .linux) gui_mod.addAnonymousImport("duet_icon_ico", .{
        .root_source_file = b.path("assets/icon/duet.ico"),
    });

    const gui_exe = b.addExecutable(.{
        .name = "duet-gui",
        .root_module = gui_mod,
    });
    gui_exe.linkLibC();
    gui_exe.linkLibCpp(); // reSID, through the module
    gui_exe.linkLibrary(sdl_dep.artifact("SDL3"));
    linkOsAudio(b, gui_exe, target.result.os.tag);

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
        linkOsAudio(b, cplay, target.result.os.tag);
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
        linkOsAudio(b, zigplay, target.result.os.tag);
        b.installArtifact(zigplay);
        examples_step.dependOn(&b.addInstallArtifact(zigplay, .{}).step);
    }

    // ---- the web player (XXII, s136) --------------------------------------
    // `zig build wasm`: the library a SECOND time, for wasm32-wasi as a
    // REACTOR (no _start — the exports are the surface) and SINGLE-
    // THREADED (the worklet renders and takes its verbs on one thread;
    // the u64 atomics are src/atomic.zig's plain words there), rooted at
    // src/wasm.zig — the C ABI's 57 exports plus the six host verbs a
    // browser needs (an allocator, THE FILE TABLE the .zon resolver
    // reads, the last error). Installed into zig-out/web/ beside the
    // page (examples/webplay/), the gallery, the font and its license,
    // so the directory serves as-is (`zig build serve`). NOT in the
    // default step: it is the whole library compiled again, and
    // tools/wasm-ab.sh is its pin. The mode: ReleaseSmall unless
    // -Doptimize / --release says otherwise (s136b) — the web's mode is
    // 2.4 MB, 253 KB gzipped, 22x real time on two chips; a Debug module
    // (`-Doptimize=Debug`, the leak gate's) is 11 MB and cannot keep up.
    {
        const wasm_optimize: std.builtin.OptimizeMode = if (optimize_opt != null or b.release_mode != .off) optimize else .ReleaseSmall;
        const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
        const mod_duet_wasm = duetModule(b, wasm_target, wasm_optimize, .{ .public = false, .single_threaded = true }, duet_options);
        const wasm_mod = b.createModule(.{
            .root_source_file = b.path("src/wasm.zig"),
            .target = wasm_target,
            .optimize = wasm_optimize,
            .link_libc = true,
            .link_libcpp = true,
            .single_threaded = true,
        });
        wasm_mod.addImport("duet", mod_duet_wasm);
        const wasm = b.addExecutable(.{ .name = "duet", .root_module = wasm_mod });
        wasm.entry = .disabled;
        wasm.rdynamic = true;
        wasm.wasi_exec_model = .reactor;

        const web: std.Build.InstallDir = .{ .custom = "web" };
        const wasm_step = b.step("wasm", "Build the web player into zig-out/web (duet.wasm + the page + the gallery)");
        // THE STAMP (XXIII.e): index.html goes out with __DUET_STAMP__ replaced
        // by a hash of the engine's files — the module and the three scripts —
        // and the page puts it on their URLs (`?v=`), so a script's URL changes
        // exactly when its bytes do: cacheable for good on a public host, and
        // never a new page over an old script (tools/webstamp.zig has the why).
        // The source index.html is excluded from the wholesale install and
        // this generated one takes its place.
        const stamp_mod = b.createModule(.{ .root_source_file = b.path("tools/webstamp.zig"), .target = b.graph.host, .optimize = .ReleaseSafe });
        const stamp_exe = b.addExecutable(.{ .name = "webstamp", .root_module = stamp_mod });
        const stamp = b.addRunArtifact(stamp_exe);
        stamp.addFileArg(b.path("examples/webplay/index.html"));
        const stamped_index = stamp.addOutputFileArg("index.html");
        stamp.addFileArg(wasm.getEmittedBin());
        stamp.addFileArg(b.path("examples/webplay/duet-player.js"));
        stamp.addFileArg(b.path("examples/webplay/duet-web.js"));
        stamp.addFileArg(b.path("examples/webplay/duet-worklet.js"));
        installWeb(b, wasm_step, web, wasm, stamped_index, b.path("gallery/songs.json"), null);
        // THE DIST (XXIII.e): `zig build web-dist` — the same directory installed
        // into a staging dir that is EMPTIED first (an install never prunes;
        // zig-out/web once kept a dead gallery beside the live one), then
        // tools/web-dist.py zips it as zig-out/duet-web-<version>.zip with the
        // version folder on top. tools/web-deploy.sh copies the same staging dir
        // into m64's Pages repo (his ruling: by hand, no workflow). Python
        // because std.zip does not write in 0.15.2.
        const dist_dir: std.Build.InstallDir = .{ .custom = "web-dist/duet-web" };
        const dist_step = b.step("web-dist", "The web player as zig-out/duet-web-<version>.zip (a clean install into zig-out/web-dist/duet-web first)");
        const clean = b.addRemoveDirTree(.{ .cwd_relative = b.getInstallPath(dist_dir, "") });
        const zip = b.addSystemCommand(&.{ "python3", "tools/web-dist.py", b.getInstallPath(dist_dir, ""), b.install_path });
        installWeb(b, &zip.step, dist_dir, wasm, stamped_index, b.path("gallery/songs.json"), &clean.step);
        dist_step.dependOn(&zip.step);
        // THE LOCAL GALLERY (s145): `zig build wasm-local` — the same page a
        // third time, into zig-out/web-local/, with local/ (git-ignored: the
        // songs that play on THIS machine and never ship — no licence deed,
        // talk material; local/README.md) installed beside the gallery as
        // songs/local/ and the two song lists merged by tools/web-local.py
        // (local/songs.json is `node tools/gallery-manifest.mjs --local`'s;
        // absent, the page is the public one). Its own directory, so a local
        // build never lands in the served zig-out/web, and never in the dist.
        const local_dir: std.Build.InstallDir = .{ .custom = "web-local" };
        const local_step = b.step("wasm-local", "The web player + the gallery + local/ (the songs that never ship) into zig-out/web-local");
        const merge = b.addSystemCommand(&.{ "python3", "tools/web-local.py" });
        merge.addFileArg(b.path("gallery/songs.json"));
        merge.addArg("local/songs.json");
        const merged = merge.addOutputFileArg("songs.json");
        merge.has_side_effects = true; // local/songs.json is not a declared input
        installWeb(b, local_step, local_dir, wasm, stamped_index, merged, null);
        local_step.dependOn(&b.addInstallDirectory(.{ .source_dir = b.path("local"), .install_dir = local_dir, .install_subdir = "songs/local", .exclude_extensions = &.{ ".json", ".md", ".DS_Store" } }).step);
        const serve_local = b.addSystemCommand(&.{ "python3", "-m", "http.server", "-b", "127.0.0.1", "-d", b.getInstallPath(local_dir, ""), "8001" });
        serve_local.step.dependOn(local_step);
        b.step("serve-local", "Serve zig-out/web-local on http://localhost:8001 (builds wasm-local first)").dependOn(&serve_local.step);
        // `zig build serve`: the page on http://127.0.0.1:8000 (a page with a
        // worklet and a .wasm needs http, not file://). Loopback ONLY: bound to
        // every interface, macOS asks for "local network access" (s136).
        const serve = b.addSystemCommand(&.{ "python3", "-m", "http.server", "-b", "127.0.0.1", "-d", b.getInstallPath(web, ""), "8000" });
        serve.step.dependOn(wasm_step);
        b.step("serve", "Serve zig-out/web on http://localhost:8000 (builds the web player first)").dependOn(&serve.step);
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
