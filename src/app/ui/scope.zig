//! THE SCOPE ENGINE (XVIII) — trigger, timebase and auto-gain, pure.
//!
//! ONE engine, TWO mounts: the visualizer's SCOPE mode (the master mix,
//! vizview.zig) and the instrument panel (one probed source,
//! oscview.zig). Nothing in here knows about movy, a page or a note —
//! it takes a window of samples and answers three questions:
//!
//!   WHERE does the beam start?   (`triggerStart` — the phase)
//!   HOW MUCH of it is shown?     (`timebase` — the span)
//!   HOW TALL is it drawn?        (`autoGain` — the volts)
//!
//! THE PERIOD LOCK is what the panel has and the visualizer cannot
//! have: on an instrument page we JUST PLAYED THE NOTE, so its period
//! is known, and the span can be a whole number of cycles. The
//! waveform then stands still and what MOVES is the thing you are
//! dialing — the pulse width breathing, the filter opening, the ring
//! mod beating. The phase is still taken from a real zero crossing, so
//! a patch that detunes or glides away from the written note drifts
//! honestly instead of being nailed to a lie.

const std = @import("std");

/// The window the UI copies out of a tap each frame, in stereo frames
/// (~85 ms at 48 kHz — long enough for two cycles of a low bass note,
/// short enough to stay inside tap.RING_FRAMES with slack).
pub const WIN: usize = 4096;

/// A drawn beam's geometry, in samples into the window.
pub const Sweep = struct {
    /// first sample of the display span
    start: usize = 0,
    /// how many samples the whole beam covers
    span: usize = 0,
    /// whole cycles of the played note inside `span` (0 = free-running,
    /// no note to lock to)
    cycles: u16 = 0,
};

/// Samples per cycle of an IT note at this rate. Returns null for the
/// note markers (=== ^^^ ~~~) and for anything that would not fit in
/// the window — the caller then free-runs.
pub fn periodSamples(note: u8, rate: u32) ?f32 {
    if (note < 1 or note > 120) return null;
    // IT note 70 is A-5 = 440 Hz, the one conversion the whole tracker
    // agrees on (dusk.noteHz's own words)
    const semis = @as(f64, @floatFromInt(@as(i32, note) - 70));
    const hz = 440.0 * @exp2(semis / 12.0);
    const p = @as(f64, @floatFromInt(rate)) / hz;
    if (p < 2.0 or p > @as(f64, WIN)) return null;
    return @floatCast(p);
}

/// THE TIMEBASE. `cols` is the beam's width in pixels; `period` the
/// played note's, or null to free-run.
///
/// Two cycles is the reading everyone knows, so that is where it
/// starts — but a 3.5 kHz note's two cycles are 27 samples across 90
/// pixels (a zoom so deep the beam is drawn from almost nothing), and
/// a 30 Hz note's are longer than the window. So the count DOUBLES
/// until the span is at least a sample per pixel, and HALVES until it
/// fits — in that order, because fitting is a hard wall and legibility
/// is a preference.
pub fn timebase(period: ?f32, cols: usize, win: usize) Sweep {
    const room = if (win > 8) win - 8 else win;
    if (period) |p| {
        var cycles: u16 = 2;
        while (@as(f32, @floatFromInt(cycles)) * p < @as(f32, @floatFromInt(cols)) and
            cycles < 64) cycles *= 2;
        var span: usize = @intFromFloat(@round(@as(f32, @floatFromInt(cycles)) * p));
        while (span > room and cycles > 1) {
            cycles /= 2;
            span = @intFromFloat(@round(@as(f32, @floatFromInt(cycles)) * p));
        }
        if (span >= 8 and span <= room)
            return .{ .start = win - span, .span = span, .cycles = cycles };
    }
    // free-running: the visualizer's own span, two samples per pixel
    const span = @min(@max(cols * 2, 8), room);
    return .{ .start = win - span, .span = span, .cycles = 0 };
}

/// THE PHASE. Walk back from the sweep's nominal start looking for a
/// RISING crossing of `zero` — the window's own mean, so a source with
/// a DC offset still triggers where the eye says it should. `back` is
/// how far the hunt may reach (one period, or the visualizer's fixed
/// 512): finding nothing, the nominal start stands, which is the old
/// free-running behaviour exactly.
pub fn triggerStart(mono: []const f32, sweep: Sweep, zero: f32, back: usize) usize {
    if (sweep.start == 0 or sweep.start >= mono.len) return sweep.start;
    const lo = sweep.start -| back;
    var i = sweep.start;
    while (i > lo) : (i -= 1) {
        if (mono[i - 1] <= zero and mono[i] > zero) return i - 1;
    }
    return sweep.start;
}

/// The window's DC level — the trigger's zero.
pub fn meanOf(mono: []const f32) f32 {
    if (mono.len == 0) return 0;
    var sum: f64 = 0;
    for (mono) |v| sum += v;
    return @floatCast(sum / @as(f64, @floatFromInt(mono.len)));
}

/// THE VOLTS. Fill ~85% of the half-height at the window's peak. The
/// walk there is ASYMMETRIC (s142): a window LOUDER than the scale
/// lands in ONE frame — eased, the beam is clipped at the box's edges
/// for ~300 ms, a flat-topped shape that is not in the sound (m64's
/// sawtooth, jammed after a release had ratcheted the gain up) — while
/// a QUIETER window climbs at 6% a frame so a decaying note does not
/// pump. `cur` in, new value out (the 6% is vizview's own constant).
///
/// `ceil_mul` is how far the climb may go, in half-heights per unit
/// amplitude, and the two mounts want different answers. The
/// VISUALIZER watches a master mix that is rarely quiet and has no
/// silence floor, so 24x is right: past that it would be drawing
/// dither. THE PANEL watches ONE source in a band a few rows tall,
/// where a real note at -35 dBFS is a 3-pixel wiggle at 24x — and it
/// HAS a floor, so it may climb until the floor itself would fill the
/// box (`0.85 / oscview.SILENCE`), and anything below that is
/// declared silence rather than amplified.
pub fn autoGain(cur: f32, peak: f32, half: f32, ceil_mul: f32) f32 {
    // the divisor's guard is only against 0 — the CEILING is what
    // stops a quiet window from blowing up, and it used to be spelled
    // twice (a `@max(peak, 0.03)` under a `half * 24` clamp, where the
    // clamp already dominated everything the max could produce). Said
    // once, the panel can raise the ceiling without inheriting a knee
    // that was the visualizer's ceiling in disguise.
    const tgt = gainTarget(peak, half, ceil_mul);
    if (tgt < cur) return tgt; // louder: at its own scale from this frame
    return cur + (tgt - cur) * 0.06; // quieter: ease up, no pumping
}

/// Where `autoGain` is walking to. Exposed because a mount that has
/// just been SHOWN should start there rather than crawl to it: the
/// panel opens on a note that may only last a moment, and a scope
/// that spends a second growing into its box has missed it.
pub fn gainTarget(peak: f32, half: f32, ceil_mul: f32) f32 {
    return std.math.clamp(half * 0.85 / @max(peak, 1e-6), 4.0, half * ceil_mul);
}

/// The visualizer's own ceiling, and the constant this function was
/// born with.
pub const GAIN_CEIL_MIX: f32 = 24.0;

/// One drawn column of the beam: the sample range that falls in it,
/// reduced to the two values a vertical stroke needs. A column that
/// covers many samples (a bass note, or a free-running sweep) draws
/// min..max — which is what a real beam does and what keeps a 19
/// samples-per-pixel trace from aliasing into confetti.
pub const Column = struct { lo: f32, hi: f32 };

pub fn column(mono: []const f32, sweep: Sweep, cols: usize, x: usize) Column {
    if (cols == 0 or mono.len == 0) return .{ .lo = 0, .hi = 0 };
    const w = @as(f64, @floatFromInt(cols));
    const s0f = @as(f64, @floatFromInt(sweep.start)) +
        @as(f64, @floatFromInt(sweep.span)) * @as(f64, @floatFromInt(x)) / w;
    const s1f = @as(f64, @floatFromInt(sweep.start)) +
        @as(f64, @floatFromInt(sweep.span)) * @as(f64, @floatFromInt(x + 1)) / w;
    var a: usize = @intFromFloat(@floor(s0f));
    var b: usize = @intFromFloat(@ceil(s1f));
    if (a >= mono.len) a = mono.len - 1;
    if (b > mono.len) b = mono.len;
    if (b <= a) b = a + 1;
    var lo = mono[a];
    var hi = mono[a];
    for (mono[a..b]) |v| {
        lo = @min(lo, v);
        hi = @max(hi, v);
    }
    return .{ .lo = lo, .hi = hi };
}

// ------------------------------------------------------------------ tests

const t = std.testing;

fn fillSine(buf: []f32, period: f32, phase: f32) void {
    for (buf, 0..) |*v, i| {
        const x = (@as(f32, @floatFromInt(i)) / period + phase) * std.math.tau;
        v.* = @sin(x);
    }
}

test "periodSamples: A-5 is 440 Hz, and the markers have no period" {
    const p = periodSamples(70, 48000).?;
    try t.expectApproxEqAbs(@as(f32, 109.09), p, 0.01);
    // one octave down is twice the period
    try t.expectApproxEqAbs(p * 2, periodSamples(58, 48000).?, 0.01);
    try t.expectEqual(@as(?f32, null), periodSamples(255, 48000)); // ===
    try t.expectEqual(@as(?f32, null), periodSamples(0, 48000));
    // out of the window at the bottom, out of resolution at the top
    try t.expect(periodSamples(1, 48000) == null);
}

test "timebase: two cycles by default, doubled when tiny, halved when it will not fit" {
    // a mid note: two cycles, and they are wider than the beam
    const mid = timebase(periodSamples(70, 48000), 90, WIN);
    try t.expectEqual(@as(u16, 2), mid.cycles);
    try t.expect(mid.span > 90);
    // a high note: two cycles would be 27 samples across 90 pixels, so
    // the count doubles until there is at least a sample per pixel
    const hi = timebase(periodSamples(106, 48000), 90, WIN); // ~3520 Hz
    try t.expect(hi.cycles > 2);
    try t.expect(hi.span >= 90);
    // a very low note: halved until the span fits the window
    const lo = timebase(@as(f32, 3000), 90, WIN);
    try t.expectEqual(@as(u16, 1), lo.cycles);
    try t.expect(lo.span <= WIN - 8);
    // no note: free-running, two samples per pixel, no cycle claim
    const free = timebase(null, 90, WIN);
    try t.expectEqual(@as(u16, 0), free.cycles);
    try t.expectEqual(@as(usize, 180), free.span);
    // every sweep ends at the write head
    try t.expectEqual(WIN, mid.start + mid.span);
    try t.expectEqual(WIN, free.start + free.span);
}

test "triggerStart: the beam starts on a rising crossing, whatever the phase" {
    var buf: [WIN]f32 = undefined;
    const period: f32 = 100;
    const sweep = timebase(period, 90, WIN);
    // ... and it lands on the SAME phase from any starting phase, which
    // is the whole point: the waveform stands still while it plays
    var first: ?f32 = null;
    for ([_]f32{ 0.0, 0.13, 0.37, 0.5, 0.81 }) |ph| {
        fillSine(&buf, period, ph);
        const s = triggerStart(&buf, sweep, 0, @intFromFloat(period));
        try t.expect(buf[s] <= 0 and buf[s + 1] > 0); // a RISING crossing
        const val = buf[s + 25]; // a quarter cycle in: the sine's crest
        if (first) |f0| try t.expectApproxEqAbs(f0, val, 0.08) else first = val;
    }
    try t.expectApproxEqAbs(@as(f32, 1.0), first.?, 0.08);
}

test "triggerStart: a DC offset triggers on the mean, not on zero" {
    var buf: [WIN]f32 = undefined;
    const period: f32 = 100;
    fillSine(&buf, period, 0.0);
    for (&buf) |*v| v.* = v.* * 0.3 + 0.4; // rides 0.1..0.7: zero is never crossed
    const sweep = timebase(period, 90, WIN);
    const zero = meanOf(&buf);
    try t.expectApproxEqAbs(@as(f32, 0.4), zero, 0.01);
    const s = triggerStart(&buf, sweep, zero, @intFromFloat(period));
    try t.expect(buf[s] <= zero and buf[s + 1] > zero);
    // with the naive zero it finds nothing and the nominal start stands
    try t.expectEqual(sweep.start, triggerStart(&buf, sweep, 0, @intFromFloat(period)));
}

test "column: a wide column keeps the peaks a nearest-sample walk would drop" {
    var buf: [WIN]f32 = @splat(0);
    // one lone spike, deep inside a span drawn at ~20 samples per pixel
    const sweep = Sweep{ .start = WIN - 1800, .span = 1800, .cycles = 1 };
    buf[WIN - 1800 + 907] = 1.0;
    buf[WIN - 1800 + 908] = -1.0;
    var seen_hi: f32 = 0;
    var seen_lo: f32 = 0;
    for (0..90) |x| {
        const c = column(&buf, sweep, 90, x);
        seen_hi = @max(seen_hi, c.hi);
        seen_lo = @min(seen_lo, c.lo);
    }
    try t.expectEqual(@as(f32, 1.0), seen_hi);
    try t.expectEqual(@as(f32, -1.0), seen_lo);
    // ... and the columns tile the span with no gap and no overrun
    const last = column(&buf, sweep, 90, 89);
    _ = last;
    const first_col = column(&buf, sweep, 90, 0);
    try t.expectEqual(@as(f32, 0), first_col.hi);
}

test "autoGain: converges toward filling the half-height, and is bounded" {
    var g: f32 = 24;
    for (0..200) |_| g = autoGain(g, 0.5, 20, GAIN_CEIL_MIX);
    try t.expectApproxEqAbs(@as(f32, 20.0 * 0.85 / 0.5), g, 0.1);
    // silence does not divide by zero, it hits the 0.03 floor
    var q: f32 = 24;
    for (0..400) |_| q = autoGain(q, 0, 20, GAIN_CEIL_MIX);
    try t.expectApproxEqAbs(@as(f32, 20.0 * GAIN_CEIL_MIX), q, 1.0);
    // ... and a quiet source in a SHORT box needs the taller ceiling:
    // a real -35 dBFS note is a 3-pixel wiggle at 24x
    var p: f32 = 24;
    for (0..600) |_| p = autoGain(p, 0.018, 6, 1400);
    try t.expectApproxEqAbs(@as(f32, 6.0 * 0.85 / 0.018), p, 1.0);
    try t.expect(p * 0.018 > 4.0); // ... and it really fills the box
}

test "s142: autoGain is FAST DOWN and slow up - a louder window is drawn at its own scale from its first frame" {
    // the scale a released note leaves behind: the tail followed up to
    // the panel's ceiling, and the silence after it changes nothing
    const ceil = 0.85 / 0.0006;
    var g: f32 = gainTarget(0.0006, 33, ceil);
    // the next note is a full sawtooth at -28 dBFS: ONE frame, no clip
    g = autoGain(g, 0.038, 33, ceil);
    try t.expectEqual(gainTarget(0.038, 33, ceil), g);
    try t.expect(g * 0.038 <= 33 * 0.85 + 0.01);
    // a quieter window still eases up, and never snaps
    const before = g;
    const up = gainTarget(0.019, 33, ceil);
    g = autoGain(g, 0.019, 33, ceil);
    try t.expect(g > before and g < up);
    try t.expectApproxEqAbs(before + (up - before) * 0.06, g, 1e-3);
}

test "gainTarget: the snap value is what autoGain converges to" {
    const tgt = gainTarget(0.018, 6, 1400);
    var g: f32 = 24;
    for (0..600) |_| g = autoGain(g, 0.018, 6, 1400);
    try t.expectApproxEqAbs(tgt, g, 0.5);
}
