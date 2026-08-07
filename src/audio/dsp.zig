//! DUET's room DSP — the mixer's audio-side stages (docs/DESIGN.md M17).
//!
//! THE OWNERSHIP LINE: the song's numbers (chan_vol/chan_pan/mute) never
//! pass through here — the player applies them as it always has. This
//! file is the ROOM: the IT-SUM fader, the per-chip faders, the MASTER
//! chain, and (I.3c) every EQ. All of it lives in the `.zon`, speaks dB,
//! and is BORN BYPASSED.
//!
//! THE TRANSPARENCY RULE: bypass = the literal old code path. Byte
//! identity is an ORDER-OF-ADDITIONS fact (float addition is not
//! associative), so a bypassed stage is not "identity math", it is the
//! indirection not taken. Consumers (player: IT sum · engine: chips ·
//! the master chain) each branch to their pre-mixer loop when their
//! stage is off; a VIRGIN room therefore renders byte-identical to a
//! build that never heard of the mixer — pinned by a player test.
//!
//! PARAMETER TRAVEL is `chan_setup_gen`'s pattern, verbatim: the UI owns
//! a `Room`, writes fields, THEN bumps a generation atomic with
//! `.release`; each audio-side consumer holds a pointer + its own `seen`
//! and copies what it needs at render start under `.acquire`. No locks,
//! no allocations, nothing here touches C — this file tests in the pure
//! player root.

const std = @import("std");

pub const MAX_CHIPS = 4; // mirrors engine.MAX_SIDS (rig re-states it too)
pub const MAX_CHANNELS = 64; // mirrors itf.MAX_CHANNELS (rig's rule)

/// Frames per DSP slice: a strip/sum buffer's capacity. Spans longer
/// than this are sliced by the routing loops; the BYPASSED paths are
/// never sliced (they are the old code, untouched).
pub const SPAN_FRAMES = 4096;

// ------------------------------------------------------------ the state

/// One fader: born bypassed. `on` is a real switch, not db==0 — an
/// ACTIVE fader at 0 dB still routes through its buffer (same sound,
/// different bytes), which is exactly why bypass exists as a state.
pub const Fader = struct {
    on: bool = false,
    db: f32 = 0,
};

/// One 3-band EQ's KNOBS (the `.zon`/editor shape). The audio-side
/// processor is `Eq3` below; `config` carries knobs -> coefficients.
pub const Eq = struct {
    on: bool = false,
    lo_db: f32 = 0,
    mid_db: f32 = 0,
    hi_db: f32 = 0,

    pub fn virgin(self: *const Eq) bool {
        return !self.on and self.lo_db == 0 and self.mid_db == 0 and
            self.hi_db == 0;
    }
};

/// A room strip's knobs (IT-SUM, one chip, or MASTER).
pub const Strip = struct {
    fader: Fader = .{},
    eq: Eq = .{},

    pub fn virgin(self: *const Strip) bool {
        return !self.fader.on and self.fader.db == 0 and self.eq.virgin();
    }
};

/// THE ROOM — everything the mixer owns (the `.zon`'s `.mixer` block).
/// The UI is the only writer; audio-side consumers copy via generation.
pub const Room = struct {
    it_sum: Strip = .{},
    chips: [MAX_CHIPS]Strip = @splat(.{}),
    master: Strip = .{},
    /// Per-IT-channel EQ (the console's left half). Sparse in the
    /// `.zon`; indices are CHANNELS (the fixed home — parked channels
    /// keep their entries, SD channels 52..63 never get one).
    chan_eq: [MAX_CHANNELS]Eq = @splat(.{}),

    pub fn virgin(self: *const Room) bool {
        if (!self.it_sum.virgin() or !self.master.virgin()) return false;
        for (&self.chips) |*c| {
            if (!c.virgin()) return false;
        }
        for (&self.chan_eq) |*e| {
            if (!e.virgin()) return false;
        }
        return true;
    }
};

// ------------------------------------------------------------ the math

pub fn dbToLin(db: f32) f32 {
    return std.math.pow(f32, 10.0, db / 20.0);
}

/// The ~1 ms declick ramp `mixVoice` uses for voice gains, as a helper
/// the fader stages share: step `cur` toward `tgt` per FRAME, clamped.
pub const GainRamp = struct {
    cur: f32 = 1.0,

    /// Scale `buf` (interleaved stereo) in place, ramping toward `tgt`.
    pub fn apply(self: *GainRamp, buf: []f32, tgt: f32, rate: u32) void {
        const frames = buf.len / 2;
        const ramp_frames: f32 = @floatFromInt(@max(rate / 1000, 1));
        const d = (tgt - self.cur) / ramp_frames;
        var g = self.cur;
        var i: usize = 0;
        while (i < frames) : (i += 1) {
            if (g != tgt) {
                g += d;
                if ((d > 0 and g > tgt) or (d < 0 and g < tgt)) g = tgt;
            }
            buf[i * 2] *= g;
            buf[i * 2 + 1] *= g;
        }
        self.cur = g;
    }

    /// Snap to the target (offline render start, wire time): no ramp
    /// memory from a previous life.
    pub fn snap(self: *GainRamp, tgt: f32) void {
        self.cur = tgt;
    }
};

// ------------------------------------------------------------- the EQ
//
// Fixed bands, gain only (M17): RBJ cookbook biquads, coefficients
// computed in f64 and stored f32, state in f32, denormals flushed at
// span ends. The frequencies are NAMED KNOBS (the theme.zig
// convention); sweepable mid / adjustable Q is I.3f shelf material.

pub const EQ_LO_HZ: f64 = 120.0; // LOW shelf corner
pub const EQ_MID_HZ: f64 = 1200.0; // MID peak centre
pub const EQ_MID_Q: f64 = 0.7; // MID peak width
pub const EQ_HI_HZ: f64 = 8000.0; // HIGH shelf corner
pub const EQ_DB_RAIL: f32 = 12.0; // every band clamps to +-this
pub const EQ_STEP: f32 = 1.0; // the console's fine nudge
pub const EQ_STEP_COARSE: f32 = 3.0; // SHIFT+UP/DOWN

/// Normalized biquad coefficients (a0 divided out). The constructors
/// are the RBJ Audio EQ Cookbook formulas, shelf slope S = 1.
pub const BiquadCoef = struct {
    b0: f32 = 1,
    b1: f32 = 0,
    b2: f32 = 0,
    a1: f32 = 0,
    a2: f32 = 0,

    fn norm(b0: f64, b1: f64, b2: f64, a0: f64, a1: f64, a2: f64) BiquadCoef {
        return .{
            .b0 = @floatCast(b0 / a0),
            .b1 = @floatCast(b1 / a0),
            .b2 = @floatCast(b2 / a0),
            .a1 = @floatCast(a1 / a0),
            .a2 = @floatCast(a2 / a0),
        };
    }

    pub fn lowShelf(rate: f64, f0: f64, db: f64) BiquadCoef {
        const amp = std.math.pow(f64, 10.0, db / 40.0);
        const w0 = 2.0 * std.math.pi * f0 / rate;
        const cw = @cos(w0);
        const alpha = @sin(w0) / 2.0 * @sqrt(2.0);
        const sq = 2.0 * @sqrt(amp) * alpha;
        return norm(
            amp * ((amp + 1) - (amp - 1) * cw + sq),
            2 * amp * ((amp - 1) - (amp + 1) * cw),
            amp * ((amp + 1) - (amp - 1) * cw - sq),
            (amp + 1) + (amp - 1) * cw + sq,
            -2 * ((amp - 1) + (amp + 1) * cw),
            (amp + 1) + (amp - 1) * cw - sq,
        );
    }

    pub fn peak(rate: f64, f0: f64, q: f64, db: f64) BiquadCoef {
        const amp = std.math.pow(f64, 10.0, db / 40.0);
        const w0 = 2.0 * std.math.pi * f0 / rate;
        const cw = @cos(w0);
        const alpha = @sin(w0) / (2.0 * q);
        return norm(
            1 + alpha * amp,
            -2 * cw,
            1 - alpha * amp,
            1 + alpha / amp,
            -2 * cw,
            1 - alpha / amp,
        );
    }

    pub fn highShelf(rate: f64, f0: f64, db: f64) BiquadCoef {
        const amp = std.math.pow(f64, 10.0, db / 40.0);
        const w0 = 2.0 * std.math.pi * f0 / rate;
        const cw = @cos(w0);
        const alpha = @sin(w0) / 2.0 * @sqrt(2.0);
        const sq = 2.0 * @sqrt(amp) * alpha;
        return norm(
            amp * ((amp + 1) + (amp - 1) * cw + sq),
            -2 * amp * ((amp - 1) + (amp + 1) * cw),
            amp * ((amp + 1) + (amp - 1) * cw - sq),
            (amp + 1) - (amp - 1) * cw + sq,
            2 * ((amp - 1) - (amp + 1) * cw),
            (amp + 1) - (amp - 1) * cw - sq,
        );
    }
};

/// A biquad's per-lane state hits exact zero once the ring-down falls
/// below this — flushed at span ends so a silent tail never parks the
/// state in denormal territory (an x86 stall; free insurance on ARM).
/// -400 dB: three hundred dB under anything audible.
const FLUSH_FLOOR: f32 = 1e-20;

fn flushTiny(v: f32) f32 {
    return if (@abs(v) < FLUSH_FLOOR) 0 else v;
}

/// One biquad: coefficients + transposed direct form II state for up
/// to two lanes (stereo; mono uses lane 0). Coefficient swaps keep the
/// state — zeroing on a knob move would click.
pub const Biquad = struct {
    c: BiquadCoef = .{},
    z1: [2]f32 = .{ 0, 0 },
    z2: [2]f32 = .{ 0, 0 },

    pub fn reset(self: *Biquad) void {
        self.z1 = .{ 0, 0 };
        self.z2 = .{ 0, 0 };
    }

    /// Interleaved stereo, in place.
    pub fn processStereo(self: *Biquad, buf: []f32) void {
        const c = self.c;
        var z1l = self.z1[0];
        var z2l = self.z2[0];
        var z1r = self.z1[1];
        var z2r = self.z2[1];
        var i: usize = 0;
        while (i + 1 < buf.len) : (i += 2) {
            const xl = buf[i];
            const yl = c.b0 * xl + z1l;
            z1l = c.b1 * xl - c.a1 * yl + z2l;
            z2l = c.b2 * xl - c.a2 * yl;
            buf[i] = yl;
            const xr = buf[i + 1];
            const yr = c.b0 * xr + z1r;
            z1r = c.b1 * xr - c.a1 * yr + z2r;
            z2r = c.b2 * xr - c.a2 * yr;
            buf[i + 1] = yr;
        }
        self.z1[0] = flushTiny(z1l);
        self.z2[0] = flushTiny(z2l);
        self.z1[1] = flushTiny(z1r);
        self.z2[1] = flushTiny(z2r);
    }

    /// Mono lane 0, in place (the chip stage: EQ before pan is half
    /// the cost and the honest model — the chip is a mono source).
    pub fn processMono(self: *Biquad, buf: []f32) void {
        const c = self.c;
        var z1 = self.z1[0];
        var z2 = self.z2[0];
        for (buf) |*s| {
            const x = s.*;
            const y = c.b0 * x + z1;
            z1 = c.b1 * x - c.a1 * y + z2;
            z2 = c.b2 * x - c.a2 * y;
            s.* = y;
        }
        self.z1[0] = flushTiny(z1);
        self.z2[0] = flushTiny(z2);
    }
};

/// A strip's 3-band EQ processor — the audio-side twin of the `Eq`
/// knobs. `config` runs at span boundaries under the generation
/// pattern: coefficients recompute ONLY when a dB moved (never per
/// sample), state survives knob moves, and ARMING from off zeroes it —
/// the stage was not audible before, so nothing rang into it (and
/// offline renders stay deterministic, the ramp-snap argument).
pub const Eq3 = struct {
    on: bool = false,
    lo: Biquad = .{},
    mid: Biquad = .{},
    hi: Biquad = .{},
    cached: Eq = .{},
    configured: bool = false,

    pub fn config(self: *Eq3, rate: u32, k: *const Eq) void {
        const was_on = self.on;
        self.on = k.on;
        if (!self.configured or k.lo_db != self.cached.lo_db or
            k.mid_db != self.cached.mid_db or k.hi_db != self.cached.hi_db)
        {
            const r: f64 = @floatFromInt(rate);
            self.lo.c = BiquadCoef.lowShelf(r, EQ_LO_HZ, k.lo_db);
            self.mid.c = BiquadCoef.peak(r, EQ_MID_HZ, EQ_MID_Q, k.mid_db);
            self.hi.c = BiquadCoef.highShelf(r, EQ_HI_HZ, k.hi_db);
            self.cached = k.*;
            self.configured = true;
        }
        if (!was_on and self.on) self.resetState();
    }

    /// Zero the ring state (host resets: restart, resetAll, arming).
    pub fn resetState(self: *Eq3) void {
        self.lo.reset();
        self.mid.reset();
        self.hi.reset();
    }

    pub fn processStereo(self: *Eq3, buf: []f32) void {
        self.lo.processStereo(buf);
        self.mid.processStereo(buf);
        self.hi.processStereo(buf);
    }

    pub fn processMono(self: *Eq3, buf: []f32) void {
        self.lo.processMono(buf);
        self.mid.processMono(buf);
        self.hi.processMono(buf);
    }
};

// ------------------------------------------------------- the master chain

/// The MASTER strip's audio side: works IN PLACE on the final bus, and
/// is invoked by the two owners of a full mix — the live callback
/// (before the tap, so the viz sees post-master audio) and `runRender`.
/// The chain is EQ then fader (M17's signal path); the
/// compressor/limiter join in I.3e. Every stage born bypassed.
pub const MasterChain = struct {
    room: ?*const Room = null,
    room_gen: ?*const std.atomic.Value(u32) = null,
    seen: u32 = std.math.maxInt(u32),
    rate: u32 = 48000,

    on: bool = false,
    tgt: f32 = 1.0,
    ramp: GainRamp = .{},
    eq: Eq3 = .{},

    pub fn wire(
        self: *MasterChain,
        room: *const Room,
        gen: *const std.atomic.Value(u32),
        rate: u32,
    ) void {
        self.room = room;
        self.room_gen = gen;
        self.rate = rate;
        self.seen = std.math.maxInt(u32);
    }

    /// Zero the DSP state (offline render start): deterministic runs.
    pub fn reset(self: *MasterChain) void {
        self.seen = std.math.maxInt(u32);
        self.on = false;
        self.tgt = 1.0;
        self.ramp = .{};
        self.eq = .{};
    }

    pub fn process(self: *MasterChain, out: []f32) void {
        if (self.room_gen) |g| {
            const gen = g.load(.acquire);
            if (gen != self.seen) {
                self.seen = gen;
                const m = &self.room.?.master;
                const was_on = self.on;
                self.on = m.fader.on;
                self.tgt = dbToLin(m.fader.db);
                // arming the stage starts it AT its target — the fader
                // was not audible before, so there is nothing to ramp
                // from (and offline renders stay deterministic)
                if (!was_on and self.on) self.ramp.snap(self.tgt);
                self.eq.config(self.rate, &m.eq);
            }
        }
        // EQ before the fader (the signal path); with both stages
        // bypassed the buffer is never touched — the old path
        if (self.eq.on) self.eq.processStereo(out);
        if (!self.on) return;
        self.ramp.apply(out, self.tgt, self.rate);
    }
};

// ---------------------------------------------------------------- tests

/// |H(e^jw)| straight from the coefficients — the tests judge the
/// FILTER, not a rendering of it.
fn magAt(c: BiquadCoef, w: f64) f64 {
    const b0: f64 = c.b0;
    const b1: f64 = c.b1;
    const b2: f64 = c.b2;
    const a1: f64 = c.a1;
    const a2: f64 = c.a2;
    const c1 = @cos(w);
    const s1 = @sin(w);
    const c2 = @cos(2 * w);
    const s2 = @sin(2 * w);
    const nr = b0 + b1 * c1 + b2 * c2;
    const ni = -(b1 * s1 + b2 * s2);
    const dr = 1 + a1 * c1 + a2 * c2;
    const di = -(a1 * s1 + a2 * s2);
    return @sqrt((nr * nr + ni * ni) / (dr * dr + di * di));
}

test "biquad coefficients: each band delivers its dB where it promises" {
    const w_ny = std.math.pi;
    // LOW shelf +6: the shelf at DC, unity at the top
    const lo = BiquadCoef.lowShelf(48000, EQ_LO_HZ, 6.0);
    try std.testing.expectApproxEqRel(@as(f64, 1.9953), magAt(lo, 0.0001), 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), magAt(lo, w_ny), 0.01);
    // HIGH shelf -12: unity at DC, the cut at the top
    const hi = BiquadCoef.highShelf(48000, EQ_HI_HZ, -12.0);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), magAt(hi, 0.0001), 0.01);
    try std.testing.expectApproxEqRel(@as(f64, 0.2512), magAt(hi, w_ny), 0.01);
    // MID peak +9: the gain AT the centre, unity at both ends
    const w0 = 2.0 * std.math.pi * EQ_MID_HZ / 48000.0;
    const mid = BiquadCoef.peak(48000, EQ_MID_HZ, EQ_MID_Q, 9.0);
    try std.testing.expectApproxEqRel(@as(f64, 2.8184), magAt(mid, w0), 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), magAt(mid, 0.0001), 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), magAt(mid, w_ny), 0.02);
}

test "a 0 dB band is EXACT identity — impulse in, impulse out, zero state" {
    // b/a numerators are equal at 0 dB, so after the shared a0 divide
    // the forms cancel bitwise: y = x with the state parked at zero.
    // (An armed EQ dialed flat still ROUTES — bytes move because the
    // additions reorder — but the filter itself must not color it.)
    inline for (.{
        BiquadCoef.lowShelf(48000, EQ_LO_HZ, 0.0),
        BiquadCoef.peak(48000, EQ_MID_HZ, EQ_MID_Q, 0.0),
        BiquadCoef.highShelf(48000, EQ_HI_HZ, 0.0),
    }) |c| {
        var bq = Biquad{ .c = c };
        var buf: [64]f32 = @splat(0);
        buf[0] = 1.0;
        buf[1] = 1.0;
        buf[10] = -0.5;
        var ref: [64]f32 = undefined;
        @memcpy(&ref, &buf);
        bq.processStereo(&buf);
        try std.testing.expectEqualSlices(f32, &ref, &buf);
        try std.testing.expectEqual(@as(f32, 0), bq.z1[0]);
        try std.testing.expectEqual(@as(f32, 0), bq.z2[0]);
    }
}

test "a boosted biquad is stable and rings down to EXACT zero (denormal flush)" {
    var bq = Biquad{ .c = BiquadCoef.peak(48000, EQ_MID_HZ, EQ_MID_Q, 12.0) };
    var buf: [4096]f32 = @splat(0);
    buf[0] = 1.0;
    bq.processMono(&buf);
    var tail: f32 = 0;
    for (buf[3000..]) |s| tail = @max(tail, @abs(s));
    try std.testing.expect(tail < 1e-6); // decayed, not diverged
    // a second silent span carries the ring-down under the flush floor
    var quiet: [4096]f32 = @splat(0);
    bq.processMono(&quiet);
    try std.testing.expectEqual(@as(f32, 0), bq.z1[0]);
    try std.testing.expectEqual(@as(f32, 0), bq.z2[0]);
}

test "stereo lanes are independent: a left impulse never leaks right" {
    var bq = Biquad{ .c = BiquadCoef.lowShelf(48000, EQ_LO_HZ, 12.0) };
    var buf: [256]f32 = @splat(0);
    buf[0] = 1.0; // L impulse only
    bq.processStereo(&buf);
    var i: usize = 1;
    while (i < buf.len) : (i += 2) {
        try std.testing.expectEqual(@as(f32, 0), buf[i]);
    }
    try std.testing.expect(buf[2] != 0); // ...while L rings
}

test "Eq3.config: state survives a knob move, zeroes on ARM" {
    var eq = Eq3{};
    var k = Eq{ .on = true, .lo_db = 6.0 };
    eq.config(48000, &k);
    var buf: [64]f32 = @splat(0.5);
    eq.processStereo(&buf);
    try std.testing.expect(eq.lo.z1[0] != 0); // signal rang the state
    // a knob MOVE while on keeps the ring (zeroing would click)
    k.lo_db = 3.0;
    eq.config(48000, &k);
    try std.testing.expect(eq.lo.z1[0] != 0);
    // off, then ARM again: the stage was silent, the state starts clean
    k.on = false;
    eq.config(48000, &k);
    k.on = true;
    eq.config(48000, &k);
    try std.testing.expectEqual(@as(f32, 0), eq.lo.z1[0]);
}

test "Eq3: the rendered tone matches the transfer function, band by band" {
    var eq = Eq3{};
    const k = Eq{ .on = true, .lo_db = 12.0 };
    eq.config(48000, &k);
    // a low tone under the shelf vs a high one far above it: the RMS
    // out of processMono must equal |H| straight off the coefficients
    // (ties the TDF2 loop to the cookbook math), and the musical claim
    // holds — the low tone grows a lot, the high one stays put
    const cases = [_]struct { hz: f64, floor: f64, ceil: f64 }{
        .{ .hz = 50.0, .floor = 2.5, .ceil = 4.0 },
        .{ .hz = 12000.0, .floor = 0.98, .ceil = 1.02 },
    };
    for (cases) |cs| {
        const w = 2.0 * std.math.pi * cs.hz / 48000.0;
        const want = magAt(eq.lo.c, w) * magAt(eq.mid.c, w) * magAt(eq.hi.c, w);
        var sig: [48000]f32 = undefined;
        for (&sig, 0..) |*s, i| s.* = @floatCast(
            @sin(2.0 * std.math.pi * cs.hz * @as(f64, @floatFromInt(i)) / 48000.0),
        );
        eq.resetState();
        eq.processMono(&sig);
        var acc: f64 = 0;
        for (sig[24000..]) |s| acc += @as(f64, s) * s; // settled half
        const rms = @sqrt(acc / 24000.0);
        try std.testing.expectApproxEqRel(want * 0.7071, rms, 0.03);
        try std.testing.expect(want >= cs.floor and want <= cs.ceil);
    }
}

test "master chain: the EQ stage engages before the fader and bypasses clean" {
    var room: Room = .{};
    var gen = std.atomic.Value(u32).init(1);
    var mc: MasterChain = .{};
    mc.wire(&room, &gen, 48000);
    var buf: [64]f32 = @splat(0);
    buf[0] = 1.0;
    var ref: [64]f32 = undefined;
    @memcpy(&ref, &buf);
    mc.process(&buf); // virgin: untouched, byte for byte
    try std.testing.expectEqualSlices(f32, &ref, &buf);
    room.master.eq = .{ .on = true, .hi_db = -12.0 };
    _ = gen.fetchAdd(1, .release);
    mc.process(&buf); // armed EQ, fader still bypassed: colored
    try std.testing.expect(buf[0] != ref[0]);
}

test "dbToLin: 0 dB is exactly unity, -6 dB is half-ish, +6 doubles" {
    try std.testing.expectEqual(@as(f32, 1.0), dbToLin(0));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5012), dbToLin(-6), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.9953), dbToLin(6), 0.001);
}

test "a virgin room knows it is virgin, and one knob ends that" {
    var r: Room = .{};
    try std.testing.expect(r.virgin());
    r.chips[2].fader.db = -3.0; // dialed but still bypassed: NOT virgin
    try std.testing.expect(!r.virgin()); // (the dialed value must save)
    r.chips[2].fader.db = 0;
    try std.testing.expect(r.virgin());
    r.chan_eq[3].on = true;
    try std.testing.expect(!r.virgin());
}

test "master chain: bypassed leaves the buffer untouched, byte for byte" {
    var room: Room = .{};
    var gen = std.atomic.Value(u32).init(1);
    var mc: MasterChain = .{};
    mc.wire(&room, &gen, 48000);
    var buf: [64]f32 = undefined;
    for (&buf, 0..) |*s, i| s.* = @sin(@as(f32, @floatFromInt(i)) * 0.3);
    var ref: [64]f32 = undefined;
    @memcpy(&ref, &buf);
    mc.process(&buf);
    try std.testing.expectEqualSlices(f32, &ref, &buf);
}

test "master chain: an armed fader scales, and the ramp settles" {
    var room: Room = .{};
    room.master.fader = .{ .on = true, .db = -6.0 };
    var gen = std.atomic.Value(u32).init(1);
    var mc: MasterChain = .{};
    mc.wire(&room, &gen, 48000);
    var buf: [9600]f32 = @splat(1.0); // 100 ms of DC at full scale
    mc.process(&buf);
    // armed-from-off snaps to target: the whole buffer sits at -6 dB
    const g = dbToLin(-6.0);
    try std.testing.expectApproxEqAbs(g, buf[0], 0.0001);
    try std.testing.expectApproxEqAbs(g, buf[9599], 0.0001);
    // a LIVE move ramps: retarget to 0 dB and the first frame is near
    // the old gain, the last at the new one
    room.master.fader.db = 0.0;
    _ = gen.fetchAdd(1, .release);
    var buf2: [9600]f32 = @splat(1.0);
    mc.process(&buf2);
    try std.testing.expect(buf2[0] < g + 0.02); // starts near -6
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), buf2[9598], 0.0001);
}
