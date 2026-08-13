//! DUST — the DUET-native SID synth (block XIII). THE PURE CORE.
//!
//! `docs/DESIGN-DUST.md` is the authority; this file is §4 made real.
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
const rig = @import("rig.zig"); // Model + MAX_DUST/DUST_BASE (pure too)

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

/// PAL, the clock every DUET SID runs at (engine.PAL_CLOCK, restated so
/// this module stays dependency-free — `dust_clock_matches_engine` in
/// the player test root pins the two together).
pub const PAL_CLOCK: f64 = 985248.0;

// ------------------------------------------------------------ the patch

pub const VoiceMode = enum(u2) { unison, grain, chord };
pub const GateSource = enum(u1) { wave_table, grain };
pub const HardRestart = enum(u2) { off, soft, full };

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

/// One patch. XIII.a's fields plus XIII.b's four tables — every later
/// letter appends, and the `.zon` block reads absent fields as the
/// default, so a patch written by any build opens in any other.
pub const Patch = struct {
    engine: u8 = ENGINE_DUST_V1,
    name: [NAME_LEN]u8 = @splat(0),
    /// PER PATCH (§5.2): a 6581 patch is a 6581 sound. Applied at
    /// note-on — reSID's `set_chip_model` swaps static table pointers
    /// and allocates nothing (vendor/resid/sid.cc:58).
    model: rig.Model = .mos6581,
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
    /// The filter the note STARTS from — XIII.b's filter table writes
    /// over the held state from here (§4.2's `filter_base`).
    filter_base: FilterBase = .{},
    /// $D418's low nibble — the chip's master volume.
    volume: u4 = 15,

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
};

pub const WriteFn = *const fn (ctx: *anyopaque, reg: u8, val: u8, src: Src) void;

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
pub const Slot = struct {
    /// THE BANK, LIVE (s44): a pointer into the session's own array, so
    /// an edit is audible on the next note with no rebuild and no copy
    /// to fall behind. Null = nothing armed yet.
    bank: ?*const [PATCHES]Patch = null,
    /// The slot's CURRENT PATCH (§6.1) — the ins column sets it at
    /// note-on, the editor sets it by hand, the `.zon` saves it. One
    /// fact, the slot owns it, last writer wins.
    patch_idx: u8 = 0,

    write_fn: WriteFn = nullWrite,
    write_ctx: *anyopaque = &null_ctx,

    /// The held note (IT encoding) and whether its gate is up.
    note: u8 = 0,
    gate: bool = false,
    /// The chip model the instance is currently built/switched to —
    /// the rack compares it against the patch at note-on.
    model: rig.Model = .mos6581,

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
    /// UI sets it on arm/park/stop; the audio thread silences the chip
    /// and forgets every held value at the next span head.
    reset_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The UI's note flash — bumped by a real note start only.
    note_trig: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// What the UI draws in the rack and on the strip: the patch that
    /// last sounded, published from the audio thread.
    patch_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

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
        if (p.engine != ENGINE_DUST_V1) return null;
        return p;
    }

    pub fn selectPatch(self: *Slot, idx: u8) void {
        if (idx >= PATCHES) return;
        self.patch_idx = idx;
        self.patch_pub.store(idx, .monotonic);
    }

    /// The write funnel. Everything DUST puts on the chip goes through
    /// here: one shadow compare, one attribution, one call.
    fn put(self: *Slot, reg: u8, val: u8, src: Src) void {
        if (reg >= self.shadow.len) return;
        if (self.shadow_set[reg] and self.shadow[reg] == val) return;
        self.shadow[reg] = val;
        self.shadow_set[reg] = true;
        self.blk_writes +%= 1;
        self.write_fn(self.write_ctx, reg, val, src);
    }

    /// Force a register out even when the shadow agrees — the gate's
    /// own need: a retrigger writes gate-off and gate-on inside one
    /// span, and reSID's envelope generator acts on the WRITE, not on
    /// the value (EnvelopeGenerator::writeCONTROL_REG), so the pair is
    /// a real RELEASE->ATTACK transition and neither half may be
    /// swallowed by a compare.
    fn putForce(self: *Slot, reg: u8, val: u8, src: Src) void {
        if (reg >= self.shadow.len) return;
        self.shadow[reg] = val;
        self.shadow_set[reg] = true;
        self.blk_writes +%= 1;
        self.write_fn(self.write_ctx, reg, val, src);
    }

    /// Gate is a HELD VALUE (§4.3): bit 0 of the control register
    /// cannot be written on its own, so every control write composites
    /// it — `ctrl = (wave & 0xFE) | held_gate`.
    fn ctrlByte(wave: u8, gate: bool) u8 {
        return (wave & 0xFE) | @intFromBool(gate);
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

        // THE RETRIGGER, honestly: drop the gate first so reSID's
        // envelope generator sees RELEASE -> ATTACK. Both writes land
        // in the same span, which is what makes it a retrigger and not
        // a click. (Hard restart — a real one, over its own frames —
        // is XIII.d.)
        if (self.gate) {
            for (0..3) |v| {
                if (!p.voice_enable[v]) continue;
                self.putForce(@intCast(v * 7 + 4), ctrlByte(self.h_wave[v], false), .note_off);
            }
        }

        self.note = note;
        self.gate = true;
        // §4.3 rule 1: the held values are SEEDED from the patch base...
        self.h_wave = .{ p.wave_base[0] & 0xFE, p.wave_base[1] & 0xFE, p.wave_base[2] & 0xFE };
        self.h_gate = @splat(true);
        self.h_pw = .{ @min(p.pw[0], 4095), @min(p.pw[1], 4095), @min(p.pw[2], 4095) };
        self.h_cents = @splat(0);
        self.h_filt = p.filter_base;
        self.gl_on = @splat(false);
        // ... and then every enabled table starts at its own first step
        // and writes over them, which is what a table IS.
        self.startTables(p, note);

        for (0..3) |v| {
            const base: u8 = @intCast(v * 7);
            if (!p.voice_enable[v]) {
                self.put(base + 4, 0, .patch);
                continue;
            }
            const f = sidFreq(note, @as(i32, p.detune_cents[v]) + self.h_cents[v]);
            self.put(base + 0, @truncate(f), .note_on);
            self.put(base + 1, @truncate(f >> 8), .note_on);
            self.put(base + 2, @truncate(self.h_pw[v]), .patch);
            self.put(base + 3, @truncate(self.h_pw[v] >> 8), .patch);
            self.put(base + 5, @truncate(p.adsr[v] >> 8), .patch);
            self.put(base + 6, @truncate(p.adsr[v]), .patch);
            self.putForce(base + 4, ctrlByte(self.h_wave[v], self.h_gate[v]), .note_on);
        }
        self.writeCommon(p);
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
        const p = self.patch() orelse {
            for (0..3) |v| self.putForce(@intCast(v * 7 + 4), 0, .note_off);
            return;
        };
        for (0..3) |v| {
            if (!p.voice_enable[v]) continue;
            self.putForce(@intCast(v * 7 + 4), ctrlByte(self.h_wave[v], false), .note_off);
        }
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
        for (0..3) |v| self.putForce(@intCast(v * 7 + 4), 0, .note_off);
    }

    /// The chip-wide registers: cutoff, resonance + routing, mode +
    /// volume — read off the HELD filter state, which note-on seeds
    /// from `filter_base` and the filter table writes over.
    fn writeCommon(self: *Slot, p: *const Patch) void {
        const src: Src = if (p.filter_clock.on()) .filter_tab else .common;
        const fc = @min(self.h_filt.cutoff, 2047);
        self.put(21, @truncate(fc & 0x07), src); // FC lo: 3 bits
        self.put(22, @truncate(fc >> 3), src); // FC hi: 8 bits
        self.put(23, (@as(u8, self.h_filt.resonance) << 4) |
            @as(u8, self.h_filt.route), src);
        var mode: u8 = @as(u8, p.volume);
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
    fn applyStep(self: *Slot, p: *const Patch, tb: Table, c: *const TableClock) void {
        const r = &self.runs[@intFromEnum(tb)];
        const len: usize = @max(c.len, 1);
        switch (tb) {
            .wave => for (0..3) |v| {
                const s = p.wave[(@as(usize, r.pos) + c.phase[v]) % len];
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
                const s = p.pitch[(@as(usize, r.pos) + c.phase[v]) % len];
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
                const s = p.pulse[(@as(usize, r.pos) + c.phase[v]) % len];
                switch (s.mode) {
                    .hold => {},
                    .absolute => self.h_pw[v] = @intCast(std.math.clamp(s.value, 0, 4095)),
                    .delta => {
                        const nv = @as(i32, self.h_pw[v]) + s.value;
                        self.h_pw[v] = @intCast(std.math.clamp(nv, 0, 4095));
                    },
                }
            },
            // ONE filter, so ONE read: the chip has a single filter for
            // its three voices, and a per-voice phase on it would mean
            // three answers to a question with one register.
            .filter => {
                const s = p.filter[(@as(usize, r.pos) + c.phase[0]) % len];
                if (s.set_cutoff) self.h_filt.cutoff = @min(s.cutoff, 2047);
                if (s.set_res) self.h_filt.resonance = s.res;
                if (s.set_route) self.h_filt.route = s.route;
                if (s.set_mode) {
                    self.h_filt.lp = s.lp;
                    self.h_filt.bp = s.bp;
                    self.h_filt.hp = s.hp;
                }
            },
        }
    }

    /// Does anything need the CONTROL clock this instant? In XIII.b only
    /// a glide does; XIII.c's LFOs and mod envelopes join it. When
    /// nothing does, the clock is not scheduled at all — a patch with no
    /// motion slices no spans and costs exactly what XIII.a cost.
    fn needsControl(self: *const Slot) bool {
        return self.gl_on[0] or self.gl_on[1] or self.gl_on[2];
    }

    fn controlTick(self: *Slot, period: f64) void {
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
    }

    /// Every register the held values imply, at this instant. `put` is
    /// write-on-change, so calling it costs only what actually MOVED —
    /// a smooth pulse sweep writes nearly every step, a resonance that
    /// has not changed writes nothing (§4.3).
    fn emit(self: *Slot, p: *const Patch) void {
        if (self.note == 0) return;
        const src_f: Src = if (p.pitch_clock.on()) .pitch_tab else .note_on;
        const src_p: Src = if (p.pulse_clock.on()) .pulse_tab else .patch;
        const src_w: Src = if (p.wave_clock.on()) .wave_tab else .patch;
        for (0..3) |v| {
            const base: u8 = @intCast(v * 7);
            if (!p.voice_enable[v]) continue;
            const f = sidFreq(self.note, @as(i32, p.detune_cents[v]) + self.h_cents[v]);
            self.put(base + 0, @truncate(f), src_f);
            self.put(base + 1, @truncate(f >> 8), src_f);
            self.put(base + 2, @truncate(self.h_pw[v]), src_p);
            self.put(base + 3, @truncate(self.h_pw[v] >> 8), src_p);
            self.put(base + 4, ctrlByte(self.h_wave[v], self.gate and self.h_gate[v]), src_w);
        }
        self.writeCommon(p);
    }

    /// FIRE EVERYTHING DUE, at this span head. Called before the caller
    /// renders a single sample, so every write it makes is heard from
    /// this sample on.
    pub fn tickDue(self: *Slot) void {
        const p = self.patch() orelse return;
        if (self.note == 0) return;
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
                r.acc = c.stepSamples(self.clock);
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
                r.acc += c.stepSamples(self.clock);
                r.steps +%= 1;
                self.blk_steps +%= 1;
                moved = true;
            }
            // the budget rail: a clock this fast has already been
            // clamped to one step per sample, so this only ever catches
            // a rate that changed under a long-overdue accumulator
            if (r.acc <= 0) r.acc = 1;
        }
        if (self.needsControl()) {
            const period = @max(self.clock.sample_rate /
                @as(f64, @floatFromInt(@max(p.control_hz, 1))), 1.0);
            var n: usize = 0;
            while (self.ctrl_acc <= 0 and n < MAX_SUBSTEPS) : (n += 1) {
                self.controlTick(period);
                self.ctrl_acc += period;
                moved = true;
            }
            if (self.ctrl_acc <= 0) self.ctrl_acc = period;
        } else self.ctrl_acc = 0; // idle: due the instant something needs it
        if (moved) self.emit(p);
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
    }

    /// The scan position each table stands on — the TABLES face's four
    /// playheads, and the only thing the UI needs off this object.
    pub fn scanPos(self: *const Slot, tb: Table) ?u8 {
        const r = &self.runs[@intFromEnum(tb)];
        return if (r.armed) r.pos else null;
    }

    /// One SYN cell, at the row's tick boundary. The player hands the
    /// fields over verbatim; the dialect (§5.2) lives here.
    pub fn row(self: *Slot, note: u8, ins: u8) void {
        // BEFORE the note, never after it (see `takeReset`)
        self.takeReset();
        if (note == 0) {
            // an ins column on its own re-points the slot without
            // retriggering — the same gesture the editor's selector makes
            if (ins != 0) self.selectPatch(ins - 1);
            return;
        }
        self.noteOn(note, ins);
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

    s.row(61, 3); // D03
    try t.expectEqual(@as(u8, 2), s.patch_idx);
    try t.expectEqual(@as(u8, @truncate(@as(u16, 1234))), cap.regs[2]);
    s.row(64, 0); // no ins: same patch
    try t.expectEqual(@as(u8, 2), s.patch_idx);
    // an ins column with no note re-points without playing
    const before = cap.n;
    s.row(0, 1);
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
