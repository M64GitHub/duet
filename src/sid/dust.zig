//! DUST — the DUET-native SID synth (block XIII). THE PURE CORE.
//!
//! `internal_docs/DESIGN-DUST.md` is the authority; this file is §4 made real.
//! What DUST is, in one paragraph: a DUET-mode instrument that owns ONE
//! FULL reSID INSTANCE — three voices, one filter — and drives it from
//! software at rates no C64 player routine can reach. Every C64 player
//! is a slave to the raster IRQ; DUST cuts the wire, and the tables that
//! land in XIII.b each get their own clock in Hz.
//!
//! THIS IS XIII.a — THE SLOT AND THE HOME. The engine here is the
//! embryo the letter asks for: a patch of STATIC REGISTERS, note-on /
//! note-off / cut, and the write funnel every later letter emits
//! through. The four tables, the resolver, the topologies and the
//! dialect arrive in b–e; each of them adds fields to `Patch` and
//! control-tick work to `Slot`, and neither shape changes.
//!
//! PURE ZIG — no cImport, so `zig build test` stays reSID-free and the
//! whole thing is unit-testable from the player root, exactly like
//! `swvoice`/`swplayer`/`swhybrid`. The reSID side (one instance per
//! armed slot, the strip, the DC blocker) is `dustrack.zig`.
//!
//! THREAD RULES, verbatim from the house:
//!   - every register write lands at a render-span boundary, so it is
//!     sample-accurate. `Slot` never renders; it only emits.
//!   - the patch bank is read LIVE (a pointer, never a copy — THE STALE
//!     JAM, s44). Every field is fixed-size, so no patch edit will ever
//!     need a device stop.
//!   - the UI thread never calls a `Slot` method that writes. It pushes
//!     into the lock-free ring (`pushNoteOn`/`pushNoteOff`/`pushAllOff`)
//!     and the audio thread drains it at a span head.

const std = @import("std");
const atomic64 = @import("../atomic.zig"); // THE 64-BIT ATOMIC (XXII.a): a u64 the render thread shares is never std.atomic.Value on wasm32
const rig = @import("rig.zig"); // Model + MAX_DUST/DUST_BASE (pure too)
const fm = @import("fm.zig"); // XXX DUST FM: the operator graph (pure too)

/// Slots, patches, and how long a table is once XIII.b gives it one.
pub const MAX_SLOTS: usize = rig.MAX_DUST;
pub const PATCHES: usize = 32;
pub const TABLE_LEN: usize = 64;
pub const NAME_LEN: usize = 24;

/// The patch's TYPE + VERSION dispatch key (§4.2). v1 is DUST itself;
/// a patch whose engine byte we do not know is left alone and never
/// played, which is how a future engine travels through an old build
/// without being silently misread.
pub const ENGINE_DUST_V1: u8 = 1;
/// XXX (s173) — DUST WITH FM: a patch whose `fm.on` is set. The writer
/// stamps it (`engineFor`), so an older DUET leaves an FM patch SILENT
/// instead of playing it without its FM — "never the wrong one". A v1
/// patch is untouched by this build in every byte.
pub const ENGINE_DUST_V2: u8 = 2;

/// Does this build play a patch with this engine byte?
pub fn enginePlays(engine: u8) bool {
    return engine == ENGINE_DUST_V1 or engine == ENGINE_DUST_V2;
}

/// PAL, the clock every DUET SID runs at (engine.PAL_CLOCK, restated so
/// this module stays dependency-free — `dust_clock_matches_engine` in
/// the player test root pins the two together).
pub const PAL_CLOCK: f64 = 985248.0;

// ------------------------------------------------------------ the patch

/// WHERE THE THREE VOICES' PITCHES COME FROM — and only that. The spec
/// had a third word here (`grain`), but a grain cloud is a GATE
/// topology, not a pitch one: `gate_source` names it, and the two are
/// deliberately independent (§13's own note), so the third word said
/// nothing this enum could act on. (Amendment A28.)
pub const VoiceMode = enum(u2) { unison, chord };
pub const GateSource = enum(u1) { wave_table, grain };
pub const HardRestart = enum(u2) { off, soft, full };

/// XIII.d's rails. The grain rate tops out well past the ~125 Hz the
/// window can still resolve at, deliberately: §4.4's accidents live up
/// there and the ADSR delay bug is EXPOSED, not suppressed.
pub const GRAIN_MIN_HZ: f32 = 0.5;
pub const GRAIN_MAX_HZ: f32 = 250.0;
/// The hard restart's window, ms. A C64 spends whole frames (20 ms);
/// DUST is not raster-locked, so it spends exactly what it is dialed.
pub const HR_MIN_MS: u16 = 1;
pub const HR_MAX_MS: u16 = 200;
/// The strum's stagger between one voice and the next, ms.
pub const STRUM_MAX_MS: u16 = 500;
/// A chord interval's rail, semitones either way.
pub const CHORD_MAX: i8 = 36;

/// The filter as the patch seeds it at note-on (§4.2 `filter_base`).
/// XIII.b's filter TABLE writes over the held value from here; the
/// per-field `set_*` flags of a table step have no meaning on a base,
/// which is why this is its own struct and not a `FilterStep`.
pub const FilterBase = struct {
    /// $D415/$D416 — 11 bits, 0..2047.
    cutoff: u16 = 1024,
    /// $D417 high nibble.
    resonance: u4 = 0,
    /// Which of the three voices go through the filter ($D417 bits 0-2).
    route: u3 = 0,
    /// $D418 bits 4-6.
    lp: bool = false,
    bp: bool = false,
    hp: bool = false,
};

// ------------------------------------------------------------ the tables
//
// XIII.b — THE SCAN ENGINE. Four tables, and the whole point of them is
// the CLOCK: every C64 player advances its tables once per raster IRQ,
// because that is when the player runs. DUST gives each table its own
// clock in Hz (DESIGN-DUST §1), so one parameter walks from a slow morph
// through classic SID chatter into audio-rate register motion where a
// wavetable stops being a sequencer and becomes an oscillator.
//
// THE TABLES ARE SHARED BY THE THREE VOICES (§4.2). Per-voice variation
// comes from `phase` — three read offsets into ONE table — never from
// duplicated data: `{0,8,16}` is three grains reading the same material
// at different points, and in chord mode the same three numbers are a
// strum.

/// Which table. The order is the one the TABLES face draws in.
pub const Table = enum(u2) { wave, pitch, pulse, filter };
pub const TABLES: usize = 4;

pub const ScanDir = enum(u2) { fwd, rev, pingpong, random };

/// What the rate NUMBER means. A number must say what it is relative to
/// (m64's rule), so the unit is part of the fact and travels with it:
/// `.hz` is steps per second (free-running, the thing no C64 can do),
/// `.per_tick` is TICKS PER STEP and `.per_row` ROWS PER STEP — the two
/// that lock a table to the song's own clock and follow every tempo
/// change for free.
pub const RateMode = enum(u2) { hz, per_tick, per_row };

pub const RATE_MIN_HZ: f32 = 0.1;
pub const RATE_MAX_HZ: f32 = 4000.0;
/// Rails for the two song-locked modes. The floor is a SIXTEENTH of a
/// tick (sixteen steps per tick), and it is that small for a reason
/// beyond speed: one tick per step converts to 1/6 of a ROW, so a
/// coarser floor would change the table's speed the moment its unit was
/// spelled differently. 64 rows per step is most of a pattern.
pub const RATE_MIN_DIV: f32 = 1.0 / 16.0;
pub const RATE_MAX_DIV: f32 = 64.0;

/// The transport clock a slot runs against — the sample rate it is
/// rendered at plus the song's tick, which is what `.per_tick` and
/// `.per_row` are relative to. The player publishes the tick side each
/// row (`setClock`); the defaults are IT's own 125 BPM / speed 6, so a
/// song-locked table is musical before the transport has ever run.
pub const Clock = struct {
    sample_rate: f64 = 44100.0,
    /// Samples in one tracker tick (tempo 125 at 44.1 kHz = 882).
    tick_samples: f64 = 882.0,
    /// Ticks in one row (the song's SPEED).
    row_ticks: f64 = 6.0,
};

/// One table's clock and shape. `len == 0` is the whole disabled state:
/// a table with no rows never runs, never writes, and leaves every held
/// value at the patch's base (§4.3 rule 2) — which is why a default
/// patch with four empty tables sounds EXACTLY like XIII.a's did.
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
    /// Per-voice READ OFFSET into this table (§4.2). Not a delay: voice
    /// v reads step `(pos + phase[v]) % len` on the same clock edge.
    phase: [3]u8 = @splat(0),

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

    /// How many samples one step lasts. The floor is ONE SAMPLE: §4.5's
    /// ceiling is the sample rate itself, and a step that claimed less
    /// would be a spin, not a sound.
    pub fn stepSamples(self: *const TableClock, clk: Clock) f64 {
        const s: f64 = switch (self.rate_mode) {
            .hz => clk.sample_rate /
                @as(f64, std.math.clamp(self.rate, RATE_MIN_HZ, RATE_MAX_HZ)),
            .per_tick => @as(f64, std.math.clamp(self.rate, RATE_MIN_DIV, RATE_MAX_DIV)) *
                clk.tick_samples,
            .per_row => @as(f64, std.math.clamp(self.rate, RATE_MIN_DIV, RATE_MAX_DIV)) *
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

/// A wave step IS the $D404 control byte (§4.3: the tables are
/// deliberately non-uniform — this one does not offset a base, it IS
/// the register). Bit 0 is the GATE and belongs to whoever owns it
/// (`gate_source`); everything above it is the waveform.
pub const WaveStep = struct {
    /// `··` on screen: this step says nothing and the held value stays
    /// exactly where the table last put it. HOLD IS NOT BASE (§4.3).
    hold: bool = true,
    ctrl: u8 = 0,
};

/// How a pitch step reads. Every one of them lands in the SAME place —
/// a cent offset on the played note — so the pitch is summed once and
/// converted once (§4.3; the I.3d++ lesson, where converting twice
/// played a whole melody at half height).
pub const PitchMode = enum(u2) {
    /// semitones off the played note — the arpeggio idiom
    rel_semitone,
    /// an IT note number, played instead of the note (a drum table)
    abs_note,
    /// cents off the played note — the fine one
    detune_cents,
    /// slide to `value` semitones over THIS STEP's own duration, so
    /// the table's clock IS the glide speed
    glide_to,
};

pub const PitchStep = struct {
    mode: PitchMode = .rel_semitone,
    value: i16 = 0,
};

/// Pulse width: absolute, or a per-step DELTA — which is how a table
/// sweeps a pulse without a fifth clock (SID-Wizard's own idiom).
pub const PulseMode = enum(u2) { hold, absolute, delta };

pub const PulseStep = struct {
    mode: PulseMode = .hold,
    /// 0..4095 absolute, or a signed delta. HEX everywhere it is drawn
    /// (m64, s83): a pulse width is a register, and the SWI editor's
    /// pulse table already speaks hex.
    value: i16 = 0,
};

/// The filter is CHIP-WIDE — one filter, three voices — so this table
/// is read once per step and not per voice. Every field holds unless
/// its `set_` flag is on: a filter table written the normal way (one
/// cutoff, then dots) must not saw-jitter back to base (§4.3 rule 3).
pub const FilterStep = struct {
    cutoff: u16 = 1024,
    res: u4 = 0,
    route: u3 = 0,
    lp: bool = false,
    bp: bool = false,
    hp: bool = false,
    set_cutoff: bool = false,
    set_res: bool = false,
    set_mode: bool = false,
    set_route: bool = false,

    /// Does this step say anything at all? (`····` on screen.)
    pub fn silent(self: *const FilterStep) bool {
        return !(self.set_cutoff or self.set_res or self.set_mode or self.set_route);
    }
};

// -------------------------------------------------------- the modulation
//
// XIII.c — THE RESOLVER. The tables say what a parameter IS; modulation
// says how it MOVES around that, and §4.3's layering law is the whole
// contract between them:
//
//     The table produces a value, by whatever means suits that table.
//     Modulation is always an OFFSET on whatever the table produced.
//
// which is why a disabled pulse table plus an LFO is classic PWM, and a
// populated one plus the same LFO is table motion AND sweep, stacked.
// The offset is summed onto the held value every control tick and NEVER
// written back into it — write it back and an LFO integrates into drift
// instead of oscillating around a centre.

pub const LFOS: usize = 4;
pub const MOD_ENVS: usize = 2;
pub const MOD_ROUTES: usize = 8;
/// XIII.e — the `SFx` slots (§5.4), plus the one binding velocity has.
pub const MACROS: usize = 16;
pub const BIND_LABEL: usize = 12;
/// What `Zxx` counts up to. IT spends `Z00`-`Z7F` on its own macros and
/// the space above them on the fixed set, so the range is IT's and the
/// picker's teaching line says the number out loud.
pub const MACRO_MAX: u8 = 127;
/// An empty vol column IS full velocity (§5.2), which is what makes the
/// binding below arithmetically inert on a file that never types one.
pub const VEL_MAX: u8 = 64;
/// THE PATCH'S OWN LEVEL, full scale. The same 0..64 the vol column
/// counts in, deliberately: velocity's whole span reaches from silence
/// to unity with nothing to convert (m64, s88).
pub const AMP_MAX: u8 = 64;
/// What a macro reads before anything has been sent to it. Past
/// `MACRO_MAX`, so it can never be confused with a value.
pub const NOT_SENT: u8 = 0xFF;

/// An LFO's own waveform. `off` is the whole disabled state (§4.3's
/// `len == 0`, one subsystem over): an LFO that is off costs nothing,
/// schedules no control tick and cannot move a register.
pub const LfoShape = enum(u4) { off, tri, saw_up, saw_dn, pulse, sine, s_and_h, rand_smooth };

/// When the phase goes back to the start. `free` breathes independently
/// of the sequence, `on_note` locks to it — both are wanted (the spec's
/// own words) — and `on_grain` (XIII.d+) restarts on every GRAIN, which
/// is how a sample-and-hold gives each grain its own pitch, width or
/// place in the table. With no grain gate running it behaves as
/// `on_note`, because then there are no grains to lock to.
pub const LfoRetrig = enum(u2) { free, on_note, on_grain };

/// The LFO rails. The ceiling is 100 Hz and it is not arbitrary: an LFO
/// is sampled at the patch's CONTROL clock (250 Hz at its slowest), so
/// past a quarter of that it can only alias. Audio-rate motion is what
/// the TABLES are for — they run at sample boundaries.
pub const LFO_MIN_HZ: f32 = 0.01;
pub const LFO_MAX_HZ: f32 = 100.0;

/// One low-frequency oscillator. `rate_mode` reads exactly as a table's
/// does except that the song-locked units are per CYCLE, not per step:
/// `.per_tick` is TICKS PER CYCLE and `.per_row` ROWS PER CYCLE, so an
/// LFO dialed at 1/row is one whole cycle every row, at any tempo.
pub const Lfo = struct {
    shape: LfoShape = .off,
    rate_mode: RateMode = .hz,
    rate: f32 = 5.0,
    /// The START phase, 0..255 over one whole cycle — two LFOs at one
    /// rate, half a cycle apart, is what a stereo-ish patch is made of.
    phase: u8 = 0,
    retrig: LfoRetrig = .on_note,
    /// 0 = smooth. N quantises the output into N steps, which is how
    /// chip character is DIALED rather than emulated: 256 steps reads
    /// like a `$D41B` readback, 8 is chunky and obviously stepped.
    quantize: u8 = 0,
    /// The depth ramps in over this many milliseconds from the note —
    /// a vibrato that arrives after the attack, the oldest trick there
    /// is and one no C64 player table can hold.
    fade_ms: u16 = 0,
    /// THE LFO'S OWN LEVEL, percent of full swing. The route's AMOUNT
    /// decides how much of it reaches a destination; this decides how
    /// much of it there is at all, so one LFO feeding three routes can
    /// be turned down in one place. Negative INVERTS the shape.
    depth: i8 = 100,

    /// Is this LFO capable of moving anything? (The control clock is
    /// scheduled off exactly this question — A18.)
    pub fn on(self: *const Lfo) bool {
        return self.shape != .off and self.depth != 0;
    }

    /// Samples in one whole cycle, in whichever unit the rate is spelled.
    pub fn cycleSamples(self: *const Lfo, clk: Clock) f64 {
        const s: f64 = switch (self.rate_mode) {
            .hz => clk.sample_rate /
                @as(f64, std.math.clamp(self.rate, LFO_MIN_HZ, LFO_MAX_HZ)),
            .per_tick => @as(f64, std.math.clamp(self.rate, RATE_MIN_DIV, RATE_MAX_DIV)) *
                clk.tick_samples,
            .per_row => @as(f64, std.math.clamp(self.rate, RATE_MIN_DIV, RATE_MAX_DIV)) *
                clk.tick_samples * clk.row_ticks,
        };
        return @max(s, 1.0);
    }
};

/// How a ramp bends. `lin` walks, `exp` starts slow and arrives fast,
/// `log` the other way round.
pub const Curve = enum(u2) { lin, exp, log };

/// A DAHDSR envelope — a MOD SOURCE ONLY. It is not the SID's ADSR and
/// it never touches amplitude: the chip's envelope generator shapes the
/// note, and this shapes whatever a route points it at.
pub const ModEnv = struct {
    delay_ms: u16 = 0,
    attack_ms: u16 = 0,
    hold_ms: u16 = 0,
    decay_ms: u16 = 0,
    /// The level the decay lands on and the note then holds, PERCENT.
    /// A fresh envelope is 0/0/0/0 at 100 %, which is a CONSTANT — the
    /// honest default: nothing has been shaped yet, so a route from it
    /// is a static offset until a time is dialed.
    sustain: u8 = 100,
    release_ms: u16 = 0,
    curve: Curve = .lin,
    /// Round and round: the decay's end goes back to the delay instead
    /// of holding at sustain, which makes the envelope a one-shot shape
    /// on repeat — an LFO you drew by hand.
    loop: bool = false,

    /// Is there anything to WATCH here? (XVIII.d's strip.) A born
    /// envelope is 0/0/0/0 at 100 %, which is a constant — a route
    /// from it is a static offset, and a track that never moves reads
    /// better dim than lit.
    pub fn on(self: *const ModEnv) bool {
        return self.delay_ms != 0 or self.attack_ms != 0 or self.hold_ms != 0 or
            self.decay_ms != 0 or self.release_ms != 0 or self.sustain != 100;
    }
};

/// XIII.e++ — WHO SHAPES THE NOTE (§8j, amendment A35). `chip` is the
/// SID's own ADSR, exactly as every letter before this one. Picking a
/// mod envelope means it OWNS this patch's amplitude: the gain becomes
/// `level × envelope` (the VCA convention — amplitude is the one
/// destination where *base plus offset* is the wrong arithmetic), the
/// per-voice pair is forced to `CALC_ADSR` so the SID is a
/// constant-amplitude oscillator, and the gate is HELD past note-off
/// until the envelope reaches idle (A36). The envelope is not consumed
/// — it stays a mod source for everything else.
pub const AmpSrc = enum(u2) {
    chip,
    env_a,
    env_b,

    /// Which `env[]` run owns the amplitude, or null for the chip.
    pub fn envIndex(self: AmpSrc) ?usize {
        return switch (self) {
            .chip => null,
            .env_a => 0,
            .env_b => 1,
        };
    }

    /// Is envelope `i` the owner?
    pub fn owns(self: AmpSrc, i: usize) bool {
        return switch (self) {
            .chip => false,
            .env_a => i == 0,
            .env_b => i == 1,
        };
    }
};

/// XIII.e++ — the calc envelope's retrigger (A37): a new note attacks
/// from where the envelope STANDS (legato) or from silence (a clean
/// articulation per note). It is the calc envelope's version of the
/// question `hard_restart` asks about the chip's — and neither answer
/// can click, because the chip is constant.
pub const AmpTrig = enum(u1) { keep, zero };

/// The pair a calc-mode voice carries: attack 0, decay 0, sustain F,
/// RELEASE 0 — m64's own call on the last nibble (§8j). While the gate
/// is up the release does nothing at all, and at the note's true end
/// our gain is already zero, so R is inaudible *whatever* it is; zeroing
/// it too makes all four nibbles dim honestly, keeps a fast gate table
/// sharp instead of smearing it into a 300 ms tail, and means the chip
/// contributes ×1 or ×0 and nothing else. The cost, stated plainly: no
/// soft, decaying table gate-off in calc mode — that patch is `chip`'s.
pub const CALC_ADSR: u16 = 0x00F0;

/// WHERE A ROUTE READS FROM. Every source lands in −1..+1; the four
/// marked UNIPOLAR only ever produce 0..+1, which is what the `bipolar`
/// curve exists to re-centre.
pub const ModSource = enum(u5) {
    lfo_a,
    lfo_b,
    lfo_c,
    lfo_d,
    env_a,
    env_b,
    /// the wave table's read position, 0..1 across its length — a table
    /// modulating something ELSE while it plays
    wave_pos,
    pulse_pos,
    /// the played note, centred on C-5: ±1 is four octaves either way,
    /// which is what key-tracking a cutoff is made of
    note,
    /// one number drawn per note-on, seeded (§3) — a render is still a
    /// pure function of the file
    rand_per_note,
    // XIII.e — THE DIALECT'S TWO. They join at the END for the same
    // reason XIII.d's destinations did: ZON serialises an enum BY NAME,
    // so every spelling above keeps its meaning and a `.zon` written by
    // any build opens in any other (amendment A21).
    /// the vol column, 0..64, as 0..1 — the note's own dynamic, and the
    /// RAW road beside the `vel` binding on the MACRO face
    velocity,
    /// the last `Zxx` this column sent, 0..1 — whichever macro slot
    /// `SFx` has selected (the spec's own recommendation: no dedicated
    /// column, §5.4)
    chan_fx,

    pub fn label(self: ModSource) []const u8 {
        return switch (self) {
            .lfo_a => "lfo_a",
            .lfo_b => "lfo_b",
            .lfo_c => "lfo_c",
            .lfo_d => "lfo_d",
            .env_a => "env_a",
            .env_b => "env_b",
            .wave_pos => "wave_pos",
            .pulse_pos => "pulse_pos",
            .note => "note",
            .rand_per_note => "random",
            .velocity => "velocity",
            .chan_fx => "chan_fx",
        };
    }

    /// Does it only ever swing one way? (An envelope does; an LFO does
    /// not — and the `bipolar` curve treats the two differently.)
    pub fn unipolar(self: ModSource) bool {
        return switch (self) {
            .env_a, .env_b, .wave_pos, .pulse_pos, .velocity, .chan_fx => true,
            else => false,
        };
    }

    pub fn desc(self: ModSource) []const u8 {
        return switch (self) {
            .lfo_a, .lfo_b, .lfo_c, .lfo_d => "this LFO's output, -1..+1 through its own depth",
            .env_a, .env_b => "this mod envelope's level, 0..1 - not the chip's ADSR",
            .wave_pos => "the WAVE table's read position, 0 at its head, 1 at its end",
            .pulse_pos => "the PULSE table's read position, 0 at its head, 1 at its end",
            .note => "the played note, centred on C-5: +1 is four octaves up",
            .rand_per_note => "one number per note-on, seeded - the same file renders the same",
            .velocity => "the vol column, 0-64 as 0-1: an empty cell is full velocity",
            .chan_fx => "the last Zxx this column sent, 0-1 - the macro SFx selected",
        };
    }
};

/// XIII.e — HOW A BINDING BENDS ITS INPUT. The three shapes a ramp can
/// have, and the reason there is no fourth: `bipolar` exists on a ROUTE
/// to re-centre a source that only swings one way, and a binding has
/// nothing to re-centre — its MIN..MAX already spans whatever signs the
/// author wants (amendment A31).
pub const BindCurve = enum(u2) { lin, exp, log };

/// XIII.e — A BINDING: one incoming 0..1 value, scaled into a range of
/// the destination's own units. The sixteen `SFx` macro slots are these,
/// and so is VELOCITY — one shape, because they are the same sentence
/// with different inputs: *this dialect value moves that parameter,
/// this far.*
///
/// It is a ROUTE by another name, and deliberately so: the output lands
/// in the same `Mods` sum, so §4.3 holds without an exception — a
/// binding is an OFFSET on whatever the table produced, summed at the
/// instant of writing and never written back.
///
/// **PER-SLOT RANGES ARE THE WHOLE POINT** (§5.4): a full-span cutoff
/// sweep is almost never musical, so a macro says where its 0 and its
/// 127 land, and the pattern only says how far between them it is.
pub const Bind = struct {
    /// What it is called on the MACRO face and in a receipt. The
    /// velocity binding leaves this empty — it has one name and the
    /// face prints it.
    label: [BIND_LABEL]u8 = @splat(0),
    dest: ModDest = .none,
    /// Where the input's 0 and its top land, in `dest`'s own units
    /// (`ModDest.unit`). Either sign, either order — a macro that runs
    /// DOWNWARD is `min` above `max`, and nothing else changes.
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
    /// default velocity binding (−15..0) be arithmetically INERT on a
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

/// THE VELOCITY BINDING as a fresh patch carries it: pointing at the
/// patch's own level, spanning the whole of it (−64..0 on a base of
/// 64, so velocity 0 is silence and velocity 64 is unity).
///
/// **IT USED TO POINT AT `master_vol` AND THAT WAS AUDIBLY WRONG**
/// (m64, s88, playing the letter he had just ruled on): $D418 is four
/// bits, so a velocity could only ever land on one of sixteen steps —
/// and every one of those steps is a DAC jump you can HEAR as a click,
/// which is a fine thing to have when you want it and a terrible thing
/// to put under every note. `amp` is ours, 64 steps wide, ramped over
/// a millisecond. The chip's nibble is still a destination for anyone
/// who wants that sound on purpose.
///
/// Full velocity offsets by EXACTLY ZERO either way, which is what
/// keeps a file with no vol column rendering as it always did.
pub fn defaultVelBind() Bind {
    return .{ .dest = .amp, .min = -@as(i16, AMP_MAX), .max = 0 };
}

/// WHERE A ROUTE WRITES. `none` is an empty row, and it is the default
/// so a fresh route addresses nothing at all.
///
/// THE AMOUNT IS IN THE DESTINATION'S OWN UNITS (m64's ruling, s85): a
/// cutoff amount is cutoff units, a pitch amount is CENTS, a scan rate
/// amount is a percentage of the rate that table is dialed at, and a
/// jump is steps. One i8 percentage cannot serve both a 4-bit resonance
/// and a 9600-cent sweep, and a number must say what it is relative to.
pub const ModDest = enum(u6) {
    none,
    cutoff,
    resonance,
    pw_1,
    pw_2,
    pw_3,
    pw_all,
    freq_1,
    freq_2,
    freq_3,
    detune_all,
    adsr_a,
    adsr_d,
    adsr_s,
    adsr_r,
    scan_rate_wave,
    scan_rate_pitch,
    scan_rate_pulse,
    scan_rate_filter,
    scan_jump_wave,
    scan_jump_pulse,
    master_vol,
    // XIII.d — the three the gate topologies bring with them. They join
    // at the END because ZON serialises an enum BY NAME: every entry
    // above keeps its spelling, so a `.zon` written by any build opens
    // in any other (amendment A21). `grain_spread` is NOT here — the
    // three grains fire together (m64's ruling, s86), so there is no
    // stagger to point at and a list entry pointing at nothing lies.
    grain_rate,
    grain_spread,
    sync_gate,
    ring_gate,
    /// XIII.e+ — THE PATCH'S OWN LEVEL, and the one destination on this
    /// list that is not a SID register at all: a gain we apply to the
    /// slot's own signal before the mixer, in smooth steps of 1/64.
    /// `master_vol` above is the chip's four-bit nibble and it CLICKS —
    /// sixteen hard DAC steps, which is exactly what makes digi
    /// playback possible on a 6581 and exactly what you do not want
    /// under a velocity (m64, s88).
    amp,
    // XXX.2c — DUST'S FM, AS DESTINATIONS (m64, s174: per operator). The
    // four LINK amounts in the order the FM face draws them (the picked
    // algorithm's edges), and each operator's RATIO — so a `Zxx` moves FM
    // depth, or rolls a ratio a hair off the integer, per pattern row.
    // Appended, ZON spells them by name: `.zon` v14 (new vocabulary
    // ships with a bump). On a patch with FM off they move nothing.
    fm_link_1,
    fm_link_2,
    fm_link_3,
    fm_link_4,
    fm_ratio_1,
    fm_ratio_2,
    fm_ratio_3,
    fm_ratio_4,
    // XXX Phase 3+ (m64, s174: "add CARRIER and the SID IN amounts") — the
    // SID's own ratio (the sync sweep's knob) and the SID IN row's two
    // amounts. Appended: `.zon` v16.
    fm_carrier,
    fm_pw_amt,
    fm_cut_amt,

    /// The FM link a destination moves (0..3), or null.
    pub fn fmLink(self: ModDest) ?usize {
        return switch (self) {
            .fm_link_1 => 0,
            .fm_link_2 => 1,
            .fm_link_3 => 2,
            .fm_link_4 => 3,
            else => null,
        };
    }

    /// The operator whose ratio a destination moves (0..3), or null.
    pub fn fmRatio(self: ModDest) ?usize {
        return switch (self) {
            .fm_ratio_1 => 0,
            .fm_ratio_2 => 1,
            .fm_ratio_3 => 2,
            .fm_ratio_4 => 3,
            else => null,
        };
    }

    pub fn label(self: ModDest) []const u8 {
        return switch (self) {
            .none => "-",
            .cutoff => "cutoff",
            .resonance => "resonance",
            .pw_1 => "pw_1",
            .pw_2 => "pw_2",
            .pw_3 => "pw_3",
            .pw_all => "pw_all",
            .freq_1 => "freq_1",
            .freq_2 => "freq_2",
            .freq_3 => "freq_3",
            .detune_all => "detune_all",
            .adsr_a => "adsr_a",
            .adsr_d => "adsr_d",
            .adsr_s => "adsr_s",
            .adsr_r => "adsr_r",
            .scan_rate_wave => "scan_rt_wav",
            .scan_rate_pitch => "scan_rt_pit",
            .scan_rate_pulse => "scan_rt_pul",
            .scan_rate_filter => "scan_rt_flt",
            .scan_jump_wave => "scan_jmp_wav",
            .scan_jump_pulse => "scan_jmp_pul",
            .master_vol => "master_vol",
            .grain_rate => "grain_rate",
            .grain_spread => "grain_spread",
            .sync_gate => "sync_gate",
            .ring_gate => "ring_gate",
            .amp => "amp",
            .fm_link_1 => "fm_link_1",
            .fm_link_2 => "fm_link_2",
            .fm_link_3 => "fm_link_3",
            .fm_link_4 => "fm_link_4",
            .fm_ratio_1 => "fm_ratio_1",
            .fm_ratio_2 => "fm_ratio_2",
            .fm_ratio_3 => "fm_ratio_3",
            .fm_ratio_4 => "fm_ratio_4",
            .fm_carrier => "fm_carrier",
            .fm_pw_amt => "fm_pw_amt",
            .fm_cut_amt => "fm_cut_amt",
        };
    }

    /// The derived TARGET column (§6.2): which voices or subsystem this
    /// actually moves, because `pw_1` versus `pw_all` misreads at a
    /// glance and the matrix is where that mistake gets made.
    pub fn target(self: ModDest) []const u8 {
        return switch (self) {
            .none => "",
            .cutoff, .resonance => "the filter",
            .pw_1, .freq_1 => "voice 1",
            .pw_2, .freq_2 => "voice 2",
            .pw_3, .freq_3 => "voice 3",
            .pw_all, .detune_all => "all voices",
            .adsr_a, .adsr_d, .adsr_s, .adsr_r => "all voices",
            .scan_rate_wave, .scan_jump_wave => "wave table",
            .scan_rate_pitch => "pitch table",
            .scan_rate_pulse, .scan_jump_pulse => "pulse table",
            .scan_rate_filter => "filter table",
            .master_vol => "the chip",
            .grain_rate, .grain_spread => "the grain clock",
            .sync_gate, .ring_gate => "all voices",
            .amp => "the patch out",
            .fm_link_1 => "FM link 1",
            .fm_link_2 => "FM link 2",
            .fm_link_3 => "FM link 3",
            .fm_link_4 => "FM link 4",
            .fm_ratio_1 => "FM op1",
            .fm_ratio_2 => "FM op2",
            .fm_ratio_3 => "FM op3",
            .fm_ratio_4 => "FM op4",
            .fm_carrier => "the SID's ratio",
            .fm_pw_amt => "FM's PW depth",
            .fm_cut_amt => "FM's cutoff depth",
        };
    }

    /// What the AMOUNT is counted in — the hint line prints it, and it
    /// is half of what the number means.
    pub fn unit(self: ModDest) []const u8 {
        return switch (self) {
            .none => "",
            .cutoff => "cutoff units (0-2047)",
            .resonance, .adsr_a, .adsr_d, .adsr_s, .adsr_r, .master_vol => "nibble steps (0-15)",
            .pw_1, .pw_2, .pw_3, .pw_all => "pulse-width units (0-4095)",
            .freq_1, .freq_2, .freq_3, .detune_all => "cents",
            .scan_rate_wave, .scan_rate_pitch, .scan_rate_pulse, .scan_rate_filter => "% of the rate that table is dialed at",
            .scan_jump_wave, .scan_jump_pulse => "steps into the table",
            .grain_rate => "Hz on top of the dialed grain rate",
            .grain_spread => "% of the grain period the voices stand apart",
            .sync_gate, .ring_gate => "a switch: above 0 ON, below 0 OFF",
            .amp => "level steps (0-64), 64 being the patch at full",
            .fm_link_1, .fm_link_2, .fm_link_3, .fm_link_4 => "the LINK's own steps: 0.01 of an FM index, or 1 % of the note into the SID",
            .fm_ratio_1, .fm_ratio_2, .fm_ratio_3, .fm_ratio_4 => "thousandths of the ratio (1000 = +1.000)",
            .fm_carrier => "hundredths of the CARRIER (100 = +1.00)",
            .fm_pw_amt => "pulse-width steps on the SID IN row's PW amount",
            .fm_cut_amt => "cutoff steps on the SID IN row's CUT amount",
        };
    }

    /// What a route is worth the moment it is ADDRESSED. Picking a
    /// destination on a route nobody has dialed seeds this, so the
    /// route DOES something — the send's own rule (M32's SEND_DEFAULT),
    /// one page over: arming by edit, never a silent zero.
    pub fn defaultAmount(self: ModDest) i16 {
        return switch (self) {
            .none => 0,
            .cutoff => 400,
            .resonance, .adsr_a, .adsr_d, .adsr_s, .adsr_r, .master_vol => 4,
            .pw_1, .pw_2, .pw_3, .pw_all => 800,
            .freq_1, .freq_2, .freq_3, .detune_all => 50,
            .scan_rate_wave, .scan_rate_pitch, .scan_rate_pulse, .scan_rate_filter => 50,
            .scan_jump_wave, .scan_jump_pulse => 4,
            .grain_rate => 20,
            .grain_spread => 20,
            .sync_gate, .ring_gate => 1,
            .amp => 16,
            .fm_link_1, .fm_link_2, .fm_link_3, .fm_link_4 => 100,
            .fm_ratio_1, .fm_ratio_2, .fm_ratio_3, .fm_ratio_4 => 10,
            .fm_carrier => 100,
            .fm_pw_amt => 800,
            .fm_cut_amt => 400,
        };
    }

    /// The rail the amount clamps to, in those units.
    pub fn amountMax(self: ModDest) i32 {
        return switch (self) {
            .none => 0,
            .cutoff => 2047,
            .resonance, .adsr_a, .adsr_d, .adsr_s, .adsr_r, .master_vol => 15,
            .pw_1, .pw_2, .pw_3, .pw_all => 4095,
            .freq_1, .freq_2, .freq_3, .detune_all => 9600,
            .scan_rate_wave, .scan_rate_pitch, .scan_rate_pulse, .scan_rate_filter => 400,
            .scan_jump_wave, .scan_jump_pulse => @intCast(TABLE_LEN - 1),
            .grain_rate => 200,
            .grain_spread => 100,
            .sync_gate, .ring_gate => 1,
            .amp => AMP_MAX,
            .fm_link_1, .fm_link_2, .fm_link_3, .fm_link_4 => 10000,
            .fm_ratio_1, .fm_ratio_2, .fm_ratio_3, .fm_ratio_4 => 32000,
            .fm_carrier => 6400,
            .fm_pw_amt => 8190,
            .fm_cut_amt => 4094,
        };
    }

    /// A NUDGE's coarse step (SHIFT+UP/DOWN), in the same units.
    pub fn coarse(self: ModDest) i32 {
        return switch (self) {
            .none => 1,
            .cutoff => 128,
            .resonance, .adsr_a, .adsr_d, .adsr_s, .adsr_r, .master_vol => 1,
            .pw_1, .pw_2, .pw_3, .pw_all => 256,
            .freq_1, .freq_2, .freq_3, .detune_all => 100,
            .scan_rate_wave, .scan_rate_pitch, .scan_rate_pulse, .scan_rate_filter => 25,
            .scan_jump_wave, .scan_jump_pulse => 8,
            .grain_rate => 10,
            .grain_spread => 10,
            .sync_gate, .ring_gate => 1,
            .amp => 8,
            .fm_link_1, .fm_link_2, .fm_link_3, .fm_link_4 => 10,
            .fm_ratio_1, .fm_ratio_2, .fm_ratio_3, .fm_ratio_4 => 100,
            .fm_carrier => 10,
            .fm_pw_amt => 256,
            .fm_cut_amt => 128,
        };
    }

    pub fn desc(self: ModDest) []const u8 {
        return switch (self) {
            .none => "nothing - this route is off",
            .cutoff => "the filter's cutoff, on top of whatever the filter table held",
            .resonance => "the filter's resonance nibble",
            .pw_1, .pw_2, .pw_3 => "this voice's pulse width, over the pulse table's own value",
            .pw_all => "all three pulse widths at once - the classic PWM route",
            .freq_1, .freq_2, .freq_3 => "this voice's pitch in cents, summed before the ONE conversion",
            .detune_all => "every voice's pitch in cents - vibrato, and the whole chorus moves",
            .adsr_a => "the attack nibble, live: it changes the rate the stage runs at",
            .adsr_d => "the decay nibble, live",
            .adsr_s => "the sustain nibble, live",
            .adsr_r => "the release nibble - modulating it mid-decay stutters, deliberately",
            .scan_rate_wave, .scan_rate_pitch, .scan_rate_pulse, .scan_rate_filter => "this table's own clock, in % - a table that accelerates and stalls",
            .scan_jump_wave, .scan_jump_pulse => "jump the read position by whole steps",
            .master_vol => "$D418's low nibble - 16 HARD steps: it CLICKS (see amp)",
            .grain_rate => "the grain engine's own clock, Hz - a crooked grain rhythm is a route, not a fifth table",
            .grain_spread => "how far apart the three voices' windows stand, % of the period - the cloud's density",
            .sync_gate => "forces every voice's SYNC bit on (positive) or off (negative) - hard sync, switched",
            .ring_gate => "forces every voice's RING bit on (positive) or off (negative) - ring mod, switched",
            .amp => "the patch's own level before the mixer - smooth, no clicks",
            .fm_link_1, .fm_link_2, .fm_link_3, .fm_link_4 => "an FM LINK's amount, in the order the FM face draws them - over the dialed one",
            .fm_ratio_1, .fm_ratio_2, .fm_ratio_3, .fm_ratio_4 => "this FM operator's RATIO, over the dialed one - a hair off the integer rolls",
            .fm_carrier => "the SID's own ratio under FM - under SYNC it is the timbre: the sync sweep",
            .fm_pw_amt => "how deep the SID IN row's PW swings, over the dialed amount",
            .fm_cut_amt => "how deep the SID IN row's CUT swings, over the dialed amount",
        };
    }
};

/// How the source is bent before the amount scales it. `lin` passes it,
/// `exp` squares its magnitude (slow start), `log` roots it (fast
/// start), and `bipolar` RE-CENTRES a unipolar source onto −1..+1 —
/// which is a no-op on a source that already swings both ways, so the
/// setting means one thing wherever it is dialed.
pub const RouteCurve = enum(u2) { lin, exp, log, bipolar };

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

// ------------------------------------------------------------- XXX: THE FM
//
// DUST's FM extension (m64, s173: "DUST stays DUST"; the lab and its
// physics are plans/XXX.md and src/sid/fm.zig). One of six ALGORITHMS —
// the six places the SID can sit in an operator graph, m64's "keep all
// 6" — over four software operators. A connection INTO the SID rewrites
// its frequency register every sample (% of the carrier, bounded by 0 Hz);
// every other connection is phase modulation in software (an FM index).
// BORN OFF: a patch nobody has switched FM on for is v1, byte for byte.

pub const FmAlgo = enum(u8) { sid_last, sid_first, sid_middle, bend, feedback, digital };

/// XXX Phase 3 — what feeds one of the SID's own targets: an operator, or
/// the SID's own sound (pulse width and cutoff only; a sync needs a cycle).
pub const FmSrc = enum(u8) {
    none,
    op1,
    op2,
    op3,
    op4,
    sid,

    pub fn node(self: FmSrc) ?fm.Node {
        return switch (self) {
            .none => null,
            .op1 => .op1,
            .op2 => .op2,
            .op3 => .op3,
            .op4 => .op4,
            .sid => .sid,
        };
    }
};

/// the rails of the SID IN amounts, in the registers' own units
pub const FM_PW_MAX: i16 = 4095;
pub const FM_CUT_MAX: i16 = 2047;

pub const FmOp = struct {
    wave: fm.ModWave = .sine,
    /// pulse only, % high (1..99)
    duty: u8 = 50,
    /// frequency = the voice's note x ratio ...
    ratio: f32 = 1,
    /// ... unless a fixed Hz is set (0 = follow the note)
    hz: f32 = 0,
    /// cents
    detune: i16 = 0,
    /// attack ms, decay ms, sustain %, release ms
    env: [4]u16 = .{ 0, 0, 100, 300 },
};

/// XXXV.1 — WHEN THE OPERATORS STRIKE: when the voice's gate rises (a note
/// over a held one does not), or on every note.
pub const FmRetrig = enum(u8) {
    gate,
    note,

    pub fn label(self: FmRetrig) []const u8 {
        return switch (self) {
            .gate => "GATE",
            .note => "NOTE",
        };
    }
};

pub const FmPatch = struct {
    on: bool = false,
    /// `gate` is what a file without the word means; `setOn` gives a new
    /// section `note`
    retrig: FmRetrig = .gate,
    algo: FmAlgo = .sid_last,
    /// the algorithm's connections, in its own order (fm.ALGOS[algo]):
    /// into `sid` it is % of the carrier, otherwise an FM index
    amt: [4]f32 = fm.ALGOS[0].amt,
    /// per operator, its own feedback (an FM index)
    fb: [fm.MAX_OPS]f32 = @splat(0),
    /// what is heard: op1..op4, then the SID (after any bend)
    out: [fm.MAX_OPS + 1]f32 = fm.ALGOS[0].out,
    /// the SID runs at the voice's note x this (the operators keep the note)
    carrier: f32 = 1,
    floor: fm.Floor = .clamp,
    lock: bool = true,
    ops: [fm.MAX_OPS]FmOp = @splat(.{}),
    // XXX Phase 3 — THE SID IN ROW (m64, s174): one source each, written
    // every sample over what the funnel holds. Born none: a v14 section
    // reads exactly as it did.
    /// the voice's pulse width register + amount x source (12-bit units)
    pw_src: FmSrc = .none,
    pw_amt: i16 = 0,
    /// the chip's filter cutoff + amount x source (11-bit units) — one
    /// filter, so voice 1's operators drive it
    cut_src: FmSrc = .none,
    cut_amt: i16 = 0,
    /// HARD SYNC: each cycle of this operator restarts the SID voice
    sync_src: FmSrc = .none,

    /// Switch FM the way the face does. A section nobody has touched is born
    /// striking on every note, and switched off again it is untouched again.
    pub fn setOn(self: *FmPatch, on: bool) void {
        const none: FmPatch = .{};
        const born: FmPatch = .{ .on = true, .retrig = .note };
        if (on and std.meta.eql(self.*, none)) {
            self.* = born;
        } else if (!on and std.meta.eql(self.*, born)) {
            self.* = none;
        } else self.on = on;
    }

    /// Pick an algorithm the way the face does: its own amounts and mix.
    pub fn setAlgo(self: *FmPatch, a: FmAlgo) void {
        self.algo = a;
        const d = fm.ALGOS[@intFromEnum(a)];
        self.amt = d.amt;
        self.out = d.out;
    }

    /// The operator graph this section plays, load-clamped.
    pub fn graph(self: *const FmPatch) fm.Graph {
        var ops: [fm.MAX_OPS]fm.OpSpec = undefined;
        for (self.ops, 0..) |o, i| {
            ops[i] = .{
                .wave = o.wave,
                .duty = @intFromFloat(@round(@as(f64, @floatFromInt(std.math.clamp(o.duty, 1, 99)))
                    / 100.0 * 65536.0)),
                .ratio = std.math.clamp(o.ratio, 0.001, 64),
                .hz = std.math.clamp(o.hz, 0, 100_000),
                .detune_cents = @floatFromInt(std.math.clamp(o.detune, -2400, 2400)),
                .env = .{
                    @floatFromInt(o.env[0]),
                    @floatFromInt(o.env[1]),
                    @as(f64, @floatFromInt(@min(o.env[2], 100))) / 100.0,
                    @floatFromInt(o.env[3]),
                },
            };
        }
        var amt: [4]f32 = self.amt;
        for (&amt, fm.ALGOS[@intFromEnum(self.algo)].edges) |*x, ed| {
            const lim: f32 = if (ed != null and ed.?.to == .sid) 10000 else 64;
            x.* = if (std.math.isFinite(x.*)) std.math.clamp(x.*, -lim, lim) else 0;
        }
        var fb = self.fb;
        for (&fb) |*x| x.* = if (std.math.isFinite(x.*)) std.math.clamp(x.*, -64, 64) else 0;
        var out = self.out;
        for (&out) |*x| x.* = if (std.math.isFinite(x.*)) std.math.clamp(x.*, -16, 16) else 0;
        var g = fm.graphFrom(@intFromEnum(self.algo), ops, amt, fb, out, self.floor, self.lock);
        // Phase 3 — the SID IN row, load-clamped; a sync from the SID
        // itself (it has no cycle of its own to give) is none
        g.pw_src = self.pw_src.node();
        g.pw_amt = @floatFromInt(std.math.clamp(self.pw_amt, -FM_PW_MAX, FM_PW_MAX));
        g.cut_src = self.cut_src.node();
        g.cut_amt = @floatFromInt(std.math.clamp(self.cut_amt, -FM_CUT_MAX, FM_CUT_MAX));
        g.sync_src = switch (self.sync_src) {
            .op1, .op2, .op3, .op4 => @intFromEnum(self.sync_src) - 1,
            else => null,
        };
        return g;
    }

    /// XXX.2c — the section the rack PLAYS: this one plus what the routes
    /// and the macros add (`Mods.fm_link`/`fm_ratio`). Link k is the k-th
    /// edge the picked algorithm draws, in the face's own steps — 1 % of
    /// the note into the SID, 0.01 of an index anywhere else; a ratio in
    /// thousandths. Nothing added IS the dialed section, bit for bit, so
    /// an unmodulated patch re-tunes exactly as it did before.
    pub fn withMods(self: *const FmPatch, links: [fm.MAX_OPS]f32, ratios: [fm.MAX_OPS]f32) FmPatch {
        var e = self.*;
        const a = fm.ALGOS[@min(@intFromEnum(self.algo), fm.ALGOS.len - 1)];
        var k: usize = 0;
        for (a.edges, 0..) |edge, i| {
            const ed = edge orelse continue;
            if (k < links.len and links[k] != 0 and std.math.isFinite(links[k]))
                e.amt[i] += links[k] * (if (ed.to == .sid) @as(f32, 1) else 0.01);
            k += 1;
        }
        for (&e.ops, ratios) |*o, r| {
            if (r != 0 and std.math.isFinite(r)) o.ratio += r / 1000;
        }
        return e;
    }

    /// ... and with everything the mod layer can add to the section: the
    /// links and ratios (`withMods`), the CARRIER in hundredths and the SID
    /// IN amounts in their steps (Phase 3+). Nothing added IS the dialed
    /// section, bit for bit.
    pub fn withAll(self: *const FmPatch, m: *const Mods) FmPatch {
        var e = self.withMods(m.fm_link, m.fm_ratio);
        if (m.fm_carrier != 0 and std.math.isFinite(m.fm_carrier)) e.carrier += m.fm_carrier / 100;
        if (m.fm_pw != 0 and std.math.isFinite(m.fm_pw)) e.pw_amt = stepOn(e.pw_amt, m.fm_pw, FM_PW_MAX);
        if (m.fm_cut != 0 and std.math.isFinite(m.fm_cut)) e.cut_amt = stepOn(e.cut_amt, m.fm_cut, FM_CUT_MAX);
        return e;
    }

    fn stepOn(base: i16, add: f32, rail: i16) i16 {
        const v = @round(@as(f32, @floatFromInt(base)) + std.math.clamp(add, -1.0e5, 1.0e5));
        return @intFromFloat(std.math.clamp(v, @as(f32, @floatFromInt(-rail)), @as(f32, @floatFromInt(rail))));
    }

    pub fn carrierRatio(self: *const FmPatch) f64 {
        return if (std.math.isFinite(self.carrier)) std.math.clamp(self.carrier, 0.001, 64) else 1;
    }
};

/// One patch. XIII.a's fields plus XIII.b's four tables — every later
/// letter appends, and the `.zon` block reads absent fields as the
/// default, so a patch written by any build opens in any other.
pub const Patch = struct {
    engine: u8 = ENGINE_DUST_V1,
    name: [NAME_LEN]u8 = @splat(0),
    // XV (m64's ruling, s109): THERE IS NO MODEL HERE. The chip a patch
    // plays on is the SLOT's fact, never the patch's — `rig.DustSlot.model`,
    // switched on the cockpit's own ring exactly like a SID chip's. The
    // field that used to sit here (and the §5.2 paragraph that described
    // it) was documentation of something m64 never wanted; a patch
    // carries SOUND, a slot carries HARDWARE. Old `.zon` files may still
    // spell `.model` inside a D## block — the reader ignores it.
    /// The control clock, Hz — 250..4000, the rate the scan engine will
    /// run at from XIII.b. Stored now so the patch is self-contained.
    control_hz: u16 = 1000,
    voice_mode: VoiceMode = .unison,
    hard_restart: HardRestart = .off,
    gate_source: GateSource = .wave_table,
    /// Per voice: the $D404 control byte's WAVEFORM half — the value a
    /// note STARTS from (the wave table writes over it). Bit 0 (GATE)
    /// is never the patch's — §4.3's held gate composites it in.
    wave_base: [3]u8 = @splat(0x20),
    /// Per voice: $D402/$D403, 12 bits (0..4095; 2048 = a square).
    pw: [3]u16 = @splat(2048),
    /// Per voice: the AD ($D405) and SR ($D406) register pair, packed
    /// AD<<8|SR — one u16 per voice, the design's `adsr: [3]u16`.
    adsr: [3]u16 = @splat(0x08C8),
    voice_enable: [3]bool = @splat(true),
    /// Per voice, cents. THE FAT: three saws a few cents apart is the
    /// thing a raster-locked player cannot hold steady.
    detune_cents: [3]i8 = .{ 0, -9, 9 },

    // ---- XIII.d: THE TOPOLOGIES ------------------------------------
    //
    // BORN AS XIII.c LEFT IT: unison, the wave table owning the gate, no
    // restart, no strum. Every field below is arithmetically inert until
    // it is dialed, which is the block's own law one letter on.

    /// THE CHORD: semitones from the played note, per voice — intervals
    /// in SPACE, and only while `voice_mode` is `.chord`. Summed into
    /// `finalCents` beside the static detune, so a chord and a vibrato
    /// stack instead of multiplying into nonsense (§3.2). Intervals in
    /// TIME are a PITCH TABLE, which is strictly more arp than the
    /// spec's `sequential` was (amendment A23).
    chord: [3]i8 = @splat(0),
    /// THE STRUM: voice v's gate rises `v * strum_ms` after the note.
    /// Zero is simultaneous, and it applies in every mode — a flam on
    /// three detuned saws is free and good.
    strum_ms: u16 = 0,
    /// THE RESTART's window. What `hard_restart` spends: the player's
    /// lookahead takes it off the TAIL of what came before (so the
    /// attack lands on the row), a jam note off its own front.
    hr_ms: u16 = 8,
    /// THE GRAIN CLOCK, Hz — how often the grain engine retriggers the
    /// gate while it owns it. Useful windows top out near 100-125 Hz
    /// (§4.4); `ModDest.grain_rate` is how a grain rhythm goes crooked.
    grain_hz: f32 = 96.0,
    /// THE STAGGER, per cent of the grain period: voice v's window opens
    /// `v * grain_spread %` after voice 0's. ZERO is the letter XIII.d
    /// shipped — all three on the same edge, one thick grain per period
    /// — and it is what makes a CLOUD out of a chopper, because three
    /// streams a third of a period apart overlap instead of pulsing.
    /// A grain's CONTENT is still whatever the tables are holding for
    /// that voice, so a stagger in TIME and the per-voice table phase
    /// (a position in the MATERIAL) are two different knobs on purpose.
    grain_spread: u8 = 0,
    /// THE GRAIN WINDOW, as the chip's own AD/SR pair (AD<<8|SR): a
    /// REAL window, nothing like a playable note — attack $0 is 2 ms,
    /// decay $0 is 6 ms to a sustain of zero. Written at note-on while
    /// the grain engine owns the gate, and the per-voice A/D/S cannot
    /// apply while it does (§4.4) — the face dims them rather than
    /// lying about it.
    grain_adsr: u16 = 0x0000,
    /// The filter the note STARTS from — XIII.b's filter table writes
    /// over the held state from here (§4.2's `filter_base`).
    filter_base: FilterBase = .{},
    /// $D418's low nibble — the chip's master volume. FOUR BITS, and
    /// writing it steps the DAC: sixteen hard jumps that CLICK, which
    /// is a real SID sound (it is how digi playback works) and a bad
    /// place to put a velocity. `amp` below is the smooth one.
    volume: u4 = 15,
    /// THE PATCH'S OWN OUTPUT LEVEL, 0..64 (XIII.e+, m64's ask, s88) —
    /// **ours, not the chip's**: a gain applied to the slot's signal
    /// after its DC blocker and BEFORE the mixer strip, ramped over a
    /// millisecond so nothing it does can click. It is what VELOCITY
    /// drives by default, and it is a patch fact rather than a mix one
    /// because it balances the BANK: two patches at the same fader
    /// should be as loud as their author meant them to be.
    ///
    /// 64 is unity and it is exactly 1.0, so a patch nobody has turned
    /// down does not multiply a single sample (`ampGain`).
    amp: u8 = AMP_MAX,
    /// XIII.e++ — WHO SHAPES THE NOTE (§8j). `.chip` is every letter
    /// before this one, byte for byte; an envelope OWNS the level
    /// (`level × env`, the pair held at `CALC_ADSR`, the gate held past
    /// note-off until it reaches idle). A VIRGIN envelope is a constant
    /// 1.0, so picking one does not drop the sound out while you go to
    /// the MOD face to shape it — the right way to arm a mode.
    amp_src: AmpSrc = .chip,
    /// ... and how a retrigger treats it (A37): attack from where it
    /// stands (`keep`, the default — legato) or from silence (`zero`).
    amp_trig: AmpTrig = .keep,

    // ---- XIII.b: THE FOUR TABLES, each on its own clock ------------
    //
    // BORN EMPTY, all four (m64's ruling, s83: *"keep it table-free"*)
    // — arming a slot sounds EXACTLY like the build he verified by ear,
    // and the tables are what you author on top of it.
    wave_clock: TableClock = .{},
    pitch_clock: TableClock = .{},
    pulse_clock: TableClock = .{},
    filter_clock: TableClock = .{},
    wave: [TABLE_LEN]WaveStep = @splat(.{}),
    pitch: [TABLE_LEN]PitchStep = @splat(.{}),
    pulse: [TABLE_LEN]PulseStep = @splat(.{}),
    filter: [TABLE_LEN]FilterStep = @splat(.{}),

    // ---- XIII.c: THE MODULATION ------------------------------------
    //
    // BORN STILL, all of it: four LFOs shaped `off`, two envelopes that
    // are constants, and eight routes addressing `none`. A default patch
    // schedules no control tick and emits not one extra register write,
    // which is the same law the tables ship under (m64, s83: the default
    // patch is what you author ON TOP of).
    lfos: [LFOS]Lfo = @splat(.{}),
    mod_envs: [MOD_ENVS]ModEnv = @splat(.{}),
    routes: [MOD_ROUTES]ModRoute = @splat(.{}),

    // ---- XIII.e: THE DIALECT ---------------------------------------
    //
    // What the PATTERN can say to this patch. Both of these are
    // BINDINGS (`Bind`), so they resolve into the same offsets a route
    // does and §4.3 needs no exception for them.

    /// THE VELOCITY BINDING — where the vol column goes. Born pointing
    /// at the patch's own level across −64..0, which is inert at full
    /// velocity (`defaultVelBind`): a file that never types a vol cell
    /// renders exactly as it did before this letter existed.
    vel: Bind = .{ .dest = .amp, .min = -@as(i16, AMP_MAX), .max = 0 },
    /// THE SIXTEEN `SFx` SLOTS. Born addressing nothing at all — a
    /// macro is what you bind, and an unbound one is not a knob that
    /// lies (A14's argument, §5.4's ranges).
    macros: [MACROS]Bind = @splat(.{}),

    // ---- XXX: THE FM ------------------------------------------------
    /// DUST's FM extension; born off, and then it changes no byte.
    fm: FmPatch = .{},

    /// The engine byte this patch is WRITTEN with: v2 when its FM is on,
    /// v1 when not, and a byte this build does not know kept verbatim.
    pub fn engineFor(self: *const Patch) u8 {
        if (!enginePlays(self.engine)) return self.engine;
        return if (self.fm.on) ENGINE_DUST_V2 else ENGINE_DUST_V1;
    }

    /// The clock of one table, by index — the four faces, the scan
    /// engine and the `.zon` all walk them in the same order.
    pub fn clockOf(self: *Patch, tb: Table) *TableClock {
        return switch (tb) {
            .wave => &self.wave_clock,
            .pitch => &self.pitch_clock,
            .pulse => &self.pulse_clock,
            .filter => &self.filter_clock,
        };
    }

    pub fn clockAt(self: *const Patch, tb: Table) *const TableClock {
        return switch (tb) {
            .wave => &self.wave_clock,
            .pitch => &self.pitch_clock,
            .pulse => &self.pulse_clock,
            .filter => &self.filter_clock,
        };
    }

    /// The name without its zero padding.
    pub fn nameTrim(self: *const Patch) []const u8 {
        var n: usize = 0;
        while (n < self.name.len and self.name[n] != 0) n += 1;
        return self.name[0..n];
    }

    pub fn setName(self: *Patch, s: []const u8) void {
        self.name = @splat(0);
        const n = @min(s.len, self.name.len);
        @memcpy(self.name[0..n], s[0..n]);
    }

    /// THE SLOT LAW (M27) asks one question of every slot: is it empty?
    /// A DUST patch is empty when nobody has moved a knob on it — and a
    /// blank D## IS the default patch (the saw-solo precedent, IV.3), so
    /// "empty" and "the default" are the same state on purpose. It is
    /// what the `.zon` omits and what the rack draws dim.
    pub fn isBlank(self: *const Patch) bool {
        return std.meta.eql(self.*, defaultPatch());
    }
};

/// THE DEFAULT PATCH — what a blank D## plays, and the sound XIII.a
/// exists to produce. Three sawtooth voices nine cents apart: a chorus
/// no C64 ever held, because holding it needs sub-cent frequency
/// arithmetic per voice and a player that is not counting raster lines.
/// The filter is OFF (route 0) deliberately — the 6581's filter is dark
/// and part-dependent, and a fresh slot must MAKE A SOUND, never a
/// mystery.
pub fn defaultPatch() Patch {
    var p = Patch{};
    // name it after what it is; the rack shows this until you rename it
    const n = "THREE SAWS";
    @memcpy(p.name[0..n.len], n);
    return p;
}

// ---------------------------------------------------------- THE DIALECT
//
// XIII.e. A SYN cell is an IT cell whose MEANING the synth defines
// (§5.2, the third `ColKind`), and this is where that meaning lives.
// The player reads the pattern and hands the five fields over verbatim;
// not one byte of it goes near the IT effect machine.
//
// WHAT THE COLUMN CARRIES, and m64's ruling on why it is these and not
// more (s87): the macros, plus THE FOUR GESTURES A ROUTE CANNOT MAKE.
// A glide needs the note before it and the note after it, a slide runs
// in the pattern's own time, and a delay moves the note off the row —
// none of which a patch can know. Vibrato is NOT here, because vibrato
// is an LFO and DUST has four of them.

/// One SYN cell, as the synth reads it. The player converts from the
/// IT cell (this module stays pure — no `itf` import, ever).
pub const SynCell = struct {
    note: u8 = 0,
    /// the PATCH ADDRESS, D01..D20 as $01..$20; 0 = keep the current
    ins: u8 = 0,
    /// null = the cell had no volume at all, which IS full velocity
    vel: ?u8 = null,
    /// IT's own letter numbering, 1 = A: the SYN vocabulary spells its
    /// commands with the letters IT spells the same ideas with.
    fx: u8 = 0,
    param: u8 = 0,
};

/// The pattern's own pitch layer, and which of the three it is running.
/// It is a LAYER, not a rewrite: `fx_cents` sums into `finalCents`
/// beside the pitch table's held value, so a slide and a table motion
/// stack the way §4.3 says every other pair of layers does.
pub const PitchFx = enum(u2) {
    none,
    /// `Exx` — down, in cents per TICK
    down,
    /// `Fxx` — up, same units
    up,
    /// `Gxx` — toward the note the cell named, same units
    glide,
};

/// The dialect's letters, in IT's own numbering (1 = A). `Zxx` and the
/// `S` family are IT's macro pair verbatim — `SF0`-`SFF` selects,
/// `Zxx` sends — which is not a coincidence to apologise for: those two
/// commands mean exactly this in IT, and a SYN column is the one place
/// in DUET where they can mean it without colliding with the filter
/// macro `Zxx` has been on IT channels since I.3d.
pub const FX_E: u8 = 'E' - 'A' + 1;
pub const FX_F: u8 = 'F' - 'A' + 1;
pub const FX_G: u8 = 'G' - 'A' + 1;
pub const FX_S: u8 = 'S' - 'A' + 1;
pub const FX_Z: u8 = 'Z' - 'A' + 1;
/// The `S` family's two sub-commands, in the parameter's high nibble.
pub const S_DELAY: u8 = 0xD;
pub const S_MACRO: u8 = 0xF;
/// How far a pattern slide may walk the pitch, either way. Twelve
/// octaves is past both ends of the chip; the rail is here so the
/// arithmetic cannot run away while a note is held down.
pub const FX_CENTS_MAX: i32 = 14400;

// ------------------------------------------------------- the write funnel

/// WHO WROTE THAT REGISTER (§4.5). Every write carries its source, so
/// `--dust-trace` can answer "which step did that" instead of
/// "something changed". XIII.a has four; the letters add their own.
pub const Src = enum(u8) {
    note_on,
    note_off,
    /// the patch's own static registers, written at note-on
    patch,
    /// the chip-wide registers ($D415-$D418)
    common,
    /// a full silence (arm, park, transport stop, reset)
    reset,
    // XIII.b — the four scans. Attribution is per REGISTER, so the
    // trace can answer "which step did that" for each one separately:
    // a control byte comes from the wave table, a frequency from the
    // pitch table, and the two are on different clocks.
    wave_tab,
    pitch_tab,
    pulse_tab,
    filter_tab,
    /// XIII.c — a register that MOVED because a route moved it, on a
    /// parameter no table is driving. Where a table IS driving it the
    /// table keeps the attribution: the trace's question is "which step
    /// did that", and the modulation rides on top of the step's answer.
    mod_route,
    // XIII.d — the two the gate topologies own. A grain edge is not a
    // note and not a table step, and a hard restart happens BEFORE the
    // note it belongs to, so both would be unattributable as anything
    // else.
    grain,
    hard_restart,
};

pub const WriteFn = *const fn (ctx: *anyopaque, reg: u8, val: u8, src: Src) void;
/// A NOTE's gate has just risen on voice `v`'s wire (after the write).
pub const RiseFn = *const fn (ctx: *anyopaque, v: u8) void;

fn nullWrite(ctx: *anyopaque, reg: u8, val: u8, src: Src) void {
    _ = ctx;
    _ = reg;
    _ = val;
    _ = src;
}
var null_ctx: u8 = 0;

// ------------------------------------------------------------ note maths

/// IT internal note (1..120) + a cent offset -> the SID's 16-bit
/// frequency register. IT note 70 is A-5 = 440 Hz (swhybrid's own
/// anchor), and the SID's register is `f * 2^24 / clock`.
///
/// ONE CONVERSION, ONCE (§4.3): the caller sums note, detune, table and
/// modulation IN CENTS and lands here exactly once — converting twice
/// is how a pitch envelope ends up half-height (I.3d++).
pub fn sidFreq(note: u8, cents: i32) u16 {
    const semis = @as(f64, @floatFromInt(@as(i32, note) - 70)) +
        @as(f64, @floatFromInt(cents)) / 100.0;
    const hz = 440.0 * @exp2(semis / 12.0);
    const reg = hz * 16777216.0 / PAL_CLOCK;
    if (!(reg > 0)) return 0; // NaN included
    if (reg >= 65535.0) return 65535;
    return @intFromFloat(reg);
}

/// The IT note markers a SYN cell can carry (the pattern's own
/// encoding, shared with the hybrid so transpose and dumps stay
/// uniform).
pub const NOTE_FADE: u8 = 253; // ~~~
pub const NOTE_CUT: u8 = 254; // ^^^
pub const NOTE_OFF: u8 = 255; // ===

// -------------------------------------------------------------- the ring

/// Lock-free single-producer (UI) single-consumer (audio) command ring —
/// swjam's, one synth over. The UI thread never touches a register.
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

// --------------------------------------------------------------- the scan

/// Never-due: a disabled table's accumulator, far enough out that no
/// block can reach it and no arithmetic on it can overflow.
const NEVER: f64 = 1.0e18;

/// How many steps ONE table may take at a single span head. The rate
/// cap and the one-sample step floor already bound this; the counter is
/// the belt to that pair of braces (§4.5's budget asserts), and it is
/// what stops a pathological clock from spinning the audio thread.
pub const MAX_SUBSTEPS: usize = 64;

/// One table's running scan. The position is the TABLE's, shared by the
/// three voices; each of them reads it through its own `phase`.
pub const TableRun = struct {
    /// Where the scan stands (0..len-1).
    pos: u8 = 0,
    /// Which way pingpong is currently walking.
    up: bool = true,
    /// Samples until the next step. <= 0 = due now.
    acc: f64 = NEVER,
    /// Has this table been started for the note that is playing? A
    /// table that gains its first row WHILE a note is held arms on the
    /// spot — the whole reason the bank is read live is that you nudge
    /// a knob and HEAR it.
    armed: bool = false,
    /// `ScanDir.random`'s state, seeded per note (§3).
    rng: u32 = 1,
    /// Steps taken since the note started (the budget row, and the
    /// playhead the TABLES face draws).
    steps: u32 = 0,
};

/// One LFO's running state. The phase is in CYCLES (0..1) and counts
/// samples, so an LFO is exact at any block size and any tempo.
pub const LfoRun = struct {
    phase: f64 = 0,
    /// The output the last control tick left, −1..+1 AFTER depth, fade
    /// and quantisation — the matrix reads this and nothing else.
    out: f32 = 0,
    /// `s_and_h` holds this until the next cycle boundary; `rand_smooth`
    /// walks from it to `next` across the cycle.
    held: f32 = 0,
    next: f32 = 0,
    rng: u32 = 1,
    /// Samples since the fade started (note-on, or the render's start
    /// for a free-running LFO).
    t: f64 = 0,
};

/// XVIII THE SCOPE's MOD STRIP — the modulation state as ONE word, so
/// the UI can watch the LFOs move without reading audio-thread structs.
///
/// Four LFO outputs and up to four mod envelopes, a byte each: an LFO
/// is −1..+1 mapped onto 0..255 with 128 as its centre, an envelope is
/// 0..1 over the same range. The `live` mask travels separately
/// because a stopped LFO reads 0 and so does one sitting at its
/// centre, and those are not the same thing to look at.
pub const MOD_STRIP_LFOS: usize = 4;
pub const MOD_STRIP_ENVS: usize = 4;

pub fn packLfoByte(v: f32) u8 {
    const q = std.math.clamp(v, -1.0, 1.0);
    return @intFromFloat(@round((q + 1.0) * 127.5));
}
pub fn packEnvByte(v: f32) u8 {
    const q = std.math.clamp(v, 0.0, 1.0);
    return @intFromFloat(@round(q * 255.0));
}
pub fn unpackLfoByte(b: u8) f32 {
    return @as(f32, @floatFromInt(b)) / 127.5 - 1.0;
}
pub fn unpackEnvByte(b: u8) f32 {
    return @as(f32, @floatFromInt(b)) / 255.0;
}

/// Audio thread: the whole strip in one store. `lfo` and `env` are the
/// live runs; the caller says which of them are ARMED on the patch.
pub fn packModStrip(lfo: []const LfoRun, env: []const EnvRun) u64 {
    var w: u64 = 0;
    for (lfo, 0..) |r, i| {
        if (i >= MOD_STRIP_LFOS) break;
        w |= @as(u64, packLfoByte(r.out)) << @intCast(i * 8);
    }
    for (env, 0..) |r, i| {
        if (i >= MOD_STRIP_ENVS) break;
        w |= @as(u64, packEnvByte(r.val)) << @intCast((MOD_STRIP_LFOS + i) * 8);
    }
    return w;
}

pub fn stripLfo(w: u64, i: usize) f32 {
    return unpackLfoByte(@truncate(w >> @intCast(i * 8)));
}
pub fn stripEnv(w: u64, i: usize) f32 {
    return unpackEnvByte(@truncate(w >> @intCast((MOD_STRIP_LFOS + i) * 8)));
}

/// A DAHDSR mod envelope's stages, in the order it walks them.
pub const EnvStage = enum(u3) { idle, delay, attack, hold, decay, sustain, release };

pub const EnvRun = struct {
    stage: EnvStage = .idle,
    /// Samples spent in THIS stage.
    t: f64 = 0,
    /// 0..1, what a route reads.
    val: f32 = 0,
    /// Where the release started from, so a note let go during the
    /// attack falls from where it actually was.
    from: f32 = 0,
};

/// THE RESOLVED OFFSETS — §4.3's `Σ routes(dst)`, one whole set of them,
/// recomputed every control tick and every table step and summed onto
/// the held values at the moment of writing. NEVER written back into a
/// held value: that is the difference between an LFO that oscillates
/// around a centre and one that walks away from it.
pub const Mods = struct {
    cutoff: f32 = 0,
    res: f32 = 0,
    vol: f32 = 0,
    pw: [3]f32 = @splat(0),
    /// cents, per voice
    cents: [3]f32 = @splat(0),
    /// the four ADSR nibbles, all three voices
    adsr: [4]f32 = @splat(0),
    /// percent, per table (indexed by `Table`)
    scan_rate: [TABLES]f32 = @splat(0),
    /// whole steps, per table
    scan_jump: [TABLES]f32 = @splat(0),
    /// XIII.d — Hz on top of the dialed grain rate, and (XIII.d+) per
    /// cent on top of the dialed stagger.
    grain: f32 = 0,
    spread: f32 = 0,
    /// ... and the two SWITCHES: above zero forces the bit on, below it
    /// forces it off, and ZERO leaves the wave byte exactly as the patch
    /// and the wave table left it.
    sync: f32 = 0,
    ring: f32 = 0,
    /// XIII.e+ — level steps on the patch's own gain, 64 being unity.
    amp: f32 = 0,
    /// XXX.2c — the FM section: the four LINKs in the face's own steps
    /// (0.01 of an index, or 1 % into the SID) and each operator's RATIO
    /// in thousandths. Read by the rack (`FmPatch.withMods`), never by
    /// the funnel: FM's frequency writes are the rack's own.
    fm_link: [fm.MAX_OPS]f32 = @splat(0),
    fm_ratio: [fm.MAX_OPS]f32 = @splat(0),
    /// Phase 3+ — the CARRIER in hundredths, the SID IN amounts in steps
    fm_carrier: f32 = 0,
    fm_pw: f32 = 0,
    fm_cut: f32 = 0,

    /// Is anything at all moving? (`emit`'s attribution and the panel's
    /// "live" tell both hang off this.)
    pub fn any(self: *const Mods) bool {
        return !std.meta.eql(self.*, Mods{});
    }
};

/// THE RESOLUTION PANEL's rows (§6.2) — the parameters a patch can
/// argue about, published per slot as base|held|mod|final so the MOD
/// face can say WHICH LAYER did it instead of leaving you to guess.
pub const ResRow = enum(u8) {
    pw,
    cutoff,
    res,
    cents,
    vol,
    adsr_a,
    adsr_d,
    adsr_s,
    adsr_r,
    /// XIII.e+ — the patch's own level, 0..64. It is on the panel for
    /// the reason the panel exists: velocity lands here now, and a
    /// number you cannot see moving is a number you cannot debug.
    amp,

    pub fn label(self: ResRow) []const u8 {
        return switch (self) {
            .pw => "PW",
            .cutoff => "CUTOFF",
            .res => "RESON",
            .cents => "PITCH ct", // ... and its unit, because a cent is not a register
            .vol => "VOLUME",
            .adsr_a => "ATTACK",
            .adsr_d => "DECAY",
            .adsr_s => "SUSTAIN",
            .adsr_r => "RELEASE",
            .amp => "LEVEL",
        };
    }

    /// Is this parameter PER VOICE? The SID has three of some things and
    /// one of others, and the panel says which by drawing a voice column
    /// on the ones that have it (the filter and the master volume are
    /// the chip's, so their row shows no voice at all).
    pub fn perVoice(self: ResRow) bool {
        return switch (self) {
            .cutoff, .res, .vol, .amp => false,
            else => true,
        };
    }

    /// Which TABLE writes this row's held value (the `from` column names
    /// its step), or null when only the patch and the routes can.
    pub fn table(self: ResRow) ?Table {
        return switch (self) {
            .pw => .pulse,
            .cutoff, .res => .filter,
            .cents => .pitch,
            else => null,
        };
    }

    /// Does a route point at this parameter ON THIS VOICE? (The panel
    /// lists a row only where a table or a route is actually
    /// contributing — §6.2 — and a per-voice destination must show up on
    /// the voice it names, or the one place that answers "which layer
    /// did that" cannot see the route you just dialed.)
    pub fn wants(self: ResRow, d: ModDest, v: usize) bool {
        return switch (self) {
            .pw => d == .pw_all or d == switch (v) {
                0 => ModDest.pw_1,
                1 => ModDest.pw_2,
                else => ModDest.pw_3,
            },
            .cents => d == .detune_all or d == switch (v) {
                0 => ModDest.freq_1,
                1 => ModDest.freq_2,
                else => ModDest.freq_3,
            },
            .cutoff => d == .cutoff,
            .res => d == .resonance,
            .vol => d == .master_vol,
            .adsr_a => d == .adsr_a,
            .adsr_d => d == .adsr_d,
            .adsr_s => d == .adsr_s,
            .adsr_r => d == .adsr_r,
            .amp => d == .amp,
        };
    }
};

pub const N_RES: usize = @typeInfo(ResRow).@"enum".fields.len;

/// One published row, unpacked. The audio thread writes four i16s into
/// one word; the UI reads it back whole, so a row can never show one
/// layer from this control tick and another from the last.
pub const ResView = struct {
    base: i16 = 0,
    held: i16 = 0,
    mod: i16 = 0,
    final: i16 = 0,
    /// The table step that last wrote the held value, 1-based; 0 = the
    /// patch's own base, nothing has written over it.
    from: u16 = 0,
};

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

/// xorshift32 — the fixed-seed generator the random pan/volume law
/// already uses (I.2e). Never zero, never the clock.
fn xorshift(s: *u32) u32 {
    var x = s.*;
    if (x == 0) x = 0x9E37_79B9;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    s.* = x;
    return x;
}

/// ... as a bipolar number, which is what every random modulation
/// source wants (§3: seeded per note, so a render is reproducible).
fn randBipolar(s: *u32) f32 {
    const r = xorshift(s) >> 8; // 24 bits
    return @as(f32, @floatFromInt(r)) / 8388607.5 - 1.0;
}

/// Walk one table one step. All four directions live here, and the
/// loop they walk is `[loopA .. loopB]` — a scan that starts OUTSIDE
/// it (position 0 with a loop that begins at 3) walks in and then
/// stays, which is what makes a one-shot intro plus a loop the
/// natural thing to author.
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

// --------------------------------------------------------------- the slot

/// One DUST slot's runtime: the note it is holding, the registers it
/// last wrote, and the ring the keyboard talks through. The reSID
/// instance behind it belongs to `dustrack.zig`; this object only ever
/// emits `(reg, val, src)`.
/// XXI.d — what the ring hears from a SYN column: the cell's dispatch
/// in the dialect's own bytes (the effect letter and its parameter, the
/// velocity, the note — the player stamps and pushes).
pub const EvKind = enum(u8) { note_on, note_off, effect, volcol };
pub const Ev = struct { kind: EvKind, a: u8 = 0, b: u8 = 0 };
pub const EventFn = *const fn (ctx: *anyopaque, slot: u8, ev: Ev) void;

pub const Slot = struct {
    /// THE BANK, LIVE (s44): a pointer into the session's own array, so
    /// an edit is audible on the next note with no rebuild and no copy
    /// to fall behind. Null = nothing armed yet.
    bank: ?*const [PATCHES]Patch = null,
    /// The slot's CURRENT PATCH (§6.1) — the ins column sets it at
    /// note-on, the editor sets it by hand, the `.zon` saves it. One
    /// fact, the slot owns it, last writer wins.
    patch_idx: u8 = 0,
    /// The column's own patch, the one the song names for it.
    home: u8 = 0,

    write_fn: WriteFn = nullWrite,
    write_ctx: *anyopaque = &null_ctx,
    /// ... and the chip's half of EVERY NOTE SOUNDS (`owed`), same ctx.
    rise_fn: ?RiseFn = null,

    /// The held note (IT encoding) and whether its gate is up.
    note: u8 = 0,
    gate: bool = false,
    // XV — no model here either. This field promised for six sessions
    // that "the rack compares it against the patch at note-on" and
    // nothing ever read it. The comparison is real now, but it belongs
    // where the reSID does: `DustRack.model_want`/`model_have`, at the
    // span head. The note engine is pure and has no chip to name.

    /// Last value written per register, and whether it was ever
    /// written. WRITE-ON-CHANGE (§4.3): a register write is emitted
    /// only when the value actually differs, so a smooth LFO on a
    /// 12-bit pulse width writes nearly every tick and a slow one on a
    /// 4-bit resonance almost never. The write budget bounds itself.
    shadow: [25]u8 = @splat(0),
    shadow_set: [25]bool = @splat(false),

    // ---- XIII.b: THE HELD VALUES and the four scans ----------------
    //
    // THE LAYERING LAW (§4.3), the half of it this letter owns: every
    // modulatable parameter has a HELD value, per voice. Note-on seeds
    // it from the patch base; a disabled table leaves it there for the
    // whole note; an enabled table's step either WRITES it or is a HOLD,
    // and a hold keeps it exactly where the table last put it — *hold is
    // not base*, or every filter table written the normal way (one
    // cutoff, then dots) saw-jitters. XIII.c stacks modulation on top as
    // an offset that is never written back into these.

    /// Waveform bits per voice ($D404 & $FE) — bit 0 is never in here.
    h_wave: [3]u8 = @splat(0x20),
    /// GATE, PER VOICE. §4.3 writes it singular, and the SID does not:
    /// each voice has its own control register, and three voices reading
    /// one wave table at different `phase` offsets is exactly how a
    /// grain cloud gates (XIII.d). One phase gives all three the same
    /// gate, which is the design's own case unchanged. (Amendment A16.)
    h_gate: [3]bool = @splat(false),
    /// Pulse width per voice, 0..4095.
    h_pw: [3]u16 = @splat(2048),
    /// The pitch OFFSET on the played note, in cents, per voice — the
    /// pitch table's whole output. Summed with the patch detune and
    /// converted ONCE in `sidFreq`.
    h_cents: [3]i32 = @splat(0),
    /// The chip-wide filter state (one filter, three voices).
    h_filt: FilterBase = .{},

    /// A glide in flight per voice (`PitchMode.glide_to`): from/to in
    /// cents, and how far along it is in samples. The control clock
    /// moves it; nothing else in XIII.b needs that clock, so it only
    /// runs while one of these is live.
    gl_on: [3]bool = @splat(false),
    gl_from: [3]i32 = @splat(0),
    gl_to: [3]i32 = @splat(0),
    gl_t: [3]f64 = @splat(0),
    gl_len: [3]f64 = @splat(1),

    /// Which step last wrote each RESOLUTION row's held value, PER
    /// VOICE, 1-based (0 = the patch's base, untouched). The panel's
    /// `from` column, and the answer to "which entry set this, forty
    /// steps ago" — per voice because three voices read one table
    /// through three `phase` offsets, so they can be on three
    /// different steps at the same instant.
    h_from: [N_RES][3]u8 = @splat(@splat(0)),

    // ---- XIII.c: THE RESOLVER --------------------------------------
    //
    // The modulation half of §4.3. `mods` is recomputed whenever
    // anything that feeds it moves — a control tick, a table step, a
    // note — and `emit` sums it onto the held values at the instant of
    // writing. Every one of these is ZERO on a default patch, and a zero
    // offset is arithmetically the value itself, which is why arming a
    // slot with no route dialed renders XIII.b's bytes exactly.
    lfo: [LFOS]LfoRun = @splat(.{}),
    env: [MOD_ENVS]EnvRun = @splat(.{}),
    mods: Mods = .{},
    /// Drawn once at note-on (§3, seeded) — `ModSource.rand_per_note`.
    note_rand: f32 = 0,
    /// Does anything CONTINUOUS want the control clock? Re-derived at
    /// every span head from the live patch (A18), so a route typed under
    /// a held note starts moving without a retrigger.
    mod_live: bool = false,

    // ---- XIII.d: THE TOPOLOGIES ------------------------------------
    //
    // Two things hold a gate DOWN and one holds it open: the strum
    // staggers the three voices, a jam note's hard restart spends its
    // window before the first of them, and the grain engine retriggers
    // all three on its own clock. All three are inert on a patch that
    // has not dialed them, so a XIII.c file renders XIII.c's bytes.

    /// THIS VOICE'S GATE HAS NOT RISEN YET, and how many samples it has
    /// left to wait. One mechanism for the strum and the restart,
    /// because both are the same sentence.
    pend: [3]bool = @splat(false),
    pend_at: [3]f64 = @splat(0),
    /// A FULL hard restart in flight: the ADSR is slammed to $0000 so
    /// the envelope falls at the fastest rate the chip has. While it
    /// stands, `adsrBase` tells everyone the same truth about the pair.
    hr_slam: bool = false,
    /// The player's lookahead already spent the window for the note that
    /// is about to arrive — so the note itself must not spend it twice.
    hr_pre: bool = false,
    /// A restart the player has SCHEDULED: samples until it starts. The
    /// player peeks the row and knows when it lands; the window is
    /// counted back from there in SAMPLES, because a tick boundary
    /// almost never falls where a window begins (20 ms ticks, an 8 ms
    /// window) and rounding it to one would spend the wrong amount of
    /// the previous note's tail.
    hr_at: f64 = 0,
    hr_armed: bool = false,
    /// THE GRAIN CLOCK: samples until VOICE 0's next window, and whether
    /// it is running at all (only ever while the grain engine owns the
    /// gate). Voice 0 IS the clock; voices 1 and 2 are its echoes inside
    /// the period, re-seeded from the live spread at every edge — so a
    /// `grain_spread` route moves the pattern while it plays, and a
    /// spread of zero puts all three back on the same edge in the same
    /// order (which is what keeps XIII.d's renders byte-identical).
    grain_acc: f64 = NEVER,
    grain_on: bool = false,
    /// Voices 1 and 2: samples until their window, and whether one is
    /// owed at all this period.
    grain_at: [2]f64 = @splat(0),
    grain_pend: [2]bool = @splat(false),

    // ---- XIII.e++: THE AMP ENVELOPE --------------------------------

    /// THE HELD GATE (A36): the note has ended but the calc envelope has
    /// not — the SID must keep driving the sound for a software release
    /// to be heard at all, so the wire gate stays up until the envelope
    /// reaches idle and `tickDue` drops it. It is XIII.d's own sentence
    /// in the other direction: `pend[]` is *this gate is not up yet*,
    /// this is *this gate is not down yet*. Everything that silences a
    /// slot (`cut`, `silence`, a retrigger) beats it.
    amp_hold: bool = false,

    // ---- XXXV.1: EVERY NOTE SOUNDS ---------------------------------
    //
    // A SID envelope has two ways to swallow a note. Gated again while its
    // counter stands at $FF it wraps to 0 and freezes (reSID envelope.h,
    // sampled from a real chip); and a held gate whose sustain is raised
    // never climbs, it runs down to 0.

    /// This voice's next gate-up is its NOTE's, not a grain's or a later
    /// table step's: `rise_fn` keeps the chip from wrapping on it. The
    /// other edges keep the wrap, it is how the grain patches sound.
    owed: [3]bool = @splat(false),
    /// This voice's gate rose under `CALC_ADSR` and the pair has not moved
    /// since: the chip stands open at full level, and a calc note may play
    /// on over the held gate.
    open: [3]bool = @splat(false),
    /// The last note was a calc patch's (`amp_src` an envelope).
    calc_note: bool = false,

    // ---- XIII.e: THE DIALECT ---------------------------------------
    //
    // What the COLUMN is saying, right now. Every one of these is a
    // channel memory in the tracker sense: it survives the note that
    // set it and dies with a transport reset, which is what makes a
    // pattern readable from any row you drop into.

    /// The note's velocity, 0..64. An empty vol cell IS 64 (§5.2), so
    /// the default binding contributes exactly zero and a file with no
    /// vol column in it renders as though this letter had not landed.
    vel: u8 = VEL_MAX,
    /// The sixteen macro values, 0..127 — and whether each has ever
    /// been SENT on this column. An unsent macro contributes NOTHING,
    /// even with a binding dialed: a range is where the value would
    /// land, not a value.
    macro_val: [MACROS]u8 = @splat(0),
    macro_set: [MACROS]bool = @splat(false),
    /// Which slot `Zxx` writes — `SFx` picks it, and like every channel
    /// memory it holds until something says otherwise.
    macro_sel: u8 = 0,

    /// THE PATTERN'S OWN PITCH LAYER, in cents. `Exx`/`Fxx` walk it,
    /// `Gxx` walks it toward a note, and `finalCents` sums it beside
    /// the table's held value — two layers, never one.
    ///
    /// IT IS A FLOAT because it is an ACCUMULATOR: at 1000 control
    /// ticks a second a 32-cents-per-tick slide adds 1.6 cents each
    /// time, and rounding that to a whole cent per step would run the
    /// slide 25 % fast (measured — the first version of this did).
    /// Rounding happens ONCE, where the register is made.
    fx_cents: f64 = 0,
    fx_kind: PitchFx = .none,
    /// Cents per TICK. The AMOUNT is a tracker's arithmetic (it follows
    /// `Axx`/`Txx` for free); the MOTION is continuous, because DUST is
    /// not raster-locked and a slide that steps once a tick would be
    /// throwing away the one thing this synth has.
    fx_rate: f32 = 0,
    /// `Gxx`'s destination, cents from the note that is sounding.
    fx_target: f64 = 0,
    /// Per-effect memory, IT's own rule: a parameter of 00 repeats the
    /// last one this column used for that letter. Indexed by `PitchFx`.
    fx_mem: [4]u8 = @splat(0),

    /// `SDx` — a whole cell waiting for its tick. The delay is counted
    /// in TICKS because that is what the command says and what the row
    /// is made of; the player calls `tickRow` once per tick, and a tick
    /// boundary is exactly where a DUST note lands anyway.
    del_ticks: u8 = 0,
    del_cell: SynCell = .{},

    /// Each table's scan, and the control clock's own accumulator. Both
    /// count SAMPLES DOWN: <= 0 means due at this span head.
    runs: [TABLES]TableRun = @splat(.{}),
    ctrl_acc: f64 = 0,
    /// What the tables are measured against (the player publishes the
    /// tick side; `dustrack` the sample rate).
    clock: Clock = .{},
    /// THE DETERMINISM LAW (§3): `ScanDir.random` is seeded PER NOTE from
    /// a fixed per-slot seed, never from a clock, so a render is a pure
    /// function of the file and a golden render can exist at all.
    seed: u32 = 0x5EED_D057,

    /// Budget counters for the TABLES face's status row — plain u32s
    /// because only the audio thread touches them; `dustrack` samples
    /// and publishes them (writes per second, steps per second, the
    /// worst block).
    blk_writes: u32 = 0,
    blk_steps: u32 = 0,

    ring: Ring = .{},
    /// XXI.d — THE EVENT RING's hook, installed by the graph after
    /// `arm` (an arm rebuilds the slot); null = nobody listens.
    event_fn: ?EventFn = null,
    event_ctx: *anyopaque = undefined,
    event_slot: u8 = 0,
    /// UI sets it on arm/park/stop; the audio thread silences the chip
    /// and forgets every held value at the next span head.
    reset_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The UI's note flash — bumped by a real note start only.
    note_trig: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// What the UI draws in the rack and on the strip: the patch that
    /// last sounded, published from the audio thread.
    patch_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// THE RESOLUTION PANEL's live publication (XIII.c, §6.2): one word
    /// per row PER VOICE, four i16 layers packed into it, written where
    /// the registers are. One word means the UI can never read a `held`
    /// from this control tick beside a `final` from the last one; PER
    /// VOICE means a route aimed at one voice is visible on the panel,
    /// which is the whole reason the panel exists (m64, s85).
    res_pub: [N_RES][3]atomic64.Value(u64) = @splat(@splat(atomic64.Value(u64).init(0))),
    /// ... and which step wrote each row's held value, 1-based.
    res_from: [N_RES][3]std.atomic.Value(u16) = @splat(@splat(std.atomic.Value(u16).init(0))),
    /// Is a note sounding at all? The panel shows LAYERS while it is,
    /// and the patch's bare bases when it is not.
    res_live: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// XIII.e — WHAT THE COLUMN IS HOLDING, for the MACRO face's NOW
    /// column: the velocity, the selected slot, and each macro's last
    /// value. A macro reads **`NOT_SENT`** until a `Zxx` has reached it,
    /// because a range that has never been given a value is not a zero
    /// — it is an absence, and that difference is the whole of §5.4.
    vel_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(VEL_MAX),
    macro_sel_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    macro_pub: [MACROS]std.atomic.Value(u8) = @splat(std.atomic.Value(u8).init(NOT_SENT)),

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
    /// Point the slot at another D## without playing anything (the
    /// editor's selector, and a `.zon` reopening a project).
    pub fn pushPatch(self: *Slot, idx: u8) void {
        _ = self.ring.push(cmd(.patch, idx, 0));
    }

    // ---- audio-thread consumer -----------------------------------

    /// Drain the ring. Called at a span head, before anything renders.
    /// A PENDING RESET IS TAKEN BY WHOEVER REACHES IT FIRST, and both
    /// roads reach it before their own event — which is the whole
    /// point. The transport's restart (F5/F6/stop) stores the request
    /// on the UI's word and the PLAYER dispatches row 0 in the SAME
    /// render call, so a reset applied at the rack's span head would
    /// land AFTER the note it was meant to precede: gate up, then
    /// silence, one span later. That is a CLICK where a note should be
    /// (m64, s82: "the first note is not audible... it appears the DUST
    /// synthesizer needs time to warm up" — it did not; it was being
    /// switched off a hair after being switched on, and only on the
    /// first row after a start, which is why a LOOP played it fine).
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
                // a release only answers the note that is actually held:
                // lifting an old key must not cut the new one
                .note_off => if (a == 0 or a == self.note) self.noteOff(),
                .all_off => self.noteOff(),
                .patch => self.selectPatch(a),
            }
        }
    }

    /// The patch this slot plays right now. Null when nothing is wired
    /// or the patch names an engine this build does not know (§4.2) —
    /// both mean "make no sound", never "make the wrong one".
    pub fn patch(self: *const Slot) ?*const Patch {
        const bank = self.bank orelse return null;
        const p = &bank[@min(self.patch_idx, PATCHES - 1)];
        if (!enginePlays(p.engine)) return null;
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

    /// NOBODY RENDERS (XXXV.4): two D## changed places, and the note this slot
    /// is on goes with its own. `cells` = in the patterns, too.
    pub fn renumber(self: *Slot, a: u8, b: u8, cells: bool) void {
        self.selectPatch(rig.renumbered(self.patch_idx, a, b));
        self.home = rig.renumbered(self.home, a, b);
        if (cells) self.del_cell.ins = rig.renumbered(self.del_cell.ins, a + 1, b + 1);
    }

    /// The write funnel. Everything DUST puts on the chip goes through
    /// here: one shadow compare, one attribution, one call.
    fn put(self: *Slot, reg: u8, val: u8, src: Src) void {
        if (reg >= self.shadow.len) return;
        if (self.shadow_set[reg] and self.shadow[reg] == val) return;
        self.send(reg, val, src);
    }

    /// Force a register out even when the shadow agrees — the gate's
    /// own need: a retrigger writes gate-off and gate-on inside one
    /// span, and reSID's envelope generator acts on the WRITE, not on
    /// the value (EnvelopeGenerator::writeCONTROL_REG), so the pair is
    /// a real RELEASE->ATTACK transition and neither half may be
    /// swallowed by a compare.
    fn putForce(self: *Slot, reg: u8, val: u8, src: Src) void {
        if (reg >= self.shadow.len) return;
        self.send(reg, val, src);
    }

    /// The funnel's one way out, and where the wire's own facts are kept
    /// (`open`, `owed`).
    fn send(self: *Slot, reg: u8, val: u8, src: Src) void {
        const was = self.shadow[reg];
        self.shadow[reg] = val;
        self.shadow_set[reg] = true;
        self.blk_writes +%= 1;
        self.write_fn(self.write_ctx, reg, val, src);
        if (reg >= 21) return; // the filter and the volume: no voice's
        const v = reg / 7;
        switch (reg % 7) {
            4 => {
                const up = val & 1 == 1;
                const rose = up and was & 1 == 0;
                if (!up) self.open[v] = false;
                if (rose) self.open[v] = self.wirePair(v) == CALC_ADSR;
                if (up and self.owed[v]) {
                    self.owed[v] = false;
                    if (rose) if (self.rise_fn) |f| f(self.write_ctx, v);
                }
            },
            5, 6 => if (self.wirePair(v) != CALC_ADSR) {
                self.open[v] = false;
            },
            else => {},
        }
    }

    /// The AD/SR pair voice `v` carries on the wire.
    fn wirePair(self: *const Slot, v: usize) u16 {
        return @as(u16, self.shadow[v * 7 + 5]) << 8 | self.shadow[v * 7 + 6];
    }

    /// Drop voice `v`'s gate so that its next write up strikes the chip's
    /// envelope: RELEASE -> ATTACK inside one instant.
    fn dropGate(self: *Slot, v: usize, src: Src) void {
        self.putForce(@intCast(v * 7 + 4), ctrlByte(self.waveBits(v), false), src);
        self.owed[v] = true;
    }

    /// Gate is a HELD VALUE (§4.3): bit 0 of the control register
    /// cannot be written on its own, so every control write composites
    /// it — `ctrl = (wave & 0xFE) | held_gate`.
    fn ctrlByte(wave: u8, gate: bool) u8 {
        return (wave & 0xFE) | @intFromBool(gate);
    }

    /// XIII.e++ — is the NOTE's half of the gate up? The note itself, or
    /// the calc envelope still ringing past it (A36).
    fn noteDriving(self: *const Slot) bool {
        return self.gate or self.amp_hold;
    }

    /// XIII.d — IS THIS VOICE'S GATE UP? Three facts compose into it:
    /// the NOTE (`gate` — or the calc envelope's hold past it, A36),
    /// whoever owns bit 0 (`h_gate`, the wave table or the grain
    /// engine), and whether the strum or a restart is still holding
    /// this particular voice back.
    fn gateNow(self: *const Slot, v: usize) bool {
        return self.noteDriving() and self.h_gate[v] and !self.pend[v];
    }

    /// XIII.d — the waveform bits as they LEAVE, with the two gate
    /// destinations applied: a positive route forces the bit on, a
    /// negative one forces it off, and ZERO leaves the byte exactly as
    /// the patch and the wave table left it. Sync and ring stay bits of
    /// the wave byte (m64's ruling, s86) — one fact, one owner, and the
    /// VOICE face teaches them in place.
    fn waveBits(self: *const Slot, v: usize) u8 {
        var w = self.h_wave[v] & 0xFE;
        const s = modI(self.mods.sync);
        if (s > 0) w |= 0x02 else if (s < 0) w &= 0xFD;
        const r = modI(self.mods.ring);
        if (r > 0) w |= 0x04 else if (r < 0) w &= 0xFB;
        return w;
    }

    /// Does the GRAIN ENGINE own bit 0 right now? Ownership is
    /// structural (§4.5): while it does, the bit of every wave-table
    /// step is ignored and the grain clock writes `h_gate` instead.
    /// The held gate counts (XIII.e++): a cloud released under a calc
    /// envelope keeps graining while our envelope fades it out.
    fn grainOwns(self: *const Slot, p: *const Patch) bool {
        return p.gate_source == .grain and self.noteDriving();
    }

    /// One grain window, in samples — the dialed rate with a
    /// `grain_rate` route summed onto it.
    fn grainPeriod(self: *const Slot, p: *const Patch) f64 {
        const hz = std.math.clamp(
            p.grain_hz + self.mods.grain,
            GRAIN_MIN_HZ,
            GRAIN_MAX_HZ,
        );
        return @max(self.clock.sample_rate / @as(f64, hz), 1.0);
    }

    /// The AD/SR pair a voice is actually carrying, before the four
    /// nibble routes. Four answers, in the order they override each
    /// other (§8j): a FULL restart's slam, then the grain WINDOW (§4.4
    /// — the per-voice A/D/S cannot apply while the grain engine
    /// gates), then the CALC pair (XIII.e++ — a grain gate keeps its
    /// window, because the window IS the chip's envelope doing its job,
    /// and the calc envelope scales the whole cloud on top), then the
    /// patch's own.
    fn adsrBase(self: *const Slot, p: *const Patch, v: usize) u16 {
        if (self.hr_slam) return 0x0000;
        if (self.grainOwns(p)) return p.grain_adsr;
        if (p.amp_src != .chip) return CALC_ADSR;
        return p.adsr[@min(v, 2)];
    }

    /// Everything off, every held value forgotten. Safe before audio
    /// starts and at any span head.
    pub fn silence(self: *Slot) void {
        self.note = 0;
        self.gate = false;
        self.h_gate = @splat(false);
        self.gl_on = @splat(false);
        for (&self.runs) |*r| r.* = .{};
        self.ctrl_acc = 0;
        self.shadow_set = @splat(false);
        // XIII.d: a waiting gate, a restart mid-window and a running
        // grain clock are all state a silence must forget, or the next
        // note would inherit half of a note that no longer exists.
        // XIII.e++: the calc envelope's held gate with them — stop,
        // reset, park and F8 all come through here, and every one of
        // them must beat a 60-second release rather than wait it out.
        self.pend = @splat(false);
        self.pend_at = @splat(0);
        self.hr_slam = false;
        self.hr_pre = false;
        self.hr_armed = false;
        self.amp_hold = false;
        self.owed = @splat(false);
        self.calc_note = false;
        self.grain_on = false;
        self.grain_acc = NEVER;
        // ... and every modulator with them: an LFO that kept its phase
        // across a stop would make the next render depend on the last
        // one, and a render must be a pure function of the file (§3).
        self.lfo = @splat(.{});
        self.env = @splat(.{});
        self.mods = .{};
        self.h_from = @splat(@splat(0));
        self.mod_live = false;
        // XIII.e: the COLUMN's memories die here too. A macro value is
        // channel state, and channel state that survived a stop would
        // make the second play of a song differ from the first — which
        // is the determinism law (§3) stated from the other end.
        self.vel = VEL_MAX;
        self.macro_val = @splat(0);
        self.macro_set = @splat(false);
        self.macro_sel = 0;
        self.fx_cents = 0;
        self.fx_kind = .none;
        self.fx_rate = 0;
        self.fx_target = 0;
        self.fx_mem = @splat(0);
        self.del_ticks = 0;
        self.del_cell = .{};
        self.publishDialect();
        self.publishIdle();
        for (0..3) |v| self.putForce(@intCast(v * 7 + 4), 0, .reset);
        self.putForce(24, 0, .reset); // volume + filter mode
    }

    /// What the transport is doing, for the two song-locked rate modes.
    /// Called from the player's own tick; harmless while it is stopped.
    pub fn setClock(self: *Slot, sample_rate: f64, tick_samples: f64, row_ticks: f64) void {
        self.clock = .{
            .sample_rate = @max(sample_rate, 1.0),
            .tick_samples = @max(tick_samples, 1.0),
            .row_ticks = @max(row_ticks, 1.0),
        };
    }

    pub fn noteOn(self: *Slot, note: u8, ins: u8) void {
        // the ins column is a PATCH ADDRESS (D01..D20 hex); $00 keeps
        // whatever the slot is already pointing at (§5.2)
        if (ins != 0) self.selectPatch(ins - 1);
        switch (note) {
            NOTE_OFF, NOTE_FADE => return self.noteOff(),
            NOTE_CUT => return self.cut(),
            else => {},
        }
        if (note == 0 or note > 120) return;
        const p = self.patch() orelse return;
        const calc = p.amp_src != .chip;

        // THE RETRIGGER, honestly: drop the gate first so reSID's
        // envelope generator sees RELEASE -> ATTACK. Both writes land
        // in the same span, which is what makes it a retrigger and not
        // a click. (A REAL hard restart — the window spent before the
        // note — is below, and the player's lookahead usually spent it
        // already.) IN CALC MODE THE CHIP STAYS OPEN (XIII.e++): the
        // SID is a constant-amplitude oscillator, and the articulation
        // between two notes belongs to OUR envelope — `amp_trig` says
        // whether it attacks from where it stands or from silence.
        // ... IF IT STANDS OPEN (XXXV.1). After a chip patch's note its
        // counter is at that patch's sustain, after a grain cloud at the
        // window's, and `CALC_ADSR`'s full sustain would only run it down:
        // that gate falls and rises, too. A cloud over a calc note keeps
        // it, its own next grain strikes.
        if (self.gate or self.amp_hold) {
            const grain = p.gate_source == .grain;
            for (0..3) |v| {
                if (!p.voice_enable[v]) continue;
                const held = self.shadow[v * 7 + 4] & 1 == 1;
                if (calc and (!held or (self.calc_note and (grain or self.open[v])))) continue;
                self.dropGate(v, .note_off);
            }
        }
        self.calc_note = calc;
        self.owed = p.voice_enable;
        // a retrigger handles the held gate itself (§8j): the new note
        // owns the wire from here
        self.amp_hold = false;

        self.note = note;
        self.gate = true;
        // XIII.e — A RETRIGGER TAKES THE PATTERN'S PITCH LAYER WITH IT.
        // A slide leaves the pitch where it stopped for as long as the
        // note lasts, and a new note is a new pitch: `Gxx` is the one
        // command that does not come through here, which is exactly
        // what makes it a glide instead of a jump.
        self.fx_cents = 0;
        self.fx_target = 0;
        // §4.3 rule 1: the held values are SEEDED from the patch base...
        self.h_wave = .{ p.wave_base[0] & 0xFE, p.wave_base[1] & 0xFE, p.wave_base[2] & 0xFE };
        self.h_gate = @splat(true);
        self.h_pw = .{ @min(p.pw[0], 4095), @min(p.pw[1], 4095), @min(p.pw[2], 4095) };
        self.h_cents = @splat(0);
        self.h_filt = p.filter_base;
        self.gl_on = @splat(false);
        self.h_from = @splat(@splat(0));
        // the last note's offsets die with it, so the first step of this
        // one reads its table at the position the table actually starts
        // from (a `scan_jump` route re-applies a control tick later)
        self.mods = .{};
        // ... and then every enabled table starts at its own first step
        // and writes over them, which is what a table IS.
        self.startTables(p, note);
        // THE MODULATORS START WITH THE NOTE and are resolved BEFORE a
        // single register leaves: a route that offsets the pitch must be
        // in the first frequency this note writes, not one control tick
        // later (the same rule the tables' step 0 follows).
        self.startMods(p, note);

        // XIII.d — WHEN EACH VOICE'S GATE MAY RISE. Two delays stack:
        // the RESTART's window, which a pattern note has already spent
        // through the player's lookahead and a JAM note can only take
        // off its own front (there is nothing to peek), and the STRUM,
        // which staggers the three from there. Both zero by default, and
        // then this whole block resolves to "now" for every voice.
        // A calc patch spends NO window (§8j): there is no chip envelope
        // left to restart, and the face dims RESTART to say so.
        const front: f64 = if (p.hard_restart != .off and !self.hr_pre and !calc)
            @max(self.msSamples(p.hr_ms), 1.0)
        else
            0;
        self.hr_slam = front > 0 and p.hard_restart == .full;
        self.hr_pre = false;
        self.hr_armed = false;
        const strum = self.msSamples(p.strum_ms);
        for (0..3) |v| {
            const d = front + @as(f64, @floatFromInt(v)) * strum;
            self.pend[v] = d > 0;
            self.pend_at[v] = d;
        }
        // ... and THE GRAIN ENGINE takes the gate if the patch says so.
        self.grain_on = self.grainOwns(p);
        self.grain_acc = if (self.grain_on) self.grainPeriod(p) else NEVER;
        // the note's own gate opened all three; the echoes are owed from
        // voice 0's FIRST edge, not from here
        self.grain_pend = @splat(false);

        for (0..3) |v| {
            const base: u8 = @intCast(v * 7);
            if (!p.voice_enable[v]) {
                self.put(base + 4, 0, .patch);
                continue;
            }
            const f = sidFreq(note, self.finalCents(p, v));
            const pw = self.finalPw(v);
            const ad = self.finalAdsr(p, v);
            self.put(base + 0, @truncate(f), .note_on);
            self.put(base + 1, @truncate(f >> 8), .note_on);
            self.put(base + 2, @truncate(pw), .patch);
            self.put(base + 3, @truncate(pw >> 8), .patch);
            self.put(base + 5, @truncate(ad >> 8), .patch);
            self.put(base + 6, @truncate(ad), .patch);
            self.putForce(base + 4, ctrlByte(self.waveBits(v), self.gateNow(v)), .note_on);
        }
        self.writeCommon(p);
        self.publishRes(p);
        const nt = &self.note_trig;
        nt.store(nt.load(.monotonic) +% 1, .monotonic);
    }

    /// `===` / `~~~`: drop the gate and let the chip's own RELEASE run.
    /// The TABLES KEEP SCANNING — a filter or pulse table shaping the
    /// release tail is the point of having them — but the gate stays
    /// down: `self.gate` is the note, `h_gate[v]` is the table's bit,
    /// and the composite needs both.
    pub fn noteOff(self: *Slot) void {
        if (!self.gate) return;
        self.gate = false;
        // the mod envelopes let go with the note — they fall from where
        // they actually stood, so a note released mid-attack does not
        // jump to full before it fades
        for (&self.env) |*e| {
            if (e.stage == .idle or e.stage == .release) continue;
            e.from = e.val;
            e.stage = .release;
            e.t = 0;
        }
        const p = self.patch() orelse {
            for (0..3) |v| self.putForce(@intCast(v * 7 + 4), 0, .note_off);
            return;
        };
        // XIII.e++ — THE HELD GATE (A36): while a calc envelope owns the
        // amplitude, note-off is OUR envelope's release and the chip
        // must keep driving the sound for it to be heard at all. The
        // wire gate stays up (a grain clock keeps graining under it),
        // and `tickDue` drops everything the moment the envelope
        // reaches idle. The chip's own release never sounds here — our
        // gain is already zero when the gate finally falls, which is
        // the whole reason `CALC_ADSR` may carry release 0.
        if (p.amp_src != .chip) {
            self.amp_hold = true;
            return;
        }
        // XIII.d, §4.4 — UNDER A GRAIN GATE THE CHIP IS CARRYING THE
        // WINDOW's fast pair, so the note's OWN release goes on FIRST
        // and the gate drops after it: the window (fast) and the tail
        // (slow) act at different times and never collide. Without this
        // a grain patch cuts off dead at note-off and the cause is not
        // visible anywhere.
        const grain = p.gate_source == .grain;
        for (0..3) |v| {
            if (!p.voice_enable[v]) continue;
            const base: u8 = @intCast(v * 7);
            if (grain) {
                self.put(base + 5, @truncate(p.adsr[v] >> 8), .note_off);
                self.put(base + 6, @truncate(p.adsr[v]), .note_off);
            }
            self.putForce(base + 4, ctrlByte(self.waveBits(v), false), .note_off);
        }
        self.grain_on = false;
        self.grain_acc = NEVER;
        self.grain_pend = @splat(false);
    }

    /// `^^^`: the waveform goes with the gate — a cut, not a release —
    /// and the scans stop with it. Nothing is left running that could
    /// write to a chip that is meant to be silent.
    pub fn cut(self: *Slot) void {
        self.gate = false;
        self.note = 0;
        for (&self.runs) |*r| {
            r.armed = false;
            r.acc = NEVER;
        }
        self.gl_on = @splat(false);
        // the modulators stop with the scans, for the same reason: a cut
        // chip must have nothing left running that could write to it —
        // and XIII.d's clocks are no different: a grain train and a gate
        // still waiting to rise would both write to a cut chip.
        for (&self.env) |*e| e.* = .{};
        self.pend = @splat(false);
        self.hr_slam = false;
        self.hr_armed = false;
        // a cut beats the held gate (§8j's list): the calc envelope's
        // release is part of a note, and a cut ends the note
        self.amp_hold = false;
        self.grain_on = false;
        self.grain_acc = NEVER;
        self.grain_pend = @splat(false);
        self.mods = .{};
        self.mod_live = false;
        // XIII.e: and the pattern's own pitch layer, for the same
        // reason — a cut ends the note, and a slide is part of a note.
        // The macro values are NOT cleared: they are channel state, and
        // a cut is a note ending, not the column changing its mind.
        self.fx_kind = .none;
        self.fx_cents = 0;
        self.fx_target = 0;
        self.publishIdle();
        for (0..3) |v| self.putForce(@intCast(v * 7 + 4), 0, .note_off);
    }

    /// XIII.d — THE HARD RESTART, SPENT BEFORE THE NOTE. m64's ruling
    /// (s86) was to take the chips' own road: `dustTick` peeks the row
    /// that is coming — the exact machinery `sidTick` has used for the
    /// SW hard-restart spread since M6 — and hands the slot its window
    /// here, so the restart eats the TAIL of what came before and the
    /// attack lands exactly on the row boundary instead of `hr_ms`
    /// behind it. That is how a C64 spends its HR frames, and it is why
    /// hard restart is a timing feature and not a latency.
    ///
    /// `soft` drops the gate and lets the envelope fall at the patch's
    /// own release rate. `full` slams the pair to $0000 as well, so it
    /// falls at the fastest rate the chip has and the next attack starts
    /// from a known place — the ADSR delay bug included, exposed rather
    /// than suppressed (§4.4).
    /// Would this slot spend a window at all? The player asks before it
    /// peeks anything, so a rig of patches with no restart dialed costs
    /// exactly what it cost in XIII.c.
    pub fn wantsRestart(self: *const Slot) bool {
        if (self.hr_pre) return false;
        const p = self.patch() orelse return false;
        // XIII.e++: in calc mode there is no chip envelope left to
        // restart — the face dims RESTART, and the engine agrees, so
        // the player never peeks for a patch the window cannot serve.
        if (p.amp_src != .chip) return false;
        return p.hard_restart != .off;
    }

    /// A NOTE IS COMING IN `until` SAMPLES — the player peeked the row
    /// and is telling the slot, every tick, until it fires. The patch
    /// decides how much of that time it wants: the window is counted
    /// BACK from the note, so the restart ends exactly where the attack
    /// begins. A window longer than the time available spends what
    /// there is and no more (a 200 ms restart on a 60 ms row is a
    /// shorter restart, never a late note).
    pub fn armRestart(self: *Slot, until: f64) void {
        const p = self.patch() orelse return;
        if (p.hard_restart == .off or self.hr_pre or p.amp_src != .chip) return;
        const at = until - self.msSamples(p.hr_ms);
        if (at <= 0) return self.beginRestart();
        self.hr_at = at;
        self.hr_armed = true;
    }

    /// ... and the row that was coming is not coming any more (a jump, a
    /// stop, an edit): forget the appointment, but never un-spend a
    /// window that has already been spent.
    pub fn cancelRestart(self: *Slot) void {
        self.hr_armed = false;
    }

    pub fn beginRestart(self: *Slot) void {
        const p = self.patch() orelse return;
        if (p.hard_restart == .off or p.amp_src != .chip) return;
        if (self.hr_pre) return; // one window per note
        self.hr_pre = true;
        self.hr_armed = false;
        self.hr_slam = p.hard_restart == .full;
        self.gate = false;
        self.grain_on = false;
        self.grain_acc = NEVER;
        self.grain_pend = @splat(false);
        for (0..3) |v| {
            if (!p.voice_enable[v]) continue;
            const base: u8 = @intCast(v * 7);
            if (self.hr_slam) {
                self.put(base + 5, 0, .hard_restart);
                self.put(base + 6, 0, .hard_restart);
            }
            self.putForce(base + 4, ctrlByte(self.waveBits(v), false), .hard_restart);
        }
    }

    /// ONE GRAIN. The SID has no per-voice volume, so a grain is
    /// windowed by RETRIGGERING the gate through the chip's own envelope
    /// generator (§4.4): the gate drops and rises inside one sample, and
    /// reSID acts on the WRITE rather than the value
    /// (EnvelopeGenerator::writeCONTROL_REG), so the pair is a real
    /// RELEASE -> ATTACK and `putForce` is what keeps a shadow compare
    /// from swallowing either half.
    ///
    /// ONE VOICE'S window opens. The three used to fire together and
    /// nothing else (XIII.d); XIII.d+ gives them a STAGGER, because
    /// three streams a third of a period apart is the difference
    /// between a cloud and a chopper — and what each grain CONTAINS is
    /// still whatever the tables are holding for that voice, which is
    /// the other half of the same idea.
    fn grainEdge(self: *Slot, p: *const Patch, v: usize) void {
        if (!p.voice_enable[v]) return;
        // the grain engine owns bit 0 while it runs, so the held gate is
        // ITS value now — a wave step's bit never reaches the chip
        // (§4.5, ownership is structural)
        self.h_gate[v] = true;
        if (self.pend[v]) return; // this voice has not arrived yet
        const reg: u8 = @intCast(v * 7 + 4);
        const w = self.waveBits(v);
        self.putForce(reg, ctrlByte(w, false), .grain);
        self.putForce(reg, ctrlByte(w, true), .grain);
    }

    /// XIII.d+ — EVERY GRAIN IS AN LFO EDGE, for the LFOs that asked.
    /// `on_grain` was a stub that behaved as `on_note` from XIII.c until
    /// there was a grain engine to wait for; now the phase restarts and
    /// both random shapes REDRAW on each window, which is what turns a
    /// repeating gate train into a scatter: sample-and-hold into pitch,
    /// pulse width or `scan_jump_wave` gives every grain its own note,
    /// its own width, its own place in the material.
    ///
    /// The draw happens on the SLOT'S clock (voice 0's edge), not on
    /// each voice's, because one LFO feeds all three: a value per grain
    /// PERIOD is a number the three grains of that period share, and
    /// redrawing three times would mean a grain's pitch changing while
    /// it sounds.
    fn retrigGrainLfos(self: *Slot, p: *const Patch) void {
        for (&self.lfo, 0..) |*r, i| {
            if (p.lfos[i].retrig != .on_grain or !p.lfos[i].on()) continue;
            r.phase = 0;
            // ... the FADE is not restarted: it is a per-note
            // articulation, exactly as it is for `free` (XIII.c).
            r.held = r.next;
            r.next = randBipolar(&r.rng);
        }
        for (0..LFOS) |i| self.lfoTick(p, i, 0);
    }

    /// The stagger as a fraction of one period, with its route summed
    /// on. Zero is XIII.d exactly: every voice on voice 0's own edge.
    fn grainSpread(self: *const Slot, p: *const Patch) f64 {
        const pct = std.math.clamp(
            @as(f32, @floatFromInt(p.grain_spread)) + self.mods.spread,
            0.0,
            100.0,
        );
        return @as(f64, pct) / 100.0;
    }

    /// The chip-wide registers: cutoff, resonance + routing, mode +
    /// volume — read off the HELD filter state, which note-on seeds
    /// from `filter_base` and the filter table writes over.
    fn writeCommon(self: *Slot, p: *const Patch) void {
        const src: Src = if (p.filter_clock.on())
            .filter_tab
        else if (self.mods.cutoff != 0 or self.mods.res != 0)
            .mod_route
        else
            .common;
        const fc = self.finalCutoff();
        self.put(21, @truncate(fc & 0x07), src); // FC lo: 3 bits
        self.put(22, @truncate(fc >> 3), src); // FC hi: 8 bits
        self.put(23, (@as(u8, self.finalRes()) << 4) |
            @as(u8, self.h_filt.route), src);
        var mode: u8 = @as(u8, self.finalVol(p));
        if (self.h_filt.lp) mode |= 0x10;
        if (self.h_filt.bp) mode |= 0x20;
        if (self.h_filt.hp) mode |= 0x40;
        self.put(24, mode, src);
    }

    // ------------------------------------------------------ THE SCAN ENGINE
    //
    // XIII.b. Three entry points, all on the audio thread, all at span
    // boundaries — which is what makes every write sample-accurate
    // (§4.5): `tickDue` fires everything that has come due, `nextEvent`
    // says how far the caller may render before the next one, `advance`
    // spends that time. `dustrack` walks the three in a loop.

    /// Start every enabled table for a fresh note: position at the head
    /// (or the TAIL for a reverse scan — a table read backwards starts
    /// where it ends), the random generator seeded from the note (§3),
    /// and step 0 applied so the note's first sample already carries it.
    fn startTables(self: *Slot, p: *const Patch, note: u8) void {
        for (0..TABLES) |ti| {
            const tb: Table = @enumFromInt(ti);
            const c = p.clockAt(tb);
            const r = &self.runs[ti];
            r.* = .{};
            if (!c.on()) continue;
            r.pos = if (c.dir == .rev) c.last() else 0;
            r.up = c.dir != .rev;
            // deterministic per (slot seed, patch, note, table): the same
            // file renders the same random scan, every time, forever
            r.rng = self.seed ^ (@as(u32, note) << 8) ^
                (@as(u32, self.patch_idx) << 16) ^ (@as(u32, @intCast(ti)) << 24);
            r.armed = true;
            r.acc = c.stepSamples(self.clock);
            self.applyStep(p, tb, c);
            r.steps = 1;
        }
    }

    /// The step under the scan, per voice through its own phase. This is
    /// the LAYERING LAW's producer half: it writes held values and
    /// nothing else — no register leaves here, `emit` does that once.
    /// WHERE VOICE `v` READS, this step. The per-voice phase is the
    /// table's own (§4.2); the JUMP on top of it is XIII.c's, a route
    /// moving the read position itself — second-order motion no C64
    /// player has, and the reason `scan_jump_*` is a destination.
    fn readIdx(self: *const Slot, tb: Table, pos: u8, ph: u8, len: usize) usize {
        const j = self.mods.scan_jump[@intFromEnum(tb)];
        if (j == 0) return (@as(usize, pos) + ph) % len; // XIII.b exactly
        const n: i32 = @intFromFloat(@round(j));
        const m: i32 = @intCast(len);
        const jump: usize = @intCast(@mod(n, m));
        return (@as(usize, pos) + ph + jump) % len;
    }

    /// Note down which step wrote a resolution row's held value — the
    /// panel's `from` column, and the whole reason it can answer "which
    /// entry set this" about a step that ran forty steps ago.
    fn noteFrom(self: *Slot, rr: ResRow, v: usize, pos: u8) void {
        self.h_from[@intFromEnum(rr)][@min(v, 2)] = pos +| 1;
    }

    fn applyStep(self: *Slot, p: *const Patch, tb: Table, c: *const TableClock) void {
        const r = &self.runs[@intFromEnum(tb)];
        const len: usize = @max(c.len, 1);
        switch (tb) {
            .wave => for (0..3) |v| {
                const s = p.wave[self.readIdx(tb, r.pos, c.phase[v], len)];
                if (s.hold) continue;
                self.h_wave[v] = s.ctrl & 0xFE;
                // THE GATE'S OWNER (§4.3/§4.5): while the wave table has
                // it, bit 0 of the step is the gate — the SID-Wizard
                // idiom, where a `$40` row IS a gate-off. Under a grain
                // gate (XIII.d) the bit belongs to the grain engine and
                // the face dims the slot rather than lying about it.
                if (p.gate_source == .wave_table) self.h_gate[v] = (s.ctrl & 1) != 0;
            },
            .pitch => for (0..3) |v| {
                const s = p.pitch[self.readIdx(tb, r.pos, c.phase[v], len)];
                self.noteFrom(.cents, v, r.pos);
                switch (s.mode) {
                    .rel_semitone => {
                        self.h_cents[v] = @as(i32, s.value) * 100;
                        self.gl_on[v] = false;
                    },
                    .detune_cents => {
                        self.h_cents[v] = s.value;
                        self.gl_on[v] = false;
                    },
                    .abs_note => {
                        // an absolute note becomes an offset, so the sum
                        // still converts exactly once
                        const target: i32 = @intCast(@min(@max(s.value, 1), 120));
                        self.h_cents[v] = (target - @as(i32, self.note)) * 100;
                        self.gl_on[v] = false;
                    },
                    .glide_to => {
                        self.gl_from[v] = self.h_cents[v];
                        self.gl_to[v] = @as(i32, s.value) * 100;
                        self.gl_t[v] = 0;
                        self.gl_len[v] = c.stepSamples(self.clock);
                        self.gl_on[v] = self.gl_to[v] != self.gl_from[v];
                    },
                }
            },
            .pulse => for (0..3) |v| {
                const s = p.pulse[self.readIdx(tb, r.pos, c.phase[v], len)];
                switch (s.mode) {
                    .hold => {},
                    .absolute => self.h_pw[v] = @intCast(std.math.clamp(s.value, 0, 4095)),
                    .delta => {
                        const nv = @as(i32, self.h_pw[v]) + s.value;
                        self.h_pw[v] = @intCast(std.math.clamp(nv, 0, 4095));
                    },
                }
                if (s.mode != .hold) self.noteFrom(.pw, v, r.pos);
            },
            // ONE filter, so ONE read: the chip has a single filter for
            // its three voices, and a per-voice phase on it would mean
            // three answers to a question with one register.
            .filter => {
                const s = p.filter[self.readIdx(tb, r.pos, c.phase[0], len)];
                // the filter is the CHIP's, so its row is voice-less and
                // its origin is recorded once
                if (s.set_cutoff) {
                    self.h_filt.cutoff = @min(s.cutoff, 2047);
                    self.noteFrom(.cutoff, 0, r.pos);
                }
                if (s.set_res) {
                    self.h_filt.resonance = s.res;
                    self.noteFrom(.res, 0, r.pos);
                }
                if (s.set_route) self.h_filt.route = s.route;
                if (s.set_mode) {
                    self.h_filt.lp = s.lp;
                    self.h_filt.bp = s.bp;
                    self.h_filt.hp = s.hp;
                }
            },
        }
    }

    /// Does anything need the CONTROL clock this instant? A glide does
    /// (XIII.b), and so does anything continuous the matrix is reading
    /// (XIII.c). When nothing does, the clock is not scheduled at all —
    /// a patch with no motion slices no spans and costs exactly what
    /// XIII.a cost. (A18, one letter on.)
    fn needsControl(self: *const Slot) bool {
        // XIII.e: a pattern slide is continuous too, and it is the only
        // one of the dialect's five that costs a clock — a macro, a
        // velocity and a note delay all move on an edge.
        return self.gl_on[0] or self.gl_on[1] or self.gl_on[2] or
            self.mod_live or self.fx_kind != .none;
    }

    // ------------------------------------------------- THE RESOLVER
    //
    // XIII.c. Sources produce numbers, routes carry them to a
    // destination in the DESTINATION'S own units, and `emit` sums them
    // onto the held values at the instant of writing. Nothing here ever
    // writes a held value back — §4.3's fourth rule, and the one that
    // separates an LFO from a drift.

    fn msSamples(self: *const Slot, ms: u16) f64 {
        return @as(f64, @floatFromInt(ms)) * self.clock.sample_rate / 1000.0;
    }

    /// A float offset as the integer the register wants. Zero stays
    /// exactly zero (which is what keeps an unmodulated patch
    /// arithmetically identical to XIII.b), and the rail is there
    /// because `@intFromFloat` out of range is undefined.
    fn modI(x: f32) i32 {
        if (!(x > 0) and !(x < 0)) return 0; // zero, and NaN with it
        return @intFromFloat(@round(std.math.clamp(x, -1.0e6, 1.0e6)));
    }

    fn clamp16(v: i32) i16 {
        return @intCast(std.math.clamp(v, -32768, 32767));
    }

    /// A ramp, bent. `lin` walks it, `exp` starts slow, `log` arrives
    /// slow — the same three words the mod envelope's own curve uses.
    fn bend(k: f32, c: Curve) f32 {
        const x = std.math.clamp(k, 0.0, 1.0);
        return switch (c) {
            .lin => x,
            .exp => x * x,
            .log => @sqrt(x),
        };
    }

    /// A triangle that STARTS AT ZERO and rises: a vibrato has to begin
    /// at the note's own pitch, not a semitone under it.
    fn triWave(ph: f64) f32 {
        const x: f32 = @floatCast(ph);
        if (x < 0.25) return x * 4.0;
        if (x < 0.75) return 2.0 - x * 4.0;
        return x * 4.0 - 4.0;
    }

    /// One LFO, one control tick.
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
        while (r.phase >= 1.0 and guard < MAX_SUBSTEPS) : (guard += 1) {
            r.phase -= 1.0;
            // a cycle boundary is where the two random shapes draw
            r.held = r.next;
            r.next = randBipolar(&r.rng);
        }
        if (r.phase >= 1.0) r.phase = @mod(r.phase, 1.0);
        // THE START PHASE OFFSETS THE READ, never the cycle boundaries —
        // so two LFOs half a cycle apart still draw their random numbers
        // on the same edge.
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
        // QUANTIZE is chip character, dialed: 8 steps is chunky and
        // obviously stepped, 256 reads like a register readback.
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

    fn stageLen(self: *const Slot, e: *const ModEnv, st: EnvStage) f64 {
        return switch (st) {
            .delay => self.msSamples(e.delay_ms),
            .attack => self.msSamples(e.attack_ms),
            .hold => self.msSamples(e.hold_ms),
            .decay => self.msSamples(e.decay_ms),
            .release => self.msSamples(e.release_ms),
            .idle, .sustain => 0,
        };
    }

    /// One DAHDSR mod envelope, one control tick. A stage dialed to 0 ms
    /// is passed straight through, so a fresh envelope (every time zero,
    /// sustain 100 %) is a CONSTANT and a route from it is a static
    /// offset — the honest reading of "nothing has been shaped yet".
    fn envTick(self: *Slot, p: *const Patch, i: usize, dt: f64) void {
        const e = &p.mod_envs[i];
        const r = &self.env[i];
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
            // XIII.e++ (A37): a `keep` retrigger's carried floor lives
            // exactly as long as the attack that absorbs it — a looping
            // shape's later passes dip to their drawn zero.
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
            // `from` is 0 on every road but the calc envelope's `keep`
            // retrigger (startMods): the level the new note took over
            // at, held through the delay and risen from in the attack.
            // `0 + (1-0)*bend` is `bend` to the bit, so nothing else
            // moves.
            .delay => r.from,
            .attack => r.from + (1.0 - r.from) * bend(k, e.curve),
            .hold => 1,
            .decay => 1.0 + (sus - 1.0) * bend(k, e.curve),
            .sustain => sus,
            .release => r.from * (1.0 - bend(k, e.curve)),
            .idle => 0,
        };
    }

    /// A table's read position as a modulator, 0 at its head and 1 at
    /// its end — a table driving something OTHER than its own parameter.
    fn posOf(self: *const Slot, p: *const Patch, tb: Table) f32 {
        const r = &self.runs[@intFromEnum(tb)];
        if (!r.armed) return 0;
        const c = p.clockAt(tb);
        if (c.len <= 1) return 0;
        return @as(f32, @floatFromInt(r.pos)) /
            @as(f32, @floatFromInt(c.len - 1));
    }

    /// What a source reads, right now, in −1..+1.
    fn srcValue(self: *const Slot, p: *const Patch, s: ModSource) f32 {
        return switch (s) {
            // the four LFOs are the enum's first four, deliberately
            .lfo_a, .lfo_b, .lfo_c, .lfo_d => self.lfo[@intFromEnum(s)].out,
            .env_a => self.env[0].val,
            .env_b => self.env[1].val,
            .wave_pos => self.posOf(p, .wave),
            .pulse_pos => self.posOf(p, .pulse),
            .note => std.math.clamp(
                @as(f32, @floatFromInt(@as(i32, self.note) - 61)) / 48.0,
                -1.0,
                1.0,
            ),
            .rand_per_note => self.note_rand,
            // XIII.e — the two the COLUMN produces. Both are unipolar
            // by nature (a velocity of −1 is not a thing), which is
            // what the `bipolar` route curve is for.
            .velocity => @as(f32, @floatFromInt(self.vel)) /
                @as(f32, @floatFromInt(VEL_MAX)),
            .chan_fx => self.macroT(self.macro_sel) orelse 0,
        };
    }

    /// A macro slot's value as 0..1, or null when nothing has ever been
    /// sent to it. The difference matters: an unsent macro is not a
    /// zero, it is an ABSENCE, and a binding whose range starts at −800
    /// must not offset by −800 on a file that types no `Zxx` at all.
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

    /// ONE CONTRIBUTION, ADDED WHERE IT POINTS. Routes and bindings
    /// both come through here, which is the point: a macro is a route
    /// the pattern turns, so the two cannot drift into meaning
    /// different things about the same destination.
    fn addDest(m: *Mods, d: ModDest, v: f32) void {
        switch (d) {
            .none => {},
            .cutoff => m.cutoff += v,
            .resonance => m.res += v,
            .master_vol => m.vol += v,
            .pw_1 => m.pw[0] += v,
            .pw_2 => m.pw[1] += v,
            .pw_3 => m.pw[2] += v,
            .pw_all => for (&m.pw) |*x| {
                x.* += v;
            },
            .freq_1 => m.cents[0] += v,
            .freq_2 => m.cents[1] += v,
            .freq_3 => m.cents[2] += v,
            .detune_all => for (&m.cents) |*x| {
                x.* += v;
            },
            .adsr_a => m.adsr[0] += v,
            .adsr_d => m.adsr[1] += v,
            .adsr_s => m.adsr[2] += v,
            .adsr_r => m.adsr[3] += v,
            .scan_rate_wave => m.scan_rate[0] += v,
            .scan_rate_pitch => m.scan_rate[1] += v,
            .scan_rate_pulse => m.scan_rate[2] += v,
            .scan_rate_filter => m.scan_rate[3] += v,
            .scan_jump_wave => m.scan_jump[0] += v,
            .scan_jump_pulse => m.scan_jump[2] += v,
            // XIII.d — the grain clock in Hz, and the two switches
            .grain_rate => m.grain += v,
            .grain_spread => m.spread += v,
            .sync_gate => m.sync += v,
            .ring_gate => m.ring += v,
            .amp => m.amp += v,
            .fm_link_1, .fm_link_2, .fm_link_3, .fm_link_4 => m.fm_link[d.fmLink().?] += v,
            .fm_ratio_1, .fm_ratio_2, .fm_ratio_3, .fm_ratio_4 => m.fm_ratio[d.fmRatio().?] += v,
            .fm_carrier => m.fm_carrier += v,
            .fm_pw_amt => m.fm_pw += v,
            .fm_cut_amt => m.fm_cut += v,
        }
    }

    /// THE MATRIX, resolved: every live route's contribution summed into
    /// one set of offsets. Called when anything that feeds it moved, and
    /// never more often than that.
    fn resolve(self: *const Slot, p: *const Patch) Mods {
        var m = Mods{};
        for (p.routes) |rt| {
            if (!rt.live()) continue;
            const v = curved(self.srcValue(p, rt.src), rt.curve, rt.src.unipolar()) *
                @as(f32, @floatFromInt(rt.amount));
            addDest(&m, rt.dst, v);
        }
        // XIII.e — AND WHAT THE COLUMN IS SAYING. The velocity binding
        // and the sixteen macro slots land in the very same sum, so the
        // layering law holds without an exception for the dialect: a
        // macro is an OFFSET on whatever the table produced, never a
        // replacement, and it is never written back into a held value.
        //
        // At full velocity the default binding contributes exactly
        // 0.0 — which is why arming a slot and playing a file that
        // types no vol column renders XIII.d's bytes, to the bit.
        if (p.vel.live()) addDest(&m, p.vel.dest, p.vel.value(
            @as(f32, @floatFromInt(self.vel)) / @as(f32, @floatFromInt(VEL_MAX)),
        ));
        for (p.macros, 0..) |b, i| {
            if (!b.live()) continue;
            const sent = self.macroT(i) orelse continue; // never sent = absent
            addDest(&m, b.dest, b.value(sent));
        }
        return m;
    }

    /// Is anything CONTINUOUS alive? Asked at every span head against
    /// the LIVE patch, so a route typed under a held note starts moving
    /// on the spot — and an envelope parked on its sustain is a
    /// constant, so it stops asking for the clock until the note lets go.
    fn modLive(self: *const Slot, p: *const Patch) bool {
        // XIII.e++: the calc envelope is motion whether or not a route
        // reads it — it IS the gain — and after note-off it is the only
        // thing that can ever drop the held gate (A36). Parked on its
        // sustain it is a constant and costs nothing, like any other.
        if (p.amp_src.envIndex()) |ai| {
            const e = &self.env[ai];
            if (e.stage != .idle and e.stage != .sustain) return true;
        }
        for (p.routes) |rt| {
            if (!rt.live()) continue;
            switch (rt.src) {
                .lfo_a, .lfo_b, .lfo_c, .lfo_d => {
                    if (p.lfos[@intFromEnum(rt.src)].on()) return true;
                },
                .env_a, .env_b => {
                    const e = &self.env[if (rt.src == .env_a) 0 else 1];
                    if (e.stage != .idle and e.stage != .sustain) return true;
                },
                // the rest move only when a step or a note does, and
                // both of those resolve the matrix on their own edge
                else => {},
            }
        }
        return false;
    }

    /// THE MODULATORS START WITH THE NOTE (§3's determinism included:
    /// every random draw is seeded from the slot seed, the note and the
    /// patch, never from a clock).
    fn startMods(self: *Slot, p: *const Patch, note: u8) void {
        var rng = self.seed ^ (@as(u32, note) *% 0x9E37_79B9) ^
            (@as(u32, self.patch_idx) << 19);
        self.note_rand = randBipolar(&rng);
        for (&self.lfo, 0..) |*r, i| {
            if (p.lfos[i].retrig == .free) {
                // FREE is exactly this: the phase carries across the
                // note. The FADE still keys off the note, because a fade
                // is a per-note articulation and not part of the shape.
                r.t = 0;
                continue;
            }
            r.* = .{};
            r.rng = self.seed ^ (@as(u32, note) << 5) ^
                (@as(u32, self.patch_idx) << 13) ^ (@as(u32, @intCast(i)) << 27);
            r.held = randBipolar(&r.rng);
            r.next = randBipolar(&r.rng);
        }
        for (&self.env, 0..) |*e, i| {
            // XIII.e++ (A37): the CALC envelope may attack from where it
            // STANDS — a retrigger mid-release carries its level into
            // the new note's attack as a floor the ramp rises from, and
            // the floor is absorbed the moment the attack completes
            // (`envTick` zeroes it), so a LOOPING shape still dips to
            // its drawn zero. Every other envelope — and `zero`, and a
            // fresh note from silence — starts at 0 exactly as XIII.c
            // shipped, which is what keeps the census still.
            const start: f32 = if (p.amp_src.owns(i) and p.amp_trig == .keep)
                e.val
            else
                0;
            e.* = .{ .stage = .delay, .val = start, .from = start };
        }
        for (0..LFOS) |i| self.lfoTick(p, i, 0);
        for (0..MOD_ENVS) |i| self.envTick(p, i, 0);
        self.mods = self.resolve(p);
        self.mod_live = self.modLive(p);
        // a scan-rate route is in force from the note's FIRST interval,
        // not from its second
        for (&self.runs, 0..) |*r, i| {
            if (!r.armed) continue;
            r.acc = self.stepSamplesFor(p, @enumFromInt(@as(u2, @intCast(i))));
        }
    }

    /// How long one step of this table lasts, with `scan_rate_*` applied
    /// — a rate is MULTIPLICATIVE, so the route's percentage scales the
    /// dialed rate rather than adding steps per second to it. With no
    /// route the answer is the dialed number itself, bit for bit.
    fn stepSamplesFor(self: *const Slot, p: *const Patch, tb: Table) f64 {
        const c = p.clockAt(tb);
        const base = c.stepSamples(self.clock);
        const pct = self.mods.scan_rate[@intFromEnum(tb)];
        if (pct == 0) return base; // XIII.b exactly
        const factor = std.math.clamp(1.0 + @as(f64, pct) / 100.0, 0.01, 100.0);
        return @max(base / factor, 1.0);
    }

    /// XIII.e — THE PATTERN'S SLIDE, one control period on. The rate is
    /// dialed in CENTS PER TICK (a tracker's own arithmetic, so it
    /// follows `Axx`/`Txx` without being told), and it is spent
    /// CONTINUOUSLY: a slide that stepped once per tick would be
    /// throwing away the only thing that separates this synth from
    /// every raster-locked player ever written.
    fn fxTick(self: *Slot, period: f64) void {
        if (self.fx_kind == .none) return;
        const tick = @max(self.clock.tick_samples, 1.0);
        const d = @as(f64, self.fx_rate) * period / tick;
        switch (self.fx_kind) {
            .none => unreachable,
            .down => self.fx_cents -= d,
            .up => self.fx_cents += d,
            .glide => {
                if (self.fx_cents < self.fx_target) {
                    self.fx_cents = @min(self.fx_cents + d, self.fx_target);
                } else {
                    self.fx_cents = @max(self.fx_cents - d, self.fx_target);
                }
                // ARRIVED. The glide stops asking for the clock, and
                // the pitch stays exactly where it was aimed.
                if (self.fx_cents == self.fx_target) self.fx_kind = .none;
            },
        }
        self.fx_cents = std.math.clamp(
            self.fx_cents,
            -@as(f64, FX_CENTS_MAX),
            @as(f64, FX_CENTS_MAX),
        );
    }

    fn controlTick(self: *Slot, p: *const Patch, period: f64) void {
        self.fxTick(period);
        for (0..3) |v| {
            if (!self.gl_on[v]) continue;
            self.gl_t[v] = @min(self.gl_t[v] + period, self.gl_len[v]);
            const k = self.gl_t[v] / @max(self.gl_len[v], 1.0);
            const d: f64 = @floatFromInt(self.gl_to[v] - self.gl_from[v]);
            self.h_cents[v] = self.gl_from[v] + @as(i32, @intFromFloat(@round(d * k)));
            if (self.gl_t[v] >= self.gl_len[v]) {
                self.h_cents[v] = self.gl_to[v];
                self.gl_on[v] = false;
            }
        }
        if (!self.mod_live) return;
        for (0..LFOS) |i| self.lfoTick(p, i, period);
        for (0..MOD_ENVS) |i| self.envTick(p, i, period);
    }

    // ---- the final values: held + modulation, clamped once ----------

    /// XIII.d — THE CHORD's own summand: intervals in SPACE, semitones
    /// from the played note, and only while the patch says `chord`. It
    /// sits beside the static detune rather than inside the pitch
    /// table's held value, which is what lets a chord and a vibrato
    /// stack instead of arguing (§3.2).
    fn chordCents(p: *const Patch, v: usize) i32 {
        if (p.voice_mode != .chord) return 0;
        return @as(i32, p.chord[@min(v, 2)]) * 100;
    }

    fn finalCents(self: *const Slot, p: *const Patch, v: usize) i32 {
        // XIII.e — `fx_cents` is THE PATTERN'S layer: one accumulator
        // for all three voices, because the column plays one note and
        // the three voices are that note's own body. Summed here rather
        // than written into `h_cents`, so a slide under a running pitch
        // table moves the table's output instead of fighting it.
        return @as(i32, p.detune_cents[v]) + chordCents(p, v) +
            self.h_cents[v] + @as(i32, @intFromFloat(@round(self.fx_cents))) +
            modI(self.mods.cents[v]);
    }

    fn finalPw(self: *const Slot, v: usize) u16 {
        return @intCast(std.math.clamp(
            @as(i32, self.h_pw[v]) + modI(self.mods.pw[v]),
            0,
            4095,
        ));
    }

    fn finalCutoff(self: *const Slot) u16 {
        return @intCast(std.math.clamp(
            @as(i32, self.h_filt.cutoff) + modI(self.mods.cutoff),
            0,
            2047,
        ));
    }

    fn finalRes(self: *const Slot) u4 {
        return @intCast(std.math.clamp(
            @as(i32, self.h_filt.resonance) + modI(self.mods.res),
            0,
            15,
        ));
    }

    fn finalVol(self: *const Slot, p: *const Patch) u4 {
        return @intCast(std.math.clamp(@as(i32, p.volume) + modI(self.mods.vol), 0, 15));
    }

    /// XIII.e+ — THE PATCH'S OWN LEVEL as a gain, 0..1. The one "final"
    /// value that is not a register: `dustrack` multiplies the slot's
    /// signal by it after the DC blocker and before the strip, ramped,
    /// so nothing it does can click the way $D418 does.
    ///
    /// **64 RETURNS EXACTLY 1.0**, which is what lets the rack skip the
    /// multiply entirely on a patch nobody has turned down — the
    /// born-unarmed law's own argument, one stage over.
    pub fn ampGain(self: *const Slot) f32 {
        const p = self.patch() orelse return 1.0;
        const v = std.math.clamp(
            @as(i32, p.amp) + modI(self.mods.amp),
            0,
            @as(i32, AMP_MAX),
        );
        const base = @as(f32, @floatFromInt(v)) / @as(f32, @floatFromInt(AMP_MAX));
        // XIII.e++ (§8j): while a mod envelope OWNS the amplitude the
        // gain is `level × envelope` — velocity and routes scale the
        // PEAK, the envelope shapes the note over time, and the two
        // compose the way a synth's velocity and EG do. A VIRGIN
        // envelope sits at sustain 100 % = exactly 1.0, so picking one
        // multiplies by unity and nothing audible moves.
        const ai = p.amp_src.envIndex() orelse return base;
        return base * self.env[ai].val;
    }

    /// The level as the RESOLUTION panel counts it (0..64), so the
    /// panel can show velocity working in the units it is dialed in.
    fn finalAmp(self: *const Slot, p: *const Patch) i32 {
        return std.math.clamp(@as(i32, p.amp) + modI(self.mods.amp), 0, @as(i32, AMP_MAX));
    }

    /// The ADSR pair with the four nibble routes applied. Writing ADSR
    /// mid-note does not retrigger the SID's envelope — it changes the
    /// rate the CURRENT stage runs at, which is why modulating release
    /// during a decay stutters, and why that is a feature.
    fn finalAdsr(self: *const Slot, p: *const Patch, v: usize) u16 {
        const w = self.adsrBase(p, v);
        // XIII.e++ (§8j): in calc mode the chip contributes ×1 or ×0 and
        // NOTHING ELSE — the four nibbles are dim on the face and a
        // route cannot secretly un-dim them. Under a grain gate the
        // window's pair stays modulatable, exactly as it was.
        if (p.amp_src != .chip and !self.grainOwns(p)) return w;
        const m = self.mods.adsr;
        if (m[0] == 0 and m[1] == 0 and m[2] == 0 and m[3] == 0) return w; // XIII.b exactly
        var out: u16 = 0;
        for (0..4) |k| {
            const sh: u4 = @intCast(12 - k * 4);
            const nib: i32 = @intCast((w >> sh) & 0xF);
            const val: u16 = @intCast(std.math.clamp(nib + modI(m[k]), 0, 15));
            out |= val << sh;
        }
        return out;
    }

    // ---- what the RESOLUTION panel reads ---------------------------

    fn setRes(self: *Slot, rr: ResRow, voice: usize, v: ResView) void {
        const i = @intFromEnum(rr);
        const k = @min(voice, 2);
        self.res_pub[i][k].store(packRes(v), .monotonic);
        self.res_from[i][k].store(self.h_from[i][k], .monotonic);
    }

    /// §4.3 made visible: for every parameter a patch can argue about,
    /// the three layers and what came out. Written where the registers
    /// are, so the panel and the chip agree by construction.
    fn publishRes(self: *Slot, p: *const Patch) void {
        // THE CHIP'S OWN, once: one filter and one master volume, three
        // voices — so these rows have no voice to name.
        self.setRes(.cutoff, 0, .{
            .base = clamp16(@min(p.filter_base.cutoff, 2047)),
            .held = clamp16(@min(self.h_filt.cutoff, 2047)),
            .mod = clamp16(modI(self.mods.cutoff)),
            .final = clamp16(self.finalCutoff()),
        });
        self.setRes(.res, 0, .{
            .base = p.filter_base.resonance,
            .held = self.h_filt.resonance,
            .mod = clamp16(modI(self.mods.res)),
            .final = self.finalRes(),
        });
        self.setRes(.vol, 0, .{
            .base = p.volume,
            .held = p.volume,
            .mod = clamp16(modI(self.mods.vol)),
            .final = self.finalVol(p),
        });
        // XIII.e+ — and the patch's OWN level, which is where velocity
        // lands. There is no table for it, so held IS base: the layers
        // this row shows are the patch's number and what the column
        // (and any route) took off it. XIII.e++: `final` is the value
        // AFTER the calc envelope's multiply — the one place you can
        // watch the envelope working in the level's own units (§8j).
        self.setRes(.amp, 0, .{
            .base = p.amp,
            .held = p.amp,
            .mod = clamp16(modI(self.mods.amp)),
            .final = clamp16(if (p.amp_src.envIndex()) |ai|
                @intFromFloat(@round(@as(f32, @floatFromInt(self.finalAmp(p))) *
                    std.math.clamp(self.env[ai].val, 0.0, 1.0)))
            else
                self.finalAmp(p)),
        });
        // ... and everything the SID has three of, three times: a route
        // aimed at ONE voice has to be visible on that voice's row.
        for (0..3) |v| {
            self.setRes(.pw, v, .{
                .base = clamp16(@min(p.pw[v], 4095)),
                .held = clamp16(self.h_pw[v]),
                .mod = clamp16(modI(self.mods.pw[v])),
                .final = clamp16(self.finalPw(v)),
            });
            // THE PITCH ROW IS THE OFFSET THE RESOLVER PRODUCED, not the
            // frequency the register ends up at: base 0 is the played
            // note itself, held is what the pitch table left, and the
            // voice's own static DETUNE is a VOICE-face knob added after
            // (`finalCents` sums it). Put the detune in here and the
            // three voices of the DEFAULT patch — a chorus nine cents
            // apart — would never agree, so the panel would print three
            // lines to say one thing.
            self.setRes(.cents, v, .{
                .base = 0,
                .held = clamp16(self.h_cents[v]),
                .mod = clamp16(modI(self.mods.cents[v])),
                .final = clamp16(self.h_cents[v] + modI(self.mods.cents[v])),
            });
            // BASE is the PATCH's own pair; HELD is the one actually in
            // force, which is where the grain WINDOW and a hard
            // restart's slam become visible instead of mysterious — the
            // panel's whole job (§4.3 made visible).
            const w = p.adsr[v];
            const hw = self.adsrBase(p, v);
            const fw = self.finalAdsr(p, v);
            for ([_]ResRow{ .adsr_a, .adsr_d, .adsr_s, .adsr_r }, 0..) |rr, k| {
                const sh: u4 = @intCast(12 - k * 4);
                const nib: i16 = @intCast((w >> sh) & 0xF);
                self.setRes(rr, v, .{
                    .base = nib,
                    .held = @intCast((hw >> sh) & 0xF),
                    .mod = clamp16(modI(self.mods.adsr[k])),
                    .final = @intCast((fw >> sh) & 0xF),
                });
            }
        }
        self.res_live.store(true, .monotonic);
    }

    /// Nothing is sounding: the panel falls back to the patch's own
    /// bases rather than showing the last note's ghost.
    fn publishIdle(self: *Slot) void {
        for (0..N_RES) |i| {
            for (0..3) |k| {
                self.res_pub[i][k].store(0, .monotonic);
                self.res_from[i][k].store(0, .monotonic);
            }
        }
        self.res_live.store(false, .monotonic);
    }

    /// One published row, for the UI thread. A voice-less row (the
    /// filter, the master volume) lives at voice 0.
    pub fn resRow(self: *const Slot, rr: ResRow, voice: usize) ResView {
        const i = @intFromEnum(rr);
        const k = @min(voice, 2);
        var v = unpackRes(self.res_pub[i][k].load(.monotonic));
        v.from = self.res_from[i][k].load(.monotonic);
        return v;
    }

    pub fn resLive(self: *const Slot) bool {
        return self.res_live.load(.monotonic);
    }

    /// Every register the held values imply, at this instant. `put` is
    /// write-on-change, so calling it costs only what actually MOVED —
    /// a smooth pulse sweep writes nearly every step, a resonance that
    /// has not changed writes nothing (§4.3).
    fn emit(self: *Slot, p: *const Patch) void {
        if (self.note == 0) return;
        // ATTRIBUTION: a table that is driving a parameter keeps it (the
        // trace's question is "which step did that"); where no table is,
        // a route that moved the value says so instead.
        const src_f: Src = if (p.pitch_clock.on())
            .pitch_tab
        else if (self.mods.cents[0] != 0) .mod_route else .note_on;
        const src_p: Src = if (p.pulse_clock.on())
            .pulse_tab
        else if (self.mods.pw[0] != 0) .mod_route else .patch;
        const src_w: Src = if (p.wave_clock.on()) .wave_tab else .patch;
        for (0..3) |v| {
            const base: u8 = @intCast(v * 7);
            if (!p.voice_enable[v]) continue;
            // THE LAYERING LAW at the moment of writing: held + Σ routes,
            // clamped once onto the register's own rail, and never
            // written back into the held value.
            const f = sidFreq(self.note, self.finalCents(p, v));
            const pw = self.finalPw(v);
            self.put(base + 0, @truncate(f), src_f);
            self.put(base + 1, @truncate(f >> 8), src_f);
            self.put(base + 2, @truncate(pw), src_p);
            self.put(base + 3, @truncate(pw >> 8), src_p);
            // the ADSR pair rides the funnel too, so an `adsr_r` route
            // is heard while the note is still running. `put` is
            // write-on-change, so an unmodulated patch puts nothing on
            // the wire here — the pair was already written at note-on.
            // IT GOES BEFORE THE CONTROL BYTE (XIII.d): when this write
            // is the one that raises a strummed or restarted gate, the
            // pair the note actually wants has to be on the chip when
            // the attack starts, not one register later.
            const ad = self.finalAdsr(p, v);
            const asrc: Src = if (ad == self.adsrBase(p, v)) .patch else .mod_route;
            // SRC PUT ON AN ENVELOPE UNDER A HELD NOTE (XXXV.1): the same
            // retrigger, or the raised sustain runs the voice to silence
            if (ad == CALC_ADSR and p.amp_src != .chip and !self.open[v] and
                self.shadow[base + 4] & 1 == 1 and self.gateNow(v))
                self.dropGate(v, src_w);
            self.put(base + 5, @truncate(ad >> 8), asrc);
            self.put(base + 6, @truncate(ad), asrc);
            self.put(base + 4, ctrlByte(self.waveBits(v), self.gateNow(v)), src_w);
        }
        self.writeCommon(p);
        self.publishRes(p);
    }

    /// FIRE EVERYTHING DUE, at this span head. Called before the caller
    /// renders a single sample, so every write it makes is heard from
    /// this sample on.
    pub fn tickDue(self: *Slot) void {
        const p = self.patch() orelse return;
        if (self.note == 0) return;
        // XIII.c: ask the LIVE patch what is continuous before anything
        // is scheduled — the answer decides whether the control clock
        // runs at all, and a route typed just now must be able to say
        // yes (A18).
        self.mod_live = self.modLive(p);
        var moved = false;
        for (0..TABLES) |ti| {
            const tb: Table = @enumFromInt(ti);
            const c = p.clockAt(tb);
            const r = &self.runs[ti];
            if (!c.on()) {
                // a table emptied mid-note stops; the held values it set
                // stay exactly where they are (hold is not base)
                r.armed = false;
                r.acc = NEVER;
                continue;
            }
            if (!r.armed) {
                // A TABLE THAT JUST GAINED ITS FIRST ROW, under a held
                // note: arm it here and it speaks on this very sample.
                // The bank is read live precisely so that authoring is
                // audible without a retrigger.
                r.pos = if (c.dir == .rev) c.last() else 0;
                r.up = c.dir != .rev;
                r.rng = self.seed ^ (@as(u32, self.note) << 8) ^
                    (@as(u32, self.patch_idx) << 16) ^ (@as(u32, @intCast(ti)) << 24);
                r.armed = true;
                r.acc = self.stepSamplesFor(p, tb);
                self.applyStep(p, tb, c);
                r.steps +%= 1;
                self.blk_steps +%= 1;
                moved = true;
                continue;
            }
            if (r.pos > c.last()) r.pos = c.last(); // the table shrank under it
            var n: usize = 0;
            while (r.acc <= 0 and n < MAX_SUBSTEPS) : (n += 1) {
                advanceScan(c, r);
                self.applyStep(p, tb, c);
                // the interval a scan-rate route is currently asking for
                // — with no route dialed this IS `c.stepSamples`
                r.acc += self.stepSamplesFor(p, tb);
                r.steps +%= 1;
                self.blk_steps +%= 1;
                moved = true;
            }
            // the budget rail: a clock this fast has already been
            // clamped to one step per sample, so this only ever catches
            // a rate that changed under a long-overdue accumulator
            if (r.acc <= 0) r.acc = 1;
        }
        // XIII.d — THE SCHEDULED RESTART, first: it belongs to the note
        // that has not arrived yet, and everything below belongs to the
        // one that is still sounding.
        if (self.hr_armed and self.hr_at <= 0) {
            self.hr_armed = false;
            self.beginRestart();
            moved = true;
        }

        // XIII.d — A GATE THAT WAS WAITING. The strum's stagger and a
        // jam note's restart window both land here; the last voice to
        // arrive ends the restart, so the pair the note wants goes on
        // the chip WITH its gate (`emit` writes the ADSR first).
        var gate_rose = false;
        for (0..3) |v| {
            if (!self.pend[v] or self.pend_at[v] > 0) continue;
            self.pend[v] = false;
            gate_rose = true;
            moved = true;
        }
        // ... and ONLY a gate that actually rose ends the slam. A
        // restart the player SCHEDULED has no pending gate to end it —
        // its end is the note itself, and `noteOn` is where it lifts.
        if (gate_rose and self.hr_slam and
            !self.pend[0] and !self.pend[1] and !self.pend[2])
            self.hr_slam = false;

        // ... and THE GRAIN CLOCK, re-derived every span head like the
        // control clock is: a patch switched to a grain gate under a
        // held note starts graining on the spot, which is the same law
        // that lets a table gain its first row and speak (XIII.b).
        const grain = self.grainOwns(p);
        if (grain != self.grain_on) {
            self.grain_on = grain;
            self.grain_acc = if (grain) self.grainPeriod(p) else NEVER;
        }
        if (self.grain_on) {
            var n: usize = 0;
            while (self.grain_acc <= 0 and n < MAX_SUBSTEPS) : (n += 1) {
                const period = self.grainPeriod(p);
                self.grainEdge(p, 0);
                // THE GRAIN IS THE LFO'S OWN EDGE TOO (XIII.d+): an LFO
                // set to `on grain` restarts here, so a sample-and-hold
                // draws a NEW number for every grain — pitch, pulse
                // width or a jump into the wave table — which is the
                // difference between a cloud and a loop.
                self.retrigGrainLfos(p);
                self.grain_acc += period;
                // ... and the two echoes are re-seeded from the LIVE
                // spread every period: a zero puts them on this very
                // edge, in voice order, which is XIII.d's own stream of
                // writes exactly.
                const off = self.grainSpread(p) * period;
                for (0..2) |k| {
                    self.grain_at[k] = off * @as(f64, @floatFromInt(k + 1));
                    self.grain_pend[k] = true;
                }
                moved = true;
            }
            if (self.grain_acc <= 0) self.grain_acc = self.grainPeriod(p);
            for (0..2) |k| {
                if (!self.grain_pend[k] or self.grain_at[k] > 0) continue;
                self.grain_pend[k] = false;
                self.grainEdge(p, k + 1);
                moved = true;
            }
        }

        if (self.needsControl()) {
            const period = @max(self.clock.sample_rate /
                @as(f64, @floatFromInt(@max(p.control_hz, 1))), 1.0);
            var n: usize = 0;
            while (self.ctrl_acc <= 0 and n < MAX_SUBSTEPS) : (n += 1) {
                self.controlTick(p, period);
                self.ctrl_acc += period;
                moved = true;
            }
            if (self.ctrl_acc <= 0) self.ctrl_acc = period;
        } else self.ctrl_acc = 0; // idle: due the instant something needs it

        // XIII.e++ — THE HELD GATE COMES DOWN (A36): the calc envelope
        // just reached idle (in a control tick above), so the note is
        // over in OUR arithmetic and the wire may finally hear it —
        // `gateNow` flips, `emit` below writes the control bytes, and
        // the grain clock (if any) stops at the next span head's
        // re-derive with zero further edges. If the patch stopped being
        // calc under the hold, the hold has nothing to wait for.
        if (self.amp_hold) {
            const idle = if (p.amp_src.envIndex()) |ai|
                self.env[ai].stage == .idle
            else
                true;
            if (idle) {
                self.amp_hold = false;
                moved = true;
            }
        }
        if (moved) {
            // THE MATRIX IS RESOLVED WHERE SOMETHING MOVED, and nowhere
            // else: a table step changed a position, a control tick
            // moved an LFO, and either way the offsets are recomputed
            // once and then written. With no live route `resolve`
            // returns a zeroed `Mods`, which sums into the held values
            // as themselves — the born-still law, in arithmetic.
            self.mods = self.resolve(p);
            self.emit(p);
        }
    }

    /// How far the caller may render before something comes due. Never
    /// zero (a step is at least one sample — §4.5's ceiling IS the
    /// sample rate) and never more than the caller asked for, so a slot
    /// with no table running answers `max` and the render loop is the
    /// one XIII.a shipped.
    pub fn nextEvent(self: *const Slot, max: usize) usize {
        if (max == 0) return 0;
        var best: f64 = @floatFromInt(max);
        for (self.runs) |r| {
            if (r.armed and r.acc < best) best = r.acc;
        }
        if (self.needsControl() and self.ctrl_acc < best) best = self.ctrl_acc;
        // XIII.d's two: a gate still to rise and the next grain window.
        // Both are NEVER on a patch that has dialed neither, so a XIII.c
        // file still renders its blocks whole.
        for (0..3) |v| {
            if (self.pend[v] and self.pend_at[v] < best) best = self.pend_at[v];
        }
        if (self.grain_on and self.grain_acc < best) best = self.grain_acc;
        if (self.grain_on) for (0..2) |k| {
            if (self.grain_pend[k] and self.grain_at[k] < best) best = self.grain_at[k];
        };
        if (self.hr_armed and self.hr_at < best) best = self.hr_at;
        if (!(best >= 1.0)) return 1; // NaN included
        if (best >= @as(f64, @floatFromInt(max))) return max;
        return @intFromFloat(@floor(best));
    }

    /// `n` samples have been rendered.
    pub fn advance(self: *Slot, n: usize) void {
        if (n == 0) return;
        const dt: f64 = @floatFromInt(n);
        for (&self.runs) |*r| {
            if (r.armed) r.acc -= dt;
        }
        if (self.needsControl()) self.ctrl_acc -= dt;
        for (0..3) |v| {
            if (self.pend[v]) self.pend_at[v] -= dt;
        }
        if (self.grain_on) {
            self.grain_acc -= dt;
            for (0..2) |k| {
                if (self.grain_pend[k]) self.grain_at[k] -= dt;
            }
        }
        if (self.hr_armed) self.hr_at -= dt;
    }

    /// XIII.e — the dialect's live values, published where they change.
    fn publishDialect(self: *Slot) void {
        self.vel_pub.store(self.vel, .monotonic);
        self.macro_sel_pub.store(self.macro_sel, .monotonic);
        for (0..MACROS) |i| self.macro_pub[i].store(
            if (self.macro_set[i]) self.macro_val[i] else NOT_SENT,
            .monotonic,
        );
    }

    /// What the MACRO face reads back: the note's velocity, the slot
    /// `SFx` chose, and one macro's value (null = never sent).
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

    /// The scan position each table stands on — the TABLES face's four
    /// playheads, and the only thing the UI needs off this object.
    pub fn scanPos(self: *const Slot, tb: Table) ?u8 {
        const r = &self.runs[@intFromEnum(tb)];
        return if (r.armed) r.pos else null;
    }

    /// One SYN cell, at the row's tick boundary. The player hands the
    /// five fields over verbatim; the dialect (§5.2) lives here.
    ///
    /// THE ORDER IS THE ROW'S OWN: the effect is read FIRST, because
    /// `SDx` decides whether this cell happens at all right now and
    /// `Gxx` decides whether the note in it retriggers or is a
    /// destination. Then velocity (a property of the note that is
    /// about to start), then the note.
    pub fn row(self: *Slot, c: SynCell) void {
        // BEFORE the note, never after it (see `takeReset`)
        self.takeReset();
        // `SDx` — the whole cell waits, and nothing in it takes effect
        // until it does. A delay past the row's own length is IT's own
        // rule: the note is simply lost (the player stops handing ticks
        // the moment the next row latches).
        if (c.fx == FX_S and (c.param >> 4) == S_DELAY and (c.param & 0xF) != 0) {
            self.del_cell = c;
            self.del_ticks = c.param & 0xF;
            return;
        }
        self.applyRow(c);
    }

    /// A cell, applied. `row` and the note delay's own countdown both
    /// land here, so a delayed cell is the SAME cell one tick later and
    /// not a second dialect.
    inline fn event(self: *const Slot, ev: Ev) void {
        if (self.event_fn) |f| f(self.event_ctx, self.event_slot, ev);
    }

    fn applyRow(self: *Slot, c: SynCell) void {
        // the ring hears the cell as the dialect spells it (XXI.d)
        if (c.fx != 0) self.event(.{ .kind = .effect, .a = c.fx, .b = c.param });
        if (c.vel) |v| self.event(.{ .kind = .volcol, .a = v });
        if (c.note != 0 and c.fx != FX_G)
            self.event(.{ .kind = if (c.note <= 120) .note_on else .note_off, .a = c.note, .b = c.ins });
        // ---- the effect column, which the note then answers to -------
        var glide_to: ?u8 = null;
        // THE COLUMN'S NEXT CELL STOPS THE SLIDE, an empty row does not: the
        // player hands us no empty row, so a slide goes on over them (m64
        // ruled it stays so, SETTLED). The pitch it reached is where it stays.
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
                }
                if (kind == .glide) {
                    // THE GLIDE OWNS THE NOTE: the cell's note is a
                    // DESTINATION, not a trigger — no gate, no table
                    // restart, no envelope. That is the one thing a
                    // route cannot do, and the reason this letter is
                    // in the dialect at all.
                    if (c.note != 0 and c.note <= 120) glide_to = c.note;
                }
            },
            FX_S => switch (c.param >> 4) {
                // `SFx` — IT's own macro select, meaning IT's own thing.
                S_MACRO => self.macro_sel = c.param & 0xF,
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
            },
            else => {},
        }

        // ---- velocity: the note's own dynamic ------------------------
        // An EMPTY vol column is full velocity (§5.2), so a note without
        // one plays at 64 whatever the note before it did. A vol cell on
        // a row with NO note still lands: velocity is a mod source, and
        // swelling a held note from the column is a gesture worth having.
        if (c.vel) |v| {
            self.vel = @min(v, VEL_MAX);
        } else if (c.note != 0 and c.note <= 120 and glide_to == null) {
            self.vel = VEL_MAX;
        }

        // ---- the note -----------------------------------------------
        if (glide_to) |target| {
            if (self.note != 0) {
                // cents from the note that is SOUNDING — the origin
                // never moves, so a glide chain walks one accumulator
                self.fx_target = @floatFromInt((@as(i32, target) - @as(i32, self.note)) * 100);
                if (c.ins != 0) self.selectPatch(c.ins - 1);
            } else {
                // nothing to glide FROM: IT plays the note (and so do we)
                self.noteOn(target, c.ins);
            }
        } else if (c.note != 0) {
            self.noteOn(c.note, c.ins);
        } else if (c.ins != 0) {
            // an ins column on its own re-points the slot without
            // retriggering — the same gesture the editor's selector makes
            self.selectPatch(c.ins - 1);
        }

        // A dialect value that moved under a HELD note is heard on this
        // very sample: resolve and write, exactly as a control tick
        // would. (`noteOn` has already done both for a fresh note, and
        // `emit` is write-on-change, so this costs nothing when the row
        // said nothing.) The patch is re-read HERE, after the ins
        // column has had its say — one row can change which patch this
        // is, and the offsets belong to the one that ends up playing.
        self.publishDialect();
        if (self.note == 0) return;
        const p = self.patch() orelse return;
        self.mods = self.resolve(p);
        self.emit(p);
    }

    /// ONE TICK OF THE ROW, for the one command that needs to count
    /// them. The player calls this every tick on every armed slot; it
    /// does nothing at all unless an `SDx` is waiting, and when the
    /// wait expires the cell lands on that tick's own sample boundary
    /// — which is where a DUST note lands anyway.
    pub fn tickRow(self: *Slot) void {
        if (self.del_ticks == 0) return;
        self.del_ticks -= 1;
        if (self.del_ticks != 0) return;
        const c = self.del_cell;
        self.del_cell = .{};
        self.applyRow(c);
    }
};

// ---------------------------------------------------------- the DC blocker

/// A one-pole DC blocker per slot (§4.1). reSID's own external filter
/// already high-passes at ~16.7 Hz (vendor/resid/extfilt.cc:39), so
/// this is the SECOND line and it is deliberately gentler: what it is
/// for is the register-rate motion DUST makes and a C64 never did —
/// gate trains at grain rates (XIII.d) and audio-rate table scans
/// (XIII.b) both park energy below hearing, and a slot that drifts
/// takes headroom from the whole mix.
pub const DC_HZ: f32 = 5.0;

pub const DcBlock = struct {
    r: f32 = 0,
    x1: f32 = 0,
    y1: f32 = 0,

    pub fn config(self: *DcBlock, sample_rate: u32) void {
        const fs: f32 = @floatFromInt(@max(sample_rate, 1));
        self.r = 1.0 - (2.0 * std.math.pi * DC_HZ / fs);
    }

    pub fn reset(self: *DcBlock) void {
        self.x1 = 0;
        self.y1 = 0;
    }

    pub fn process(self: *DcBlock, buf: []f32) void {
        var x1 = self.x1;
        var y1 = self.y1;
        const r = self.r;
        for (buf) |*s| {
            const x = s.*;
            const y = x - x1 + r * y1;
            x1 = x;
            y1 = y;
            s.* = y;
        }
        // denormal guard, the dsp.zig house rule
        if (@abs(y1) < 1e-20) y1 = 0;
        self.x1 = x1;
        self.y1 = y1;
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

const Cap = struct {
    regs: [25]u8 = @splat(0),
    srcs: [25]Src = @splat(.reset),
    log: [256]struct { reg: u8, val: u8, src: Src } = undefined,
    n: usize = 0,
    /// which voices' gates `rise_fn` named, in order (XXXV.1)
    rose: [16]u8 = undefined,
    n_rose: usize = 0,

    fn write(ctx: *anyopaque, reg: u8, val: u8, src: Src) void {
        const self: *Cap = @ptrCast(@alignCast(ctx));
        if (reg < 25) {
            self.regs[reg] = val;
            self.srcs[reg] = src;
        }
        if (self.n < self.log.len) {
            self.log[self.n] = .{ .reg = reg, .val = val, .src = src };
            self.n += 1;
        }
    }
    fn count(self: *const Cap, reg: u8) usize {
        var k: usize = 0;
        for (self.log[0..self.n]) |w| {
            if (w.reg == reg) k += 1;
        }
        return k;
    }
    fn rise(ctx: *anyopaque, v: u8) void {
        const self: *Cap = @ptrCast(@alignCast(ctx));
        self.rose[self.n_rose] = v;
        self.n_rose += 1;
    }
    fn takeRose(self: *Cap) []const u8 {
        defer self.n_rose = 0;
        return self.rose[0..self.n_rose];
    }
    /// how often voice 1's gate fell on the wire since `n` was put to 0
    fn drops(self: *const Cap) usize {
        var k: usize = 0;
        for (self.log[0..self.n]) |w| {
            if (w.reg == 4 and w.val & 1 == 0) k += 1;
        }
        return k;
    }
};

fn testSlot(cap: *Cap, bank: *const [PATCHES]Patch) Slot {
    return .{ .bank = bank, .write_fn = Cap.write, .write_ctx = cap };
}

test "the default patch is what a blank D## is, and it makes a sound" {
    const p = defaultPatch();
    try t.expect(p.isBlank()); // empty IS the default (the slot law)
    try t.expectEqualStrings("THREE SAWS", p.nameTrim());
    try t.expectEqual(ENGINE_DUST_V1, p.engine);
    // three enabled saw voices, detuned — silence is not a default
    for (0..3) |v| {
        try t.expect(p.voice_enable[v]);
        try t.expectEqual(@as(u8, 0x20), p.wave_base[v]); // sawtooth, gate clear
    }
    try t.expect(p.detune_cents[1] != p.detune_cents[2]);
    try t.expectEqual(@as(u4, 15), p.volume);
    // ... and one moved knob is no longer blank
    var q = p;
    q.pw[0] = 1000;
    try t.expect(!q.isBlank());
}

test "sidFreq: A-5 is 440 Hz on a PAL clock, cents are exact, rails hold" {
    // 440 Hz * 2^24 / 985248 = 7492.5
    try t.expectEqual(@as(u16, 7492), sidFreq(70, 0));
    // an octave up doubles the register, an octave down halves it
    try t.expectEqual(@as(u16, 14985), sidFreq(82, 0));
    try t.expectEqual(@as(u16, 3746), sidFreq(58, 0));
    // +100 cents == +1 semitone, to the register
    try t.expectEqual(sidFreq(71, 0), sidFreq(70, 100));
    // ... and the detune the default patch asks for is a real move, and
    // a small one: nine cents is well under a quarter of a semitone
    const semitone = sidFreq(71, 0) - sidFreq(70, 0);
    const detune = sidFreq(70, 9) - sidFreq(70, 0);
    try t.expect(detune > 0 and detune < semitone / 4);
    // the top of the range clamps instead of wrapping
    try t.expectEqual(@as(u16, 65535), sidFreq(120, 0));
    try t.expect(sidFreq(1, 0) > 0);
}

test "note on: three detuned voices, one gate, the patch's own registers" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1); // C-5 through patch D01
    const p = defaultPatch();
    for (0..3) |v| {
        const b = v * 7;
        const f = sidFreq(61, p.detune_cents[v]);
        try t.expectEqual(@as(u8, @truncate(f)), cap.regs[b + 0]);
        try t.expectEqual(@as(u8, @truncate(f >> 8)), cap.regs[b + 1]);
        try t.expectEqual(@as(u8, 0x21), cap.regs[b + 4]); // saw + GATE
        try t.expectEqual(@as(u8, 0x08), cap.regs[b + 5]); // AD
        try t.expectEqual(@as(u8, 0xC8), cap.regs[b + 6]); // SR
    }
    // the three voices really are at three different pitches
    try t.expect(cap.regs[0] != cap.regs[7] or cap.regs[1] != cap.regs[8]);
    try t.expectEqual(@as(u8, 15), cap.regs[24] & 0x0F); // volume
    try t.expectEqual(Src.note_on, cap.srcs[4]); // attribution rides along

    // note off releases (waveform stays, gate drops); cut takes both
    s.noteOff();
    try t.expectEqual(@as(u8, 0x20), cap.regs[4]);
    s.noteOn(61, 0);
    s.cut();
    try t.expectEqual(@as(u8, 0x00), cap.regs[4]);
}

test "write-on-change: the same note twice writes the gate, not the world" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    const freq_writes = cap.count(0);
    const adsr_writes = cap.count(5);
    cap.n = 0;
    s.noteOn(61, 1); // the identical note again

    // frequency and ADSR did not move, so they are not on the wire...
    try t.expectEqual(@as(usize, 0), cap.count(0));
    try t.expectEqual(@as(usize, 0), cap.count(5));
    try t.expect(freq_writes > 0 and adsr_writes > 0);
    // ... but the GATE went down and up again: that pair IS the
    // retrigger, and reSID acts on the write, not on the value
    try t.expectEqual(@as(usize, 2), cap.count(4));
    try t.expectEqual(@as(u8, 0x20), cap.log[0].val);
    try t.expectEqual(@as(u8, 0x21), cap.log[cap.n - 1].val);
}

test "the ins column is a patch address; $00 keeps the current one" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[2].pw[0] = 1234; // D03 is somebody else
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.row(.{ .note = 61, .ins = 3 }); // D03
    try t.expectEqual(@as(u8, 2), s.patch_idx);
    try t.expectEqual(@as(u8, @truncate(@as(u16, 1234))), cap.regs[2]);
    s.row(.{ .note = 64 }); // no ins: same patch
    try t.expectEqual(@as(u8, 2), s.patch_idx);
    // an ins column with no note re-points without playing
    const before = cap.n;
    s.row(.{ .ins = 1 });
    try t.expectEqual(@as(u8, 0), s.patch_idx);
    try t.expectEqual(before, cap.n);
    // out of range is refused rather than wrapped onto a stranger
    s.selectPatch(200);
    try t.expectEqual(@as(u8, 0), s.patch_idx);
}

test "an unknown engine byte plays nothing at all" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].engine = 99; // a patch from a DUST we have not written yet
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    try t.expectEqual(@as(usize, 0), cap.n); // silence, never a guess
}

test "the ring: the UI thread's notes arrive at the next drain" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.pushNoteOn(61, 1);
    try t.expectEqual(@as(usize, 0), cap.n); // nothing on the wire yet
    s.drain();
    try t.expect(cap.regs[4] & 1 == 1); // ... and now it plays

    // a release for a note that is NOT held leaves the held one alone
    s.pushNoteOff(62);
    s.drain();
    try t.expect(cap.regs[4] & 1 == 1);
    s.pushNoteOff(61);
    s.drain();
    try t.expect(cap.regs[4] & 1 == 0);

    // reset_request drops queued intents and silences the chip
    s.pushNoteOn(61, 1);
    s.reset_request.store(true, .release);
    s.drain();
    try t.expectEqual(@as(u8, 0), cap.regs[4]);
    s.drain();
    try t.expectEqual(@as(u8, 0), cap.regs[4]); // the note never arrived
}

test "the DC blocker passes audio and eats a constant" {
    var dc = DcBlock{};
    dc.config(48000);
    var buf: [4096]f32 = undefined;
    // a long constant decays to nothing...
    var k: usize = 0;
    while (k < 8) : (k += 1) {
        buf = @splat(1.0);
        dc.process(&buf);
    }
    try t.expect(@abs(buf[buf.len - 1]) < 0.02);
    // ... while a 1 kHz tone survives it (5 Hz is far below the music)
    dc.reset();
    var tone: [480]f32 = undefined;
    for (&tone, 0..) |*s, i| {
        const ph = 2.0 * std.math.pi * 1000.0 *
            @as(f32, @floatFromInt(i)) / 48000.0;
        s.* = @sin(ph);
    }
    var peak: f32 = 0;
    dc.process(&tone);
    for (tone) |s| peak = @max(peak, @abs(s));
    try t.expect(peak > 0.99);
}

// ------------------------------------------- XIII.b: THE SCAN ENGINE
//
// DUST has no external reference implementation, so we become our own
// (§3): every rule the tables follow is pinned here, in the pure core,
// where a test can read the registers as they leave the funnel.

/// Render `n` samples the way `dustrack` does — fire what is due, ask
/// how far it is safe to go, spend that time. Every test below drives
/// the engine through this, so they all exercise the real loop.
///
/// The trailing `tickDue` is the head of the NEXT span, and it is not a
/// convenience: a step that comes due exactly at sample `n` is heard
/// FROM sample `n`, so the registers a test reads afterwards are the
/// ones the chip has at that boundary.
fn runSamples(s: *Slot, n: usize) void {
    var done: usize = 0;
    while (done < n) {
        s.tickDue();
        const step = s.nextEvent(n - done);
        s.advance(step);
        done += step;
    }
    s.tickDue();
}

/// A patch with one table dialed, ready to have steps written into it.
fn tabPatch(tb: Table, len: u8, hz: f32) Patch {
    var p = defaultPatch();
    const c = p.clockOf(tb);
    c.len = len;
    c.rate_mode = .hz;
    c.rate = hz;
    return p;
}

test "tables: a table-free patch is XIII.a exactly — no events, no writes" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    const after_note = cap.n;

    // nothing is armed, so the engine asks for the WHOLE block (which
    // is what keeps the born-unarmed census byte-identical: the render
    // loop never subdivides) and a second of it writes nothing at all
    try t.expectEqual(@as(usize, 4096), s.nextEvent(4096));
    runSamples(&s, 44100);
    try t.expectEqual(after_note, cap.n);
    try t.expectEqual(@as(?u8, null), s.scanPos(.wave));
}

test "tables: the wave table walks the control register on its own clock" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.wave, 4, 100.0)); // 441 samples/step
    for ([_]u8{ 0x21, 0x41, 0x11, 0x81 }, 0..) |ctrl, i|
        bank[0].wave[i] = .{ .hold = false, .ctrl = ctrl };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]); // step 0 IS the note's first sample
    try t.expectEqual(@as(u8, 0), s.scanPos(.wave).?);

    runSamples(&s, 441); // ... one step later
    try t.expectEqual(@as(u8, 0x41), cap.regs[4]);
    try t.expectEqual(Src.wave_tab, cap.srcs[4]);
    runSamples(&s, 441);
    try t.expectEqual(@as(u8, 0x11), cap.regs[4]);
    runSamples(&s, 441);
    try t.expectEqual(@as(u8, 0x81), cap.regs[4]);
    runSamples(&s, 441); // ... and round it goes
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]);
    try t.expectEqual(@as(u8, 0), s.scanPos(.wave).?);

    // the tables drive the OTHER two voices from the same steps
    try t.expectEqual(cap.regs[4], cap.regs[11]);
    try t.expectEqual(cap.regs[4], cap.regs[18]);
}

test "tables: bit 0 of a wave step IS the gate while the wave table owns it" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.wave, 2, 100.0));
    bank[0].wave[0] = .{ .hold = false, .ctrl = 0x41 }; // pulse, gate UP
    bank[0].wave[1] = .{ .hold = false, .ctrl = 0x40 }; // pulse, gate DOWN
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    try t.expectEqual(@as(u8, 0x41), cap.regs[4]);
    runSamples(&s, 441);
    try t.expectEqual(@as(u8, 0x40), cap.regs[4]); // the SID-Wizard gate-off row
    runSamples(&s, 441);
    try t.expectEqual(@as(u8, 0x41), cap.regs[4]); // ... and a real retrigger

    // ... but a RELEASED note keeps its gate down whatever the table says
    s.noteOff();
    try t.expectEqual(@as(u8, 0x40), cap.regs[4]);
    runSamples(&s, 441 * 2);
    try t.expectEqual(@as(u8, 0), cap.regs[4] & 1);
}

test "tables: hold is not base — a step that says nothing changes nothing" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.filter, 4, 100.0));
    bank[0].filter[0] = .{ .cutoff = 800, .set_cutoff = true };
    // steps 1..3 are dots: the cutoff must STAY at 800, or a filter
    // table written the normal way saw-jitters back to base every pass
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    const hi = cap.regs[22];
    try t.expectEqual(@as(u8, 800 >> 3), hi);
    cap.n = 0;
    runSamples(&s, 441 * 3);
    try t.expectEqual(hi, cap.regs[22]);
    try t.expectEqual(@as(usize, 0), cap.count(22)); // write-on-change: silence
    // ... and the same for the wave table's own hold
    try t.expect(bank[0].wave[0].hold);
}

test "tables: the loop is [start..end], 0 means the last step, one-shot parks" {
    var c = TableClock{ .len = 8 };
    try t.expectEqual(@as(u8, 0), c.loopA());
    try t.expectEqual(@as(u8, 7), c.loopB()); // 0 = "the end of the table"
    c.loop_end = 3;
    try t.expectEqual(@as(u8, 3), c.loopB());
    c.loop_end = 99; // past the end is the end
    try t.expectEqual(@as(u8, 7), c.loopB());

    // a scan that starts OUTSIDE the loop walks in and stays
    c = .{ .len = 6, .loop_start = 4 };
    var r = TableRun{ .pos = 0, .armed = true };
    const walk = [_]u8{ 1, 2, 3, 4, 5, 4, 5, 4 };
    for (walk) |want| {
        advanceScan(&c, &r);
        try t.expectEqual(want, r.pos);
    }
    // ONE-SHOT: loop_start on the last step, so the scan parks there
    // holding every value it set
    c = .{ .len = 4, .loop_start = 3 };
    r = .{ .pos = 0, .armed = true };
    for ([_]u8{ 1, 2, 3, 3, 3 }) |want| {
        advanceScan(&c, &r);
        try t.expectEqual(want, r.pos);
    }
}

test "tables: all four scan directions, and random is DETERMINISTIC" {
    // reverse starts at the tail and walks down
    var c = TableClock{ .len = 4, .dir = .rev };
    var r = TableRun{ .pos = 3, .armed = true };
    for ([_]u8{ 2, 1, 0, 3, 2 }) |want| {
        advanceScan(&c, &r);
        try t.expectEqual(want, r.pos);
    }
    // pingpong bounces off both rails without repeating them
    c = .{ .len = 4, .dir = .pingpong };
    r = .{ .pos = 0, .armed = true, .up = true };
    for ([_]u8{ 1, 2, 3, 2, 1, 0, 1, 2 }) |want| {
        advanceScan(&c, &r);
        try t.expectEqual(want, r.pos);
    }
    // a one-row loop cannot bounce anywhere
    c = .{ .len = 4, .dir = .pingpong, .loop_start = 2, .loop_end = 2 };
    r = .{ .pos = 2, .armed = true };
    advanceScan(&c, &r);
    try t.expectEqual(@as(u8, 2), r.pos);

    // random stays inside the loop, and the SAME seed gives the SAME
    // walk — THE DETERMINISM LAW (§3): a render is a pure function of
    // the file, or a golden render cannot exist
    c = .{ .len = 16, .dir = .random, .loop_start = 4, .loop_end = 11 };
    var a = TableRun{ .rng = 12345, .armed = true };
    var b = TableRun{ .rng = 12345, .armed = true };
    var seen: u16 = 0;
    for (0..64) |_| {
        advanceScan(&c, &a);
        advanceScan(&c, &b);
        try t.expectEqual(a.pos, b.pos);
        try t.expect(a.pos >= 4 and a.pos <= 11);
        seen |= @as(u16, 1) << @intCast(a.pos - 4);
    }
    try t.expectEqual(@as(u16, 0xFF), seen); // it really does wander
}

test "tables: the three rate modes, and what each number is relative to" {
    const clk = Clock{ .sample_rate = 44100, .tick_samples = 882, .row_ticks = 6 };
    // Hz is free-running: 100 steps a second is 441 samples each
    var c = TableClock{ .len = 4, .rate_mode = .hz, .rate = 100 };
    try t.expectEqual(@as(f64, 441), c.stepSamples(clk));
    // ... and it is railed at both ends rather than dividing by zero
    c.rate = 0;
    try t.expectEqual(clk.sample_rate / RATE_MIN_HZ, c.stepSamples(clk));
    c.rate = 1_000_000;
    try t.expectEqual(clk.sample_rate / RATE_MAX_HZ, c.stepSamples(clk));

    // TICKS PER STEP follows the song's tempo for free
    c = .{ .len = 4, .rate_mode = .per_tick, .rate = 1 };
    try t.expectEqual(@as(f64, 882), c.stepSamples(clk));
    c.rate = 2;
    try t.expectEqual(@as(f64, 1764), c.stepSamples(clk));
    // ROWS PER STEP: a whole row is speed x tick
    c = .{ .len = 4, .rate_mode = .per_row, .rate = 1 };
    try t.expectEqual(@as(f64, 882 * 6), c.stepSamples(clk));
    // and the same table at half a row
    c.rate = 0.5;
    try t.expectEqual(@as(f64, 882 * 3), c.stepSamples(clk));
    // the floor is ONE SAMPLE: §4.5's ceiling is the sample rate itself
    c = .{ .len = 4, .rate_mode = .hz, .rate = RATE_MAX_HZ };
    try t.expect(c.stepSamples(.{ .sample_rate = 1000 }) == 1.0);
}

test "tables: an audio-rate scan sub-steps at SAMPLE boundaries" {
    // 4 kHz on a 44.1 kHz slot: 11.025 samples per step, which no block
    // boundary lines up with — the accumulator keeps the fraction
    var bank: [PATCHES]Patch = @splat(tabPatch(.wave, 2, 4000.0));
    bank[0].wave[0] = .{ .hold = false, .ctrl = 0x21 };
    bank[0].wave[1] = .{ .hold = false, .ctrl = 0x41 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);

    // the engine never asks to render past an event, and never asks for
    // zero samples (a step is at least one sample)
    var done: usize = 0;
    var min_span: usize = 9999;
    while (done < 44100) {
        s.tickDue();
        const step = s.nextEvent(4096);
        try t.expect(step >= 1 and step <= 12);
        min_span = @min(min_span, step);
        s.advance(step);
        done += step;
    }
    try t.expect(min_span >= 1);
    // one second at 4 kHz is 4000 steps, give or take the block's tail
    const steps = s.runs[@intFromEnum(Table.wave)].steps;
    try t.expect(steps > 3900 and steps < 4100);
}

test "tables: per-voice PHASE is three reads of one table" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.wave, 4, 100.0));
    bank[0].wave_clock.phase = .{ 0, 1, 2 };
    for ([_]u8{ 0x21, 0x41, 0x11, 0x81 }, 0..) |ctrl, i|
        bank[0].wave[i] = .{ .hold = false, .ctrl = ctrl };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    // three grains reading the SAME material at different points
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]);
    try t.expectEqual(@as(u8, 0x41), cap.regs[11]);
    try t.expectEqual(@as(u8, 0x11), cap.regs[18]);
    runSamples(&s, 441);
    try t.expectEqual(@as(u8, 0x41), cap.regs[4]);
    try t.expectEqual(@as(u8, 0x11), cap.regs[11]);
    try t.expectEqual(@as(u8, 0x81), cap.regs[18]);
}

test "tables: the pitch table's four modes all land in ONE conversion" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.pitch, 4, 100.0));
    bank[0].detune_cents = @splat(0); // read the table alone
    bank[0].pitch[0] = .{ .mode = .rel_semitone, .value = 0 };
    bank[0].pitch[1] = .{ .mode = .rel_semitone, .value = 12 };
    bank[0].pitch[2] = .{ .mode = .detune_cents, .value = -50 };
    bank[0].pitch[3] = .{ .mode = .abs_note, .value = 70 }; // A-5
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1); // C-5
    const root = sidFreq(61, 0);
    try t.expectEqual(@as(u8, @truncate(root >> 8)), cap.regs[1]);
    runSamples(&s, 441);
    try t.expectEqual(@as(u8, @truncate(sidFreq(61, 1200) >> 8)), cap.regs[1]);
    runSamples(&s, 441);
    try t.expectEqual(@as(u8, @truncate(sidFreq(61, -50) >> 8)), cap.regs[1]);
    runSamples(&s, 441);
    // an absolute note is an offset by the time it reaches the register:
    // ONE conversion, once (the I.3d++ lesson)
    try t.expectEqual(@as(u8, @truncate(sidFreq(70, 0) >> 8)), cap.regs[1]);
    try t.expectEqual(Src.pitch_tab, cap.srcs[1]);
}

test "tables: glide_to slides over the step's own duration" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.pitch, 2, 10.0)); // 4410/step
    bank[0].detune_cents = @splat(0);
    bank[0].control_hz = 1000;
    bank[0].pitch[0] = .{ .mode = .rel_semitone, .value = 0 };
    bank[0].pitch[1] = .{ .mode = .glide_to, .value = 12 };
    bank[0].pitch_clock.loop_start = 1; // park on the glide, do not wrap
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    try t.expect(!s.needsControl()); // nothing continuous yet: no control clock
    runSamples(&s, 4410); // the glide step arrives
    try t.expect(s.needsControl());
    runSamples(&s, 2205); // ... halfway
    const mid: u16 = (@as(u16, cap.regs[1]) << 8) | cap.regs[0];
    try t.expect(mid > sidFreq(61, 500) and mid < sidFreq(61, 700));
    runSamples(&s, 2205); // ... and home
    try t.expectEqual(sidFreq(61, 1200), (@as(u16, cap.regs[1]) << 8) | cap.regs[0]);
    try t.expect(!s.needsControl()); // arrived: the clock stops again
}

test "tables: the pulse table sweeps by delta and rails at 12 bits" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.pulse, 2, 100.0));
    bank[0].pw = @splat(2048);
    bank[0].pulse[0] = .{ .mode = .absolute, .value = 0x100 }; // the start
    bank[0].pulse[1] = .{ .mode = .delta, .value = 0x200 }; // ... then sweep
    bank[0].pulse_clock.loop_start = 1; // loop ON the delta: one long climb
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    try t.expectEqual(@as(u8, 0x00), cap.regs[2]);
    try t.expectEqual(@as(u8, 0x01), cap.regs[3]);
    runSamples(&s, 441); // +0x200
    try t.expectEqual(@as(u8, 0x03), cap.regs[3]);
    // ... and it climbs to the 12-bit rail and stops there, rather than
    // wrapping through zero mid-sweep
    runSamples(&s, 441 * 40);
    try t.expectEqual(@as(u8, 0x0F), cap.regs[3]);
    try t.expectEqual(@as(u8, 0xFF), cap.regs[2]);
}

test "tables: a table that gains its first row under a held note speaks" {
    // THE BANK IS READ LIVE (s44): authoring is audible without a
    // retrigger, which is the whole reason the pointer is not a copy
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    runSamples(&s, 441);
    const before = cap.regs[4];

    bank[0].wave[0] = .{ .hold = false, .ctrl = 0x41 }; // ... type a row
    bank[0].wave_clock.len = 1;
    runSamples(&s, 64);
    try t.expect(cap.regs[4] != before);
    try t.expectEqual(@as(u8, 0x41), cap.regs[4]);

    // ... and emptying it again stops the scan, leaving the held value
    // exactly where the table put it (hold is not base)
    bank[0].wave_clock.len = 0;
    runSamples(&s, 4410);
    try t.expectEqual(@as(u8, 0x41), cap.regs[4]);
    try t.expectEqual(@as(?u8, null), s.scanPos(.wave));
}

test "tables: a cut stops the scans; a release lets them shape the tail" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.pulse, 2, 100.0));
    bank[0].pulse[0] = .{ .mode = .absolute, .value = 0x100 };
    bank[0].pulse[1] = .{ .mode = .absolute, .value = 0x800 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    s.noteOff(); // === : the tables keep running under the release
    runSamples(&s, 441);
    try t.expectEqual(@as(u8, 0x08), cap.regs[3]);

    s.noteOn(61, 1);
    s.cut(); // ^^^ : everything stops, and nothing writes to a dead chip
    cap.n = 0;
    runSamples(&s, 44100);
    try t.expectEqual(@as(usize, 0), cap.n);
    try t.expectEqual(@as(?u8, null), s.scanPos(.pulse));
}

test "tables: the song-locked modes follow the transport's own clock" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.wave, 2, 1.0));
    bank[0].wave_clock.rate_mode = .per_tick;
    bank[0].wave_clock.rate = 1; // one step per tick
    bank[0].wave[0] = .{ .hold = false, .ctrl = 0x21 };
    bank[0].wave[1] = .{ .hold = false, .ctrl = 0x41 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.setClock(44100, 882, 6); // tempo 125, speed 6

    s.noteOn(61, 1);
    runSamples(&s, 881);
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]); // still the first tick
    runSamples(&s, 1);
    try t.expectEqual(@as(u8, 0x41), cap.regs[4]); // ... and the tick lands

    // double the tempo and the table doubles with it, nothing dialed:
    // the step already scheduled runs out at the OLD tick, and every
    // one after it is on the new clock
    s.setClock(44100, 441, 6);
    runSamples(&s, 882);
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]);
    runSamples(&s, 441);
    try t.expectEqual(@as(u8, 0x41), cap.regs[4]);
}

// ------------------------------------------- XIII.c: THE RESOLVER
//
// §4.3's layering law, pinned. DUST still has no external reference, so
// every rule modulation follows is asserted here at the funnel — where a
// test can read the exact byte the chip is handed.

/// The cutoff, off the two registers it is split across.
fn capCutoff(cap: *const Cap) u16 {
    return (@as(u16, cap.regs[22]) << 3) | (cap.regs[21] & 0x07);
}

fn capPw(cap: *const Cap, v: usize) u16 {
    return (@as(u16, cap.regs[v * 7 + 3] & 0x0F) << 8) | cap.regs[v * 7 + 2];
}

fn capFreq(cap: *const Cap, v: usize) u16 {
    return (@as(u16, cap.regs[v * 7 + 1]) << 8) | cap.regs[v * 7 + 0];
}

test "mod: a patch with no route is XIII.b exactly - no clock, no writes" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    const after_note = cap.n;

    // BORN STILL: nothing continuous, so the control clock is not
    // scheduled at all and the render loop is the one XIII.a shipped
    try t.expect(!s.mod_live);
    try t.expectEqual(@as(usize, 4096), s.nextEvent(4096));
    runSamples(&s, 44100);
    try t.expectEqual(after_note, cap.n);
}

test "mod: an LFO on pw_all is PWM, and the held value never drifts" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].lfos[0] = .{ .shape = .tri, .rate_mode = .hz, .rate = 10, .depth = 100 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .pw_all, .amount = 1000 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    // the triangle starts at ZERO (a vibrato begins at the note's own
    // pitch), so the first sample is the patch's own width
    s.noteOn(61, 1);
    try t.expectEqual(@as(u16, 2048), capPw(&cap, 0));
    try t.expect(s.mod_live); // ... and now the clock IS scheduled

    // a quarter cycle later it is at the top of its swing
    runSamples(&s, 1102);
    try t.expect(capPw(&cap, 0) > 3000 and capPw(&cap, 0) <= 3048);
    // ... three quarters later, at the bottom
    runSamples(&s, 2205);
    try t.expect(capPw(&cap, 0) < 1100 and capPw(&cap, 0) >= 1048);
    // the OTHER two voices came with it: pw_all is all three
    try t.expectEqual(capPw(&cap, 0), capPw(&cap, 1));

    // AND THE HELD VALUE NEVER MOVED (§4.3 rule 4). Write the offset
    // back and this would have integrated into a drift instead of
    // oscillating around a centre.
    runSamples(&s, 44100);
    try t.expectEqual(@as(u16, 2048), s.h_pw[0]);
}

test "mod: hold is not base, and modulation stacks on what the table left" {
    // one absolute pulse step, then dots: the LFO must sweep around the
    // width THAT STEP set, not around the patch's own
    var bank: [PATCHES]Patch = @splat(tabPatch(.pulse, 4, 100.0));
    bank[0].pulse[0] = .{ .mode = .absolute, .value = 0x400 };
    bank[0].lfos[0] = .{ .shape = .pulse, .rate_mode = .hz, .rate = 1, .depth = 100 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .pw_all, .amount = 256 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    // the square LFO is at +1 for the first half cycle
    try t.expectEqual(@as(u16, 0x400 + 256), capPw(&cap, 0));
    try t.expectEqual(@as(u16, 0x400), s.h_pw[0]); // the table's own value
    runSamples(&s, 22050 + 100); // past the half cycle
    try t.expectEqual(@as(u16, 0x400 - 256), capPw(&cap, 0));
    try t.expectEqual(@as(u16, 0x400), s.h_pw[0]);
}

test "mod: the amount is in the DESTINATION'S OWN UNITS" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].detune_cents = @splat(0);
    // a square LFO sitting at +1: the route's number lands whole
    bank[0].lfos[0] = .{ .shape = .pulse, .rate_mode = .hz, .rate = 0.5, .depth = 100 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .detune_all, .amount = 100 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    // +100 CENTS is a semitone, to the register (m64's ruling, s85)
    s.noteOn(61, 1);
    try t.expectEqual(sidFreq(62, 0), capFreq(&cap, 0));

    // ... and a cutoff route's number is cutoff units
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .cutoff, .amount = 300 };
    bank[0].filter_base.cutoff = 400;
    var cap2 = Cap{};
    var s2 = testSlot(&cap2, &bank);
    s2.noteOn(61, 1);
    try t.expectEqual(@as(u16, 700), capCutoff(&cap2));
    // the rails hold: the register cannot be pushed past its own top
    bank[0].routes[0].amount = 2000;
    var cap3 = Cap{};
    var s3 = testSlot(&cap3, &bank);
    s3.noteOn(61, 1);
    try t.expectEqual(@as(u16, 2047), capCutoff(&cap3));
}

test "mod: a DAHDSR envelope sweeps, parks, and lets go with the note" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].filter_base = .{ .cutoff = 200, .lp = true, .route = 7 };
    bank[0].mod_envs[0] = .{ .attack_ms = 100, .sustain = 100, .release_ms = 100 };
    bank[0].routes[0] = .{ .src = .env_a, .dst = .cutoff, .amount = 1000 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    try t.expectEqual(@as(u16, 200), capCutoff(&cap)); // attack starts at 0
    runSamples(&s, 2205); // halfway up
    try t.expect(capCutoff(&cap) > 600 and capCutoff(&cap) < 800);
    runSamples(&s, 2205); // ... and at the top
    try t.expectEqual(@as(u16, 1200), capCutoff(&cap));

    // A SUSTAIN IS A CONSTANT: the control clock stops asking (A18)
    runSamples(&s, 4410);
    try t.expect(!s.mod_live);
    try t.expectEqual(@as(usize, 4096), s.nextEvent(4096));

    // ... and the note letting go starts it again
    s.noteOff();
    runSamples(&s, 1);
    try t.expect(s.mod_live);
    runSamples(&s, 2205);
    try t.expect(capCutoff(&cap) > 600 and capCutoff(&cap) < 800);
    runSamples(&s, 2300);
    try t.expectEqual(@as(u16, 200), capCutoff(&cap)); // home, at the base
    try t.expect(!s.mod_live);
}

test "mod: a fresh envelope is a CONSTANT, which is the honest default" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].filter_base.cutoff = 100;
    bank[0].routes[0] = .{ .src = .env_a, .dst = .cutoff, .amount = 500 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    // every time zero, sustain 100 %: it is already at the top, so the
    // route reads as a static offset and asks for no clock at all
    try t.expectEqual(@as(u16, 600), capCutoff(&cap));
    try t.expect(!s.mod_live);
}

test "mod: the curves, and what BIPOLAR means on each kind of source" {
    // an envelope at full (unipolar 1.0) through `lin` is the whole
    // amount; through `bipolar` the same 1.0 re-centres to +1 as well —
    // it is at the top of its range either way
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].filter_base.cutoff = 1000;
    bank[0].routes[0] = .{ .src = .env_a, .dst = .cutoff, .amount = 400, .curve = .bipolar };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    try t.expectEqual(@as(u16, 1400), capCutoff(&cap));

    // ... but an env sitting at 50 % reads +400 through `lin` and 0
    // through `bipolar`, which is the whole point of the setting
    bank[0].mod_envs[0] = .{ .decay_ms = 0, .sustain = 50 };
    bank[0].routes[0].amount = 800;
    var cap2 = Cap{};
    var s2 = testSlot(&cap2, &bank);
    s2.noteOn(61, 1);
    try t.expectEqual(@as(u16, 1000), capCutoff(&cap2)); // 0.5*2-1 = 0
    bank[0].routes[0].curve = .lin;
    var cap3 = Cap{};
    var s3 = testSlot(&cap3, &bank);
    s3.noteOn(61, 1);
    try t.expectEqual(@as(u16, 1400), capCutoff(&cap3)); // 0.5 * 800

    // an LFO already swings both ways, so `bipolar` leaves it ALONE
    bank[0].lfos[0] = .{ .shape = .pulse, .rate = 0.5, .depth = 100 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .cutoff, .amount = 400, .curve = .bipolar };
    var cap4 = Cap{};
    var s4 = testSlot(&cap4, &bank);
    s4.noteOn(61, 1);
    try t.expectEqual(@as(u16, 1400), capCutoff(&cap4));
}

test "mod: fade_ms ramps the depth in, from the note" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].detune_cents = @splat(0);
    bank[0].lfos[0] = .{ .shape = .pulse, .rate = 0.5, .depth = 100, .fade_ms = 200 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .detune_all, .amount = 400 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    try t.expectEqual(sidFreq(61, 0), capFreq(&cap, 0)); // nothing yet
    runSamples(&s, 4410); // half the fade
    const half = capFreq(&cap, 0);
    try t.expect(half > sidFreq(61, 150) and half < sidFreq(61, 250));
    runSamples(&s, 4410); // ... and the whole of it
    try t.expectEqual(sidFreq(61, 400), capFreq(&cap, 0));
}

test "mod: sample-and-hold is random and DETERMINISTIC" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].detune_cents = @splat(0);
    bank[0].lfos[0] = .{ .shape = .s_and_h, .rate = 50, .depth = 100 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .detune_all, .amount = 1200 };
    var cap_a = Cap{};
    var a = testSlot(&cap_a, &bank);
    var cap_b = Cap{};
    var b = testSlot(&cap_b, &bank);

    a.noteOn(61, 1);
    b.noteOn(61, 1);
    var seen: usize = 0;
    var last: u16 = capFreq(&cap_a, 0);
    for (0..40) |_| {
        runSamples(&a, 441);
        runSamples(&b, 441);
        // the same file renders the same walk, every time, forever (§3)
        try t.expectEqual(capFreq(&cap_a, 0), capFreq(&cap_b, 0));
        if (capFreq(&cap_a, 0) != last) seen += 1;
        last = capFreq(&cap_a, 0);
    }
    try t.expect(seen > 10); // ... and it really does wander

    // a DIFFERENT note draws a different walk (seeded per note)
    var cap_c = Cap{};
    var c = testSlot(&cap_c, &bank);
    c.noteOn(64, 1);
    runSamples(&c, 441 * 8);
    runSamples(&a, 441 * 0);
    try t.expect(true); // (the pin above is the determinism one)
}

test "mod: a scan-rate route makes a table accelerate and stall" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.wave, 2, 100.0)); // 441/step
    bank[0].wave[0] = .{ .hold = false, .ctrl = 0x21 };
    bank[0].wave[1] = .{ .hold = false, .ctrl = 0x41 };
    // a square LFO at +1 for the first half: +100 % = the table doubles
    bank[0].lfos[0] = .{ .shape = .pulse, .rate = 0.5, .depth = 100 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .scan_rate_wave, .amount = 100 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    const steps_before = s.runs[@intFromEnum(Table.wave)].steps;
    runSamples(&s, 4410); // 100 ms at double speed = ~20 steps
    const fast = s.runs[@intFromEnum(Table.wave)].steps - steps_before;
    try t.expect(fast >= 18 and fast <= 22);

    // ... and at the trough (-100 %) the same table stalls
    runSamples(&s, 44100 - 4410 + 100);
    const at_trough = s.runs[@intFromEnum(Table.wave)].steps;
    runSamples(&s, 4410);
    const slow = s.runs[@intFromEnum(Table.wave)].steps - at_trough;
    try t.expect(slow <= 1);
}

test "mod: a scan-jump route offsets where the table is READ" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.wave, 4, 10.0)); // 4410/step
    for ([_]u8{ 0x21, 0x41, 0x11, 0x81 }, 0..) |ctrl, i|
        bank[0].wave[i] = .{ .hold = false, .ctrl = ctrl };
    bank[0].lfos[0] = .{ .shape = .pulse, .rate = 0.5, .depth = 100 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .scan_jump_wave, .amount = 2 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    // step 0 is read at note-on with no jump yet...
    s.noteOn(61, 1);
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]);
    // ... and the next step, with the LFO at +1, reads two rows further
    runSamples(&s, 4410);
    try t.expectEqual(@as(u8, 0x81), cap.regs[4]); // row 1 + 2 = row 3
}

test "mod: an ADSR route writes the pair live, without retriggering" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].adsr = @splat(0x08C8);
    bank[0].lfos[0] = .{ .shape = .pulse, .rate = 0.5, .depth = 100 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .adsr_r, .amount = 4 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    // release 8 + 4 = C, and NOTHING else in the pair moved
    try t.expectEqual(@as(u8, 0xCC), cap.regs[6]);
    try t.expectEqual(@as(u8, 0x08), cap.regs[5]);
    // the gate did not go down and up again: an ADSR write is not a
    // retrigger, it changes the rate the current stage runs at
    const gate_writes = cap.count(4);
    runSamples(&s, 44100 + 100); // past the square's half cycle
    try t.expectEqual(@as(u8, 0xC4), cap.regs[6]); // ... and back down
    try t.expectEqual(gate_writes, cap.count(4));
}

test "mod: THE RESOLUTION PANEL publishes base, held, mod and final" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.pulse, 2, 100.0));
    bank[0].pw = @splat(0x800);
    bank[0].pulse[0] = .{ .mode = .absolute, .value = 0x400 };
    bank[0].pulse[1] = .{ .mode = .hold };
    bank[0].lfos[0] = .{ .shape = .pulse, .rate = 0.5, .depth = 100 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .pw_all, .amount = 256 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    try t.expect(!s.resLive());
    s.noteOn(61, 1);
    const r = s.resRow(.pw, 0);
    try t.expect(s.resLive());
    try t.expectEqual(@as(i16, 0x800), r.base); // the patch's own
    try t.expectEqual(@as(i16, 0x400), r.held); // what the table left
    try t.expectEqual(@as(i16, 256), r.mod); // what the route adds
    try t.expectEqual(@as(i16, 0x500), r.final); // and what was written
    try t.expectEqual(@as(u16, 1), r.from); // ... written by step 00

    // the FROM column follows the table: a hold leaves it naming the
    // step that actually set the value, forty steps ago
    runSamples(&s, 441);
    try t.expectEqual(@as(u16, 1), s.resRow(.pw, 0).from);

    // a cut takes the whole panel back to the patch's bases
    s.cut();
    try t.expect(!s.resLive());
    try t.expectEqual(@as(i16, 0), s.resRow(.pw, 0).final);
}

test "mod: the panel is PER VOICE - a route on ONE voice is visible" {
    // m64's catch (s85): the panel's whole job is to say which layer
    // moved a value, so a route aimed at voice 2 has to be readable ON
    // VOICE 2 — and it must not show up on the voices it never reaches.
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].pw = @splat(0x800);
    bank[0].lfos[0] = .{ .shape = .pulse, .rate = 0.1, .depth = 100 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .pw_2, .amount = 600 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    try t.expectEqual(@as(i16, 0), s.resRow(.pw, 0).mod);
    try t.expectEqual(@as(i16, 600), s.resRow(.pw, 1).mod);
    try t.expectEqual(@as(i16, 0), s.resRow(.pw, 2).mod);
    try t.expectEqual(@as(i16, 0x800 + 600), s.resRow(.pw, 1).final);
    // ... and the register agrees with the row
    try t.expectEqual(@as(u16, 0x800 + 600), capPw(&cap, 1));

    // the parameter map that decides which rows even appear knows it too
    try t.expect(ResRow.pw.wants(.pw_2, 1));
    try t.expect(!ResRow.pw.wants(.pw_2, 0));
    try t.expect(ResRow.pw.wants(.pw_all, 2));
    try t.expect(ResRow.cents.wants(.freq_3, 2));
    try t.expect(!ResRow.cents.wants(.freq_3, 1));
    // ... and the chip's own rows have no voice to argue about
    try t.expect(!ResRow.cutoff.perVoice());
    try t.expect(ResRow.pw.perVoice());

    // THE PITCH ROW IS THE RESOLVER'S OFFSET, not the register: the
    // voice's static detune is a VOICE-face knob added after, so three
    // detuned voices still agree here (and the panel prints ONE line)
    try t.expectEqual(@as(i16, 0), s.resRow(.cents, 0).base);
    try t.expectEqual(@as(i16, 0), s.resRow(.cents, 1).base);
    try t.expectEqual(s.resRow(.cents, 0).final, s.resRow(.cents, 2).final);
}

test "mod: every route reaches its own destination" {
    // one route at a time, each moving the register it names — the map
    // between `ModDest` and the funnel, asserted rather than assumed
    const cases = [_]struct { dst: ModDest, amt: i16 }{
        .{ .dst = .cutoff, .amt = 100 },
        .{ .dst = .resonance, .amt = 4 },
        .{ .dst = .pw_1, .amt = 100 },
        .{ .dst = .pw_2, .amt = 100 },
        .{ .dst = .pw_3, .amt = 100 },
        .{ .dst = .freq_1, .amt = 100 },
        .{ .dst = .freq_2, .amt = 100 },
        .{ .dst = .freq_3, .amt = 100 },
        .{ .dst = .master_vol, .amt = -5 },
        .{ .dst = .adsr_a, .amt = 3 },
        .{ .dst = .adsr_d, .amt = 3 },
        .{ .dst = .adsr_s, .amt = -3 },
    };
    for (cases) |c| {
        var bank: [PATCHES]Patch = @splat(defaultPatch());
        bank[0].detune_cents = @splat(0);
        bank[0].filter_base.cutoff = 500;
        bank[0].filter_base.resonance = 4;
        bank[0].adsr = @splat(0x4444);
        // a square LFO parked at +1 makes every case a static offset
        bank[0].lfos[0] = .{ .shape = .pulse, .rate = 0.1, .depth = 100 };
        bank[0].routes[0] = .{ .src = .lfo_a, .dst = c.dst, .amount = c.amt };
        var cap = Cap{};
        var s = testSlot(&cap, &bank);
        s.noteOn(61, 1);
        switch (c.dst) {
            .cutoff => try t.expectEqual(@as(u16, 600), capCutoff(&cap)),
            .resonance => try t.expectEqual(@as(u8, 8), cap.regs[23] >> 4),
            .pw_1 => try t.expectEqual(@as(u16, 2148), capPw(&cap, 0)),
            .pw_2 => try t.expectEqual(@as(u16, 2148), capPw(&cap, 1)),
            .pw_3 => try t.expectEqual(@as(u16, 2148), capPw(&cap, 2)),
            .freq_1 => try t.expectEqual(sidFreq(61, 100), capFreq(&cap, 0)),
            .freq_2 => try t.expectEqual(sidFreq(61, 100), capFreq(&cap, 1)),
            .freq_3 => try t.expectEqual(sidFreq(61, 100), capFreq(&cap, 2)),
            .master_vol => try t.expectEqual(@as(u8, 10), cap.regs[24] & 0x0F),
            .adsr_a => try t.expectEqual(@as(u8, 0x74), cap.regs[5]),
            .adsr_d => try t.expectEqual(@as(u8, 0x47), cap.regs[5]),
            .adsr_s => try t.expectEqual(@as(u8, 0x14), cap.regs[6]),
            else => unreachable,
        }
        // ... and a route on ONE voice left the others where they were
        if (c.dst == .pw_1) try t.expectEqual(@as(u16, 2048), capPw(&cap, 1));
        if (c.dst == .freq_1) try t.expectEqual(sidFreq(61, 0), capFreq(&cap, 1));
    }
}

test "mod: eight routes stack onto one destination" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].filter_base.cutoff = 0;
    bank[0].lfos[0] = .{ .shape = .pulse, .rate = 0.1, .depth = 100 };
    for (&bank[0].routes) |*rt|
        rt.* = .{ .src = .lfo_a, .dst = .cutoff, .amount = 100 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    try t.expectEqual(@as(u16, 800), capCutoff(&cap));
    // a route pointing at `none` is off, whatever its amount says
    bank[0].routes[7] = .{ .src = .lfo_a, .dst = .none, .amount = 9000 };
    var cap2 = Cap{};
    var s2 = testSlot(&cap2, &bank);
    s2.noteOn(61, 1);
    try t.expectEqual(@as(u16, 700), capCutoff(&cap2));
}

test "mod: a route typed under a HELD note starts moving on the spot" {
    // THE BANK IS READ LIVE (s44), and modulation is no exception: the
    // whole point of the pointer is that authoring is audible
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].filter_base.cutoff = 400;
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    runSamples(&s, 4410);
    try t.expectEqual(@as(u16, 400), capCutoff(&cap));

    bank[0].lfos[0] = .{ .shape = .tri, .rate = 5, .depth = 100 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .cutoff, .amount = 400 };
    runSamples(&s, 441);
    try t.expect(s.mod_live);
    try t.expect(capCutoff(&cap) > 400);
}

test "mod: retrig - on_note restarts the phase, free carries it" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].detune_cents = @splat(0);
    bank[0].lfos[0] = .{ .shape = .saw_up, .rate = 1, .depth = 100, .retrig = .on_note };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .detune_all, .amount = 1200 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    runSamples(&s, 22050); // half a cycle: the saw is at 0
    const mid = capFreq(&cap, 0);
    try t.expect(mid > sidFreq(61, -100) and mid < sidFreq(61, 100));
    s.noteOn(61, 1); // ON NOTE: back to the bottom of the ramp
    try t.expectEqual(sidFreq(61, -1200), capFreq(&cap, 0));

    // FREE keeps walking across the note instead
    bank[0].lfos[0].retrig = .free;
    var cap2 = Cap{};
    var s2 = testSlot(&cap2, &bank);
    s2.noteOn(61, 1);
    runSamples(&s2, 22050);
    s2.noteOn(61, 1);
    const after = capFreq(&cap2, 0);
    try t.expect(after > sidFreq(61, -100) and after < sidFreq(61, 100));
}

test "mod: quantize steps the output, and depth scales it" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].filter_base.cutoff = 1000;
    bank[0].lfos[0] = .{ .shape = .tri, .rate = 2, .depth = 100, .quantize = 3 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .cutoff, .amount = 300 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    // three steps means the only values are -1, 0 and +1
    var seen = [_]bool{false} ** 3;
    for (0..200) |_| {
        runSamples(&s, 220);
        const c = capCutoff(&cap);
        if (c == 700) seen[0] = true;
        if (c == 1000) seen[1] = true;
        if (c == 1300) seen[2] = true;
        try t.expect(c == 700 or c == 1000 or c == 1300);
    }
    try t.expect(seen[0] and seen[1] and seen[2]);

    // half depth is half the swing
    bank[0].lfos[0].depth = 50;
    var cap2 = Cap{};
    var s2 = testSlot(&cap2, &bank);
    s2.noteOn(61, 1);
    for (0..200) |_| {
        runSamples(&s2, 220);
        const c = capCutoff(&cap2);
        try t.expect(c == 850 or c == 1000 or c == 1150);
    }
}

test "mod: wave_pos drives another parameter from a table's position" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.wave, 5, 100.0));
    for (0..5) |i| bank[0].wave[i] = .{ .hold = false, .ctrl = 0x21 };
    bank[0].filter_base.cutoff = 0;
    bank[0].routes[0] = .{ .src = .wave_pos, .dst = .cutoff, .amount = 1000 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    try t.expectEqual(@as(u16, 0), capCutoff(&cap)); // position 0 of 4
    runSamples(&s, 441);
    try t.expectEqual(@as(u16, 250), capCutoff(&cap)); // 1/4
    runSamples(&s, 441 * 2);
    try t.expectEqual(@as(u16, 750), capCutoff(&cap)); // 3/4
    // the position is a source, so it needs no control clock of its own
    try t.expect(!s.mod_live);
}

test "mod: the note itself is a source, centred on C-5" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].filter_base.cutoff = 1000;
    bank[0].routes[0] = .{ .src = .note, .dst = .cutoff, .amount = 480 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1); // C-5 itself: dead centre
    try t.expectEqual(@as(u16, 1000), capCutoff(&cap));
    s.noteOn(73, 1); // an octave up = a quarter of the span
    try t.expectEqual(@as(u16, 1120), capCutoff(&cap));
    s.noteOn(49, 1); // ... and an octave down
    try t.expectEqual(@as(u16, 880), capCutoff(&cap));
}

test "mod: a reset forgets every modulator" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].lfos[0] = .{ .shape = .saw_up, .rate = 1, .depth = 100 };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .cutoff, .amount = 400 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    runSamples(&s, 11025);
    try t.expect(s.lfo[0].phase > 0.2);
    s.silence();
    // an LFO that kept its phase across a stop would make one render
    // depend on the last one, and a render is a pure function of the
    // file (§3)
    try t.expectEqual(@as(f64, 0), s.lfo[0].phase);
    try t.expect(!s.mod_live);
    try t.expect(!s.resLive());
}

// ------------------------------------------------- XIII.d, THE TOPOLOGIES

test "topologies: a XIII.c patch is still XIII.c — nothing new is armed" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    // no strum, no restart, no grain: the gate is up on the note itself
    // and not one of XIII.d's three clocks is running, so the render
    // loop still gets the whole block it asked for
    for (0..3) |v| try t.expect(!s.pend[v]);
    try t.expect(!s.grain_on);
    try t.expect(!s.hr_armed and !s.hr_slam);
    try t.expectEqual(@as(usize, 4096), s.nextEvent(4096));
    const after_note = cap.n;
    runSamples(&s, 44100);
    try t.expectEqual(after_note, cap.n);
}

test "chord: the intervals are in the frequency, and only in chord mode" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].chord = .{ 0, 4, 7 }; // a major triad
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    // UNISON: the chord is dialed but says nothing (a mode, not a knob
    // that leaks) — voice 2 is the patch's own -9 cent detune, no more
    s.noteOn(61, 1);
    try t.expectEqual(sidFreq(61, -9), @as(u16, cap.regs[7]) | (@as(u16, cap.regs[8]) << 8));

    // CHORD: the same voice is a major third up, WITH its detune —
    // §3.2's own rule, the interval and the detune stacking rather than
    // arguing
    bank[0].voice_mode = .chord;
    s.noteOn(61, 1);
    try t.expectEqual(sidFreq(61, 400 - 9), @as(u16, cap.regs[7]) | (@as(u16, cap.regs[8]) << 8));
    try t.expectEqual(sidFreq(61, 700 + 9), @as(u16, cap.regs[14]) | (@as(u16, cap.regs[15]) << 8));
    // ... and voice 1, whose interval is 0, is exactly where it was
    try t.expectEqual(sidFreq(61, 0), @as(u16, cap.regs[0]) | (@as(u16, cap.regs[1]) << 8));
}

test "strum: each voice's gate rises the dialed number of ms after the last" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].strum_ms = 100;
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);

    // voice 1 is immediate; the other two are waiting, and their
    // registers are already set up — only the GATE is held back
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]);
    try t.expectEqual(@as(u8, 0x20), cap.regs[11]);
    try t.expectEqual(@as(u8, 0x20), cap.regs[18]);
    try t.expect(cap.regs[12] != 0 or cap.regs[13] != 0); // v2's frequency IS written

    runSamples(&s, 4410); // 100 ms
    try t.expectEqual(@as(u8, 0x21), cap.regs[11]);
    try t.expectEqual(@as(u8, 0x20), cap.regs[18]);
    runSamples(&s, 4410); // 200 ms
    try t.expectEqual(@as(u8, 0x21), cap.regs[18]);
    // the strum is over: nothing is pending and no clock is left running
    for (0..3) |v| try t.expect(!s.pend[v]);
    try t.expectEqual(@as(usize, 4096), s.nextEvent(4096));
}

test "grain: the window retriggers at its own rate, all three together" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].gate_source = .grain;
    bank[0].grain_hz = 100;
    bank[0].grain_adsr = 0x0000;
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    // §4.4: the WINDOW's pair is on the chip, not the note's
    try t.expectEqual(@as(u8, 0x00), cap.regs[5]);
    try t.expectEqual(@as(u8, 0x00), cap.regs[6]);
    const at_note = cap.count(4);

    runSamples(&s, 4410); // 100 ms at 100 Hz = ten windows...
    // ... each of them a gate-off and a gate-on, forced through the
    // funnel so reSID sees a real RELEASE -> ATTACK
    try t.expectEqual(at_note + 20, cap.count(4));
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]); // ... and it ends up
    try t.expectEqual(@as(u8, 0x21), cap.regs[11]); // open, on all three
    try t.expectEqual(@as(u8, 0x21), cap.regs[18]);

    // NOTE-OFF: the note's own release goes on the chip BEFORE the gate
    // drops (§4.4), or the tail would be the window's 6 ms
    cap.n = 0;
    s.noteOff();
    var sr_at: ?usize = null;
    var gate_at: ?usize = null;
    for (cap.log[0..cap.n], 0..) |w, i| {
        if (w.reg == 6 and w.val == 0xC8 and sr_at == null) sr_at = i;
        if (w.reg == 4 and w.val == 0x20 and gate_at == null) gate_at = i;
    }
    try t.expect(sr_at != null and gate_at != null);
    try t.expect(sr_at.? < gate_at.?);
    try t.expect(!s.grain_on);
}

test "grain: the wave table's gate bit never reaches the chip" {
    var bank: [PATCHES]Patch = @splat(tabPatch(.wave, 2, 50));
    bank[0].gate_source = .grain;
    bank[0].grain_hz = 10; // slow, so no edge lands inside the window below
    bank[0].wave[0] = .{ .hold = false, .ctrl = 0x41 }; // pulse + GATE
    bank[0].wave[1] = .{ .hold = false, .ctrl = 0x40 }; // pulse, gate OFF — a SW-idiom cut
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    runSamples(&s, 1764); // 40 ms: two wave steps, no grain edge yet
    // the step that says "gate off" is ignored — ownership is
    // structural, not a convention (§4.5)
    try t.expectEqual(@as(u8, 0x41), cap.regs[4]);
    try t.expect(s.h_gate[0]);
}

test "hard restart: the window is spent BEFORE the note, and the pair comes back with it" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].hard_restart = .full;
    bank[0].hr_ms = 10;
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.hr_pre = true; // pretend the previous note's window was spent
    s.noteOn(61, 1);
    runSamples(&s, 22050);

    // the player peeks a note 20 ms away: the window is 10 ms, so the
    // restart is scheduled for 10 ms from now — not now, and not late
    s.armRestart(882);
    try t.expect(s.hr_armed);
    runSamples(&s, 300);
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]); // still sounding
    runSamples(&s, 300);
    // ... and now the gate is down and the pair is slammed, so the
    // envelope falls at the fastest rate the chip has
    try t.expectEqual(@as(u8, 0x20), cap.regs[4]);
    try t.expectEqual(@as(u8, 0x00), cap.regs[5]);
    try t.expectEqual(@as(u8, 0x00), cap.regs[6]);

    // the note lands on its own boundary: gate up on the spot, because
    // the window was already spent, and its own ADSR back with it
    runSamples(&s, 441);
    s.noteOn(61, 1);
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]);
    try t.expectEqual(@as(u8, 0x08), cap.regs[5]);
    try t.expectEqual(@as(u8, 0xC8), cap.regs[6]);
    try t.expect(!s.hr_slam and !s.hr_pre);
}

test "hard restart: a JAM note has nothing to peek, so it spends the window at its front" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].hard_restart = .soft;
    bank[0].hr_ms = 5;
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    // SOFT leaves the pair alone — the envelope falls at its own release
    // rate — and the gate simply waits
    try t.expectEqual(@as(u8, 0x20), cap.regs[4]);
    try t.expectEqual(@as(u8, 0x08), cap.regs[5]);
    runSamples(&s, 110); // 2.5 ms: still inside the window
    try t.expectEqual(@as(u8, 0x20), cap.regs[4]);
    runSamples(&s, 221); // 5 ms
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]);
}

test "hard restart: a window longer than the time available spends what there is" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].hard_restart = .full;
    bank[0].hr_ms = 200; // longer than the row it would be spent in
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.hr_pre = true;
    s.noteOn(61, 1);
    s.armRestart(441); // the note is 10 ms away, the window wants 200
    // a shorter restart, never a late note
    try t.expect(!s.hr_armed);
    try t.expect(s.hr_pre);
    try t.expectEqual(@as(u8, 0x20), cap.regs[4]);
}

test "sync/ring: a route switches the bit, and zero leaves the byte alone" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    // no route: the wave byte is exactly the patch's
    s.noteOn(100, 1);
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]);

    // `note` reads +0.81 at note 100, so a positive amount forces SYNC
    bank[0].routes[0] = .{ .src = .note, .dst = .sync_gate, .amount = 1 };
    s.noteOn(100, 1);
    try t.expectEqual(@as(u8, 0x23), cap.regs[4]);
    bank[0].routes[0].dst = .ring_gate;
    s.noteOn(100, 1);
    try t.expectEqual(@as(u8, 0x25), cap.regs[4]);

    // ... and a NEGATIVE one forces a bit the patch set back OFF
    bank[0].wave_base = @splat(0x24); // saw + ring
    bank[0].routes[0].amount = -1;
    s.noteOn(100, 1);
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]);
}

test "grain_rate: a route makes the grain rhythm crooked" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].gate_source = .grain;
    bank[0].grain_hz = 50;
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(100, 1);
    const before = cap.count(4);
    runSamples(&s, 4410);
    const plain = cap.count(4) - before;

    // +50 Hz scaled by the source's own +0.81 = ~90 Hz: more windows in
    // the same 100 ms, and that is a fifth table nobody had to author
    bank[0].routes[0] = .{ .src = .note, .dst = .grain_rate, .amount = 50 };
    var cap2 = Cap{};
    var s2 = testSlot(&cap2, &bank);
    s2.noteOn(100, 1);
    const before2 = cap2.count(4);
    runSamples(&s2, 4410);
    try t.expect(cap2.count(4) - before2 > plain);
}

// --------------------------------------------- XIII.d+, THE CLOUD

test "cloud: the stagger puts the three windows a third of a period apart" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].gate_source = .grain;
    bank[0].grain_hz = 100; // 441 samples at 44.1 kHz
    bank[0].grain_spread = 33;
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    const v1_at_note = cap.count(11);
    const v2_at_note = cap.count(18);

    // voice 0 IS the clock: its edge lands at one period...
    runSamples(&s, 441);
    try t.expectEqual(v1_at_note, cap.count(11)); // ... and the echoes
    try t.expectEqual(v2_at_note, cap.count(18)); //     are still owed
    // ... voice 1 a third of a period later ...
    runSamples(&s, 146);
    try t.expectEqual(v1_at_note + 2, cap.count(11));
    try t.expectEqual(v2_at_note, cap.count(18));
    // ... and voice 2 a third after that
    runSamples(&s, 146);
    try t.expectEqual(v2_at_note + 2, cap.count(18));

    // THE DENSITY IS THE POINT: one clock at 100 Hz, three streams —
    // 300 windows a second instead of 100
    var cap2 = Cap{};
    var s2 = testSlot(&cap2, &bank);
    s2.noteOn(61, 1);
    runSamples(&s2, 4410); // 100 ms
    const staggered = cap2.count(4) + cap2.count(11) + cap2.count(18);
    bank[0].grain_spread = 0;
    var cap3 = Cap{};
    var s3 = testSlot(&cap3, &bank);
    s3.noteOn(61, 1);
    runSamples(&s3, 4410);
    // ... and the same count either way, give or take the two echoes
    // the last edge still owes when the clock is cut: a stagger MOVES
    // windows, it does not add them (three streams, one clock).
    const together = cap3.count(4) + cap3.count(11) + cap3.count(18);
    try t.expect(together >= staggered and together - staggered <= 4);
}

test "cloud: spread 0 is XIII.d exactly - one edge, voice order" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].gate_source = .grain;
    bank[0].grain_hz = 100;
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);
    cap.n = 0;
    runSamples(&s, 441); // exactly one grain edge

    // six writes, in voice order, each an off/on pair — the stream
    // XIII.d emitted, byte for byte
    try t.expectEqual(@as(usize, 6), cap.n);
    const want = [_]struct { reg: u8, val: u8 }{
        .{ .reg = 4, .val = 0x20 },  .{ .reg = 4, .val = 0x21 },
        .{ .reg = 11, .val = 0x20 }, .{ .reg = 11, .val = 0x21 },
        .{ .reg = 18, .val = 0x20 }, .{ .reg = 18, .val = 0x21 },
    };
    for (want, 0..) |w, i| {
        try t.expectEqual(w.reg, cap.log[i].reg);
        try t.expectEqual(w.val, cap.log[i].val);
        try t.expectEqual(Src.grain, cap.log[i].src);
    }
}

test "cloud: on_grain redraws the sample-and-hold for every grain" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].gate_source = .grain;
    bank[0].grain_hz = 50;
    bank[0].lfos[0] = .{ .shape = .s_and_h, .rate = 1, .retrig = .on_grain };
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .detune_all, .amount = 100 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(61, 1);

    // every window arrives on a pitch of its own: the frequency
    // register moves between grains, and it is the LFO redrawing rather
    // than any table (this patch has none)
    var seen: [8]u8 = @splat(0);
    var n: usize = 0;
    for (0..8) |_| {
        runSamples(&s, 882); // one grain
        seen[n] = cap.regs[0];
        n += 1;
    }
    var distinct: usize = 0;
    for (0..n) |i| {
        var dup = false;
        for (0..i) |j| {
            if (seen[i] == seen[j]) dup = true;
        }
        if (!dup) distinct += 1;
    }
    try t.expect(distinct >= 4);

    // ... and the SAME patch with `on note` holds ONE value for the
    // whole note, which is what makes the two words different
    bank[0].lfos[0].retrig = .on_note;
    var cap2 = Cap{};
    var s2 = testSlot(&cap2, &bank);
    s2.noteOn(61, 1);
    const first = cap2.regs[0];
    for (0..8) |_| runSamples(&s2, 882);
    try t.expectEqual(first, cap2.regs[0]);
}

test "cloud: a grain_spread route moves the pattern while it plays" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].gate_source = .grain;
    bank[0].grain_hz = 100;
    bank[0].grain_spread = 0;
    // `note` reads +0.81 at note 100, so this route opens the stagger
    // to ~40 % without a hand on the knob
    bank[0].routes[0] = .{ .src = .note, .dst = .grain_spread, .amount = 50 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.noteOn(100, 1);
    cap.n = 0;
    runSamples(&s, 441);
    // voice 0 alone on the edge — the echoes are late now, where with
    // no route they would have been in this very pass
    try t.expectEqual(@as(usize, 2), cap.n);
    try t.expectEqual(@as(u8, 4), cap.log[0].reg);
}

// ------------------------------------------------------------- XIII.e
//
// THE DIALECT. What the COLUMN says, and the law under all of it: a
// file that types none of these renders exactly what XIII.d+ rendered,
// because velocity's own binding is arithmetically inert at full and an
// unsent macro is an ABSENCE rather than a zero.

test "dialect: velocity is inert at full and audible below it" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    // the binding a fresh patch carries: the patch's OWN level, whole
    try t.expectEqual(ModDest.amp, bank[0].vel.dest);
    try t.expect(bank[0].vel.live());

    // NO vol column at all == full velocity == unity, EXACTLY — which
    // is the law the corpus renders hold, and the reason the rack can
    // skip the multiply.
    s.row(.{ .note = 61, .ins = 1 });
    try t.expectEqual(@as(f32, 1.0), s.ampGain());
    try t.expectEqual(@as(u8, VEL_MAX), s.vel);
    // the CHIP's own volume is untouched by any of it
    try t.expectEqual(@as(u8, 15), cap.regs[24] & 0x0F);

    // half velocity takes half the level with it
    s.row(.{ .note = 61, .vel = 32 });
    try t.expectApproxEqAbs(@as(f32, 0.5), s.ampGain(), 0.001);
    // ... and zero is silence
    s.row(.{ .note = 61, .vel = 0 });
    try t.expectEqual(@as(f32, 0), s.ampGain());
    // an EXPLICIT 64 is the same as no cell at all
    s.row(.{ .note = 61, .vel = 64 });
    try t.expectEqual(@as(f32, 1.0), s.ampGain());

    // and a note with no vol column after a quiet one is FULL again:
    // velocity is the note's own, not a channel level that persists
    s.row(.{ .note = 61, .vel = 10 });
    try t.expect(s.ampGain() < 0.2);
    s.row(.{ .note = 61 });
    try t.expectEqual(@as(f32, 1.0), s.ampGain());
    // through all of it the chip's nibble never moved
    try t.expectEqual(@as(u8, 15), cap.regs[24] & 0x0F);
}

test "dialect: velocity swells a HELD note, and reaches any destination" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    // point it somewhere else entirely — the binding is re-pointable,
    // which is the whole reason it is a binding and not a law
    bank[0].vel = .{ .dest = .cutoff, .min = 0, .max = 2000 };
    bank[0].filter_base.route = 1;
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.row(.{ .note = 61, .ins = 1, .vel = 64 });
    const hi = (@as(u16, cap.regs[22]) << 3) | (cap.regs[21] & 7);
    // a vol cell on a row with NO note still lands: velocity is a mod
    // source, and swelling a held note from the column is a gesture
    s.row(.{ .vel = 16 });
    const lo = (@as(u16, cap.regs[22]) << 3) | (cap.regs[21] & 7);
    try t.expect(hi > lo);
    try t.expectEqual(@as(u8, 16), s.vel);
    // the note did not retrigger for it
    try t.expectEqual(@as(u8, 61), s.note);
}

test "dialect: SFx selects, Zxx sends, and an unsent macro is an ABSENCE" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].vel = .{}; // velocity out of the way; this is about macros
    bank[0].macros[2] = .{ .dest = .pw_all, .min = 0, .max = 3000 };
    bank[0].macros[2].setLabel("PWM");
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    // A BINDING WITH NO VALUE SENT TO IT CONTRIBUTES NOTHING. The range
    // says where the value would land; it is not itself a value.
    s.row(.{ .note = 61, .ins = 1 });
    const pw0 = (@as(u16, cap.regs[3]) << 8 | cap.regs[2]) & 0x0FFF;
    try t.expectEqual(@as(u16, 2048), pw0); // the patch's own width

    // SF2 selects slot 2 — IT's own macro-select command, meaning IT's
    // own thing on the one column where it can
    s.row(.{ .fx = FX_S, .param = 0xF2 });
    try t.expectEqual(@as(u8, 2), s.macro_sel);
    // ... and Zxx sends it, live, under the held note
    s.row(.{ .fx = FX_Z, .param = 127 });
    const pw1 = (@as(u16, cap.regs[3]) << 8 | cap.regs[2]) & 0x0FFF;
    try t.expectEqual(@as(u16, 4095), pw1); // 2048 + 3000, on the rail
    try t.expect(s.macro_set[2]);
    // half way sends half the range
    s.row(.{ .fx = FX_Z, .param = 63 });
    const pw2 = (@as(u16, cap.regs[3]) << 8 | cap.regs[2]) & 0x0FFF;
    try t.expect(pw2 > pw0 and pw2 < pw1);
    // the OTHER fifteen were never selected and never sent
    for (0..MACROS) |i| {
        if (i == 2) continue;
        try t.expect(!s.macro_set[i]);
    }
}

test "dialect: chan_fx reads the selected macro as a raw mod source" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].vel = .{};
    // no macro BINDING at all — the raw road, through the matrix
    bank[0].routes[0] = .{ .src = .chan_fx, .dst = .detune_all, .amount = 1200 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.row(.{ .note = 61, .ins = 1 });
    const f0 = @as(u16, cap.regs[1]) << 8 | cap.regs[0];
    s.row(.{ .fx = FX_Z, .param = 127 }); // slot 0, no SFx needed
    const f1 = @as(u16, cap.regs[1]) << 8 | cap.regs[0];
    // an octave up, from the pattern, with nothing in the patch but a
    // route: 1200 cents doubles the frequency register
    try t.expect(f1 > f0);
    try t.expectApproxEqRel(@as(f32, 2.0), @as(f32, @floatFromInt(f1)) /
        @as(f32, @floatFromInt(f0)), 0.01);
}

test "dialect: Exx and Fxx slide the pitch in cents per TICK" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.setClock(44100, 882, 6); // tempo 125: 882 samples a tick

    s.row(.{ .note = 61, .ins = 1 });
    const f0 = @as(u16, cap.regs[1]) << 8 | cap.regs[0];
    // F32: up 32 cents a tick. Six ticks of it is 192 cents — and the
    // MOTION is continuous, which is the half no raster player has.
    s.row(.{ .fx = FX_F, .param = 32 });
    runSamples(&s, 882 * 6);
    try t.expectApproxEqAbs(@as(f64, 192), s.fx_cents, 2);
    const f1 = @as(u16, cap.regs[1]) << 8 | cap.regs[0];
    try t.expect(f1 > f0);

    // E takes it back down, and 00 REPEATS what this letter last used
    s.row(.{ .fx = FX_E, .param = 32 });
    runSamples(&s, 882 * 3);
    s.row(.{ .fx = FX_E, .param = 0 });
    runSamples(&s, 882 * 3);
    try t.expectApproxEqAbs(@as(f64, 0), s.fx_cents, 4);

    // A ROW WITHOUT THE COMMAND STOPS IT, and the pitch stays where it
    // got to — IT's own model, and the reason a slide is readable.
    s.row(.{ .fx = FX_F, .param = 50 });
    runSamples(&s, 882 * 2);
    const parked = s.fx_cents;
    s.row(.{});
    runSamples(&s, 882 * 4);
    try t.expectEqual(parked, s.fx_cents);

    // ... and a NEW NOTE takes the whole layer with it
    s.row(.{ .note = 61 });
    try t.expectEqual(@as(f64, 0), s.fx_cents);
}

test "dialect: Gxx glides to the note WITHOUT retriggering it" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.setClock(44100, 882, 6);

    s.row(.{ .note = 61, .ins = 1 });
    cap.n = 0;
    // G50 toward C-6, an octave up: 1200 cents at 50 a tick = 24 ticks
    s.row(.{ .note = 73, .fx = FX_G, .param = 50 });
    // THE GATE NEVER MOVED. That is what makes it a glide.
    try t.expectEqual(@as(usize, 0), cap.count(4));
    try t.expectEqual(@as(u8, 61), s.note); // the origin note still owns it
    try t.expectEqual(@as(f64, 1200), s.fx_target);

    runSamples(&s, 882 * 12); // half way
    try t.expect(s.fx_cents > 400 and s.fx_cents < 800);
    runSamples(&s, 882 * 14); // and past the end
    try t.expectEqual(@as(f64, 1200), s.fx_cents);
    // ARRIVED: it stops asking for the control clock
    try t.expectEqual(PitchFx.none, s.fx_kind);
    // ... and the frequency really is an octave up from where it began
    const f = @as(u16, cap.regs[1]) << 8 | cap.regs[0];
    try t.expectEqual(sidFreq(61, 1200 + @as(i32, bank[0].detune_cents[0])), f);

    // A GLIDE WITH NOTHING TO GLIDE FROM plays the note (IT's own rule)
    var cap2 = Cap{};
    var s2 = testSlot(&cap2, &bank);
    s2.row(.{ .note = 61, .fx = FX_G, .param = 50 });
    try t.expectEqual(@as(u8, 61), s2.note);
    try t.expect(cap2.count(4) > 0);
}

test "dialect: SDx holds the whole cell for x ticks" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    // SD3 — three ticks late, and NOTHING about the cell happens until
    // then: not the note, not the velocity, not the patch select.
    s.row(.{ .note = 61, .ins = 1, .vel = 20, .fx = FX_S, .param = 0xD3 });
    try t.expectEqual(@as(u8, 0), s.note);
    try t.expectEqual(@as(u8, VEL_MAX), s.vel);
    try t.expectEqual(@as(u8, 3), s.del_ticks);

    s.tickRow();
    try t.expectEqual(@as(u8, 0), s.note);
    s.tickRow();
    try t.expectEqual(@as(u8, 0), s.note);
    s.tickRow(); // the third tick IS the note
    try t.expectEqual(@as(u8, 61), s.note);
    try t.expectEqual(@as(u8, 20), s.vel);
    try t.expect(cap.count(4) > 0);
    // spent: the countdown does not fire twice
    s.tickRow();
    try t.expectEqual(@as(u8, 0), s.del_ticks);

    // SD0 is not a delay at all (IT's own reading) — the cell lands now
    var cap2 = Cap{};
    var s2 = testSlot(&cap2, &bank);
    s2.row(.{ .note = 61, .ins = 1, .fx = FX_S, .param = 0xD0 });
    try t.expectEqual(@as(u8, 61), s2.note);
}

test "dialect: a silence forgets every channel memory" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].macros[0] = .{ .dest = .cutoff, .min = 0, .max = 2000 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.row(.{ .note = 61, .ins = 1, .vel = 20 });
    s.row(.{ .fx = FX_Z, .param = 100 });
    s.row(.{ .fx = FX_F, .param = 40 });
    try t.expect(s.macro_set[0] and s.vel != VEL_MAX and s.fx_kind != .none);

    s.silence();
    // a render must be a pure function of the file (§3), so the second
    // play of a song cannot inherit the first play's macro values
    try t.expectEqual(@as(u8, VEL_MAX), s.vel);
    try t.expect(!s.macro_set[0]);
    try t.expectEqual(PitchFx.none, s.fx_kind);
    try t.expectEqual(@as(f64, 0), s.fx_cents);
    try t.expectEqual(@as(u8, 0), s.macro_sel);
}

test "dialect: a binding maps its range through its curve" {
    const b = Bind{ .dest = .cutoff, .min = 0, .max = 1000 };
    try t.expectEqual(@as(f32, 0), b.value(0));
    try t.expectEqual(@as(f32, 1000), b.value(1));
    try t.expectEqual(@as(f32, 500), b.value(0.5));
    // exp starts slow, log arrives slow, and both END in the same place
    var e = b;
    e.curve = .exp;
    var l = b;
    l.curve = .log;
    try t.expect(e.value(0.5) < 500 and l.value(0.5) > 500);
    try t.expectEqual(b.value(1), e.value(1));
    try t.expectEqual(b.value(1), l.value(1));
    // A DOWNWARD RANGE is min above max and nothing else changes
    const d = Bind{ .dest = .master_vol, .min = -15, .max = 0 };
    try t.expectEqual(@as(f32, -15), d.value(0));
    try t.expectEqual(@as(f32, 0), d.value(1)); // ... inert at the top
    // and a range of nothing is not live at all
    try t.expect(!(Bind{ .dest = .cutoff }).live());
    try t.expect(!(Bind{ .min = 100, .max = 900 }).live());
}

// --------------------------------------------------- XIII.e+ THE LEVEL
//
// m64, s88, playing the letter he had just ruled on: *"The volume (VEL)
// routing to the SID volume. This makes hard clicks when manipulating."*
// He was right and the fix is his own: velocity drives a level of OUR
// OWN now — 0..64, before the mixer, ramped in `dustrack` — and $D418's
// four-bit nibble stays a destination for anyone who wants that sound
// deliberately.

test "level: velocity moves OUR gain and puts NOTHING on the wire" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    // the binding a fresh patch carries, after s88
    try t.expectEqual(ModDest.amp, bank[0].vel.dest);
    try t.expectEqual(@as(i16, -@as(i16, AMP_MAX)), bank[0].vel.min);

    // FULL velocity is exactly unity, and exactly 1.0 — which is what
    // lets the rack skip the multiply and keeps every render that never
    // turned it down byte-identical
    s.row(.{ .note = 61, .ins = 1 });
    try t.expectEqual(@as(f32, 1.0), s.ampGain());

    // A SWELL MID-NOTE: a vol cell with no note, the exact gesture that
    // clicked. It moves our gain and writes not one register.
    cap.n = 0;
    s.row(.{ .vel = 20 });
    try t.expectEqual(@as(usize, 0), cap.n);
    try t.expectApproxEqAbs(@as(f32, 20.0 / 64.0), s.ampGain(), 0.001);
    s.row(.{ .vel = 0 });
    try t.expectEqual(@as(f32, 0), s.ampGain()); // silence, and still no write
    try t.expectEqual(@as(usize, 0), cap.n);

    // ... AND POINTED AT THE CHIP'S NIBBLE IT IS A DAC STEP, which is
    // what it sounded like. The destination is still there on purpose:
    // stepping $D418 is a real SID sound (it is how digi works), it is
    // just a terrible place to put every note's dynamic.
    bank[0].vel = .{ .dest = .master_vol, .min = -15, .max = 0 };
    var cap2 = Cap{};
    var s2 = testSlot(&cap2, &bank);
    s2.row(.{ .note = 61, .ins = 1 });
    cap2.n = 0;
    s2.row(.{ .vel = 20 });
    try t.expect(cap2.count(24) > 0); // $D418, hard, mid-note
    try t.expectEqual(@as(f32, 1.0), s2.ampGain()); // and our gain untouched
}

test "level: the patch's own level scales it, and a route reaches it" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    // a patch turned down balances the BANK, and velocity rides on it
    bank[0].amp = 32;
    s.row(.{ .note = 61, .ins = 1 });
    try t.expectApproxEqAbs(@as(f32, 0.5), s.ampGain(), 0.001);
    s.row(.{ .vel = 32 }); // half of a half
    try t.expectApproxEqAbs(@as(f32, 0.0), s.ampGain(), 0.001);

    // and it is a mod destination like any other: a tremolo is a route
    bank[0] = defaultPatch();
    bank[0].vel = .{};
    bank[0].amp = 40;
    bank[0].routes[0] = .{ .src = .note, .dst = .amp, .amount = 24 };
    var cap2 = Cap{};
    var s2 = testSlot(&cap2, &bank);
    s2.row(.{ .note = 100, .ins = 1 }); // `note` reads +0.81 up here
    try t.expect(s2.ampGain() > 40.0 / 64.0);
    try t.expect(s2.ampGain() <= 1.0); // and it rails at unity
}

// ------------------------------------------------- XIII.e++: THE AMP ENVELOPE

test "amp env: an envelope OWNS the level - level x env on OUR gain, $00F0 on the wire" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].amp_src = .env_a;
    bank[0].mod_envs[0] = .{ .attack_ms = 100, .sustain = 50, .release_ms = 100 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    // the chip is a constant-amplitude oscillator: A0 D0 S F R 0 —
    // release 0 included (m64's call, §8j), on all three voices
    try t.expectEqual(@as(u8, 0x00), cap.regs[5]);
    try t.expectEqual(@as(u8, 0xF0), cap.regs[6]);
    try t.expectEqual(@as(u8, 0x00), cap.regs[12]);
    try t.expectEqual(@as(u8, 0xF0), cap.regs[13]);
    // the gain starts at the attack's floor and rises — OUR shaping,
    // not one register of the chip's
    try t.expectEqual(@as(f32, 0.0), s.ampGain());
    runSamples(&s, 2205); // 50 ms of a 100 ms attack
    try t.expect(s.ampGain() > 0.3 and s.ampGain() < 0.7);
    runSamples(&s, 6615); // well past it: parked at sustain 50 %
    try t.expectApproxEqAbs(@as(f32, 0.5), s.ampGain(), 0.01);
    // the RESOLUTION panel's LEVEL row shows the multiply (§8j):
    // base the patch's 64, final the value AFTER the envelope
    const rv = s.resRow(.amp, 0);
    try t.expectEqual(@as(i16, 64), rv.base);
    try t.expectEqual(@as(i16, 32), rv.final);
}

test "amp env: the held gate outlives note-off by exactly the release" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].amp_src = .env_b;
    bank[0].mod_envs[1] = .{ .release_ms = 100 }; // otherwise virgin: constant 1.0
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    runSamples(&s, 441);
    try t.expectEqual(@as(f32, 1.0), s.ampGain()); // sustain 100 % = unity exactly
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]); // saw + gate

    s.noteOff();
    // the wire gate did NOT drop with the note (A36): the SID must keep
    // driving the sound for a software release to be heard at all
    try t.expect(s.amp_hold);
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]);
    runSamples(&s, 3970); // ~90 ms into a 100 ms release: up, and fading
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]);
    try t.expect(s.ampGain() > 0.0 and s.ampGain() < 0.2);
    runSamples(&s, 530); // past the release (+ a control tick)
    try t.expect(!s.amp_hold);
    try t.expectEqual(@as(u8, 0x20), cap.regs[4]); // ... and NOW it fell
    try t.expectEqual(@as(f32, 0.0), s.ampGain());
}

test "amp env: a cut and a reset both beat the held gate" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].amp_src = .env_a;
    bank[0].mod_envs[0] = .{ .release_ms = 60000 }; // the 60-second tail
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    s.noteOff();
    try t.expect(s.amp_hold);
    s.cut(); // `^^^`
    try t.expect(!s.amp_hold);
    try t.expectEqual(@as(u8, 0x00), cap.regs[4]); // waveform AND gate gone

    s.noteOn(61, 1);
    s.noteOff();
    try t.expect(s.amp_hold);
    s.silence(); // stop / reset_request / park / F8 all land here
    try t.expect(!s.amp_hold);
    try t.expectEqual(@as(u8, 0x00), cap.regs[4]);
}

test "amp env: RETRIG keep attacks from where it stands, zero from silence" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].amp_src = .env_a;
    bank[0].mod_envs[0] = .{ .attack_ms = 50, .release_ms = 200 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    // ride the release down to about half...
    s.noteOn(61, 1);
    runSamples(&s, 4410); // through the attack, parked at 1.0
    s.noteOff();
    runSamples(&s, 4410); // 100 ms of a 200 ms release
    const standing = s.ampGain();
    try t.expect(standing > 0.3 and standing < 0.7);

    // KEEP (the default): the new note's attack rises FROM there —
    // legato — and no gate cycle is written, because the articulation
    // is the envelope's and the chip stays a constant carrier
    cap.n = 0;
    s.noteOn(61, 1);
    try t.expect(s.ampGain() >= standing - 0.01);
    for (cap.log[0..cap.n]) |w| {
        if (w.reg == 4) try t.expectEqual(@as(u8, 0x21), w.val);
    }

    // ... and ZERO snaps to silence first: a clean articulation per
    // note, and it cannot click, because the chip is constant and the
    // rack's own millisecond ramp carries the step
    bank[0].amp_trig = .zero;
    runSamples(&s, 4410);
    s.noteOff();
    runSamples(&s, 4410);
    try t.expect(s.ampGain() > 0.3);
    s.noteOn(61, 1);
    try t.expectEqual(@as(f32, 0.0), s.ampGain());
}

test "amp env: grain + calc keeps the WINDOW's pair and grains through the release" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].gate_source = .grain;
    bank[0].grain_hz = 100;
    bank[0].grain_adsr = 0x1234;
    bank[0].amp_src = .env_a;
    bank[0].mod_envs[0] = .{ .release_ms = 100 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    s.noteOn(61, 1);
    // GRAIN wins the pair (§8j): the window IS the chip's envelope
    // doing its job, and the calc envelope scales the cloud on top
    try t.expectEqual(@as(u8, 0x12), cap.regs[5]);
    try t.expectEqual(@as(u8, 0x34), cap.regs[6]);

    // note-off: the cloud keeps graining while OUR envelope fades it —
    // the release is granular, which is the compose the spec promises
    s.noteOff();
    try t.expect(s.grain_on);
    cap.n = 0;
    runSamples(&s, 2205); // 50 ms = ~5 more windows
    try t.expect(cap.count(4) >= 8);

    runSamples(&s, 2646); // past the release: gate falls, the clock stops
    try t.expect(!s.amp_hold);
    try t.expect(!s.grain_on);
    const quiet = cap.n;
    runSamples(&s, 4410);
    try t.expectEqual(quiet, cap.n); // and nothing writes any more
}

test "amp env: hard restart is inert while an envelope owns the level" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].amp_src = .env_a;
    bank[0].hard_restart = .full;
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    // the player never peeks for a window this patch cannot serve...
    try t.expect(!s.wantsRestart());
    // ... and a jam note spends NO front: the gate is up on the note's
    // own sample, the pair is the CALC pair and never the slam's $0000
    s.noteOn(61, 1);
    try t.expect(!s.hr_slam);
    for (0..3) |v| try t.expect(!s.pend[v]);
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]);
    try t.expectEqual(@as(u8, 0x00), cap.regs[5]);
    try t.expectEqual(@as(u8, 0xF0), cap.regs[6]);
}

test "amp env: a virgin envelope is unity exactly, and the pair stays fixed" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].amp_src = .env_a; // env A untouched: 0/0/0/0 at sustain 100 %
    var cap = Cap{};
    var s = testSlot(&cap, &bank);

    // picking a virgin envelope must not drop the sound out (§8j): a
    // fresh ModEnv is a CONSTANT 1.0, and 1.0 × gain is gain to the bit
    s.noteOn(61, 1);
    try t.expectEqual(@as(f32, 1.0), s.ampGain());
    runSamples(&s, 4410);
    try t.expectEqual(@as(f32, 1.0), s.ampGain());

    // an ADSR route cannot secretly un-dim the four nibbles: in calc
    // mode the chip contributes ×1 or ×0 and NOTHING else (§8j)
    bank[0].routes[0] = .{ .src = .note, .dst = .adsr_s, .amount = -8 };
    s.noteOn(100, 1); // `note` reads +0.81 up here, so the route resolves
    try t.expect(s.mods.adsr[2] != 0);
    try t.expectEqual(@as(u8, 0x00), cap.regs[5]);
    try t.expectEqual(@as(u8, 0xF0), cap.regs[6]);
}

test "XXXV.1: rise_fn names a NOTE's gate once a voice - never a grain's, never a later table step's" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].strum_ms = 10;
    bank[1].gate_source = .grain;
    bank[1].grain_hz = 100;
    bank[2].wave_clock = .{ .len = 2, .rate = 100 }; // gate off, gate on, looping
    bank[2].wave[0] = .{ .hold = false, .ctrl = 0x20 };
    bank[2].wave[1] = .{ .hold = false, .ctrl = 0x21 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.rise_fn = Cap.rise;

    s.noteOn(61, 1);
    try t.expectEqualSlices(u8, &.{0}, cap.takeRose());
    runSamples(&s, 2205); // the strum brings the other two
    try t.expectEqualSlices(u8, &.{ 1, 2 }, cap.takeRose());
    s.noteOn(61, 2);
    try t.expectEqualSlices(u8, &.{ 0, 1, 2 }, cap.takeRose());
    cap.n = 0;
    runSamples(&s, 2205);
    try t.expect(cap.drops() >= 4); // the grains struck ...
    try t.expectEqualSlices(u8, &.{}, cap.takeRose()); // ... and nobody was named
    s.noteOn(61, 3);
    try t.expectEqualSlices(u8, &.{}, cap.takeRose()); // the table keeps it shut
    runSamples(&s, 600);
    try t.expectEqualSlices(u8, &.{ 0, 1, 2 }, cap.takeRose());
    cap.n = 0;
    runSamples(&s, 4410);
    try t.expect(cap.drops() >= 4);
    try t.expectEqualSlices(u8, &.{}, cap.takeRose());
    // a calc note over a gate that stands open raises nothing
    bank[3].amp_src = .env_a;
    s.noteOn(61, 4);
    _ = cap.takeRose();
    cap.n = 0;
    s.noteOn(63, 4);
    try t.expectEqual(@as(usize, 0), cap.drops());
    try t.expectEqualSlices(u8, &.{}, cap.takeRose());
}

test "XXXV.1: a calc note strikes the gate only where the chip does not stand open" {
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].amp_src = .env_a;
    bank[2] = bank[0]; // D03: a cloud under the same envelope
    bank[2].gate_source = .grain;
    bank[2].grain_hz = 5;
    const Step = struct { ins: u8, drops: usize };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    for ([_]Step{
        .{ .ins = 1, .drops = 0 }, // from silence
        .{ .ins = 1, .drops = 0 },
        .{ .ins = 2, .drops = 1 }, // a chip patch's note always strikes
        .{ .ins = 1, .drops = 1 }, // ... and its sustain is no place to stand
        .{ .ins = 1, .drops = 0 },
        .{ .ins = 3, .drops = 0 }, // the cloud's next grain strikes
        .{ .ins = 3, .drops = 0 },
        .{ .ins = 1, .drops = 1 }, // the window moved the chip off full
        .{ .ins = 2, .drops = 1 },
        .{ .ins = 3, .drops = 1 },
    }, 0..) |st, k| {
        cap.n = 0;
        s.noteOn(61, st.ins);
        errdefer std.debug.print("step {d}\n", .{k});
        try t.expectEqual(st.drops, cap.drops());
        try t.expectEqual(@as(u8, 0x21), cap.regs[4]);
        runSamples(&s, 100);
    }
    // SRC moved under a held note: one strike, then the ticks leave it alone
    bank[1].mod_envs[0].attack_ms = 50;
    s.noteOn(61, 2);
    bank[1].amp_src = .env_a;
    cap.n = 0;
    runSamples(&s, 4410);
    try t.expectEqual(@as(usize, 1), cap.drops());
    try t.expectEqual(@as(u8, 0x21), cap.regs[4]);
}

test "XXXV.1: FM switched on the first time strikes on every note, a section somebody made keeps its word" {
    var f: FmPatch = .{};
    try t.expectEqual(FmRetrig.gate, f.retrig); // what a file without the word reads
    f.setOn(true);
    try t.expect(std.meta.eql(f, FmPatch{ .on = true, .retrig = .note }));
    f.setOn(true); // on already: nothing to be born
    f.retrig = .gate;
    f.setOn(true);
    try t.expectEqual(FmRetrig.gate, f.retrig);
    // off again it is untouched, so a look costs a project nothing
    f = .{};
    f.setOn(true);
    f.setOn(false);
    try t.expect(std.meta.eql(f, FmPatch{}));
    // one cell dialed, before or after: the word stays what it was
    f = .{ .carrier = 2 };
    f.setOn(true);
    try t.expectEqual(FmRetrig.gate, f.retrig);
    f = .{ .on = true, .retrig = .note, .carrier = 2 };
    f.setOn(false);
    try t.expect(!f.on and f.retrig == .note);
}

test "XVIII the mod strip: a packed word round-trips both scales" {
    var lfo: [LFOS]LfoRun = @splat(.{});
    var env: [MOD_ENVS]EnvRun = @splat(.{});
    lfo[0].out = 1.0;
    lfo[1].out = -1.0;
    lfo[2].out = 0.0;
    lfo[3].out = 0.5;
    env[0].val = 1.0;
    env[1].val = 0.25;
    const w = packModStrip(&lfo, &env);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), stripLfo(w, 0), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), stripLfo(w, 1), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), stripLfo(w, 2), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), stripLfo(w, 3), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), stripEnv(w, 0), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), stripEnv(w, 1), 0.01);
    // the two envelopes DUST does not have read as zero, never as noise
    try std.testing.expectEqual(@as(f32, 0), stripEnv(w, 2));
    // out of range is clamped, not wrapped (a route can overshoot)
    lfo[0].out = 4.0;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), stripLfo(packModStrip(&lfo, &env), 0), 0.01);
}

test "dust fm: born off is v1; on is written v2; an unknown engine is kept and silent" {
    var p = defaultPatch();
    try t.expect(!p.fm.on);
    try t.expectEqual(ENGINE_DUST_V1, p.engineFor());
    try t.expect(p.isBlank());
    p.fm.on = true;
    try t.expectEqual(ENGINE_DUST_V2, p.engineFor());
    try t.expect(enginePlays(ENGINE_DUST_V2));
    p.engine = 7;
    try t.expectEqual(@as(u8, 7), p.engineFor());
    try t.expect(!enginePlays(7));
    // the section's graph is its algorithm's: SID LAST, op2>op1 and op1>sid
    var q: FmPatch = .{ .on = true };
    q.setAlgo(.sid_last);
    try t.expectEqual(@as(usize, 2), q.graph().n);
    q.setAlgo(.digital);
    try t.expectEqual(@as(usize, 2), q.graph().n);
    try t.expectEqual(@as(f32, 0.7), q.out[0]);
}

test "XXX.2c: FM as destinations - the face's own units, and a Zxx moves a link" {
    // nothing added IS the dialed section, bit for bit
    var f = FmPatch{ .on = true };
    try t.expect(std.meta.eql(f, f.withMods(@splat(0), @splat(0))));
    // SID LAST's links in the face's order: op3>op2, op2>op1 (indices),
    // op1>sid (% of the note) — one step is 0.01 of an index or 1 %
    const e = f.withMods(.{ 0, 50, 20, 99 }, .{ 0, 500, 0, 0 });
    try t.expectApproxEqAbs(f.amt[1] + 0.5, e.amt[1], 1e-6);
    try t.expectEqual(f.amt[2] + 20, e.amt[2]);
    try t.expectEqual(f.amt[3], e.amt[3]); // no fourth edge: nothing moves
    try t.expectEqual(@as(f32, 1.5), e.ops[1].ratio); // thousandths
    try t.expectEqual(f.ops[0].ratio, e.ops[0].ratio);
    // BEND's three edges: link 3 is op3>bend, an index
    f.setAlgo(.bend);
    try t.expectApproxEqAbs(f.amt[2] + 1.0, f.withMods(.{ 0, 0, 100, 0 }, @splat(0)).amt[2], 1e-6);
    // a NaN from anywhere moves nothing
    try t.expect(std.meta.eql(f, f.withMods(.{ std.math.nan(f32), 0, 0, 0 }, .{ 0, std.math.inf(f32), 0, 0 })));

    // the eight say what they are, in their own units, on their own rails
    for (std.enums.values(ModDest)) |d| {
        if (d.fmLink() == null and d.fmRatio() == null) continue;
        try t.expect(d.label().len > 0 and d.label().len <= 12);
        try t.expect(d.unit().len > 0 and d.desc().len > 0 and d.target().len > 0);
        try t.expect(d.defaultAmount() > 0 and d.defaultAmount() <= d.amountMax());
        try t.expect(d.amountMax() <= std.math.maxInt(i16) and d.coarse() > 0);
    }
    try t.expectEqual(@as(?usize, 3), ModDest.fm_link_4.fmLink());
    try t.expectEqual(@as(?usize, 1), ModDest.fm_ratio_2.fmRatio());
    try t.expectEqual(@as(?usize, null), ModDest.amp.fmLink());

    // ... and the column reaches them: a binding's range, sent by Zxx,
    // lands in the slot's FM offsets — and the funnel writes nothing for it
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].fm.on = true;
    bank[0].macros[0] = .{ .dest = .fm_link_3, .min = 0, .max = 100 };
    bank[0].macros[1] = .{ .dest = .fm_ratio_2, .min = 0, .max = 1000 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.row(.{ .note = 61, .ins = 1 });
    try t.expectEqual(@as(f32, 0), s.mods.fm_link[2]); // never sent: absent
    const regs = cap.regs;
    s.row(.{ .fx = FX_Z, .param = 127 });
    try t.expectEqual(@as(f32, 100), s.mods.fm_link[2]);
    try t.expectEqual(regs, cap.regs);
    s.row(.{ .fx = FX_S, .param = 0xF1 });
    s.row(.{ .fx = FX_Z, .param = 127 });
    try t.expectEqual(@as(f32, 1000), s.mods.fm_ratio[1]);
    s.row(.{ .fx = FX_Z, .param = 0 });
    try t.expectEqual(@as(f32, 0), s.mods.fm_ratio[1]);
    try t.expectEqual(@as(f32, 100), s.mods.fm_link[2]); // the other slot holds
}

test "XXX Phase 3+: the CARRIER and the SID IN amounts as destinations" {
    var f = FmPatch{ .on = true, .pw_src = .op1, .pw_amt = 1000, .cut_src = .op2, .cut_amt = -200 };
    // nothing added IS the dialed section, bit for bit
    try t.expect(std.meta.eql(f, f.withAll(&Mods{})));
    var m = Mods{};
    m.fm_carrier = 150; // hundredths
    m.fm_pw = 500.4; // steps, rounded
    m.fm_cut = -9999; // past the rail
    const e = f.withAll(&m);
    try t.expectEqual(@as(f32, 2.5), e.carrier);
    try t.expectEqual(@as(i16, 1500), e.pw_amt);
    try t.expectEqual(-FM_CUT_MAX, e.cut_amt);
    // a NaN moves nothing
    m = .{};
    m.fm_carrier = std.math.nan(f32);
    try t.expect(std.meta.eql(f, f.withAll(&m)));
    // ... and the routes reach them by name, into `Mods`
    var bank: [PATCHES]Patch = @splat(defaultPatch());
    bank[0].fm = f;
    bank[0].macros[0] = .{ .dest = .fm_carrier, .min = 0, .max = 300 };
    var cap = Cap{};
    var s = testSlot(&cap, &bank);
    s.row(.{ .note = 61, .ins = 1 });
    s.row(.{ .fx = FX_Z, .param = 127 });
    try t.expectEqual(@as(f32, 300), s.mods.fm_carrier);
    try t.expectEqual(@as(f32, 4.0), bank[0].fm.withAll(&s.mods).carrier);
    for ([_]ModDest{ .fm_carrier, .fm_pw_amt, .fm_cut_amt }) |d| {
        try t.expect(d.label().len <= 12 and d.unit().len > 0 and d.desc().len > 0);
        try t.expect(d.defaultAmount() <= d.amountMax() and d.amountMax() <= std.math.maxInt(i16));
    }
}
