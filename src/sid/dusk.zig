//! DUSK — the wavetable synth's PURE CORE (block XIV, letters a..b).
//!
//! IT's own sample bank driven by DUST's modulation brain: a morphing
//! wavetable oscillator playing frames out of S## (or the BUILT-IN
//! table), a SID-nibble amp ADSR run in software, and a pool of NOTE
//! INSTANCES so a release tail sings under the next note — IT's
//! virtual-channel idea, rebuilt per slot. The authority is
//! `internal_docs/DESIGN-DUSK.md`; m64's s93 rulings are its §2.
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
//!
//! XIV.f — THE DIALECT (DESIGN-DUSK §12's f letter; XIII.e one bank
//! over). The fx column carries THE FOUR GESTURES A ROUTE CANNOT MAKE
//! (`Gxx`/`Exx`/`Fxx`/`SDx`) plus IT's macro pair (`SFx` selects,
//! `Zxx` sends), and the vol column's VELOCITY lands on a default
//! binding at `amp` that is arithmetically INERT at full — a file with
//! no vol column renders as it always did. The instance pool bends the
//! DUST shapes where a note is an instance: the pattern's pitch layer
//! (`fx_cents`) lives PER INSTANCE so a released tail keeps the bend
//! it had while the new note starts unbent; the slide letters drive
//! the NEWEST LIVE instance (the column's foreground note, IT's own
//! model); and `Gxx` CONTINUES that instance — no retrigger, no table
//! restart — which is where B7's `amp_trig` finally switches
//! something: a glide onto a RELEASED tail re-gates it, attacking from
//! where the release stands (`keep`, the 6581's own re-gate behaviour)
//! or from silence (`zero`). THE GLIDE IS MONO-ONLY (§8's ruling): a
//! poly instance retriggers as a plain chord and the FX picker dims
//! the letter — the honest answer, said before the cell is typed.

const std = @import("std");
const atomic64 = @import("../atomic.zig"); // THE 64-BIT ATOMIC (XXII.a): a u64 the render thread shares is never std.atomic.Value on wasm32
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

// ------------------------------------------------ the voice grid (XIV.e)
//
// THE POLYPHONY's second half (DESIGN-DUSK §8): one note instance owns
// up to eight OSCILLATORS — DUST's voice grid with more rows, same
// units, same editor idiom. All intervals 0 + detunes spread = a
// supersaw; intervals set = a real chord from ONE CELL; both = a
// detuned chord. The strum staggers the voices in time, the WIDTH
// spreads them across the slot's own stereo field — timbre, not
// placement (the strip still places the whole slot in the room).

pub const MAX_VOICES: usize = 8;
/// DUST's own rails, one bank over: the strum stagger between one
/// voice and the next (ms), and a chord interval's reach (semitones).
pub const STRUM_MAX_MS: u16 = 500;
pub const CHORD_MAX: i8 = 36;
/// The spread of the voices across the slot's stereo field, 0..64 —
/// 64 puts the outer voices hard on the rails. The default is HALF
/// OPEN, like the detune ladder is pre-dialed: turning VOICES up is
/// meant to sound like the poster the first time (width gates nothing
/// at one voice, so every pre-e file and the blank patch are exact).
pub const WIDTH_MAX: u8 = 64;
pub const WIDTH_DEFAULT: u8 = 32;

/// THE DETUNE LADDER — the default per-voice cents, DUST's own
/// `.{0, -9, 9}` grown outward: dial VOICES to 3 and you are holding
/// DUST's default chorus, dial it to 7 and it is a supersaw. Voice 0
/// stays at 0 (the played pitch), which is also the byte-identity pin:
/// a one-voice patch renders the letters a..d road exactly.
pub const DETUNE_LADDER: [MAX_VOICES]i8 = .{ 0, -9, 9, -18, 18, -27, 27, -36 };

/// Where a voice's oscillator STARTS (§5). `spread` seeds voices 1..n
/// with a per-note random phase (voice 0 stays at 0 — the note's own
/// attack is deterministic and the byte pin holds) — supersaw width
/// without the aligned start's comb, and the family echo: real SID
/// oscillators free-run, so DUST's three voices never start aligned
/// either. `aligned` resets every voice to 0 — the coherent punch,
/// kept reachable on purpose (a choice, not a discovery).
pub const PhaseMode = enum(u1) { spread, aligned };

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

// ------------------------------------------------- the mod matrix (XIV.d)
//
// XIII.c's machinery, DUSK's own enums (DESIGN-DUSK §4): four LFOs,
// FOUR DAHDSR envelopes (ruling 6 — env_c/env_d exist here), eight
// routes, amounts in the DESTINATION'S OWN UNITS (A20's law, one bank
// over). The LAYERING LAW is verbatim: the table produces a value, by
// whatever means suits that table; modulation is an OFFSET on whatever
// the table produced, summed at the instant of use and NEVER written
// back into a held value.
//
// THE SCOPE SPLIT (§8) is the one structural difference from DUST:
// the four LFOs are SLOT-scoped — one set, shared by every sounding
// note, their definitions read from the slot's CURRENT patch, and
// `on_note` retrig restarts the shared run on EVERY note-on (the
// standard cheap-poly answer, named as a limitation) — while the four
// envelopes, the per-note random draw, the velocity and the resolved
// offsets all live PER NOTE INSTANCE: a release tail keeps riding its
// own envelope under the next note, which is the polyphonic half the
// design paid for.
//
// THE CONTROL CLOCK is DUSK's own answer to dust's `control_hz`: a
// fixed 1 kHz grid (`CTRL_HZ`), counted down on a PERSISTENT sample
// accumulator so the grid is absolute — a render sliced into any span
// sizes lands every control tick on the same sample, which is what
// lets a golden render exist. While nothing is live (`modsLive`
// false) the clock is not consulted at all and `render` runs the
// letter-c road byte for byte (A18: a patch with nothing dialed
// schedules nothing).

/// The LFO and DAHDSR-envelope SHAPES are dust's own structs, imported
/// as data (§4: sharing is by import, never by editing the frozen
/// engine) — same rates, same units, same fade/quantize dialect; a
/// DUST hand lands knowing every column.
pub const Lfo = dust.Lfo;
pub const LfoShape = dust.LfoShape;
pub const LfoRetrig = dust.LfoRetrig;
pub const ModEnv = dust.ModEnv;
pub const Curve = dust.Curve;
pub const RouteCurve = dust.RouteCurve;
pub const LfoRun = dust.LfoRun;
/// dust's mod-envelope run (stage/t/val/from) — DUSK's nibble-ADSR
/// `EnvRun` keeps its own name; this one is the DAHDSR's.
pub const ModEnvRun = dust.EnvRun;
pub const ModEnvStage = dust.EnvStage;

pub const LFOS: usize = 4;
/// FOUR, not DUST's two (m64's s93 ruling 6; amendment B2): the amp
/// ADSR is the SID nibble machine, so all four stay free for
/// filter/morph/pitch — and one of them may be PICKED as the amp
/// source instead (§9, `AmpSrc`).
pub const MOD_ENVS: usize = 4;
pub const MOD_ROUTES: usize = 8;

/// The control grid the LFOs and envelopes advance on, Hz. Fixed —
/// DUSK's tables are already sample-accurate (the letters b/c road),
/// so the knob DUST spends on `control_hz` buys nothing here; 1 kHz
/// is dust's own default and ten times the LFO ceiling.
pub const CTRL_HZ: f64 = 1000.0;

/// WHERE A ROUTE READS FROM — DUSK's own list. Every source lands in
/// −1..+1; the unipolar ones only ever produce 0..+1 (that is what the
/// `bipolar` route curve re-centres). `chan_fx` joined at XIV.f with
/// the dialect, APPENDED (ZON serialises enums BY NAME — appending
/// costs nothing, the A21 lesson).
pub const ModSource = enum(u5) {
    lfo_a,
    lfo_b,
    lfo_c,
    lfo_d,
    env_a,
    env_b,
    env_c,
    env_d,
    /// the MORPH table's read position on THIS note, 0 at its head and
    /// 1 at its end — the table modulating something else while it
    /// plays (dust's `wave_pos`, one axis over)
    morph_pos,
    /// the played note, centred on C-5: ±1 is four octaves either way —
    /// key-tracking a cutoff is made of this
    note,
    /// the vol column, 0..64 as 0..1, captured PER INSTANCE at note-on
    /// — an empty cell IS full velocity (dust's §5.2 law), so a file
    /// with no vol column renders as though this source did not exist.
    /// Route it at `drive` and the 303 ACCENT is a line in the grid
    /// (m64's s96 ask, the reason this letter carries it).
    velocity,
    /// one number drawn per note instance, seeded (§3) — a render is
    /// still a pure function of the file
    rand_per_note,
    /// XIV.f — the last `Zxx` this column sent, 0..1, whichever macro
    /// slot `SFx` has selected. SLOT state (the scope split §8: the
    /// column is the slot's), read by every instance alike.
    chan_fx,

    pub fn label(self: ModSource) []const u8 {
        return switch (self) {
            .lfo_a => "lfo_a",
            .lfo_b => "lfo_b",
            .lfo_c => "lfo_c",
            .lfo_d => "lfo_d",
            .env_a => "env_a",
            .env_b => "env_b",
            .env_c => "env_c",
            .env_d => "env_d",
            .morph_pos => "morph_pos",
            .note => "note",
            .velocity => "velocity",
            .rand_per_note => "random",
            .chan_fx => "chan_fx",
        };
    }

    /// Does it only ever swing one way? (`bipolar` re-centres these.)
    pub fn unipolar(self: ModSource) bool {
        return switch (self) {
            .env_a, .env_b, .env_c, .env_d, .morph_pos, .velocity, .chan_fx => true,
            else => false,
        };
    }

    /// Which envelope run this source reads, or null.
    pub fn envIndex(self: ModSource) ?usize {
        return switch (self) {
            .env_a => 0,
            .env_b => 1,
            .env_c => 2,
            .env_d => 3,
            else => null,
        };
    }

    pub fn desc(self: ModSource) []const u8 {
        return switch (self) {
            .lfo_a, .lfo_b, .lfo_c, .lfo_d => "this LFO's output, -1..+1 through its own depth - SLOT-wide, restarted per note-on",
            .env_a, .env_b, .env_c, .env_d => "this envelope's level, 0..1 - runs PER NOTE, a tail keeps its own",
            .morph_pos => "the MORPH table's read position on this note, 0 at its head, 1 at its end",
            .note => "the played note, centred on C-5: +1 is four octaves up - key-tracking",
            .velocity => "the vol column, 0-64 as 0-1: an empty cell is full velocity - route at drive for the 303 accent",
            .rand_per_note => "one number per note, seeded - the same file renders the same",
            .chan_fx => "the last Zxx this column sent, 0-1 - the macro SFx selected",
        };
    }
};

/// WHERE A ROUTE WRITES — DUSK's own list, and every entry has a live
/// consumer TODAY (the B9 law: a destination that gates nothing is a
/// knob that lies). THE AMOUNT IS IN THE DESTINATION'S OWN UNITS
/// (m64's s85 ruling, one bank over): cutoff units, res byte steps,
/// drive steps, per cent of the frame axis, CENTS, level steps.
pub const ModDest = enum(u6) {
    none,
    cutoff,
    /// the FULL BYTE (B14) — a route can push a ringing filter over
    /// the $F0 edge and back: self-oscillation as modulation
    resonance,
    /// B14's throat gain (64 = unity) — m64's s96 ask, made while the
    /// filter was still warm: velocity or an envelope riding the drive
    /// IS the 303 accent, as a route instead of a patch swap
    drive,
    /// the frame axis, in PERCENT of it — the one gesture IT cannot
    /// make, now a destination as well as a knob and a table
    morph,
    /// cents on the played note, summed before the ONE conversion
    pitch,
    /// the patch's own level, 0..64, ramped — smooth, no clicks
    amp,

    pub fn label(self: ModDest) []const u8 {
        return switch (self) {
            .none => "-",
            .cutoff => "cutoff",
            .resonance => "resonance",
            .drive => "drive",
            .morph => "morph",
            .pitch => "pitch",
            .amp => "amp",
        };
    }

    /// The derived TARGET column (the matrix's own glance).
    pub fn target(self: ModDest) []const u8 {
        return switch (self) {
            .none => "",
            .cutoff, .resonance, .drive => "the filter",
            .morph => "the frames",
            .pitch => "the pitch",
            .amp => "the patch out",
        };
    }

    /// What the AMOUNT is counted in — half of what the number means.
    pub fn unit(self: ModDest) []const u8 {
        return switch (self) {
            .none => "",
            .cutoff => "cutoff units (0-2047)",
            .resonance => "res steps (00-FF)",
            .drive => "drive steps (64 = unity)",
            .morph => "% of the frame axis",
            .pitch => "cents",
            .amp => "level steps (0-64), 64 being the patch at full",
        };
    }

    /// What a route is worth the moment it is ADDRESSED (the M32
    /// SEND_DEFAULT precedent): picking a destination seeds the
    /// amount, so the route DOES something.
    pub fn defaultAmount(self: ModDest) i16 {
        return switch (self) {
            .none => 0,
            .cutoff => 400,
            .resonance => 32,
            .drive => 32,
            .morph => 25,
            .pitch => 50,
            .amp => 16,
        };
    }

    /// The rail the amount clamps to, in those units.
    pub fn amountMax(self: ModDest) i32 {
        return switch (self) {
            .none => 0,
            .cutoff => FILTER_CUTOFF_MAX,
            .resonance => FILTER_RES_MAX,
            .drive => DRIVE_MAX,
            .morph => 100,
            .pitch => 9600,
            .amp => AMP_MAX,
        };
    }

    /// A NUDGE's coarse step (SHIFT+UP/DOWN), in the same units.
    pub fn coarse(self: ModDest) i32 {
        return switch (self) {
            .none => 1,
            .cutoff => 128,
            .resonance => 16,
            .drive => 16,
            .morph => 10,
            .pitch => 100,
            .amp => 8,
        };
    }

    pub fn desc(self: ModDest) []const u8 {
        return switch (self) {
            .none => "nothing - this route is off",
            .cutoff => "the filter's cutoff, on top of whatever the FILTER table held",
            .resonance => "the res BYTE - push a ring past $F0 and the loop self-oscillates",
            .drive => "the gain into the filter's throat (64 = unity) - the 303 accent lives here",
            .morph => "the frame position in % - a slow LFO here is the classic wavetable sweep",
            .pitch => "cents on the played note, summed before the one conversion - vibrato",
            .amp => "the patch's own level before the mixer - smooth, no clicks",
        };
    }
};

pub const ModRoute = struct {
    src: ModSource = .lfo_a,
    dst: ModDest = .none,
    /// In the DESTINATION'S own units, signed (see `ModDest.unit`).
    amount: i16 = 0,
    curve: RouteCurve = .lin,

    /// A route that addresses nothing, or moves it by nothing, is off —
    /// and off means it costs no control tick (A18).
    pub fn live(self: *const ModRoute) bool {
        return self.dst != .none and self.amount != 0;
    }
};

/// §9 — WHO SHAPES THE NOTE. `adsr` is the SID nibble machine, exactly
/// as letters a..c shipped it. Picking an envelope means it OWNS this
/// patch's amplitude: the gain becomes `level × envelope` (the VCA
/// convention), the nibble row DIMS (the dimming honesty — it cannot
/// apply), and the gate is HELD past note-off until the envelope
/// reaches idle — per INSTANCE, because that is where envelopes run
/// here. A virgin envelope is a CONSTANT 1.0 (the XIII.e++ arming
/// rule), so picking one before shaping it is an organ, not silence.
pub const AmpSrc = enum(u3) {
    adsr,
    env_a,
    env_b,
    env_c,
    env_d,

    /// Which envelope run owns the amplitude, or null for the nibbles.
    pub fn envIndex(self: AmpSrc) ?usize {
        return switch (self) {
            .adsr => null,
            .env_a => 0,
            .env_b => 1,
            .env_c => 2,
            .env_d => 3,
        };
    }
};

/// THE RESOLVED OFFSETS — §4.3's `Σ routes(dst)`, one set PER NOTE
/// INSTANCE, recomputed on the control grid and summed onto the held
/// values at the moment of use. NEVER written back into a held value:
/// that is the difference between an LFO that oscillates around a
/// centre and one that walks away from it.
pub const Mods = struct {
    cutoff: f32 = 0,
    res: f32 = 0,
    drive: f32 = 0,
    /// percent of the frame axis
    morph: f32 = 0,
    /// cents on the played note
    cents: f32 = 0,
    /// level steps, 64 being unity
    amp: f32 = 0,

    pub fn any(self: *const Mods) bool {
        return !std.meta.eql(self.*, Mods{});
    }
};

/// THE RESOLUTION PANEL's rows (§4 — "shows the newest instance"):
/// the parameters a DUSK patch can argue about. Voice-less — one
/// oscillator per note until XIV.e — so the pack is one column wide.
pub const ResRow = enum(u8) {
    cutoff,
    res,
    drive,
    morph,
    pitch,
    amp,

    pub fn label(self: ResRow) []const u8 {
        return switch (self) {
            .cutoff => "CUTOFF",
            .res => "RESON",
            .drive => "DRIVE",
            .morph => "MORPH %", // ... and its unit: a position is a quantity (s48)
            .pitch => "PITCH ct",
            .amp => "LEVEL",
        };
    }

    /// Which TABLE writes this row's held value (the `from` column
    /// names its step), or null when only the patch and routes can.
    pub fn table(self: ResRow) ?Table {
        return switch (self) {
            .cutoff, .res => .filter,
            .morph => .morph,
            .pitch => .pitch,
            .drive, .amp => null,
        };
    }

    /// Does a route point at this parameter?
    pub fn wants(self: ResRow, d: ModDest) bool {
        return switch (self) {
            .cutoff => d == .cutoff,
            .res => d == .resonance,
            .drive => d == .drive,
            .morph => d == .morph,
            .pitch => d == .pitch,
            .amp => d == .amp,
        };
    }
};

pub const N_RES: usize = @typeInfo(ResRow).@"enum".fields.len;

/// One published panel row — dust's `ResView`, the same four layers.
pub const ResView = dust.ResView;

fn packRes(v: ResView) u64 {
    return (@as(u64, @as(u16, @bitCast(v.base)))) |
        (@as(u64, @as(u16, @bitCast(v.held))) << 16) |
        (@as(u64, @as(u16, @bitCast(v.mod))) << 32) |
        (@as(u64, @as(u16, @bitCast(v.final))) << 48);
}

fn unpackRes(w: u64) ResView {
    return .{
        .base = @bitCast(@as(u16, @truncate(w))),
        .held = @bitCast(@as(u16, @truncate(w >> 16))),
        .mod = @bitCast(@as(u16, @truncate(w >> 32))),
        .final = @bitCast(@as(u16, @truncate(w >> 48))),
    };
}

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

/// One draw in −1..+1 (dust's own scaling, mirrored — the frozen
/// engine is imported, never edited).
fn randBipolar(s: *u32) f32 {
    const r = xorshift(s) >> 8; // 24 bits
    return @as(f32, @floatFromInt(r)) / 8388607.5 - 1.0;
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

    // XIV.d — THE MOD MATRIX, born quiet: every LFO off, every
    // envelope a constant, every route addressing nothing — a blank
    // patch schedules no control tick and renders letter-c's bytes.
    /// §9 — who shapes the note: the SID nibbles (default), or one of
    /// the four envelopes as a VCA (then the nibble row dims).
    amp_src: AmpSrc = .adsr,
    lfos: [LFOS]Lfo = @splat(.{}),
    mod_envs: [MOD_ENVS]ModEnv = @splat(.{}),
    routes: [MOD_ROUTES]ModRoute = @splat(.{}),

    // XIV.e — THE VOICE GRID (§8's second half). `voices` is captured
    // at NOTE-ON (it is how many oscillators the instance claims);
    // interval/detune/width are read LIVE per span — dial the spread
    // under a held supersaw and hear it move. One voice is the
    // letters a..d road byte for byte, whatever the other knobs say.
    /// 1..8 oscillators per note. A new note picks the count up; a
    /// sounding one keeps the voices it was born with.
    voices: u8 = 1,
    /// Per voice, SEMITONES off the played note — the chord from one
    /// cell. All zero = unison.
    interval: [MAX_VOICES]i8 = @splat(0),
    /// Per voice, CENTS — the fat. Defaults to THE DETUNE LADDER
    /// (DUST's `.{0,-9,9}` grown outward), so dialing VOICES alone
    /// already sounds; voice 0 stays 0, the played pitch.
    detune: [MAX_VOICES]i8 = DETUNE_LADDER,
    /// Voice v's oscillator starts `v * strum_ms` after the note — the
    /// rake. The amp envelope is the NOTE's and starts at note-on.
    strum_ms: u16 = 0,
    /// The stereo spread of the voices across the slot's own field,
    /// 0..64, BEFORE the strip (§8: timbre, not placement). Each
    /// voice's position obeys THE BALANCE LAW per voice: the near side
    /// stays at unity, the far side attenuates — width 0 is exact
    /// dual-mono, the letters a..d bytes.
    width: u8 = WIDTH_DEFAULT,
    /// Where the oscillators start (§5): `spread` = voices 1..n at a
    /// seeded per-note random phase (voice 0 anchored at 0), `aligned`
    /// = all at 0, the coherent punch.
    phase: PhaseMode = .spread,

    // XIV.f — THE DIALECT's patch-side half. APPENDED (the undo-ordinal
    // law): the vol column's binding (inert at full velocity — the
    // default moves no byte), the sixteen `SFx` slots (born addressing
    // nothing), and B7's glide re-gate answer.
    /// what a vol cell moves, and how far — `defaultVelBind()`
    vel: Bind = defaultVelBind(),
    /// THE SIXTEEN `SFx` SLOTS. Born addressing nothing at all — a
    /// macro is what you bind, and an unbound one is not a knob that
    /// lies, it is a slot on the shelf.
    macros: [MACROS]Bind = @splat(.{}),
    /// B7 — what a `Gxx` that CONTINUES a released instance does to
    /// the amp: attack from where the release stands, or from silence.
    amp_trig: AmpTrig = .keep,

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

// ---------------------------------------------------- the dialect (XIV.f)
//
// XIII.e's vocabulary, one bank over: the macro pair plus THE FOUR
// GESTURES A ROUTE CANNOT MAKE (m64's s87 test — a glide needs the
// note before it AND after it, a slide runs in the pattern's own time,
// a delay moves the note off its row; vibrato is an LFO and DUSK has
// four). The letters, the S sub-commands and the rails are IMPORTED
// from the frozen engine — they are the same commands, spelled the
// same way, and two spellings of one dialect would drift.

pub const PitchFx = dust.PitchFx;
pub const FX_E = dust.FX_E;
pub const FX_F = dust.FX_F;
pub const FX_G = dust.FX_G;
pub const FX_S = dust.FX_S;
pub const FX_Z = dust.FX_Z;
pub const S_DELAY = dust.S_DELAY;
pub const S_MACRO = dust.S_MACRO;
pub const FX_CENTS_MAX = dust.FX_CENTS_MAX;
pub const MACROS = dust.MACROS;
pub const BIND_LABEL = dust.BIND_LABEL;
pub const MACRO_MAX = dust.MACRO_MAX;
pub const NOT_SENT = dust.NOT_SENT;
pub const BindCurve = dust.BindCurve;
/// B7, landed with the glide it waited for: what a note that CONTINUES
/// an instance (a `Gxx` onto a released tail) does to the amp — attack
/// from where the release stands (`keep`, the chip's own re-gate
/// behaviour) or from silence (`zero`). A PLAIN note-on never reads it:
/// a new note is a NEW instance attacking from zero while the old one
/// tails out.
pub const AmpTrig = dust.AmpTrig;

/// XIV.f — A BINDING (dust's `Bind`, DUSK's own `ModDest`): one
/// incoming 0..1 value scaled into a range of the destination's own
/// units. The sixteen `SFx` macro slots are these, and so is VELOCITY —
/// the same sentence with different inputs. It is a ROUTE by another
/// name: the output lands in the same per-instance `Mods` sum, so the
/// layering law holds without an exception. THE PER-SLOT RANGES ARE
/// THE POINT (§5.4 one bank over): a full-span cutoff sweep is almost
/// never musical, so a macro says where its 0 and its 127 land and the
/// pattern only says how far between them it is.
pub const Bind = struct {
    /// What it is called on the MACRO face and in a receipt. The
    /// velocity binding leaves this empty — it has one name and the
    /// face prints it.
    label: [BIND_LABEL]u8 = @splat(0),
    dest: ModDest = .none,
    /// Where the input's 0 and its top land, in `dest`'s own units.
    /// Either sign, either order — a macro that runs DOWNWARD is `min`
    /// above `max`, and nothing else changes.
    min: i16 = 0,
    max: i16 = 0,
    curve: BindCurve = .lin,

    /// A binding that addresses nothing, or whose range is a single
    /// point at zero, contributes nothing and costs nothing.
    pub fn live(self: *const Bind) bool {
        return self.dest != .none and (self.min != 0 or self.max != 0);
    }

    /// The offset this binding contributes for an input of `t` (0..1).
    /// At `t == 1` the answer is exactly `max`, which is what lets the
    /// default velocity binding (−64..0) be arithmetically INERT on a
    /// full-velocity note: the file renders as though it were not there.
    pub fn value(self: *const Bind, input: f32) f32 {
        const k = std.math.clamp(input, 0.0, 1.0);
        const bent = switch (self.curve) {
            .lin => k,
            .exp => k * k,
            .log => @sqrt(k),
        };
        const lo: f32 = @floatFromInt(self.min);
        const hi: f32 = @floatFromInt(self.max);
        return lo + (hi - lo) * bent;
    }

    pub fn labelTrim(self: *const Bind) []const u8 {
        var n: usize = 0;
        while (n < self.label.len and self.label[n] != 0) n += 1;
        return self.label[0..n];
    }

    pub fn setLabel(self: *Bind, s: []const u8) void {
        self.label = @splat(0);
        const n = @min(s.len, self.label.len);
        @memcpy(self.label[0..n], s[0..n]);
    }
};

/// THE VELOCITY BINDING as a fresh patch carries it: the patch's own
/// level, spanning the whole of it (−64..0 on a base of 64 — velocity 0
/// is silence, velocity 64 unity, and the vol column's 0..64 maps
/// one-for-one with nothing to convert). DUST learned this the loud way
/// (XIII.e+: the chip's 4-bit volume clicked under every note); DUSK is
/// born on the smooth road — `amp` is software, 64 steps, ramped.
/// Full velocity offsets by EXACTLY ZERO, which is what keeps a file
/// with no vol column rendering as it always did.
pub fn defaultVelBind() Bind {
    return .{ .dest = .amp, .min = -@as(i16, AMP_MAX), .max = 0 };
}

/// One DUSK cell, as the synth reads it — the player converts from the
/// IT cell (this module stays pure, no `itf` import). All five fields
/// read since XIV.f: the note and the K## address (letter a), the vol
/// column as VELOCITY and the fx column in DUSK's own short vocabulary
/// (the dialect above).
pub const Cell = struct {
    note: u8 = 0,
    /// the PATCH ADDRESS, K01..K20 as $01..$20; 0 = keep the current
    ins: u8 = 0,
    /// null = the cell had no volume at all, which IS full velocity
    vel: ?u8 = null,
    /// IT's own letter numbering, 1 = A: the DUSK vocabulary spells its
    /// commands with the letters IT spells the same ideas with.
    fx: u8 = 0,
    param: u8 = 0,
};

// ------------------------------------------------------ the amp ADSR

/// The 6581's rate-counter periods, in PAL cycles per envelope step —
/// the datasheet's own table (attack times 2 ms..8 s = period * 256
/// cycles; decay/release run the same periods ~3x through the ladder).
pub const RATE_CYCLES: [16]u32 = .{
    9,   32,  63,   95,   149,  220,   267,   313,
    392, 977, 1954, 3126, 3907, 11720, 19532, 31251,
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

/// XIV.d: bits 16..23 carry the VELOCITY (0..64; the jam pushes
/// VEL_MAX — an empty vol cell IS full velocity, dust's §5.2 law).
fn cmd(kind: CmdKind, a: u8, b: u8, c: u8) u32 {
    return (@as(u32, @intFromEnum(kind)) << 24) | (@as(u32, c) << 16) |
        (@as(u32, b) << 8) | a;
}

// ------------------------------------------------------- the note instance

/// One OSCILLATOR of a note instance (XIV.e): its phase, its own pitch
/// (the instance's cents + this voice's interval/detune), its strum
/// delay, its width gains, and the cached read state its own pitch
/// asks for — two voices an octave apart read two different mips.
pub const Voice = struct {
    /// phase in samples through the LEVEL-0 frame, 0..frame_len — mip
    /// levels read it through an exact 2^-k scale
    phase: f64 = 0,
    /// phase increment per output sample at level-0 scale — the ONE
    /// place a pitch becomes a rate, recomputed only on pitch EVENTS
    inc: f64 = 0,
    /// THE STRUM: samples until this voice starts (0 = sounding).
    /// Counted down inside the render loop, so a rake is sample-exact.
    delay: f64 = 0,
    /// THE WIDTH's gains — the balance law PER VOICE: the near side
    /// stays at unity, the far side attenuates. Both 1.0 at centre.
    gl: f32 = 1.0,
    gr: f32 = 1.0,
    // -- the cached read state (recomputed on morph/pitch events) --
    /// the mip in use (0 with `alias: raw` or a set with no mips)
    level: u8 = 0,
    /// level's frame length and the EXACT 2^-level phase scale
    flen: u32 = 0,
    scale: f64 = 1.0,
    /// the two frames the morph blends, at THIS voice's level
    lo: []const f32 = &.{},
    hi: []const f32 = &.{},
};

/// One sounding note: its own oscillators, its own envelope, its own
/// table scanners. THE SCOPE SPLIT (DESIGN-DUSK §8): everything here
/// is note-scoped; the slot owns only what every note shares.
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
    /// XIV.e — the oscillators. `n_voices` is captured at note-on (it
    /// is what this note claimed out of the pool budget); the voice
    /// facts inside are re-read live per span.
    v: [MAX_VOICES]Voice = @splat(.{}),
    n_voices: u8 = 1,
    /// claimed at note-on: more than one voice renders on the STEREO
    /// pair (its own SVF pair); one voice runs the letters a..d mono
    /// road byte for byte
    stereo: bool = false,
    /// 1/sqrt(n): the spread stays at the patch's level instead of
    /// growing 8x — VOICES is a timbre knob, LEVEL stays the loudness
    /// one (exact 1.0 at one voice)
    vnorm: f32 = 1.0,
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
    /// XIV.f — THE PATTERN'S OWN pitch layer (`Exx`/`Fxx`/`Gxx`), PER
    /// INSTANCE where DUST keeps one per slot: a released tail keeps
    /// the bend it had while the new note starts unbent. Summed in
    /// `updateInc` beside the pitch table's held value — a slide under
    /// a running table moves the table's output instead of fighting it.
    fx_cents: f64 = 0,

    // ---- XIV.d: the mod matrix's note-scoped half -----------------

    /// THE GATE, held per instance: true from note-on until `===`,
    /// `^^^` or the next note lets it go. With `amp_src = adsr` it
    /// shadows the nibble stage exactly (release() drops both); with
    /// an ENVELOPE owning the amp it is the fact the nibble machine
    /// can no longer carry — the carrier PARKS on sustain while the
    /// envelope releases (§9's held gate).
    gate: bool = false,
    /// The vol column at note-on, 0..64 — an empty cell IS 64 (dust's
    /// §5.2). Unread until a route names `velocity`, which is what
    /// keeps every pre-d file byte-identical.
    vel: u8 = VEL_MAX,
    /// The four DAHDSR runs, PER INSTANCE (the scope split §8): a
    /// release tail keeps riding its own envelopes under the next note.
    menv: [MOD_ENVS]ModEnvRun = @splat(.{}),
    /// `ModSource.rand_per_note`, drawn seeded at note-on (§3).
    note_rand: f32 = 0,
    /// The resolved offsets, recomputed on the control grid and read
    /// at the consumption points — never stored into a held value.
    mods: Mods = .{},
    /// Which table step (1-based) last wrote each panel row's held
    /// value; 0 = the patch's own base. The `from` column reads it.
    h_from: [N_RES]u8 = @splat(0),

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
    /// engage mid-note starts clean and deterministic. XIV.e: a STEREO
    /// instance runs the same filter on its own R pair (`f_ic1r`) —
    /// the instance's SVF, on a stereo lane; a mono one never touches
    /// the R states.
    f_ic1: f32 = 0,
    f_ic2: f32 = 0,
    f_ic1r: f32 = 0,
    f_ic2r: f32 = 0,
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
    // XIV.e moved the per-pitch half (level/flen/scale/lo/hi) onto the
    // VOICE — each voice's own pitch asks for its own mip. The morph
    // fraction stays here: the morph is the NOTE's, shared.
    r_ff: f32 = 0,

    pub fn live(self: *const Inst) bool {
        return self.env.stage != .idle;
    }
    /// still held: gate up, not yet released. XIV.d moved this onto
    /// the explicit `gate` flag — with an ENVELOPE owning the amp the
    /// nibble machine parks on sustain through the release (§9's held
    /// gate), so its stage can no longer answer the question alone.
    pub fn held(self: *const Inst) bool {
        return self.gate and self.live();
    }
};

// ------------------------------------------------------------- the trace

/// XIV.g — WHAT THE TRACE RECORDS. DUSK has no chip, so there is no
/// register stream to attribute; what there is instead is the NOTE
/// ENGINE'S DECISION STREAM — every discrete event that crosses the
/// player→core seam or that the engine decides on its own (a steal, a
/// re-gate, a glide's fallback retrigger). Everything CONTINUOUS
/// (scanners, LFOs, envelopes, the SVF) is a pure function of these
/// events plus the patch, and the WAV pin covers it — so a moved wav
/// with an identical trace says "the DSP side moved", and a moved
/// trace names the event, the sample and the road it came in on.
pub const TraceKind = enum(u8) {
    /// the world's reset (transport start/rewind) — takeReset fired
    reset,
    /// an instance born: note, patch (a), velocity (b), voices (c)
    note,
    /// a born-silent note: the K## names an empty S## (a = patch)
    mute,
    /// a held instance let go (its release nibble carries it out)
    rel,
    /// `^^^` — fast release, beats any tail
    cut,
    /// the 16-voice budget killed the oldest note whole (c = voices)
    steal,
    /// `Gxx` CONTINUES the newest live instance toward `note` (a = rate)
    glide,
    /// B21 — the glide re-gated a released tail (a: 0 = keep, 1 = zero)
    gate,
    /// `Exx` — cents down per tick (a = the resolved rate byte)
    slide_dn,
    /// `Fxx` — cents up per tick (a = the resolved rate byte)
    slide_up,
    /// `SFx` — the macro select (a = slot)
    sfx,
    /// `Zxx` — the macro write (a = slot, b = value)
    zxx,
    /// a vol cell without a note — the foreground note's swell (a)
    vel,
    /// the slot re-pointed at another K## with no note (a = patch)
    patch,
    /// `SDx` scheduled: the whole cell waits (a = ticks)
    wait,
};

/// Which road an event came in on — the attribution: the same `note`
/// can be the pattern's own (`row`), an `SDx` cell expiring (`sdx`),
/// the keyboard's (`jam`), or a `Gxx` that could not glide and fell
/// back to a plain retrigger (`glide` — B22, visible at last).
/// `xport` is the transport (reset_request taken at a span head).
pub const TraceSrc = enum(u8) { row, sdx, jam, glide, xport };

pub const TraceEv = struct {
    kind: TraceKind,
    src: TraceSrc,
    /// the note (1..120, or 0 where the event has none)
    note: u8 = 0,
    a: u8 = 0,
    b: u8 = 0,
    c: u8 = 0,
};

/// The sink (offline only; nothing live ever installs one — dust's
/// XIII.f contract, one synth over). `t` is the absolute sample the
/// event lands on.
pub const TraceFn = *const fn (ctx: *anyopaque, t: u64, slot: u8, ev: TraceEv) void;

// --------------------------------------------------------------- the slot

/// XXI.d — what the ring hears from a DUSK column (dust's shape, one
/// bank over): the cell's dispatch in the dialect's own bytes.
pub const EvKind = enum(u8) { note_on, note_off, effect, volcol };
pub const Ev = struct { kind: EvKind, a: u8 = 0, b: u8 = 0 };
pub const EventFn = *const fn (ctx: *anyopaque, slot: u8, ev: Ev) void;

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
    /// The column's own patch, the one the song names for it.
    home: u8 = 0,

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

    // ---- XIV.f: the dialect's slot-scoped half -------------------
    //
    // The COLUMN's own state (the scope split §8: macros and the
    // pattern's commands are the slot's, shared by every sounding
    // note): the running slide/glide, IT's per-letter memories, the
    // sixteen macro values and the `SFx` selection, and the one cell
    // an `SDx` is holding back.

    /// The running pattern command — reset at every row (a row without
    /// a slide stops the slide, IT's own model); it drives the NEWEST
    /// LIVE instance's `fx_cents` on the control grid.
    fx_kind: PitchFx = .none,
    /// cents per TICK, the dialect's own unit
    fx_rate: f32 = 0,
    /// where the glide lands, in cents on the DRIVEN instance's origin
    /// note — computed at row time, walked to on the grid
    fx_target: f64 = 0,
    /// IT's memory rule: `00` repeats what that letter last used on
    /// this column. Indexed by `PitchFx`.
    fx_mem: [4]u8 = @splat(0),
    /// The sixteen macro values, 0..127 — and whether each has ever
    /// been SENT on this column. An unsent macro contributes NOTHING
    /// (its binding's range is a promise, not a number).
    macro_val: [MACROS]u8 = @splat(0),
    macro_set: [MACROS]bool = @splat(false),
    /// Which slot `Zxx` writes — `SFx` picks it.
    macro_sel: u8 = 0,
    /// `SDx` — the whole cell waits, and nothing in it takes effect
    /// until it does (`tickRow` counts the ticks down).
    del_cell: Cell = .{},
    del_ticks: u8 = 0,

    /// What the MACRO face's NOW column reads back, off the audio
    /// thread: the newest note's velocity, the selected slot, and each
    /// macro's last value (`NOT_SENT` until a `Zxx` has reached it —
    /// the difference that decides whether its range applies).
    vel_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(VEL_MAX),
    macro_sel_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    macro_pub: [MACROS]std.atomic.Value(u8) = @splat(std.atomic.Value(u8).init(NOT_SENT)),

    // ---- XIV.d: the mod matrix's slot-scoped half ----------------

    /// The four LFO runs — ONE set, shared by every sounding note (the
    /// scope split §8). Their DEFINITIONS are read from the slot's
    /// CURRENT patch: a tail riding another K## reads these outs
    /// shaped by the patch the slot points at now — the slot-scope
    /// limitation, named and accepted.
    lfo: [LFOS]LfoRun = @splat(.{}),
    /// Samples until the next control tick, PERSISTENT across render
    /// calls — the grid is absolute, so a render sliced into any span
    /// sizes lands every tick on the same sample (the determinism
    /// law's own requirement). 0 while nothing is live: the first
    /// thing that needs the clock gets a tick on the spot (A18).
    ctrl_acc: f64 = 0,

    /// THE RESOLUTION PANEL's publication (§4: the NEWEST instance) —
    /// one packed word per row, voice-less, written once per render
    /// call. One word = the UI can never read a `held` from this tick
    /// beside a `final` from the last.
    res_pub: [N_RES]atomic64.Value(u64) = @splat(atomic64.Value(u64).init(0)),
    /// ... and which table step wrote each row's held value, 1-based.
    res_from: [N_RES]std.atomic.Value(u16) = @splat(std.atomic.Value(u16).init(0)),
    /// Is a note sounding at all? The panel shows LAYERS while it is,
    /// and the patch's bare bases when it is not.
    res_live: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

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
    /// ... and their OSCILLATORS (XIV.e): what the 16-voice budget
    /// actually holds — the readout's honest denominator.
    voices_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    // ---- XIV.g: the trace ----------------------------------------
    //
    // Armed by `--dusk-trace`'s sink between Job.create and the
    // stepping, NEVER live (dust's XIII.f contract): with `trace_fn`
    // null — the only live state — the cost is one branch per event
    // and one per render call. The clock is the slot's own rendered
    // sample count, so an event's stamp IS the sample it lands on
    // (events fire at span heads and tick boundaries, before the span
    // that hears them renders).

    trace_fn: ?TraceFn = null,
    trace_ctx: *anyopaque = undefined,
    /// which DUSK1..8 this slot is, for the sink's per-slot blocks
    trace_slot: u8 = 0,
    /// samples rendered so far — the absolute clock events stamp
    trace_pos: u64 = 0,
    /// the road the CURRENT dispatch came in on — set at the three
    /// entrances (`row`, `tickRow`'s fire, `drain`) and by the glide's
    /// fallback, read by every event the dispatch causes
    trace_src: TraceSrc = .jam,
    /// XXI.d — THE EVENT RING's hook, installed by the graph after
    /// `arm` (an arm rebuilds the slot); null = nobody listens. The
    /// trace above is the OFFLINE stream (the oracle); this is the
    /// live one.
    event_fn: ?EventFn = null,
    event_ctx: *anyopaque = undefined,
    event_slot: u8 = 0,

    // ---- UI-thread producers -------------------------------------

    pub fn pushNoteOn(self: *Slot, note: u8, ins: u8) void {
        if (note == 0 or note > 120) return;
        // the jam has no vol column: full velocity (dust's §5.2 law)
        _ = self.ring.push(cmd(.note_on, note, ins, VEL_MAX));
    }
    pub fn pushNoteOff(self: *Slot, note: u8) void {
        _ = self.ring.push(cmd(.note_off, note, 0, 0));
    }
    pub fn pushAllOff(self: *Slot) void {
        _ = self.ring.push(cmd(.all_off, 0, 0, 0));
    }
    /// Point the slot at another K## without playing anything (the
    /// editor's selector, and a `.zon` reopening a project).
    pub fn pushPatch(self: *Slot, idx: u8) void {
        _ = self.ring.push(cmd(.patch, idx, 0, 0));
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

    /// XVIII.d THE MOD STRIP: the newest live note's four DAHDSR runs,
    /// or null with nothing sounding. Same racy-and-benign read as
    /// `scanPos` — the strip is a glance, and a torn byte in it is one
    /// pixel for one frame.
    pub fn newestModEnvs(self: *const Slot) ?[]const dust.EnvRun {
        const inst = self.newestLive() orelse return null;
        return &inst.menv;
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

    /// One event into the sink — a null check while live (the only
    /// state a session ever runs), a line while `--dusk-trace` reads.
    inline fn trace(self: *Slot, ev: TraceEv) void {
        if (self.trace_fn) |tf| tf(self.trace_ctx, self.trace_pos, self.trace_slot, ev);
    }

    inline fn event(self: *const Slot, ev: Ev) void {
        if (self.event_fn) |f| f(self.event_ctx, self.event_slot, ev);
    }

    /// A PENDING RESET IS TAKEN BY WHOEVER REACHES IT FIRST, before
    /// their own event — dust's s82 lesson verbatim: the transport's
    /// restart and row 0's note-on land in the same render call.
    fn takeReset(self: *Slot) void {
        if (!self.reset_request.swap(false, .acq_rel)) return;
        while (self.ring.pop()) |_| {} // stale intents die with the world
        self.silence();
        self.trace(.{ .kind = .reset, .src = .xport });
    }

    pub fn drain(self: *Slot) void {
        self.takeReset();
        while (self.ring.pop()) |raw| {
            const kind: CmdKind = @enumFromInt(@as(u8, @truncate(raw >> 24)));
            const a: u8 = @truncate(raw);
            const b: u8 = @truncate(raw >> 8);
            const c: u8 = @truncate(raw >> 16);
            self.trace_src = .jam;
            switch (kind) {
                .note_on => self.noteOnVel(a, b, c),
                // a keyed release only answers a note actually held:
                // the jam fan-out sends the lifted key to every slot,
                // and lifting an old key must not cut the new one
                // (dust's own rule, instance-shaped)
                .note_off => if (a == 0) self.noteOff() else self.noteOffKey(a),
                .all_off => self.releaseAll(),
                .patch => {
                    self.selectPatch(a);
                    self.trace(.{ .kind = .patch, .src = .jam, .a = a });
                },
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

    /// A start from the top: the column begins with its own patch, as an export does.
    pub fn goHome(self: *Slot) void {
        self.selectPatch(self.home);
    }

    /// The row dispatch — the player hands the cell over at the row's
    /// own tick boundary. `takeReset` runs FIRST (the other road).
    ///
    /// XIV.f: `SDx` decides whether this cell happens at all right now
    /// (the whole cell waits, dust's own gate), so it is read before
    /// anything else; `applyRow` below is the dialect proper.
    pub fn row(self: *Slot, c: Cell) void {
        self.takeReset();
        self.trace_src = .row;
        if (c.fx == FX_S and (c.param >> 4) == S_DELAY and (c.param & 0xF) != 0) {
            self.del_cell = c;
            self.del_ticks = c.param & 0xF;
            self.trace(.{ .kind = .wait, .src = .row, .a = self.del_ticks });
            return;
        }
        self.applyRow(c);
    }

    /// A cell, applied. `row` and the note delay's countdown both land
    /// here, so a delayed cell is the SAME cell one tick later and not
    /// a second dialect. THE ORDER IS THE ROW'S OWN (dust's rule): the
    /// effect first (`Gxx` decides whether the note retriggers or is a
    /// destination), then velocity, then the note.
    fn applyRow(self: *Slot, c: Cell) void {
        // the ring hears the cell as the dialect spells it (XXI.d)
        if (c.fx != 0) self.event(.{ .kind = .effect, .a = c.fx, .b = c.param });
        if (c.vel) |v| self.event(.{ .kind = .volcol, .a = v });
        if (c.note != 0 and c.fx != FX_G)
            self.event(.{ .kind = if (c.note <= 120) .note_on else .note_off, .a = c.note, .b = c.ins });
        var glide_to: ?u8 = null;
        // THE COLUMN'S NEXT CELL STOPS THE SLIDE, an empty row does not: the
        // player hands us no empty row, so a slide goes on over them (m64
        // ruled it stays so, SETTLED). The pitch it reached is where it stays
        // (each instance keeps its own `fx_cents`).
        self.fx_kind = .none;
        switch (c.fx) {
            FX_E, FX_F, FX_G => {
                const kind: PitchFx = switch (c.fx) {
                    FX_E => .down,
                    FX_F => .up,
                    else => .glide,
                };
                // IT's memory rule: 00 repeats what this letter last
                // used on this column.
                const k = @intFromEnum(kind);
                if (c.param != 0) self.fx_mem[k] = c.param;
                const rate = self.fx_mem[k];
                if (rate != 0) {
                    self.fx_kind = kind;
                    self.fx_rate = @floatFromInt(rate);
                    // the glide's own line carries the target (glideRow)
                    if (kind != .glide) self.trace(.{
                        .kind = if (kind == .down) .slide_dn else .slide_up,
                        .src = self.trace_src,
                        .a = rate,
                    });
                }
                if (kind == .glide) {
                    // THE GLIDE OWNS THE NOTE: the cell's note is a
                    // DESTINATION, not a trigger — the one thing a
                    // route cannot make, and the reason the letter is
                    // in the dialect at all.
                    if (c.note != 0 and c.note <= 120) glide_to = c.note;
                }
            },
            FX_S => switch (c.param >> 4) {
                // `SFx` — IT's own macro select, meaning IT's own thing.
                S_MACRO => {
                    self.macro_sel = c.param & 0xF;
                    self.trace(.{ .kind = .sfx, .src = self.trace_src, .a = self.macro_sel });
                },
                else => {},
            },
            FX_Z => {
                // `Zxx` — the value, into whichever slot `SFx` chose.
                // The FIRST one a column sends is what wakes the macro
                // up: before it, the binding's range is a promise and
                // not a number (see `macroT`).
                const i = @min(self.macro_sel, MACROS - 1);
                self.macro_val[i] = @min(c.param, MACRO_MAX);
                self.macro_set[i] = true;
                self.trace(.{
                    .kind = .zxx,
                    .src = self.trace_src,
                    .a = @intCast(i),
                    .b = self.macro_val[i],
                });
            },
            else => {},
        }

        // ---- velocity: the note's own dynamic ------------------------
        // A note captures its velocity at note-on (`noteOnVel`); a vol
        // cell WITHOUT a note — or on a glide row, where the note is a
        // destination — swells the column's foreground note instead:
        // velocity is an instance fact, so the newest live one takes it.
        const vel: u8 = @min(c.vel orelse VEL_MAX, VEL_MAX);
        if (c.vel != null and (c.note == 0 or c.note > 120 or glide_to != null)) {
            if (self.newestLiveMut()) |inst| {
                inst.vel = vel;
                self.trace(.{ .kind = .vel, .src = self.trace_src, .a = vel });
            }
        }

        // ---- the note -----------------------------------------------
        if (glide_to) |target| {
            self.glideRow(target, c.ins, vel);
        } else switch (c.note) {
            0 => if (c.ins != 0) {
                self.selectPatch(c.ins - 1);
                self.trace(.{ .kind = .patch, .src = self.trace_src, .a = c.ins - 1 });
            },
            NOTE_OFF, NOTE_FADE => self.noteOff(),
            NOTE_CUT => self.cutAll(),
            else => if (c.note <= 120)
                self.noteOnVel(c.note, c.ins, vel),
        }
        self.publishDialect();
    }

    /// ONE TICK OF THE ROW, for the one command that counts them
    /// (`SDx`). The player calls this every tick on every armed slot;
    /// it does nothing unless a delay is waiting, and the expiring cell
    /// lands on that tick's own sample boundary.
    pub fn tickRow(self: *Slot) void {
        if (self.del_ticks == 0) return;
        self.del_ticks -= 1;
        if (self.del_ticks != 0) return;
        const c = self.del_cell;
        self.del_cell = .{};
        self.trace_src = .sdx; // the expiring cell's events wear the delay
        self.applyRow(c);
    }

    /// `Gxx`'s row half. THE GLIDE IS MONO-ONLY (§8's ruling): it
    /// CONTINUES the newest live instance when that instance is one
    /// voice — no retrigger, no table restart, the pattern layer walks
    /// toward the target. A POLY instance retriggers as a plain chord
    /// (the FX picker dims the letter — the honest answer, given where
    /// the cell is typed); nothing sounding plays the note (IT's own
    /// rule, dust's too).
    ///
    /// B7's field fires here and only here: a glide onto a RELEASED
    /// tail re-gates it — the note CONTINUES the instance — attacking
    /// from where the release stands (`keep`, the 6581's own re-gate
    /// behaviour: the counter attacks from wherever it is) or from
    /// silence (`zero`).
    fn glideRow(self: *Slot, target: u8, ins: u8, vel: u8) void {
        const inst = self.newestLiveMut() orelse {
            self.fx_kind = .none;
            // B22's other half: nothing sounding plays the note — the
            // fallback road wears its own source in the trace
            self.trace_src = .glide;
            self.noteOnVel(target, ins, vel);
            return;
        };
        if (inst.n_voices > 1) {
            self.fx_kind = .none;
            // B22: a poly instance retriggers as a plain chord —
            // deterministic, never swallowed, and attributed
            self.trace_src = .glide;
            self.noteOnVel(target, ins, vel);
            return;
        }
        // the ins byte re-points the SLOT (the next note's patch); the
        // continued instance keeps the K## it was born on — its frame
        // set was captured with it, and a mid-note swap is a click
        if (ins != 0) {
            self.selectPatch(ins - 1);
            self.trace(.{ .kind = .patch, .src = self.trace_src, .a = ins - 1 });
        }
        // cents from the note that is SOUNDING — the origin never
        // moves, so a glide chain walks one accumulator
        self.fx_target = @floatFromInt((@as(i32, target) - @as(i32, inst.note)) * 100);
        self.trace(.{
            .kind = .glide,
            .src = self.trace_src,
            .note = target,
            .a = self.fx_mem[@intFromEnum(PitchFx.glide)],
        });
        if (!inst.held()) {
            if (self.instPatch(inst)) |p| self.regate(inst, p);
        }
    }

    /// The re-gate (B7): the amp machinery re-attacks on the continued
    /// instance. `keep` rises from the standing level (the chip's own
    /// behaviour — no click, the tail folds into the new attack);
    /// `zero` articulates from silence. Only the amp's own machinery
    /// moves — the glide touches no table, no LFO, and no envelope
    /// that is not carrying the amplitude.
    fn regate(self: *Slot, inst: *Inst, p: *const Patch) void {
        inst.gate = true;
        if (p.amp_trig == .zero) inst.env.level = 0;
        inst.env.stage = .attack;
        inst.env.fast = false;
        inst.env.wait = 0;
        if (p.amp_src.envIndex()) |ai| {
            const e = &inst.menv[ai];
            const start: f32 = if (p.amp_trig == .keep) e.val else 0;
            e.* = .{ .stage = .delay, .val = start, .from = start };
        }
        self.trace(.{
            .kind = .gate,
            .src = self.trace_src,
            .note = inst.note,
            .a = if (p.amp_trig == .zero) 1 else 0,
        });
    }

    fn newestLiveMut(self: *Slot) ?*Inst {
        var best: ?*Inst = null;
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

    /// What the MACRO face reads back, published after every row (and
    /// cleared by `silence` — the world's reset takes the readout too).
    fn publishDialect(self: *Slot) void {
        const v: u8 = if (self.newestLive()) |i| i.vel else VEL_MAX;
        self.vel_pub.store(v, .monotonic);
        self.macro_sel_pub.store(self.macro_sel, .monotonic);
        for (0..MACROS) |i| self.macro_pub[i].store(
            if (self.macro_set[i]) self.macro_val[i] else NOT_SENT,
            .monotonic,
        );
    }

    /// The NOW column's three reads (UI thread; racy and benign).
    pub fn dialVel(self: *const Slot) u8 {
        return self.vel_pub.load(.monotonic);
    }

    pub fn dialSel(self: *const Slot) u8 {
        return self.macro_sel_pub.load(.monotonic);
    }

    pub fn dialMacro(self: *const Slot, i: usize) ?u8 {
        if (i >= MACROS) return null;
        const v = self.macro_pub[i].load(.monotonic);
        return if (v == NOT_SENT) null else v;
    }

    /// Sounding oscillators right now — what the POOL budget counts
    /// since XIV.e (§8: "16 voices per slot"): a 4-voice chord over
    /// its predecessor's 4-voice tail is 8 of the 16.
    fn liveVoices(self: *const Slot) u32 {
        var n: u32 = 0;
        for (&self.pool) |*i| {
            if (i.live()) n += i.n_voices;
        }
        return n;
    }

    /// The steal: the OLDEST NOTE goes WHOLE — a chord losing one
    /// finger mid-tail sounds broken in a way nobody can diagnose
    /// (DESIGN-DUSK §8). A hard kill, like the pre-e full-pool steal:
    /// sixteen voices deep, the ear has moved on.
    fn stealOldest(self: *Slot) void {
        var oldest: ?*Inst = null;
        var best_age: u32 = 0;
        for (&self.pool) |*i| {
            if (!i.live()) continue;
            const age = self.births -% i.born; // wrap-safe ordering
            if (oldest == null or age >= best_age) {
                best_age = age;
                oldest = i;
            }
        }
        if (oldest) |i| {
            self.trace(.{
                .kind = .steal,
                .src = self.trace_src,
                .note = i.note,
                .c = i.n_voices,
            });
            i.* = .{};
        }
    }

    fn claim(self: *Slot, need: u8) *Inst {
        // XIV.e: the budget is VOICES, not instances — steal oldest
        // notes whole until the newcomer's oscillators fit
        while (self.liveVoices() + need > POOL and self.anyLive())
            self.stealOldest();
        for (&self.pool) |*i| {
            if (!i.live()) return i;
        }
        // unreachable while POOL >= MAX_VOICES (the budget freed one);
        // kept as the pre-e fallback rather than an assert
        var oldest: *Inst = &self.pool[0];
        var best_age: u32 = 0;
        for (&self.pool) |*i| {
            const age = self.births -% i.born;
            if (age >= best_age) {
                best_age = age;
                oldest = i;
            }
        }
        return oldest;
    }

    /// A note-on at FULL velocity — the jam's own door (an empty vol
    /// cell IS full velocity, dust's §5.2 law).
    pub fn noteOn(self: *Slot, note: u8, ins: u8) void {
        self.noteOnVel(note, ins, VEL_MAX);
    }

    /// A note-on: the held instance goes into RELEASE (its tail sings
    /// under the newcomer — the overlap that IS the polyphony's first
    /// half), and a fresh instance starts from silence. XIV.e: the
    /// instance claims the patch's VOICES out of the pool budget —
    /// one cell can be a whole chord.
    pub fn noteOnVel(self: *Slot, note: u8, ins: u8, vel: u8) void {
        if (ins != 0) self.selectPatch(ins - 1);
        const p = self.patch() orelse return;
        const sets = self.sets orelse return;
        const set = &sets[@min(self.patch_idx, PATCHES - 1)];
        // the previous note ends the way a note ends: by its release
        for (&self.pool) |*i| {
            if (i.held()) self.release(i);
        }
        // the count is CAPTURED here (it is what this note claims);
        // interval/detune/width stay live per span
        const grid_n: u8 = @intCast(std.math.clamp(
            @as(i32, p.voices),
            1,
            @as(i32, @intCast(MAX_VOICES)),
        ));
        const inst = self.claim(grid_n);
        self.births +%= 1;
        inst.* = .{
            .patch_idx = self.patch_idx,
            .note = note,
            .born = self.births,
            .n_voices = grid_n,
            .stereo = grid_n > 1,
            .vnorm = if (grid_n > 1)
                1.0 / @sqrt(@as(f32, @floatFromInt(grid_n)))
            else
                1.0,
            .set = set.*,
            .amp_cur = @as(f32, @floatFromInt(@min(p.amp, AMP_MAX))) / AMP_MAX,
            .env = .{ .stage = .attack, .level = 0, .wait = 0 },
            .gate = true,
            .vel = @min(vel, VEL_MAX),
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
            inst.gate = false;
            self.trace(.{
                .kind = .mute,
                .src = self.trace_src,
                .note = note,
                .a = self.patch_idx,
            });
            return;
        }
        self.trace(.{
            .kind = .note,
            .src = self.trace_src,
            .note = note,
            .a = self.patch_idx,
            .b = inst.vel,
            .c = grid_n,
        });
        // XIV.e — the voices past the first: the strum's stagger and
        // the start phase (§5). Voice 0 anchors at delay 0, phase 0 —
        // the note's own attack stays the letters a..d attack — and
        // `spread` seeds the stack from the note's own rng (§3: a
        // render is a pure function of the file, forever).
        if (grid_n > 1) {
            const strum = self.msSamples(@min(p.strum_ms, STRUM_MAX_MS));
            const flf = @as(f64, @floatFromInt(set.frame_len));
            var rng = self.seed ^ (@as(u32, inst.note) << 7) ^
                (@as(u32, inst.patch_idx) << 21) ^ (inst.born *% 0xB529_7A4D);
            if (rng == 0) rng = 1;
            for (inst.v[1..grid_n], 1..) |*vc, vi| {
                vc.delay = strum * @as(f64, @floatFromInt(vi));
                if (p.phase == .spread)
                    vc.phase = @as(f64, @floatFromInt(xorshift(&rng) >> 8)) /
                        16777216.0 * flf;
            }
        }
        // XIV.d — the modulators start WITH the note (XIII.c's
        // startMods, split by scope): the envelopes and the random
        // draw on the INSTANCE, the shared LFOs restarted on the slot.
        self.startMods(inst, p);
        // XIV.b — start the scanners (XIII.b's startTables, instance-
        // scoped): position at the head (or the TAIL for a reverse
        // scan), rng seeded per note, step 0 applied so the note's
        // first sample already carries it.
        self.startTables(inst, p);
        // then the ONE conversion, with everything step 0 said summed in
        self.updateInc(inst, p);
        self.refreshSpread(inst, p);
        self.refreshRead(inst, p);
        self.refreshFilter(inst, p);
        _ = self.note_trig.fetchAdd(1, .monotonic);
        self.patch_pub.store(self.patch_idx, .monotonic);
        // XIV.f: the NOW column follows the jam road too — a keyed
        // note's velocity is a fact the MACRO face shows.
        self.vel_pub.store(inst.vel, .monotonic);
    }

    /// THE MODULATORS START WITH THE NOTE (§3's determinism included:
    /// every random draw is seeded from the slot seed, the note, the
    /// patch and the BIRTH — two overlapping repeats of one note each
    /// draw their own numbers, deterministically, forever).
    fn startMods(self: *Slot, inst: *Inst, p: *const Patch) void {
        var rng = self.seed ^ (@as(u32, inst.note) *% 0x9E37_79B9) ^
            (@as(u32, inst.patch_idx) << 19) ^ (inst.born *% 0x85EB_CA6B);
        if (rng == 0) rng = 1;
        inst.note_rand = randBipolar(&rng);
        // the SLOT's LFOs: `on_note` restarts the SHARED run on every
        // note-on — the cheap-poly answer, named as a limitation (§8).
        // FREE carries its phase across the note; the FADE still keys
        // off the note, because a fade is a per-note articulation.
        for (&self.lfo, 0..) |*r, i| {
            if (p.lfos[i].retrig == .free) {
                r.t = 0;
                continue;
            }
            r.* = .{};
            r.rng = self.seed ^ (@as(u32, inst.note) << 5) ^
                (@as(u32, inst.patch_idx) << 13) ^
                (@as(u32, @intCast(i)) << 27) ^ (inst.born *% 0x9E37_79B9);
            if (r.rng == 0) r.rng = 1;
            r.held = randBipolar(&r.rng);
            r.next = randBipolar(&r.rng);
        }
        for (&inst.menv) |*e| e.* = .{ .stage = .delay };
        // the zero-dt settle: zero-length stages are passed through on
        // the spot, so a VIRGIN envelope is a constant 1.0 from the
        // note's first sample (the XIII.e++ arming rule — picking one
        // as amp_src before shaping it is an organ, not silence)
        for (0..LFOS) |i| self.lfoTick(p, i, 0);
        for (0..MOD_ENVS) |i| self.menvTick(inst, p, i, 0);
        inst.mods = self.resolveInst(inst, p);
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
    /// would. XIV.d: it beats the ENVELOPE-owned tail too — the fast
    /// carrier fade multiplies whatever the envelope still holds, so
    /// the gain reaches zero in the same ~6 ms whoever owns the amp
    /// (§9's list: everything that silences a slot beats the tail).
    pub fn cutAll(self: *Slot) void {
        for (&self.pool) |*i| {
            if (!i.live()) continue;
            i.gate = false;
            i.env.stage = .release;
            i.env.fast = true;
            i.env.wait = 0;
            self.trace(.{ .kind = .cut, .src = self.trace_src, .note = i.note });
        }
    }

    // ---- an edit under a playing song (XXXV.4), while nobody renders

    /// Every note on this K## ends as `^^^` ends it: its frames are replaced.
    pub fn cutPatch(self: *Slot, idx: u8) void {
        for (&self.pool) |*i| {
            if (!i.live() or i.patch_idx != idx) continue;
            i.gate = false;
            i.env.stage = .release;
            i.env.fast = true;
            i.env.wait = 0;
        }
    }

    pub fn readsFrames(self: *const Slot, frames: []const f32) bool {
        for (&self.pool) |*i| if (i.live() and i.set.data.ptr == frames.ptr) return true;
        return false;
    }

    /// Dead at once: this memory goes now.
    pub fn dropFrames(self: *Slot, frames: []const f32) void {
        for (&self.pool) |*i| if (i.set.data.ptr == frames.ptr) {
            i.* = .{};
        };
    }

    /// Two K## changed places. `cells` = in the patterns, too.
    pub fn renumber(self: *Slot, a: u8, b: u8, cells: bool) void {
        self.patch_idx = rig.renumbered(self.patch_idx, a, b);
        self.home = rig.renumbered(self.home, a, b);
        self.patch_pub.store(self.patch_idx, .monotonic);
        for (&self.pool) |*i| i.patch_idx = rig.renumbered(i.patch_idx, a, b);
        if (cells) self.del_cell.ins = rig.renumbered(self.del_cell.ins, a + 1, b + 1);
    }

    /// The instance's OWN patch (a tail can ride another K## than the
    /// slot points at) — null means "left alone": no sound, no edit.
    fn instPatch(self: *const Slot, i: *const Inst) ?*const Patch {
        const bank = self.bank orelse return null;
        const p = &bank[@min(i.patch_idx, PATCHES - 1)];
        if (p.engine != ENGINE_DUSK_V1) return null;
        return p;
    }

    fn release(self: *Slot, i: *Inst) void {
        i.gate = false;
        self.trace(.{ .kind = .rel, .src = self.trace_src, .note = i.note });
        // XIV.d: every DAHDSR lets go WITH the note — their releases
        // shape the route tails (and, when one owns the amp, the
        // note's own end), each falling from where it actually stands
        for (&i.menv) |*e| {
            if (e.stage != .idle and e.stage != .release) {
                e.from = e.val;
                e.t = 0;
                e.stage = .release;
            }
        }
        if (self.instPatch(i)) |p| {
            if (p.amp_src != .adsr) {
                // §9's HELD GATE: the envelope owns the ending — the
                // nibble carrier PARKS until the envelope reaches idle
                // (ampEnvLifecycle then runs it out at CALC R=0, ~6 ms
                // at zero gain: DUST's calc-mode arithmetic, inaudible)
                return;
            }
        }
        i.env.stage = .release;
        i.env.wait = 0;
    }

    /// Everything gone NOW — arm, park, transport reset. The hard stop
    /// (a restart is about to retrigger over it; the audible case is
    /// covered by the s82 ordering, not by a fade). XIV.d: the shared
    /// LFO runs and the control grid die with the world too — an
    /// offline render starts from exactly this state, which is what
    /// makes a golden render a pure function of the file.
    pub fn silence(self: *Slot) void {
        for (&self.pool) |*i| i.* = .{};
        self.lfo = @splat(.{});
        self.ctrl_acc = 0;
        // XIV.f: the COLUMN's memories die with the world too (dust's
        // rule) — a macro value is a performance, and an offline render
        // must start from exactly this state to be a pure function of
        // the file.
        self.fx_kind = .none;
        self.fx_rate = 0;
        self.fx_target = 0;
        self.fx_mem = @splat(0);
        self.macro_val = @splat(0);
        self.macro_set = @splat(false);
        self.macro_sel = 0;
        self.del_cell = .{};
        self.del_ticks = 0;
        self.publishDialect();
        for (0..N_RES) |i| {
            self.res_pub[i].store(0, .monotonic);
            self.res_from[i].store(0, .monotonic);
        }
        self.res_live.store(false, .monotonic);
        self.live_pub.store(0, .monotonic);
        self.voices_pub.store(0, .monotonic);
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
                if (s.mode != .hold)
                    inst.h_from[@intFromEnum(ResRow.morph)] = @intCast(idx + 1);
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
                inst.h_from[@intFromEnum(ResRow.pitch)] = @intCast(idx + 1);
            },
            .filter => {
                // XIV.c — every field holds unless its set_ flag is on
                // (the layering law's rule 3, DUST's filter table
                // verbatim, one chip fact fewer)
                const s = p.filter_steps[idx];
                if (s.set_cutoff) {
                    inst.h_cut = @min(s.cutoff, FILTER_CUTOFF_MAX);
                    inst.h_from[@intFromEnum(ResRow.cutoff)] = @intCast(idx + 1);
                }
                if (s.set_res) {
                    inst.h_res = s.res;
                    inst.h_from[@intFromEnum(ResRow.res)] = @intCast(idx + 1);
                }
                if (s.set_mode) {
                    inst.h_lp = s.lp;
                    inst.h_bp = s.bp;
                    inst.h_hp = s.hp;
                }
            },
        }
    }

    /// Every float that becomes a register value goes through here:
    /// zero AND NaN return 0, the rest clamps before the conversion —
    /// a route's amount times a curve times a depth is three multiplies
    /// away from anything the UI railed, and one Inf in a debug build
    /// is a crash rather than a wrong note (dust's s85 lesson, GOTCHAS
    /// carries it). `held + modI(0)` IS `held`: the byte-identity pin.
    fn modI(x: f32) i32 {
        if (!(x > 0) and !(x < 0)) return 0; // zero, and NaN with it
        return @intFromFloat(@round(std.math.clamp(x, -1.0e6, 1.0e6)));
    }

    /// The ONE conversion (I.3d++): note + the pitch table's cents +
    /// the resolver's cents + THIS VOICE's interval/detune (XIV.e) ->
    /// a level-0 phase increment, one per voice. Called on pitch
    /// EVENTS only (span heads are pitch events now that a route can
    /// move cents); a glide rides its precomputed ratio between
    /// events. Voice 0 at the default grid is `(h_cents + mods) + 0.0`
    /// — `h_cents` to the bit, the letters a..d pin. The grid is read
    /// LIVE: dial a detune under a held supersaw and hear it open.
    fn updateInc(self: *Slot, inst: *Inst, p: *const Patch) void {
        // XIV.f: `fx_cents` is THE PATTERN'S layer, summed beside the
        // table's held value and the resolver's — a slide under a
        // running pitch table moves the table's output instead of
        // fighting it (the layering law; +0.0 exact while no command
        // has run, the byte-identity pin).
        const base = inst.h_cents + inst.fx_cents + @as(f64, inst.mods.cents);
        for (inst.v[0..inst.n_voices], 0..) |*vc, i| {
            const vcents: f64 = @floatFromInt(@as(i32, p.interval[i]) * 100 +
                @as(i32, p.detune[i]));
            vc.inc = noteHz(inst.note, base + vcents) *
                @as(f64, @floatFromInt(inst.set.frame_len)) / self.sample_rate;
        }
    }

    /// XIV.e — the WIDTH's gains, THE BALANCE LAW PER VOICE (§8): the
    /// voices stand at even positions across ±width/64 of the slot's
    /// own field, voice 1 leftmost through voice N rightmost (a strum
    /// rakes left to right); each position attenuates its FAR side by
    /// cos(|pos|·π/2) and never moves the near one — width 0 is exact
    /// dual-mono, and no side is ever louder than the voice played
    /// (the strip pot's own law, one stage earlier). Live per span.
    fn refreshSpread(self: *Slot, inst: *Inst, p: *const Patch) void {
        _ = self;
        const n = inst.n_voices;
        if (!inst.stereo or n <= 1) return;
        const wn = @as(f32, @floatFromInt(@min(p.width, WIDTH_MAX))) /
            @as(f32, @floatFromInt(WIDTH_MAX));
        const span = @as(f32, @floatFromInt(n - 1));
        for (inst.v[0..n], 0..) |*vc, i| {
            const pos = wn * (@as(f32, @floatFromInt(i)) * 2.0 - span) / span;
            const far = @cos(@abs(pos) * (std.math.pi / 2.0));
            if (pos > 0) {
                vc.gl = far;
                vc.gr = 1.0;
            } else if (pos < 0) {
                vc.gl = 1.0;
                vc.gr = far;
            } else {
                vc.gl = 1.0;
                vc.gr = 1.0;
            }
        }
    }

    /// What the morph IS right now: an armed table's held value, or the
    /// live knob (letter a's road — reading the bank per span is what
    /// makes a knob nudge audible on the sounding note).
    fn morphOf(inst: *const Inst, p: *const Patch) f32 {
        if (inst.runs[@intFromEnum(Table.morph)].armed) return inst.h_morph;
        return std.math.clamp(p.morph, 0.0, 1.0);
    }

    /// Recompute the cached read state: the mip level each VOICE's own
    /// pitch asks for (unless `alias: raw` — XIV.e: two voices an
    /// octave apart read two different mips), and the two frames the
    /// morph blends. Cheap — index arithmetic per voice — and run only
    /// at span heads and on morph/pitch events.
    fn refreshRead(self: *Slot, inst: *Inst, p: *const Patch) void {
        _ = self;
        const set = &inst.set;
        // the layering law: the table (or the knob) produced the value,
        // the matrix OFFSETS it here and never writes it back — an LFO
        // on `morph` oscillates around the centre instead of walking
        const m = std.math.clamp(morphOf(inst, p) + inst.mods.morph / 100.0, 0.0, 1.0);
        const mpos = m * @as(f32, @floatFromInt(set.frames - 1));
        const f0: u32 = @intFromFloat(mpos);
        const f1: u32 = @min(f0 + 1, set.frames - 1);
        inst.r_ff = mpos - @as(f32, @floatFromInt(f0));
        for (inst.v[0..inst.n_voices]) |*vc| {
            vc.level = mipLevel(set, vc.inc, p.alias);
            const fl = set.levelLen(vc.level);
            vc.flen = fl;
            vc.scale = 1.0 / @as(f64, @floatFromInt(@as(u32, 1) << @intCast(vc.level)));
            const off = set.levelOff(vc.level);
            vc.lo = set.data[off + @as(usize, f0) * fl ..][0..fl];
            vc.hi = set.data[off + @as(usize, f1) * fl ..][0..fl];
        }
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
            inst.f_ic1r = 0;
            inst.f_ic2r = 0;
            return;
        }
        inst.f_lp = lp;
        inst.f_bp = bp;
        inst.f_hp = hp;
        // XIV.d — the routes SUM onto the held values here (the seats
        // §19 built), clamped once onto the register rails; a zero
        // offset is arithmetically the value itself.
        const drv: i32 = std.math.clamp(
            @as(i32, p.filter.drive) + modI(inst.mods.drive),
            0,
            @as(i32, DRIVE_MAX),
        );
        inst.f_drv = @as(f32, @floatFromInt(drv)) /
            @as(f32, @floatFromInt(DRIVE_UNITY));
        const held_cut: u16 = if (armed) inst.h_cut else @min(p.filter.cutoff, FILTER_CUTOFF_MAX);
        const held_res: u8 = if (armed) inst.h_res else p.filter.resonance;
        const cut: u16 = @intCast(std.math.clamp(
            @as(i32, held_cut) + modI(inst.mods.cutoff),
            0,
            @as(i32, FILTER_CUTOFF_MAX),
        ));
        const res: u8 = @intCast(std.math.clamp(
            @as(i32, held_res) + modI(inst.mods.res),
            0,
            @as(i32, FILTER_RES_MAX),
        ));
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
    /// is a whistle instead of an overflow. XIV.e: the state comes in
    /// by pointer so a STEREO instance runs the same filter on its own
    /// R pair — one filter per instance, on a stereo lane.
    inline fn svfState(inst: *const Inst, x: f32, ic1: *f32, ic2: *f32) f32 {
        const v3 = x - ic2.*;
        const v1 = inst.f_a1 * ic1.* + inst.f_a2 * v3;
        const v2 = ic2.* + inst.f_a2 * ic1.* + inst.f_a3 * v3;
        var b1 = 2.0 * v1 - ic1.*;
        var b2 = 2.0 * v2 - ic2.*;
        const e = b1 * b1 + b2 * b2;
        if (e > 1.0) {
            const s = 1.0 / (1.0 + BITE_HARDNESS * (e - 1.0));
            b1 *= s;
            b2 *= s;
        }
        ic1.* = b1;
        ic2.* = b2;
        var y: f32 = 0;
        if (inst.f_lp) y += v2;
        if (inst.f_bp) y += v1;
        if (inst.f_hp) y += x - inst.f_k * v1 - v2;
        return y;
    }

    inline fn svf(inst: *Inst, x: f32) f32 {
        return svfState(inst, x, &inst.f_ic1, &inst.f_ic2);
    }

    // ---- XIV.d: the mod matrix engine ----------------------------
    //
    // XIII.c's resolver, split by the scope law (§8): `lfoTick` moves
    // the SLOT's four shared runs, `menvTick` one INSTANCE's DAHDSR,
    // and `resolveInst` sums one instance's routes into its own
    // offsets. Everything advances on the 1 kHz control grid inside
    // `render`; while `modsLive` is false none of it is consulted and
    // the letter-c render road runs byte for byte (A18).

    fn msSamples(self: *const Slot, ms: u16) f64 {
        return @as(f64, @floatFromInt(ms)) * self.sample_rate / 1000.0;
    }

    fn ctrlSamples(self: *const Slot) f64 {
        return @max(self.sample_rate / CTRL_HZ, 1.0);
    }

    /// A ramp, bent (dust's own three words).
    fn bend(k: f32, c: Curve) f32 {
        const x = std.math.clamp(k, 0.0, 1.0);
        return switch (c) {
            .lin => x,
            .exp => x * x,
            .log => @sqrt(x),
        };
    }

    /// A triangle that STARTS AT ZERO and rises: a vibrato has to
    /// begin at the note's own pitch, not a semitone under it.
    fn triWave(ph: f64) f32 {
        const x: f32 = @floatCast(ph);
        if (x < 0.25) return x * 4.0;
        if (x < 0.75) return 2.0 - x * 4.0;
        return x * 4.0 - 4.0;
    }

    /// One LFO, one control tick — dust's own arithmetic, the slot's
    /// current patch supplying the shape (the slot-scope limitation).
    fn lfoTick(self: *Slot, p: *const Patch, i: usize, dt: f64) void {
        const l = &p.lfos[i];
        const r = &self.lfo[i];
        if (!l.on()) {
            r.out = 0;
            return;
        }
        const cyc = l.cycleSamples(self.clock);
        r.t += dt;
        r.phase += dt / cyc;
        var guard: usize = 0;
        while (r.phase >= 1.0 and guard < 64) : (guard += 1) {
            r.phase -= 1.0;
            // a cycle boundary is where the two random shapes draw
            r.held = r.next;
            r.next = randBipolar(&r.rng);
        }
        if (r.phase >= 1.0) r.phase = @mod(r.phase, 1.0);
        // THE START PHASE OFFSETS THE READ, never the cycle boundaries
        const ph = @mod(r.phase + @as(f64, @floatFromInt(l.phase)) / 256.0, 1.0);
        var v: f32 = switch (l.shape) {
            .off => 0,
            .tri => triWave(ph),
            .saw_up => @floatCast(ph * 2.0 - 1.0),
            .saw_dn => @floatCast(1.0 - ph * 2.0),
            .pulse => if (ph < 0.5) 1.0 else -1.0,
            .sine => @floatCast(@sin(ph * 2.0 * std.math.pi)),
            .s_and_h => r.held,
            .rand_smooth => r.held + (r.next - r.held) * @as(f32, @floatCast(r.phase)),
        };
        if (l.quantize > 1) {
            const n: f32 = @floatFromInt(@as(u32, l.quantize) - 1);
            v = @round((v + 1.0) * 0.5 * n) / n * 2.0 - 1.0;
        }
        var g = @as(f32, @floatFromInt(l.depth)) / 100.0;
        if (l.fade_ms > 0) {
            const fs = self.msSamples(l.fade_ms);
            if (r.t < fs) g *= @floatCast(r.t / @max(fs, 1.0));
        }
        r.out = std.math.clamp(v * g, -2.0, 2.0);
    }

    fn stageLen(self: *const Slot, e: *const ModEnv, st: ModEnvStage) f64 {
        return switch (st) {
            .delay => self.msSamples(e.delay_ms),
            .attack => self.msSamples(e.attack_ms),
            .hold => self.msSamples(e.hold_ms),
            .decay => self.msSamples(e.decay_ms),
            .release => self.msSamples(e.release_ms),
            .idle, .sustain => 0,
        };
    }

    /// One DAHDSR, one control tick, ONE INSTANCE's run (the scope
    /// split). A stage dialed to 0 ms passes straight through, so a
    /// fresh envelope (all times zero, sustain 100 %) is a CONSTANT —
    /// the honest reading of "nothing has been shaped yet", and the
    /// arming rule §9 leans on (a virgin `amp_src = env` is an organ).
    fn menvTick(self: *Slot, inst: *Inst, p: *const Patch, i: usize, dt: f64) void {
        const e = &p.mod_envs[i];
        const r = &inst.menv[i];
        if (r.stage == .idle) {
            r.val = 0;
            return;
        }
        r.t += dt;
        const sus: f32 = @as(f32, @floatFromInt(@min(e.sustain, 100))) / 100.0;
        var guard: usize = 0;
        while (guard < 8) : (guard += 1) {
            if (r.stage == .sustain) {
                r.val = sus;
                return;
            }
            if (r.stage == .idle) {
                r.val = 0;
                return;
            }
            const len = self.stageLen(e, r.stage);
            if (r.t < len) break;
            r.t -= len;
            const leaving = r.stage;
            r.stage = switch (r.stage) {
                .delay => .attack,
                .attack => .hold,
                .hold => .decay,
                // LOOP takes the decay's end back to the delay instead
                // of parking on sustain: a shape you drew, on repeat.
                .decay => if (e.loop) .delay else .sustain,
                else => .idle,
            };
            // the release's carried floor is absorbed by the attack
            // that follows it, so a looping shape dips to its drawn zero
            if (leaving == .attack) r.from = 0;
            if (r.stage == .idle) {
                r.val = 0;
                r.from = 0;
                return;
            }
        }
        const len = self.stageLen(e, r.stage);
        const k: f32 = if (len <= 0) 1.0 else @floatCast(r.t / len);
        r.val = switch (r.stage) {
            .delay => r.from,
            .attack => r.from + (1.0 - r.from) * bend(k, e.curve),
            .hold => 1,
            .decay => 1.0 + (sus - 1.0) * bend(k, e.curve),
            .sustain => sus,
            .release => r.from * (1.0 - bend(k, e.curve)),
            .idle => 0,
        };
    }

    /// The MORPH table's read position on THIS note, 0..1 — the table
    /// modulating something else while it plays.
    fn posOf(inst: *const Inst, p: *const Patch) f32 {
        const r = &inst.runs[@intFromEnum(Table.morph)];
        if (!r.armed) return 0;
        const c = p.clockAt(.morph);
        if (c.len <= 1) return 0;
        return @as(f32, @floatFromInt(@min(r.pos, c.len - 1))) /
            @as(f32, @floatFromInt(c.len - 1));
    }

    /// What a source reads, right now, for one instance, in −1..+1.
    fn srcValue(self: *const Slot, inst: *const Inst, p: *const Patch, s: ModSource) f32 {
        return switch (s) {
            // the four LFOs are the enum's first four, deliberately
            .lfo_a, .lfo_b, .lfo_c, .lfo_d => self.lfo[@intFromEnum(s)].out,
            .env_a, .env_b, .env_c, .env_d => inst.menv[s.envIndex().?].val,
            .morph_pos => posOf(inst, p),
            .note => std.math.clamp(
                @as(f32, @floatFromInt(@as(i32, inst.note) - 61)) / 48.0,
                -1.0,
                1.0,
            ),
            .velocity => @as(f32, @floatFromInt(inst.vel)) /
                @as(f32, @floatFromInt(VEL_MAX)),
            .rand_per_note => inst.note_rand,
            .chan_fx => self.macroT(self.macro_sel) orelse 0,
        };
    }

    /// A macro slot's value as 0..1, or null when nothing has ever been
    /// sent to it. The difference matters: an unsent macro is not a
    /// zero, it is an ABSENCE — a binding whose range starts at −800
    /// must not offset by −800 on a file that types no `Zxx`.
    fn macroT(self: *const Slot, i: usize) ?f32 {
        if (i >= MACROS or !self.macro_set[i]) return null;
        return @as(f32, @floatFromInt(self.macro_val[i])) /
            @as(f32, @floatFromInt(MACRO_MAX));
    }

    /// The curve, applied to the source before the amount scales it.
    /// `bipolar` RE-CENTRES a unipolar source and leaves a bipolar one
    /// alone, so the word means one thing wherever it is dialed.
    fn curved(v: f32, c: RouteCurve, unipolar: bool) f32 {
        return switch (c) {
            .lin => v,
            .exp => if (v < 0) -(v * v) else v * v,
            .log => if (v < 0) -@sqrt(-v) else @sqrt(v),
            .bipolar => if (unipolar) v * 2.0 - 1.0 else v,
        };
    }

    fn addDest(m: *Mods, d: ModDest, v: f32) void {
        switch (d) {
            .none => {},
            .cutoff => m.cutoff += v,
            .resonance => m.res += v,
            .drive => m.drive += v,
            .morph => m.morph += v,
            .pitch => m.cents += v,
            .amp => m.amp += v,
        }
    }

    /// THE MATRIX, resolved for ONE instance: every live route's
    /// contribution summed into that instance's own offsets. Never
    /// written back into a held value (§4.3 rule 4).
    ///
    /// XIV.f: the two dialect BINDINGS land in the very same sum, so
    /// the layering law needs no exception — a macro (and velocity) is
    /// an OFFSET on whatever the table produced. The default velocity
    /// binding contributes EXACTLY ZERO at full velocity (`Bind.value`
    /// at t = 1 is exactly `max`), which is the byte-identity pin for
    /// every file with no vol column; an unsent macro is an ABSENCE
    /// and contributes nothing at all.
    fn resolveInst(self: *const Slot, inst: *const Inst, p: *const Patch) Mods {
        var m = Mods{};
        for (p.routes) |rt| {
            if (!rt.live()) continue;
            const v = curved(self.srcValue(inst, p, rt.src), rt.curve, rt.src.unipolar()) *
                @as(f32, @floatFromInt(rt.amount));
            addDest(&m, rt.dst, v);
        }
        if (p.vel.live()) {
            const vt = @as(f32, @floatFromInt(inst.vel)) /
                @as(f32, @floatFromInt(VEL_MAX));
            addDest(&m, p.vel.dest, p.vel.value(vt));
        }
        for (&p.macros, 0..) |*b, i| {
            if (!b.live()) continue;
            const sent = self.macroT(i) orelse continue; // never sent = absent
            addDest(&m, b.dest, b.value(sent));
        }
        return m;
    }

    /// Is anything CONTINUOUS alive on this patch, seen from one
    /// instance (or from silence — `inst` null asks for the slot's
    /// own patch with no note, which is how a FREE LFO keeps walking
    /// between notes, dust's own behaviour)?
    fn patchModLive(self: *const Slot, inst: ?*const Inst, p: *const Patch) bool {
        _ = self;
        if (inst) |i| {
            if (p.amp_src.envIndex()) |ai| {
                const e = &i.menv[ai];
                // the envelope IS the gain: motion in any stage but
                // idle/sustain — and parked on sustain it is a constant,
                // so it stops asking for the clock (dust's refinement)
                if (e.stage != .idle and e.stage != .sustain) return true;
            }
        }
        for (p.routes) |rt| {
            if (!rt.live()) continue;
            switch (rt.src) {
                .lfo_a, .lfo_b, .lfo_c, .lfo_d => {
                    if (p.lfos[@intFromEnum(rt.src)].on()) return true;
                },
                .env_a, .env_b, .env_c, .env_d => {
                    if (inst) |i| {
                        const e = &i.menv[rt.src.envIndex().?];
                        if (e.stage != .idle and e.stage != .sustain) return true;
                    }
                },
                .morph_pos => {
                    // moves with the table: 1 kHz resolution of a
                    // position the scan updates sample-accurately
                    if (inst) |i| {
                        if (i.runs[@intFromEnum(Table.morph)].armed and
                            p.morph_clock.on()) return true;
                    }
                },
                // note / velocity / random move only when a note does,
                // and a note-on resolves the matrix on its own edge
                else => {},
            }
        }
        return false;
    }

    /// Does the control clock need to run at all? Re-derived at every
    /// render call from the LIVE bank (A18): a route typed under a
    /// held note starts moving on the spot, and a patch with nothing
    /// dialed schedules nothing — the letter-c road, byte for byte.
    /// XIV.f: a running pattern slide is the dialect's one command
    /// that costs a clock (dust's own gating, one bank over).
    fn modsLive(self: *const Slot) bool {
        if (self.fx_kind != .none) return true;
        // silence keeps a FREE lfo breathing when routes are dialed
        if (self.patch()) |p| {
            if (self.patchModLive(null, p)) return true;
        }
        for (&self.pool) |*i| {
            if (!i.live()) continue;
            const p = self.instPatch(i) orelse continue;
            if (self.patchModLive(i, p)) return true;
        }
        return false;
    }

    /// XIV.f — THE PATTERN'S SLIDE, one control period on (dust's
    /// `fxTick`, instance-shaped). The rate is dialed in CENTS PER
    /// TICK (a tracker's own arithmetic, so it follows `Axx`/`Txx`
    /// without being told) and spent CONTINUOUSLY on the grid; it
    /// drives the newest live instance — the column's foreground note
    /// — and the span head's `updateInc` reads the result.
    fn fxTick(self: *Slot, period: f64) void {
        if (self.fx_kind == .none) return;
        const inst = self.newestLiveMut() orelse return;
        const tick = @max(self.clock.tick_samples, 1.0);
        const d = @as(f64, self.fx_rate) * period / tick;
        switch (self.fx_kind) {
            .none => unreachable,
            .down => inst.fx_cents -= d,
            .up => inst.fx_cents += d,
            .glide => {
                if (inst.fx_cents < self.fx_target) {
                    inst.fx_cents = @min(inst.fx_cents + d, self.fx_target);
                } else {
                    inst.fx_cents = @max(inst.fx_cents - d, self.fx_target);
                }
                // ARRIVED: the glide stops asking for the clock, and
                // the pitch stays exactly where it was aimed.
                if (inst.fx_cents == self.fx_target) self.fx_kind = .none;
            },
        }
        inst.fx_cents = std.math.clamp(
            inst.fx_cents,
            -@as(f64, FX_CENTS_MAX),
            @as(f64, FX_CENTS_MAX),
        );
    }

    /// One control tick: the pattern's slide, the slot's LFOs by the
    /// CURRENT patch, then every live instance's envelopes + resolve
    /// by ITS OWN patch.
    fn ctrlTick(self: *Slot) void {
        const period = self.ctrlSamples();
        self.fxTick(period);
        if (self.patch()) |p| {
            for (0..LFOS) |i| self.lfoTick(p, i, period);
        }
        for (&self.pool) |*inst| {
            if (!inst.live()) continue;
            const p = self.instPatch(inst) orelse continue;
            for (0..MOD_ENVS) |i| self.menvTick(inst, p, i, period);
            inst.mods = self.resolveInst(inst, p);
        }
    }

    /// §9's held gate, the closing half: the note let go, the OWNING
    /// envelope reached idle — run the carrier out (CALC R=0, ~6 ms at
    /// zero gain: inaudible, DUST's calc arithmetic). Checked at every
    /// per-instance span head, so it runs whether or not the clock is.
    fn ampEnvLifecycle(inst: *Inst, p: *const Patch) void {
        if (inst.gate or inst.env.stage == .release or inst.env.stage == .idle) return;
        const ai = p.amp_src.envIndex() orelse return;
        if (inst.menv[ai].stage == .idle) {
            inst.env.stage = .release;
            inst.env.wait = 0;
        }
    }

    /// The ×envelope factor of the gain — 1.0 exactly under the nibble
    /// machine (the identity that keeps every pre-d file byte-still).
    fn ampEnvVal(inst: *const Inst, p: *const Patch) f32 {
        const ai = p.amp_src.envIndex() orelse return 1.0;
        return std.math.clamp(inst.menv[ai].val, 0.0, 1.0);
    }

    // ---- what the RESOLUTION panel reads (XIV.d, §4: NEWEST note) --

    fn setRes(self: *Slot, rr: ResRow, v: ResView, from: u8) void {
        const i = @intFromEnum(rr);
        self.res_pub[i].store(packRes(v), .monotonic);
        self.res_from[i].store(from, .monotonic);
    }

    fn clamp16(v: i32) i16 {
        return @intCast(std.math.clamp(v, -32768, 32767));
    }

    /// §4.3 made visible, one bank over: the three layers and what
    /// came out, for the NEWEST live instance, written once per render
    /// call. The morph row speaks PERCENT (a position is a quantity).
    fn publishRes(self: *Slot) void {
        const inst = self.newestLive() orelse {
            for (0..N_RES) |i| {
                self.res_pub[i].store(0, .monotonic);
                self.res_from[i].store(0, .monotonic);
            }
            self.res_live.store(false, .monotonic);
            return;
        };
        const p = self.instPatch(inst) orelse return;
        const armed = inst.runs[@intFromEnum(Table.filter)].armed;
        const held_cut: i32 = if (armed) inst.h_cut else @min(p.filter.cutoff, FILTER_CUTOFF_MAX);
        const held_res: i32 = if (armed) inst.h_res else p.filter.resonance;
        self.setRes(.cutoff, .{
            .base = clamp16(@min(p.filter.cutoff, FILTER_CUTOFF_MAX)),
            .held = clamp16(held_cut),
            .mod = clamp16(modI(inst.mods.cutoff)),
            .final = clamp16(std.math.clamp(held_cut + modI(inst.mods.cutoff), 0, @as(i32, FILTER_CUTOFF_MAX))),
        }, inst.h_from[@intFromEnum(ResRow.cutoff)]);
        self.setRes(.res, .{
            .base = p.filter.resonance,
            .held = clamp16(held_res),
            .mod = clamp16(modI(inst.mods.res)),
            .final = clamp16(std.math.clamp(held_res + modI(inst.mods.res), 0, @as(i32, FILTER_RES_MAX))),
        }, inst.h_from[@intFromEnum(ResRow.res)]);
        // drive has no table: held IS base, the layers are the patch's
        // number and what the routes make of it (the accent, visible)
        self.setRes(.drive, .{
            .base = p.filter.drive,
            .held = p.filter.drive,
            .mod = clamp16(modI(inst.mods.drive)),
            .final = clamp16(std.math.clamp(@as(i32, p.filter.drive) + modI(inst.mods.drive), 0, @as(i32, DRIVE_MAX))),
        }, 0);
        // the morph row, in the knob's own PERCENT
        const held_m = morphOf(inst, p);
        const fin_m = std.math.clamp(held_m + inst.mods.morph / 100.0, 0.0, 1.0);
        self.setRes(.morph, .{
            .base = clamp16(@intFromFloat(@round(std.math.clamp(p.morph, 0.0, 1.0) * 100.0))),
            .held = clamp16(@intFromFloat(@round(held_m * 100.0))),
            .mod = clamp16(modI(inst.mods.morph)),
            .final = clamp16(@intFromFloat(@round(fin_m * 100.0))),
        }, inst.h_from[@intFromEnum(ResRow.morph)]);
        // the pitch row is the OFFSET the resolver produced (cents):
        // base 0 is the played note itself
        self.setRes(.pitch, .{
            .base = 0,
            .held = clamp16(@intFromFloat(@round(inst.h_cents))),
            .mod = clamp16(modI(inst.mods.cents)),
            .final = clamp16(@as(i32, @intFromFloat(@round(inst.h_cents))) + modI(inst.mods.cents)),
        }, inst.h_from[@intFromEnum(ResRow.pitch)]);
        // LEVEL: final is the value AFTER the envelope's multiply —
        // the one place you watch §9's VCA working in level units
        const amp_fin: i32 = std.math.clamp(@as(i32, @min(p.amp, AMP_MAX)) + modI(inst.mods.amp), 0, @as(i32, AMP_MAX));
        self.setRes(.amp, .{
            .base = p.amp,
            .held = p.amp,
            .mod = clamp16(modI(inst.mods.amp)),
            .final = clamp16(@intFromFloat(@round(
                @as(f32, @floatFromInt(amp_fin)) * ampEnvVal(inst, p),
            ))),
        }, 0);
        self.res_live.store(true, .monotonic);
    }

    /// One published row, for the UI thread.
    pub fn resRow(self: *const Slot, rr: ResRow) ResView {
        const i = @intFromEnum(rr);
        var v = unpackRes(self.res_pub[i].load(.monotonic));
        v.from = self.res_from[i].load(.monotonic);
        return v;
    }

    pub fn resLive(self: *const Slot) bool {
        return self.res_live.load(.monotonic);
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
    ///
    /// XIV.d (§9): while a MOD ENVELOPE owns the amp, the nibbles are
    /// forced to CALC — attack 0 (a 2 ms de-click rise), sustain F,
    /// release 0 — so the machine is a pure LIFECYCLE carrier that
    /// contributes ×1 or ×0 and nothing else (DUST's `CALC_ADSR`, one
    /// engine over); the envelope's value rides the amp ramp instead,
    /// and the nibble row dims on the face because it cannot apply.
    fn envAdvance(self: *Slot, i: *Inst, p: *const Patch) f32 {
        var e = &i.env;
        if (e.stage == .idle) return 0;
        const calc = p.amp_src != .adsr;
        const nib_a: u4 = if (calc) 0 else p.nibA();
        const nib_d: u4 = if (calc) 0 else p.nibD();
        const sus: u8 = if (calc) 255 else @as(u8, p.nibS()) * 17;
        const nib_r: u4 = if (calc) 0 else p.nibR();
        e.wait -= 1.0;
        while (e.wait <= 0) {
            switch (e.stage) {
                .idle => break,
                .attack => {
                    if (e.level == 255) {
                        e.stage = .decay;
                        e.wait += self.stepSamplesEnv(nib_d) * @as(f64, @floatFromInt(ladderDiv(e.level)));
                    } else {
                        e.level += 1;
                        e.wait += self.stepSamplesEnv(nib_a);
                    }
                },
                .decay => {
                    if (e.level <= sus) {
                        e.stage = .sustain;
                        break;
                    }
                    e.level -= 1;
                    e.wait += self.stepSamplesEnv(nib_d) * @as(f64, @floatFromInt(ladderDiv(e.level)));
                },
                .sustain => break, // holds until noteOff; costs nothing
                .release => {
                    if (e.level == 0) {
                        e.stage = .idle;
                        break;
                    }
                    e.level -= 1;
                    const nib: u4 = if (e.fast) 0 else nib_r;
                    e.wait += self.stepSamplesEnv(nib) * @as(f64, @floatFromInt(ladderDiv(e.level)));
                },
            }
        }
        if (e.stage == .sustain) {
            // a live sustain EDIT can only lower it, the chip's own way
            if (e.level > sus) {
                e.stage = .decay;
                e.wait = self.stepSamplesEnv(nib_d) * @as(f64, @floatFromInt(ladderDiv(e.level)));
            }
        }
        return @as(f32, @floatFromInt(e.level)) / 255.0;
    }

    // ---- the oscillator ------------------------------------------

    /// Render `l.len` samples onto a STEREO PAIR of planar lanes,
    /// ADDING into both (XIV.e — the slot is a stereo source: a mono
    /// instance lands identically on both lanes, a spread one differs;
    /// the rack's strip runs on the pair from here out, B11's promise).
    ///
    /// XIV.d: the span is sliced at CONTROL-GRID edges (1 kHz, the
    /// accumulator persistent so the grid is absolute and a render is
    /// split-invariant) — but ONLY while `modsLive` says something
    /// continuous is dialed. A patch with no route and the nibble amp
    /// takes the single-span road below, which is the letter-c render
    /// byte for byte (A18: nothing dialed schedules nothing).
    pub fn render(self: *Slot, l: []f32, r: []f32) void {
        std.debug.assert(l.len == r.len);
        // XIV.g — the trace's clock: the slot's own rendered-sample
        // count. Events fire at span heads and tick boundaries, before
        // the span that hears them renders — so a stamp taken there IS
        // the sample the event lands on. Advanced first thing, so every
        // road out of this call (early or not) keeps the clock honest.
        if (self.trace_fn != null) self.trace_pos += l.len;
        if (self.bank == null) return;
        // THE LIVE-BANK PROMISE at the matrix (A18's other half): a
        // route typed or re-aimed under a held note is picked up at
        // the very next span head — and a route from a CONSTANT
        // source (an envelope parked on sustain, the note, the
        // velocity, the per-note draw) lands as a standing offset
        // without ever asking for the control clock. Zero routes
        // resolve to zero offsets, which consume as `held + 0`.
        for (&self.pool) |*inst| {
            if (!inst.live()) continue;
            const p = self.instPatch(inst) orelse continue;
            inst.mods = self.resolveInst(inst, p);
        }
        if (!self.modsLive()) {
            self.ctrl_acc = 0; // idle: due the instant something arms
            self.renderSpan(l, r);
        } else {
            var off: usize = 0;
            while (off < l.len) {
                if (self.ctrl_acc <= 0) {
                    self.ctrlTick();
                    self.ctrl_acc += self.ctrlSamples();
                }
                const n: usize = @min(
                    l.len - off,
                    @as(usize, @intFromFloat(@ceil(@max(self.ctrl_acc, 1.0)))),
                );
                self.renderSpan(l[off..][0..n], r[off..][0..n]);
                self.ctrl_acc -= @as(f64, @floatFromInt(n));
                off += n;
            }
        }
        self.publishRes();
    }

    /// One sub-span (the whole span while the matrix is idle). The
    /// scanners advance INSIDE the sample loop on their own
    /// accumulators, so a table step lands on its exact sample — the
    /// XIII.b promise, with no span sub-slicing needed. The one-sample
    /// step floor bounds the catch-up while; a table cannot spin the
    /// audio thread.
    ///
    /// XIV.e: TWO ROADS inside the sample body. A one-voice instance
    /// runs the letters a..d ops verbatim and lands the SAME value on
    /// both lanes (dual-mono, the byte-identity pin); a spread one
    /// walks its voices — each panned by the balance law, the sum
    /// through the instance's stereo SVF pair — and lands a pair.
    fn renderSpan(self: *Slot, l_out: []f32, r_out: []f32) void {
        const bank = self.bank orelse return;
        var live: u8 = 0;
        var lv_sum: u32 = 0;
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
            lv_sum += inst.n_voices;
            // SPAN HEAD: a table that gained its first row under a held
            // note arms on the spot; the knob, the alias switch and any
            // step edit are re-read — the live-bank promise. With the
            // matrix live these heads land on the control grid, which
            // is exactly where the offsets are consumed.
            inline for (0..TABLES) |ti| {
                const tb: Table = @enumFromInt(ti);
                if (!inst.runs[ti].armed and p.clockAt(tb).on())
                    self.armTable(inst, p, tb);
            }
            ampEnvLifecycle(inst, p);
            self.updateInc(inst, p);
            self.refreshSpread(inst, p);
            self.refreshRead(inst, p);
            self.refreshFilter(inst, p);
            const fl0 = set.frame_len;
            const flf = @as(f64, @floatFromInt(fl0));
            // the patch's LEVEL, ramped over ~1 ms (XIII.e+'s law): a
            // knob that jumps is a click. XIV.d folds the amp routes
            // AND §9's envelope factor into the same target — the ramp
            // is what keeps a 1 kHz-updated gain click-free, and both
            // factors are exact identities on a patch that dialed
            // neither (`+0.0` and `×1.0`, the byte-identity pin).
            const amp_tgt = std.math.clamp(
                @as(f32, @floatFromInt(@min(p.amp, AMP_MAX))) + inst.mods.amp,
                0.0,
                64.0,
            ) / AMP_MAX * ampEnvVal(inst, p);
            const amp_d: f32 = 1000.0 / @as(f32, @floatCast(self.sample_rate));
            for (l_out, r_out) |*ol, *orr| {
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
                    // the ramp: one add, one multiply per voice — exact
                    // at landing. The whole chord glides as ONE (the
                    // cents are the instance's; the intervals ride).
                    inst.h_cents += inst.gl_d;
                    for (inst.v[0..inst.n_voices]) |*vc| vc.inc *= inst.gl_ratio;
                    inst.gl_left -= 1.0;
                    if (inst.gl_left <= 0) {
                        inst.h_cents = inst.gl_to;
                        inst.gl_on = false;
                        dirty = true; // snap: recompute inc exactly
                    } else {
                        // a glide can cross a mip boundary mid-flight —
                        // any voice's, each rides its own level
                        for (inst.v[0..inst.n_voices]) |*vc| {
                            const lv = mipLevel(set, vc.inc, p.alias);
                            if (lv != vc.level) {
                                dirty = true;
                                break;
                            }
                        }
                    }
                }
                if (dirty) {
                    self.updateInc(inst, p);
                    self.refreshRead(inst, p);
                }
                if (fdirty) {
                    self.refreshFilter(inst, p);
                    fdirty = false;
                }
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
                if (inst.n_voices <= 1) {
                    // THE MONO ROAD — the letters a..d ops, verbatim
                    // (voice 0 never waits: its strum delay is 0 by
                    // construction), landing dual-mono at unity.
                    const vc = &inst.v[0];
                    var smp = readVoice(inst, vc);
                    if (inst.f_on) smp = svf(inst, smp * inst.f_drv);
                    const o = smp * g * a;
                    ol.* += o;
                    orr.* += o;
                    vc.phase += vc.inc;
                    if (vc.phase >= flf) vc.phase -= flf;
                    if (vc.phase >= flf or vc.phase < 0) vc.phase = 0; // rail: absurd inc
                } else {
                    // THE SPREAD ROAD — every sounding voice panned by
                    // the balance law into the pair, the pair through
                    // the instance's own stereo SVF, 1/sqrt(n) keeping
                    // VOICES a timbre knob instead of a loudness one.
                    var sl: f32 = 0;
                    var sr: f32 = 0;
                    for (inst.v[0..inst.n_voices]) |*vc| {
                        if (vc.delay > 0) {
                            vc.delay -= 1.0; // the strum: not yet
                            continue;
                        }
                        const smp = readVoice(inst, vc);
                        sl += smp * vc.gl;
                        sr += smp * vc.gr;
                        vc.phase += vc.inc;
                        if (vc.phase >= flf) vc.phase -= flf;
                        if (vc.phase >= flf or vc.phase < 0) vc.phase = 0;
                    }
                    if (inst.f_on) {
                        sl = svfState(inst, sl * inst.f_drv, &inst.f_ic1, &inst.f_ic2);
                        sr = svfState(inst, sr * inst.f_drv, &inst.f_ic1r, &inst.f_ic2r);
                    }
                    const ga = g * a * inst.vnorm;
                    ol.* += sl * ga;
                    orr.* += sr * ga;
                }
            }
        }
        self.live_pub.store(live, .monotonic);
        self.voices_pub.store(@intCast(@min(lv_sum, 255)), .monotonic);
    }

    /// One voice's oscillator read: phase through THIS voice's mip,
    /// linear inside the frame, the morph's crossfade between the two
    /// cached frames — the letters a..b arithmetic, per voice.
    inline fn readVoice(inst: *const Inst, vc: *const Voice) f32 {
        const ps = vc.phase * vc.scale; // exact ×1.0 at level 0
        const ia: u32 = @intFromFloat(ps);
        const ib: u32 = if (ia + 1 >= vc.flen) 0 else ia + 1;
        const pf: f32 = @floatCast(ps - @as(f64, @floatFromInt(ia)));
        const s0 = vc.lo[ia] + (vc.lo[ib] - vc.lo[ia]) * pf;
        const s1 = vc.hi[ia] + (vc.hi[ib] - vc.hi[ia]) * pf;
        return s0 + (s1 - s0) * inst.r_ff;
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

/// Test shim over the stereo pair (XIV.e): render both lanes, assert
/// on L — every pre-e pin is a one-voice patch, which lands DUAL-MONO
/// (the L lane IS the letters a..d mono lane, to the bit; the R-lane
/// equality has its own pin below). Chunking is legal: renders are
/// split-invariant by design (B16), and one pin proves it.
fn renderMono(slot: *Slot, buf: []f32) void {
    var r: [4096]f32 = undefined;
    var off: usize = 0;
    while (off < buf.len) {
        const n = @min(buf.len - off, r.len);
        @memset(r[0..n], 0);
        slot.render(buf[off..][0..n], r[0..n]);
        off += n;
    }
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
    renderMono(&bed.slot, &buf);
    var peak: f32 = 0;
    for (buf) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.05); // sounds (2 ms attack is done inside 512 samples)
    bed.slot.noteOff();
    // R=6 is ~204 ms of ladder; render 300 ms and demand silence + idle
    var left: usize = 44100 * 3 / 10;
    while (left > 0) {
        var chunk: [256]f32 = @splat(0);
        const n = @min(left, chunk.len);
        renderMono(&bed.slot, chunk[0..n]);
        left -= n;
    }
    try t.expect(!bed.slot.anyLive());
    var tail: [64]f32 = @splat(0);
    renderMono(&bed.slot, &tail);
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
    renderMono(&bed.slot, &buf);
    try t.expectEqual(@as(u8, 255), bed.slot.pool[0].env.level);
    try t.expectEqual(EnvStage.sustain, bed.slot.pool[0].env.stage);
}

test "dusk: a release tail SINGS UNDER the next note (two live instances)" {
    const flat: [8]f32 = @splat(1.0);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 8));
    bed.slot.noteOn(70, 0);
    var buf: [256]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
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
    renderMono(&bed.slot, &buf);
    bed.slot.cutAll();
    // the fast release is nibble 0: ~18 ms of ladder, give it 30 ms
    var left: usize = 44100 * 3 / 100;
    while (left > 0) {
        var chunk: [256]f32 = @splat(0);
        const n = @min(left, chunk.len);
        renderMono(&bed.slot, chunk[0..n]);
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
        renderMono(&bed.slot, &buf);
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
    renderMono(&bed.slot, &warm);
    var buf: [32]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    for (buf) |v| try t.expectApproxEqAbs(@as(f32, 0.0), v, 1e-5);
    bed.bank[0].morph = 1.0; // live knob: the same note now reads frame 1
    var buf2: [32]f32 = @splat(0);
    renderMono(&bed.slot, &buf2);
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
    renderMono(&bed.slot, &buf);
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
    renderMono(&bed.slot, &buf);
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
    renderMono(&bed.slot, &warm);
    var buf: [64]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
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
    renderMono(&bed.slot, &warm);
    bed.bank[0].morph = 1.0; // nudged mid-note, no table anywhere
    var buf: [32]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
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
    renderMono(&bed.slot, &buf);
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
    renderMono(&bed.slot, &warm);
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
    const inc_up = bed.slot.pool[0].v[0].inc;
    bed.slot.silence();
    p.pitch_steps[0] = .{ .mode = .rel_semitone, .value = 0 };
    bed.slot.noteOn(70, 0);
    const inc_base = bed.slot.pool[0].v[0].inc;
    try t.expectApproxEqAbs(inc_base * 2.0, inc_up, 1e-9);
    // abs_note: play 82 instead of 70 — the same doubling
    bed.slot.silence();
    p.pitch_steps[0] = .{ .mode = .abs_note, .value = 82 };
    bed.slot.noteOn(70, 0);
    try t.expectApproxEqAbs(inc_base * 2.0, bed.slot.pool[0].v[0].inc, 1e-9);
    // detune_cents: +1200 is the octave spelled fine
    bed.slot.silence();
    p.pitch_steps[0] = .{ .mode = .detune_cents, .value = 1200 };
    bed.slot.noteOn(70, 0);
    try t.expectApproxEqAbs(inc_base * 2.0, bed.slot.pool[0].v[0].inc, 1e-9);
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
    renderMono(&bed.slot, &half);
    try t.expect(inst.v[0].inc > inc0 * 1.1 and inst.v[0].inc < inc0 * 1.9);
    // past the step: landed on exactly +1200 cents
    var rest: [400]f32 = @splat(0);
    renderMono(&bed.slot, &rest);
    try t.expectApproxEqAbs(@as(f64, 1200.0), inst.h_cents, 1e-9);
    try t.expectApproxEqAbs(inc0 * 2.0, inst.v[0].inc, 1e-9);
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
    renderMono(&a.slot, &buf_a);

    var b = TestBed{};
    b.wire(testSet(&data, 64));
    // cutoff and resonance dialed hard — but no output selected, so
    // the filter must stand aside entirely (B13's law)
    b.bank[0].filter.cutoff = 100;
    b.bank[0].filter.resonance = 255;
    b.slot.noteOn(70, 0);
    var buf_b: [512]f32 = @splat(0);
    renderMono(&b.slot, &buf_b);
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
    renderMono(&bed.slot, &warm);
    var dry: [2048]f32 = @splat(0);
    renderMono(&bed.slot, &dry);
    bed.slot.silence();
    bed.bank[0].filter = .{ .cutoff = 1155, .lp = true };
    bed.slot.noteOn(70, 0);
    var warm2: [512]f32 = @splat(0);
    renderMono(&bed.slot, &warm2);
    var wet: [2048]f32 = @splat(0);
    renderMono(&bed.slot, &wet);
    try t.expect(rmsOf(&wet) < rmsOf(&dry) * 0.1);

    // HP at ~10 kHz (register 1842): the 440 Hz line all but vanishes
    var bed2 = TestBed{};
    bed2.wire(testSet(&lo, 64));
    bed2.bank[0].adsr = 0x00F0;
    bed2.slot.noteOn(70, 0);
    var w3: [512]f32 = @splat(0);
    renderMono(&bed2.slot, &w3);
    var dry2: [2048]f32 = @splat(0);
    renderMono(&bed2.slot, &dry2);
    bed2.slot.silence();
    bed2.bank[0].filter = .{ .cutoff = 1842, .hp = true };
    bed2.slot.noteOn(70, 0);
    var w4: [512]f32 = @splat(0);
    renderMono(&bed2.slot, &w4);
    var wet2: [2048]f32 = @splat(0);
    renderMono(&bed2.slot, &wet2);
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
    renderMono(&bed.slot, &warm); // let the resonance build up
    var soft: [4096]f32 = @splat(0);
    renderMono(&bed.slot, &soft);
    bed.slot.silence();
    bed.bank[0].filter.resonance = 0xB4;
    bed.slot.noteOn(70, 0);
    var warm2: [8192]f32 = @splat(0);
    renderMono(&bed.slot, &warm2);
    var loud: [4096]f32 = @splat(0);
    renderMono(&bed.slot, &loud);
    const ratio = rmsOf(&loud) / rmsOf(&soft);
    try t.expect(ratio > 8.0 and ratio < 24.0);
    // ... and the note still ENDS in exact silence: the envelope's zero
    // is the note's zero, whatever the resonance was doing
    bed.slot.cutAll();
    var left: usize = 44100 / 10;
    while (left > 0) {
        var chunk: [256]f32 = @splat(0);
        const n = @min(left, chunk.len);
        renderMono(&bed.slot, chunk[0..n]);
        left -= n;
    }
    try t.expect(!bed.slot.anyLive());
    var tail: [64]f32 = @splat(0);
    renderMono(&bed.slot, &tail);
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
    renderMono(&bed.slot, &warm); // let the whistle build
    var a: [8192]f32 = @splat(0);
    renderMono(&bed.slot, &a);
    var b: [8192]f32 = @splat(0);
    renderMono(&bed.slot, &b);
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
    renderMono(&bed.slot, &w2);
    var c: [8192]f32 = @splat(0);
    renderMono(&bed.slot, &c);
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
    renderMono(&bed.slot, &warm);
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
    renderMono(&bed.slot, &warm);
    var open: [1024]f32 = @splat(0);
    renderMono(&bed.slot, &open);
    // the knob turned mid-note: the sounding note darkens (no table
    // armed, the base is read at the span head - the morph knob's law)
    bed.bank[0].filter.cutoff = 700;
    var w2: [512]f32 = @splat(0);
    renderMono(&bed.slot, &w2);
    var dark: [1024]f32 = @splat(0);
    renderMono(&bed.slot, &dark);
    try t.expect(rmsOf(&dark) < rmsOf(&open) * 0.7);
    // ... and switching the last output off BYPASSES and zeroes state
    bed.bank[0].filter.lp = false;
    var w3: [64]f32 = @splat(0);
    renderMono(&bed.slot, &w3);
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
    renderMono(&bed.slot, &warm);
    var unity: [2048]f32 = @splat(0);
    renderMono(&bed.slot, &unity);
    bed.slot.silence();
    bed.bank[0].filter.drive = 16;
    bed.slot.noteOn(70, 0);
    var w2: [512]f32 = @splat(0);
    renderMono(&bed.slot, &w2);
    var quiet: [2048]f32 = @splat(0);
    renderMono(&bed.slot, &quiet);
    const ratio = rmsOf(&unity) / rmsOf(&quiet);
    try t.expect(ratio > 3.5 and ratio < 4.5);
    // ... and drive 0 starves an ENGAGED filter to exact silence
    bed.slot.silence();
    bed.bank[0].filter.drive = 0;
    bed.slot.noteOn(70, 0);
    var mute: [512]f32 = @splat(0);
    renderMono(&bed.slot, &mute);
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
    renderMono(&bed.slot, &buf);
    try t.expectEqual(@as(u8, 1), bed.slot.pool[0].v[0].level);
    var peak: f32 = 0;
    for (buf) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.1); // the deeper level is audible material
    bed.bank[0].alias = .raw; // the live switch pins the raw read
    var buf2: [64]f32 = @splat(0);
    renderMono(&bed.slot, &buf2);
    try t.expectEqual(@as(u8, 0), bed.slot.pool[0].v[0].level);
}

// ------------------------------------------------ XIV.d: the mod matrix

test "dusk mod: an LFO on morph oscillates around the centre - held untouched" {
    // two frames, DC 0 and DC 1: the morph IS the output level, so the
    // LFO's motion is readable straight off the buffer
    var data: [128]f32 = undefined;
    for (data[0..64]) |*v| v.* = 0.0;
    for (data[64..128]) |*v| v.* = 1.0;
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.bank[0].adsr = 0x00F0;
    bed.bank[0].morph = 0.5;
    bed.bank[0].lfos[0] = .{ .shape = .sine, .rate = 20.0, .retrig = .on_note };
    bed.bank[0].routes[0] = .{ .src = .lfo_a, .dst = .morph, .amount = 40 };
    bed.slot.noteOn(70, 0);
    var buf: [44100]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    // THE LAYERING LAW rule 4: a second of modulation never wrote back
    try t.expectApproxEqAbs(@as(f32, 0.5), bed.slot.pool[0].h_morph, 1e-6);
    // ... and the offset is real: the read swings both sides of centre
    var lo: f32 = 10;
    var hi: f32 = -10;
    for (buf[6000..]) |v| {
        lo = @min(lo, v);
        hi = @max(hi, v);
    }
    try t.expect(hi > 0.75); // morph pushed toward frame 1
    try t.expect(lo < 0.25); // ... and back toward frame 0
}

test "dusk mod: zero routes render the letter-c road byte for byte" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{ 1, 3, 5 });
    var a = TestBed{};
    a.wire(testSet(&data, 64));
    var b = TestBed{};
    b.wire(testSet(&data, 64));
    // b carries a POINTED but zero-amount route and a shaped LFO that
    // nothing reads: both are OFF by the live() law and must not move
    // one bit (A18 - and the reason the census can hold)
    b.bank[0].lfos[2] = .{ .shape = .tri, .rate = 3.0 };
    b.bank[0].routes[5] = .{ .src = .lfo_c, .dst = .cutoff, .amount = 0 };
    a.slot.noteOn(70, 0);
    b.slot.noteOn(70, 0);
    var out_a: [4096]f32 = @splat(0);
    var out_b: [4096]f32 = @splat(0);
    renderMono(&a.slot, &out_a);
    renderMono(&b.slot, &out_b);
    try t.expectEqualSlices(f32, &out_a, &out_b);
}

test "dusk mod: the control grid is absolute - a render is split-invariant" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{ 1, 2, 3, 7 });
    var a = TestBed{};
    a.wire(testSet(&data, 64));
    var b = TestBed{};
    b.wire(testSet(&data, 64));
    for ([_]*TestBed{ &a, &b }) |bed| {
        bed.bank[0].filter = .{ .cutoff = 0x300, .resonance = 0xB0, .lp = true };
        bed.bank[0].lfos[0] = .{ .shape = .sine, .rate = 7.0 };
        bed.bank[0].mod_envs[1] = .{ .decay_ms = 120, .sustain = 10 };
        bed.bank[0].routes[0] = .{ .src = .lfo_a, .dst = .cutoff, .amount = 500 };
        bed.bank[0].routes[1] = .{ .src = .env_b, .dst = .pitch, .amount = 300 };
        bed.slot.noteOn(58, 0);
    }
    var out_a: [8192]f32 = @splat(0);
    var out_b: [8192]f32 = @splat(0);
    renderMono(&a.slot, &out_a);
    // b renders the same second in ragged chunks: the persistent
    // accumulator must land every control tick on the same sample
    var off: usize = 0;
    const cuts = [_]usize{ 1, 63, 100, 7, 450, 1024, 333, 2048 };
    var ci: usize = 0;
    while (off < out_b.len) {
        const n = @min(cuts[ci % cuts.len], out_b.len - off);
        renderMono(&b.slot, out_b[off..][0..n]);
        off += n;
        ci += 1;
    }
    try t.expectEqualSlices(f32, &out_a, &out_b);
}

test "dusk mod: an envelope on cutoff closes the filter - the acid squelch as a route" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.bank[0].adsr = 0x00F0;
    bed.bank[0].filter = .{ .cutoff = 0x180, .resonance = 0x80, .lp = true };
    bed.bank[0].mod_envs[0] = .{ .decay_ms = 150, .sustain = 0 };
    bed.bank[0].routes[0] = .{ .src = .env_a, .dst = .cutoff, .amount = 1500 };
    bed.slot.noteOn(58, 0);
    var early: [4410]f32 = @splat(0);
    renderMono(&bed.slot, &early); // the first 100 ms: envelope high, filter open
    // the offset is on the panel's own word too
    try t.expect(bed.slot.pool[0].mods.cutoff > 100.0);
    var mid: [8820]f32 = @splat(0);
    renderMono(&bed.slot, &mid); // 100..300 ms: the decay has closed it
    var late: [4410]f32 = @splat(0);
    renderMono(&bed.slot, &late);
    try t.expect(bed.slot.pool[0].mods.cutoff < 20.0);
    try t.expect(rmsOf(&late) < rmsOf(&early) * 0.8); // audibly darker
    // the held seat never moved: the base is still the patch's own
    try t.expectEqual(@as(u16, 0x180), bed.slot.pool[0].h_cut);
}

test "dusk mod: velocity into drive IS the 303 accent (m64's s96 ask)" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{ 1, 3 });
    var soft = TestBed{};
    soft.wire(testSet(&data, 64));
    var hard = TestBed{};
    hard.wire(testSet(&data, 64));
    for ([_]*TestBed{ &soft, &hard }) |bed| {
        bed.bank[0].adsr = 0x00F0;
        bed.bank[0].filter = .{ .cutoff = 0x400, .resonance = 0xC0, .drive = 32, .lp = true };
        bed.bank[0].routes[0] = .{ .src = .velocity, .dst = .drive, .amount = 200 };
    }
    soft.slot.noteOnVel(58, 0, 8);
    hard.slot.noteOnVel(58, 0, VEL_MAX);
    var out_s: [8192]f32 = @splat(0);
    var out_h: [8192]f32 = @splat(0);
    renderMono(&soft.slot, &out_s);
    renderMono(&hard.slot, &out_h);
    // the accented note drives the throat harder: the coefficients
    // say so directly, and the WAVEFORM changes (the squelch) — the
    // LEVEL half is deliberately not asserted, because THE BITE's
    // whole job is to bound it (B14)
    try t.expect(hard.slot.pool[0].f_drv > soft.slot.pool[0].f_drv * 2.0);
    var maxd: f32 = 0;
    for (out_h, out_s) |h, s| maxd = @max(maxd, @abs(h - s));
    try t.expect(maxd > 0.05);
}

test "dusk mod: a route on pitch is summed before the ONE conversion" {
    const flat: [64]f32 = @splat(0.25);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 64));
    bed.bank[0].adsr = 0x00F0;
    bed.slot.noteOn(70, 0);
    var warm: [128]f32 = @splat(0);
    renderMono(&bed.slot, &warm);
    const base_inc = bed.slot.pool[0].v[0].inc;
    // a virgin envelope is a CONSTANT 1.0 - so this route is +1200
    // cents flat: one octave, exactly double the increment
    bed.bank[0].routes[0] = .{ .src = .env_a, .dst = .pitch, .amount = 1200 };
    var buf: [256]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    try t.expectApproxEqAbs(base_inc * 2.0, bed.slot.pool[0].v[0].inc, base_inc * 0.001);
    // h_cents never absorbed it (the layering law)
    try t.expectApproxEqAbs(@as(f64, 0), bed.slot.pool[0].h_cents, 1e-9);
}

test "dusk mod: note as a source key-tracks (centred on C-5)" {
    const flat: [64]f32 = @splat(0.25);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 64));
    bed.bank[0].filter = .{ .cutoff = 0x400, .lp = true };
    bed.bank[0].routes[0] = .{ .src = .note, .dst = .cutoff, .amount = 800 };
    bed.slot.noteOn(37, 0); // two octaves under C-5
    var buf: [64]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    const low = bed.slot.pool[0].mods.cutoff;
    bed.slot.noteOn(85, 0); // two octaves over
    var buf2: [64]f32 = @splat(0);
    renderMono(&bed.slot, &buf2);
    var high: f32 = 0;
    for (&bed.slot.pool) |*i| {
        if (i.live() and i.note == 85) high = i.mods.cutoff;
    }
    try t.expectApproxEqAbs(@as(f32, -400.0), low, 1.0);
    try t.expectApproxEqAbs(@as(f32, 400.0), high, 1.0);
}

test "dusk mod: rand_per_note is seeded - deterministic, and fresh per instance" {
    const flat: [64]f32 = @splat(0.25);
    var a = TestBed{};
    a.wire(testSet(&flat, 64));
    var b = TestBed{};
    b.wire(testSet(&flat, 64));
    for ([_]*TestBed{ &a, &b }) |bed| {
        bed.bank[0].routes[0] = .{ .src = .rand_per_note, .dst = .morph, .amount = 50 };
        bed.slot.noteOn(70, 0);
    }
    var out_a: [512]f32 = @splat(0);
    var out_b: [512]f32 = @splat(0);
    renderMono(&a.slot, &out_a);
    renderMono(&b.slot, &out_b);
    try t.expectEqualSlices(f32, &out_a, &out_b); // same file, same render
    const first = a.slot.pool[0].note_rand;
    a.slot.noteOn(70, 0); // the SAME note again: its own draw
    var out_c: [64]f32 = @splat(0);
    renderMono(&a.slot, &out_c);
    var second: f32 = first;
    for (&a.slot.pool) |*i| {
        if (i.held()) second = i.note_rand;
    }
    try t.expect(first != second);
}

test "dusk mod: amp_src env - a virgin envelope is an organ, and the nibbles are dim" {
    const flat: [64]f32 = @splat(0.5);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 64));
    // the nibble row says 24 s of release; the envelope says NONE. If
    // the note dies fast, the row is provably dim (CALC carried it).
    bed.bank[0].adsr = 0x00FF;
    bed.bank[0].amp_src = .env_a;
    bed.slot.noteOn(70, 0);
    var buf: [4410]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    try t.expect(rmsOf(buf[2205..]) > 0.2); // held: the constant 1.0 organ
    bed.slot.noteOff();
    var left: usize = 4410; // 100 ms is plenty: env release 0 + ~6 ms carrier
    while (left > 0) {
        var chunk: [441]f32 = @splat(0);
        const n = @min(left, chunk.len);
        renderMono(&bed.slot, chunk[0..n]);
        left -= n;
    }
    try t.expect(!bed.slot.anyLive());
}

test "dusk mod: amp_src env holds the gate through the envelope's OWN release" {
    const flat: [64]f32 = @splat(0.5);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 64));
    bed.bank[0].amp_src = .env_b;
    bed.bank[0].mod_envs[1] = .{ .release_ms = 300, .sustain = 100 };
    bed.slot.noteOn(70, 0);
    var warm: [2205]f32 = @splat(0);
    renderMono(&bed.slot, &warm);
    bed.slot.noteOff();
    // 150 ms in: the tail is still singing on the envelope's release
    var mid: [6615]f32 = @splat(0);
    renderMono(&bed.slot, &mid);
    try t.expect(bed.slot.anyLive());
    try t.expect(rmsOf(mid[4410..]) > 0.05);
    // by 600 ms it has reached idle and the carrier ran out
    var left: usize = 44100 * 45 / 100;
    while (left > 0) {
        var chunk: [441]f32 = @splat(0);
        const n = @min(left, chunk.len);
        renderMono(&bed.slot, chunk[0..n]);
        left -= n;
    }
    try t.expect(!bed.slot.anyLive());
    var tail: [64]f32 = @splat(0);
    renderMono(&bed.slot, &tail);
    for (tail) |v| try t.expectEqual(@as(f32, 0), v);
}

test "dusk mod: ^^^ beats the envelope-owned tail" {
    const flat: [64]f32 = @splat(0.5);
    var bed = TestBed{};
    bed.wire(testSet(&flat, 64));
    bed.bank[0].amp_src = .env_a;
    bed.bank[0].mod_envs[0] = .{ .release_ms = 60000, .sustain = 100 };
    bed.slot.noteOn(70, 0);
    var warm: [2205]f32 = @splat(0);
    renderMono(&bed.slot, &warm);
    bed.slot.cutAll();
    var left: usize = 2205; // 50 ms >> the ~6 ms fast fade
    while (left > 0) {
        var chunk: [441]f32 = @splat(0);
        const n = @min(left, chunk.len);
        renderMono(&bed.slot, chunk[0..n]);
        left -= n;
    }
    try t.expect(!bed.slot.anyLive());
}

test "dusk mod: the resolution panel publishes the NEWEST instance" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.bank[0].filter = .{ .cutoff = 0x200, .resonance = 0x40, .drive = 96, .lp = true };
    bed.bank[0].routes[0] = .{ .src = .note, .dst = .cutoff, .amount = 800 };
    bed.slot.noteOn(85, 0); // +2 oct: mods.cutoff = +400
    var buf: [256]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    try t.expect(bed.slot.resLive());
    const cut = bed.slot.resRow(.cutoff);
    try t.expectEqual(@as(i16, 0x200), cut.base);
    try t.expectEqual(@as(i16, 0x200), cut.held);
    try t.expectEqual(@as(i16, 400), cut.mod);
    try t.expectEqual(@as(i16, 0x200 + 400), cut.final);
    const drv = bed.slot.resRow(.drive);
    try t.expectEqual(@as(i16, 96), drv.base);
    try t.expectEqual(@as(i16, 96), drv.final);
    // silence drops the panel back to "nothing sounding"
    bed.slot.silence();
    var quiet: [64]f32 = @splat(0);
    renderMono(&bed.slot, &quiet);
    try t.expect(!bed.slot.resLive());
}

test "dusk mod: modI survives a NaN and an absurd offset (the s85 guard)" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.bank[0].filter = .{ .cutoff = 0x200, .lp = true };
    bed.slot.noteOn(70, 0);
    var buf: [64]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    // reach in the way a broken source would
    bed.slot.pool[0].mods.cutoff = std.math.nan(f32);
    bed.slot.pool[0].mods.drive = 1.0e30;
    var buf2: [64]f32 = @splat(0);
    renderMono(&bed.slot, &buf2); // must not crash; NaN reads as zero
    for (buf2) |v| try t.expect(std.math.isFinite(v));
}

// ---- XIV.e THE POLYPHONY -------------------------------------------

test "dusk poly: one cell is a CHORD - the grid's intervals land per voice" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    var p = &bed.bank[0];
    p.voices = 3;
    p.interval = .{ 0, 4, 7, 0, 0, 0, 0, 0 }; // a major triad from one cell
    p.detune = @splat(0);
    p.width = 0;
    p.phase = .aligned;
    bed.slot.noteOn(70, 0);
    const inst = &bed.slot.pool[0];
    try t.expectEqual(@as(u8, 3), inst.n_voices);
    try t.expect(inst.stereo);
    // each voice's inc carries its own interval, off ONE conversion
    const r1 = inst.v[1].inc / inst.v[0].inc;
    const r2 = inst.v[2].inc / inst.v[0].inc;
    try t.expectApproxEqAbs(std.math.pow(f64, 2.0, 4.0 / 12.0), r1, 1e-9);
    try t.expectApproxEqAbs(std.math.pow(f64, 2.0, 7.0 / 12.0), r2, 1e-9);
    var l: [512]f32 = @splat(0);
    var r: [512]f32 = @splat(0);
    bed.slot.render(&l, &r);
    var peak: f32 = 0;
    for (l) |v| peak = @max(peak, @abs(v));
    try t.expect(peak > 0.05); // the chord sounds
}

test "dusk poly: a one-voice patch lands DUAL-MONO - R is L to the bit" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{ 1, 3, 5 });
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    // width dialed wide on ONE voice must still be exact dual-mono:
    // a single voice has no spread to spend it on
    bed.bank[0].width = 64;
    bed.slot.noteOn(70, 0);
    var l: [512]f32 = @splat(0);
    var r: [512]f32 = @splat(0);
    bed.slot.render(&l, &r);
    try t.expectEqualSlices(f32, &l, &r);
    try t.expect(l[100] != 0);
}

test "dusk poly: WIDTH spreads by the balance law - near side unity, far side dies" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    var p = &bed.bank[0];
    p.voices = 2;
    p.detune = @splat(0);
    p.phase = .aligned;
    p.width = WIDTH_MAX;
    bed.slot.noteOn(70, 0);
    const inst = &bed.slot.pool[0];
    // voice 1 of 2 stands hard left, voice 2 hard right (v1 left ->
    // vN right, the strum's own rake order)
    try t.expectApproxEqAbs(@as(f32, 1.0), inst.v[0].gl, 1e-6);
    try t.expect(@abs(inst.v[0].gr) < 1e-6);
    try t.expect(@abs(inst.v[1].gl) < 1e-6);
    try t.expectApproxEqAbs(@as(f32, 1.0), inst.v[1].gr, 1e-6);
    // ... and at width 0 the same grid collapses to exact centre
    p.width = 0;
    var l: [64]f32 = @splat(0);
    var r: [64]f32 = @splat(0);
    bed.slot.render(&l, &r); // span head re-reads the knob (live)
    try t.expectEqual(@as(f32, 1.0), inst.v[0].gl);
    try t.expectEqual(@as(f32, 1.0), inst.v[0].gr);
    try t.expectEqual(@as(f32, 1.0), inst.v[1].gl);
    try t.expectEqual(@as(f32, 1.0), inst.v[1].gr);
}

test "dusk poly: the STRUM staggers voice starts sample-exactly" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    var p = &bed.bank[0];
    p.voices = 2;
    p.detune = @splat(0);
    p.phase = .aligned;
    p.width = 0;
    p.strum_ms = 10; // 441 samples at 44.1k
    bed.slot.noteOn(70, 0);
    const inst = &bed.slot.pool[0];
    try t.expectApproxEqAbs(@as(f64, 441.0), inst.v[1].delay, 1e-9);
    // 400 samples in: voice 1 still waiting, its phase unmoved
    var l: [400]f32 = @splat(0);
    var r: [400]f32 = @splat(0);
    bed.slot.render(&l, &r);
    try t.expectApproxEqAbs(@as(f64, 41.0), inst.v[1].delay, 1e-9);
    try t.expectEqual(@as(f64, 0), inst.v[1].phase);
    // 100 more: it has started and its phase moves
    var l2: [100]f32 = @splat(0);
    var r2: [100]f32 = @splat(0);
    bed.slot.render(&l2, &r2);
    try t.expect(inst.v[1].delay <= 0);
    try t.expect(inst.v[1].phase != 0);
}

test "dusk poly: the pool budget counts VOICES and steals the oldest note WHOLE" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    var p = &bed.bank[0];
    p.voices = 8;
    p.adsr = 0x00FF; // long tails so nothing idles on its own
    bed.slot.noteOn(60, 0);
    bed.slot.noteOn(64, 0); // 16/16 voices live (the first is a tail)
    try t.expectEqual(@as(u32, 16), bed.slot.liveVoices());
    bed.slot.noteOn(67, 0); // needs 8: the OLDEST note dies whole
    try t.expectEqual(@as(u32, 16), bed.slot.liveVoices());
    var found60 = false;
    var found64 = false;
    var found67 = false;
    for (&bed.slot.pool) |*i| {
        if (!i.live()) continue;
        if (i.note == 60) found60 = true;
        if (i.note == 64) found64 = true;
        if (i.note == 67) found67 = true;
    }
    try t.expect(!found60); // gone WHOLE
    try t.expect(found64 and found67);
}

test "dusk poly: spread phases are per-note seeded - deterministic, voice 0 anchored" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed_a = TestBed{};
    bed_a.wire(testSet(&data, 64));
    var bed_b = TestBed{};
    bed_b.wire(testSet(&data, 64));
    for ([_]*TestBed{ &bed_a, &bed_b }) |bed| {
        var p = &bed.bank[0];
        p.voices = 4;
        p.width = 0;
    }
    bed_a.slot.noteOn(70, 0);
    bed_b.slot.noteOn(70, 0);
    const ia = &bed_a.slot.pool[0];
    const ib = &bed_b.slot.pool[0];
    try t.expectEqual(@as(f64, 0), ia.v[0].phase); // the anchor
    try t.expect(ia.v[1].phase != 0); // the stack is spread
    try t.expect(ia.v[1].phase != ia.v[2].phase);
    // the same file renders the same, forever (§3)
    for (0..4) |k| try t.expectEqual(ib.v[k].phase, ia.v[k].phase);
    // ... and `aligned` puts every oscillator at zero
    bed_a.bank[0].phase = .aligned;
    bed_a.slot.noteOn(72, 0);
    const inst2 = blk: {
        for (&bed_a.slot.pool) |*i| {
            if (i.held()) break :blk i;
        }
        unreachable;
    };
    for (0..4) |k| try t.expectEqual(@as(f64, 0), inst2.v[k].phase);
}

test "dusk poly: a glide moves the WHOLE chord - the intervals ride the ramp" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    var p = &bed.bank[0];
    p.voices = 2;
    p.interval = .{ 0, 12, 0, 0, 0, 0, 0, 0 };
    p.detune = @splat(0);
    p.phase = .aligned;
    p.adsr = 0x00F0;
    p.pitch_clock = .{ .len = 1, .loop_start = 0, .rate = 100.0 };
    p.pitch_steps[0] = .{ .mode = .glide_to, .value = 12 };
    bed.slot.noteOn(70, 0);
    const inst = &bed.slot.pool[0];
    var l: [700]f32 = @splat(0);
    var r: [700]f32 = @splat(0);
    bed.slot.render(&l, &r); // past the step: landed
    try t.expectApproxEqAbs(@as(f64, 1200.0), inst.h_cents, 1e-9);
    // voice 2 still stands +12 st over voice 1 - the chord glid WHOLE
    try t.expectApproxEqAbs(inst.v[0].inc * 2.0, inst.v[1].inc, 1e-9);
}

test "dusk poly: a spread instance runs its own STEREO SVF pair" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{ 1, 3, 5, 7 });
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    var p = &bed.bank[0];
    p.voices = 2;
    p.detune = .{ 0, 9, 0, 0, 0, 0, 0, 0 }; // decorrelate the sides
    p.phase = .aligned;
    p.width = WIDTH_MAX;
    p.filter = .{ .cutoff = 0x300, .resonance = 0xB0, .lp = true };
    bed.slot.noteOn(70, 0);
    var l: [512]f32 = @splat(0);
    var r: [512]f32 = @splat(0);
    bed.slot.render(&l, &r);
    const inst = &bed.slot.pool[0];
    // the R pair holds real state of its own...
    try t.expect(inst.f_ic1r != 0 or inst.f_ic2r != 0);
    // ... and the lanes genuinely differ (each side its own voice)
    var differ = false;
    for (l, r) |vl, vr| {
        if (vl != vr) {
            differ = true;
            break;
        }
    }
    try t.expect(differ);
}

test "dusk poly: interval and detune are LIVE per span (the live-bank promise)" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    var p = &bed.bank[0];
    p.voices = 2;
    p.interval = @splat(0);
    p.detune = @splat(0);
    p.phase = .aligned;
    bed.slot.noteOn(70, 0);
    const inst = &bed.slot.pool[0];
    try t.expectApproxEqAbs(inst.v[0].inc, inst.v[1].inc, 1e-12);
    p.interval[1] = 12; // dialed under the held note
    var l: [64]f32 = @splat(0);
    var r: [64]f32 = @splat(0);
    bed.slot.render(&l, &r); // the span head re-reads the grid
    try t.expectApproxEqAbs(inst.v[0].inc * 2.0, inst.v[1].inc, 1e-9);
}

test "dusk poly: vnorm is 1/sqrt(voices) - exact 1.0 at one voice" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.slot.noteOn(70, 0);
    try t.expectEqual(@as(f32, 1.0), bed.slot.pool[0].vnorm);
    bed.bank[0].voices = 7;
    bed.slot.noteOn(72, 0);
    const inst = blk: {
        for (&bed.slot.pool) |*i| {
            if (i.held()) break :blk i;
        }
        unreachable;
    };
    try t.expectApproxEqAbs(1.0 / @sqrt(@as(f32, 7.0)), inst.vnorm, 1e-9);
}

// ---- XIV.f THE DIALECT ---------------------------------------------

test "dusk dialect: no command typed is the letter-e road, byte for byte" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{ 1, 2 });
    // the default velocity binding IS live (dest amp, -64..0) — the pin
    // is that at full velocity it contributes EXACTLY zero: a bed whose
    // binding is dead renders the same bytes.
    var with = TestBed{};
    with.wire(testSet(&data, 64));
    var without = TestBed{};
    without.wire(testSet(&data, 64));
    without.bank[0].vel = .{}; // dead binding: resolves to nothing at all
    with.slot.row(.{ .note = 70 });
    without.slot.row(.{ .note = 70 });
    var a: [4096]f32 = @splat(0);
    var b: [4096]f32 = @splat(0);
    renderMono(&with.slot, &a);
    renderMono(&without.slot, &b);
    try t.expectEqualSlices(f32, &b, &a);
    // and the resolver says so in numbers: +0.0 exact on every axis
    try t.expect(!with.slot.pool[0].mods.any());
}

test "dusk dialect: velocity's default binding is inert at full, audible below" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.bank[0].adsr = 0x00F0;
    bed.slot.row(.{ .note = 70, .vel = VEL_MAX });
    var full: [2048]f32 = @splat(0);
    renderMono(&bed.slot, &full);
    try t.expectApproxEqAbs(@as(f32, 0.0), bed.slot.pool[0].mods.amp, 1e-9);
    bed.slot.silence();
    bed.slot.row(.{ .note = 70, .vel = 32 });
    var half: [2048]f32 = @splat(0);
    renderMono(&bed.slot, &half);
    // -32 level steps on a base of 64: half the gain, the whole span
    var pf: f32 = 0;
    var ph: f32 = 0;
    for (full[1024..], half[1024..]) |f, h| {
        pf = @max(pf, @abs(f));
        ph = @max(ph, @abs(h));
    }
    try t.expectApproxEqAbs(pf * 0.5, ph, pf * 0.02);
    // and vel 0 is silence
    bed.slot.silence();
    bed.slot.row(.{ .note = 70, .vel = 0 });
    var mute: [2048]f32 = @splat(0);
    renderMono(&bed.slot, &mute);
    var pm: f32 = 0;
    for (mute[1024..]) |v| pm = @max(pm, @abs(v));
    try t.expect(pm < 1e-4);
}

test "dusk dialect: a vol cell without a note swells the held note" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.slot.row(.{ .note = 70 });
    try t.expectEqual(@as(u8, VEL_MAX), bed.slot.pool[0].vel);
    bed.slot.row(.{ .vel = 16 }); // no note: the foreground note takes it
    try t.expectEqual(@as(u8, 16), bed.slot.pool[0].vel);
    var buf: [256]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    try t.expectApproxEqAbs(@as(f32, -48.0), bed.slot.pool[0].mods.amp, 1e-4);
}

test "dusk dialect: the velocity binding re-points like any route" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.bank[0].filter = .{ .cutoff = 0x400, .lp = true };
    bed.bank[0].vel = .{ .dest = .cutoff, .min = -600, .max = 0 };
    bed.slot.row(.{ .note = 70, .vel = 32 });
    var buf: [64]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    try t.expectApproxEqAbs(@as(f32, -300.0), bed.slot.pool[0].mods.cutoff, 1.0);
    try t.expectApproxEqAbs(@as(f32, 0.0), bed.slot.pool[0].mods.amp, 1e-9);
}

test "dusk dialect: SFx selects, Zxx sends, the binding ranges it" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.bank[0].filter = .{ .cutoff = 0x100, .lp = true };
    bed.bank[0].macros[1] = .{ .dest = .cutoff, .min = 0, .max = 800 };
    bed.slot.row(.{ .note = 70 });
    var buf: [64]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    // bound but never SENT: an absence, not a zero
    try t.expectApproxEqAbs(@as(f32, 0.0), bed.slot.pool[0].mods.cutoff, 1e-9);
    bed.slot.row(.{ .fx = FX_S, .param = 0xF1 }); // SF1 -> M02
    try t.expectEqual(@as(u8, 1), bed.slot.macro_sel);
    bed.slot.row(.{ .fx = FX_Z, .param = 0x7F }); // full span
    var buf2: [64]f32 = @splat(0);
    renderMono(&bed.slot, &buf2);
    try t.expectApproxEqAbs(@as(f32, 800.0), bed.slot.pool[0].mods.cutoff, 0.5);
    // an UNBOUND macro swallows its value without moving anything
    bed.slot.row(.{ .fx = FX_S, .param = 0xF0 });
    bed.slot.row(.{ .fx = FX_Z, .param = 0x40 });
    var buf3: [64]f32 = @splat(0);
    renderMono(&bed.slot, &buf3);
    try t.expectApproxEqAbs(@as(f32, 800.0), bed.slot.pool[0].mods.cutoff, 0.5);
    // the NOW column can tell sent from never-sent
    try t.expectEqual(@as(u8, 0x40), bed.slot.dialMacro(0).?);
    try t.expect(bed.slot.dialMacro(2) == null);
}

test "dusk dialect: chan_fx reads whichever macro SFx selected" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.bank[0].routes[0] = .{ .src = .chan_fx, .dst = .pitch, .amount = 1200 };
    bed.slot.row(.{ .note = 70 });
    var buf: [64]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    try t.expectApproxEqAbs(@as(f32, 0.0), bed.slot.pool[0].mods.cents, 1e-9);
    bed.slot.row(.{ .fx = FX_Z, .param = MACRO_MAX }); // SF0's slot, full
    var buf2: [64]f32 = @splat(0);
    renderMono(&bed.slot, &buf2);
    try t.expectApproxEqAbs(@as(f32, 1200.0), bed.slot.pool[0].mods.cents, 0.5);
}

test "dusk dialect: a slide walks cents per tick and 00 repeats the memory" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.slot.setClock(44100.0, 4410.0, 6.0); // 10 ticks/s: F40 = 640 c/s
    bed.slot.row(.{ .note = 70, .fx = FX_F, .param = 0x40 });
    var buf: [4410]f32 = @splat(0);
    renderMono(&bed.slot, &buf); // one tick's worth of samples
    const one_tick = bed.slot.pool[0].fx_cents;
    try t.expectApproxEqAbs(@as(f64, 64.0), one_tick, 2.0);
    // 00 repeats the letter's memory on this column
    bed.slot.row(.{ .fx = FX_F, .param = 0 });
    var buf2: [4410]f32 = @splat(0);
    renderMono(&bed.slot, &buf2);
    try t.expectApproxEqAbs(one_tick * 2.0, bed.slot.pool[0].fx_cents, 4.0);
    // a row WITHOUT the command stops the slide where it stands
    bed.slot.row(.{});
    const parked = bed.slot.pool[0].fx_cents;
    var buf3: [4410]f32 = @splat(0);
    renderMono(&bed.slot, &buf3);
    try t.expectEqual(parked, bed.slot.pool[0].fx_cents);
    try t.expectEqual(PitchFx.none, bed.slot.fx_kind);
}

test "dusk dialect: the pattern layer is PER INSTANCE - a tail keeps its bend" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.slot.setClock(44100.0, 4410.0, 6.0);
    bed.slot.row(.{ .note = 70, .fx = FX_E, .param = 0x20 });
    var buf: [8820]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    const bent = bed.slot.pool[0].fx_cents;
    try t.expect(bent < -30.0);
    // the next note: a fresh instance starts UNBENT, the tail keeps its
    bed.slot.row(.{ .note = 74 });
    var held: ?*Inst = null;
    var tail: ?*Inst = null;
    for (&bed.slot.pool) |*i| {
        if (!i.live()) continue;
        if (i.held()) held = i else tail = i;
    }
    try t.expectEqual(bent, tail.?.fx_cents);
    try t.expectEqual(@as(f64, 0), held.?.fx_cents);
    var buf2: [4410]f32 = @splat(0);
    renderMono(&bed.slot, &buf2);
    // no command on that row: BOTH stand still
    try t.expectEqual(bent, tail.?.fx_cents);
    try t.expectEqual(@as(f64, 0), held.?.fx_cents);
}

test "dusk dialect: Gxx continues the instance and LANDS exactly" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.slot.setClock(44100.0, 441.0, 6.0); // fast ticks: 100/s
    bed.slot.row(.{ .note = 70 });
    const born = bed.slot.pool[0].born;
    var warm: [64]f32 = @splat(0);
    renderMono(&bed.slot, &warm);
    // glide UP an octave at 40 cents/tick = 4000 c/s: lands in ~0.3 s
    bed.slot.row(.{ .note = 82, .fx = FX_G, .param = 0x28 });
    // NO RETRIGGER: same instance, still the first note's birth
    try t.expectEqual(born, bed.slot.pool[0].born);
    try t.expectEqual(@as(u8, 70), bed.slot.pool[0].note);
    var buf: [22050]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    try t.expectApproxEqAbs(@as(f64, 1200.0), bed.slot.pool[0].fx_cents, 1e-9);
    try t.expectEqual(PitchFx.none, bed.slot.fx_kind); // arrived: clock free
    // the pitch IS the octave: the inc doubled
    const base = noteHz(70, 0) * 64.0 / 44100.0;
    try t.expectApproxEqAbs(base * 2.0, bed.slot.pool[0].v[0].inc, base * 0.001);
}

test "dusk dialect: Gxx onto a released tail re-gates - keep resumes, zero re-articulates" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    for ([_]AmpTrig{ .keep, .zero }) |trig| {
        var bed = TestBed{};
        bed.wire(testSet(&data, 64));
        bed.bank[0].adsr = 0x00FA; // a long tail to glide into
        bed.bank[0].amp_trig = trig;
        bed.slot.setClock(44100.0, 441.0, 6.0);
        bed.slot.row(.{ .note = 70 });
        var warm: [4096]f32 = @splat(0);
        renderMono(&bed.slot, &warm);
        bed.slot.row(.{ .note = NOTE_OFF });
        var rel: [8192]f32 = @splat(0);
        renderMono(&bed.slot, &rel);
        const standing = bed.slot.pool[0].env.level;
        try t.expect(standing > 0 and standing < 255);
        try t.expect(!bed.slot.pool[0].held());
        bed.slot.row(.{ .note = 74, .fx = FX_G, .param = 0x30 });
        const inst = &bed.slot.pool[0];
        // the note CONTINUES the instance: re-gated, attacking again
        try t.expect(inst.held());
        try t.expectEqual(EnvStage.attack, inst.env.stage);
        if (trig == .keep) {
            // from where the release stands - the chip's own re-gate
            try t.expectEqual(standing, inst.env.level);
        } else {
            try t.expectEqual(@as(u8, 0), inst.env.level);
        }
    }
}

test "dusk dialect: the glide is MONO-ONLY - a poly instance retriggers as a chord" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.bank[0].voices = 3;
    bed.slot.row(.{ .note = 70 });
    const born = blk: {
        for (&bed.slot.pool) |*i| {
            if (i.held()) break :blk i.born;
        }
        unreachable;
    };
    bed.slot.row(.{ .note = 74, .fx = FX_G, .param = 0x20 });
    // a NEW instance holds the target: the glide letter did not glide
    var newest: ?*Inst = null;
    for (&bed.slot.pool) |*i| {
        if (i.held()) newest = i;
    }
    try t.expect(newest.?.born != born);
    try t.expectEqual(@as(u8, 74), newest.?.note);
    try t.expectEqual(PitchFx.none, bed.slot.fx_kind);
}

test "dusk dialect: SDx holds the whole cell back x ticks" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.slot.row(.{ .note = 70, .vel = 20, .fx = FX_S, .param = 0xD2 });
    try t.expect(!bed.slot.anyLive()); // the cell is waiting
    bed.slot.tickRow();
    try t.expect(!bed.slot.anyLive());
    bed.slot.tickRow(); // the second tick: the cell lands whole
    try t.expect(bed.slot.anyLive());
    try t.expectEqual(@as(u8, 20), bed.slot.pool[0].vel);
    // ... and an idle slot's tickRow does nothing at all
    bed.slot.tickRow();
    try t.expectEqual(@as(u8, 1), blk: {
        var n: u8 = 0;
        for (&bed.slot.pool) |*i| {
            if (i.live()) n += 1;
        }
        break :blk n;
    });
}

test "dusk dialect: a render with a slide is still split-invariant" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{ 1, 3 });
    var whole = TestBed{};
    whole.wire(testSet(&data, 64));
    var ragged = TestBed{};
    ragged.wire(testSet(&data, 64));
    for ([_]*TestBed{ &whole, &ragged }) |bed| {
        bed.slot.setClock(44100.0, 441.0, 6.0);
        bed.slot.row(.{ .note = 70, .fx = FX_F, .param = 0x18 });
    }
    var a: [4410]f32 = @splat(0);
    var ar: [4410]f32 = @splat(0);
    whole.slot.render(&a, &ar);
    var b: [4410]f32 = @splat(0);
    var br: [4410]f32 = @splat(0);
    const cuts = [_]usize{ 0, 7, 512, 513, 1000, 2222, 4410 };
    for (cuts[0 .. cuts.len - 1], cuts[1..]) |from, to| {
        ragged.slot.render(b[from..to], br[from..to]);
    }
    try t.expectEqualSlices(f32, &a, &b);
}

test "dusk dialect: silence clears the column's memories" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    bed.slot.row(.{ .fx = FX_S, .param = 0xF3 });
    bed.slot.row(.{ .fx = FX_Z, .param = 0x22 });
    bed.slot.row(.{ .note = 70, .fx = FX_F, .param = 0x10 });
    bed.slot.silence();
    try t.expectEqual(PitchFx.none, bed.slot.fx_kind);
    try t.expectEqual(@as(u8, 0), bed.slot.macro_sel);
    try t.expect(bed.slot.dialMacro(3) == null);
    try t.expectEqual(@as(u8, 0), bed.slot.del_ticks);
    try t.expect(bed.slot.macroT(3) == null);
}

// ---- XIV.g: the trace --------------------------------------------

/// A sink for the pins below: every event with its stamp, in order.
const TraceLog = struct {
    ev: [32]TraceEv = undefined,
    at: [32]u64 = undefined,
    n: usize = 0,

    fn hook(ctx: *anyopaque, t_: u64, slot: u8, ev: TraceEv) void {
        _ = slot;
        const self: *TraceLog = @ptrCast(@alignCast(ctx));
        if (self.n >= self.ev.len) return;
        self.ev[self.n] = ev;
        self.at[self.n] = t_;
        self.n += 1;
    }

    fn arm(self: *TraceLog, slot: *Slot) void {
        slot.trace_fn = TraceLog.hook;
        slot.trace_ctx = self;
    }
};

test "dusk trace: events stamp the slot's own clock, sources name the road" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    var log = TraceLog{};
    log.arm(&bed.slot);

    // the pattern's own note at sample 0, its release 256 later
    bed.slot.row(.{ .note = 70, .vel = 32 });
    var buf: [256]f32 = @splat(0);
    renderMono(&bed.slot, &buf);
    bed.slot.row(.{ .note = NOTE_OFF });
    // an SDx cell: the WAIT is stamped where it was typed, the cell's
    // own events land on the expiring tick's sample, wearing `sdx`
    bed.slot.row(.{ .note = 72, .fx = FX_S, .param = (S_DELAY << 4) | 2 });
    renderMono(&bed.slot, &buf);
    bed.slot.tickRow();
    bed.slot.tickRow(); // the second tick fires the cell

    try t.expectEqual(@as(usize, 4), log.n);
    try t.expectEqual(TraceKind.note, log.ev[0].kind);
    try t.expectEqual(TraceSrc.row, log.ev[0].src);
    try t.expectEqual(@as(u64, 0), log.at[0]);
    try t.expectEqual(@as(u8, 70), log.ev[0].note);
    try t.expectEqual(@as(u8, 32), log.ev[0].b); // the velocity
    try t.expectEqual(@as(u8, 1), log.ev[0].c); // one voice claimed
    try t.expectEqual(TraceKind.rel, log.ev[1].kind);
    try t.expectEqual(@as(u64, 256), log.at[1]); // the clock IS the render
    try t.expectEqual(TraceKind.wait, log.ev[2].kind);
    try t.expectEqual(@as(u8, 2), log.ev[2].a);
    try t.expectEqual(@as(u64, 256), log.at[2]);
    // 70's tail is ALREADY released (no second rel — the held-sweep
    // only releases held instances); the delayed note is the 4th event
    try t.expectEqual(TraceKind.note, log.ev[3].kind);
    try t.expectEqual(TraceSrc.sdx, log.ev[3].src); // the delayed cell, attributed
    try t.expectEqual(@as(u64, 512), log.at[3]);
}

test "dusk trace: B21's re-gate and B22's fallback wear their sources" {
    var data: [64]f32 = undefined;
    harmonicFrame(64, &data, &.{1});
    var bed = TestBed{};
    bed.wire(testSet(&data, 64));
    var log = TraceLog{};
    log.arm(&bed.slot);

    // a mono note, released — then Gxx CONTINUES it: glide + gate keep
    bed.slot.row(.{ .note = 60 });
    bed.slot.row(.{ .note = NOTE_OFF });
    bed.slot.row(.{ .note = 65, .fx = FX_G, .param = 0x20 });
    try t.expectEqual(@as(usize, 4), log.n);
    try t.expectEqual(TraceKind.glide, log.ev[2].kind);
    try t.expectEqual(@as(u8, 65), log.ev[2].note);
    try t.expectEqual(@as(u8, 0x20), log.ev[2].a);
    try t.expectEqual(TraceKind.gate, log.ev[3].kind);
    try t.expectEqual(@as(u8, 0), log.ev[3].a); // keep, the default

    // a POLY instance cannot glide: the retrigger is a plain note
    // wearing the glide's own source (B22, visible at last)
    bed.slot.silence();
    bed.bank[0].voices = 3;
    log.n = 0;
    bed.slot.row(.{ .note = 60 });
    bed.slot.row(.{ .note = 65, .fx = FX_G, .param = 0x20 });
    try t.expectEqual(@as(usize, 3), log.n);
    try t.expectEqual(TraceKind.rel, log.ev[1].kind); // the chord tails out
    try t.expectEqual(TraceSrc.glide, log.ev[1].src);
    try t.expectEqual(TraceKind.note, log.ev[2].kind);
    try t.expectEqual(TraceSrc.glide, log.ev[2].src);
    try t.expectEqual(@as(u8, 3), log.ev[2].c);

    // ... and the 16-voice budget's steal names the note it killed
    bed.slot.silence();
    bed.bank[0].voices = 8;
    log.n = 0;
    bed.slot.row(.{ .note = 60 });
    bed.slot.row(.{ .note = 62 });
    bed.slot.row(.{ .note = 64 }); // 8+8 live: the third claim steals 60
    var stole = false;
    for (log.ev[0..log.n]) |ev| {
        if (ev.kind == .steal) {
            try t.expectEqual(@as(u8, 60), ev.note);
            try t.expectEqual(@as(u8, 8), ev.c);
            try t.expectEqual(TraceSrc.row, ev.src);
            stole = true;
        }
    }
    try t.expect(stole);
}
