//! `duet --fm-render out.wav [options]` — DUST FM's sound lab (block XXX,
//! Phase 1): one SID voice with an audio-rate modulator on its frequency,
//! optionally the C64 profile, optionally an audio-rate wave sequence,
//! rendered offline. Every value is a flag, so a command can be copied,
//! edited and re-run (`tools/fm-listen.py` writes the listening set and a
//! RECIPES.txt of these commands), and with `--rate 44100 --mono
//! --normalize` it is a one-shot sample for a sample-based tracker.
//!
//! The arguments and the file are here; the render is the library's
//! (`duet.sid.fmlab`, over `duet.sid.fm`).

const std = @import("std");
const duet = @import("duet");
const fm = duet.sid.fm;
const fmlab = duet.sid.fmlab;
const eng = duet.sid.engine;
const wavfile = @import("wavfile.zig");

/// The level the listening set is heard at: one reSID voice is quiet on
/// its own (a full saw peaks near -13 dBFS after the DC blocker), so +9 dB
/// brings a single voice to a comfortable level without clipping a
/// resonant filter. `--gain` moves it, `--normalize` replaces it.
pub const DEFAULT_GAIN_DB: f64 = 9.0;

pub const usage =
    \\duet --fm-render out.wav [options]   DUST FM's sound lab: one SID voice, and up to
    \\                                     four software operators around it
    \\  --notes C-5,E-5,G-5    notes, one after another (IT names, C-5 = middle C)
    \\  --gate 1.0             seconds each note is held
    \\  --tail 1.0             seconds after the release (the last 40 ms of a
    \\                         tail before another note are a hard restart)
    \\  --wave saw             the carrier: tri saw pulse noise ts pt ps pst
    \\  --pw 800               pulse width, 3 hex digits
    \\  --adsr 09F9            the SID envelope, four hex nibbles
    \\  --model 6581           or 8580
    \\  --filter off           lp|bp|hp|lp+hp... : cutoff (3 hex, 000-7FF) :
    \\                         resonance (1 hex), e.g. lp:400:8
    \\  --quality interpolate  fast|interpolate|resample
    \\ FM (the modulator on the frequency register, every output sample):
    \\  --depth 0              peak deviation, % of the carrier (100 = touches 0 Hz)
    \\  --ratio 1              modulator = note x ratio (0.5, 3.5 ...)
    \\  --detune 0             the modulator's detune, cents
    \\  --mod-hz 0             a fixed modulator in Hz (the ratio ignored)
    \\  --carrier 1            carrier ratio: the SID runs at note x carrier
    \\  --mod-wave sine        sine|tri|saw|square|pulse:NN (NN = duty %)
    \\  --depth-env 0,0,100,300  attack ms, decay ms, sustain %, release ms
    \\  --floor clamp          below 0 Hz: clamp|reflect|wrap (wrap = 16-bit, 6502-style)
    \\  --pitch-lock on        past 100 % the floor makes the note sharp and, at a whole-
    \\                         number ratio, no longer harmonic (a warble); on keeps the
    \\                         average on the note. off = the raw floor. (clamp, reflect)
    \\ THE GRAPH (up to four software operators and the SID in one matrix):
    \\  --op1 "sine ratio=2"   an operator: sine|tri|saw|square|pulse:NN, then ratio=,
    \\                         hz= (fixed), detune= (cents), env=A,D,S,R (ms, %, ms)
    \\  --mod "op2>op1:3, op1>sid:80, sid>op2:1.5, op1>op1:0.7, op1>bend:2"
    \\                         who modulates whom, and how much:
    \\                           into op1..op4  phase modulation, FM index (radians)
    \\                           into sid       its frequency register, % of the carrier
    \\                                          (100 = touches 0 Hz; --floor, --pitch-lock)
    \\                           into bend      the SID's OUTPUT bent after the chip,
    \\                                          FM index at the note
    \\                           opN>opN        feedback;  sid as a source = its audio
    \\  --out "sid:1, op1:0.5" what is heard (default sid:1); an operator at 1 is as loud
    \\                         as a full SID voice. The SID's ratio is --carrier
    \\  --oversample 1         2 or 4: run it all faster, then filter down (aliasing)
    \\ THE SWEEP (one value through a range, to find the exact one):
    \\  --sweep "op1.ratio=2.70..2.82:13"   or NAME=v1,v2,v3. Each step plays every
    \\                         note; out-steps.txt beside the file gives each step's
    \\                         time, value and the command for that step alone.
    \\                         NAME: opN.ratio|hz|detune|duty|a|d|s|r, a connection
    \\                         (op2>op1, op1>sid, sid>op1, op1>bend), out.sid|out.opN,
    \\                         carrier, pw, cutoff, res; without a graph also ratio,
    \\                         depth, detune, mod-hz
    \\ THE C64 PROFILE (what a 6502 timer interrupt could do):
    \\  --c64 off              8000|4000: CIA interrupts at 8010|4005 Hz, 8-bit sine,
    \\                         8-bit depth set at 50 Hz
    \\  --c64-screen off       on: bad lines delay the interrupt (the screen is on)
    \\ THE WAVE SEQUENCE (the waveform bits switched at audio rate):
    \\  --wave-seq saw,pulse   up to 8 steps: tri saw pulse noise ts pt ps pst, - = none
    \\  --seq-ratio 1          steps per note cycle (pitch-tracked, phase-locked)
    \\  --seq-hz 0             free-running steps per second instead
    \\ OUTPUT:
    \\  --compare              every note twice: plain (the carrier alone; in a graph,
    \\                         every connection off), then as set
    \\  --rate 48000           44100 for a sample tracker
    \\  --mono                 one channel (default: two, the same)
    \\  --gain 9               dB (one voice is quiet alone)
    \\  --normalize            peak to -0.3 dBFS, the gain ignored
    \\
;

const Fail = error{BadArgs};

fn fail(comptime fmt: []const u8, args: anytype) Fail {
    std.debug.print("fm-render: " ++ fmt ++ "\n", args);
    return error.BadArgs;
}

fn num(name: []const u8, v: []const u8) Fail!f64 {
    const x = std.fmt.parseFloat(f64, v) catch return fail("{s} wants a number, got \"{s}\"", .{ name, v });
    if (!std.math.isFinite(x)) return fail("{s} wants a finite number", .{name});
    return x;
}

fn hex(name: []const u8, v: []const u8, digits: usize) Fail!u16 {
    if (v.len != digits) return fail("{s} wants {d} hex digits, got \"{s}\"", .{ name, digits, v });
    return std.fmt.parseInt(u16, v, 16) catch fail("{s} wants hex, got \"{s}\"", .{ name, v });
}

/// IT names: C-5, C#5 (lowercase allowed). 1 = C-0, as DUET stores notes.
fn noteNum(tok: []const u8) Fail!u8 {
    if (tok.len != 3) return fail("a note is three characters (C-5, F#3), got \"{s}\"", .{tok});
    const letters = "CDEFGAB";
    const semis = [_]u8{ 0, 2, 4, 5, 7, 9, 11 };
    const l = std.ascii.toUpper(tok[0]);
    const li = std.mem.indexOfScalar(u8, letters, l) orelse return fail("not a note: \"{s}\"", .{tok});
    var semi: u8 = semis[li];
    switch (tok[1]) {
        '-' => {},
        '#' => {
            if (l == 'E' or l == 'B') return fail("no {c}# in IT's names: \"{s}\"", .{ l, tok });
            semi += 1;
        },
        else => return fail("the second character is - or #: \"{s}\"", .{tok}),
    }
    if (tok[2] < '0' or tok[2] > '9') return fail("the octave is 0-9: \"{s}\"", .{tok});
    return 1 + (tok[2] - '0') * 12 + semi;
}

fn waveBits(tok: []const u8) ?u8 {
    const names = [_]struct { []const u8, u8 }{
        .{ "tri", 0x10 },   .{ "saw", 0x20 }, .{ "pulse", 0x40 }, .{ "noise", 0x80 },
        .{ "ts", 0x30 },    .{ "pt", 0x50 },  .{ "ps", 0x60 },    .{ "pst", 0x70 },
        .{ "-", 0x00 },
    };
    for (names) |n| if (std.mem.eql(u8, tok, n[0])) return n[1];
    return null;
}

fn waveName(bits: u8) []const u8 {
    return switch (bits) {
        0x10 => "tri",
        0x20 => "saw",
        0x40 => "pulse",
        0x80 => "noise",
        0x30 => "ts",
        0x50 => "pt",
        0x60 => "ps",
        0x70 => "pst",
        else => "-",
    };
}

const Out = struct {
    rate: u32 = 48_000,
    mono: bool = false,
    gain_db: f64 = DEFAULT_GAIN_DB,
    normalize: bool = false,
};

pub fn main(gpa: std.mem.Allocator, exe: []const u8, args: []const [:0]u8) !void {
    run(gpa, exe, args) catch |e| switch (e) {
        error.BadArgs => {
            std.debug.print("\n{s}", .{usage});
            std.process.exit(2);
        },
        else => return e,
    };
}

fn run(gpa: std.mem.Allocator, exe: []const u8, args: []const [:0]u8) !void {
    if (args.len == 0 or args[0].len == 0 or args[0][0] == '-') {
        if (args.len > 0 and (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h"))) {
            std.debug.print("{s}", .{usage});
            return;
        }
        return fail("the output file comes first: duet --fm-render out.wav ...", .{});
    }
    const path = args[0];

    var notes: std.ArrayList(u8) = .{};
    defer notes.deinit(gpa);
    var spec: fmlab.Spec = .{ .notes = &.{} };
    var out: Out = .{};
    var depth_pct: f64 = 0;
    var c64_rate: u32 = 0;
    var c64_screen = false;
    var seq: ?fmlab.SeqCfg = null;
    var seq_ratio: f64 = 1;
    var seq_hz: f64 = 0;
    var graph: fm.Graph = .{};
    var graph_mode = false;
    var op_given: [fm.MAX_OPS]bool = @splat(false);
    var legacy_fm = false;
    var sweep_raw: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        // the three flags that take no value
        if (std.mem.eql(u8, a, "--mono")) {
            out.mono = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--normalize")) {
            out.normalize = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--compare")) {
            spec.compare = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            std.debug.print("{s}", .{usage});
            return;
        }
        if (i + 1 >= args.len) return fail("{s} wants a value", .{a});
        const v = args[i + 1];
        i += 1;
        if (std.mem.eql(u8, a, "--notes")) {
            var it = std.mem.splitScalar(u8, v, ',');
            while (it.next()) |tok| try notes.append(gpa, try noteNum(tok));
        } else if (std.mem.eql(u8, a, "--gate")) {
            spec.gate_s = try num(a, v);
            if (spec.gate_s < 0 or spec.gate_s > 600) return fail("--gate is 0..600 seconds", .{});
        } else if (std.mem.eql(u8, a, "--tail")) {
            spec.tail_s = try num(a, v);
            if (spec.tail_s < 0 or spec.tail_s > 600) return fail("--tail is 0..600 seconds", .{});
        } else if (std.mem.eql(u8, a, "--wave")) {
            const b = waveBits(v) orelse return fail("--wave is tri saw pulse noise ts pt ps pst, got \"{s}\"", .{v});
            if (b == 0) return fail("--wave needs a waveform (- is for --wave-seq steps)", .{});
            spec.wave = b;
        } else if (std.mem.eql(u8, a, "--pw")) {
            spec.pw = try hex(a, v, 3);
        } else if (std.mem.eql(u8, a, "--adsr")) {
            const x = try hex(a, v, 4);
            spec.ad = @truncate(x >> 8);
            spec.sr = @truncate(x);
        } else if (std.mem.eql(u8, a, "--model")) {
            if (std.mem.eql(u8, v, "6581")) spec.model = .mos6581 else if (std.mem.eql(u8, v, "8580")) spec.model = .mos8580 else return fail("--model is 6581 or 8580", .{});
        } else if (std.mem.eql(u8, a, "--filter")) {
            try parseFilter(&spec, v);
        } else if (std.mem.eql(u8, a, "--quality")) {
            if (std.mem.eql(u8, v, "fast")) spec.quality = .fast else if (std.mem.eql(u8, v, "interpolate")) spec.quality = .interpolate else if (std.mem.eql(u8, v, "resample")) spec.quality = .resample else return fail("--quality is fast, interpolate or resample", .{});
        } else if (std.mem.eql(u8, a, "--depth")) {
            legacy_fm = true;
            depth_pct = try num(a, v);
            if (depth_pct < 0 or depth_pct > 10000) return fail("--depth is 0..10000 %", .{});
        } else if (std.mem.eql(u8, a, "--ratio")) {
            legacy_fm = true;
            spec.op.ratio = try num(a, v);
            if (spec.op.ratio <= 0 or spec.op.ratio > 64) return fail("--ratio is above 0, up to 64", .{});
        } else if (std.mem.eql(u8, a, "--detune")) {
            legacy_fm = true;
            spec.op.detune_cents = try num(a, v);
            if (@abs(spec.op.detune_cents) > 2400) return fail("--detune is -2400..2400 cents", .{});
        } else if (std.mem.eql(u8, a, "--mod-hz")) {
            legacy_fm = true;
            spec.op.mod_hz = try num(a, v);
            if (spec.op.mod_hz < 0 or spec.op.mod_hz > 100_000) return fail("--mod-hz is 0..100000", .{});
        } else if (std.mem.eql(u8, a, "--carrier")) {
            spec.op.carrier = try num(a, v);
            if (spec.op.carrier <= 0 or spec.op.carrier > 64) return fail("--carrier is above 0, up to 64", .{});
        } else if (std.mem.eql(u8, a, "--mod-wave")) {
            legacy_fm = true;
            try parseModWave(&spec.op, v);
        } else if (std.mem.eql(u8, a, "--depth-env")) {
            legacy_fm = true;
            var it = std.mem.splitScalar(u8, v, ',');
            var k: usize = 0;
            while (it.next()) |tok| : (k += 1) {
                if (k >= 4) return fail("--depth-env is four numbers: attack ms, decay ms, sustain %, release ms", .{});
                const x = try num(a, tok);
                if (x < 0) return fail("--depth-env values are not negative", .{});
                spec.env[k] = x;
            }
            if (k != 4) return fail("--depth-env is four numbers: attack ms, decay ms, sustain %, release ms", .{});
            if (spec.env[2] > 100) return fail("--depth-env's sustain is 0..100 %", .{});
            spec.env[2] /= 100.0;
        } else if (std.mem.eql(u8, a, "--floor")) {
            spec.op.floor = std.meta.stringToEnum(fm.Floor, v) orelse return fail("--floor is clamp, reflect or wrap", .{});
        } else if (a.len == 5 and std.mem.startsWith(u8, a, "--op") and a[4] >= '1' and a[4] <= '4') {
            const k: usize = a[4] - '1';
            graph.ops[k] = try parseOp(a, v);
            op_given[k] = true;
            graph_mode = true;
        } else if (std.mem.eql(u8, a, "--mod")) {
            try parseMod(&graph, v);
            graph_mode = true;
        } else if (std.mem.eql(u8, a, "--out")) {
            try parseOut(&graph, v);
            graph_mode = true;
        } else if (std.mem.eql(u8, a, "--oversample")) {
            if (std.mem.eql(u8, v, "1")) spec.oversample = 1 else if (std.mem.eql(u8, v, "2")) spec.oversample = 2 else if (std.mem.eql(u8, v, "4")) spec.oversample = 4 else return fail("--oversample is 1, 2 or 4", .{});
        } else if (std.mem.eql(u8, a, "--pitch-lock")) {
            if (std.mem.eql(u8, v, "on")) spec.op.lock = true else if (std.mem.eql(u8, v, "off")) spec.op.lock = false else return fail("--pitch-lock is on or off", .{});
        } else if (std.mem.eql(u8, a, "--c64")) {
            legacy_fm = true;
            if (std.mem.eql(u8, v, "off")) c64_rate = 0 else if (std.mem.eql(u8, v, "8000")) c64_rate = 8000 else if (std.mem.eql(u8, v, "4000")) c64_rate = 4000 else return fail("--c64 is off, 8000 or 4000", .{});
        } else if (std.mem.eql(u8, a, "--c64-screen")) {
            if (std.mem.eql(u8, v, "on")) c64_screen = true else if (std.mem.eql(u8, v, "off")) c64_screen = false else return fail("--c64-screen is on or off", .{});
        } else if (std.mem.eql(u8, a, "--wave-seq")) {
            var s: fmlab.SeqCfg = .{ .len = 0 };
            var it = std.mem.splitScalar(u8, v, ',');
            while (it.next()) |tok| {
                if (s.len >= fm.SEQ_MAX) return fail("--wave-seq holds up to {d} steps", .{fm.SEQ_MAX});
                s.steps[s.len] = waveBits(tok) orelse return fail(
                    "a --wave-seq step is tri saw pulse noise ts pt ps pst or -, got \"{s}\" (noise with another waveform outputs nothing in this reSID and locks up a real SID's noise: use - for a silent step)",
                    .{tok},
                );
                s.len += 1;
            }
            seq = s;
        } else if (std.mem.eql(u8, a, "--seq-ratio")) {
            seq_ratio = try num(a, v);
            if (seq_ratio <= 0 or seq_ratio > 64) return fail("--seq-ratio is above 0, up to 64", .{});
        } else if (std.mem.eql(u8, a, "--seq-hz")) {
            seq_hz = try num(a, v);
            if (seq_hz < 0 or seq_hz > 100_000) return fail("--seq-hz is 0..100000", .{});
        } else if (std.mem.eql(u8, a, "--rate")) {
            out.rate = std.fmt.parseInt(u32, v, 10) catch return fail("--rate wants an integer", .{});
            if (out.rate < 8000 or out.rate > 192_000) return fail("--rate is 8000..192000", .{});
        } else if (std.mem.eql(u8, a, "--sweep")) {
            sweep_raw = v;
        } else if (std.mem.eql(u8, a, "--gain")) {
            out.gain_db = try num(a, v);
            if (@abs(out.gain_db) > 60) return fail("--gain is -60..60 dB", .{});
        } else {
            return fail("unknown option {s}", .{a});
        }
    }

    if (notes.items.len == 0) try notes.append(gpa, 61); // C-5
    spec.notes = notes.items;
    spec.op.depth = depth_pct / 100.0;
    spec.rate = out.rate;
    if (c64_rate != 0) spec.c64 = .{ .period = if (c64_rate == 8000) 123 else 246, .screen = c64_screen };
    if (seq) |*s| {
        s.ratio = seq_ratio;
        s.hz = seq_hz;
        spec.seq = s.*;
    } else if (seq_hz != 0 or seq_ratio != 1) {
        return fail("--seq-ratio and --seq-hz go with --wave-seq", .{});
    }
    if (c64_screen and c64_rate == 0) return fail("--c64-screen goes with --c64 8000 or 4000", .{});
    if (graph_mode) {
        if (legacy_fm) return fail("--op/--mod/--out build a graph: give its operators with --op1..--op4, not --ratio/--depth/--mod-wave/--depth-env/--detune/--mod-hz/--c64", .{});
        graph.floor = spec.op.floor;
        graph.lock = spec.op.lock;
        spec.graph = graph;
        spec.op.depth = 0;
    } else if (spec.oversample != 1) {
        return fail("--oversample goes with the graph (--op/--mod/--out)", .{});
    }

    if (sweep_raw) |raw| return runSweep(gpa, exe, args, spec, out, raw);

    const r = try fmlab.render(gpa, spec);
    defer gpa.free(r.samples);
    const lvl = try writeWav(path, out, r.samples);
    receipt(spec, out, r, lvl.peak, lvl.clipped, path);
}

const Level = struct { peak: f32, clipped: usize };

/// The level law (the gain or --normalize), then the file: the samples are
/// scaled in place.
fn writeWav(path: []const u8, out: Out, samples: []f32) !Level {
    var peak: f32 = 0;
    for (samples) |s| peak = @max(peak, @abs(s));
    const g: f32 = if (out.normalize)
        (if (peak > 0) 0.966_051 / peak else 1.0) // -0.3 dBFS
    else
        @floatCast(std.math.pow(f64, 10.0, out.gain_db / 20.0));
    var clipped: usize = 0;
    for (samples) |*s| {
        s.* *= g;
        if (@abs(s.*) > 1.0) clipped += 1;
    }

    const ch: u8 = if (out.mono) 1 else 2;
    var w = try wavfile.streamBegin(path, out.rate, .pcm16, ch);
    errdefer w.discard();
    if (out.mono) {
        try w.append(samples);
    } else {
        var buf: [4096]f32 = undefined;
        var k: usize = 0;
        while (k < samples.len) {
            const n: usize = @min(samples.len - k, @as(usize, buf.len / 2));
            for (0..n) |j| {
                buf[2 * j] = samples[k + j];
                buf[2 * j + 1] = samples[k + j];
            }
            try w.append(buf[0 .. 2 * n]);
            k += n;
        }
    }
    try w.finish();
    return .{ .peak = peak * g, .clipped = clipped };
}

// ---------------------------------------------------------------- THE SWEEP
//
// s173, m64: "it is often a VERY specific value that shapes a sound; a
// slight change and the sound is very different". One value stepped
// through a range in ONE file, one pass of --notes per step, and beside it
// a -steps.txt: each step's time, its exact value, and the whole command
// that renders that step alone — copy it, or sweep again, narrower.

pub const SWEEP_MAX = 64;
const GAP_S: f64 = 0.12;

const Sweep = struct { name: []const u8, values: [SWEEP_MAX]f64 = undefined, n: usize = 0 };

fn parseSweep(raw: []const u8) Fail!Sweep {
    const eq = std.mem.indexOfScalar(u8, raw, '=') orelse return fail("--sweep is NAME=FROM..TO:STEPS or NAME=v1,v2,... (e.g. op1.ratio=2.70..2.82:13)", .{});
    var sw: Sweep = .{ .name = std.mem.trim(u8, raw[0..eq], " ") };
    const rest = raw[eq + 1 ..];
    if (std.mem.indexOf(u8, rest, "..")) |dd| {
        const colon = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return fail("--sweep {s}: FROM..TO wants :STEPS", .{sw.name});
        if (colon < dd) return fail("--sweep {s}: FROM..TO:STEPS", .{sw.name});
        const from = try num("--sweep", rest[0..dd]);
        const to = try num("--sweep", rest[dd + 2 .. colon]);
        const steps = std.fmt.parseInt(usize, rest[colon + 1 ..], 10) catch return fail("--sweep {s}: STEPS is a whole number", .{sw.name});
        if (steps < 2 or steps > SWEEP_MAX) return fail("--sweep: 2..{d} steps", .{SWEEP_MAX});
        for (0..steps) |k| {
            const x = from + (to - from) * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(steps - 1));
            sw.values[k] = @round(x * 1e6) / 1e6;
        }
        sw.n = steps;
    } else {
        var it = std.mem.splitScalar(u8, rest, ',');
        while (it.next()) |tok| {
            if (sw.n >= SWEEP_MAX) return fail("--sweep: at most {d} values", .{SWEEP_MAX});
            sw.values[sw.n] = try num("--sweep", std.mem.trim(u8, tok, " "));
            sw.n += 1;
        }
        if (sw.n < 2) return fail("--sweep: give at least two values", .{});
    }
    return sw;
}

const Kind = enum { conn, out_gain, op_field, carrier, pw, cutoff, res, ratio, depth, detune, mod_hz };

fn kindOf(name: []const u8) ?Kind {
    if (std.mem.indexOfScalar(u8, name, '>') != null) return .conn;
    if (std.mem.startsWith(u8, name, "out.")) return .out_gain;
    if (name.len > 4 and std.mem.startsWith(u8, name, "op") and name[2] >= '1' and name[2] <= '4' and name[3] == '.') return .op_field;
    const plain = [_]struct { []const u8, Kind }{
        .{ "carrier", .carrier }, .{ "pw", .pw },         .{ "cutoff", .cutoff }, .{ "res", .res },
        .{ "ratio", .ratio },     .{ "depth", .depth },   .{ "detune", .detune }, .{ "mod-hz", .mod_hz },
    };
    for (plain) |p| if (std.mem.eql(u8, name, p[0])) return p[1];
    return null;
}

/// Set the swept value on a copy of the spec, under the same limits the
/// options have.
fn applyParam(spec: *fmlab.Spec, name: []const u8, v: f64) Fail!void {
    const kind = kindOf(name) orelse return fail("--sweep: unknown name \"{s}\" (op1.ratio, op2>op1, out.sid, carrier, pw, cutoff, res; without a graph also ratio, depth, detune, mod-hz)", .{name});
    switch (kind) {
        .conn, .out_gain, .op_field => {
            const g = if (spec.graph) |*gp| gp else return fail("--sweep {s} needs a graph (--op/--mod/--out)", .{name});
            switch (kind) {
                .conn => {
                    const gt = std.mem.indexOfScalar(u8, name, '>').?;
                    const from = parseNode(name[0..gt]) orelse return fail("--sweep: no source \"{s}\"", .{name[0..gt]});
                    const to = parseNode(name[gt + 1 ..]) orelse return fail("--sweep: no target \"{s}\"", .{name[gt + 1 ..]});
                    const lim: f64 = if (to == .sid) 10000 else 64;
                    if (@abs(v) > lim) return fail("--sweep {s}: within +/-{d}", .{ name, lim });
                    for (g.conns[0..g.n]) |*c| {
                        if (c.from == from and c.to == to) {
                            c.amount = v;
                            return;
                        }
                    }
                    return fail("--sweep {s}: that connection is not in --mod", .{name});
                },
                .out_gain => {
                    const n = parseNode(name[4..]) orelse return fail("--sweep {s}: out.op1..op4 or out.sid", .{name});
                    if (n == .bend) return fail("--sweep {s}: out.sid is heard after the bend", .{name});
                    if (@abs(v) > 16) return fail("--sweep {s}: within +/-16", .{name});
                    g.out[@intFromEnum(n)] = v;
                },
                else => {
                    const o = &g.ops[name[2] - '1'];
                    const f = name[4..];
                    if (std.mem.eql(u8, f, "ratio")) {
                        if (v <= 0 or v > 64) return fail("--sweep {s}: above 0, up to 64", .{name});
                        o.ratio = v;
                    } else if (std.mem.eql(u8, f, "hz")) {
                        if (v < 0 or v > 100_000) return fail("--sweep {s}: 0..100000", .{name});
                        o.hz = v;
                    } else if (std.mem.eql(u8, f, "detune")) {
                        if (@abs(v) > 2400) return fail("--sweep {s}: -2400..2400", .{name});
                        o.detune_cents = v;
                    } else if (std.mem.eql(u8, f, "duty")) {
                        if (v <= 0 or v >= 100) return fail("--sweep {s}: between 0 and 100", .{name});
                        o.wave = .pulse;
                        o.duty = @intFromFloat(@round(v / 100.0 * 65536.0));
                    } else if (f.len == 1 and std.mem.indexOfScalar(u8, "adsr", f[0]) != null) {
                        const k = std.mem.indexOfScalar(u8, "adsr", f[0]).?;
                        if (v < 0 or (k == 2 and v > 100)) return fail("--sweep {s}: not negative (sustain 0..100)", .{name});
                        o.env[k] = if (k == 2) v / 100.0 else v;
                    } else return fail("--sweep {s}: an operator sweeps ratio, hz, detune, duty, a, d, s or r", .{name});
                },
            }
        },
        .carrier => {
            if (v <= 0 or v > 64) return fail("--sweep carrier: above 0, up to 64", .{});
            spec.op.carrier = v;
        },
        .pw => {
            if (v < 0 or v > 4095) return fail("--sweep pw: 0..4095", .{});
            spec.pw = @intFromFloat(@round(v));
        },
        .cutoff => {
            if (spec.filter == 0) return fail("--sweep cutoff needs --filter on", .{});
            if (v < 0 or v > 2047) return fail("--sweep cutoff: 0..2047", .{});
            spec.cutoff = @intFromFloat(@round(v));
        },
        .res => {
            if (spec.filter == 0) return fail("--sweep res needs --filter on", .{});
            if (v < 0 or v > 15) return fail("--sweep res: 0..15", .{});
            spec.res = @intFromFloat(@round(v));
        },
        .ratio, .depth, .detune, .mod_hz => {
            if (spec.graph != null) return fail("--sweep {s} is the 2-operator voice's; in a graph sweep op1.ratio, op1>sid, ...", .{name});
            switch (kind) {
                .ratio => {
                    if (v <= 0 or v > 64) return fail("--sweep ratio: above 0, up to 64", .{});
                    spec.op.ratio = v;
                },
                .depth => {
                    if (v < 0 or v > 10000) return fail("--sweep depth: 0..10000 %", .{});
                    spec.op.depth = v / 100.0;
                },
                .detune => {
                    if (@abs(v) > 2400) return fail("--sweep detune: -2400..2400", .{});
                    spec.op.detune_cents = v;
                },
                else => {
                    if (v < 0 or v > 100_000) return fail("--sweep mod-hz: 0..100000", .{});
                    spec.op.mod_hz = v;
                },
            }
        },
    }
}

fn fmtNum(buf: []u8, x: f64) []const u8 {
    const s0 = std.fmt.bufPrint(buf, "{d:.4}", .{x}) catch return "?";
    var e = s0.len;
    if (std.mem.indexOfScalar(u8, s0, '.') != null) {
        while (e > 0 and s0[e - 1] == '0') e -= 1;
        if (e > 0 and s0[e - 1] == '.') e -= 1;
    }
    return s0[0..e];
}

/// The value as the option spells it (hex where the option is hex).
fn valueText(a: std.mem.Allocator, kind: Kind, v: f64) ![]const u8 {
    var b: [64]u8 = undefined;
    return switch (kind) {
        .pw, .cutoff => try std.fmt.allocPrint(a, "{X:0>3}", .{@as(u16, @intFromFloat(@round(v)))}),
        .res => try std.fmt.allocPrint(a, "{X}", .{@as(u8, @intFromFloat(@round(v)))}),
        else => try a.dupe(u8, fmtNum(&b, v)),
    };
}

fn joinList(a: std.mem.Allocator, parts: []const []const u8, sep: []const u8) ![]const u8 {
    return std.mem.join(a, sep, parts);
}

/// --mod "a>b:1, c>d:2" with one entry's amount replaced.
fn rewriteMod(a: std.mem.Allocator, v: []const u8, key: []const u8, val: []const u8) !?[]const u8 {
    var parts: std.ArrayList([]const u8) = .{};
    var hit = false;
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |raw| {
        const e = std.mem.trim(u8, raw, " ");
        if (e.len == 0) continue;
        const colon = std.mem.lastIndexOfScalar(u8, e, ':') orelse e.len;
        if (std.mem.eql(u8, e[0..colon], key)) {
            try parts.append(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ key, val }));
            hit = true;
        } else try parts.append(a, e);
    }
    if (!hit) return null;
    return try joinList(a, parts.items, ", ");
}

/// --out "sid:1, op1:0.5" with one source's gain set (added if absent).
fn rewriteOut(a: std.mem.Allocator, v: []const u8, src: []const u8, val: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .{};
    var hit = false;
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |raw| {
        const e = std.mem.trim(u8, raw, " ");
        if (e.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, e, ':') orelse e.len;
        if (std.mem.eql(u8, e[0..colon], src)) {
            try parts.append(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ src, val }));
            hit = true;
        } else try parts.append(a, e);
    }
    if (!hit) try parts.append(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ src, val }));
    return joinList(a, parts.items, ", ");
}

/// --opN "sine ratio=2 env=0,600,0,200" with one field set.
fn rewriteOp(a: std.mem.Allocator, v: []const u8, field: []const u8, val: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .{};
    var it = std.mem.tokenizeScalar(u8, v, ' ');
    const wave = it.next() orelse "sine";
    try parts.append(a, if (std.mem.eql(u8, field, "duty")) try std.fmt.allocPrint(a, "pulse:{s}", .{val}) else wave);
    const env_piece: ?usize = if (field.len == 1) std.mem.indexOfScalar(u8, "adsr", field[0]) else null;
    var hit = std.mem.eql(u8, field, "duty");
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse kv.len;
        const key = kv[0..eq];
        if (env_piece) |k| {
            if (std.mem.eql(u8, key, "env")) {
                try parts.append(a, try envWith(a, kv[@min(eq + 1, kv.len)..], k, val));
                hit = true;
                continue;
            }
        } else if (std.mem.eql(u8, key, field)) {
            try parts.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ field, val }));
            hit = true;
            continue;
        }
        try parts.append(a, kv);
    }
    if (!hit) {
        if (env_piece) |k| {
            try parts.append(a, try envWith(a, "0,0,100,300", k, val));
        } else try parts.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ field, val }));
    }
    return joinList(a, parts.items, " ");
}

fn envWith(a: std.mem.Allocator, env: []const u8, k: usize, val: []const u8) ![]const u8 {
    var v4: [4][]const u8 = .{ "0", "0", "100", "300" };
    var it = std.mem.splitScalar(u8, env, ',');
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) {
        if (i < 4) v4[i] = tok;
    }
    v4[k] = val;
    return std.fmt.allocPrint(a, "env={s},{s},{s},{s}", .{ v4[0], v4[1], v4[2], v4[3] });
}

/// --filter lp:400:8 with the cutoff (part 1) or the resonance (part 2) set.
fn rewriteFilter(a: std.mem.Allocator, v: []const u8, part: usize, val: []const u8) ![]const u8 {
    var p3: [3][]const u8 = .{ "lp", "400", "0" };
    var it = std.mem.splitScalar(u8, v, ':');
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) {
        if (i < 3) p3[i] = tok;
    }
    p3[part] = val;
    return std.fmt.allocPrint(a, "{s}:{s}:{s}", .{ p3[0], p3[1], p3[2] });
}

/// The whole command for one step: the user's own arguments, --sweep
/// dropped, the swept value written where its option keeps it.
fn stepCommand(a: std.mem.Allocator, exe: []const u8, args: []const [:0]u8, out_path: []const u8, name: []const u8, kind: Kind, val: []const u8) ![]const u8 {
    var list: std.ArrayList([]const u8) = .{};
    try list.append(a, exe);
    try list.append(a, "--fm-render");
    try list.append(a, out_path);
    var done = false;
    var i: usize = 1;
    while (i < args.len) {
        const f = args[i];
        if (std.mem.eql(u8, f, "--sweep")) {
            i += 2;
            continue;
        }
        if (std.mem.eql(u8, f, "--mono") or std.mem.eql(u8, f, "--normalize") or std.mem.eql(u8, f, "--compare")) {
            try list.append(a, f);
            i += 1;
            continue;
        }
        if (i + 1 >= args.len) break;
        var v: []const u8 = args[i + 1];
        switch (kind) {
            .conn => if (std.mem.eql(u8, f, "--mod")) {
                if (try rewriteMod(a, v, name, val)) |nv| {
                    v = nv;
                    done = true;
                }
            },
            .out_gain => if (std.mem.eql(u8, f, "--out")) {
                v = try rewriteOut(a, v, name[4..], val);
                done = true;
            },
            .op_field => if (f.len == 5 and std.mem.startsWith(u8, f, "--op") and f[4] == name[2]) {
                v = try rewriteOp(a, v, name[4..], val);
                done = true;
            },
            .cutoff, .res => if (std.mem.eql(u8, f, "--filter")) {
                v = try rewriteFilter(a, v, if (kind == .cutoff) 1 else 2, val);
                done = true;
            },
            else => if (f.len > 2 and std.mem.eql(u8, f[2..], name)) {
                v = val;
                done = true;
            },
        }
        try list.append(a, f);
        try list.append(a, v);
        i += 2;
    }
    if (!done) {
        switch (kind) {
            .out_gain => {
                try list.append(a, "--out");
                try list.append(a, try std.fmt.allocPrint(a, "sid:1, {s}:{s}", .{ name[4..], val }));
            },
            .op_field => {
                try list.append(a, try std.fmt.allocPrint(a, "--op{c}", .{name[2]}));
                try list.append(a, try rewriteOp(a, "sine", name[4..], val));
            },
            else => {
                try list.append(a, try std.fmt.allocPrint(a, "--{s}", .{name}));
                try list.append(a, val);
            },
        }
    }
    var line: std.ArrayList(u8) = .{};
    for (list.items, 0..) |arg, k| {
        if (k > 0) try line.append(a, ' ');
        var plain = arg.len > 0;
        for (arg) |c| {
            if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "._/:=+-%#", c) != null)) plain = false;
        }
        if (plain) try line.appendSlice(a, arg) else {
            try line.append(a, '"');
            try line.appendSlice(a, arg);
            try line.append(a, '"');
        }
    }
    return line.items;
}

fn runSweep(gpa: std.mem.Allocator, exe: []const u8, args: []const [:0]u8, spec: fmlab.Spec, out: Out, raw: []const u8) !void {
    const sw = try parseSweep(raw);
    const kind = kindOf(sw.name) orelse {
        _ = try applyParam(@constCast(&spec), sw.name, sw.values[0]); // names the error
        unreachable;
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const ar = arena_state.allocator();
    const path = args[0];

    var all: std.ArrayList(f32) = .{};
    defer all.deinit(gpa);
    var starts: [SWEEP_MAX]f64 = undefined;
    var writes: u64 = 0;
    const rate: f64 = @floatFromInt(out.rate);
    const gap: usize = @intFromFloat(@round(GAP_S * rate));
    for (sw.values[0..sw.n], 0..) |val, k| {
        var sp = spec;
        try applyParam(&sp, sw.name, val);
        const r = try fmlab.render(gpa, sp);
        defer gpa.free(r.samples);
        starts[k] = @as(f64, @floatFromInt(all.items.len)) / rate;
        try all.appendSlice(gpa, r.samples);
        try all.appendNTimes(gpa, 0, gap);
        writes += r.writes;
    }
    const lvl = try writeWav(path, out, all.items);

    // the sidecar: <name>-steps.txt
    const stem = if (std.mem.endsWith(u8, path, ".wav")) path[0 .. path.len - 4] else path;
    const side = try std.fmt.allocPrint(ar, "{s}-steps.txt", .{stem});
    var text: std.ArrayList(u8) = .{};
    const step_secs = if (sw.n > 1) starts[1] - starts[0] else 0;
    try text.print(ar, "DUST FM sweep: {s}, {d} steps, one every {d:.2} s -> {s}\n", .{ sw.name, sw.n, step_secs, path });
    try text.print(ar, "Each step plays every --notes note, then {d:.2} s of silence. The command under a step\nrenders that step alone; or sweep again, narrower, around the step you like.\n\n", .{GAP_S});
    var nb: [64]u8 = undefined;
    for (sw.values[0..sw.n], 0..) |val, k| {
        const vt = try valueText(ar, kind, val);
        const one = try std.fmt.allocPrint(ar, "{s}-step{d:0>2}.wav", .{ stem, k + 1 });
        const cmd = try stepCommand(ar, exe, args, one, sw.name, kind, vt);
        try text.print(ar, "step {d:>2}  at {s:>6} s  {s} = {s}\n  {s}\n\n", .{ k + 1, fmtNum(&nb, starts[k]), sw.name, vt, cmd });
    }
    const file = try std.fs.cwd().createFile(side, .{});
    defer file.close();
    try file.writeAll(text.items);

    const secs = @as(f64, @floatFromInt(all.items.len)) / rate;
    std.debug.print("fm-render: sweep {s}: {d} steps, {d:.2} s, peak {d:.1} dBFS, {d} register writes -> {s}\n", .{
        sw.name, sw.n, secs, if (lvl.peak > 0) 20.0 * std.math.log10(@as(f64, lvl.peak)) else -999, writes, path,
    });
    for (sw.values[0..sw.n], 0..) |val, k| {
        const vt = try valueText(ar, kind, val);
        std.debug.print("fm-render:   step {d:>2} at {s:>6} s: {s} = {s}\n", .{ k + 1, fmtNum(&nb, starts[k]), sw.name, vt });
    }
    std.debug.print("fm-render: each step's own command -> {s}\n", .{side});
    if (lvl.clipped > 0) std.debug.print("fm-render: {d} samples CLIPPED: lower --gain or use --normalize\n", .{lvl.clipped});
}

fn parseFilter(spec: *fmlab.Spec, v: []const u8) Fail!void {
    if (std.mem.eql(u8, v, "off")) {
        spec.filter = 0;
        return;
    }
    var parts = std.mem.splitScalar(u8, v, ':');
    const modes = parts.next() orelse return fail("--filter is off or mode:cutoff:resonance", .{});
    var bits: u8 = 0;
    var mi = std.mem.splitScalar(u8, modes, '+');
    while (mi.next()) |m| {
        if (std.mem.eql(u8, m, "lp")) bits |= 0x10 else if (std.mem.eql(u8, m, "bp")) bits |= 0x20 else if (std.mem.eql(u8, m, "hp")) bits |= 0x40 else return fail("a filter mode is lp, bp or hp (joined with +), got \"{s}\"", .{m});
    }
    const c = parts.next() orelse return fail("--filter {s} wants :cutoff:resonance, e.g. lp:400:8", .{modes});
    const cut = try hex("the filter cutoff", c, 3);
    if (cut > 0x7FF) return fail("the filter cutoff is 000-7FF", .{});
    const rtok = parts.next() orelse return fail("--filter wants :resonance after the cutoff, e.g. lp:400:8", .{});
    const res = try hex("the filter resonance", rtok, 1);
    if (parts.next() != null) return fail("--filter is mode:cutoff:resonance", .{});
    spec.filter = bits;
    spec.cutoff = cut;
    spec.res = @truncate(res);
}

fn parseModWave(op: *fm.Params, v: []const u8) Fail!void {
    if (std.mem.startsWith(u8, v, "pulse:")) {
        const d = try num("--mod-wave pulse:", v["pulse:".len..]);
        if (d <= 0 or d >= 100) return fail("a pulse modulator's duty is between 0 and 100 %", .{});
        op.wave = .pulse;
        op.duty = @intFromFloat(@round(d / 100.0 * 65536.0));
        return;
    }
    op.wave = std.meta.stringToEnum(fm.ModWave, v) orelse return fail("--mod-wave is sine, tri, saw, square or pulse:NN", .{});
    if (op.wave == .pulse) op.duty = 32768;
}

fn nodeName(n: fm.Node) []const u8 {
    return @tagName(n);
}

fn graphReceipt(g: fm.Graph, oversample: u8) void {
    std.debug.print("fm-render: graph", .{});
    if (g.n == 0) std.debug.print(" (nothing connected)", .{});
    for (g.conns[0..g.n], 0..) |c, i| {
        const unit: []const u8 = switch (c.to) {
            .sid => " %",
            else => "",
        };
        std.debug.print("{s} {s}>{s} {d}{s}", .{ if (i == 0) "" else ",", nodeName(c.from), nodeName(c.to), c.amount, unit });
    }
    std.debug.print("; heard:", .{});
    const names = [_][]const u8{ "op1", "op2", "op3", "op4", "sid" };
    for (g.out, 0..) |gain, i| {
        if (gain != 0) std.debug.print(" {s} x{d}", .{ names[i], gain });
    }
    if (oversample > 1) std.debug.print("; {d}x oversampled", .{oversample});
    std.debug.print("\n", .{});
    for (0..fm.MAX_OPS) |i| {
        if (!g.opUsed(i)) continue;
        const o = g.ops[i];
        std.debug.print("fm-render:   op{d} {s}", .{ i + 1, @tagName(o.wave) });
        if (o.wave == .pulse) std.debug.print(":{d:.0}", .{@as(f64, @floatFromInt(o.duty)) * 100.0 / 65536.0});
        if (o.hz > 0) std.debug.print(" {d} Hz", .{o.hz}) else std.debug.print(" ratio {d}", .{o.ratio});
        if (o.detune_cents != 0) std.debug.print(" detune {d}", .{o.detune_cents});
        std.debug.print(" env {d},{d},{d},{d}\n", .{ o.env[0], o.env[1], o.env[2] * 100, o.env[3] });
    }
}

fn parseNode(tok: []const u8) ?fm.Node {
    return std.meta.stringToEnum(fm.Node, tok);
}

fn parseOp(flag: []const u8, v: []const u8) Fail!fm.OpSpec {
    var o: fm.OpSpec = .{};
    var it = std.mem.tokenizeScalar(u8, v, ' ');
    const w = it.next() orelse return fail("{s} wants a waveform first: sine tri saw square pulse:NN", .{flag});
    if (std.mem.startsWith(u8, w, "pulse:")) {
        const d = try num(flag, w["pulse:".len..]);
        if (d <= 0 or d >= 100) return fail("{s}: a pulse's duty is between 0 and 100 %", .{flag});
        o.wave = .pulse;
        o.duty = @intFromFloat(@round(d / 100.0 * 65536.0));
    } else {
        o.wave = std.meta.stringToEnum(fm.ModWave, w) orelse return fail("{s}: the waveform is sine, tri, saw, square or pulse:NN, got \"{s}\"", .{ flag, w });
    }
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return fail("{s}: \"{s}\" is not key=value (ratio= hz= detune= env=)", .{ flag, kv });
        const key = kv[0..eq];
        const val = kv[eq + 1 ..];
        if (std.mem.eql(u8, key, "ratio")) {
            o.ratio = try num(flag, val);
            if (o.ratio <= 0 or o.ratio > 64) return fail("{s}: ratio is above 0, up to 64", .{flag});
        } else if (std.mem.eql(u8, key, "hz")) {
            o.hz = try num(flag, val);
            if (o.hz < 0 or o.hz > 100_000) return fail("{s}: hz is 0..100000", .{flag});
        } else if (std.mem.eql(u8, key, "detune")) {
            o.detune_cents = try num(flag, val);
            if (@abs(o.detune_cents) > 2400) return fail("{s}: detune is -2400..2400 cents", .{flag});
        } else if (std.mem.eql(u8, key, "env")) {
            var ei = std.mem.splitScalar(u8, val, ',');
            var k: usize = 0;
            while (ei.next()) |tok| : (k += 1) {
                if (k >= 4) return fail("{s}: env is four numbers: attack ms, decay ms, sustain %, release ms", .{flag});
                const x = try num(flag, tok);
                if (x < 0) return fail("{s}: env values are not negative", .{flag});
                o.env[k] = x;
            }
            if (k != 4) return fail("{s}: env is four numbers: attack ms, decay ms, sustain %, release ms", .{flag});
            if (o.env[2] > 100) return fail("{s}: env's sustain is 0..100 %", .{flag});
            o.env[2] /= 100.0;
        } else {
            return fail("{s}: unknown key \"{s}\" (ratio= hz= detune= env=)", .{ flag, key });
        }
    }
    return o;
}

fn parseMod(g: *fm.Graph, v: []const u8) Fail!void {
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |raw| {
        const e = std.mem.trim(u8, raw, " ");
        if (e.len == 0) continue;
        const gt = std.mem.indexOfScalar(u8, e, '>') orelse return fail("--mod: \"{s}\" is not from>to:amount", .{e});
        const colon = std.mem.lastIndexOfScalar(u8, e, ':') orelse return fail("--mod: \"{s}\" needs :amount", .{e});
        if (colon < gt) return fail("--mod: \"{s}\" is from>to:amount", .{e});
        const from = parseNode(e[0..gt]) orelse return fail("--mod: the source is op1..op4 or sid, got \"{s}\"", .{e[0..gt]});
        const to = parseNode(e[gt + 1 .. colon]) orelse return fail("--mod: the target is op1..op4, sid or bend, got \"{s}\"", .{e[gt + 1 .. colon]});
        if (from == .bend) return fail("--mod: bend is a target only (the SID's output, bent): use sid as the source", .{});
        const amt = try num("--mod", e[colon + 1 ..]);
        const lim: f64 = if (to == .sid) 10000 else 64;
        if (@abs(amt) > lim) return fail("--mod: into {s} the amount is within +/-{d}", .{ @tagName(to), lim });
        g.connect(from, to, amt) catch return fail("--mod: at most {d} connections", .{fm.MAX_CONNS});
    }
}

fn parseOut(g: *fm.Graph, v: []const u8) Fail!void {
    g.out = @splat(0);
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |raw| {
        const e = std.mem.trim(u8, raw, " ");
        if (e.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, e, ':') orelse return fail("--out: \"{s}\" is source:gain", .{e});
        const n = parseNode(e[0..colon]) orelse return fail("--out: a source is op1..op4 or sid, got \"{s}\"", .{e[0..colon]});
        if (n == .bend) return fail("--out: sid is already heard after the bend", .{});
        const gain = try num("--out", e[colon + 1 ..]);
        if (@abs(gain) > 16) return fail("--out: a gain is within +/-16", .{});
        g.out[@intFromEnum(n)] = gain;
    }
}

fn receipt(spec: fmlab.Spec, out: Out, r: fmlab.Result, peak: f32, clipped: usize, path: []const u8) void {
    const secs = @as(f64, @floatFromInt(r.samples.len)) / @as(f64, @floatFromInt(out.rate));
    const db: f64 = if (peak > 0) 20.0 * std.math.log10(@as(f64, peak)) else -999;
    if (spec.compare) std.debug.print("fm-render: --compare: every note plain, then modulated\n", .{});
    std.debug.print("fm-render: {d} note(s), {d:.2} s, {d} Hz {s}, peak {d:.1} dBFS, {d} register writes -> {s}\n", .{
        spec.notes.len, secs, out.rate, if (out.mono) "mono" else "stereo", db, r.writes, path,
    });
    if (spec.graph) |g| graphReceipt(g, spec.oversample);
    if (spec.op.depth > 0) {
        // where the clean region ends: the modulator's lowest value
        // reaches -1 (pulse: -2d) at this depth
        const touch: f64 = if (spec.op.wave == .pulse)
            100.0 / (2.0 * @as(f64, @floatFromInt(spec.op.duty)) / 65536.0)
        else
            100.0;
        if (spec.op.mod_hz > 0) {
            std.debug.print("fm-render: depth {d:.0} %, fixed modulator {d:.1} Hz (the index varies with the note); touches 0 Hz at {d:.0} %\n", .{
                spec.op.depth * 100, spec.op.mod_hz, touch,
            });
        } else {
            std.debug.print("fm-render: depth {d:.0} % at ratio {d} (carrier {d}) = FM index {d:.2}; touches 0 Hz at {d:.0} %{s}\n", .{
                spec.op.depth * 100,                         spec.op.ratio, spec.op.carrier,
                spec.op.depth * spec.op.carrier / spec.op.ratio, touch,
                if (spec.op.depth * 100 <= touch + 1e-9)
                    ""
                else if (spec.op.floor == .wrap)
                    " - past it, the register wraps"
                else if (spec.op.lock)
                    " - past it, the floor decides; the pitch lock keeps the note"
                else
                    " - past it, the floor decides; no pitch lock: the note goes sharp",
            });
        }
    }
    if (spec.c64) |c| std.debug.print("fm-render: C64 profile, interrupts every {d} cycles ({d:.0} Hz), screen {s}\n", .{
        c.period, fm.PAL_CLOCK / @as(f64, @floatFromInt(c.period)), if (c.screen) "on (bad lines)" else "off",
    });
    if (spec.seq) |s| {
        std.debug.print("fm-render: wave sequence", .{});
        for (s.steps[0..s.len]) |b| std.debug.print(" {s}", .{waveName(b)});
        if (s.hz > 0)
            std.debug.print(", {d} steps a second\n", .{s.hz})
        else
            std.debug.print(", {d} step(s) per note cycle\n", .{s.ratio});
    }
    if (clipped > 0) std.debug.print("fm-render: {d} samples CLIPPED: lower --gain or use --normalize\n", .{clipped});
}
