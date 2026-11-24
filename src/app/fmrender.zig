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

pub fn main(gpa: std.mem.Allocator, args: []const [:0]u8) !void {
    run(gpa, args) catch |e| switch (e) {
        error.BadArgs => {
            std.debug.print("\n{s}", .{usage});
            std.process.exit(2);
        },
        else => return e,
    };
}

fn run(gpa: std.mem.Allocator, args: []const [:0]u8) !void {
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

    const r = try fmlab.render(gpa, spec);
    defer gpa.free(r.samples);

    var peak: f32 = 0;
    for (r.samples) |s| peak = @max(peak, @abs(s));
    const g: f32 = if (out.normalize)
        (if (peak > 0) 0.966_051 / peak else 1.0) // -0.3 dBFS
    else
        @floatCast(std.math.pow(f64, 10.0, out.gain_db / 20.0));
    var clipped: usize = 0;
    for (r.samples) |*s| {
        s.* *= g;
        if (@abs(s.*) > 1.0) clipped += 1;
    }

    const ch: u8 = if (out.mono) 1 else 2;
    var w = try wavfile.streamBegin(path, out.rate, .pcm16, ch);
    errdefer w.discard();
    if (out.mono) {
        try w.append(r.samples);
    } else {
        var buf: [4096]f32 = undefined;
        var k: usize = 0;
        while (k < r.samples.len) {
            const n: usize = @min(r.samples.len - k, @as(usize, buf.len / 2));
            for (0..n) |j| {
                buf[2 * j] = r.samples[k + j];
                buf[2 * j + 1] = r.samples[k + j];
            }
            try w.append(buf[0 .. 2 * n]);
            k += n;
        }
    }
    try w.finish();
    receipt(spec, out, r, peak * g, clipped, path);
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
