//! DUET's room DSP — the mixer's audio-side stages (internal_docs/DESIGN.md M17).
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
pub const fx = @import("fx.zig"); // THE SEND FX (M32) — the room's units

pub const MAX_CHIPS = 4; // mirrors engine.MAX_SIDS (rig re-states it too)
pub const MAX_DUST = 4; // ... and rig.MAX_DUST — DUST's four slots (XIII.b+)
pub const MAX_DUSK = 8; // ... and rig.MAX_DUSK — DUSK's eight (XIV.b+)
pub const MAX_CHANNELS = 64; // mirrors itf.MAX_CHANNELS (rig's rule)

/// Frames per DSP slice: a strip/sum buffer's capacity. Spans longer
/// than this are sliced by the routing loops; the BYPASSED paths are
/// never sliced (they are the old code, untouched). THE SPAN (XXIX.B5):
/// a compile-time size, 4,096 unless the build chooses
/// (`src/options.zig`). `Engine.render` slices a host block at twice it
/// (`fx.FX_SPAN`, the FX bus) and each stage slices its own work here.
pub const SPAN_FRAMES: usize = @import("../options.zig").span_frames;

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

// ------------------------------------------------- the dynamics knobs
//
// The MASTER chain's compressor + limiter (I.3e). Born bypassed like
// every room stage; the DEFAULTS below are the virgin values — a knob
// resting on them writes nothing to the `.zon`. The ranges are the
// rails project.zig load-clamps to and the console nudges within
// (one truth, the EQ_DB_RAIL precedent).

pub const COMP_THR_MIN: f32 = -60.0; // threshold floor, dB
pub const COMP_RATIO_MIN: f32 = 1.0; // 1:1 = no compression
pub const COMP_RATIO_MAX: f32 = 20.0;
pub const COMP_ATK_MIN: f32 = 0.1; // ms
pub const COMP_ATK_MAX: f32 = 30.0;
pub const COMP_REL_MIN: f32 = 50.0; // ms
pub const COMP_REL_MAX: f32 = 1600.0;
pub const COMP_MK_MAX: f32 = 24.0; // makeup gain ceiling, dB
pub const LIM_CEIL_MIN: f32 = -12.0; // ceiling floor, dB

/// The knee is a NAMED KNOB, not a console row: 6 dB of soft knee is
/// the musical default and the strip has no vertical room for a sixth
/// compressor row. I.3f material if it ever wants to be a knob.
pub const COMP_KNEE_DB: f32 = 6.0;
/// The limiter's release is AUTO — one exponential, this constant.
/// A knob the day m64 asks; the DYN tower's 8 rows are spoken for.
pub const LIM_REL_MS: f32 = 80.0;
/// Gain reduction this close to 0 dB IS 0: the smoother approaches
/// zero asymptotically, and without the flush an armed-but-idle
/// compressor would multiply by 0.9999… forever — this is what makes
/// "armed over quiet material moves no bytes" EXACT (and it is the
/// denormal flush for the dB domain, same job as FLUSH_FLOOR).
pub const GR_FLUSH_DB: f32 = 1e-3;

/// The compressor's knobs (the `.zon`/editor shape; the audio-side
/// processor is `Compressor` below).
pub const Comp = struct {
    on: bool = false,
    thr_db: f32 = -18.0,
    ratio: f32 = 2.0,
    atk_ms: f32 = 10.0,
    rel_ms: f32 = 200.0,
    mk_db: f32 = 0.0,

    pub fn virgin(self: *const Comp) bool {
        const d = Comp{};
        return !self.on and self.thr_db == d.thr_db and
            self.ratio == d.ratio and self.atk_ms == d.atk_ms and
            self.rel_ms == d.rel_ms and self.mk_db == d.mk_db;
    }
};

/// The limiter's knobs. Default ceiling −0.3 dB (the mastering
/// convention) — but the STAGE is born bypassed like everything else.
pub const Lim = struct {
    on: bool = false,
    ceil_db: f32 = -0.3,

    pub fn virgin(self: *const Lim) bool {
        return !self.on and self.ceil_db == (Lim{}).ceil_db;
    }
};

/// THE ROOM — everything the mixer owns (the `.zon`'s `.mixer` block).
/// The UI is the only writer; audio-side consumers copy via generation.
pub const Room = struct {
    it_sum: Strip = .{},
    chips: [MAX_CHIPS]Strip = @splat(.{}),
    /// DUST's four slots (XIII.b+): one strip each, the chip strip's own
    /// shape — and THE PAN IS THE STRIP'S. A chip's pan lives in the rig
    /// only because it predates the console (M17 found it there); DUST
    /// has no such history, so its placement starts where a mix fact
    /// belongs, beside the fader and the EQ, saved in `.mixer` and
    /// undone by the `.mixer` scope. -100 (hard left) .. +100.
    dust: [MAX_DUST]Strip = @splat(.{}),
    dust_pan: [MAX_DUST]i8 = @splat(0),
    /// DUSK's eight (XIV.b+), the same shape one bank over — except the
    /// pot: a DUSK slot is a STEREO source, so its placement is a
    /// BALANCE over that stereo (the far side attenuates, the near side
    /// stays at unity, centre touches nothing) where a DUST slot is a
    /// mono source constant-power-panned INTO stereo. §8's strip-chain
    /// law, and the reason the field is not called `dusk_pan`.
    dusk: [MAX_DUSK]Strip = @splat(.{}),
    dusk_bal: [MAX_DUSK]i8 = @splat(0),
    master: Strip = .{},
    /// The master DYNAMICS (I.3e): comp then limiter, AFTER the master
    /// fader (M17's signal path — pushing the fader drives the comp).
    comp: Comp = .{},
    lim: Lim = .{},
    /// Per-IT-channel EQ (the console's left half). Sparse in the
    /// `.zon`; indices are CHANNELS (the fixed home — parked channels
    /// keep their entries, SD channels 52..63 never get one).
    chan_eq: [MAX_CHANNELS]Eq = @splat(.{}),
    /// THE SENDS (M32): how much of each mixing strip goes to each of
    /// the four FX units, 0..100. Indices are the strip's own home —
    /// channels here, chips below, and the IT-SUM's own four.
    chan_send: [MAX_CHANNELS][fx.N_UNITS]u8 = @splat(@splat(0)),
    chip_send: [MAX_CHIPS][fx.N_UNITS]u8 = @splat(@splat(0)),
    dust_send: [MAX_DUST][fx.N_UNITS]u8 = @splat(@splat(0)),
    dusk_send: [MAX_DUSK][fx.N_UNITS]u8 = @splat(@splat(0)),
    sum_send: [fx.N_UNITS]u8 = @splat(0),
    /// ... and the units those buses feed (DELAY · REVERB · CHORUS ·
    /// DRIVE), all four born bypassed like every other room stage.
    fx: fx.Knobs = .{},

    pub fn virgin(self: *const Room) bool {
        if (!self.it_sum.virgin() or !self.master.virgin()) return false;
        if (!self.comp.virgin() or !self.lim.virgin()) return false;
        for (&self.chips) |*c| {
            if (!c.virgin()) return false;
        }
        for (&self.dust) |*d| {
            if (!d.virgin()) return false;
        }
        for (self.dust_pan) |p| {
            if (p != 0) return false;
        }
        for (&self.dusk) |*d| {
            if (!d.virgin()) return false;
        }
        for (self.dusk_bal) |b| {
            if (b != 0) return false;
        }
        for (&self.chan_eq) |*e| {
            if (!e.virgin()) return false;
        }
        if (!self.fx.virgin()) return false;
        for (&self.chan_send) |*s| {
            for (s) |v| {
                if (v != 0) return false;
            }
        }
        for (&self.chip_send) |*s| {
            for (s) |v| {
                if (v != 0) return false;
            }
        }
        for (&self.dust_send) |*s| {
            for (s) |v| {
                if (v != 0) return false;
            }
        }
        for (&self.dusk_send) |*s| {
            for (s) |v| {
                if (v != 0) return false;
            }
        }
        for (self.sum_send) |v| {
            if (v != 0) return false;
        }
        return true;
    }

    /// A strip's own four amounts, wherever the strip lives — the one
    /// derivation the console, the taps and the writer all share.
    pub fn sendsOf(self: *const Room, ref: SendRef) [fx.N_UNITS]u8 {
        return switch (ref) {
            .chan => |c| self.chan_send[c],
            .chip => |c| self.chip_send[c],
            .dust => |s| self.dust_send[s],
            .dusk => |s| self.dusk_send[s],
            .it_sum => self.sum_send,
        };
    }

    pub fn setSends(self: *Room, ref: SendRef, v: [fx.N_UNITS]u8) void {
        switch (ref) {
            .chan => |c| self.chan_send[c] = v,
            .chip => |c| self.chip_send[c] = v,
            .dust => |s| self.dust_send[s] = v,
            .dusk => |s| self.dusk_send[s] = v,
            .it_sum => self.sum_send = v,
        }
    }
};

/// WHICH STRIP a send belongs to. The output section (MASTER, DYN) is
/// absent on purpose: you cannot send the mix into itself.
pub const SendRef = union(enum) {
    chan: u8,
    chip: u8,
    dust: u8,
    dusk: u8,
    it_sum,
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

// ------------------------------------------------------- the dynamics
//
// Both processors are STEREO-LINKED (one gain for both lanes — an
// unlinked pair would drag the image toward the quiet side) and work
// per sample with no lookahead, so they add ZERO latency and an armed
// render lines up sample-for-sample with a bypassed one.

/// ln(10)/20 and its inverse — the per-sample dB<->linear hot path
/// (@exp/@log; the knob-rate code keeps the readable pow form).
const DB_TO_LN: f32 = 0.11512925464970229;
const LN_TO_DB: f32 = 8.685889638065036;

/// -120 dB detector floor: below this the log domain has nothing to
/// say (and log(0) must never happen).
const DET_FLOOR_LIN: f32 = 1e-6;
const DET_FLOOR_DB: f32 = -120.0;

inline fn linToDbFast(lin: f32) f32 {
    return if (lin < DET_FLOOR_LIN) DET_FLOOR_DB else LN_TO_DB * @log(lin);
}

inline fn dbToLinFast(db: f32) f32 {
    return @exp(db * DB_TO_LN);
}

/// One-pole smoothing coefficient for a time constant in ms.
fn smoothCoef(ms: f32, rate: f32) f32 {
    return @exp(-1.0 / (@max(ms, 0.01) * 0.001 * rate));
}

/// The master compressor: log-domain feed-forward with a fixed soft
/// knee (COMP_KNEE_DB) and a BRANCHING one-pole on the gain reduction —
/// the attack coefficient while reduction grows, the release while it
/// recovers (the standard digital design; Giannoulis/Massberg/Reiss).
/// Deterministic pure f32, so offline renders stay byte-reproducible.
///
/// THE EXACT-UNITY LAW: gr flushes to 0 (GR_FLUSH_DB), dbToLinFast(0)
/// is exactly 1.0, and makeup 0 dB caches mk_lin exactly 1.0 — so an
/// armed compressor over sub-knee material multiplies by exactly 1.0,
/// which IEEE754 makes a byte no-op. Armed-but-idle moves no bytes.
pub const Compressor = struct {
    on: bool = false,
    thr: f32 = -18.0,
    inv_ratio: f32 = 0.5,
    a_atk: f32 = 0,
    a_rel: f32 = 0,
    mk_lin: f32 = 1.0,
    cached: Comp = .{},
    configured: bool = false,
    /// smoothed gain reduction, dB (<= 0) — the one state word
    gr_db: f32 = 0,

    pub fn config(self: *Compressor, rate: u32, k: *const Comp) void {
        const was_on = self.on;
        self.on = k.on;
        if (!self.configured or k.thr_db != self.cached.thr_db or
            k.ratio != self.cached.ratio or k.atk_ms != self.cached.atk_ms or
            k.rel_ms != self.cached.rel_ms or k.mk_db != self.cached.mk_db)
        {
            const r: f32 = @floatFromInt(rate);
            self.thr = k.thr_db;
            self.inv_ratio = 1.0 / @max(k.ratio, COMP_RATIO_MIN);
            self.a_atk = smoothCoef(k.atk_ms, r);
            self.a_rel = smoothCoef(k.rel_ms, r);
            self.mk_lin = dbToLin(k.mk_db);
            self.cached = k.*;
            self.configured = true;
        }
        // arming starts transparent (gr 0) and reacts within its own
        // attack — the stage was not audible before, nothing rang in
        if (!was_on and self.on) self.gr_db = 0;
    }

    /// Interleaved stereo, in place. Returns the span's MAX reduction
    /// in dB (>= 0, makeup excluded — the GR meter's number).
    pub fn processStereo(self: *Compressor, buf: []f32) f32 {
        const knee = COMP_KNEE_DB;
        const slope = self.inv_ratio - 1.0; // <= 0
        var gr = self.gr_db;
        var max_red: f32 = 0;
        var i: usize = 0;
        while (i + 1 < buf.len) : (i += 2) {
            const peak = @max(@abs(buf[i]), @abs(buf[i + 1]));
            const over = linToDbFast(peak) - self.thr;
            // the soft-knee gain computer: 0 below the knee, the full
            // ratio line above it, the quadratic blend inside
            const tgt: f32 = if (2.0 * over <= -knee)
                0
            else if (2.0 * over >= knee)
                slope * over
            else blk: {
                const t = over + knee * 0.5;
                break :blk slope * t * t / (2.0 * knee);
            };
            const a = if (tgt < gr) self.a_atk else self.a_rel;
            gr = a * gr + (1.0 - a) * tgt;
            if (tgt == 0 and gr > -GR_FLUSH_DB) gr = 0; // the exact-unity law
            const g = dbToLinFast(gr) * self.mk_lin;
            buf[i] *= g;
            buf[i + 1] *= g;
            max_red = @max(max_red, -gr);
        }
        self.gr_db = gr;
        return max_red;
    }
};

/// The master limiter: instant-attack peak envelope, one auto release
/// (LIM_REL_MS), gain = min(1, ceiling/env). env >= |sample| at every
/// step, so NOTHING leaves above the ceiling — a true zero-latency
/// brickwall (the price is honest: fast attacks distort instead of
/// overshooting, the tracker way).
///
/// THE HARD-BYPASS LAW (M17, ratified): while the envelope sits at or
/// under the ceiling the gain is EXACTLY 1.0 and the buffer is not
/// even multiplied — arming the limiter over material that never
/// crosses the ceiling moves no bytes. The release tail is finite:
/// env decays exponentially, drops under the ceiling, and the stage
/// returns to the untouched path (flushTiny parks the state at 0).
pub const Limiter = struct {
    on: bool = false,
    ceil_lin: f32 = 1.0,
    rel_coef: f32 = 0,
    cached: Lim = .{},
    configured: bool = false,
    env: f32 = 0,

    pub fn config(self: *Limiter, rate: u32, k: *const Lim) void {
        const was_on = self.on;
        self.on = k.on;
        if (!self.configured or k.ceil_db != self.cached.ceil_db) {
            self.ceil_lin = dbToLin(k.ceil_db);
            self.rel_coef = smoothCoef(LIM_REL_MS, @floatFromInt(rate));
            self.cached = k.*;
            self.configured = true;
        }
        if (!was_on and self.on) self.env = 0;
    }

    /// Interleaved stereo, in place. Returns the span's MAX reduction
    /// in dB (>= 0) for the GR meter.
    pub fn processStereo(self: *Limiter, buf: []f32) f32 {
        var env = self.env;
        var max_red: f32 = 0;
        var i: usize = 0;
        while (i + 1 < buf.len) : (i += 2) {
            const peak = @max(@abs(buf[i]), @abs(buf[i + 1]));
            env = @max(peak, env * self.rel_coef);
            if (env > self.ceil_lin) {
                const g = self.ceil_lin / env;
                buf[i] *= g;
                buf[i + 1] *= g;
                max_red = @max(max_red, -linToDbFast(g));
            }
        }
        self.env = flushTiny(env);
        return max_red;
    }
};

// ------------------------------------------------------- the master chain

/// The MASTER strip's audio side: works IN PLACE on the final bus, and
/// is invoked by the two owners of a full mix — the live callback
/// (before the tap, so the viz sees post-master audio) and `runRender`.
/// The chain is EQ → fader → COMP → LIMITER (M17's signal path — the
/// fader drives the comp, the ceiling caps the out). Every stage born
/// bypassed and independently switched: a bypassed stage is the
/// indirection not taken, never identity math.
pub const MasterChain = struct {
    room: ?*const Room = null,
    room_gen: ?*const std.atomic.Value(u32) = null,
    seen: u32 = std.math.maxInt(u32),
    rate: u32 = 48000,

    on: bool = false,
    tgt: f32 = 1.0,
    ramp: GainRamp = .{},
    eq: Eq3 = .{},
    comp: Compressor = .{},
    lim: Limiter = .{},
    /// The GR meter's feed (0 = comp, 1 = limiter): span-max gain
    /// reduction in dB, max-merged f32 bitcasts — the chip peaks'
    /// publish pattern; the UI swap-reads and decays.
    gr_pub: [2]std.atomic.Value(u32) = .{ .init(0), .init(0) },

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
        self.comp = .{};
        self.lim = .{};
        self.gr_pub[0].store(0, .monotonic);
        self.gr_pub[1].store(0, .monotonic);
    }

    fn pubMax(slot: *std.atomic.Value(u32), red: f32) void {
        const old: f32 = @bitCast(slot.load(.monotonic));
        if (red > old) slot.store(@bitCast(red), .monotonic);
    }

    pub fn process(self: *MasterChain, out: []f32) void {
        if (self.room_gen) |g| {
            const gen = g.load(.acquire);
            if (gen != self.seen) {
                self.seen = gen;
                const r = self.room.?;
                const m = &r.master;
                const was_on = self.on;
                self.on = m.fader.on;
                self.tgt = dbToLin(m.fader.db);
                // arming the stage starts it AT its target — the fader
                // was not audible before, so there is nothing to ramp
                // from (and offline renders stay deterministic)
                if (!was_on and self.on) self.ramp.snap(self.tgt);
                self.eq.config(self.rate, &m.eq);
                self.comp.config(self.rate, &r.comp);
                self.lim.config(self.rate, &r.lim);
            }
        }
        // the signal path, each stage its own switch; with everything
        // bypassed the buffer is never touched — the old path
        if (self.eq.on) self.eq.processStereo(out);
        if (self.on) self.ramp.apply(out, self.tgt, self.rate);
        if (self.comp.on) pubMax(&self.gr_pub[0], self.comp.processStereo(out));
        if (self.lim.on) pubMax(&self.gr_pub[1], self.lim.processStereo(out));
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

test "comp: armed but idle is EXACT identity (the exact-unity law)" {
    // sub-knee material with makeup 0: gr flushes to 0, mk_lin is 1.0,
    // and x * 1.0 is a byte no-op — an armed-but-idle compressor moves
    // no bytes, the limiter's hard-bypass law extended to the comp
    var c = Compressor{};
    const k = Comp{ .on = true }; // thr -18, knee 6: idle under -21 dB
    c.config(48000, &k);
    var buf: [4096]f32 = undefined;
    for (&buf, 0..) |*s, i| s.* = 0.05 * @sin(@as(f32, @floatFromInt(i)) * 0.1);
    var ref: [4096]f32 = undefined;
    @memcpy(&ref, &buf);
    const red = c.processStereo(&buf);
    try std.testing.expectEqualSlices(f32, &ref, &buf);
    try std.testing.expectEqual(@as(f32, 0), red);
    try std.testing.expectEqual(@as(f32, 0), c.gr_db);
}

test "comp: a steady signal lands on the knee math's own prediction" {
    // a +-A square keeps |x| CONSTANT, so the log-domain computer sees
    // one number and the smoother converges exactly — the rendered
    // amplitude must equal the formula's (the I.3c rule: the test
    // derives its expectation from the math, not from intuition)
    const thr: f32 = -18.0;
    const ratio: f32 = 4.0;
    const cases = [_]struct { amp: f32, mk: f32 }{
        .{ .amp = 0.5, .mk = 0 }, // over = 11.98: the full ratio line
        .{ .amp = 0.15848932, .mk = 0 }, // -16 dB, over 2: inside the knee
        .{ .amp = 0.5, .mk = 6.0 }, // makeup rides after reduction
    };
    for (cases) |cs| {
        var c = Compressor{};
        const k = Comp{ .on = true, .thr_db = thr, .ratio = ratio, .mk_db = cs.mk };
        c.config(48000, &k);
        var buf: [96000]f32 = undefined;
        for (&buf, 0..) |*s, i| { // 100 Hz square, both lanes
            const ph = (i / 2) % 480;
            s.* = if (ph < 240) cs.amp else -cs.amp;
        }
        const red = c.processStereo(&buf);
        // the prediction, straight from the knee formula
        const over = 20.0 * std.math.log10(cs.amp) - thr;
        const slope = 1.0 / ratio - 1.0;
        const gr: f32 = if (2.0 * over >= COMP_KNEE_DB)
            slope * over
        else
            slope * (over + COMP_KNEE_DB / 2.0) * (over + COMP_KNEE_DB / 2.0) /
                (2.0 * COMP_KNEE_DB);
        const want = cs.amp * dbToLin(gr) * dbToLin(cs.mk);
        var peak: f32 = 0; // settled tail: the last quarter
        for (buf[72000..]) |s| peak = @max(peak, @abs(s));
        try std.testing.expectApproxEqRel(want, peak, 0.01);
        try std.testing.expectApproxEqAbs(-gr, red, 0.15);
    }
}

test "comp: attack and release move at their knobs' speed" {
    var c = Compressor{};
    const k = Comp{ .on = true, .thr_db = -18, .ratio = 4, .atk_ms = 10, .rel_ms = 200 };
    c.config(48000, &k);
    // a loud step from silence: after one attack tau (10 ms = 480
    // frames) the reduction sits at 63% of its -8.98 dB target
    const tgt: f32 = (1.0 / 4.0 - 1.0) * (20.0 * std.math.log10(0.5) + 18.0);
    var loud: [2 * 4800]f32 = @splat(0.5);
    _ = c.processStereo(loud[0 .. 2 * 480]);
    try std.testing.expectApproxEqRel(tgt * 0.632, c.gr_db, 0.05);
    _ = c.processStereo(loud[2 * 480 ..]); // settle the rest (100 ms)
    const settled = c.gr_db;
    try std.testing.expectApproxEqRel(tgt, settled, 0.02);
    // drop to quiet: after one release tau (200 ms) 37% remains
    var quiet: [2 * 9600]f32 = @splat(0.01);
    _ = c.processStereo(&quiet);
    try std.testing.expectApproxEqRel(settled * 0.368, c.gr_db, 0.06);
}

test "limiter: hard-bypass at unity — armed under the ceiling moves no bytes" {
    var l = Limiter{};
    const k = Lim{ .on = true }; // ceiling -0.3 dB
    l.config(48000, &k);
    var buf: [8192]f32 = undefined;
    for (&buf, 0..) |*s, i| s.* = 0.5 * @sin(@as(f32, @floatFromInt(i)) * 0.05);
    var ref: [8192]f32 = undefined;
    @memcpy(&ref, &buf);
    const red = l.processStereo(&buf);
    try std.testing.expectEqualSlices(f32, &ref, &buf);
    try std.testing.expectEqual(@as(f32, 0), red);
}

test "limiter: a true brickwall, and the release rings down to the untouched path" {
    var l = Limiter{};
    const k = Lim{ .on = true, .ceil_db = -1.0 };
    l.config(48000, &k);
    const ceil_lin = dbToLin(-1.0);
    // a nasty deterministic signal swinging to +-1.8
    var hot: [48000]f32 = undefined;
    for (&hot, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i));
        s.* = 1.8 * @sin(t * 0.013) * @sin(t * 0.00037);
    }
    const red = l.processStereo(&hot);
    for (hot) |s| try std.testing.expect(@abs(s) <= ceil_lin * 1.0001);
    try std.testing.expect(red > 4.0); // 1.8 into 0.891 is > 4 dB of clamp
    // then quiet material: the envelope decays under the ceiling and
    // the tail comes back BYTE-UNTOUCHED — the finite-tail promise
    var quiet: [96000]f32 = undefined;
    for (&quiet, 0..) |*s, i| s.* = 0.2 * @sin(@as(f32, @floatFromInt(i)) * 0.07);
    var refq: [96000]f32 = undefined;
    @memcpy(&refq, &quiet);
    _ = l.processStereo(&quiet);
    try std.testing.expectEqualSlices(f32, refq[48000..], quiet[48000..]);
}

test "master chain: the fader drives the comp, the ceiling caps the out" {
    var room: Room = .{};
    var gen = std.atomic.Value(u32).init(1);
    var mc: MasterChain = .{};
    mc.wire(&room, &gen, 48000);
    // fader +12 pushes a -24 dB square to -12 dB, ACROSS the -18 dB
    // threshold: gain reduction can only happen if the fader runs
    // FIRST (comp-before-fader would see sub-knee material and idle)
    room.master.fader = .{ .on = true, .db = 12.0 };
    room.comp = .{ .on = true, .thr_db = -18, .ratio = 4 };
    _ = gen.fetchAdd(1, .release);
    var buf: [96000]f32 = undefined;
    for (&buf, 0..) |*s, i| {
        const ph = (i / 2) % 480;
        s.* = if (ph < 240) 0.063095734 else -0.063095734; // -24 dB
    }
    mc.process(&buf);
    const gr_comp: f32 = @bitCast(mc.gr_pub[0].swap(0, .monotonic));
    try std.testing.expect(gr_comp > 3.0); // ~ -4.2 dB of reduction
    // and the limiter is the LAST word: wide open fader, low ceiling
    room.comp = .{};
    room.lim = .{ .on = true, .ceil_db = -6.0 };
    _ = gen.fetchAdd(1, .release);
    var loud: [9600]f32 = @splat(0.25); // +12 dB fader -> 0.995
    mc.process(&loud);
    var peak: f32 = 0;
    for (loud) |s| peak = @max(peak, @abs(s));
    try std.testing.expectApproxEqRel(dbToLin(-6.0), peak, 0.001);
    const gr_lim: f32 = @bitCast(mc.gr_pub[1].swap(0, .monotonic));
    try std.testing.expect(gr_lim > 5.0); // ~6 dB held at the ceiling
    try std.testing.expectEqual(@as(u32, 0), mc.gr_pub[1].load(.monotonic));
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
    r.chan_eq[3].on = false;
    // the dynamics follow the same rule: a dialed-but-bypassed knob is
    // NOT virgin (the value must save for A/B), the default one is
    r.comp.thr_db = -20.0;
    try std.testing.expect(!r.virgin());
    r.comp.thr_db = (Comp{}).thr_db;
    try std.testing.expect(r.virgin());
    r.lim.on = true;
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
