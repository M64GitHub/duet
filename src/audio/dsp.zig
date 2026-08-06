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

/// One 3-band EQ: state lands here so the `.zon` and the editor have
/// their one shape from day one; the biquads themselves are I.3c.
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

// ------------------------------------------------------- the master chain

/// The MASTER strip's audio side: works IN PLACE on the final bus, and
/// is invoked by the two owners of a full mix — the live callback
/// (before the tap, so the viz sees post-master audio) and `runRender`.
/// EQ joins in I.3c, the compressor/limiter in I.3e; today it is the
/// master fader, born bypassed like everything else.
pub const MasterChain = struct {
    room: ?*const Room = null,
    room_gen: ?*const std.atomic.Value(u32) = null,
    seen: u32 = std.math.maxInt(u32),
    rate: u32 = 48000,

    on: bool = false,
    tgt: f32 = 1.0,
    ramp: GainRamp = .{},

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
            }
        }
        if (!self.on) return; // BYPASS: no pass at all — the old path
        self.ramp.apply(out, self.tgt, self.rate);
    }
};

// ---------------------------------------------------------------- tests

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
