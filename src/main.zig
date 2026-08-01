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
const canvas_mod = @import("ui/canvas.zig");
const itl = @import("it/loader.zig");
const itf = @import("it/format.zig");
const itd = @import("it/dump.zig");
const pl = @import("player/player.zig");
const wav = @import("audio/wav.zig");
const sid_eng = @import("sid/engine.zig");
const sid_test = @import("sid/testplayer.zig");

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
};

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
        } else if (a.len > 0 and a[0] == '-') {
            return usageError(a);
        } else {
            module_path = a;
        }
    }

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
        .dump_screen => try runDumpScreen(allocator, module, module_path),
        .sid_test => |maybe_wav| try runSidTest(allocator, maybe_wav),
        .render => {
            const m = module orelse return usageError("--render needs a module file");
            try runRender(allocator, m, render_path.?, render_seconds);
        },
        .run => try runTerminal(allocator, module, module_path),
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
) !void {
    var canvas = try canvas_mod.TextCanvas.init(allocator, 120, 40);
    defer canvas.deinit();

    var st = hud.State{ .module = module, .module_path = module_path };
    st.used_chans = if (module) |m| m.usedChannels() else 8;
    st.cursor_row = 4;
    st.cursor_chan = 1;
    syncPattern(&st);

    hud.drawText(&canvas, &st);
    const text = try canvas.dumpAlloc(allocator);
    defer allocator.free(text);
    try std.fs.File.stdout().writeAll(text);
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

fn runTerminal(
    allocator: std.mem.Allocator,
    module: ?*itf.Module,
    module_path: ?[]const u8,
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

    // SID rig: one 6581 + the 1x/2x/4x lanes with the register test player,
    // toggled with X — proves SID voices run beside the IT channels (M5)
    const engine = try allocator.create(sid_eng.SidEngine);
    defer allocator.destroy(engine);
    engine.* = sid_eng.SidEngine.init(SAMPLE_RATE);
    defer engine.deinit();
    var sid_ok = true;
    _ = engine.addSid(.mos6581, .interpolate) catch {
        sid_ok = false;
    };
    const tp = try allocator.create(sid_test.TestPlayer);
    defer allocator.destroy(tp);
    tp.* = .{};
    if (sid_ok) {
        engine.setLane(0, 50.0);
        engine.setLane(1, 100.0);
        engine.setLane(2, 200.0);
        engine.frame_ctx = tp;
        engine.frame_fn = sid_test.TestPlayer.frameFn;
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
    };
    st.used_chans = if (module) |m| m.usedChannels() else 8;
    syncPattern(&st);

    // start playing right away when a module was given
    if (player_inst) |p| p.playing.store(true, .release);

    var next_deadline: i128 = std.time.nanoTimestamp();
    var quit = false;
    while (!quit) {
        next_deadline += FRAME_NS;

        // ---- input: drain everything pending (non-blocking)
        while (try movy.input.get()) |ev| {
            switch (ev) {
                .key => |k| {
                    if (k.event == .Release) continue;
                    switch (k.type) {
                        .Escape, .CtrlC => quit = true,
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
                            'q', 'Q' => quit = true,
                            't', 'T' => {
                                st.tone_on = !st.tone_on;
                                audio.setTone(st.tone_on);
                            },
                            'x', 'X' => if (sid_ok) {
                                st.sid_on = !st.sid_on;
                                if (st.sid_on) {
                                    tp.* = .{}; // restart the test tune
                                    engine.resetAll();
                                }
                                engine.enabled.store(st.sid_on, .release);
                            },
                            ' ' => if (player_inst) |p| {
                                if (p.playing.load(.acquire)) {
                                    p.playing.store(false, .release);
                                } else {
                                    if (p.ended_atomic.load(.acquire))
                                        p.reset_request.store(true, .release);
                                    p.playing.store(true, .release);
                                }
                            },
                            's', 'S' => if (player_inst) |p| {
                                p.playing.store(false, .release);
                                p.reset_request.store(true, .release);
                            },
                            'f', 'F' => st.follow = !st.follow,
                            // kitty reports base codepoints, so accept both
                            '+', '=' => {
                                st.pattern_idx = (st.pattern_idx + 1) % st.n_patterns;
                                st.follow = false;
                                syncPattern(&st);
                            },
                            '-', '_' => {
                                st.pattern_idx =
                                    (st.pattern_idx + st.n_patterns - 1) % st.n_patterns;
                                st.follow = false;
                                syncPattern(&st);
                            },
                            else => {},
                        },
                        else => {},
                    }
                },
                .mouse => {},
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
        hud.drawText(&canvas, &st);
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
