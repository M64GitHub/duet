//! DUST FM (block XXX): THE LAB — fm.zig's core driven through one real
//! reSID voice, offline, for `duet --fm-render` (src/app/fmrender.zig,
//! which owns the arguments and the file). No I/O here: the library's
//! rule.
//!
//! The script is a list of notes, each GATED for `gate_s` and then
//! released for `tail_s`. Every note starts with the test bit (written
//! and cleared before the chip runs again: reSID zeroes the accumulator
//! on the write, `vendor/resid/wave.cc:105`), so each note's oscillator
//! starts at phase 0 and the wave sequence's mirror is exact; between
//! two notes the last two PAL frames of the tail are a HARD RESTART
//! (ADSR $0000, gate off — SID-Wizard's own cure for the envelope's
//! rate-counter delay), so every attack lands on its sample.
//!
//! With depth 0, no C64 profile and no wave sequence this is THE PLAIN
//! VOICE: the frequency written once per note and the chip rendered in
//! blocks. Anything else runs THE PER-SAMPLE ROAD: per output sample,
//! the frequency's two bytes, then the waveform bits, then one sample of
//! reSID. The pins below hold the two roads to each other: depth 0 on
//! the per-sample road, with a write forced on every sample, is the
//! plain voice byte for byte.

const std = @import("std");
const engine = @import("engine.zig");
const fm = @import("fm.zig");
const dust = @import("dust.zig");

pub const PREROLL_S: f64 = 0.25;
/// two PAL frames, the hard restart before every note but the first
pub const HR_CYCLES: f64 = 2.0 * @as(f64, @floatFromInt(fm.FRAME_CYCLES));

pub const C64Cfg = struct {
    /// CIA timer period in cycles: 123 = 8010 Hz, 246 = 4005 Hz
    period: u32 = 123,
    screen: bool = false,
};

pub const SeqCfg = struct {
    steps: [fm.SEQ_MAX]u8 = @splat(0x20),
    len: u8 = 1,
    /// steps per NOTE cycle (pitch-tracked): the step rate is note x this
    ratio: f64 = 1,
    /// > 0: free-running steps per second
    hz: f64 = 0,
};

pub const Spec = struct {
    /// DUET note numbers, 1 = C-0 (70 = A-5 = 440 Hz)
    notes: []const u8,
    gate_s: f64 = 1.0,
    tail_s: f64 = 1.0,
    /// the carrier's waveform bits ($10 tri, $20 saw, $40 pulse, $80 noise)
    wave: u8 = 0x20,
    pw: u16 = 0x800,
    ad: u8 = 0x09,
    sr: u8 = 0xF9,
    model: engine.Model = .mos6581,
    quality: engine.Sampling = .interpolate,
    /// $18's mode bits ($10 LP, $20 BP, $40 HP); 0 = the filter off
    filter: u8 = 0,
    cutoff: u16 = 0x400,
    res: u8 = 0,
    rate: u32 = 48_000,
    op: fm.Params = .{},
    /// the depth envelope: attack ms, decay ms, sustain (0..1), release ms
    env: [4]f64 = .{ 0, 0, 1, 300 },
    c64: ?C64Cfg = null,
    seq: ?SeqCfg = null,
    /// THE A/B: every note twice, first as the plain voice (no FM, no C64
    /// profile, no wave sequence — the carrier alone, `--wave` and all),
    /// then as specified
    compare: bool = false,
    /// the pins' knob: write the frequency on every sample even when it
    /// did not change
    force_writes: bool = false,
    /// THE GRAPH (s173): up to four software operators and the SID in one
    /// matrix (fm.Graph). Set, it replaces `op`/`env`/`c64` entirely: the
    /// road is `renderGraph`, and the old 2-operator road above stays
    /// byte-for-byte what it was.
    graph: ?fm.Graph = null,
    /// the graph road only: run the chip and the operators at 2x or 4x the
    /// output rate, then filter down (deep FM folds sidebands back at 48 kHz)
    oversample: u8 = 1,
};

pub const Result = struct {
    /// mono, DC-blocked like a DUST slot, unity gain (reSID's i16 / 32768)
    samples: []f32,
    writes: u64,
    per_sample: bool,
};

pub fn perSample(spec: Spec) bool {
    return spec.force_writes or spec.op.depth != 0 or spec.c64 != null or spec.seq != null;
}

pub fn render(gpa: std.mem.Allocator, spec: Spec) !Result {
    if (spec.graph) |g| return renderGraph(gpa, spec, g);
    var sid = try engine.Sid.init(spec.model, spec.quality, spec.rate);
    defer sid.deinit();
    const rate: f64 = @floatFromInt(spec.rate);
    const cps = engine.PAL_CLOCK / rate;
    const per_sample = perSample(spec);

    const gate_n: usize = @intFromFloat(@round(@max(spec.gate_s, 0) * rate));
    const tail_n: usize = @intFromFloat(@round(@max(spec.tail_s, 0) * rate));
    const note_n = gate_n + tail_n;
    const hr_want: usize = @intFromFloat(@ceil(HR_CYCLES / cps));
    // a tail too short to hold the restart skips it
    const hr_n: usize = if (tail_n > hr_want) hr_want else 0;

    const passes: usize = if (spec.compare) 2 else 1;
    const segs = spec.notes.len * passes;
    const out = try gpa.alloc(f32, segs * note_n);
    errdefer gpa.free(out);

    var dc: dust.DcBlock = .{};
    dc.config(spec.rate);
    var tmp: [1024]i16 = undefined;
    var ftmp: [1024]f32 = undefined;
    var n_global: u64 = 0;
    var writes: u64 = 0;

    // ---- the chip, once
    sid.write(0x02, @truncate(spec.pw));
    sid.write(0x03, @truncate((spec.pw >> 8) & 0x0F));
    sid.write(0x05, spec.ad);
    sid.write(0x06, spec.sr);
    sid.write(0x15, @truncate(spec.cutoff & 7));
    sid.write(0x16, @truncate((spec.cutoff >> 3) & 0xFF));
    sid.write(0x17, (spec.res << 4) | @as(u8, if (spec.filter != 0) 1 else 0));
    sid.write(0x18, (spec.filter & 0x70) | 0x0F);

    // ---- the preroll: the chip's DC and both high-passes settle, unheard
    {
        var left: usize = @intFromFloat(@round(PREROLL_S * rate));
        while (left > 0) {
            const n: usize = @min(left, @as(usize, tmp.len));
            sid.render(tmp[0..n]);
            for (tmp[0..n], 0..) |s, j| ftmp[j] = @as(f32, @floatFromInt(s)) / 32768.0;
            dc.process(ftmp[0..n]);
            left -= n;
            n_global += n;
        }
    }

    var op: fm.Op = .{
        .p = spec.op,
        .rate = rate,
        .c64 = if (spec.c64) |c| fm.C64{ .period = c.period, .screen = c.screen } else null,
    };
    op.env.set(spec.env[0], spec.env[1], spec.env[2], spec.env[3], rate);
    var seq: ?fm.WaveSeq = if (spec.seq) |c| blk: {
        var s: fm.WaveSeq = .{ .steps = c.steps, .len = c.len, .hz = c.hz };
        // the mirror counts CARRIER cycles; the user counts note cycles
        s.per_cycle = c.ratio / (if (spec.op.carrier > 0) spec.op.carrier else 1);
        break :blk s;
    } else null;

    var o: usize = 0;
    for (0..segs) |k| {
        const note = spec.notes[k / passes];
        // under --compare the first pass of every note is the plain voice
        const modulated = !spec.compare or k % passes == 1;
        const road = per_sample and modulated;
        const use_seq = modulated and seq != null;
        const hz = fm.noteHz(note);
        op.noteOn(hz, @intFromFloat(@floor(@as(f64, @floatFromInt(n_global)) * cps)));
        if (seq) |*s| s.noteOn();
        var ctrl_wave: u8 = if (use_seq) seq.?.wave(rate) else spec.wave;
        var gate: u8 = 1;
        var shadow: u32 = 0x1_0000; // no value yet: the first sample writes

        // the note's start: the frequency (the plain voice's only write),
        // the envelope back from the restart, then test -> gate
        if (!road) {
            const f = fm.applyFloor(op.base, .clamp);
            sid.write(0x00, @truncate(f));
            sid.write(0x01, @truncate(f >> 8));
            writes += 2;
        }
        sid.write(0x05, spec.ad);
        sid.write(0x06, spec.sr);
        sid.write(0x04, 0x08 | ctrl_wave);
        sid.write(0x04, ctrl_wave | gate);

        const hr_at: usize = if (hr_n > 0 and k + 1 < segs) note_n - hr_n else note_n;
        var i: usize = 0;
        while (i < note_n) {
            if (i == gate_n) {
                gate = 0;
                sid.write(0x04, ctrl_wave);
                op.noteOff();
            }
            if (i == hr_at) {
                sid.write(0x05, 0);
                sid.write(0x06, 0);
            }
            if (road) {
                const now: u64 = @intFromFloat(@floor(@as(f64, @floatFromInt(n_global)) * cps));
                const r = op.next(now);
                if (spec.force_writes or r != shadow) {
                    sid.write(0x00, @truncate(r));
                    sid.write(0x01, @truncate(r >> 8));
                    shadow = r;
                    writes += 2;
                }
                if (use_seq) {
                    const w = seq.?.wave(rate);
                    if (w != ctrl_wave) {
                        ctrl_wave = w;
                        sid.write(0x04, w | gate);
                        writes += 1;
                    }
                }
                sid.render(tmp[0..1]);
                ftmp[0] = @as(f32, @floatFromInt(tmp[0])) / 32768.0;
                dc.process(ftmp[0..1]);
                out[o] = ftmp[0];
                o += 1;
                n_global += 1;
                if (use_seq) {
                    const then: u64 = @intFromFloat(@floor(@as(f64, @floatFromInt(n_global)) * cps));
                    seq.?.advance(r, then - now);
                }
                i += 1;
            } else {
                // THE PLAIN VOICE: render to the next event in blocks
                var stop = note_n;
                if (i < gate_n) stop = gate_n else if (i < hr_at) stop = hr_at;
                while (i < stop) {
                    const n: usize = @min(stop - i, @as(usize, tmp.len));
                    sid.render(tmp[0..n]);
                    for (tmp[0..n], 0..) |s, j| ftmp[j] = @as(f32, @floatFromInt(s)) / 32768.0;
                    dc.process(ftmp[0..n]);
                    @memcpy(out[o .. o + n], ftmp[0..n]);
                    o += n;
                    n_global += n;
                    i += n;
                }
            }
        }
    }
    return .{ .samples = out, .writes = writes, .per_sample = per_sample };
}

// ---------------------------------------------------------------- the graph

/// THE GRAPH ROAD: per internal sample, the software operators, the SID's
/// register, one sample of reSID, then the bend and the mix
/// (fm.GraphVoice); the script around it — preroll, test-bit start, gate,
/// hard restart, the wave sequence, --compare — is the 2-operator road's.
/// --compare's A pass is the same graph with every connection off.
pub fn renderGraph(gpa: std.mem.Allocator, spec: Spec, g: fm.Graph) !Result {
    const os: u32 = switch (spec.oversample) {
        0, 1 => 1,
        2 => 2,
        else => 4,
    };
    const rate_in: u32 = spec.rate * os;
    var sid = try engine.Sid.init(spec.model, spec.quality, rate_in);
    defer sid.deinit();
    const rate: f64 = @floatFromInt(rate_in);
    const cps = engine.PAL_CLOCK / rate;

    const gate_n: usize = @intFromFloat(@round(@max(spec.gate_s, 0) * rate));
    const tail_n: usize = @intFromFloat(@round(@max(spec.tail_s, 0) * rate));
    const note_n = gate_n + tail_n;
    const hr_want: usize = @intFromFloat(@ceil(HR_CYCLES / cps));
    const hr_n: usize = if (tail_n > hr_want) hr_want else 0;
    const passes: usize = if (spec.compare) 2 else 1;
    const segs = spec.notes.len * passes;

    const inner = try gpa.alloc(f32, segs * note_n);
    defer gpa.free(inner);
    // the buffers fit the lowest note (s173's bass fixes)
    var low: f64 = std.math.inf(f64);
    for (spec.notes) |nt| low = @min(low, fm.noteHz(nt));
    const carrier = if (spec.op.carrier > 0) spec.op.carrier else 1;
    const ring_a = try gpa.alloc(f64, fm.bendLen(&g, rate, low));
    defer gpa.free(ring_a);
    const ring_b = try gpa.alloc(f64, fm.BEND_LEN);
    defer gpa.free(ring_b);
    const lock_a = try gpa.alloc(f64, fm.lockLen(&g, rate, low, carrier));
    defer gpa.free(lock_a);

    var dc: dust.DcBlock = .{};
    dc.config(rate_in);
    var tmp: [1024]i16 = undefined;
    var ftmp: [1024]f32 = undefined;
    var n_global: u64 = 0;
    var writes: u64 = 0;

    sid.write(0x02, @truncate(spec.pw));
    sid.write(0x03, @truncate((spec.pw >> 8) & 0x0F));
    sid.write(0x05, spec.ad);
    sid.write(0x06, spec.sr);
    sid.write(0x15, @truncate(spec.cutoff & 7));
    sid.write(0x16, @truncate((spec.cutoff >> 3) & 0xFF));
    sid.write(0x17, (spec.res << 4) | @as(u8, if (spec.filter != 0) 1 else 0));
    sid.write(0x18, (spec.filter & 0x70) | 0x0F);
    {
        var left: usize = @intFromFloat(@round(PREROLL_S * rate));
        while (left > 0) {
            const n: usize = @min(left, @as(usize, tmp.len));
            sid.render(tmp[0..n]);
            for (tmp[0..n], 0..) |smp, j| ftmp[j] = @as(f32, @floatFromInt(smp)) / 32768.0;
            dc.process(ftmp[0..n]);
            left -= n;
            n_global += n;
        }
    }

    var vm = fm.GraphVoice.init(g, rate, .{ .bend = ring_a, .lock = lock_a });
    var va = fm.GraphVoice.init(g.unmodulated(), rate, .{ .bend = ring_b, .lock = &.{} });
    var seq: ?fm.WaveSeq = if (spec.seq) |c| blk: {
        var sq: fm.WaveSeq = .{ .steps = c.steps, .len = c.len, .hz = c.hz };
        sq.per_cycle = c.ratio / carrier;
        break :blk sq;
    } else null;

    var o: usize = 0;
    for (0..segs) |k| {
        const note = spec.notes[k / passes];
        const modulated = !spec.compare or k % passes == 1;
        const v = if (modulated) &vm else &va;
        const use_seq = modulated and seq != null;
        v.noteOn(fm.noteHz(note), carrier);
        if (seq) |*sq| sq.noteOn();
        var ctrl_wave: u8 = if (use_seq) seq.?.wave(rate) else spec.wave;
        var gate: u8 = 1;
        var shadow: u32 = 0x1_0000;
        sid.write(0x05, spec.ad);
        sid.write(0x06, spec.sr);
        sid.write(0x04, 0x08 | ctrl_wave);
        sid.write(0x04, ctrl_wave | gate);

        const hr_at: usize = if (hr_n > 0 and k + 1 < segs) note_n - hr_n else note_n;
        for (0..note_n) |i| {
            if (i == gate_n) {
                gate = 0;
                sid.write(0x04, ctrl_wave);
                v.noteOff();
            }
            if (i == hr_at) {
                sid.write(0x05, 0);
                sid.write(0x06, 0);
            }
            const now: u64 = @intFromFloat(@floor(@as(f64, @floatFromInt(n_global)) * cps));
            v.ops();
            const r = v.sidReg();
            if (spec.force_writes or r != shadow) {
                sid.write(0x00, @truncate(r));
                sid.write(0x01, @truncate(r >> 8));
                shadow = r;
                writes += 2;
            }
            if (use_seq) {
                const w = seq.?.wave(rate);
                if (w != ctrl_wave) {
                    ctrl_wave = w;
                    sid.write(0x04, w | gate);
                    writes += 1;
                }
            }
            sid.render(tmp[0..1]);
            ftmp[0] = @as(f32, @floatFromInt(tmp[0])) / 32768.0;
            dc.process(ftmp[0..1]);
            inner[o] = @floatCast(v.mix(ftmp[0]));
            o += 1;
            n_global += 1;
            if (use_seq) {
                const then: u64 = @intFromFloat(@floor(@as(f64, @floatFromInt(n_global)) * cps));
                seq.?.advance(r, then - now);
            }
        }
    }

    if (os == 1) {
        const out = try gpa.alloc(f32, inner.len);
        @memcpy(out, inner);
        return .{ .samples = out, .writes = writes, .per_sample = true };
    }
    return .{ .samples = try decimate(gpa, inner, os), .writes = writes, .per_sample = true };
}

/// Down by `os` through a Blackman-windowed sinc at 0.9 of the output's
/// Nyquist, centred (no delay).
fn decimate(gpa: std.mem.Allocator, x: []const f32, os: u32) ![]f32 {
    const taps: usize = 64 * @as(usize, os) + 1;
    const h = try gpa.alloc(f64, taps);
    defer gpa.free(h);
    const fc: f64 = 0.45 / @as(f64, @floatFromInt(os));
    const mid: f64 = @floatFromInt((taps - 1) / 2);
    var sum: f64 = 0;
    for (h, 0..) |*c, j| {
        const n = @as(f64, @floatFromInt(j)) - mid;
        const sinc = if (n == 0) 2.0 * fc else @sin(2.0 * std.math.pi * fc * n) / (std.math.pi * n);
        const a = 2.0 * std.math.pi * @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(taps - 1));
        c.* = sinc * (0.42 - 0.5 * @cos(a) + 0.08 * @cos(2.0 * a));
        sum += c.*;
    }
    for (h) |*c| c.* /= sum;
    const n_out = x.len / os;
    const out = try gpa.alloc(f32, n_out);
    const half: isize = @intCast((taps - 1) / 2);
    for (out, 0..) |*y, k| {
        var acc: f64 = 0;
        const centre: isize = @intCast(k * os);
        for (h, 0..) |c, j| {
            const idx = centre + @as(isize, @intCast(j)) - half;
            if (idx >= 0 and idx < @as(isize, @intCast(x.len))) acc += c * x[@intCast(idx)];
        }
        y.* = @floatCast(acc);
    }
    return out;
}

// ------------------------------------------------------------------ tests

const t = std.testing;

fn expectSameRender(gpa: std.mem.Allocator, a: Spec, b: Spec) !void {
    const ra = try render(gpa, a);
    defer gpa.free(ra.samples);
    const rb = try render(gpa, b);
    defer gpa.free(rb.samples);
    try t.expect(ra.per_sample != rb.per_sample);
    try t.expectEqual(ra.samples.len, rb.samples.len);
    for (ra.samples, rb.samples) |x, y| try t.expectEqual(@as(u32, @bitCast(x)), @as(u32, @bitCast(y)));
}

test "fmlab: depth 0 on the per-sample road IS the plain voice, byte for byte" {
    const gpa = t.allocator;
    const notes = [_]u8{ 49, 61, 66 };
    const plain: Spec = .{ .notes = &notes, .gate_s = 0.15, .tail_s = 0.12, .op = .{ .ratio = 3.5 } };
    var forced = plain;
    forced.force_writes = true;
    try expectSameRender(gpa, plain, forced);
    // and on the other chip, through the filter, at another rate
    var plain2 = plain;
    plain2.model = .mos8580;
    plain2.filter = 0x10;
    plain2.res = 8;
    plain2.rate = 44_100;
    var forced2 = plain2;
    forced2.force_writes = true;
    try expectSameRender(gpa, plain2, forced2);
}

test "fmlab: a one-step wave sequence IS the plain voice" {
    const gpa = t.allocator;
    const notes = [_]u8{ 49, 58 };
    const plain: Spec = .{ .notes = &notes, .gate_s = 0.1, .tail_s = 0.1, .wave = 0x40, .pw = 0x300 };
    var seq = plain;
    seq.seq = .{ .len = 1, .steps = @splat(0x40) };
    try expectSameRender(gpa, plain, seq);
}

test "fmlab: --compare's A is the plain voice, its B the modulated one" {
    const gpa = t.allocator;
    const one = [_]u8{61};
    const two = [_]u8{ 61, 61 };
    var ab: Spec = .{ .notes = &one, .gate_s = 0.1, .tail_s = 0.1, .compare = true };
    ab.op.depth = 2.5;
    ab.op.ratio = 1.41;
    const r = try render(gpa, ab);
    defer gpa.free(r.samples);
    // A: the note through the plain voice, a note after it
    var plain = ab;
    plain.compare = false;
    plain.op.depth = 0;
    plain.notes = &two;
    const p = try render(gpa, plain);
    defer gpa.free(p.samples);
    try t.expectEqual(p.samples.len, r.samples.len);
    const half = r.samples.len / 2;
    for (r.samples[0..half], p.samples[0..half]) |x, y|
        try t.expectEqual(@as(u32, @bitCast(x)), @as(u32, @bitCast(y)));
    // B: not the plain voice
    var diff: f64 = 0;
    for (r.samples[half..], p.samples[half..]) |x, y| diff += @abs(@as(f64, x) - @as(f64, y));
    try t.expect(diff > 1.0);
}

test "fmlab: the graph with nothing connected IS the plain voice, byte for byte" {
    const gpa = t.allocator;
    const notes = [_]u8{ 49, 61 };
    const plain: Spec = .{ .notes = &notes, .gate_s = 0.12, .tail_s = 0.1, .wave = 0x10 };
    var graph = plain;
    graph.graph = .{};
    try expectSameRender(gpa, plain, graph);
}

test "fmlab: the graph's --compare plays every connection off, then on" {
    const gpa = t.allocator;
    const one = [_]u8{61};
    var g: fm.Graph = .{};
    g.out = .{ 1, 0, 0, 0, 0.5 };
    try g.connect(.sid, .op1, 2.0);
    try g.connect(.op2, .bend, 3.0);
    const ab: Spec = .{ .notes = &one, .gate_s = 0.1, .tail_s = 0.1, .graph = g, .compare = true };
    const r = try render(gpa, ab);
    defer gpa.free(r.samples);
    var off = ab;
    off.compare = false;
    off.graph = g.unmodulated();
    off.notes = &[_]u8{ 61, 61 };
    const p = try render(gpa, off);
    defer gpa.free(p.samples);
    const half = r.samples.len / 2;
    for (r.samples[0..half], p.samples[0..half]) |x, y|
        try t.expectEqual(@as(u32, @bitCast(x)), @as(u32, @bitCast(y)));
    var diff: f64 = 0;
    for (r.samples[half..], p.samples[half..]) |x, y| {
        try t.expect(std.math.isFinite(x));
        diff += @abs(@as(f64, x) - @as(f64, y));
    }
    try t.expect(diff > 1.0);
}

test "fmlab: oversampling keeps the length and the level" {
    const gpa = t.allocator;
    const one = [_]u8{61};
    const a: Spec = .{ .notes = &one, .gate_s = 0.2, .tail_s = 0.05, .graph = .{} };
    var b = a;
    b.oversample = 2;
    const ra = try render(gpa, a);
    defer gpa.free(ra.samples);
    const rb = try render(gpa, b);
    defer gpa.free(rb.samples);
    try t.expectEqual(ra.samples.len, rb.samples.len);
    var ea: f64 = 0;
    var eb: f64 = 0;
    for (ra.samples, rb.samples) |x, y| {
        ea += @as(f64, x) * x;
        eb += @as(f64, y) * y;
    }
    try t.expect(@abs(10.0 * std.math.log10(eb / ea)) < 1.0);
}

test "fmlab: FM moves the sound, and the writes say how" {
    const gpa = t.allocator;
    const notes = [_]u8{61};
    const plain: Spec = .{ .notes = &notes, .gate_s = 0.1, .tail_s = 0.05 };
    var fmd = plain;
    fmd.op.depth = 0.5;
    fmd.op.ratio = 2;
    const a = try render(gpa, plain);
    defer gpa.free(a.samples);
    const b = try render(gpa, fmd);
    defer gpa.free(b.samples);
    try t.expectEqual(@as(u64, 2), a.writes);
    // a write pair on (nearly) every sample of the note
    try t.expect(b.writes > (a.samples.len * 2) * 9 / 10);
    var diff: f64 = 0;
    var peak: f32 = 0;
    for (a.samples, b.samples) |x, y| {
        diff += @abs(@as(f64, x) - @as(f64, y));
        peak = @max(peak, @abs(y));
    }
    try t.expect(diff > 1.0);
    try t.expect(peak > 0.05);
}
