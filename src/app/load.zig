//! THE CPU METER — what PLAYBACK costs, measured instead of guessed.
//!
//! The number is the AUDIO CALLBACK'S LOAD: wall-clock nanoseconds spent
//! inside `sm_audio_callback` divided by the nanoseconds of audio that
//! callback produced. 100 % means the mix took exactly as long to compute
//! as it takes to play — the dropout line. It is the number a DAW's "CPU"
//! readout is, and it is the honest one for a tracker: whole-process CPU%
//! would be dominated by the UI thread's glow compositing, which is not
//! playback and does not glitch the sound when it is late.
//!
//! ONE CLOCK, THREE PLATFORMS. `std.time.Instant.now()` is
//! `CLOCK_UPTIME_RAW` on macOS (the commpage — no syscall),
//! `CLOCK_BOOTTIME` on Linux (vDSO) and `QueryPerformanceCounter` on
//! Windows. No locks, no allocation, no I/O: it obeys the audio-callback
//! rule as written, and two reads per ~5 ms callback are unmeasurable
//! against the mix itself.
//!
//! Threading: the audio thread only ever ADDS to the accumulators; the UI
//! thread reads them and keeps its own smoothing state. The pair of
//! counters is read without a lock, so a UI frame can catch `busy` from
//! after a callback and `audio` from before it — one callback's worth of
//! skew on one frame, self-correcting on the next, and cosmetic in a
//! number that is already smoothed. Same bargain as `tap.zig`.
//!
//! Pure Zig — no C imports — so `zig build test` covers the arithmetic
//! that decides what the header prints.

const std = @import("std");
const Atomic = std.atomic.Value;

/// THE LOOK KNOBS (theme.zig owns colours; these are ballistics).
/// The smoothing constant of the displayed average, per UI frame: at
/// 60 fps 0.15 settles ~80 % of a step in about 10 frames (~170 ms) —
/// fast enough to see a chip switch on, slow enough that the digits
/// are readable rather than a blur.
pub const SMOOTH: f32 = 0.15;
/// The peak-hold's decay per UI frame — a spike stays legible for
/// roughly a second, because a spike is what a click sounds like.
pub const PEAK_FALL: f32 = 0.98;
/// Three digits is the whole budget on the header row (m64, s64).
pub const MAX_SHOWN: u16 = 999;

/// What the AUDIO THREAD publishes. One instance, in device.zig.
pub const Load = struct {
    /// Nanoseconds spent inside the callback, ever.
    busy_ns: Atomic(u64) = Atomic(u64).init(0),
    /// Nanoseconds of audio produced, ever — the same clock's yardstick
    /// derived from frames, not measured, so a slow callback shows up as
    /// load rather than quietly stretching its own budget.
    audio_ns: Atomic(u64) = Atomic(u64).init(0),
    /// Worst SINGLE callback since the reader last looked, in permille of
    /// its own budget. The reader swaps it to zero.
    peak_pm: Atomic(u32) = Atomic(u32).init(0),

    /// Audio thread, first line of the callback. `null` on a platform
    /// with no usable monotonic clock — the meter then reads 0 and the
    /// callback pays nothing.
    pub inline fn begin(_: *const Load) ?std.time.Instant {
        return std.time.Instant.now() catch null;
    }

    /// Audio thread, last line of the callback.
    pub fn end(self: *Load, t0: ?std.time.Instant, frames: u32, rate: u32) void {
        const start = t0 orelse return;
        const now = std.time.Instant.now() catch return;
        if (rate == 0 or frames == 0) return;
        const busy = now.since(start);
        const audio = @as(u64, frames) * std.time.ns_per_s / rate;
        _ = self.busy_ns.fetchAdd(busy, .monotonic);
        _ = self.audio_ns.fetchAdd(audio, .monotonic);
        const pm: u32 = @intCast(@min(@as(u64, 65_535), busy * 1000 / audio));
        // the audio thread is the only writer; a reader's swap landing
        // between these two lines costs one callback's peak, never safety
        if (pm > self.peak_pm.load(.monotonic)) self.peak_pm.store(pm, .monotonic);
    }

    /// Session totals, for `--audio-test`: the average load over every
    /// callback since the device started, as a fraction.
    pub fn lifetime(self: *const Load) f32 {
        const a = self.audio_ns.load(.monotonic);
        if (a == 0) return 0;
        const b = self.busy_ns.load(.monotonic);
        return @as(f32, @floatFromInt(b)) / @as(f32, @floatFromInt(a));
    }
};

/// What the UI THREAD keeps — one per session, sampled once a frame.
pub const Meter = struct {
    seen_busy: u64 = 0,
    seen_audio: u64 = 0,
    /// Smoothed load, as a fraction (0.12 = 12 %).
    avg: f32 = 0,
    /// Decaying peak-hold of the worst single callback, same units.
    peak: f32 = 0,

    /// Read the published counters and advance the ballistics one frame.
    pub fn sample(self: *Meter, l: *Load) void {
        const busy = l.busy_ns.load(.monotonic);
        const audio = l.audio_ns.load(.monotonic);
        const pm = l.peak_pm.swap(0, .monotonic);
        self.feed(busy -| self.seen_busy, audio -| self.seen_audio, pm);
        self.seen_busy = busy;
        self.seen_audio = audio;
    }

    /// The ballistics alone — deltas in, digits out. Split from `sample`
    /// so the arithmetic the header prints is unit-testable without a
    /// sound card.
    pub fn feed(self: *Meter, busy_delta: u64, audio_delta: u64, peak_pm: u32) void {
        self.peak = @max(@as(f32, @floatFromInt(peak_pm)) / 1000.0, self.peak * PEAK_FALL);
        // no audio produced since the last look (device stopped, or a
        // frame faster than the callback): HOLD, never dive to zero —
        // a meter that flickers to 0 between callbacks reads as broken
        if (audio_delta == 0) return;
        const inst = @as(f32, @floatFromInt(busy_delta)) /
            @as(f32, @floatFromInt(audio_delta));
        self.avg += (inst - self.avg) * SMOOTH;
    }

    /// Three digits, clamped — an overrun says 130 %, because that is the
    /// fact, and only a number past 999 % is worth hiding.
    pub fn percent(self: *const Meter) u16 {
        return clampPct(self.avg);
    }

    pub fn peakPercent(self: *const Meter) u16 {
        return clampPct(self.peak);
    }
};

fn clampPct(v: f32) u16 {
    if (!(v > 0)) return 0; // also catches NaN
    const p = @round(v * 100.0);
    if (p >= @as(f32, @floatFromInt(MAX_SHOWN))) return MAX_SHOWN;
    return @intFromFloat(p);
}

// ---------------------------------------------------------------- tests

const t = std.testing;

test "load: a callback that takes a tenth of its budget reads 10%" {
    var l = Load{};
    // 512 frames at 48 kHz = 10.67 ms of audio; spend 1.067 ms on it,
    // callback after callback, the way a running device does
    const audio_ns: u64 = 512 * std.time.ns_per_s / 48000;
    var m = Meter{};
    for (0..80) |_| {
        _ = l.busy_ns.fetchAdd(audio_ns / 10, .monotonic);
        _ = l.audio_ns.fetchAdd(audio_ns, .monotonic);
        m.sample(&l); // one UI frame per callback, near enough
    }
    // the session average and the smoothed one agree once it settles
    try t.expectApproxEqAbs(@as(f32, 0.1), l.lifetime(), 0.001);
    try t.expectEqual(@as(u16, 10), m.percent());
}

test "load: an empty device reads zero, never a division by it" {
    var l = Load{};
    try t.expectEqual(@as(f32, 0), l.lifetime());
    var m = Meter{};
    for (0..10) |_| m.sample(&l);
    try t.expectEqual(@as(u16, 0), m.percent());
}

test "load: the average HOLDS across a frame with no callback in it" {
    var m = Meter{};
    for (0..60) |_| m.feed(2_000, 10_000, 0); // 20 %
    const settled = m.percent();
    try t.expect(settled >= 19 and settled <= 20);
    // three UI frames that caught no callback at all
    for (0..3) |_| m.feed(0, 0, 0);
    try t.expectEqual(settled, m.percent()); // held, not dived
}

test "load: an overrun is reported, not hidden, and stops at three digits" {
    var m = Meter{};
    for (0..200) |_| m.feed(13_000, 10_000, 0); // 130 % — a dropout
    try t.expectEqual(@as(u16, 130), m.percent());

    var over = Meter{};
    over.avg = 40.0; // 4000 %
    try t.expectEqual(MAX_SHOWN, over.percent());
}

test "load: the peak holds a single spike, then decays" {
    var m = Meter{};
    m.feed(1_000, 10_000, 800); // one callback at 80 %
    try t.expectEqual(@as(u16, 80), m.peakPercent());
    // the average is nowhere near it — that is the point of having both
    try t.expect(m.percent() < 20);
    for (0..10) |_| m.feed(1_000, 10_000, 0);
    const decayed = m.peakPercent();
    try t.expect(decayed < 80 and decayed > 40); // ~a second to fall
    for (0..300) |_| m.feed(1_000, 10_000, 0);
    try t.expect(m.peakPercent() <= 10);
}

test "load: end() converts a real span into permille of its own budget" {
    var l = Load{};
    // 1024 frames at 48 kHz = 21.33 ms of budget
    const t0 = std.time.Instant.now() catch return; // no clock: nothing to test
    l.end(t0, 1024, 48000);
    // whatever the machine did, it was FAST compared to 21 ms of audio
    try t.expect(l.audio_ns.load(.monotonic) > 21_000_000);
    try t.expect(l.busy_ns.load(.monotonic) < l.audio_ns.load(.monotonic));
    // ... and the peak was published in the same units the meter reads
    var m = Meter{};
    m.sample(&l);
    try t.expect(m.percent() < 50);
}

test "load: a device stop/start needs no rebasing" {
    // The counters are LIFETIME monotonic and nothing resets them, so a
    // stop/start (a rig switch, a graph cycle) is just a gap: the frames
    // inside it see no new audio and hold, and the first frame after it
    // differences correctly. The header draws nothing while the device
    // is down anyway — `st.audio_rate` is 0 there.
    var l = Load{};
    var m = Meter{};
    for (0..60) |_| {
        _ = l.busy_ns.fetchAdd(1_000, .monotonic);
        _ = l.audio_ns.fetchAdd(10_000, .monotonic);
        m.sample(&l);
    }
    const before = m.percent();
    for (0..30) |_| m.sample(&l); // the device is stopped: no new audio
    try t.expectEqual(before, m.percent());
    // ... and it picks straight back up at the same load
    for (0..60) |_| {
        _ = l.busy_ns.fetchAdd(1_000, .monotonic);
        _ = l.audio_ns.fetchAdd(10_000, .monotonic);
        m.sample(&l);
    }
    try t.expectEqual(before, m.percent());
}
