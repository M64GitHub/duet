//! DUSK — the wavetable synth's PURE CORE (block XIV, letters a..b).
//!
//! IT's own sample bank driven by DUST's modulation brain: a morphing
//! wavetable oscillator playing frames out of S## (or the BUILT-IN
//! table), a SID-nibble amp ADSR run in software, and a pool of NOTE
//! INSTANCES so a release tail sings under the next note — IT's
//! virtual-channel idea, rebuilt per slot. The authority is
//! `docs/DESIGN-DUSK.md`; m64's s93 rulings are its §2.
//!
//! PURE ZIG, like `dust.zig`: no cImport, no allocator, no clock —
//! unit-tested from the sid test root. Unlike DUST this core RENDERS
//! (there is no chip to write registers at): `Slot.render` fills a mono
//! span and `duskrack.zig` owns the frame memory, the DC blocker and
//! the bus. Everything the audio thread reads out of a `Patch` is a
//! fixed-size field read live from the session's bank (THE STALE JAM
//! law — no copies to fall behind); the FRAME DATA is the one deliberate
//! exception, DUSK-owned and rebuilt only in the device-stopped cycle.
//!
//! THE ADSR IS THE 6581'S, IN SOFTWARE (m64's s93 ruling: "DUST's cool
//! ADSR"). Same four nibbles, same `08C0` entry idiom, and the actual
//! chip timing: the rate-counter periods below are the chip facts every
//! SID datasheet prints (attack 0 = 2 ms .. F = 8 s; decay/release run
//! ~3x through the exponential ladder), counted here in samples against
//! the PAL clock the rest of the family measures by. The envelope is an
//! 8-bit counter with the chip's own piecewise slow-down thresholds —
//! the staircase on a long tail IS the family sound, on purpose.
//!
//! XIV.b — THE MORPH TABLE + MIPS. Two tables (MORPH, PITCH) ride
//! XIII.b's scan engine — same clocks, same directions, same rate
//! units — but the SCANNERS RUN PER NOTE INSTANCE (DESIGN-DUSK §7):
//! every note gets the table from the top, correct under overlap, and
//! a release tail keeps walking ITS OWN scan while the next note
//! starts another.
//! MIPS answer the one real DSP problem: a 2048-sample frame two
//! octaves up aliases audibly, so `buildMips` halves each frame
//! through a half-band FIR per octave (built on the device-stopped
//! road, DUSK-owned memory) and the oscillator picks the level whose
//! content fits under Nyquist. `alias: raw` keeps the unfiltered read
//! reachable ON PURPOSE — crunch is a choice, not a discovery.
//!
//! XIV.c — THE FILTER. A 2-pole state-variable filter PER NOTE
//! INSTANCE (DESIGN-DUSK §6), sitting BETWEEN the oscillator and the
//! amp envelope — the subtractive order (OSC > SVF > env x level), not
//! the SID's voice-env-into-shared-filter: the envelope's zero is the
//! note's zero, so an instance ends in exact silence whatever the
//! resonance is still ringing. The dialect is the chip's — cutoff is
//! the 11-bit register walked as ten exponential octaves (20 Hz .. 20
//! kHz), resonance one nibble, and LP/BP/HP are three SUMMABLE output
//! bits (LP+HP is the notch trick, one synth over) — but NO OUTPUT
//! SELECTED means the filter STANDS ASIDE, byte for byte: DUST
//! bypasses by route (no voice sent in); DUSK has no route, so the
//! empty mode is the bypass, and a blank patch renders letter-b's
//! bytes forever. The FILTER table (B9 parked it here, WITH its
//! consumer) scans per instance like the other two; its steps hold
//! per field (`set_*`), and while it stays silent the three base
//! knobs are LIVE per span, the morph knob's own road.

const std = @import("std");
const rig = @import("rig.zig");
const dust = @import("dust.zig");

pub const MAX_SLOTS: usize = rig.MAX_DUSK; // 8
pub const PATCHES: usize = 32; // K01..K20 (hex)
pub const NAME_LEN: usize = 24;
/// Note instances per slot — a 4-voice chord over its predecessor's
/// tail is 8 oscillators; sixteen is roomy and still a rounding error
/// beside one reSID.
pub const POOL: usize = 16;

/// THE ENGINE-VERSION DISPATCH KEY (A38-A40's discipline, one bank
/// over): every K## patch carries it first; a patch riding an unknown
/// engine byte is LEFT ALONE — never played, never edited, saved
/// byte-verbatim.
pub const ENGINE_DUSK_V1: u8 = 1;

/// The family's clock: the envelope rate counters below are chip facts
/// measured in PAL cycles, and DUSK keeps their timing exact.
pub const PAL_CLOCK: f64 = 985248.0;

pub const AMP_MAX: u8 = 64;
pub const VEL_MAX: u8 = 64;

/// Frame-length rails. 2048 is the Polyend/Serum standard and the
/// default; 8 is where a "frame" stops being a waveform.
pub const FRAME_LEN_MIN: u16 = 8;
pub const FRAME_LEN_MAX: u16 = 4096;
pub const FRAME_LEN_DEFAULT: u16 = 2048;

// -------------------------------------------------- the scan engine (XIV.b)
//
// XIII.b's machinery, imported where it is data and mirrored where
// DUST's shape does not fit (DESIGN-DUSK §4: sharing is by import,
// never by editing the frozen engine). The clocks speak the same three
// units, walk the same four directions, and sub-step on the same
// one-sample floor — a DUST hand lands on a DUSK table and already
// knows it.

pub const ScanDir = dust.ScanDir;
pub const RateMode = dust.RateMode;
/// The transport clock (sample rate + the song's tick), published by
/// the player every tick — `.per_tick`/`.per_row` tables follow every
/// tempo change for free.
pub const Clock = dust.Clock;
/// One scanner's running state (pos, pingpong direction, the sample
/// accumulator, the per-note rng) — dust's struct verbatim; DUSK keeps
/// one PER TABLE PER NOTE INSTANCE.
pub const TableRun = dust.TableRun;
/// The pitch table speaks DUST's own dialect, step for step.
pub const PitchStep = dust.PitchStep;
pub const PitchMode = dust.PitchMode;

pub const TABLE_LEN: usize = 64;

/// Which table. The order is the one the TABLES face draws in; the
/// FILTER table appended at XIV.c, WITH the filter it feeds.
pub const Table = enum { morph, pitch, filter };
pub const TABLES: usize = @typeInfo(Table).@"enum".fields.len;

/// One table's clock and shape — XIII.b's `TableClock` minus the
/// per-voice `phase` offsets: those are DUST's three-voices-one-table
/// idiom, and DUSK's scanners are per NOTE INSTANCE (§7); its poly
/// letter staggers by STRUM, not by table phase. `len == 0` is the
/// whole disabled state: a table with no rows never runs and leaves
/// the value at the patch's base — which is why a letter-a `.zon`
/// renders letter-a's bytes.
pub const TableClock = struct {
    len: u8 = 0,
    /// THE LOOP is `[loop_start .. loopEnd()]`, inclusive. `loop_end`
    /// 0 (or past the end) reads as the table's LAST step, so a table
    /// typed row by row loops the whole of itself with nothing to dial
    /// — and a ONE-SHOT is `loop_start = len - 1`, which parks the scan
    /// on the final step and holds every value it set.
    loop_start: u8 = 0,
    loop_end: u8 = 0,
    dir: ScanDir = .fwd,
    rate_mode: RateMode = .hz,
    /// Hz, or ticks-per-step, or rows-per-step — `rate_mode` says which.
    /// 50 Hz is the PAL frame rate: a fresh table runs at the speed
    /// every C64 tune you have ever heard runs at, and then you turn it.
    rate: f32 = 50.0,

    pub fn on(self: *const TableClock) bool {
        return self.len > 0;
    }

    /// The last step that exists.
    pub fn last(self: *const TableClock) u8 {
        return if (self.len == 0) 0 else self.len - 1;
    }

    /// Where the loop starts, clamped into the table.
    pub fn loopA(self: *const TableClock) u8 {
        return @min(self.loop_start, self.last());
    }

    /// ... and where it ends: 0 or out of range means "the last step".
    pub fn loopB(self: *const TableClock) u8 {
        const l = self.last();
        const b = if (self.loop_end == 0 or self.loop_end > l) l else self.loop_end;
        return @max(b, self.loopA());
    }

    /// How many samples one step lasts — XIII.b's arithmetic on
    /// XIII.b's rails. The floor is ONE SAMPLE, which is also what
    /// bounds the per-sample catch-up loop in `render`.
    pub fn stepSamples(self: *const TableClock, clk: Clock) f64 {
        const s: f64 = switch (self.rate_mode) {
            .hz => clk.sample_rate /
                @as(f64, std.math.clamp(self.rate, dust.RATE_MIN_HZ, dust.RATE_MAX_HZ)),
            .per_tick => @as(f64, std.math.clamp(self.rate, dust.RATE_MIN_DIV, dust.RATE_MAX_DIV)) *
                clk.tick_samples,
            .per_row => @as(f64, std.math.clamp(self.rate, dust.RATE_MIN_DIV, dust.RATE_MAX_DIV)) *
                clk.tick_samples * clk.row_ticks,
        };
        return @max(s, 1.0);
    }

    /// The same, as the rate the status row reports (steps per second).
    pub fn stepsPerSec(self: *const TableClock, clk: Clock) f32 {
        const s = self.stepSamples(clk);
        return @floatCast(clk.sample_rate / @max(s, 1.0));
    }
};

/// A morph step: the PulseStep shape one axis over (§7). `value` is a
/// PERCENT of the frame axis — the VOICE face's own dialect for the
/// morph knob (a position is a quantity, s48) — absolute 0..100, delta
/// signed. Stored as an integer so a table is fixed-point exact.
pub const MorphMode = enum(u2) { hold, absolute, delta };

pub const MorphStep = struct {
    mode: MorphMode = .hold,
    value: i8 = 0,
};

/// The mip switch (§5): `clean` reads the band-limited level the pitch
/// asks for; `raw` always reads level 0 — the unfiltered frames, kept
/// reachable on purpose.
pub const Alias = enum(u1) { clean, raw };

// ---------------------------------------------------- the filter (XIV.c)
//
// The 2-pole SVF's PHYSICS, DUSK's own and FROZEN facts once XIV.g
// pins them. The 11-bit cutoff register walks TEN EXPONENTIAL OCTAVES
// (equal register steps are equal musical steps — 20 Hz at $000, 20.48
// kHz at $7FF, clamped under Nyquist at coefficient time).
//
// THE RESONANCE IS A FULL BYTE AND IT SCREAMS (m64's s96 ruling, B14:
// "this is a special synth, with its own filter — we can shape it as
// we want, for our musical purposes"): res 00..FF maps onto the SVF's
// damping in two zones around the ZERO-DAMPING LINE at $F0,
//
//     res ≤ $F0:  k = 2 · (1 − res/240)²      (quadratic taper)
//     res > $F0:  k = −0.1 · (res − $F0)/15   (REGENERATION)
//
// so the knob spends its travel the way an acid line wants it — res 0
// is the plain 12 dB/oct slope (Q 0.5), $80 a musical Q ~2, $B4 the
// old nibble-F's Q 8, $E0 rings for seconds (Q ~100), $F0 is the
// edge — and ABOVE the edge the damping goes NEGATIVE: the loop
// REGENERATES, and the filter SELF-OSCILLATES like a 303. Zero
// damping alone only preserves a ring it was handed; an analog
// filter pushed past the edge has feedback gain over unity, so any
// seed — the note's own attack — BLOOMS into a sine whistle at the
// cutoff frequency, retuning live as the cutoff moves (play the
// FILTER TABLE as a melody over one held note: the filter IS the
// oscillator).
//
// Zero damping in a linear filter is an explosion, not a whistle —
// what makes it MUSIC is THE BITE: nonlinear loss inside the
// resonance loop. Its SHAPE was measured into place (s96, three
// tries): a smooth per-state saturator eats the Q as damping, and a
// piecewise CLIP on the states bounds the scream but DETUNES it —
// clipping distorts the cycle's waveform, and the limit cycle rang
// ~10% flat of the cutoff (14% clipping both states). The law that
// works is the Van der Pol one: watch the STATE ENERGY (bp² + lp²),
// dead zone up to unity — below it the filter is EXACTLY linear, Q
// untouched — and above it shrink the WHOLE state vector uniformly.
// A uniform scale cannot change the state's direction, so the pitch
// cannot move: the whistle rings ON the cutoff, bounded just over
// signal level, the way a real oscillator's amplitude settles where
// its loop gain crosses unity. The bite is not a knob in v1 — it is
// the filter's own throat.
//
// The filter itself is the trapezoidal-integration state-variable
// form (two integrator states, three coefficients) — stable under
// audio-rate cutoff motion, which a table at 4 kHz is.

pub const FILTER_CUTOFF_MAX: u16 = 2047;
pub const FILTER_RES_MAX: u8 = 255;
/// $F0 — the zero-damping line: the quadratic taper lands on k = 0
/// here, and every step above it is REGENERATION (negative damping).
pub const FILTER_RES_EDGE: u8 = 240;
/// The regeneration depth at $FF. Growth per sample is ~this times
/// the cutoff's g, so a high whistle blooms in tens of milliseconds
/// and a low one takes its analog time. 0.25 makes a mid whistle
/// track a one-step-per-row filter melody without smearing.
pub const FILTER_REGEN: f64 = 0.25;
pub const FILTER_HZ_MIN: f64 = 20.0;
pub const FILTER_OCTAVES: f64 = 10.0;
/// How high a cutoff may reach as a fraction of the sample rate — the
/// tan() prewarp needs air under Nyquist.
pub const FILTER_FC_CAP: f64 = 0.45;

/// The register's Hz, before the Nyquist cap.
pub fn cutoffHz(cut: u16) f64 {
    const n = @as(f64, @floatFromInt(@min(cut, FILTER_CUTOFF_MAX))) /
        @as(f64, @floatFromInt(FILTER_CUTOFF_MAX));
    return FILTER_HZ_MIN * @exp2(n * FILTER_OCTAVES);
}

/// The resonance byte's damping — the two zones above. Exact zero at
/// the $F0 edge; NEGATIVE above it (self-oscillation; the bite
/// bounds what the regeneration grows).
pub fn resDamping(res: u8) f64 {
    if (res > FILTER_RES_EDGE) {
        return -FILTER_REGEN *
            @as(f64, @floatFromInt(res - FILTER_RES_EDGE)) /
            @as(f64, @floatFromInt(FILTER_RES_MAX - FILTER_RES_EDGE));
    }
    const r = 1.0 - @as(f64, @floatFromInt(res)) /
        @as(f64, @floatFromInt(FILTER_RES_EDGE));
    return 2.0 * r * r;
}

/// THE BITE's hardness: how fast the energy ball leaks above the
/// unity dead zone. Sets how far past unity the scream settles
/// (barely, at this value) — the pitch is safe at ANY value, because
/// the shrink is uniform over the state vector.
pub const BITE_HARDNESS: f32 = 0.5;

/// The filter as the patch seeds it at note-on — DUST's `FilterBase`
/// MINUS `route`: there is no chip to route voices into, the SVF is the
/// instance's own path. NO OUTPUT SELECTED = the filter stands aside
/// (DUST bypasses by route; DUSK's empty mode is the same door), which
/// is why the default patch renders letter-b's bytes.
pub const FilterBase = struct {
    /// the 11-bit dialect, 0..$7FF — ten octaves, 20 Hz .. 20 kHz
    cutoff: u16 = 1024,
    /// the FULL BYTE (B14): 0 gentle .. $B4 the old Q 8 .. $F0 the
    /// zero-damping edge .. above it the loop REGENERATES
    /// (self-oscillation)
    resonance: u8 = 0,
    /// THE DRIVE (B14, m64's "bite parameter"): the oscillator's gain
    /// INTO the filter's throat. 64 = unity (the plain road); LOW
    /// starves the bite so a self-oscillating whistle sings true over
    /// a quiet driver (a full-scale input fills the energy ball and
    /// its pumping drags the pitch — measured ~12% flat at unity);
    /// HIGH (up to 255 = ×4) shoves the line into the bite — the
    /// squelch. A gain is a QUANTITY: decimal on screen.
    drive: u8 = DRIVE_UNITY,
    lp: bool = false,
    bp: bool = false,
    hp: bool = false,

    pub fn engaged(self: *const FilterBase) bool {
        return self.lp or self.bp or self.hp;
    }
};

pub const DRIVE_UNITY: u8 = 64;
pub const DRIVE_MAX: u8 = 255;

/// One FILTER table step — DUST's `FilterStep` minus `route`/`set_route`
/// (§7 said "identical to DUST's"; the missing chip fact is amendment
/// B12). Every field holds unless its `set_` flag is on: a filter table
/// written the normal way (one cutoff, then dots) must not saw-jitter
/// back to base — HOLD IS NOT BASE, the layering law's rule 3.
pub const FilterStep = struct {
    cutoff: u16 = 1024,
    res: u8 = 0,
    lp: bool = false,
    bp: bool = false,
    hp: bool = false,
    set_cutoff: bool = false,
    set_res: bool = false,
    set_mode: bool = false,

    /// Does this step say anything at all? (`···` on screen.)
    pub fn silent(self: *const FilterStep) bool {
        return !(self.set_cutoff or self.set_res or self.set_mode);
    }
};

/// XIII.b's table walk, per-instance (the one piece that could not be
/// imported: dust's takes its own clock type). All four directions,
/// and the loop walked is `[loopA .. loopB]` — a scan that starts
/// OUTSIDE it walks in and then stays.
fn advanceScan(c: *const TableClock, r: *TableRun) void {
    const a = c.loopA();
    const b = c.loopB();
    switch (c.dir) {
        .fwd => r.pos = if (r.pos >= b) a else r.pos + 1,
        .rev => r.pos = if (r.pos <= a) b else r.pos - 1,
        .pingpong => {
            if (a == b) {
                r.pos = a;
            } else if (r.up) {
                if (r.pos >= b) {
                    r.up = false;
                    r.pos = b - 1;
                } else r.pos += 1;
            } else {
                if (r.pos <= a) {
                    r.up = true;
                    r.pos = a + 1;
                } else r.pos -= 1;
            }
        },
        .random => {
            const span: u32 = @as(u32, b - a) + 1;
            r.pos = a + @as(u8, @intCast(xorshift(&r.rng) % span));
        },
    }
}

fn xorshift(s: *u32) u32 {
    var x = s.*;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    s.* = x;
    return x;
}

// ------------------------------------------------------------ the patch

/// One K## patch — letters a..b's fields; the letters add their own
/// (filter at c, the mod matrix at d, the voice grid at e).
/// Every field defaults to the DEFAULT PATCH's value, so a blank K## IS
/// the default patch and omit-when-virgin serializes nothing.
pub const Patch = struct {
    /// TYPE + VERSION dispatch key, first (the DUST rule, §4.2 there).
    engine: u8 = ENGINE_DUSK_V1,
    name: [NAME_LEN]u8 = @splat(' '),
    /// S## the oscillator reads, 1-based. **$00 = the BUILT-IN morph
    /// table** (m64's s93 ruling 7): a blank patch must make a sound
    /// even in a fresh duet whose sample bank is empty.
    sample: u8 = 0,
    /// Samples per frame. `frames = sample_len / frame_len`, floored,
    /// the tail past the last whole frame ignored.
    frame_len: u16 = FRAME_LEN_DEFAULT,
    /// THE AMP ADSR, four nibbles drawn contiguous (`00F6`): attack,
    /// decay, sustain, release in the 6581's own dialect. The default
    /// sounds AND ends: 2 ms attack, full sustain, ~204 ms release —
    /// the saw-solo law, both halves.
    adsr: u16 = 0x00F6,
    /// LEVEL 0..64 (XIII.e+'s law, one engine over): the patch's own
    /// software gain, ramped, x1 skipped at 64. Balances the BANK; the
    /// strip's fader is still the console's.
    amp: u8 = AMP_MAX,
    /// THE MORPH (0..1): position along the frame axis, the one gesture
    /// IT structurally cannot make. The knob is LIVE per span while the
    /// morph table is silent; an armed table takes over (the layering
    /// law: the table produces the value) and XIV.d stacks modulation
    /// on top as an offset.
    morph: f32 = 0.0,
    /// XIV.b — `clean` follows the pitch into the band-limited mips;
    /// `raw` always reads the unfiltered frames.
    alias: Alias = .clean,

    // XIV.b — the two tables, BORN EMPTY (the XIII law: the default
    // patch is the plain sound, the tables are what you author on top).
    morph_clock: TableClock = .{},
    morph_steps: [TABLE_LEN]MorphStep = @splat(.{}),
    pitch_clock: TableClock = .{},
    pitch_steps: [TABLE_LEN]PitchStep = @splat(.{}),

    /// XIV.c — the filter a note STARTS from. The default mode is EMPTY
    /// = the SVF stands aside entirely (the bypass, B13), so a blank
    /// patch never spends a filter it did not ask for. While the FILTER
    /// table is silent these three knobs are LIVE per span.
    filter: FilterBase = .{},
    filter_clock: TableClock = .{},
    filter_steps: [TABLE_LEN]FilterStep = @splat(.{}),

    pub fn nameTrim(self: *const Patch) []const u8 {
        var end: usize = NAME_LEN;
        while (end > 0 and (self.name[end - 1] == ' ' or self.name[end - 1] == 0)) end -= 1;
        return self.name[0..end];
    }

    pub fn setName(self: *Patch, s: []const u8) void {
        self.name = @splat(' ');
        const n = @min(s.len, NAME_LEN);
        @memcpy(self.name[0..n], s[0..n]);
    }

    /// The slot law's emptiness predicate: blank = the default patch,
    /// field for field — absence in the `.zon` carries it exactly.
    pub fn isBlank(self: *const Patch) bool {
        return std.meta.eql(self.*, defaultPatch());
    }

    /// The clock of one table, by index — the faces, the scan engine
    /// and the writer all reach through these two.
    pub fn clockOf(self: *Patch, tb: Table) *TableClock {
        return switch (tb) {
            .morph => &self.morph_clock,
            .pitch => &self.pitch_clock,
            .filter => &self.filter_clock,
        };
    }

    pub fn clockAt(self: *const Patch, tb: Table) *const TableClock {
        return switch (tb) {
            .morph => &self.morph_clock,
            .pitch => &self.pitch_clock,
            .filter => &self.filter_clock,
        };
    }

    pub fn nibA(self: *const Patch) u4 {
        return @truncate(self.adsr >> 12);
    }
    pub fn nibD(self: *const Patch) u4 {
        return @truncate(self.adsr >> 8);
    }
    pub fn nibS(self: *const Patch) u4 {
        return @truncate(self.adsr >> 4);
    }
    pub fn nibR(self: *const Patch) u4 {
        return @truncate(self.adsr);
    }
};

pub fn defaultPatch() Patch {
    var p = Patch{};
    // name it after what it is; the rack shows this until you rename it.
    // Morph 0 on the built-in table is a SAW — the saw-solo echo — and
    // the tail is what the synth is named for.
    const n = "AFTERGLOW";
    @memcpy(p.name[0..n.len], n);
    return p;
}

// ------------------------------------------------------- the frame data

/// How small a mip frame may get: below 16 samples a frame holds fewer
/// than 8 harmonics and the chain has nothing left to protect.
pub const MIN_MIP_FLEN: u32 = 16;
/// 4096 (the frame rail's ceiling) halves eight times to 16 — plus
/// level 0 itself.
pub const MAX_MIPS: usize = 9;

/// A wavetable the oscillator can play: `levels` band-limited copies,
/// level 0 the original (`frames` frames of `frame_len` samples, frame
/// f at `data[f*frame_len ..]`), level k the same frames at
/// `frame_len >> k` samples each, low-passed for its own Nyquist —
/// laid out level after level in one buffer. The rack builds these in
/// the DEVICE-STOPPED cycle (from S## PCM, or the built-in generator)
/// and hands the bank's worth to every slot; the audio thread only ever
/// READS them, and a swap rides the same stopped cycle that built them.
pub const FrameSet = struct {
    data: []const f32 = &.{},
    frame_len: u32 = 0,
    frames: u32 = 0,
    /// Mip levels present in `data` (1 = level 0 only, the pre-mips
    /// shape — every hand-built test set stays valid unchanged).
    levels: u8 = 1,

    /// Can a note play this? An empty S## (or one too short for a
    /// single frame) renders SILENCE and the face says so — a receipt,
    /// not a mystery (DESIGN-DUSK §10).
    pub fn ok(self: *const FrameSet) bool {
        return self.frames > 0 and self.frame_len >= 2 and
            self.data.len >= self.frames * self.frame_len;
    }

    /// Level k's frame length. Exact: the chain only ever halves.
    pub fn levelLen(self: *const FrameSet, k: u8) u32 {
        return self.frame_len >> @intCast(k);
    }

    /// Where level k starts in `data`.
    pub fn levelOff(self: *const FrameSet, k: u8) usize {
        var off: usize = 0;
        var j: u8 = 0;
        while (j < k) : (j += 1) off += @as(usize, self.frames) * (self.frame_len >> @intCast(j));
        return off;
    }
};

/// How many mip levels a frame length supports: halve while the result
/// stays even-divisible and holds at least MIN_MIP_FLEN samples. A
/// frame length that goes odd stops the chain (a 100-sample frame:
/// 100 → 50 → 25 stops at 50) — decimating an odd cycle would shift
/// its period, which is a pitch error, not a filter.
pub fn mipLevels(frame_len: u32) u8 {
    var k: u8 = 1;
    var l = frame_len;
    while (k < MAX_MIPS and l % 2 == 0 and l / 2 >= MIN_MIP_FLEN) : (k += 1) l /= 2;
    return k;
}

/// The whole set's sample count, all levels.
pub fn mipTotalLen(frames: u32, frame_len: u32, levels: u8) usize {
    var total: usize = 0;
    var k: u8 = 0;
    while (k < levels) : (k += 1) total += @as(usize, frames) * (frame_len >> @intCast(k));
    return total;
}

/// The half-band FIR's half-width: 63 taps total, every even tap but
/// the centre zero by construction, ~74 dB of Blackman stopband — past
/// audibility for wavetable material.
const HB_M: usize = 31;

/// Fill the mip chain. `data` holds level 0 in place at its head and
/// room for `mipTotalLen(...)` in all; each level is built from the
/// one above it by CIRCULAR half-band filtering per frame (a frame is
/// one cycle of a waveform, so circular is exact — no edge case, no
/// transient) and decimation by two. Pure arithmetic in a fixed order:
/// deterministic, golden-render safe.
pub fn buildMips(data: []f32, frames: u32, frame_len: u32, levels: u8) void {
    std.debug.assert(data.len >= mipTotalLen(frames, frame_len, levels));
    if (levels <= 1) return;
    // the kernel: windowed-sinc half-band, normalized to exact DC unity
    var h: [HB_M + 1]f64 = undefined; // h[0] = centre, h[n] = tap ±n
    h[0] = 0.5;
    var sum: f64 = 0.5;
    for (1..HB_M + 1) |n| {
        const x = @as(f64, @floatFromInt(n));
        const sinc = @sin(std.math.pi * x / 2.0) / (std.math.pi * x / 2.0);
        const w = 0.42 + 0.5 * @cos(std.math.pi * x / HB_M) +
            0.08 * @cos(2.0 * std.math.pi * x / HB_M);
        h[n] = 0.5 * sinc * w;
        sum += 2.0 * h[n];
    }
    for (&h) |*v| v.* /= sum;

    var src_off: usize = 0;
    var src_len: u32 = frame_len;
    var k: u8 = 1;
    while (k < levels) : (k += 1) {
        const dst_len = src_len / 2;
        const dst_off = src_off + @as(usize, frames) * src_len;
        for (0..frames) |f| {
            const src = data[src_off + f * src_len ..][0..src_len];
            const dst = data[dst_off + f * dst_len ..][0..dst_len];
            for (dst, 0..) |*o, j| {
                const c = 2 * j;
                var acc: f64 = h[0] * src[c];
                var n: usize = 1;
                while (n <= HB_M) : (n += 2) {
                    const a = src[(c + n) % src_len];
                    const b = src[(c + src_len - (n % src_len)) % src_len];
                    acc += h[n] * (@as(f64, a) + @as(f64, b));
                }
                o.* = @floatCast(acc);
            }
        }
        src_off = dst_off;
        src_len = dst_len;
    }
}

/// Which mip a phase increment wants: the smallest level whose frame
/// advances at most one sample per output sample — content under
/// Nyquist by construction. `raw` reads level 0 forever.
pub fn mipLevel(set: *const FrameSet, inc: f64, alias: Alias) u8 {
    if (alias == .raw or set.levels <= 1) return 0;
    var k: u8 = 0;
    var e = inc;
    while (e > 1.0 and k + 1 < set.levels) : (k += 1) e *= 0.5;
    return k;
}

/// THE BUILT-IN MORPH TABLE's geometry (s93 ruling 7): a band-limited
/// saw -> pulse -> sine morph, generated additively — no file, no
/// randomness, byte-identical forever. 64 harmonics keeps it bright;
/// its mips ride the same chain as everything else's (one code path).
pub const BUILTIN_FRAMES: usize = 32;
pub const BUILTIN_FLEN: usize = 512;
pub const BUILTIN_HARMONICS: usize = 64;

/// Fill `data` (BUILTIN_FRAMES * BUILTIN_FLEN floats) with the built-in
/// table. Pure function of nothing; the rack allocates and calls once
/// per graph build. Harmonic AMPLITUDES are interpolated (not the
/// waveforms), so the morph moves through timbres instead of crossfading
/// two static shapes at the segment ends.
pub fn fillBuiltin(data: []f32) void {
    std.debug.assert(data.len >= BUILTIN_FRAMES * BUILTIN_FLEN);
    var peak: f32 = 0;
    for (0..BUILTIN_FRAMES) |f| {
        const mt = @as(f64, @floatFromInt(f)) / @as(f64, BUILTIN_FRAMES - 1);
        const frame = data[f * BUILTIN_FLEN ..][0..BUILTIN_FLEN];
        for (frame, 0..) |*v, i| {
            const x = @as(f64, @floatFromInt(i)) / @as(f64, BUILTIN_FLEN);
            var acc: f64 = 0;
            var k: usize = 1;
            while (k <= BUILTIN_HARMONICS) : (k += 1) {
                const kf = @as(f64, @floatFromInt(k));
                // saw: every harmonic at 1/k; square: odd at 1/k;
                // sine: fundamental only.
                const saw_a = 1.0 / kf;
                const sqr_a = if (k % 2 == 1) 1.0 / kf else 0.0;
                const sin_a: f64 = if (k == 1) 1.0 else 0.0;
                const a = if (mt < 0.5)
                    saw_a + (sqr_a - saw_a) * (mt * 2.0)
                else
                    sqr_a + (sin_a - sqr_a) * ((mt - 0.5) * 2.0);
                acc += a * @sin(2.0 * std.math.pi * kf * x);
            }
            v.* = @floatCast(acc);
        }
    }
    for (data[0 .. BUILTIN_FRAMES * BUILTIN_FLEN]) |v| peak = @max(peak, @abs(v));
    if (peak > 0) {
        const g = 0.95 / peak;
        for (data[0 .. BUILTIN_FRAMES * BUILTIN_FLEN]) |*v| v.* *= g;
    }
}

// ------------------------------------------------------------ note maths

/// IT internal note (1..120) + a cent offset -> Hz. The SAME anchor as
/// `dust.sidFreq` (IT note 70 is A-5 = 440 Hz), so a C-4 typed on a
/// DUSK column and a DUST column is the same pitch. ONE CONVERSION,
/// ONCE (the I.3d++ lesson): the caller sums everything in cents and
/// lands here exactly one time per pitch EVENT — note-on, a pitch-table
/// step, a glide's landing.
pub fn noteHz(note: u8, cents: f64) f64 {
    const semis = @as(f64, @floatFromInt(@as(i32, note) - 70)) + cents / 100.0;
    return 440.0 * @exp2(semis / 12.0);
}

/// The IT note markers a DUSK cell can carry (shared encoding with the
/// whole grid, so transpose and dumps stay uniform).
pub const NOTE_FADE: u8 = 253; // ~~~
pub const NOTE_CUT: u8 = 254; // ^^^
pub const NOTE_OFF: u8 = 255; // ===

/// One DUSK cell, as the synth reads it — the player converts from the
/// IT cell (this module stays pure, no `itf` import). Letter a reads
/// note and ins; vel/fx/param are carried so XIV.f can land without
/// reshaping the player's hand-over.
pub const Cell = struct {
    note: u8 = 0,
    /// the PATCH ADDRESS, K01..K20 as $01..$20; 0 = keep the current
    ins: u8 = 0,
    vel: ?u8 = null,
    fx: u8 = 0,
    param: u8 = 0,
};

// ------------------------------------------------------ the amp ADSR

/// The 6581's rate-counter periods, in PAL cycles per envelope step —
/// the datasheet's own table (attack times 2 ms..8 s = period * 256
/// cycles; decay/release run the same periods ~3x through the ladder).
pub const RATE_CYCLES: [16]u32 = .{
    9,     32,    63,    95,    149,   220,  267,  313,
    392,   977,   1954,  3126,  3907,  11720, 19532, 31251,
};

/// The exponential ladder: below each counter threshold the fall slows
/// by the next factor — the piecewise curve every SID release wears.
inline fn ladderDiv(level: u8) u32 {
    if (level > 0x5D) return 1;
    if (level > 0x36) return 2;
    if (level > 0x1A) return 4;
    if (level > 0x0E) return 8;
    if (level > 0x06) return 16;
    return 30;
}

pub const EnvStage = enum(u3) { idle, attack, decay, sustain, release };

/// One instance's envelope run: an 8-bit counter stepped on a fractional
/// sample accumulator (at 44.1 kHz a fast attack steps more than once
/// per sample — the while in `advance` spends them all).
pub const EnvRun = struct {
    stage: EnvStage = .idle,
    level: u8 = 0,
    /// samples until the next counter step (fractional: the chip steps
    /// on a ~1 MHz grid we are 22x coarser than)
    wait: f64 = 0,
    /// a cut in flight: run the release at the fastest nibble whatever
    /// the patch says — `^^^` must beat a 24 s tail, click-free
    fast: bool = false,
};

// ---------------------------------------------------------------- the ring

/// Lock-free single-producer (UI) single-consumer (audio) command ring —
/// dust's, one synth over. The UI thread never touches an instance.
pub const CmdKind = enum(u8) { note_on = 1, note_off = 2, all_off = 3, patch = 4 };

const Ring = struct {
    const CAP = 32;
    buf: [CAP]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(0)),
    head: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    tail: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn push(self: *Ring, v: u32) bool {
        const tl = self.tail.load(.monotonic);
        const hd = self.head.load(.acquire);
        if (tl -% hd >= CAP) return false; // full: drop (jam events are best-effort)
        self.buf[tl % CAP].store(v, .monotonic);
        self.tail.store(tl +% 1, .release);
        return true;
    }

    fn pop(self: *Ring) ?u32 {
        const hd = self.head.load(.monotonic);
        const tl = self.tail.load(.acquire);
        if (hd == tl) return null;
        const v = self.buf[hd % CAP].load(.monotonic);
        self.head.store(hd +% 1, .release);
        return v;
    }
};

fn cmd(kind: CmdKind, a: u8, b: u8) u32 {
    return (@as(u32, @intFromEnum(kind)) << 24) | (@as(u32, b) << 8) | a;
}

// ------------------------------------------------------- the note instance

/// One sounding note: its own oscillator phase, its own envelope, its
/// own table scanners. THE SCOPE SPLIT (DESIGN-DUSK §8): everything
/// here is note-scoped; the slot owns only what every note shares.
pub const Inst = struct {
    env: EnvRun = .{},
    /// which K## this note plays — captured at note-on, read LIVE from
    /// the bank for every knob (morph, amp, ADSR nibbles), so an edit is
    /// audible on the sounding note with no rebuild
    patch_idx: u8 = 0,
    note: u8 = 0,
    /// steal order: the oldest NOTE goes whole, never a voice out of a
    /// chord (DESIGN-DUSK §8)
    born: u32 = 0,
    /// oscillator phase in samples through the LEVEL-0 frame,
    /// 0..frame_len — mip levels read it through an exact 2^-k scale
    phase: f64 = 0,
    /// phase increment per output sample at level-0 scale — the ONE
    /// place a pitch becomes a rate, recomputed only on pitch EVENTS
    inc: f64 = 0,
    /// the frames this note reads — captured at note-on; any road that
    /// swaps sets rides the device-stopped cycle and resets the pool
    set: FrameSet = .{},
    /// the patch's LEVEL, ramped per sample (XIII.e+'s millisecond, per
    /// instance because two instances can ride two patches)
    amp_cur: f32 = 1.0,

    // ---- XIV.b: the per-instance scanners and what they hold -------

    /// One scanner per table, restarted at THIS note's note-on (§7) —
    /// a release tail keeps walking its own scan under the next note.
    runs: [TABLES]TableRun = @splat(.{}),
    /// The morph table's held value (0..1). Seeded from the knob at
    /// note-on; while the table stays silent the KNOB is live instead
    /// (letter a's road, unchanged).
    h_morph: f32 = 0,
    /// The pitch table's whole output, in cents on the played note.
    h_cents: f64 = 0,
    /// A glide in flight (`PitchMode.glide_to`): the per-sample cents
    /// delta, the inc RATIO that is that delta (2^(d/1200), one
    /// multiply per sample), where it lands and how far away that is.
    gl_on: bool = false,
    gl_d: f64 = 0,
    gl_ratio: f64 = 1.0,
    gl_to: f64 = 0,
    gl_left: f64 = 0,

    // ---- XIV.c: the filter, per instance --------------------------

    /// The held filter values (the layering law): seeded from the
    /// patch base at note-on; an armed FILTER table writes them per
    /// `set_*` field. While the table stays silent the BASE is read
    /// live instead (`refreshFilter`, the morph knob's own road).
    h_cut: u16 = 1024,
    h_res: u8 = 0,
    h_lp: bool = false,
    h_bp: bool = false,
    h_hp: bool = false,
    /// The SVF's two integrator states — zeroed while bypassed, so an
    /// engage mid-note starts clean and deterministic.
    f_ic1: f32 = 0,
    f_ic2: f32 = 0,
    /// The cached coefficients + mode (recomputed on filter EVENTS
    /// only: span heads and table steps). `f_on` false = the bypass —
    /// the sample path spends NOTHING, which is the byte-identity pin.
    f_on: bool = false,
    f_lp: bool = false,
    f_bp: bool = false,
    f_hp: bool = false,
    f_k: f32 = 0,
    f_a1: f32 = 0,
    f_a2: f32 = 0,
    f_a3: f32 = 0,
    /// the DRIVE as a plain gain (drive/64) — a BASE knob, read live
    /// per span even while the table owns the rest (B14)
    f_drv: f32 = 1.0,

    // ---- the cached read state (recomputed on morph/pitch events) --

    /// the mip in use (0 with `alias: raw` or a set with no mips)
    level: u8 = 0,
    /// level's frame length and the EXACT 2^-level phase scale
    r_flen: u32 = 0,
    r_scale: f64 = 1.0,
    /// the two frames the morph blends, at the current level
    r_lo: []const f32 = &.{},
    r_hi: []const f32 = &.{},
    r_ff: f32 = 0,

    pub fn live(self: *const Inst) bool {
        return self.env.stage != .idle;
    }
    /// still held: gate up, not yet released
    pub fn held(self: *const Inst) bool {
        return switch (self.env.stage) {
            .attack, .decay, .sustain => true,
            else => false,
        };
    }
};

// --------------------------------------------------------------- the slot

pub const Slot = struct {
    /// THE BANK, LIVE (s44's law): a pointer into the session's own
    /// array, so an edit is audible on the sounding note. Null =
    /// nothing armed yet.
    bank: ?*const [PATCHES]Patch = null,
    /// The frame sets, one per K## (the rack owns the memory; index i
    /// serves patch i). Null until armed.
    sets: ?*const [PATCHES]FrameSet = null,
    /// The slot's CURRENT PATCH — the ins column sets it at note-on,
    /// the editor by hand, the `.zon` saves it. One fact, the slot owns
    /// it, last writer wins.
    patch_idx: u8 = 0,

    pool: [POOL]Inst = @splat(.{}),
    /// steal-order clock, bumped per note-on
    births: u32 = 0,

    sample_rate: f64 = 44100.0,
    /// The song's own clock, published by the player every tick — what
    /// `.per_tick`/`.per_row` table rates are measured against. The
    /// defaults are IT's 125 BPM / speed 6, so a song-locked table is
    /// musical before the transport has ever run.
    clock: Clock = .{},
    /// seeds the per-note scan rng — fixed per slot, never from a
    /// clock (THE DETERMINISM LAW)
    seed: u32 = 0x5EED_D05C,

    ring: Ring = .{},
    /// UI sets it on arm/park/stop; the audio thread silences the pool
    /// at the next span head. Taken BEFORE the event on BOTH roads (the
    /// drain and the row dispatch) — the s82 first-note-click law.
    reset_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The UI's note flash — bumped by a real note start only.
    note_trig: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// What the rack list and the strip show: the patch that last
    /// sounded, published from the audio thread.
    patch_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// Sounding instances right now — the VOICE face's pool readout.
    live_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    // ---- UI-thread producers -------------------------------------

    pub fn pushNoteOn(self: *Slot, note: u8, ins: u8) void {
        if (note == 0 or note > 120) return;
        _ = self.ring.push(cmd(.note_on, note, ins));
    }
    pub fn pushNoteOff(self: *Slot, note: u8) void {
        _ = self.ring.push(cmd(.note_off, note, 0));
    }
    pub fn pushAllOff(self: *Slot) void {
        _ = self.ring.push(cmd(.all_off, 0, 0));
    }
    /// Point the slot at another K## without playing anything (the
    /// editor's selector, and a `.zon` reopening a project).
    pub fn pushPatch(self: *Slot, idx: u8) void {
        _ = self.ring.push(cmd(.patch, idx, 0));
    }

    /// The song's clock, published by the player every tick (dust's
    /// own road, one synth over). Audio thread only.
    pub fn setClock(self: *Slot, sample_rate: f64, tick_samples: f64, row_ticks: f64) void {
        self.clock = .{
            .sample_rate = sample_rate,
            .tick_samples = tick_samples,
            .row_ticks = row_ticks,
        };
    }

    /// The scan position of one table on the NEWEST live instance —
    /// the TABLES face's playhead (the Resolution-panel law: the panel
    /// shows the newest note). UI-thread read of plain fields, racy
    /// and benign like dust's own `scanPos`.
    pub fn scanPos(self: *const Slot, tb: Table) ?u8 {
        const inst = self.newestLive() orelse return null;
        const r = &inst.runs[@intFromEnum(tb)];
        return if (r.armed) r.pos else null;
    }

    fn newestLive(self: *const Slot) ?*const Inst {
        var best: ?*const Inst = null;
        var best_age: u32 = std.math.maxInt(u32);
        for (&self.pool) |*i| {
            if (!i.live()) continue;
            const age = self.births -% i.born;
            if (age < best_age) {
                best_age = age;
                best = i;
            }
        }
        return best;
    }

    // ---- audio-thread consumer -----------------------------------

    /// A PENDING RESET IS TAKEN BY WHOEVER REACHES IT FIRST, before
    /// their own event — dust's s82 lesson verbatim: the transport's
    /// restart and row 0's note-on land in the same render call.
    fn takeReset(self: *Slot) void {
        if (!self.reset_request.swap(false, .acq_rel)) return;
        while (self.ring.pop()) |_| {} // stale intents die with the world
        self.silence();
    }

    pub fn drain(self: *Slot) void {
        self.takeReset();
        while (self.ring.pop()) |raw| {
            const kind: CmdKind = @enumFromInt(@as(u8, @truncate(raw >> 24)));
            const a: u8 = @truncate(raw);
            const b: u8 = @truncate(raw >> 8);
            switch (kind) {
                .note_on => self.noteOn(a, b),
                // a keyed release only answers a note actually held:
                // the jam fan-out sends the lifted key to every slot,
                // and lifting an old key must not cut the new one
                // (dust's own rule, instance-shaped)
                .note_off => if (a == 0) self.noteOff() else self.noteOffKey(a),
                .all_off => self.releaseAll(),
                .patch => self.selectPatch(a),
            }
        }
    }

    /// The patch this slot plays right now. Null when nothing is wired
    /// or the patch rides an engine this build does not know — both
    /// mean "make no sound", never "make the wrong one".
    pub fn patch(self: *const Slot) ?*const Patch {
        const bank = self.bank orelse return null;
        const p = &bank[@min(self.patch_idx, PATCHES - 1)];
        if (p.engine != ENGINE_DUSK_V1) return null;
        return p;
    }

    pub fn selectPatch(self: *Slot, idx: u8) void {
        if (idx >= PATCHES) return;
        self.patch_idx = idx;
        self.patch_pub.store(idx, .monotonic);
    }

    /// The row dispatch — the player hands the cell over at the row's
    /// own tick boundary. `takeReset` runs FIRST (the other road).
    pub fn row(self: *Slot, c: Cell) void {
        self.takeReset();
        switch (c.note) {
            0 => if (c.ins != 0) self.selectPatch(c.ins - 1),
            NOTE_OFF, NOTE_FADE => self.noteOff(),
            NOTE_CUT => self.cutAll(),
            else => if (c.note <= 120) self.noteOn(c.note, c.ins),
        }
    }

    fn claim(self: *Slot) *Inst {
        // an idle instance first; else STEAL THE OLDEST NOTE WHOLE — a
        // chord losing one finger mid-tail sounds broken in a way nobody
        // can diagnose (DESIGN-DUSK §8)
        for (&self.pool) |*i| {
            if (!i.live()) return i;
        }
        var oldest: *Inst = &self.pool[0];
        var best_age: u32 = 0;
        for (&self.pool) |*i| {
            const age = self.births -% i.born; // wrap-safe ordering
            if (age >= best_age) {
                best_age = age;
                oldest = i;
            }
        }
        return oldest;
    }

    /// A note-on: the held instance goes into RELEASE (its tail sings
    /// under the newcomer — the overlap that IS the polyphony's first
    /// half), and a fresh instance starts from silence.
    pub fn noteOn(self: *Slot, note: u8, ins: u8) void {
        if (ins != 0) self.selectPatch(ins - 1);
        const p = self.patch() orelse return;
        const sets = self.sets orelse return;
        const set = &sets[@min(self.patch_idx, PATCHES - 1)];
        // the previous note ends the way a note ends: by its release
        for (&self.pool) |*i| {
            if (i.held()) self.release(i);
        }
        const inst = self.claim();
        self.births +%= 1;
        inst.* = .{
            .patch_idx = self.patch_idx,
            .note = note,
            .born = self.births,
            .phase = 0,
            .set = set.*,
            .amp_cur = @as(f32, @floatFromInt(@min(p.amp, AMP_MAX))) / AMP_MAX,
            .env = .{ .stage = .attack, .level = 0, .wait = 0 },
            // the knob seeds the held value; an armed table writes over
            // it from its own step 0 below
            .h_morph = std.math.clamp(p.morph, 0.0, 1.0),
            // XIV.c — the filter base seeds the held filter the same way
            .h_cut = @min(p.filter.cutoff, FILTER_CUTOFF_MAX),
            .h_res = p.filter.resonance,
            .h_lp = p.filter.lp,
            .h_bp = p.filter.bp,
            .h_hp = p.filter.hp,
        };
        if (!inst.set.ok()) {
            // an empty S## renders SILENCE (the face says why) — the
            // instance never starts, so the pool is not spent on it
            inst.env = .{};
            return;
        }
        // XIV.b — start the scanners (XIII.b's startTables, instance-
        // scoped): position at the head (or the TAIL for a reverse
        // scan), rng seeded per note, step 0 applied so the note's
        // first sample already carries it.
        self.startTables(inst, p);
        // then the ONE conversion, with everything step 0 said summed in
        self.updateInc(inst);
        self.refreshRead(inst, p);
        self.refreshFilter(inst, p);
        _ = self.note_trig.fetchAdd(1, .monotonic);
        self.patch_pub.store(self.patch_idx, .monotonic);
    }

    /// `===` — the newest held instance lets go; its own release nibble
    /// carries it out.
    pub fn noteOff(self: *Slot) void {
        var newest: ?*Inst = null;
        var best_age: u32 = std.math.maxInt(u32);
        for (&self.pool) |*i| {
            if (!i.held()) continue;
            const age = self.births -% i.born;
            if (age < best_age) {
                best_age = age;
                newest = i;
            }
        }
        if (newest) |i| self.release(i);
    }

    /// A KEYED release (the jam's): only instances holding THIS note let
    /// go. A release meant for another key is free.
    fn noteOffKey(self: *Slot, note: u8) void {
        for (&self.pool) |*i| {
            if (i.held() and i.note == note) self.release(i);
        }
    }

    /// Every held instance lets go (SH+SPACE's all-notes-off) — a
    /// RELEASE, not a cut: the tails carry themselves out.
    pub fn releaseAll(self: *Slot) void {
        for (&self.pool) |*i| {
            if (i.held()) self.release(i);
        }
    }

    /// `^^^` — every instance runs its release at the FASTEST nibble
    /// (~6 ms): beats any tail, and cannot click the way a hard zero
    /// would.
    pub fn cutAll(self: *Slot) void {
        for (&self.pool) |*i| {
            if (!i.live()) continue;
            i.env.stage = .release;
            i.env.fast = true;
            i.env.wait = 0;
        }
    }

    fn release(self: *Slot, i: *Inst) void {
        _ = self;
        i.env.stage = .release;
        i.env.wait = 0;
    }

    /// Everything gone NOW — arm, park, transport reset. The hard stop
    /// (a restart is about to retrigger over it; the audible case is
    /// covered by the s82 ordering, not by a fade).
    pub fn silence(self: *Slot) void {
        for (&self.pool) |*i| i.* = .{};
        self.live_pub.store(0, .monotonic);
    }

    pub fn anyLive(self: *const Slot) bool {
        for (&self.pool) |*i| {
            if (i.live()) return true;
        }
        return false;
    }

    /// The loudest instance's amp-envelope counter (0-255) — the strip
    /// meter's second bar (XIV.b+), DUST's `env_pub` said in DUSK's own
    /// machinery: there is no reSID to ask, but the software ladder
    /// keeps the same 8-bit level the chip's would. Pure read; the rack
    /// publishes it after each render call.
    pub fn envPeak(self: *const Slot) u8 {
        var best: u8 = 0;
        for (&self.pool) |*i| {
            if (i.live()) best = @max(best, i.env.level);
        }
        return best;
    }

    // ---- XIV.b: the scan engine, per instance --------------------

    /// Start every enabled table for a fresh note (XIII.b's
    /// `startTables`, one scanner set per instance). Deterministic per
    /// (slot seed, patch, note, table, birth): the same file renders
    /// the same random scan, every time, forever — and two repeats of
    /// one note each get their own walk, because each is its own note.
    fn startTables(self: *Slot, inst: *Inst, p: *const Patch) void {
        for (0..TABLES) |ti| {
            const tb: Table = @enumFromInt(ti);
            inst.runs[ti] = .{};
            if (p.clockAt(tb).on()) self.armTable(inst, p, tb);
        }
    }

    /// Arm ONE table on one instance: position at the head (or the
    /// tail for a reverse scan), rng seeded, step 0 applied. Also the
    /// mid-note road — a table that gains its first row WHILE a note
    /// is held arms on the spot (the live-bank promise: you nudge a
    /// knob and HEAR it).
    fn armTable(self: *Slot, inst: *Inst, p: *const Patch, tb: Table) void {
        const c = p.clockAt(tb);
        const r = &inst.runs[@intFromEnum(tb)];
        r.* = .{};
        r.pos = if (c.dir == .rev) c.last() else 0;
        r.up = c.dir != .rev;
        r.rng = self.seed ^ (@as(u32, inst.note) << 8) ^
            (@as(u32, inst.patch_idx) << 16) ^
            (@as(u32, @intCast(@intFromEnum(tb))) << 24) ^
            (inst.born *% 0x9E37_79B9);
        if (r.rng == 0) r.rng = 1;
        r.armed = true;
        r.acc = c.stepSamples(self.clock);
        self.applyStep(inst, p, tb);
        r.steps = 1;
    }

    /// The step under one scanner, applied to ITS instance's held
    /// values. The layering law's producer half, one instance at a
    /// time: it writes held values and nothing else.
    fn applyStep(self: *Slot, inst: *Inst, p: *const Patch, tb: Table) void {
        const r = &inst.runs[@intFromEnum(tb)];
        const c = p.clockAt(tb);
        const idx: usize = @min(r.pos, c.last());
        switch (tb) {
            .morph => {
                const s = p.morph_steps[idx];
                switch (s.mode) {
                    .hold => {},
                    // percent, the knob's own dialect — clamped onto the
                    // axis whatever a hand-written file says
                    .absolute => inst.h_morph = std.math.clamp(
                        @as(f32, @floatFromInt(s.value)) / 100.0,
                        0.0,
                        1.0,
                    ),
                    .delta => inst.h_morph = std.math.clamp(
                        inst.h_morph + @as(f32, @floatFromInt(s.value)) / 100.0,
                        0.0,
                        1.0,
                    ),
                }
            },
            .pitch => {
                const s = p.pitch_steps[idx];
                switch (s.mode) {
                    .rel_semitone => {
                        inst.h_cents = @as(f64, @floatFromInt(s.value)) * 100.0;
                        inst.gl_on = false;
                    },
                    .detune_cents => {
                        inst.h_cents = @floatFromInt(s.value);
                        inst.gl_on = false;
                    },
                    .abs_note => {
                        // an absolute note becomes an offset, so the sum
                        // still converts exactly once
                        const target: i32 = @intCast(@min(@max(s.value, 1), 120));
                        inst.h_cents = @floatFromInt((target - @as(i32, inst.note)) * 100);
                        inst.gl_on = false;
                    },
                    .glide_to => {
                        // slide to `value` semitones over THIS STEP's own
                        // duration — the table's clock IS the glide speed.
                        // A cents ramp is exponential in frequency, so the
                        // per-sample delta becomes ONE inc multiply. A scan
                        // PARKED on a glide step re-applies it every
                        // interval; re-asking for the target already in
                        // flight CONTINUES the ramp (restarting from the
                        // current position would asymptote and never land).
                        const to = @as(f64, @floatFromInt(s.value)) * 100.0;
                        const len = c.stepSamples(self.clock);
                        if (inst.gl_on and inst.gl_to == to) {
                            // already gliding there: let it land
                        } else if (to == inst.h_cents or len < 1.0) {
                            inst.gl_on = false;
                        } else {
                            inst.gl_to = to;
                            inst.gl_left = len;
                            inst.gl_d = (to - inst.h_cents) / len;
                            inst.gl_ratio = @exp2(inst.gl_d / 1200.0);
                            inst.gl_on = true;
                        }
                    },
                }
            },
            .filter => {
                // XIV.c — every field holds unless its set_ flag is on
                // (the layering law's rule 3, DUST's filter table
                // verbatim, one chip fact fewer)
                const s = p.filter_steps[idx];
                if (s.set_cutoff) inst.h_cut = @min(s.cutoff, FILTER_CUTOFF_MAX);
                if (s.set_res) inst.h_res = s.res;
                if (s.set_mode) {
                    inst.h_lp = s.lp;
                    inst.h_bp = s.bp;
                    inst.h_hp = s.hp;
                }
            },
        }
    }

    /// The ONE conversion (I.3d++): note + the pitch table's cents ->
    /// a level-0 phase increment. Called on pitch EVENTS only; a glide
    /// rides its precomputed ratio between events.
    fn updateInc(self: *Slot, inst: *Inst) void {
        inst.inc = noteHz(inst.note, inst.h_cents) *
            @as(f64, @floatFromInt(inst.set.frame_len)) / self.sample_rate;
    }

    /// What the morph IS right now: an armed table's held value, or the
    /// live knob (letter a's road — reading the bank per span is what
    /// makes a knob nudge audible on the sounding note).
    fn morphOf(inst: *const Inst, p: *const Patch) f32 {
        if (inst.runs[@intFromEnum(Table.morph)].armed) return inst.h_morph;
        return std.math.clamp(p.morph, 0.0, 1.0);
    }

    /// Recompute the cached read state: the mip level the pitch asks
    /// for (unless `alias: raw`), and the two frames the morph blends
    /// at that level. Cheap — a handful of index arithmetic — and run
    /// only at span heads and on morph/pitch events.
    fn refreshRead(self: *Slot, inst: *Inst, p: *const Patch) void {
        _ = self;
        const set = &inst.set;
        inst.level = mipLevel(set, inst.inc, p.alias);
        const fl = set.levelLen(inst.level);
        inst.r_flen = fl;
        inst.r_scale = 1.0 / @as(f64, @floatFromInt(@as(u32, 1) << @intCast(inst.level)));
        const off = set.levelOff(inst.level);
        const m = morphOf(inst, p);
        const mpos = m * @as(f32, @floatFromInt(set.frames - 1));
        const f0: u32 = @intFromFloat(mpos);
        const f1: u32 = @min(f0 + 1, set.frames - 1);
        inst.r_ff = mpos - @as(f32, @floatFromInt(f0));
        inst.r_lo = set.data[off + @as(usize, f0) * fl ..][0..fl];
        inst.r_hi = set.data[off + @as(usize, f1) * fl ..][0..fl];
    }

    /// XIV.c — recompute the cached SVF coefficients from what the
    /// filter IS right now: the held values while the FILTER table is
    /// armed, the LIVE base knobs while it is silent (the morph knob's
    /// own two roads). Run on filter EVENTS only — span heads and table
    /// steps — and the empty mode early-outs before any arithmetic: a
    /// patch with no filter dialed costs zero and renders letter-b's
    /// bytes.
    fn refreshFilter(self: *Slot, inst: *Inst, p: *const Patch) void {
        const armed = inst.runs[@intFromEnum(Table.filter)].armed;
        const lp = if (armed) inst.h_lp else p.filter.lp;
        const bp = if (armed) inst.h_bp else p.filter.bp;
        const hp = if (armed) inst.h_hp else p.filter.hp;
        inst.f_on = lp or bp or hp;
        if (!inst.f_on) {
            // bypassed: the state dies with the mode, so a later engage
            // starts from zero — deterministic, and nothing lingers
            inst.f_ic1 = 0;
            inst.f_ic2 = 0;
            return;
        }
        inst.f_lp = lp;
        inst.f_bp = bp;
        inst.f_hp = hp;
        inst.f_drv = @as(f32, @floatFromInt(p.filter.drive)) /
            @as(f32, @floatFromInt(DRIVE_UNITY));
        const cut: u16 = if (armed) inst.h_cut else @min(p.filter.cutoff, FILTER_CUTOFF_MAX);
        const res: u8 = if (armed) inst.h_res else p.filter.resonance;
        // coefficients in f64, stored f32 (the dsp.zig convention)
        const fc = @min(cutoffHz(cut), FILTER_FC_CAP * self.sample_rate);
        const g = @tan(std.math.pi * fc / self.sample_rate);
        const k = resDamping(res); // B14: exact 0 at $FF — the bite bounds it
        const a1 = 1.0 / (1.0 + g * (g + k));
        inst.f_k = @floatCast(k);
        inst.f_a1 = @floatCast(a1);
        inst.f_a2 = @floatCast(g * a1);
        inst.f_a3 = @floatCast(g * g * a1);
    }

    /// One sample through the instance's SVF (the trapezoidal form:
    /// two states, three coefficients) — the selected outputs SUM, the
    /// chip's own convention (LP+HP is the notch). THE BITE (B14): the
    /// state ENERGY is watched every sample; above the unity dead zone
    /// the whole state vector shrinks uniformly (the Van der Pol
    /// limiter — a uniform scale cannot detune, see the block comment
    /// at `BITE_HARDNESS`), and that is the ONLY reason regeneration
    /// is a whistle instead of an overflow.
    inline fn svf(inst: *Inst, x: f32) f32 {
        const v3 = x - inst.f_ic2;
        const v1 = inst.f_a1 * inst.f_ic1 + inst.f_a2 * v3;
        const v2 = inst.f_ic2 + inst.f_a2 * inst.f_ic1 + inst.f_a3 * v3;
        var b1 = 2.0 * v1 - inst.f_ic1;
        var b2 = 2.0 * v2 - inst.f_ic2;
        const e = b1 * b1 + b2 * b2;
        if (e > 1.0) {
            const s = 1.0 / (1.0 + BITE_HARDNESS * (e - 1.0));
            b1 *= s;
            b2 *= s;
        }
        inst.f_ic1 = b1;
        inst.f_ic2 = b2;
        var y: f32 = 0;
        if (inst.f_lp) y += v2;
        if (inst.f_bp) y += v1;
        if (inst.f_hp) y += x - inst.f_k * v1 - v2;
        return y;
    }

    // ---- the envelope, per sample --------------------------------

    /// Samples per envelope counter step for a nibble, at this slot's
    /// rate — the chip's period table re-based from PAL cycles.
    inline fn stepSamplesEnv(self: *const Slot, nib: u4) f64 {
        return @as(f64, @floatFromInt(RATE_CYCLES[nib])) * self.sample_rate / PAL_CLOCK;
    }

    /// Advance one instance's envelope by one sample; returns the gain
    /// AFTER the step. Fractional accumulator: a fast attack steps more
    /// than once per output sample and the while spends them all.
    fn envAdvance(self: *Slot, i: *Inst, p: *const Patch) f32 {
        var e = &i.env;
        if (e.stage == .idle) return 0;
        e.wait -= 1.0;
        while (e.wait <= 0) {
            switch (e.stage) {
                .idle => break,
                .attack => {
                    if (e.level == 255) {
                        e.stage = .decay;
                        e.wait += self.stepSamplesEnv(p.nibD()) * @as(f64, @floatFromInt(ladderDiv(e.level)));
                    } else {
                        e.level += 1;
                        e.wait += self.stepSamplesEnv(p.nibA());
                    }
                },
                .decay => {
                    const sus: u8 = @as(u8, p.nibS()) * 17;
                    if (e.level <= sus) {
                        e.stage = .sustain;
                        break;
                    }
                    e.level -= 1;
                    e.wait += self.stepSamplesEnv(p.nibD()) * @as(f64, @floatFromInt(ladderDiv(e.level)));
                },
                .sustain => break, // holds until noteOff; costs nothing
                .release => {
                    if (e.level == 0) {
                        e.stage = .idle;
                        break;
                    }
                    e.level -= 1;
                    const nib: u4 = if (e.fast) 0 else p.nibR();
                    e.wait += self.stepSamplesEnv(nib) * @as(f64, @floatFromInt(ladderDiv(e.level)));
                },
            }
        }
        if (e.stage == .sustain) {
            // a live sustain EDIT can only lower it, the chip's own way
            const sus: u8 = @as(u8, p.nibS()) * 17;
            if (e.level > sus) {
                e.stage = .decay;
                e.wait = self.stepSamplesEnv(p.nibD()) * @as(f64, @floatFromInt(ladderDiv(e.level)));
            }
        }
        return @as(f32, @floatFromInt(e.level)) / 255.0;
    }

    // ---- the oscillator ------------------------------------------

    /// Render `out.len` mono samples, ADDING into `out`. The scanners
    /// advance INSIDE the sample loop on their own accumulators, so a
    /// table step lands on its exact sample — the XIII.b promise, with
    /// no span sub-slicing needed. The one-sample step floor bounds the
    /// catch-up while; a table cannot spin the audio thread.
    pub fn render(self: *Slot, out: []f32) void {
        const bank = self.bank orelse return;
        var live: u8 = 0;
        for (&self.pool) |*inst| {
            if (!inst.live()) continue;
            const p = &bank[@min(inst.patch_idx, PATCHES - 1)];
            if (p.engine != ENGINE_DUSK_V1) {
                // the bank slot changed engines under a sounding note:
                // LEFT ALONE means silence, never a misread
                inst.env = .{};
                continue;
            }
            const set = &inst.set;
            if (!set.ok()) {
                inst.env = .{};
                continue;
            }
            live += 1;
            // SPAN HEAD: a table that gained its first row under a held
            // note arms on the spot; the knob, the alias switch and any
            // step edit are re-read — the live-bank promise.
            inline for (0..TABLES) |ti| {
                const tb: Table = @enumFromInt(ti);
                if (!inst.runs[ti].armed and p.clockAt(tb).on())
                    self.armTable(inst, p, tb);
            }
            self.updateInc(inst);
            self.refreshRead(inst, p);
            self.refreshFilter(inst, p);
            const fl0 = set.frame_len;
            const flf = @as(f64, @floatFromInt(fl0));
            // the patch's LEVEL, ramped over ~1 ms (XIII.e+'s law): a
            // knob that jumps is a click
            const amp_tgt = @as(f32, @floatFromInt(@min(p.amp, AMP_MAX))) / AMP_MAX;
            const amp_d: f32 = 1000.0 / @as(f32, @floatCast(self.sample_rate));
            for (out) |*o| {
                const g = self.envAdvance(inst, p);
                if (inst.env.stage == .idle) break;
                // the scanners: each spends the samples its clock owes.
                // stepSamples >= 1 bounds the while by the span itself.
                // A filter step dirties only the filter (its own cheap
                // recompute); the other two share the pitch/read path.
                var dirty = false;
                var fdirty = false;
                inline for (0..TABLES) |ti| {
                    const tb: Table = @enumFromInt(ti);
                    const r = &inst.runs[ti];
                    if (r.armed and p.clockAt(tb).on()) {
                        r.acc -= 1.0;
                        while (r.acc <= 0) {
                            advanceScan(p.clockAt(tb), r);
                            self.applyStep(inst, p, tb);
                            r.acc += p.clockAt(tb).stepSamples(self.clock);
                            r.steps +%= 1;
                            if (tb == .filter) fdirty = true else dirty = true;
                        }
                    }
                }
                if (inst.gl_on) {
                    // the ramp: one add, one multiply — exact at landing
                    inst.h_cents += inst.gl_d;
                    inst.inc *= inst.gl_ratio;
                    inst.gl_left -= 1.0;
                    if (inst.gl_left <= 0) {
                        inst.h_cents = inst.gl_to;
                        inst.gl_on = false;
                        dirty = true; // snap: recompute inc exactly
                    } else {
                        // a glide can cross a mip boundary mid-flight
                        const lv = mipLevel(set, inst.inc, p.alias);
                        if (lv != inst.level) dirty = true;
                    }
                }
                if (dirty) {
                    self.updateInc(inst);
                    self.refreshRead(inst, p);
                }
                if (fdirty) {
                    self.refreshFilter(inst, p);
                    fdirty = false;
                }
                const ps = inst.phase * inst.r_scale; // exact ×1.0 at level 0
                const ia: u32 = @intFromFloat(ps);
                const ib: u32 = if (ia + 1 >= inst.r_flen) 0 else ia + 1;
                const pf: f32 = @floatCast(ps - @as(f64, @floatFromInt(ia)));
                const s0 = inst.r_lo[ia] + (inst.r_lo[ib] - inst.r_lo[ia]) * pf;
                const s1 = inst.r_hi[ia] + (inst.r_hi[ib] - inst.r_hi[ia]) * pf;
                var a = inst.amp_cur;
                if (a != amp_tgt) {
                    a = if (a < amp_tgt)
                        @min(a + amp_d, amp_tgt)
                    else
                        @max(a - amp_d, amp_tgt);
                    inst.amp_cur = a;
                }
                // OSC > SVF > env x level (the subtractive order): the
                // envelope's zero stays the note's zero, and the bypass
                // spends nothing — the byte-identity pin. The DRIVE
                // (B14) is the gain into the filter's throat.
                var smp = s0 + (s1 - s0) * inst.r_ff;
                if (inst.f_on) smp = svf(inst, smp * inst.f_drv);
                o.* += smp * g * a;
                inst.phase += inst.inc;
                if (inst.phase >= flf) inst.phase -= flf;
                if (inst.phase >= flf or inst.phase < 0) inst.phase = 0; // rail: absurd inc
            }
        }
        self.live_pub.store(live, .monotonic);
    }
};

// ---------------------------------------------------------- the DC block

/// One-pole DC blocker, dust's twin (a drum break scanned as frames can
/// carry real offset; the built-in table does not, and then this is
/// arithmetic that changes nothing).
pub const DC_HZ: f32 = 5.0;

pub const DcBlock = struct {
    r: f32 = 0.999,
    x1: f32 = 0,
    y1: f32 = 0,

    pub fn config(self: *DcBlock, sample_rate: u32) void {
        const sr = @as(f32, @floatFromInt(@max(sample_rate, 1)));
        self.r = 1.0 - (2.0 * std.math.pi * DC_HZ / sr);
    }
    pub fn reset(self: *DcBlock) void {
        self.x1 = 0;
        self.y1 = 0;
    }
    pub fn process(self: *DcBlock, buf: []f32) void {
        var x1 = self.x1;
        var y1 = self.y1;
        const r = self.r;
        for (buf) |*v| {
            const x = v.*;
            const y = x - x1 + r * y1;
            x1 = x;
            y1 = y;
            v.* = y;
        }
        self.x1 = x1;
        self.y1 = y1;
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

fn testSet(data: []const f32, frame_len: u32) FrameSet {
    return .{
        .data = data,
        .frame_len = frame_len,
        .frames = @intCast(data.len / frame_len),
    };
}

/// A slot wired to a bank and a one-patch set, for the pins below.
const TestBed = struct {
    bank: [PATCHES]Patch = @splat(defaultPatch()),
    sets: [PATCHES]FrameSet = @splat(.{}),
    slot: Slot = .{},

    fn wire(self: *TestBed, set: FrameSet) void {
        for (&self.sets) |*s| s.* = set;
        self.slot = .{ .bank = &self.bank, .sets = &self.sets, .sample_rate = 44100.0 };
    }
};

test "dusk: note anchor matches dust (IT note 70 = A-5 = 440 Hz)" {
    try t.expectApproxEqAbs(@as(f64, 440.0), noteHz(70, 0), 1e-9);
    try t.expectApproxEqAbs(@as(f64, 880.0), noteHz(82, 0), 1e-6);
    try t.expectApproxEqAbs(@as(f64, 440.0 * std.math.pow(f64, 2.0, 1.0 / 1200.0)), noteHz(70, 1), 1e-6);
}

test "dusk: a blank K## IS the default patch, and it is named" {
    const p = defaultPatch();
    try t.expect(p.isBlank());
    try t.expectEqualStrings("AFTERGLOW", p.nameTrim());
    try t.expectEqual(@as(u16, 0x00F6), p.adsr);
    var q = defaultPatch();
    q.morph = 0.5;
    try t.expect(!q.isBlank());
    // XIV.b's fields count too: a dialed table or the alias switch is
    // an authored fact, not a blank
    var r = defaultPatch();
    r.morph_clock.len = 1;
    try t.expect(!r.isBlank());
    var s = defaultPatch();
    s.alias = .raw;
    try t.expect(!s.isBlank());
}

test "dusk: the default patch SOUNDS and ENDS (the saw-solo law, both halves)" {
    const flat: [64]f32 = @splat(0.5); // one DC-ish frame: enough to see the envelope
    var bed = TestBed{};
    bed.wire(testSet(&flat, 64));
    bed.slot.noteOn(70, 0);
    var buf: [512]f32 = @splat(0);
    bed.slot.render(&buf);
    var peak: f32 = 0;
    for (buf) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.05); // sounds (2 ms attack is done inside 512 samples)
    bed.slot.noteOff();
    // R=6 is ~204 ms of ladder; render 300 ms and demand silence + idle
    var left: usize = 44100 * 3 / 10;
    while (left > 0) {
        var chunk: [256]f32 = @splat(0);
        const n = @min(left, chunk.len);
        bed.slot.render(chunk[0..n]);
        left -= n;
    }
    try t.expect(!bed.slot.anyLive());
    var tail: [64]f32 = @splat(0);
    bed.slot.render(&tail);
    for (tail) |v| try t.expectEqual(@as(f32, 0), v);
}

test "dusk: attack 0 reaches full in ~2.3 ms and level tracks the ladder" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.bank[0].adsr = 0x00F0; // A=0 D=0 S=F R=0
    bed.slot.noteOn(70, 0);
    // 2.34 ms at 44.1k is ~103 samples; by 150 the attack must be done
    var buf: [150]f32 = @splat(0);
    bed.slot.render(&buf);
    try t.expectEqual(@as(u8, 255), bed.slot.pool[0].env.level);
    try t.expectEqual(EnvStage.sustain, bed.slot.pool[0].env.stage);
}

test "dusk: a release tail SINGS UNDER the next note (two live instances)" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.slot.noteOn(70, 0);
    var buf: [256]f32 = @splat(0);
    bed.slot.render(&buf);
    bed.slot.noteOn(74, 0); // sends the first into release, starts the second
    var n: usize = 0;
    for (&bed.slot.pool) |*i| {
        if (i.live()) n += 1;
    }
    try t.expectEqual(@as(usize, 2), n);
    var held: usize = 0;
    for (&bed.slot.pool) |*i| {
        if (i.held()) held += 1;
    }
    try t.expectEqual(@as(usize, 1), held); // exactly the newcomer
}

test "dusk: ^^^ beats a 24-second tail in milliseconds" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.bank[0].adsr = 0x00FF; // R=F: 24 s of ladder
    bed.slot.noteOn(70, 0);
    var buf: [256]f32 = @splat(0);
    bed.slot.render(&buf);
    bed.slot.cutAll();
    // the fast release is nibble 0: ~18 ms of ladder, give it 30 ms
    var left: usize = 44100 * 3 / 100;
    while (left > 0) {
        var chunk: [256]f32 = @splat(0);
        const n = @min(left, chunk.len);
        bed.slot.render(chunk[0..n]);
        left -= n;
    }
    try t.expect(!bed.slot.anyLive());
}

test "dusk: the pool steals the OLDEST note whole" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.bank[0].adsr = 0x00FF; // long tails so every instance stays live
    var k: u8 = 0;
    while (k < POOL + 2) : (k += 1) {
        bed.slot.noteOn(40 + k, 0);
        var buf: [16]f32 = @splat(0);
        bed.slot.render(&buf);
    }
    var lowest_note: u8 = 255;
    var live: usize = 0;
    for (&bed.slot.pool) |*i| {
        if (!i.live()) continue;
        live += 1;
        lowest_note = @min(lowest_note, i.note);
    }
    try t.expectEqual(POOL, live);
    // notes 40 and 41 were stolen; 42 survives as the oldest
    try t.expectEqual(@as(u8, 42), lowest_note);
}

test "dusk: the morph knob blends adjacent frames" {
    // two frames: all -1 and all +1; morph half-way reads 0
    var data: [16]f32 = undefined;
    for (data[0..8]) |*v| v.* = -1.0;
    for (data[8..16]) |*v| v.* = 1.0;
    var bed = TestBed{};
    bed.wire(testSet(&data, 8));
    bed.bank[0].adsr = 0x00F0;
    bed.bank[0].morph = 0.5;
    bed.slot.noteOn(70, 0);
    // run the attack out, then look at the raw blend
    var warm: [256]f32 = @splat(0);
    bed.slot.render(&warm);
    var buf: [32]f32 = @splat(0);
    bed.slot.render(&buf);
    for (buf) |v| try t.expectApproxEqAbs(@as(f32, 0.0), v, 1e-5);
    bed.bank[0].morph = 1.0; // live knob: the same note now reads frame 1
    var buf2: [32]f32 = @splat(0);
    bed.slot.render(&buf2);
    for (buf2) |v| try t.expectApproxEqAbs(@as(f32, 1.0), v, 1e-5);
}

test "dusk: a foreign engine byte is LEFT ALONE - no sound, ever" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.bank[0].engine = 9;
    bed.slot.noteOn(70, 0);
    try t.expect(!bed.slot.anyLive());
    var buf: [64]f32 = @splat(0);
    bed.slot.render(&buf);
    for (buf) |v| try t.expectEqual(@as(f32, 0), v);
}

test "dusk: an empty S## renders SILENCE, not a crash" {
    var bed = TestBed{};
    bed.wire(.{}); // no data at all
    bed.slot.noteOn(70, 0);
    try t.expect(!bed.slot.anyLive());
}

test "dusk: a reset drains stale intents BEFORE the event (the s82 law)" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.slot.noteOn(70, 0);
    var buf: [64]f32 = @splat(0);
    bed.slot.render(&buf);
    bed.slot.pushNoteOn(60, 0); // a stale intent from the old world
    bed.slot.reset_request.store(true, .release);
    bed.slot.row(.{ .note = 72 }); // the row dispatch reaches it first
    try t.expect(bed.slot.anyLive());
    var live: usize = 0;
    for (&bed.slot.pool) |*i| {
        if (i.live()) {
            live += 1;
            try t.expectEqual(@as(u8, 72), i.note); // 60 died with the world
        }
    }
    try t.expectEqual(@as(usize, 1), live);
}

test "dusk: the ins byte is a K## address - bare ins selects, note+ins stamps" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.slot.row(.{ .ins = 3 }); // bare: select K03
    try t.expectEqual(@as(u8, 2), bed.slot.patch_idx);
    bed.slot.row(.{ .note = 70, .ins = 5 });
    try t.expectEqual(@as(u8, 4), bed.slot.patch_idx);
    for (&bed.slot.pool) |*i| {
        if (i.live()) try t.expectEqual(@as(u8, 4), i.patch_idx);
    }
}

test "dusk: the built-in table is band-limited material with a saw at morph 0" {
    var data: [BUILTIN_FRAMES * BUILTIN_FLEN]f32 = undefined;
    fillBuiltin(&data);
    var peak: f32 = 0;
    for (data) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.9 and peak <= 0.951); // normalized
    // frame 0 is a saw: first half rises, no plateau — assert it is not
    // the sine (last frame), which crosses zero exactly twice
    var zx0: usize = 0;
    var zxN: usize = 0;
    const last = data[(BUILTIN_FRAMES - 1) * BUILTIN_FLEN ..][0..BUILTIN_FLEN];
    for (0..BUILTIN_FLEN - 1) |i| {
        if ((data[i] < 0) != (data[i + 1] < 0)) zx0 += 1;
        if ((last[i] < 0) != (last[i + 1] < 0)) zxN += 1;
    }
    try t.expect(zxN <= 2); // the sine end
    try t.expect(zx0 > zxN or zx0 == zxN); // saw has at least as many crossings
    // determinism: a second fill is bit-identical
    var again: [BUILTIN_FRAMES * BUILTIN_FLEN]f32 = undefined;
    fillBuiltin(&again);
    try t.expectEqualSlices(f32, &data, &again);
}

test "dusk: frame count floors and the tail past it is ignored (the Polyend shape)" {
    var data: [20]f32 = @splat(0.25);
    const set = testSet(data[0..20], 8); // 2 whole frames + a 4-sample tail
    try t.expectEqual(@as(u32, 2), set.frames);
    try t.expect(set.ok());
}

// ---------------------------------------------------- XIV.b: the tables

test "dusk tables: absolute writes the held value and HOLD IS NOT BASE" {
    // two frames -1 / +1; the table pins morph to 100% then holds — the
    // knob (0) must NOT bleed back in on the hold step
    var data: [16]f32 = undefined;
    for (data[0..8]) |*v| v.* = -1.0;
    for (data[8..16]) |*v| v.* = 1.0;
    var bed = TestBed{};
    bed.wire(testSet(&data, 8));
    bed.bank[0].adsr = 0x00F0;
    bed.bank[0].morph = 0.0; // the knob says frame 0
    bed.bank[0].morph_clock = .{ .len = 2, .rate = 4000.0 };
    bed.bank[0].morph_steps[0] = .{ .mode = .absolute, .value = 100 };
    bed.bank[0].morph_steps[1] = .{ .mode = .hold };
    bed.slot.noteOn(70, 0);
    var warm: [512]f32 = @splat(0);
    bed.slot.render(&warm);
    var buf: [64]f32 = @splat(0);
    bed.slot.render(&buf);
    // held at 100%: reads frame 1 (+1), not the knob's frame 0
    for (buf) |v| try t.expectApproxEqAbs(@as(f32, 1.0), v, 1e-5);
}

test "dusk tables: a disabled morph table leaves the KNOB live (letter a's road)" {
    var data: [16]f32 = undefined;
    for (data[0..8]) |*v| v.* = -1.0;
    for (data[8..16]) |*v| v.* = 1.0;
    var bed = TestBed{};
    bed.wire(testSet(&data, 8));
    bed.bank[0].adsr = 0x00F0;
    bed.bank[0].morph = 0.0;
    bed.slot.noteOn(70, 0);
    var warm: [256]f32 = @splat(0);
    bed.slot.render(&warm);
    bed.bank[0].morph = 1.0; // nudged mid-note, no table anywhere
    var buf: [32]f32 = @splat(0);
    bed.slot.render(&buf);
    for (buf) |v| try t.expectApproxEqAbs(@as(f32, 1.0), v, 1e-5);
}

test "dusk tables: delta accumulates and clamps on the axis rails" {
    const flat: [8]f32 = @splat(0.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    var p = &bed.bank[0];
    p.morph_clock = .{ .len = 1, .rate = 4000.0 };
    p.morph_steps[0] = .{ .mode = .delta, .value = 30 };
    bed.slot.noteOn(70, 0);
    // step 0 applied at note-on: 0.0 + 0.3
    try t.expectApproxEqAbs(@as(f32, 0.3), bed.slot.pool[0].h_morph, 1e-5);
    // ~11 samples per step at 4 kHz: run 500 samples = ~45 steps -> rail
    var buf: [500]f32 = @splat(0);
    bed.slot.render(&buf);
    try t.expectApproxEqAbs(@as(f32, 1.0), bed.slot.pool[0].h_morph, 1e-5);
}

test "dusk tables: scanners are PER INSTANCE - a tail keeps its own scan" {
    const flat: [8]f32 = @splat(0.5);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    var p = &bed.bank[0];
    p.adsr = 0x00FF; // long release: the first note stays live
    // a slow one-shot: park on the last step after walking there
    p.morph_clock = .{ .len = 4, .loop_start = 3, .rate = 4000.0 };
    p.morph_steps[0] = .{ .mode = .absolute, .value = 10 };
    p.morph_steps[3] = .{ .mode = .absolute, .value = 90 };
    bed.slot.noteOn(60, 0);
    var warm: [2048]f32 = @splat(0); // plenty for 4 steps at 4 kHz
    bed.slot.render(&warm);
    const first = &bed.slot.pool[0];
    try t.expectEqual(@as(u8, 3), first.runs[0].pos); // parked on the one-shot's end
    try t.expectApproxEqAbs(@as(f32, 0.9), first.h_morph, 1e-5);
    bed.slot.noteOn(72, 0); // the tail sings under this one
    // the NEW instance starts its own scan from the top...
    const second = bed.slot.newestLive().?;
    try t.expectEqual(@as(u8, 0), second.runs[0].pos);
    try t.expectApproxEqAbs(@as(f32, 0.1), second.h_morph, 1e-5);
    // ...and the tail's scan state is untouched
    try t.expectEqual(@as(u8, 3), first.runs[0].pos);
    try t.expectApproxEqAbs(@as(f32, 0.9), first.h_morph, 1e-5);
}

test "dusk tables: the pitch table's four modes land in cents exactly" {
    const flat: [64]f32 = @splat(0.5);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 64));
    var p = &bed.bank[0];
    p.pitch_clock = .{ .len = 1, .rate = 50.0 };
    // rel_semitone: +12 doubles the increment
    p.pitch_steps[0] = .{ .mode = .rel_semitone, .value = 12 };
    bed.slot.noteOn(70, 0);
    const inc_up = bed.slot.pool[0].inc;
    bed.slot.silence();
    p.pitch_steps[0] = .{ .mode = .rel_semitone, .value = 0 };
    bed.slot.noteOn(70, 0);
    const inc_base = bed.slot.pool[0].inc;
    try t.expectApproxEqAbs(inc_base * 2.0, inc_up, 1e-9);
    // abs_note: play 82 instead of 70 — the same doubling
    bed.slot.silence();
    p.pitch_steps[0] = .{ .mode = .abs_note, .value = 82 };
    bed.slot.noteOn(70, 0);
    try t.expectApproxEqAbs(inc_base * 2.0, bed.slot.pool[0].inc, 1e-9);
    // detune_cents: +1200 is the octave spelled fine
    bed.slot.silence();
    p.pitch_steps[0] = .{ .mode = .detune_cents, .value = 1200 };
    bed.slot.noteOn(70, 0);
    try t.expectApproxEqAbs(inc_base * 2.0, bed.slot.pool[0].inc, 1e-9);
}

test "dusk tables: glide_to ramps across its own step and LANDS exactly" {
    const flat: [64]f32 = @splat(0.5);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 64));
    var p = &bed.bank[0];
    p.adsr = 0x00F0;
    // one-shot glide: 100 Hz clock = 441 samples per step, to +12 st
    p.pitch_clock = .{ .len = 1, .loop_start = 0, .rate = 100.0 };
    p.pitch_steps[0] = .{ .mode = .glide_to, .value = 12 };
    bed.slot.noteOn(70, 0);
    const inst = &bed.slot.pool[0];
    try t.expect(inst.gl_on);
    const inc0 = noteHz(70, 0) * 64.0 / 44100.0;
    // half way: the pitch is BETWEEN the ends (a ramp, not a jump)
    var half: [220]f32 = @splat(0);
    bed.slot.render(&half);
    try t.expect(inst.inc > inc0 * 1.1 and inst.inc < inc0 * 1.9);
    // past the step: landed on exactly +1200 cents
    var rest: [400]f32 = @splat(0);
    bed.slot.render(&rest);
    try t.expectApproxEqAbs(@as(f64, 1200.0), inst.h_cents, 1e-9);
    try t.expectApproxEqAbs(inc0 * 2.0, inst.inc, 1e-9);
}

test "dusk tables: a song-locked rate follows setClock" {
    var c = TableClock{ .len = 4, .rate_mode = .per_tick, .rate = 2.0 };
    const slow = Clock{ .sample_rate = 44100.0, .tick_samples = 882.0, .row_ticks = 6.0 };
    const fast = Clock{ .sample_rate = 44100.0, .tick_samples = 441.0, .row_ticks = 6.0 };
    try t.expectApproxEqAbs(@as(f64, 1764.0), c.stepSamples(slow), 1e-9);
    try t.expectApproxEqAbs(@as(f64, 882.0), c.stepSamples(fast), 1e-9);
    c.rate_mode = .per_row;
    try t.expectApproxEqAbs(@as(f64, 1764.0 * 6.0), c.stepSamples(slow), 1e-9);
}

test "dusk tables: the scan directions walk XIII.b's loop law" {
    const c = TableClock{ .len = 4, .loop_start = 1, .rate = 50.0 };
    var r = TableRun{ .pos = 0, .armed = true };
    // fwd from OUTSIDE the loop: walks in, then loops [1..3]
    const want = [_]u8{ 1, 2, 3, 1, 2 };
    for (want) |w| {
        advanceScan(&c, &r);
        try t.expectEqual(w, r.pos);
    }
    // random is deterministic per seed
    const rc = TableClock{ .len = 8, .dir = .random, .rate = 50.0 };
    var a = TableRun{ .rng = 12345, .armed = true };
    var b = TableRun{ .rng = 12345, .armed = true };
    for (0..16) |_| {
        advanceScan(&rc, &a);
        advanceScan(&rc, &b);
        try t.expectEqual(a.pos, b.pos);
        try t.expect(a.pos < 8);
    }
}

// ------------------------------------------------------ XIV.b: the mips

test "dusk mips: the chain halves, stops before odd, floors at 16" {
    try t.expectEqual(@as(u8, 8), mipLevels(2048)); // 2048..16
    try t.expectEqual(@as(u8, 9), mipLevels(4096)); // the cap
    try t.expectEqual(@as(u8, 6), mipLevels(512)); // 512..16
    try t.expectEqual(@as(u8, 3), mipLevels(100)); // 100, 50, 25 - then 25 is odd
    try t.expectEqual(@as(u8, 1), mipLevels(8)); // under the floor: level 0 only
    try t.expectEqual(@as(usize, 2048 + 1024 + 512), mipTotalLen(1, 2048, 3));
}

test "dusk mips: a level passes its band and kills what folds" {
    // one 64-sample frame carrying harmonic 3 and harmonic 28. Level 1
    // (32 samples, band < 16) must keep 3 near unity and crush 28.
    const FL: usize = 64;
    const levels = 2;
    var data: [FL + FL / 2]f32 = undefined;
    for (data[0..FL], 0..) |*v, i| {
        const x = @as(f64, @floatFromInt(i)) / FL;
        v.* = @floatCast(@sin(2.0 * std.math.pi * 3.0 * x) +
            @sin(2.0 * std.math.pi * 28.0 * x));
    }
    buildMips(&data, 1, FL, levels);
    const mip = data[FL..][0 .. FL / 2];
    // DFT the two bins on the decimated frame
    var mag3: f64 = 0;
    var mag28: f64 = 0;
    for ([2]f64{ 3, 28 }, 0..) |k, which| {
        var re: f64 = 0;
        var im: f64 = 0;
        // harmonic 28 of the ORIGINAL folds to 32-28=4 in the 32-sample
        // frame if it survives — measure it there
        const bin: f64 = if (which == 0) k else 32.0 - k;
        for (mip, 0..) |v, i| {
            const ph = 2.0 * std.math.pi * bin * @as(f64, @floatFromInt(i)) / 32.0;
            re += v * @cos(ph);
            im -= v * @sin(ph);
        }
        const m = @sqrt(re * re + im * im) / 16.0; // /(N/2): amplitude
        if (which == 0) mag3 = m else mag28 = m;
    }
    try t.expect(mag3 > 0.9 and mag3 < 1.1); // the passband is flat
    try t.expect(mag28 < 0.02); // the folded harmonic is gone (>34 dB)
    // determinism: a second build is bit-identical
    var again: [FL + FL / 2]f32 = undefined;
    @memcpy(again[0..FL], data[0..FL]);
    buildMips(&again, 1, FL, levels);
    try t.expectEqualSlices(f32, data[FL..], again[FL..]);
}

test "dusk mips: the level follows the pitch and alias:raw pins level 0" {
    var data: [64 + 32 + 16]f32 = @splat(0.1);
    buildMips(&data, 1, 64, 3);
    const set = FrameSet{ .data = &data, .frame_len = 64, .frames = 1, .levels = 3 };
    try t.expectEqual(@as(u8, 0), mipLevel(&set, 0.8, .clean));
    try t.expectEqual(@as(u8, 1), mipLevel(&set, 1.5, .clean)); // one octave over
    try t.expectEqual(@as(u8, 2), mipLevel(&set, 3.0, .clean)); // two octaves
    try t.expectEqual(@as(u8, 2), mipLevel(&set, 100.0, .clean)); // capped by the chain
    try t.expectEqual(@as(u8, 0), mipLevel(&set, 100.0, .raw)); // the crunch switch
    try t.expectEqual(@as(usize, 64), set.levelOff(1));
    try t.expectEqual(@as(usize, 96), set.levelOff(2));
    try t.expectEqual(@as(u32, 16), set.levelLen(2));
}

// ---------------------------------------------------- XIV.c: the filter

/// RMS of a buffer — the filter tests judge energy, not phase.
fn rmsOf(buf: []const f32) f64 {
    var acc: f64 = 0;
    for (buf) |v| acc += @as(f64, v) * @as(f64, v);
    return @sqrt(acc / @as(f64, @floatFromInt(buf.len)));
}

/// One frame carrying the named harmonics at amplitude 1 each.
fn harmonicFrame(comptime FL: usize, data: *[FL]f32, harmonics: []const usize) void {
    for (data, 0..) |*v, i| {
        const x = @as(f64, @floatFromInt(i)) / FL;
        var acc: f64 = 0;
        for (harmonics) |h| acc += @sin(2.0 * std.math.pi * @as(f64, @floatFromInt(h)) * x);
        v.* = @floatCast(acc);
    }
}

test "dusk filter: the register map is 20 Hz to 20 kHz, exponential" {
    try t.expectApproxEqAbs(@as(f64, 20.0), cutoffHz(0), 1e-9);
    try t.expectApproxEqAbs(@as(f64, 20480.0), cutoffHz(2047), 1e-6);
    try t.expectApproxEqAbs(@as(f64, 641.1), cutoffHz(1024), 0.5);
    try t.expect(cutoffHz(500) < cutoffHz(501)); // monotonic
    try t.expectApproxEqAbs(cutoffHz(1000) * 2.0, cutoffHz(1000 + 205), cutoffHz(1000) * 0.01); // ~205 steps per octave
}

test "dusk filter: the resonance byte's two zones (B14)" {
    try t.expectApproxEqAbs(@as(f64, 2.0), resDamping(0), 1e-12); // Q 0.5
    try t.expectApproxEqAbs(@as(f64, 0.435), resDamping(128), 0.001); // ~Q 2.3 mid-knob
    try t.expectApproxEqAbs(@as(f64, 0.125), resDamping(0xB4), 0.001); // the old nibble-F's Q 8
    try t.expectEqual(@as(f64, 0.0), resDamping(0xF0)); // the zero-damping EDGE
    try t.expectApproxEqAbs(@as(f64, -0.25), resDamping(0xFF), 1e-12); // full regeneration
    var r: u8 = 0;
    while (r < 255) : (r += 1) try t.expect(resDamping(r) > resDamping(r + 1)); // monotonic
}

test "dusk filter: NO OUTPUT SELECTED is the bypass, byte for byte" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{ 1, 20 });
    var a = TestBed{};
    a.wire(testSet(&data, 64));
    a.slot.noteOn(70, 0);
    var buf_a: [512]f32 = @splat(0);
    a.slot.render(&buf_a);

    var b = TestBed{};
    b.wire(testSet(&data, 64));
    // cutoff and resonance dialed hard — but no output selected, so
    // the filter must stand aside entirely (B13's law)
    b.bank[0].filter.cutoff = 100;
    b.bank[0].filter.resonance = 255;
    b.slot.noteOn(70, 0);
    var buf_b: [512]f32 = @splat(0);
    b.slot.render(&buf_b);
    try t.expectEqualSlices(f32, &buf_a, &buf_b);
    try t.expect(!b.slot.pool[0].f_on);
}

test "dusk filter: LP kills the top, HP kills the bottom" {
    // harmonic 20 on note 70 sits at 8.8 kHz; the fundamental at 440
    var hi: [64]f32 = undefined;
    harmonicFrame(64, &hi, &.{20});
    var lo: [64]f32 = undefined;
    harmonicFrame(64, &lo, &.{1});

    // LP at ~1 kHz (register 1155): the 8.8 kHz line loses > 20 dB
    var bed = TestBed{};
    bed.wire(testSet(&hi, 64));
    bed.bank[0].adsr = 0x00F0;
    bed.slot.noteOn(70, 0);
    var warm: [512]f32 = @splat(0);
    bed.slot.render(&warm);
    var dry: [2048]f32 = @splat(0);
    bed.slot.render(&dry);
    bed.slot.silence();
    bed.bank[0].filter = .{ .cutoff = 1155, .lp = true };
    bed.slot.noteOn(70, 0);
    var warm2: [512]f32 = @splat(0);
    bed.slot.render(&warm2);
    var wet: [2048]f32 = @splat(0);
    bed.slot.render(&wet);
    try t.expect(rmsOf(&wet) < rmsOf(&dry) * 0.1);

    // HP at ~10 kHz (register 1842): the 440 Hz line all but vanishes
    var bed2 = TestBed{};
    bed2.wire(testSet(&lo, 64));
    bed2.bank[0].adsr = 0x00F0;
    bed2.slot.noteOn(70, 0);
    var w3: [512]f32 = @splat(0);
    bed2.slot.render(&w3);
    var dry2: [2048]f32 = @splat(0);
    bed2.slot.render(&dry2);
    bed2.slot.silence();
    bed2.bank[0].filter = .{ .cutoff = 1842, .hp = true };
    bed2.slot.noteOn(70, 0);
    var w4: [512]f32 = @splat(0);
    bed2.slot.render(&w4);
    var wet2: [2048]f32 = @splat(0);
    bed2.slot.render(&wet2);
    try t.expect(rmsOf(&wet2) < rmsOf(&dry2) * 0.05);
}

test "dusk filter: resonance rings the band - res B4 is ~16x res 0 at centre" {
    // the fundamental lands on the BP centre (440 Hz = register ~913);
    // BP gain at centre is 1/k: res 0 -> 0.5, res $B4 -> 8 (the old
    // nibble-F, relocated by B14's byte). The input is QUIET so the
    // bite stays out of the linear measurement.
    var lo: [64]f32 = undefined;
    harmonicFrame(64, &lo, &.{1});
    for (&lo) |*v| v.* *= 0.05;
    var bed = TestBed{};
    bed.wire(testSet(&lo, 64));
    bed.bank[0].adsr = 0x00F0;
    bed.bank[0].filter = .{ .cutoff = 913, .resonance = 0, .bp = true };
    bed.slot.noteOn(70, 0);
    var warm: [2048]f32 = @splat(0);
    bed.slot.render(&warm); // let the resonance build up
    var soft: [4096]f32 = @splat(0);
    bed.slot.render(&soft);
    bed.slot.silence();
    bed.bank[0].filter.resonance = 0xB4;
    bed.slot.noteOn(70, 0);
    var warm2: [8192]f32 = @splat(0);
    bed.slot.render(&warm2);
    var loud: [4096]f32 = @splat(0);
    bed.slot.render(&loud);
    const ratio = rmsOf(&loud) / rmsOf(&soft);
    try t.expect(ratio > 8.0 and ratio < 24.0);
    // ... and the note still ENDS in exact silence: the envelope's zero
    // is the note's zero, whatever the resonance was doing
    bed.slot.cutAll();
    var left: usize = 44100 / 10;
    while (left > 0) {
        var chunk: [256]f32 = @splat(0);
        const n = @min(left, chunk.len);
        bed.slot.render(chunk[0..n]);
        left -= n;
    }
    try t.expect(!bed.slot.anyLive());
    var tail: [64]f32 = @splat(0);
    bed.slot.render(&tail);
    for (tail) |v| try t.expectEqual(@as(f32, 0), v);
}

test "dusk filter: res FF SELF-OSCILLATES - a whistle the input does not contain (B14)" {
    // a 110 Hz saw-ish tone (harmonics at 110/220/330/440..) through an
    // LP whose cutoff sits at ~385 Hz — BETWEEN harmonics. At res $FF
    // (k = 0, zero damping) the filter's OWN tone must appear at the
    // cutoff, sustained while the gate holds — energy at a frequency
    // the input never played IS self-oscillation.
    var saw: [64]f32 = undefined;
    harmonicFrame(64, &saw, &.{ 1, 2, 3, 4, 5, 6 });
    for (&saw) |*v| v.* *= 0.15;
    var bed = TestBed{};
    bed.wire(testSet(&saw, 64));
    bed.bank[0].adsr = 0x00F0;
    // drive 16 (×0.25): the driver seeds the loop without filling the
    // energy ball — a loud driver's pumping drags the whistle flat
    // (the fact that bought the DRIVE knob its place, B14)
    bed.bank[0].filter = .{ .cutoff = 873, .resonance = 0xFF, .lp = true, .drive = 16 };
    bed.slot.noteOn(46, 0); // 110 Hz
    var warm: [8192]f32 = @splat(0);
    bed.slot.render(&warm); // let the whistle build
    var a: [8192]f32 = @splat(0);
    bed.slot.render(&a);
    var b: [8192]f32 = @splat(0);
    bed.slot.render(&b);
    const goertzel = struct {
        fn mag(buf: []const f32, hz: f64) f64 {
            const w = 2.0 * std.math.pi * hz / 44100.0;
            var s0: f64 = 0;
            var s1: f64 = 0;
            var s2: f64 = 0;
            const coef = 2.0 * @cos(w);
            for (buf) |v| {
                s0 = v + coef * s1 - s2;
                s2 = s1;
                s1 = s0;
            }
            const re = s1 - s2 * @cos(w);
            const im = s2 * @sin(w);
            return @sqrt(re * re + im * im) / @as(f64, @floatFromInt(buf.len / 2));
        }
    };
    const fc_hz = cutoffHz(873); // ~384.6 Hz — between h3 (330) and h4 (440)
    const whistle = goertzel.mag(&a, fc_hz);
    const h3 = goertzel.mag(&a, 330.0);
    const h4 = goertzel.mag(&a, 440.0);
    // a STRONG tone at a frequency the input never played, and the
    // loudest single component — its neighbours are legitimately
    // resonance-boosted too, so dominance is >, not >>
    try t.expect(whistle > 0.3);
    try t.expect(whistle > h3 and whistle > h4);
    // ... and ON PITCH: the s96 measurements found a full-scale driver
    // dragging the limit cycle ~12% flat; at drive 16 the whistle must
    // sit on the cutoff, not below it
    try t.expect(whistle > goertzel.mag(&a, fc_hz * 0.88) * 1.5);
    // sustained, not a transient: the second window still whistles
    try t.expect(goertzel.mag(&b, fc_hz) > whistle * 0.5);
    // res 0 control: the same note has NO tone between its harmonics
    bed.slot.silence();
    bed.bank[0].filter.resonance = 0;
    bed.slot.noteOn(46, 0);
    var w2: [8192]f32 = @splat(0);
    bed.slot.render(&w2);
    var c: [8192]f32 = @splat(0);
    bed.slot.render(&c);
    try t.expect(goertzel.mag(&c, fc_hz) < whistle * 0.1);
}

test "dusk filter: the table holds per field and scans PER INSTANCE" {
    const flat: [8]f32 = @splat(0.5);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    var p = &bed.bank[0];
    p.adsr = 0x00FF; // long tail: the first instance stays live
    p.filter = .{ .cutoff = 0x700, .lp = true };
    // a one-shot: step 0 sets $100, step 1 sets $200 and parks
    p.filter_clock = .{ .len = 2, .loop_start = 1, .rate = 4000.0 };
    p.filter_steps[0] = .{ .cutoff = 0x100, .set_cutoff = true };
    p.filter_steps[1] = .{ .cutoff = 0x200, .set_cutoff = true };
    bed.slot.noteOn(60, 0);
    // step 0 lands at note-on; the seed came from the base
    try t.expectEqual(@as(u16, 0x100), bed.slot.pool[0].h_cut);
    try t.expect(bed.slot.pool[0].h_lp); // mode seeded from base, no set_mode step touches it
    var warm: [256]f32 = @splat(0); // ~11 samples per step: parks on step 1
    bed.slot.render(&warm);
    const first = &bed.slot.pool[0];
    try t.expectEqual(@as(u16, 0x200), first.h_cut); // parked, HELD - never reverts to base
    bed.slot.noteOn(72, 0); // the tail sings under this one
    const second = bed.slot.newestLive().?;
    try t.expectEqual(@as(u16, 0x100), second.h_cut); // its OWN scan, from the top
    try t.expectEqual(@as(u16, 0x200), first.h_cut); // the tail's untouched
}

test "dusk filter: the base knobs are LIVE while the table is silent" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{ 1, 20 });
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.bank[0].adsr = 0x00F0;
    bed.bank[0].filter = .{ .cutoff = 2047, .lp = true };
    bed.slot.noteOn(70, 0);
    var warm: [512]f32 = @splat(0);
    bed.slot.render(&warm);
    var open: [1024]f32 = @splat(0);
    bed.slot.render(&open);
    // the knob turned mid-note: the sounding note darkens (no table
    // armed, the base is read at the span head - the morph knob's law)
    bed.bank[0].filter.cutoff = 700;
    var w2: [512]f32 = @splat(0);
    bed.slot.render(&w2);
    var dark: [1024]f32 = @splat(0);
    bed.slot.render(&dark);
    try t.expect(rmsOf(&dark) < rmsOf(&open) * 0.7);
    // ... and switching the last output off BYPASSES and zeroes state
    bed.bank[0].filter.lp = false;
    var w3: [64]f32 = @splat(0);
    bed.slot.render(&w3);
    try t.expect(!bed.slot.pool[0].f_on);
    try t.expectEqual(@as(f32, 0), bed.slot.pool[0].f_ic1);
    try t.expectEqual(@as(f32, 0), bed.slot.pool[0].f_ic2);
}

test "dusk filter: DRIVE is the throat's own gain (B14)" {
    // a quiet frame in the linear zone: drive 64 -> 16 is exactly -12 dB
    var lo: [64]f32 = undefined;
    harmonicFrame(64, &lo, &.{1});
    for (&lo) |*v| v.* *= 0.3;
    var bed = TestBed{};
    bed.wire(testSet(&lo, 64));
    bed.bank[0].adsr = 0x00F0;
    bed.bank[0].filter = .{ .cutoff = 2047, .lp = true }; // wide open, drive 64
    bed.slot.noteOn(70, 0);
    var warm: [512]f32 = @splat(0);
    bed.slot.render(&warm);
    var unity: [2048]f32 = @splat(0);
    bed.slot.render(&unity);
    bed.slot.silence();
    bed.bank[0].filter.drive = 16;
    bed.slot.noteOn(70, 0);
    var w2: [512]f32 = @splat(0);
    bed.slot.render(&w2);
    var quiet: [2048]f32 = @splat(0);
    bed.slot.render(&quiet);
    const ratio = rmsOf(&unity) / rmsOf(&quiet);
    try t.expect(ratio > 3.5 and ratio < 4.5);
    // ... and drive 0 starves an ENGAGED filter to exact silence
    bed.slot.silence();
    bed.bank[0].filter.drive = 0;
    bed.slot.noteOn(70, 0);
    var mute: [512]f32 = @splat(0);
    bed.slot.render(&mute);
    for (mute) |v| try t.expectEqual(@as(f32, 0), v);
}

test "dusk filter: a dialed filter is an authored fact, not a blank" {
    var p = defaultPatch();
    try t.expect(p.isBlank());
    p.filter.lp = true;
    try t.expect(!p.isBlank());
    var q = defaultPatch();
    q.filter_clock.len = 1;
    try t.expect(!q.isBlank());
    var r = defaultPatch();
    r.filter_steps[3] = .{ .cutoff = 0x300, .set_cutoff = true };
    try t.expect(!r.isBlank());
    // ... and the step's own emptiness predicate reads the flags
    try t.expect((FilterStep{}).silent());
    try t.expect(!(FilterStep{ .set_res = true }).silent());
}

test "dusk mips: a high note reads a deeper level and still renders" {
    // 64-sample frames, 2 mip levels; a note 3 octaves over the 1:1
    // pitch must pick level 1+ under `clean` and level 0 under `raw`
    var data: [128 + 64]f32 = undefined;
    for (data[0..64], 0..) |*v, i| v.* = @floatCast(@sin(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / 64.0));
    for (data[64..128], 0..) |*v, i| v.* = @floatCast(@sin(2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / 64.0));
    buildMips(&data, 2, 64, 2);
    var bed = TestBed{};
    bed.wire(.{ .data = &data, .frame_len = 64, .frames = 2, .levels = 2 });
    bed.bank[0].adsr = 0x00F0;
    // 64-sample frame at 44.1k: 1:1 is ~689 Hz; note 110 is ~4.4 kHz ->
    // inc ~6.4 -> level capped at 1
    bed.slot.noteOn(110, 0);
    var buf: [256]f32 = @splat(0);
    bed.slot.render(&buf);
    try t.expectEqual(@as(u8, 1), bed.slot.pool[0].level);
    var peak: f32 = 0;
    for (buf) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.1); // the deeper level is audible material
    bed.bank[0].alias = .raw; // the live switch pins the raw read
    var buf2: [64]f32 = @splat(0);
    bed.slot.render(&buf2);
    try t.expectEqual(@as(u8, 0), bed.slot.pool[0].level);
}
