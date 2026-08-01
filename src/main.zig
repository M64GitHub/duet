//! sid-movy — Impulse Tracker × SID terminal tracker.
//!
//! Usage:
//!   sid-movy song.it              interactive (kitty-class terminal)
//!   sid-movy --dump song.it       module info -> stdout
//!   sid-movy --dump-pat N song.it pattern N as text -> stdout
//!   sid-movy --dump-screen [song.it]   headless: text layer -> stdout
//!   sid-movy --shot N out.png     headless: pixel/glow layer -> PNG
//!   sid-movy --audio-test         init audio device, report callback stats
//!
//! M1: full .it loader + dump verification modes; pattern view shows real
//! data. Playback lands in M2 (see docs/DESIGN.md).

const std = @import("std");
const movy = @import("movy");
const audio = @import("audio/device.zig");
const hud = @import("ui/hud.zig");
const insview = @import("ui/insview.zig");
const canvas_mod = @import("ui/canvas.zig");
const itl = @import("it/loader.zig");
const itf = @import("it/format.zig");
const itd = @import("it/dump.zig");
const pl = @import("player/player.zig");
const wav = @import("audio/wav.zig");
const sid_eng = @import("sid/engine.zig");
const sid_test = @import("sid/testplayer.zig");
const swinst = @import("sid/swinst.zig");
const swrig = @import("sid/swrig.zig");

const MIN_COLS: usize = 80;
const MIN_ROWS: usize = 24;
const MAX_COLS: usize = 200;
const FRAME_NS: i128 = 16_666_667; // ~60 fps
const SAMPLE_RATE: u32 = 48_000;

/// zig `defer`s don't run on @panic — without this a crash strands the user
/// in a raw-mode alt-screen with a hidden cursor and kitty flags pushed.
var term_active = false;

pub const panic = std.debug.FullPanic(panicRestore);

fn panicRestore(msg: []const u8, first_trace_addr: ?usize) noreturn {
    if (term_active) {
        term_active = false;
        movy.input.disableKittyKeyboard();
        movy.terminal.endAlternateScreen();
        movy.terminal.endRawMode();
        movy.terminal.cursorOn();
    }
    std.debug.defaultPanic(msg, first_trace_addr);
}

const Mode = union(enum) {
    run,
    shot: struct { frames: u32, path: [:0]const u8 },
    dump_screen,
    audio_test,
    dump,
    dump_pat: usize,
    render,
    sid_test: ?[]const u8, // optional wav path; null = live playback
    swi_test: ?[]const u8, // optional wav path; null = live playback
    swi_dump,
};

/// SID-Wizard instruments loaded for this session (immutable after load;
/// shared read-only between the UI and the audio-thread jam).
const SwiPool = struct {
    insts: []swinst.SwInstrument = &.{},
    names: [][]const u8 = &.{}, // heap-duped basenames, parallel to insts

    fn deinit(self: *SwiPool, allocator: std.mem.Allocator) void {
        for (self.names) |n| allocator.free(n);
        if (self.names.len > 0) allocator.free(self.names);
        if (self.insts.len > 0) allocator.free(self.insts);
    }
};

/// Load .swi files (explicit paths + optional directory), sorted by name
/// within the directory. Parse failures warn and skip.
fn loadSwiPool(
    allocator: std.mem.Allocator,
    files: []const []const u8,
    dir_path: ?[]const u8,
) !SwiPool {
    var insts: std.ArrayList(swinst.SwInstrument) = .{};
    errdefer insts.deinit(allocator);
    var names: std.ArrayList([]const u8) = .{};
    errdefer names.deinit(allocator);

    for (files) |p| try loadSwiFile(allocator, &insts, &names, std.fs.cwd(), p);

    if (dir_path) |dp| {
        var dir = std.fs.cwd().openDir(dp, .{ .iterate = true }) catch |err| {
            std.debug.print("cannot open --swi-dir {s}: {}\n", .{ dp, err });
            std.process.exit(1);
        };
        defer dir.close();
        var entries: std.ArrayList([]const u8) = .{};
        defer {
            for (entries.items) |e| allocator.free(e);
            entries.deinit(allocator);
        }
        var iter = dir.iterate();
        while (try iter.next()) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".swi")) continue;
            try entries.append(allocator, try allocator.dupe(u8, e.name));
        }
        std.mem.sort([]const u8, entries.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        for (entries.items) |name| try loadSwiFile(allocator, &insts, &names, dir, name);
    }

    return .{
        .insts = try insts.toOwnedSlice(allocator),
        .names = try names.toOwnedSlice(allocator),
    };
}

fn loadSwiFile(
    allocator: std.mem.Allocator,
    insts: *std.ArrayList(swinst.SwInstrument),
    names: *std.ArrayList([]const u8),
    dir: std.fs.Dir,
    path: []const u8,
) !void {
    const bytes = dir.readFileAlloc(allocator, path, 4096) catch |err| {
        std.debug.print("swi: cannot read {s}: {} (skipped)\n", .{ path, err });
        return;
    };
    defer allocator.free(bytes);
    const inst = swinst.parseSwiFile(bytes) catch |err| {
        std.debug.print("swi: cannot parse {s}: {} (skipped)\n", .{ path, err });
        return;
    };
    try insts.append(allocator, inst);
    try names.append(allocator, try allocator.dupe(u8, std.fs.path.basename(path)));
}

pub fn main() !void {
    var gpa: std.heap.GeneralPurposeAllocator(.{}) = .{};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    var mode: Mode = .run;
    var module_path: ?[]const u8 = null;
    var render_path: ?[]const u8 = null;
    var render_seconds: u32 = 600;
    var swi_dir: ?[]const u8 = null;
    var start_page: hud.Page = .pattern;
    var swi_files: std.ArrayList([]const u8) = .{};
    defer swi_files.deinit(allocator);

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--render")) {
            if (i + 1 >= args.len) return usageError("--render <out.wav>");
            render_path = args[i + 1];
            mode = .render;
            i += 1;
        } else if (std.mem.eql(u8, a, "--seconds")) {
            if (i + 1 >= args.len) return usageError("--seconds <n>");
            render_seconds = try std.fmt.parseInt(u32, args[i + 1], 10);
            i += 1;
        } else if (std.mem.eql(u8, a, "--shot")) {
            if (i + 2 >= args.len) return usageError("--shot <frames> <out.png>");
            mode = .{ .shot = .{
                .frames = try std.fmt.parseInt(u32, args[i + 1], 10),
                .path = args[i + 2],
            } };
            i += 2;
        } else if (std.mem.eql(u8, a, "--dump-pat")) {
            if (i + 1 >= args.len) return usageError("--dump-pat <pattern#> <song.it>");
            mode = .{ .dump_pat = try std.fmt.parseInt(usize, args[i + 1], 10) };
            i += 1;
        } else if (std.mem.eql(u8, a, "--dump")) {
            mode = .dump;
        } else if (std.mem.eql(u8, a, "--dump-screen")) {
            mode = .dump_screen;
        } else if (std.mem.eql(u8, a, "--audio-test")) {
            mode = .audio_test;
        } else if (std.mem.eql(u8, a, "--sid-test")) {
            // optional out.wav follows
            if (i + 1 < args.len and args[i + 1].len > 0 and args[i + 1][0] != '-') {
                mode = .{ .sid_test = args[i + 1] };
                i += 1;
            } else {
                mode = .{ .sid_test = null };
            }
        } else if (std.mem.eql(u8, a, "--swi-test")) {
            if (i + 1 < args.len and args[i + 1].len > 0 and args[i + 1][0] != '-' and
                !std.mem.endsWith(u8, args[i + 1], ".swi"))
            {
                mode = .{ .swi_test = args[i + 1] };
                i += 1;
            } else {
                mode = .{ .swi_test = null };
            }
        } else if (std.mem.eql(u8, a, "--swi-dump")) {
            mode = .swi_dump;
        } else if (std.mem.eql(u8, a, "--swi-dir")) {
            if (i + 1 >= args.len) return usageError("--swi-dir <path>");
            swi_dir = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, a, "--page")) {
            if (i + 1 >= args.len) return usageError("--page <pattern|ins>");
            start_page = if (std.mem.eql(u8, args[i + 1], "ins"))
                .instruments
            else
                .pattern;
            i += 1;
        } else if (a.len > 0 and a[0] == '-') {
            return usageError(a);
        } else if (std.mem.endsWith(u8, a, ".swi")) {
            try swi_files.append(allocator, a);
        } else {
            module_path = a;
        }
    }

    var swi_pool = try loadSwiPool(allocator, swi_files.items, swi_dir);
    defer swi_pool.deinit(allocator);

    // load the module (when given) before any terminal state exists
    var module: ?*itf.Module = null;
    defer if (module) |m| m.deinit();
    if (module_path) |p| {
        const bytes = std.fs.cwd().readFileAlloc(allocator, p, 256 << 20) catch |err| {
            std.debug.print("cannot read {s}: {}\n", .{ p, err });
            std.process.exit(1);
        };
        defer allocator.free(bytes);
        module = itl.load(allocator, bytes) catch |err| {
            std.debug.print("failed to load {s}: {}\n", .{ p, err });
            std.process.exit(1);
        };
    }

    switch (mode) {
        .shot => |s| try runShot(allocator, s.frames, s.path),
        .audio_test => try runAudioTest(),
        .dump => {
            const m = module orelse return usageError("--dump needs a module file");
            const text = try itd.infoText(allocator, m);
            defer allocator.free(text);
            try std.fs.File.stdout().writeAll(text);
        },
        .dump_pat => |idx| {
            const m = module orelse return usageError("--dump-pat needs a module file");
            const text = try itd.patternText(allocator, m, idx);
            defer allocator.free(text);
            try std.fs.File.stdout().writeAll(text);
        },
        .swi_dump => {
            if (swi_pool.insts.len == 0)
                return usageError("--swi-dump needs .swi files (args or --swi-dir)");
            for (swi_pool.insts, 0..) |*inst, idx| {
                const fname = if (idx < swi_pool.names.len) swi_pool.names[idx] else "";
                try dumpSwi(inst, fname);
            }
        },
        .dump_screen => try runDumpScreen(allocator, module, module_path, &swi_pool, start_page),
        .sid_test => |maybe_wav| try runSidTest(allocator, maybe_wav),
        .swi_test => |maybe_wav| try runSwiTest(allocator, maybe_wav, &swi_pool),
        .render => {
            const m = module orelse return usageError("--render needs a module file");
            try runRender(allocator, m, render_path.?, render_seconds);
        },
        .run => try runTerminal(allocator, module, module_path, &swi_pool, start_page),
    }
}

// -------------------------------------------------------------- renderer

fn runRender(
    allocator: std.mem.Allocator,
    m: *itf.Module,
    path: []const u8,
    max_seconds: u32,
) !void {
    const p = try allocator.create(pl.Player);
    defer allocator.destroy(p);
    p.* = pl.Player.init(m, SAMPLE_RATE);
    p.loop_song = false;
    p.playing.store(true, .release);

    const chunk_frames = 4096;
    var buf: [chunk_frames * 2]f32 = undefined;
    var out: std.ArrayList(f32) = .{};
    defer out.deinit(allocator);

    const max_frames: u64 = @as(u64, max_seconds) * SAMPLE_RATE;
    var total: u64 = 0;
    var peak: f32 = 0;
    while (!p.ended and total < max_frames) {
        @memset(buf[0..], 0);
        p.render(buf[0..]);
        try out.appendSlice(allocator, buf[0..]);
        for (buf) |s| peak = @max(peak, @abs(s));
        total += chunk_frames;
    }
    try wav.writeStereo16(path, SAMPLE_RATE, out.items);
    const secs = @as(f64, @floatFromInt(total)) / @as(f64, SAMPLE_RATE);
    std.debug.print("rendered {d:.2}s  peak {d:.3}  -> {s}\n", .{ secs, peak, path });
}

fn usageError(what: []const u8) void {
    std.debug.print(
        "sid-movy: bad/missing argument: {s}\n" ++
            "usage: sid-movy [song.it] [--dump | --dump-pat N | --dump-screen | " ++
            "--shot N out.png | --audio-test]\n",
        .{what},
    );
}

// ------------------------------------------------------------- headless

fn runShot(allocator: std.mem.Allocator, frames: u32, path: [:0]const u8) !void {
    const frame = try movy.Frame.init(allocator, 120, 80);
    defer frame.deinit();

    var st = hud.State{};
    st.used_chans = 8;

    var i: u32 = 0;
    while (i < frames) : (i += 1) {
        st.frame_no = i;
        st.cursor_row = (i / 8) % st.n_rows; // scripted cursor: shows the glow trail
        frame.beginFrame();
        hud.drawPixels(frame, &st);
        frame.composite();
    }
    try frame.savePng(allocator, path.ptr, 6);
    std.debug.print("saved {s}\n", .{path});
}

fn runDumpScreen(
    allocator: std.mem.Allocator,
    module: ?*itf.Module,
    module_path: ?[]const u8,
    swi_pool: *const SwiPool,
    page: hud.Page,
) !void {
    var canvas = try canvas_mod.TextCanvas.init(allocator, 120, 40);
    defer canvas.deinit();

    var st = hud.State{ .module = module, .module_path = module_path };
    st.used_chans = if (module) |m| m.usedChannels() else 8;
    st.cursor_row = 4;
    st.cursor_chan = 1;
    st.page = page;
    st.sid_pool = swi_pool.insts;
    st.sid_files = swi_pool.names;
    st.ins_sel = st.itInsCount(); // land on the first SID instrument
    if (st.ins_sel >= st.insCount()) st.ins_sel = 0;
    syncPattern(&st);

    switch (st.page) {
        .pattern => hud.drawText(&canvas, &st),
        .instruments => insview.drawText(&canvas, &st),
    }
    const text = try canvas.dumpAlloc(allocator);
    defer allocator.free(text);
    try std.fs.File.stdout().writeAll(text);
}

/// Text dump of a parsed SID-Wizard instrument (headless verification —
/// compare against SID-Wizard's own instrument editor display).
fn dumpSwi(inst: *const swinst.SwInstrument, fname: []const u8) !void {
    var bw = std.fs.File.stdout().writer(&.{});
    const w = &bw.interface;
    const ct = inst.ctrl();
    try w.print("=== {s}  ({s}, {d} bytes)\n", .{ inst.nameTrim(), fname, inst.size });
    try w.print(
        "ADSR {X:0>2}/{X:0>2}  HR {X:0>2}/{X:0>2} timer {d}{s}  vib amp {d} rate {d} delay ${X:0>2} type {d}\n",
        .{
            inst.byte(swinst.OFF_AD),    inst.byte(swinst.OFF_SR),
            inst.byte(swinst.OFF_HR_AD), inst.byte(swinst.OFF_HR_SR),
            ct.hr_timer,                 if (ct.staccato == 1) " STACCATO" else "",
            inst.vibAmplitude(),         inst.vibRate(),
            inst.byte(swinst.OFF_VIB_DELAY), ct.vib_type,
        },
    );
    try w.print(
        "arpspeed {d} (pw-multi {} flt-multi {})  chord {d}  octave {d}  frame1-wf ${X:0>2} ({s})  " ++
            "reset pw {} flt {}  gateoff wf ${X:0>2} pw ${X:0>2} flt ${X:0>2}\n",
        .{
            inst.arpSpeed(),           inst.pwMultispeed(),
            inst.fltMultispeed(),      inst.byte(swinst.OFF_DEF_CHORD),
            inst.octaveShift(),        inst.byte(swinst.OFF_FRAME1_WF),
            if (ct.frame1_wf == 1) "on" else "off",
            ct.pw_no_reset == 0,       ct.flt_no_reset == 0,
            inst.byte(swinst.OFF_GATEOFF_WF),
            inst.byte(swinst.OFF_GATEOFF_PW),
            inst.byte(swinst.OFF_GATEOFF_FLT),
        },
    );
    const tables = [3]struct { name: []const u8, rows: []const swinst.SwInstrument.Row }{
        .{ .name = "WF-ARP-DET", .rows = inst.wfTable() },
        .{ .name = "PULSE", .rows = inst.pwTable() },
        .{ .name = "FILTER", .rows = inst.fltTable() },
    };
    for (tables) |t| {
        try w.print("{s}:", .{t.name});
        for (t.rows, 0..) |r, i| {
            try w.print("  {X:0>2}:[{X:0>2} {X:0>2} {X:0>2}]", .{ i, r[0], r[1], r[2] });
        }
        try w.print("\n", .{});
    }
    try w.print("\n", .{});
    try w.flush();
}

/// M6a verification: play SID-Wizard instruments through the SW voice
/// runtime + reSID. Two notes per instrument (script in swrig.zig).
/// With a wav path: headless render + per-instrument peak report.
fn runSwiTest(
    allocator: std.mem.Allocator,
    maybe_wav: ?[]const u8,
    swi_pool: *const SwiPool,
) !void {
    if (swi_pool.insts.len == 0)
        return usageError("--swi-test needs .swi files (args or --swi-dir)");

    const engine = try allocator.create(sid_eng.SidEngine);
    defer allocator.destroy(engine);
    engine.* = sid_eng.SidEngine.init(SAMPLE_RATE);
    defer engine.deinit();
    _ = try engine.addSid(.mos6581, .interpolate);
    engine.setLane(0, 50.0);

    const sp = try allocator.create(swrig.ScriptPlayer);
    defer allocator.destroy(sp);
    sp.* = .{ .jam = .{ .pool = swi_pool.insts } };
    engine.frame_ctx = sp;
    engine.frame_fn = swrig.ScriptPlayer.frameFn;
    engine.enabled.store(true, .release);

    const total_frames: u64 =
        @as(u64, sp.totalFrames()) * SAMPLE_RATE / 50;

    if (maybe_wav) |path| {
        var out: std.ArrayList(f32) = .{};
        defer out.deinit(allocator);
        var buf: [4096 * 2]f32 = undefined;
        const spi: u64 = @as(u64, sp.frames_per_inst) * SAMPLE_RATE / 50; // samples/inst
        var peaks = try allocator.alloc(f32, swi_pool.insts.len);
        defer allocator.free(peaks);
        @memset(peaks, 0);
        var total: u64 = 0;
        while (total < total_frames) {
            // explicit usize: @min with a comptime bound range-narrows the
            // result type and n*2 would wrap (the CLAUDE.md wav.zig gotcha)
            const n: usize = @intCast(@min(buf.len / 2, total_frames - total));
            @memset(buf[0 .. n * 2], 0);
            engine.render(buf[0 .. n * 2]);
            try out.appendSlice(allocator, buf[0 .. n * 2]);
            for (buf[0 .. n * 2], 0..) |s, si| {
                const idx = @min((total + si / 2) / spi, peaks.len - 1);
                peaks[idx] = @max(peaks[idx], @abs(s));
            }
            total += n;
        }
        try wav.writeStereo16(path, SAMPLE_RATE, out.items);
        var global_peak: f32 = 0;
        for (swi_pool.insts, peaks, 0..) |*inst, p, idx| {
            const fname = if (idx < swi_pool.names.len) swi_pool.names[idx] else "";
            std.debug.print("  S{d:0>2} {s: <8} peak {d:.3}  {s}{s}\n", .{
                idx + 1,                  inst.nameTrim(),
                p,                        fname,
                if (p < 0.01) "  (SILENT?)" else "",
            });
            global_peak = @max(global_peak, p);
        }
        const secs = @as(f64, @floatFromInt(total)) / @as(f64, SAMPLE_RATE);
        std.debug.print("swi-test: rendered {d:.1}s, {d} instruments -> {s}\n", .{
            secs, swi_pool.insts.len, path,
        });
        if (global_peak < 0.01) return error.SwiSilent;
    } else {
        audio.active_sid = engine;
        defer audio.active_sid = null;
        try audio.start(SAMPLE_RATE);
        defer audio.stop();
        const secs = sp.totalFrames() / 50;
        std.debug.print("swi-test: playing {d} instruments (~{d}s)...\n", .{
            swi_pool.insts.len, secs,
        });
        std.Thread.sleep(@as(u64, secs + 1) * std.time.ns_per_s);
    }
}

/// M5 smoke test: reSID + the multispeed frame lanes (50/100/200 Hz),
/// driven by the hardcoded register test player. With a wav path it runs
/// headless; without, it plays 6 seconds on the audio device.
fn runSidTest(allocator: std.mem.Allocator, maybe_wav: ?[]const u8) !void {
    const engine = try allocator.create(sid_eng.SidEngine);
    defer allocator.destroy(engine);
    engine.* = sid_eng.SidEngine.init(SAMPLE_RATE);
    defer engine.deinit();
    _ = try engine.addSid(.mos6581, .interpolate);
    engine.setLane(0, 50.0);
    engine.setLane(1, 100.0);
    engine.setLane(2, 200.0);

    const tp = try allocator.create(sid_test.TestPlayer);
    defer allocator.destroy(tp);
    tp.* = .{};
    engine.frame_ctx = tp;
    engine.frame_fn = sid_test.TestPlayer.frameFn;
    engine.enabled.store(true, .release);

    if (maybe_wav) |path| {
        const seconds = 6;
        var out: std.ArrayList(f32) = .{};
        defer out.deinit(allocator);
        var buf: [4096 * 2]f32 = undefined;
        var total: u64 = 0;
        var peak: f32 = 0;
        while (total < seconds * SAMPLE_RATE) {
            @memset(buf[0..], 0);
            engine.render(buf[0..]);
            try out.appendSlice(allocator, buf[0..]);
            for (buf) |s| peak = @max(peak, @abs(s));
            total += 4096;
        }
        try wav.writeStereo16(path, SAMPLE_RATE, out.items);
        std.debug.print(
            "sid-test: rendered {d}s  peak {d:.3}  frames 1x={d} 2x={d} 4x={d}  -> {s}\n",
            .{ seconds, peak, tp.f50, tp.f100, tp.f200, path },
        );
        if (peak < 0.01) return error.SidSilent;
    } else {
        audio.active_sid = engine;
        defer audio.active_sid = null;
        try audio.start(SAMPLE_RATE);
        defer audio.stop();
        std.debug.print("sid-test: playing 6s — bass @50Hz, pw+hats @100Hz, arp @200Hz...\n", .{});
        std.Thread.sleep(6 * std.time.ns_per_s);
        std.debug.print("sid-test: done ({d}/{d}/{d} lane frames)\n", .{ tp.f50, tp.f100, tp.f200 });
    }
}

fn runAudioTest() !void {
    std.debug.print("audio: starting device ({d} Hz, 2ch, f32)...\n", .{SAMPLE_RATE});
    try audio.start(SAMPLE_RATE);
    std.Thread.sleep(400 * std.time.ns_per_ms);
    const cbs = audio.state.callbacks.load(.monotonic);
    const frames = audio.state.frames.load(.monotonic);
    const rate = audio.actualRate();
    audio.stop();
    std.debug.print("audio: {d} callbacks, {d} frames @ {d} Hz (~{d} ms of audio)\n", .{
        cbs,
        frames,
        rate,
        if (rate > 0) frames * 1000 / rate else 0,
    });
    if (cbs == 0) return error.NoAudioCallbacks;
    std.debug.print("audio: OK\n", .{});
}

// ------------------------------------------------------------ interactive

/// Keep rows/pattern-count in sync with the loaded module; clamp the cursor.
fn syncPattern(st: *hud.State) void {
    if (st.module) |m| {
        st.n_patterns = @max(m.patterns.len, 1);
        if (st.pattern_idx >= st.n_patterns) st.pattern_idx = 0;
        st.n_rows = if (m.patterns.len > 0) m.patterns[st.pattern_idx].rows else 64;
    }
    if (st.cursor_row >= st.n_rows) st.cursor_row = st.n_rows - 1;
}

fn togglePlay(player_inst: ?*pl.Player) void {
    const p = player_inst orelse return;
    if (p.playing.load(.acquire)) {
        p.playing.store(false, .release);
    } else {
        if (p.ended_atomic.load(.acquire))
            p.reset_request.store(true, .release);
        p.playing.store(true, .release);
    }
}

fn handlePatternKey(
    st: *hud.State,
    k: anytype,
    quit: *bool,
    player_inst: ?*pl.Player,
    rig: *swrig.SidRig,
    engine: *sid_eng.SidEngine,
    sid_ok: bool,
) void {
    switch (k.type) {
        .Up => st.cursor_row = if (st.cursor_row > 0) st.cursor_row - 1 else 0,
        .Down => {
            if (st.cursor_row + 1 < st.n_rows) st.cursor_row += 1;
        },
        .Left => st.cursor_chan = if (st.cursor_chan > 0) st.cursor_chan - 1 else 0,
        .Right => {
            if (st.cursor_chan + 1 < st.used_chans) st.cursor_chan += 1;
        },
        .PageUp => st.cursor_row = if (st.cursor_row >= 16) st.cursor_row - 16 else 0,
        .PageDown => st.cursor_row = @min(st.cursor_row + 16, st.n_rows - 1),
        .Home => st.cursor_row = 0,
        .End => st.cursor_row = st.n_rows - 1,
        .Char => if (k.sequence.len > 0) switch (k.sequence[0]) {
            'q', 'Q' => quit.* = true,
            't', 'T' => {
                st.tone_on = !st.tone_on;
                audio.setTone(st.tone_on);
            },
            'x', 'X' => if (sid_ok) {
                st.sid_on = !st.sid_on;
                if (st.sid_on) {
                    rig.test_player = .{}; // restart the test tune
                    engine.resetAll(); // safe: engine was disabled
                    rig.setMode(.sid_test);
                    engine.enabled.store(true, .release);
                } else {
                    rig.setMode(.off);
                    engine.enabled.store(false, .release);
                }
            },
            ' ' => togglePlay(player_inst),
            's', 'S' => if (player_inst) |p| {
                p.playing.store(false, .release);
                p.reset_request.store(true, .release);
            },
            'f', 'F' => st.follow = !st.follow,
            // kitty reports base codepoints, so accept both
            '+', '=' => {
                st.pattern_idx = (st.pattern_idx + 1) % st.n_patterns;
                st.follow = false;
                syncPattern(st);
            },
            '-', '_' => {
                st.pattern_idx =
                    (st.pattern_idx + st.n_patterns - 1) % st.n_patterns;
                st.follow = false;
                syncPattern(st);
            },
            else => {},
        },
        else => {},
    }
}

fn handleInsKey(
    st: *hud.State,
    k: anytype,
    player_inst: ?*pl.Player,
    rig: *swrig.SidRig,
    kitty: bool,
    jam_hold: *[96]u64,
) void {
    const total = st.insCount();
    switch (k.type) {
        .Up => st.ins_sel = if (st.ins_sel > 0) st.ins_sel - 1 else 0,
        .Down => {
            if (total > 0 and st.ins_sel + 1 < total) st.ins_sel += 1;
        },
        .PageUp => st.ins_sel = if (st.ins_sel >= 16) st.ins_sel - 16 else 0,
        .PageDown => {
            if (total > 0) st.ins_sel = @min(st.ins_sel + 16, total - 1);
        },
        .Home => st.ins_sel = 0,
        .End => {
            if (total > 0) st.ins_sel = total - 1;
        },
        .Enter => {
            rig.jam.pushAllOff();
            @memset(jam_hold, 0);
        },
        .Char => if (k.sequence.len > 0) {
            const ch = k.sequence[0];
            switch (ch) {
                '[', '{' => st.jam_octave = if (st.jam_octave > 0) st.jam_octave - 1 else 0,
                ']', '}' => st.jam_octave = @min(st.jam_octave + 1, 7),
                ' ' => togglePlay(player_inst),
                else => {
                    // jam keys: trigger on Press only (Repeat = held note)
                    if (k.event != .Press) return;
                    if (!st.jam_ready) return;
                    if (st.ins_sel < st.itInsCount()) return; // IT selected: no SID jam
                    const pool_idx = st.ins_sel - st.itInsCount();
                    if (jamSemitone(std.ascii.toLower(ch))) |semi| {
                        const note = jamNoteVal(st.jam_octave, semi);
                        rig.jam.pushNoteOn(note, pool_idx);
                        if (!kitty) jam_hold[note] = st.frame_no + 20;
                    }
                },
            }
        },
        else => {},
    }
}

/// Tracker-piano mapping: two QWERTY rows -> semitones above the base
/// octave (z-row = base, q-row = base+1, i/9/o/0/p spill into +2).
fn jamSemitone(ch: u8) ?u8 {
    return switch (ch) {
        'z' => 0, 's' => 1, 'x' => 2, 'd' => 3, 'c' => 4, 'v' => 5,
        'g' => 6, 'b' => 7, 'h' => 8, 'n' => 9, 'j' => 10, 'm' => 11,
        'q' => 12, '2' => 13, 'w' => 14, '3' => 15, 'e' => 16, 'r' => 17,
        '5' => 18, 't' => 19, '6' => 20, 'y' => 21, '7' => 22, 'u' => 23,
        'i' => 24, '9' => 25, 'o' => 26, '0' => 27, 'p' => 28,
        else => null,
    };
}

/// SW note value (1 = C-1) for a jam key at the given base octave.
fn jamNoteVal(octave: u8, semi: u8) u8 {
    const n: u16 = @as(u16, octave) * 12 + semi + 1;
    return @intCast(@min(n, 0x5F));
}

fn runTerminal(
    allocator: std.mem.Allocator,
    module: ?*itf.Module,
    module_path: ?[]const u8,
    swi_pool: *const SwiPool,
    start_page: hud.Page,
) !void {
    const term = try movy.terminal.getSize();
    if (term.width < MIN_COLS or term.height < MIN_ROWS) {
        std.debug.print(
            "sid-movy needs at least {d}x{d} cells (yours is {d}x{d}).\n",
            .{ MIN_COLS, MIN_ROWS, term.width, term.height },
        );
        return;
    }
    const cols: usize = @min(term.width, MAX_COLS);
    const rows: usize = term.height;

    try movy.terminal.beginRawMode();
    defer movy.terminal.endRawMode();
    try movy.terminal.beginAlternateScreen();
    defer movy.terminal.endAlternateScreen();
    term_active = true;
    defer term_active = false;

    // movy's raw mode enables all-motion mouse reporting; we don't want the flood
    _ = std.posix.write(std.posix.STDOUT_FILENO, "\x1b[?1003l\x1b[?1006l\x1b[?1000l") catch 0;

    // kitty keyboard protocol (real press/repeat/release) — inside alt screen
    const kitty = movy.input.detectKittyKeyboard(200);
    if (kitty) movy.input.enableKittyKeyboard();
    defer if (kitty) movy.input.disableKittyKeyboard();

    var screen = try movy.Screen.init(allocator, cols, rows);
    defer screen.deinit(allocator);
    screen.setScreenMode(movy.Screen.Mode.bgcolor);
    screen.bg_color = .{ .r = 0, .g = 0, .b = 0 };
    screen.setXY(@intCast((term.width - cols) / 2), 0);

    const frame = try movy.Frame.init(allocator, @intCast(cols), @intCast(rows * 2));
    defer frame.deinit();

    var dout = try movy.DiffOutput.init(allocator, &screen, .threaded);
    defer dout.deinit();

    var canvas = try canvas_mod.TextCanvas.init(allocator, cols, rows);
    defer canvas.deinit();

    // the player lives on the audio thread once the device starts; it must
    // exist (and be registered) before audio.start(), and outlive audio.stop()
    var player_inst: ?*pl.Player = null;
    defer if (player_inst) |p| allocator.destroy(p);
    defer audio.active_player = null;
    if (module) |m| {
        const p = try allocator.create(pl.Player);
        p.* = pl.Player.init(m, SAMPLE_RATE);
        p.loop_song = true;
        player_inst = p;
        audio.active_player = p;
    }

    // SID rig: one 6581 + the 1x/2x/4x lanes. One dispatcher FrameFn for
    // both the M5 register test player (X key) and SW instrument jam
    // (instrument page) — switched by an atomic, so the audio thread
    // never sees a torn fn pointer.
    const engine = try allocator.create(sid_eng.SidEngine);
    defer allocator.destroy(engine);
    engine.* = sid_eng.SidEngine.init(SAMPLE_RATE);
    defer engine.deinit();
    var sid_ok = true;
    _ = engine.addSid(.mos6581, .interpolate) catch {
        sid_ok = false;
    };
    const rig = try allocator.create(swrig.SidRig);
    defer allocator.destroy(rig);
    rig.* = .{};
    rig.jam.pool = swi_pool.insts;
    if (sid_ok) {
        engine.setLane(0, 50.0);
        engine.setLane(1, 100.0);
        engine.setLane(2, 200.0);
        engine.frame_ctx = rig;
        engine.frame_fn = swrig.SidRig.frameFn;
        audio.active_sid = engine;
    }
    defer audio.active_sid = null;

    // audio: keep running for the whole session; UI talks to it via atomics only
    var audio_ok = true;
    audio.start(SAMPLE_RATE) catch {
        audio_ok = false;
    };
    defer if (audio_ok) audio.stop();

    var st = hud.State{
        .module = module,
        .module_path = module_path,
        .kitty = kitty,
        .audio_rate = if (audio_ok) audio.actualRate() else 0,
        .sid_pool = swi_pool.insts,
        .sid_files = swi_pool.names,
    };
    st.used_chans = if (module) |m| m.usedChannels() else 8;
    st.jam_ready = sid_ok and swi_pool.insts.len > 0;
    st.ins_sel = st.itInsCount(); // land on the first SID instrument
    if (st.ins_sel >= st.insCount()) st.ins_sel = 0;
    syncPattern(&st);

    // start playing right away when a module was given
    if (player_inst) |p| p.playing.store(true, .release);

    // page transitions own the SID mode: jam on the instrument page,
    // test-player (X) or silence on the pattern page
    const PageCtl = struct {
        fn enterInstruments(s: *hud.State, r: *swrig.SidRig, e: *sid_eng.SidEngine, ok: bool) void {
            s.page = .instruments;
            if (ok) {
                r.jam.reset_request.store(true, .release);
                r.setMode(.jam);
                e.enabled.store(true, .release);
            }
        }
        fn leaveInstruments(s: *hud.State, r: *swrig.SidRig, e: *sid_eng.SidEngine, ok: bool) void {
            s.page = .pattern;
            if (ok) {
                r.jam.pushAllOff();
                if (s.sid_on) {
                    r.setMode(.sid_test);
                } else {
                    r.setMode(.off);
                    e.enabled.store(false, .release);
                }
            }
        }
    };
    if (start_page == .instruments)
        PageCtl.enterInstruments(&st, rig, engine, sid_ok);

    // non-kitty terminals never send key releases: auto gate-off deadlines
    // per SW note value (frame numbers; 0 = inactive, ~1/3 s hold)
    var jam_hold: [96]u64 = @splat(0);

    var next_deadline: i128 = std.time.nanoTimestamp();
    var quit = false;
    while (!quit) {
        next_deadline += FRAME_NS;

        // ---- input: drain everything pending (non-blocking)
        while (try movy.input.get()) |ev| {
            switch (ev) {
                .key => |k| {
                    if (k.event == .Release) {
                        // jam gate-off on key release (kitty protocol)
                        if (st.page == .instruments and k.type == .Char and k.sequence.len > 0) {
                            if (jamSemitone(std.ascii.toLower(k.sequence[0]))) |semi|
                                rig.jam.pushNoteOff(jamNoteVal(st.jam_octave, semi));
                        }
                        continue;
                    }
                    // global keys (any page)
                    switch (k.type) {
                        .Escape, .CtrlC => {
                            quit = true;
                            continue;
                        },
                        .Tab => {
                            if (k.event != .Press) continue;
                            if (st.page == .pattern) {
                                PageCtl.enterInstruments(&st, rig, engine, sid_ok);
                            } else {
                                PageCtl.leaveInstruments(&st, rig, engine, sid_ok);
                            }
                            continue;
                        },
                        else => {},
                    }
                    switch (st.page) {
                        .pattern => handlePatternKey(&st, k, &quit, player_inst, rig, engine, sid_ok),
                        .instruments => handleInsKey(&st, k, player_inst, rig, kitty, &jam_hold),
                    }
                },
                .mouse => {},
            }
        }

        // non-kitty: expire held jam notes
        if (!kitty and st.page == .instruments) {
            for (&jam_hold, 0..) |*dl, note| {
                if (dl.* != 0 and st.frame_no >= dl.*) {
                    rig.jam.pushNoteOff(@intCast(note));
                    dl.* = 0;
                }
            }
        }

        // mirror the player's position for the playhead display
        if (player_inst) |p| {
            const snap = p.snapshot.load(.acquire);
            st.play_order = @intCast((snap >> 32) & 0xFFFF);
            st.play_pattern = @intCast((snap >> 16) & 0xFFFF);
            st.play_row = @intCast(snap & 0xFFFF);
            st.playing = p.playing.load(.acquire);
            if (st.playing and st.follow and st.play_pattern < st.n_patterns and
                st.pattern_idx != st.play_pattern)
            {
                st.pattern_idx = st.play_pattern;
                syncPattern(&st);
            }
        }

        // keep the cursor's channel inside the scrolled window
        const cap = hud.channelsThatFit(cols);
        if (st.cursor_chan >= st.used_chans) st.cursor_chan = st.used_chans - 1;
        if (st.cursor_chan < st.chan_scroll) st.chan_scroll = st.cursor_chan;
        if (st.cursor_chan >= st.chan_scroll + cap) st.chan_scroll = st.cursor_chan + 1 - cap;

        // keep the instrument selection inside its scrolled window
        if (st.insCount() > 0) {
            if (st.ins_sel >= st.insCount()) st.ins_sel = st.insCount() - 1;
            const lv = insview.listHeight(rows);
            if (st.ins_sel < st.ins_scroll) st.ins_scroll = st.ins_sel;
            if (st.ins_sel >= st.ins_scroll + lv) st.ins_scroll = st.ins_sel + 1 - lv;
        }

        st.frame_no += 1;
        st.blink_on = (st.frame_no / 30) % 2 == 0;

        // ---- pixels: gradient + glow accents
        frame.beginFrame();
        hud.drawPixels(frame, &st);
        frame.composite();

        try screen.renderInit();
        try screen.addRenderSurface(allocator, frame.surface);
        screen.render();

        // ---- text on top (glyph cells override their two pixels)
        canvas.clear();
        switch (st.page) {
            .pattern => hud.drawText(&canvas, &st),
            .instruments => insview.drawText(&canvas, &st),
        }
        canvas.blitTo(screen.output_surface);

        // ---- dirty rows -> writer thread (drops frames instead of blocking)
        try dout.output(&screen);

        // ---- drift-compensating deadline pacing
        const now = std.time.nanoTimestamp();
        if (now < next_deadline) {
            std.Thread.sleep(@intCast(next_deadline - now));
        } else {
            next_deadline = now;
        }
    }
}
