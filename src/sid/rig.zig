//! THE RIG — the project's SID inventory and the pattern grid's column map.
//!
//! A DUET project holds ONE IT module and up to four SID chips. That
//! asymmetry is the whole design (m64, session 17): IT channels are a free
//! abstraction — itf.Module is `cells[row * 64 + chan]` whether you use the
//! columns or not — while SID voices are HARDWARE: three oscillators
//! sharing one filter and one volume register. So the rig is an inventory
//! of chips, not a list of formats, and adding a chip is the only way past
//! the three-voice wall. Up to four, because that is SID-Wizard's own cap
//! (SIDwizard-4SID ships, and CHN_AMOUNT = 3 * SID_AMOUNT).
//!
//! THE FIXED HOME. Chip c voice v always lives at pattern channel
//! SD_BASE + c*3 + v — channels 52..63, never anywhere else. That reads
//! oddly next to "the SID columns sit right after the PCM columns", which
//! is what the grid actually shows; the two are reconciled by making
//! adjacency a VIEW fact (see columns()) rather than a storage fact. The
//! reason is a contradiction that appears the moment both of the other
//! rules are taken seriously:
//!
//!   - PARKING NEVER DESTROYS. Switching a chip off, or shrinking the IT
//!     channel count, keeps every byte those columns held — so the switch
//!     is reversible, and a reversible switch needs no warning dialog.
//!   - THE SD BLOCK IS CONTIGUOUS AND FOLLOWS THE LIVE IT COLUMNS.
//!
//! Store the block right after the live IT columns and shrinking IT from
//! 12 to 8 slides the SD block down onto channels 8..11 — which are
//! holding parked bytes. Collision, and every reversibility guarantee dies
//! there. Pinning the block to the tail of the 64 dissolves it: nothing
//! ever moves, so nothing can ever land on anything, and BOTH switches
//! stay free, instant and reversible. No relocation pass, nothing to do
//! device-stopped, nothing to get wrong under the audio thread.
//!
//! It costs almost nothing because the IT writer only emits channels that
//! have content: empty columns are zero bytes on disk, and chan_pan[64] is
//! written in full regardless. The real price is one constraint (the IT
//! side caps at 52 columns while any chip is live) and one cosmetic wart
//! (a foreign tracker reports ~58 channels for a duet, mostly empty and
//! pan-disabled). Both are stated out loud in the cockpit.
//!
//! Free-form rigs still work: `--sid-channels 4,5,6` and pre-session-17
//! projects point chip 0's voices anywhere, so `chans` is stored rather
//! than derived. The cockpit only ever writes the fixed home.
//!
//! Pure Zig — no C imports, no module dependency, the rule swhybrid
//! follows — so `zig build test` stays reSID-free and the whole thing is
//! unit-testable like the form kit.

const std = @import("std");

const swinst = @import("swinst.zig");

/// Two slots change places (XXXV.4), a number and a pointer after it. They stand
/// in swinst.zig: ultimon builds the five sw*.zig files without this one.
pub const renumbered = swinst.renumbered;
pub const repointed = swinst.repointed;

/// SID-Wizard's cap: SIDwizard-4SID ships and saves .swq.
pub const MAX_SIDS: usize = 4;
pub const VOICES: usize = 3;
pub const MAX_SD_CHANS: usize = MAX_SIDS * VOICES; // 12

/// itf.MAX_CHANNELS, restated so this module stays dependency-free.
/// rig_matches_it_format in player_tests.zig pins the two together.
pub const MAX_CHANNELS: usize = 64;

/// Channel of chip 0 voice 0 — everything at or above is SID territory.
pub const SD_BASE: usize = MAX_CHANNELS - MAX_SD_CHANS; // 52
/// IT columns available while any chip is live.
pub const IT_CAP: usize = SD_BASE; // 52

/// THE FIXED HOME, EXTENDED (block XIII, `internal_docs/DESIGN-DUST.md` §3).
/// DUST is a DUET-native SID synth that owns a WHOLE reSID instance per
/// slot, so a slot is one pattern column, not three — and its home sits
/// directly below the SD block, by exactly the same argument that put
/// the chips at the tail of the 64: storage never moves, so nothing can
/// ever land on anything, and parking stays free and reversible.
///
///   channels 0..47   PCM (the IT side, capped at 48 while DUST is on)
///   channels 48..51  SYN1..SYN4 — one per DUST slot
///   channels 52..63  the SD block — chip c voice v
pub const MAX_DUST: usize = 4;
pub const DUST_BASE: usize = SD_BASE - MAX_DUST; // 48
/// IT columns available while any DUST slot is armed — the same stated
/// price the chips charge at 52, four columns lower.
pub const IT_CAP_DUST: usize = DUST_BASE; // 48

/// Slot s's home channel. The cockpit never writes anything else: a
/// DUST slot has no free-form binding, because unlike an M7 chip it
/// never had a pre-session-17 shape to keep working.
pub fn dustChan(slot: usize) u8 {
    return @intCast(DUST_BASE + slot);
}

/// THE MODEL RING, one stop — `off > 8580 > 6581 > off`, and backwards
/// too. `null` IS the off stop, which is why the ring is written over an
/// optional: a chip that is parked and a slot that is unarmed are the
/// same fact one block apart, and both cells wear the same word.
///
/// XV — it lives here because TWO switches walk it now: the SIDS rows'
/// per-chip MODEL and (m64's s109 ruling) DUST's per-slot one. It was
/// written twice in main.zig behind a keypress, where no test can see
/// it; here it is six transitions and they are all pinned below.
pub fn ringStep(cur: ?Model, dir: i8) ?Model {
    const m = cur orelse return if (dir >= 0) .mos8580 else .mos6581;
    return switch (m) {
        .mos8580 => if (dir >= 0) Model.mos6581 else null,
        .mos6581 => if (dir >= 0) null else Model.mos8580,
    };
}

test "ringStep: off > 8580 > 6581 > off, and every step is reversible" {
    // forward, a full lap
    try t.expectEqual(Model.mos8580, ringStep(null, 1).?);
    try t.expectEqual(Model.mos6581, ringStep(.mos8580, 1).?);
    try t.expect(ringStep(.mos6581, 1) == null);
    // ... and backwards, the same three stops the other way round
    try t.expectEqual(Model.mos6581, ringStep(null, -1).?);
    try t.expectEqual(Model.mos8580, ringStep(.mos6581, -1).?);
    try t.expect(ringStep(.mos8580, -1) == null);
    // every stop walked one way and back is where it started (the
    // reversibility that lets these switches need a receipt, not a gate)
    for ([_]?Model{ null, .mos6581, .mos8580 }) |s| {
        try t.expectEqual(s, ringStep(ringStep(s, 1), -1));
        try t.expectEqual(s, ringStep(ringStep(s, -1), 1));
    }
}

/// One DUST slot. `on` is armed/parked, `patch` is the slot's CURRENT
/// PATCH pointer (D01..D20, 0-based), and `model` is THE CHIP IT PLAYS
/// ON — the three facts the SLOT owns. Everything about the SOUND lives
/// in the patch bank, everything about the MIX lives in the strip.
///
/// XV (m64's ruling, s109): THE MODEL IS THE SLOT'S, exactly as it is a
/// SID chip's on the row above. A patch never carried one and never
/// should have — a D## says what to play, a slot says what to play it
/// on. Two consequences worth having in one place:
///
///   * the cockpit's DUST cell is the chips' own ring, `off > 8580 >
///     6581 > off`, so arming a slot and choosing its chip is ONE
///     gesture;
///   * the SYN column re-pointing a live slot at another D## mid-song
///     can no longer move hardware, because there is no hardware in a
///     patch to move.
///
/// 6581 is the fresh default (m64's ruling) — what every DUST patch
/// ever saved already sounds like, so no pin moves.
pub const DustSlot = struct {
    on: bool = false,
    patch: u8 = 0,
    model: Model = .mos6581,
};

/// THE FIXED HOME, EXTENDED AGAIN (block XIV, `internal_docs/DESIGN-DUSK.md` §3).
/// DUSK is the wavetable synth — IT's own sample bank driven by DUST's
/// modulation brain — and it is MUCH lighter than a reSID, so it gets
/// EIGHT slots (m64's s93 ruling). Same derivation, one block lower:
///
///   channels 0..39   PCM (the IT side, capped at 40 while DUSK is on)
///   channels 40..47  DUSK1..DUSK8 — one per DUSK slot
///   channels 48..51  DUST1..DUST4 (the SYN block, renamed s93)
///   channels 52..63  the SD block — chip c voice v
///
/// If a later DUET ever wants more slots they take 32..39 — this home
/// never renumbers.
pub const MAX_DUSK: usize = 8;
pub const DUSK_BASE: usize = DUST_BASE - MAX_DUSK; // 40
/// IT columns available while any DUSK slot is armed — the same stated
/// price DUST charges at 48, eight columns lower.
pub const IT_CAP_DUSK: usize = DUSK_BASE; // 40

/// Slot s's home channel — fixed, like DUST's.
pub fn duskChan(slot: usize) u8 {
    return @intCast(DUSK_BASE + slot);
}

/// One DUSK slot: armed/parked plus the slot's CURRENT PATCH pointer
/// (K01..K20, 0-based). The `DustSlot` shape, one bank over — the sound
/// lives in the K## patch, the mix in the strip (XIV.b+).
pub const DuskSlot = struct {
    on: bool = false,
    patch: u8 = 0,
};

/// WHAT A FRESH SONG OPENS AT (IX.1, m64's ruling). A song with no
/// content has no width to derive — `usedChannels()` answers 4 for the
/// empty module the same way it answers 4 for a one-channel tune — and
/// four columns is a SID-Wizard shape, not an Impulse one: schism opens
/// on the whole grid and DUET opened on a quarter of a duet. So the
/// fresh roads take this number and the loaded ones keep deriving:
/// **a song with content opens at its own width, a song without one
/// opens here.** It is the PROJECT page's IT CHANNELS, so it is a
/// starting point and not a rail.
///
/// **EIGHT** since s71, m64's ruling: *"this is often sufficient, and we
/// do not need to deal with moving around the cursor so much and better
/// for the mixer view. One can always add."* Sixteen was chosen for what
/// FITS (a 140-column window with the SD block pinned beside it), which
/// is a different question from what a tune STARTS as — and it cost a
/// cursor walk on the grid and a scroll on the console before a single
/// note was typed.
///
/// **FOUR** since s177, m64's ruling, the same argument carried one step
/// further — the IT format's own floor (`itf.MIN_CHANNELS`), so a fresh
/// song and an empty loaded one now open at the width `usedChannels`
/// gives an empty song. `project.DEFAULT_CHAN_HOP` went back to 1 with
/// it: a hop of four would cross this whole grid in one press.
pub const DEFAULT_IT_CHANNELS: u8 = 4;

/// Chip model. Values match sid/engine.zig's Model (a C-ABI enum this
/// module deliberately does not import); main.zig converts across with
/// @intFromEnum behind a comptime assert.
pub const Model = enum(u8) {
    mos6581 = 0,
    mos8580 = 1,

    pub fn name(self: Model) []const u8 {
        return switch (self) {
            .mos6581 => "6581",
            .mos8580 => "8580",
        };
    }

    /// Parse the CLI/.zon spelling; null for anything else.
    pub fn parse(s: []const u8) ?Model {
        if (std.mem.eql(u8, s, "6581")) return .mos6581;
        if (std.mem.eql(u8, s, "8580")) return .mos8580;
        return null;
    }
};

/// HOW reSID TURNS THE CHIP'S ~1 MHz INTO THE DEVICE'S 48 kHz — the
/// sampling method, ONE KNOB FOR THE WHOLE RIG (m64's ruling, s64).
/// Per-chip is what reSID's API would allow, but the setting is an
/// output-quality/CPU trade, not a fact about a chip: a mix where chip 1
/// aliases and chip 2 does not is one sound wearing two characters.
///
/// Values match sid/engine.zig's `Sampling`, the C-ABI enum this module
/// deliberately does not import; main.zig converts across with
/// @intFromEnum behind a comptime assert, exactly like `Model`.
///
/// Measured on this machine (one 6581, 3 voices + filter, PAL -> 48 kHz,
/// `zig c++ -O2`), per chip, as a share of one core:
///
///   fast         0.37 %   the sample at the span boundary, no more
///   interpolate  1.64 %   DUET's default since M2 — linear between two
///   resample     1.90 %   band-limited (Kaiser-windowed sinc): reSID's
///                         reference quality, and the aliasing goes
///
/// reSID ships a FOURTH method, SAMPLE_RESAMPLE_FAST. DUET does not
/// offer it: measured here it is no faster than `resample`, and it
/// allocates an 11.9 MB FIR table per chip (47 MB on a four-chip rig).
pub const Quality = enum(u8) {
    fast = 0,
    interpolate = 1,
    resample = 2,

    /// The switch's label — PADDED to the widest, so cycling the value
    /// never reflows the cell (the MODEL switch's `off ` trick).
    pub fn label(self: Quality) []const u8 {
        return switch (self) {
            .fast => "FAST    ",
            .interpolate => "INTERP  ",
            .resample => "RESAMPLE",
        };
    }

    /// The switch's word without the padding — receipts and help text.
    pub fn word(self: Quality) []const u8 {
        return switch (self) {
            .fast => "FAST",
            .interpolate => "INTERP",
            .resample => "RESAMPLE",
        };
    }

    /// The CLI / .zon spelling — lower case, reSID's own vocabulary.
    pub fn name(self: Quality) []const u8 {
        return switch (self) {
            .fast => "fast",
            .interpolate => "interpolate",
            .resample => "resample",
        };
    }

    /// What it costs and what it buys — the tail of the cockpit's hint
    /// line, so the trade is never something you had to know already.
    ///
    /// THE COST IS RELATIVE, AND HAS TO SAY SO (m64, s64): these lines
    /// are read a few columns from a readout that shows literal CPU
    /// percent, and `~16% more` there reads as *sixteen points of CPU*
    /// rather than *sixteen percent more than INTERP*. `dearer` and
    /// `cheaper` can only be comparisons, so the number can only be
    /// read against the stop the ring just walked past.
    ///
    /// Budgeted: the whole hint has to survive the 80-column floor, and
    /// the keys in front of this take 50 of it.
    pub fn blurb(self: Quality) []const u8 {
        return switch (self) {
            .fast => "aliases, 4x cheaper",
            .interpolate => "DUET's default",
            .resample => "band-limited, 16% dearer",
        };
    }

    /// The CLI/.zon spelling; null for anything else. `interp` is
    /// accepted because it is what the switch shows.
    pub fn parse(s: []const u8) ?Quality {
        if (std.mem.eql(u8, s, "fast")) return .fast;
        if (std.mem.eql(u8, s, "interpolate") or std.mem.eql(u8, s, "interp"))
            return .interpolate;
        if (std.mem.eql(u8, s, "resample")) return .resample;
        return null;
    }

    /// One step of the ring, either way — it wraps, like the MODEL
    /// switch's off > 8580 > 6581 > off.
    pub fn step(self: Quality, dir: i8) Quality {
        const n = 3;
        const cur: i8 = @intCast(@intFromEnum(self));
        const d: i8 = if (dir >= 0) 1 else -1;
        return @enumFromInt(@as(u8, @intCast(@mod(cur + d, n))));
    }
};

/// WHEN A SID NOTE'S TONE COMES (XXXV.3b) — the project's switch and no
/// chip's, saved beside QUALITY. A SID-Wizard note is silent in its first
/// tick, so on a row with a sample it is heard one tick (20 ms at tempo 125)
/// after it.
///
///   exact   SID-Wizard's own timing, call for call: what DUET has always
///           played, what a lone `.swm` always plays, and the default
///   tight   the TONE is on the row: in a duet a note whose first tick is
///           silent starts one tick early (swhybrid.zig), in a co-play the
///           whole tune does (graph.zig's CoPlay)
///
/// It is never on by itself, and an exported `.swm` is the same file either
/// way: a module holds rows, no timing.
pub const Timing = enum(u8) {
    exact = 0,
    tight = 1,

    /// The switch's word.
    pub fn word(self: Timing) []const u8 {
        return switch (self) {
            .exact => "EXACT",
            .tight => "TIGHT",
        };
    }

    /// The .zon spelling.
    pub fn name(self: Timing) []const u8 {
        return switch (self) {
            .exact => "exact",
            .tight => "tight",
        };
    }

    pub fn parse(s: []const u8) ?Timing {
        if (std.mem.eql(u8, s, "exact")) return .exact;
        if (std.mem.eql(u8, s, "tight")) return .tight;
        return null;
    }

    pub fn flip(self: Timing) Timing {
        return if (self == .exact) .tight else .exact;
    }
};

pub const Error = error{
    /// More live IT columns than the SD home leaves room for.
    ItChannelsOverCap,
    ItChannelsZero,
    ChipIndexOutOfRange,
    /// A free-form binding overlaps the live IT columns or another chip.
    ChannelCollision,
    /// There are four DUST slots (block XIII).
    DustSlotOutOfRange,
    /// There are eight DUSK slots (block XIV).
    DuskSlotOutOfRange,
};

/// Which chip and voice a pattern channel drives (both 0-based).
pub const Loc = struct { chip: u8, voice: u8 };

/// A voice with no pattern channel behind it. Only free-form rigs make
/// these — `--sid-channels 4,5` binds two of chip 0's three voices — but
/// once one exists it must be invisible everywhere: not drawn, not
/// masked, not counted, and never a collision.
pub const UNBOUND: u8 = 255;

pub const Chip = struct {
    /// null = PARKED. The three columns keep their bytes and their
    /// pan-disable; they stop being drawn and stop being fed a chip.
    /// Switch it back on and the notes are exactly where they were.
    model: ?Model = null,
    /// -100 hard left .. +100 hard right. A DUET-side monitor setting:
    /// SWM modules carry no stereo pan, so export drops it with a receipt.
    pan: i8 = 0,
    /// Where this chip's three voices live in the 64-channel grid.
    /// Rig.init() fills the fixed home; only free-form rigs differ.
    chans: [VOICES]u8 = .{ 0, 0, 0 },
};

/// Chip c's home channels — the cockpit never writes anything else.
pub fn homeChans(chip: usize) [VOICES]u8 {
    var out: [VOICES]u8 = undefined;
    for (&out, 0..) |*ch, v| ch.* = @intCast(SD_BASE + chip * VOICES + v);
    return out;
}

pub const Rig = struct {
    chips: [MAX_SIDS]Chip = @splat(.{}),
    /// Live PCM columns — the leftmost `it_channels` of the grid. Purely
    /// a view/play number: the module is 64 wide either way, so lowering
    /// this PARKS columns rather than deleting them. What it hides below
    /// CH41 plays on, from CH41 up it does not (`notSamples`).
    it_channels: u8 = 4,
    /// THE SAMPLING KNOB (s64) — rig-wide, saved with the project, and
    /// what every reSID instance in the session is built with. It is
    /// inventory the same way the chips are: what the rig SOUNDS like.
    quality: Quality = .interpolate,
    /// ... and when a SID note's tone comes (XXXV.3b): the project's, too.
    timing: Timing = .exact,
    /// THE DUST SLOTS (block XIII). Four, at channels 48..51, and BORN
    /// UNARMED: a rig with no slot on is byte-for-byte the rig DUET had
    /// before the synth existed — every derivation below returns
    /// exactly what it returned, which is what makes the block-wide
    /// census possible at all.
    dust: [MAX_DUST]DustSlot = @splat(.{}),
    /// THE DUSK SLOTS (block XIV). Eight, at channels 40..47, born
    /// unarmed by the same law — a rig with no slot on derives exactly
    /// what it derived before the wavetable synth existed.
    dusk: [MAX_DUSK]DuskSlot = @splat(.{}),

    pub fn init() Rig {
        var r = Rig{};
        for (&r.chips, 0..) |*c, i| c.chans = homeChans(i);
        return r;
    }

    // ---- inventory -------------------------------------------------

    pub fn active(self: *const Rig, chip: usize) bool {
        return chip < MAX_SIDS and self.chips[chip].model != null;
    }

    pub fn activeCount(self: *const Rig) usize {
        var n: usize = 0;
        for (&self.chips) |c| {
            if (c.model != null) n += 1;
        }
        return n;
    }

    /// Live SID columns — three per active chip, less any unbound voice.
    pub fn sdChanCount(self: *const Rig) usize {
        var n: usize = 0;
        for (&self.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch < MAX_CHANNELS) n += 1;
            }
        }
        return n;
    }

    /// Bit per pattern channel bound to a live SID voice — what
    /// patedit.kindOf reads to decide a cell's dialect. Parked chips are
    /// NOT in it: their columns are hidden, so nothing can interpret
    /// their bytes as anything at all.
    pub fn sdMask(self: *const Rig) u64 {
        var mask: u64 = 0;
        for (&self.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch < MAX_CHANNELS) mask |= @as(u64, 1) << @intCast(ch);
            }
        }
        return mask;
    }

    // ---- THE DUST SLOTS (block XIII) --------------------------------

    /// Armed slots. Zero for every session that predates DUST, and for
    /// every session that never arms one.
    pub fn dustCount(self: *const Rig) usize {
        var n: usize = 0;
        for (&self.dust) |d| {
            if (d.on) n += 1;
        }
        return n;
    }

    pub fn dustOn(self: *const Rig, slot: usize) bool {
        return slot < MAX_DUST and self.dust[slot].on;
    }

    /// Bit per pattern channel that is an ARMED DUST slot — `dustMask`
    /// beside `sdMask`, read by `patedit.kindOf` to decide a cell's
    /// dialect. A parked slot is not in it: its column is hidden, so
    /// nothing can interpret its bytes as anything at all.
    pub fn dustMask(self: *const Rig) u64 {
        var mask: u64 = 0;
        for (&self.dust, 0..) |d, s| {
            if (d.on) mask |= @as(u64, 1) << @intCast(DUST_BASE + s);
        }
        return mask;
    }

    /// Which slot a pattern channel drives — armed slots only. A parked
    /// one's channel drives nothing (`notSamples`).
    pub fn dustSlotOf(self: *const Rig, chan: u8) ?usize {
        if (chan < DUST_BASE or chan >= DUST_BASE + MAX_DUST) return null;
        const s = @as(usize, chan) - DUST_BASE;
        return if (self.dust[s].on) s else null;
    }

    // ---- THE DUSK SLOTS (block XIV) ---------------------------------

    /// Armed DUSK slots. Zero for every session that predates the
    /// wavetable synth, and for every session that never arms one.
    pub fn duskCount(self: *const Rig) usize {
        var n: usize = 0;
        for (&self.dusk) |d| {
            if (d.on) n += 1;
        }
        return n;
    }

    pub fn duskOn(self: *const Rig, slot: usize) bool {
        return slot < MAX_DUSK and self.dusk[slot].on;
    }

    /// Bit per pattern channel that is an ARMED DUSK slot — the fourth
    /// dialect's mask, `duskMask` beside `dustMask` beside `sdMask`.
    pub fn duskMask(self: *const Rig) u64 {
        var mask: u64 = 0;
        for (&self.dusk, 0..) |d, s| {
            if (d.on) mask |= @as(u64, 1) << @intCast(DUSK_BASE + s);
        }
        return mask;
    }

    /// Which DUSK slot a pattern channel drives — armed slots only.
    pub fn duskSlotOf(self: *const Rig, chan: u8) ?usize {
        if (chan < DUSK_BASE or chan >= DUSK_BASE + MAX_DUSK) return null;
        const s = @as(usize, chan) - DUSK_BASE;
        return if (self.dusk[s].on) s else null;
    }

    /// How many IT columns this rig may show. Each fixed home costs the
    /// IT side the channels it occupies: 40 with a DUSK slot armed, 48
    /// with a DUST slot, 52 with only chips, the whole 64 with none.
    pub fn itCap(self: *const Rig) usize {
        if (self.duskCount() > 0) return IT_CAP_DUSK;
        if (self.dustCount() > 0) return IT_CAP_DUST;
        return if (self.activeCount() > 0) IT_CAP else MAX_CHANNELS;
    }

    // ---- whose column is it? (XXXV.7) ------------------------------

    /// The columns something drives: the live chips' and the armed slots'.
    pub fn drivenMask(self: *const Rig) u64 {
        return self.sdMask() | self.dustMask() | self.duskMask();
    }

    /// THE COLUMNS THAT HOLD NO SAMPLES, a bit each: those something drives,
    /// and from CH41 up, where the homes of the synths and the chips are, every
    /// one the grid does not show. What stands there was written for a slot
    /// that is switched off. The rig does not remember that a slot was ever on,
    /// so the width answers, and it can: it never reaches over a home that is
    /// driven, and a song opens as wide as its notes.
    ///
    /// The player, the marks in a saved `.it` (song.marked) and the lists' MOVE TO
    /// and CLEAR + NOTES (stepland.zig) all ask this. `itCap` is no answer: it
    /// is 64 as soon as the last slot is off. Below CH41 a hidden column is the
    /// samples', and plays on (IX.3).
    pub fn notSamples(self: *const Rig) u64 {
        return self.drivenMask() | chansFrom(@max(self.shownTo(), DUSK_BASE));
    }

    /// ... and those of them that nothing drives: parked, and silent.
    pub fn silentMask(self: *const Rig) u64 {
        return self.notSamples() & ~self.drivenMask();
    }

    /// The columns of samples the grid does not show, and which play on.
    pub fn hiddenMask(self: *const Rig) u64 {
        return chansFrom(self.shownTo()) & ~self.notSamples();
    }

    /// How far the grid shows the song. In a co-play it ends at CH52, because
    /// the tune's tracks stand behind it, and its chips have no home here: a
    /// grid that is full there stands for all 64.
    fn shownTo(self: *const Rig) usize {
        const full = self.rigChanCount() == 0 and self.it_channels >= self.itCap();
        return if (full) MAX_CHANNELS else self.it_channels;
    }

    /// A bit for `first` (0-based) and every channel after it.
    fn chansFrom(first: usize) u64 {
        return if (first >= MAX_CHANNELS) 0 else ~@as(u64, 0) << @intCast(first);
    }

    // ---- the view column map ---------------------------------------

    /// Columns the grid draws: the live IT channels, then the armed
    /// DUST slots, then every active chip's three voices in chip order.
    /// This is where "contiguous and appended" is true — storage stays
    /// at the fixed homes so that nothing has to move when any count
    /// changes.
    pub fn colCount(self: *const Rig) usize {
        return @as(usize, self.it_channels) + self.rigChanCount();
    }

    /// The RIG SIDE of the grid: the DUSK columns, the SYN/DUST columns
    /// and the SD block, in channel order. SPLIT pins this whole run to
    /// the right edge; the zone jump walks the blocks in column order —
    /// IT / DUSK / DUST / SID, whichever exist.
    pub fn rigChanCount(self: *const Rig) usize {
        return self.duskCount() + self.dustCount() + self.sdChanCount();
    }

    /// View column where the rig side begins — the seam SPLIT pins to
    /// the right edge, and the boundary LEFT/RIGHT crosses without a key.
    pub fn rigColStart(self: *const Rig) usize {
        return self.it_channels;
    }

    /// View column where the DUST (SYN) block begins — the DUSK columns
    /// sit in front of it since block XIV.
    pub fn dustColStart(self: *const Rig) usize {
        return self.it_channels + self.duskCount();
    }

    /// View column where the SD block begins.
    pub fn sdColStart(self: *const Rig) usize {
        return self.it_channels + self.duskCount() + self.dustCount();
    }

    /// Pattern channel drawn at a view column, or null past the end.
    pub fn colChan(self: *const Rig, col: usize) ?u8 {
        if (col < self.it_channels) return @intCast(col);
        var rest = col - self.it_channels;
        for (&self.dusk, 0..) |d, s| {
            if (!d.on) continue;
            if (rest == 0) return duskChan(s);
            rest -= 1;
        }
        for (&self.dust, 0..) |d, s| {
            if (!d.on) continue;
            if (rest == 0) return dustChan(s);
            rest -= 1;
        }
        for (&self.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch >= MAX_CHANNELS) continue; // unbound: no column
                if (rest == 0) return ch;
                rest -= 1;
            }
        }
        return null;
    }

    /// The inverse — where a channel is drawn, or null when it is parked
    /// (a chip that is off, a slot that is off, or an IT column past
    /// it_channels).
    pub fn colOf(self: *const Rig, chan: u8) ?usize {
        if (chan >= MAX_CHANNELS) return null;
        if (chan < self.it_channels and
            (self.sdMask() | self.dustMask() | self.duskMask()) >> @intCast(chan) & 1 == 0)
            return chan;
        var col: usize = self.it_channels;
        for (&self.dusk, 0..) |d, s| {
            if (!d.on) continue;
            if (duskChan(s) == chan) return col;
            col += 1;
        }
        for (&self.dust, 0..) |d, s| {
            if (!d.on) continue;
            if (dustChan(s) == chan) return col;
            col += 1;
        }
        for (&self.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch >= MAX_CHANNELS) continue;
                if (ch == chan) return col;
                col += 1;
            }
        }
        return null;
    }

    /// Fill `out` with the drawn columns' channels; returns the used head.
    pub fn columns(self: *const Rig, out: *[MAX_CHANNELS]u8) []const u8 {
        const n = @min(self.colCount(), MAX_CHANNELS);
        var i: usize = 0;
        while (i < n) : (i += 1) out[i] = self.colChan(i) orelse 0;
        return out[0..n];
    }

    /// Which chip and voice a channel drives — parked chips included, so
    /// the cockpit can name a parked chip's columns. A column the samples have
    /// is no voice, though it be a parked chip's home: its heading and its mute
    /// are a channel's (XXXV.7).
    pub fn locOf(self: *const Rig, chan: u8) ?Loc {
        if (chan >= MAX_CHANNELS or self.notSamples() >> @intCast(chan) & 1 == 0) return null;
        for (&self.chips, 0..) |c, ci| {
            for (c.chans, 0..) |ch, v| {
                if (ch == chan) return .{ .chip = @intCast(ci), .voice = @intCast(v) };
            }
        }
        return null;
    }

    /// The column header: "CH01".."CH64" for PCM, "DUST1".."DUST4" for
    /// an armed DUST slot (m64's s93 rename — the tracks wear the
    /// synth's own name now that a second synth exists), "DUSK1".."DUSK8"
    /// for an armed DUSK slot, "1:1".."4:3" for a SID voice. Chip:voice
    /// was always the interesting fact about an SD column — with the
    /// fixed home the channel number is an implementation detail.
    pub fn label(self: *const Rig, chan: u8, buf: *[5]u8) []const u8 {
        if (self.dustSlotOf(chan)) |s| {
            @memcpy(buf[0..4], "DUST");
            buf[4] = '1' + @as(u8, @intCast(s));
            return buf[0..5];
        }
        if (self.duskSlotOf(chan)) |s| {
            @memcpy(buf[0..4], "DUSK");
            buf[4] = '1' + @as(u8, @intCast(s));
            return buf[0..5];
        }
        if (self.locOf(chan)) |l| {
            buf[0] = '1' + l.chip;
            buf[1] = ':';
            buf[2] = '1' + l.voice;
            return buf[0..3];
        }
        buf[0] = 'C';
        buf[1] = 'H';
        buf[2] = '0' + @as(u8, @intCast((@as(usize, chan) + 1) / 10));
        buf[3] = '0' + @as(u8, @intCast((@as(usize, chan) + 1) % 10));
        return buf[0..4];
    }

    // ---- mutation (validating) -------------------------------------

    pub fn setItChannels(self: *Rig, n: u8) Error!void {
        if (n == 0) return Error.ItChannelsZero;
        if (n > self.itCap()) return Error.ItChannelsOverCap;
        const save = self.it_channels;
        self.it_channels = n;
        self.validate() catch |e| {
            self.it_channels = save;
            return e;
        };
    }

    /// Activate a chip (model) or PARK it (null). Parking always works —
    /// nothing is lost, so nothing can refuse. Activating can refuse when
    /// the IT side is already using the channels the chip needs.
    pub fn setModel(self: *Rig, chip: usize, m: ?Model) Error!void {
        if (chip >= MAX_SIDS) return Error.ChipIndexOutOfRange;
        const save = self.chips[chip].model;
        self.chips[chip].model = m;
        if (m == null) return; // parking cannot break anything
        if (self.it_channels > self.itCap()) {
            self.chips[chip].model = save;
            return Error.ItChannelsOverCap;
        }
        self.validate() catch |e| {
            self.chips[chip].model = save;
            return e;
        };
    }

    /// THE FILE'S CHIPS (s58, block X): the inventory an SW MODULE
    /// dictates. `n` is the module's own chip count — a `.sws` is two, a
    /// `.swq` four — and the entries it produces carry a model and a pan
    /// and NO channels, because the module owns its voices and puts
    /// nothing in the pattern grid.
    ///
    /// The distinction this exists to make: **a duet's chips are the
    /// user's and come with columns; a module's chips are the file's and
    /// come with none.** Everything derived — `sdMask`, `sdChanCount`,
    /// `colCount` — already skips unbound voices, so adopting them
    /// changes no view and no player wiring; what it buys is a place for
    /// the MODEL and the PAN of each chip to live, be edited and be
    /// saved, which an SW module has nowhere to put.
    ///
    /// A model already on a chip WINS (a `.zon` that named one), the
    /// panning survives, and every chip above `n` parks. `it_channels`
    /// is clamped because a live chip caps the IT side at the SD block's
    /// home — a co-play IT half was measured before the module arrived.
    pub fn adoptFileChips(self: Rig, n: usize, default_model: Model) Rig {
        var r = self;
        for (&r.chips, 0..) |*c, i| {
            c.chans = @splat(UNBOUND);
            if (i < n) {
                if (c.model == null) c.model = default_model;
            } else c.model = null;
        }
        r.it_channels = @intCast(@max(@as(usize, 1), @min(@as(usize, r.it_channels), r.itCap())));
        return r;
    }

    /// ARM or PARK a DUST slot (block XIII). Parking always works —
    /// nothing is lost, the column keeps its bytes and is silent
    /// (`notSamples`) — so only arming can refuse, and it refuses for
    /// exactly one reason: the IT side is already using channel 48+.
    pub fn setDust(self: *Rig, slot: usize, on: bool) Error!void {
        if (slot >= MAX_DUST) return Error.DustSlotOutOfRange;
        const save = self.dust[slot].on;
        self.dust[slot].on = on;
        if (!on) return; // parking cannot break anything
        if (self.it_channels > self.itCap()) {
            self.dust[slot].on = save;
            return Error.ItChannelsOverCap;
        }
        self.validate() catch |e| {
            self.dust[slot].on = save;
            return e;
        };
    }

    /// Point a slot at another patch (D01..D20). Always legal — the
    /// bank is an address space and every slot in it exists.
    pub fn setDustPatch(self: *Rig, slot: usize, patch: u8) void {
        if (slot >= MAX_DUST) return;
        self.dust[slot].patch = patch;
    }

    /// ARM or PARK a DUSK slot (block XIV) — `setDust`'s law one block
    /// lower: parking always works, arming refuses only when the IT
    /// side is already using channel 40+.
    pub fn setDusk(self: *Rig, slot: usize, on: bool) Error!void {
        if (slot >= MAX_DUSK) return Error.DuskSlotOutOfRange;
        const save = self.dusk[slot].on;
        self.dusk[slot].on = on;
        if (!on) return; // parking cannot break anything
        if (self.it_channels > self.itCap()) {
            self.dusk[slot].on = save;
            return Error.ItChannelsOverCap;
        }
        self.validate() catch |e| {
            self.dusk[slot].on = save;
            return e;
        };
    }

    /// Point a DUSK slot at another patch (K01..K20). Always legal.
    pub fn setDuskPatch(self: *Rig, slot: usize, patch: u8) void {
        if (slot >= MAX_DUSK) return;
        self.dusk[slot].patch = patch;
    }

    /// The free-form binding (`--sid-channels`, legacy projects).
    pub fn setChans(self: *Rig, chip: usize, chans: [VOICES]u8) Error!void {
        if (chip >= MAX_SIDS) return Error.ChipIndexOutOfRange;
        const save = self.chips[chip].chans;
        self.chips[chip].chans = chans;
        self.validate() catch |e| {
            self.chips[chip].chans = save;
            return e;
        };
    }

    pub fn setPan(self: *Rig, chip: usize, pan: i8) Error!void {
        if (chip >= MAX_SIDS) return Error.ChipIndexOutOfRange;
        self.chips[chip].pan = @max(@as(i8, -100), @min(@as(i8, 100), pan));
    }

    /// No live SID voice may sit on a live IT column, on another live
    /// chip's voice, or in an ARMED DUST/DUSK slot's home. Only reachable
    /// through free-form bindings — the fixed homes tile 40..63 exactly
    /// and can never collide with each other.
    pub fn validate(self: *const Rig) Error!void {
        if (self.it_channels == 0) return Error.ItChannelsZero;
        if (self.it_channels > self.itCap()) return Error.ItChannelsOverCap;
        const dmask = self.dustMask() | self.duskMask();
        var seen: u64 = 0;
        for (&self.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch >= MAX_CHANNELS) continue; // UNBOUND: nothing to clash with
                const bit = @as(u64, 1) << @intCast(ch);
                if (seen & bit != 0) return Error.ChannelCollision;
                if (ch < self.it_channels) return Error.ChannelCollision;
                if (dmask & bit != 0) return Error.ChannelCollision;
                seen |= bit;
            }
        }
    }
};

// ---------------------------------------------------------- SPLIT
// F4 PINS THE SD BLOCK TO THE RIGHT EDGE and scrolls the IT columns
// underneath it. m64's question was how to reach the SID half of a wide
// song without walking there; the answer is that you don't walk — the
// SCARCE columns stay on screen and the many columns move.
//
// It needs NO crossing key, which is the whole reason to prefer it to a
// two-pane split: LEFT/RIGHT keeps walking fields in column order, and
// when the cursor leaves the last IT column it is simply inside the
// pinned block. The panes are a layout consequence, not a second focus.
//
// It is a TOGGLE, not a member of the 'v' grid cycle: pinning is
// orthogonal to IT/UNITY/POLY/SWM (you want it pinned in unity too), so
// folding it in would multiply four states into eight and make 'v' mean
// two different things.

/// At most this fraction of the terminal goes to the pin — at four chips
/// the block is twelve columns and would leave nothing for the song.
/// Past the cap the SD side scrolls on its own.
pub const SPLIT_MAX_FRACTION: usize = 2;

/// How the pattern page is laid out for one frame.
pub const Layout = struct {
    /// First drawn column of the scrolling side.
    scroll: usize = 0,
    /// Columns drawn on the scrolling (left) side.
    left: usize = 0,
    /// First PINNED column and how many are drawn (0 = no pin).
    pin_first: usize = 0,
    n_pinned: usize = 0,
    /// How far the PINNED side is scrolled inside the block. Four chips
    /// are twelve columns and the pin is capped — so the pin needs its
    /// own scroll, or the cursor walks off the end of it and vanishes.
    pin_scroll: usize = 0,
    /// Screen slot the pinned block starts at.
    pin_at: usize = 0,
    /// One past the last column the scrolling side can reach.
    scroll_end: usize = 0,
    /// Total columns in the block (drawn or not) — what the pin scrolls
    /// through.
    pin_total: usize = 0,

    pub fn total(self: Layout) usize {
        return self.left + self.n_pinned;
    }

    /// The view column drawn at screen slot `i`.
    pub fn colAt(self: Layout, i: usize) usize {
        if (self.n_pinned == 0 or i < self.pin_at) return self.scroll + i;
        return self.pin_first + self.pin_scroll + (i - self.pin_at);
    }

    /// True when the pinned side has more block to the right.
    pub fn pinHasMore(self: Layout) bool {
        return self.n_pinned > 0 and self.pin_scroll + self.n_pinned < self.pin_total;
    }

    /// True at the slot where the pinned block meets the scrolling side.
    pub fn isSeam(self: Layout, i: usize) bool {
        return self.n_pinned > 0 and i == self.pin_at;
    }

    pub fn pinHolds(self: Layout, col: usize) bool {
        return self.n_pinned > 0 and col >= self.pin_first and
            col < self.pin_first + self.n_pinned;
    }
};

/// Plain scrolling layout — what every grid without a pin gets.
pub fn plainLayout(scroll: usize, n_cols: usize, cap: usize) Layout {
    const left = if (scroll >= n_cols) 1 else @min(cap, n_cols - scroll);
    return .{ .scroll = scroll, .left = left, .scroll_end = n_cols };
}

/// Resolve the split. `split` off, no live chips, or a block that does
/// not sit at the tail of the columns all fall back to plain.
pub fn splitLayout(
    r: *const Rig,
    split: bool,
    scroll: usize,
    pin_scroll: usize,
    n_cols: usize,
    cap: usize,
) Layout {
    const plain = plainLayout(scroll, n_cols, cap);
    if (!split) return plain;
    // THE RIG SIDE, not just the chips (block XIII): a SYN column is as
    // scarce as a SID voice and sits in the same run, so the pin holds
    // both. With no DUST slot armed these two are `sdColStart` and
    // `sdChanCount` exactly, which is why no existing layout moves.
    const sd_start = r.rigColStart();
    const sd_n = r.rigChanCount();
    if (sd_n == 0 or sd_start + sd_n > n_cols) return plain;

    // The half-rule is the pin's GUARANTEE, not its ceiling. Claim half,
    // let the song take what it actually needs, then hand the pin back
    // whatever the song did not use — a three-column duet next to a
    // six-column rig should show all nine, not pin four and waste two.
    var pinned = @min(sd_n, @max(@as(usize, 1), cap / SPLIT_MAX_FRACTION));
    if (cap <= pinned) return plain; // no room left for any song at all
    const left = @min(cap - pinned, sd_start -| scroll);
    pinned = @min(sd_n, cap - left);
    return .{
        .scroll = scroll,
        .left = left,
        .pin_first = sd_start,
        .n_pinned = pinned,
        .pin_scroll = @min(pin_scroll, sd_n - pinned),
        .pin_at = left,
        .scroll_end = sd_start,
        .pin_total = sd_n,
    };
}

// ---- tests ---------------------------------------------------------

const t = std.testing;

test "fixed home: the four chips tile channels 52..63 exactly" {
    try t.expectEqual(@as(usize, 52), SD_BASE);
    var seen: u64 = 0;
    for (0..MAX_SIDS) |c| {
        for (homeChans(c), 0..) |ch, v| {
            try t.expectEqual(@as(u8, @intCast(SD_BASE + c * VOICES + v)), ch);
            seen |= @as(u64, 1) << @intCast(ch);
        }
    }
    // 12 distinct channels, the top of the 64, nothing below SD_BASE
    try t.expectEqual(@as(usize, MAX_SD_CHANS), @popCount(seen));
    try t.expectEqual(@as(u64, 0), seen & ((@as(u64, 1) << SD_BASE) - 1));
}

test "the sampling knob: a wrapping ring, one spelling in, one out" {
    // a fresh rig plays what DUET has always played — the knob is new,
    // the sound it defaults to is not (every oracle number depends on it)
    try t.expectEqual(Quality.interpolate, Rig.init().quality);

    // the ring wraps, both ways, like the MODEL switch's off > 8580 > 6581
    try t.expectEqual(Quality.interpolate, Quality.fast.step(1));
    try t.expectEqual(Quality.resample, Quality.interpolate.step(1));
    try t.expectEqual(Quality.fast, Quality.resample.step(1));
    try t.expectEqual(Quality.resample, Quality.fast.step(-1));
    try t.expectEqual(Quality.interpolate, Quality.resample.step(-1));
    try t.expectEqual(Quality.fast, Quality.interpolate.step(-1));

    // what the .zon writes, the .zon reads back
    for ([_]Quality{ .fast, .interpolate, .resample }) |q|
        try t.expectEqual(q, Quality.parse(q.name()).?);
    // ... and the switch's own word is accepted too
    try t.expectEqual(Quality.interpolate, Quality.parse("interp").?);
    try t.expectEqual(@as(?Quality, null), Quality.parse("resample-fast"));
    try t.expectEqual(@as(?Quality, null), Quality.parse(""));

    // the cell never reflows when the value walks (s59's switches are
    // drawn as `[ label ]`, and a jumping bracket reads as a redraw bug)
    const w = Quality.fast.label().len;
    for ([_]Quality{ .fast, .interpolate, .resample }) |q|
        try t.expectEqual(w, q.label().len);
}

test "a chipless rig is a plain IT song with the whole 64 available" {
    const r = Rig.init();
    try t.expectEqual(@as(usize, 0), r.activeCount());
    try t.expectEqual(@as(usize, 4), r.colCount());
    try t.expectEqual(@as(u64, 0), r.sdMask());
    try t.expectEqual(@as(usize, 64), r.itCap());
}

test "one chip: three columns appended after the live IT columns" {
    var r = Rig.init();
    try r.setModel(0, .mos8580);
    try t.expectEqual(@as(usize, 7), r.colCount());
    try t.expectEqual(@as(usize, 4), r.sdColStart());

    var buf: [MAX_CHANNELS]u8 = undefined;
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 52, 53, 54 }, r.columns(&buf));

    // the mask names the STORED channels, not the drawn columns
    try t.expectEqual(@as(u64, 0b111) << 52, r.sdMask());
    try t.expectEqual(@as(usize, 52), r.itCap()); // a chip is live now
}

test "a gap in the rack closes in the view: chips 1 and 3 draw adjacent" {
    var r = Rig.init();
    try r.setModel(0, .mos8580);
    try r.setModel(2, .mos6581); // chip 2 (index) live, chip 1 parked
    var buf: [MAX_CHANNELS]u8 = undefined;
    try t.expectEqualSlices(
        u8,
        &.{ 0, 1, 2, 3, 52, 53, 54, 58, 59, 60 },
        r.columns(&buf),
    );
    // chip 3's first voice is stored at 58 but DRAWN right after 54
    try t.expectEqual(@as(?usize, 7), r.colOf(58));
    try t.expectEqual(@as(?u8, 58), r.colChan(7));
    // the parked chip's columns are nowhere in the view
    try t.expectEqual(@as(?usize, null), r.colOf(55));
}

// The contradiction the fixed home exists to dissolve. With the SD block
// stored right after the live IT columns, shrinking IT from 12 to 8 would
// slide the block onto channels 8..11 — which are holding parked bytes.
test "shrinking the IT side never moves a SID voice (parked bytes survive)" {
    var r = Rig.init();
    try r.setItChannels(12);
    try r.setModel(0, .mos8580);
    const before = r.chips[0].chans;

    try r.setItChannels(8); // park IT columns 8..11
    try t.expectEqualSlices(u8, &before, &r.chips[0].chans);
    try t.expectEqual(@as(u64, 0b111) << 52, r.sdMask());

    try r.setItChannels(12); // ... and unpark them again
    try t.expectEqualSlices(u8, &before, &r.chips[0].chans);
    // round trip is exact: same columns, same order, same channels
    var buf: [MAX_CHANNELS]u8 = undefined;
    try t.expectEqualSlices(
        u8,
        &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 52, 53, 54 },
        r.columns(&buf),
    );
}

test "the 52 cap is real, refuses in both directions, and lifts with no chips" {
    var r = Rig.init();
    try r.setItChannels(60); // fine — no chip to protect
    try t.expectError(Error.ItChannelsOverCap, r.setModel(0, .mos8580));
    try t.expectEqual(@as(usize, 0), r.activeCount()); // refusal left no trace

    try r.setItChannels(52);
    try r.setModel(0, .mos8580);
    try t.expectError(Error.ItChannelsOverCap, r.setItChannels(53));
    try t.expectEqual(@as(u8, 52), r.it_channels);
    try t.expectError(Error.ItChannelsZero, r.setItChannels(0));

    // parking the chip hands the whole 64 back
    try r.setModel(0, null);
    try r.setItChannels(64);
}

test "labels: PCM by channel number, SID by chip:voice" {
    var r = Rig.init();
    try r.setModel(0, .mos8580);
    try r.setModel(3, .mos6581);
    var b: [5]u8 = undefined;
    try t.expectEqualStrings("CH01", r.label(0, &b));
    try t.expectEqualStrings("CH52", r.label(51, &b));
    try t.expectEqualStrings("1:1", r.label(52, &b));
    try t.expectEqualStrings("1:3", r.label(54, &b));
    try t.expectEqualStrings("4:1", r.label(61, &b));
    try t.expectEqualStrings("4:3", r.label(63, &b));
    // a parked chip's column keeps its name, until the samples have it
    try t.expectEqualStrings("2:1", r.label(55, &b));
    r = Rig.init();
    try t.expectEqualStrings("2:1", r.label(55, &b));
    r.it_channels = 56;
    try t.expectEqualStrings("CH56", r.label(55, &b));
    try t.expect(r.locOf(55) == null);
    try t.expectEqualStrings("2:2", r.label(56, &b));
}

test "free-form rigs (--sid-channels 4,5,6) still bind, and still collide" {
    var r = Rig.init();
    try r.setItChannels(3); // channels 0..2 are PCM
    try r.setChans(0, .{ 3, 4, 5 });
    try r.setModel(0, .mos8580);

    var buf: [MAX_CHANNELS]u8 = undefined;
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5 }, r.columns(&buf));
    var b: [5]u8 = undefined;
    try t.expectEqualStrings("1:1", r.label(3, &b)); // still a chip, still 1:1

    // growing the IT side over a live voice refuses instead of silently
    // reinterpreting a SID column as a PCM one
    try t.expectError(Error.ItChannelsOverCap, r.setItChannels(60));
    try t.expectError(Error.ChannelCollision, r.setItChannels(4));
    try t.expectEqual(@as(u8, 3), r.it_channels);
    // and two chips may not share a voice
    try r.setChans(1, .{ 5, 6, 7 });
    try t.expectError(Error.ChannelCollision, r.setModel(1, .mos6581));
}

// `--sid-channels 4,5` binds two of chip 0's three voices. The third is
// UNBOUND, and it has to be invisible in every direction at once: no
// column, no mask bit, no collision — otherwise the free-form M7 rigs
// that predate the cockpit start drawing a phantom column at 255.
test "an unbound voice takes no column, no mask bit and no offence" {
    var r = Rig.init();
    try r.setItChannels(3);
    try r.setChans(0, .{ 3, 4, UNBOUND });
    try r.setModel(0, .mos8580);

    try t.expectEqual(@as(usize, 2), r.sdChanCount());
    try t.expectEqual(@as(usize, 5), r.colCount());
    var buf: [MAX_CHANNELS]u8 = undefined;
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4 }, r.columns(&buf));
    try t.expectEqual(@as(u64, 0b11000), r.sdMask());
    try t.expectEqual(@as(?usize, null), r.colOf(UNBOUND));

    // and a second chip with its own unbound voice still packs adjacent
    try r.setChans(1, .{ 5, UNBOUND, 6 });
    try r.setModel(1, .mos6581);
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5, 6 }, r.columns(&buf));
    try t.expectEqual(@as(?usize, 6), r.colOf(6));
}

test "colChan and colOf round-trip over every drawn column" {
    var r = Rig.init();
    try r.setItChannels(8);
    for (0..MAX_SIDS) |c| try r.setModel(c, .mos8580);
    try t.expectEqual(@as(usize, 8 + 12), r.colCount());
    for (0..r.colCount()) |col| {
        const ch = r.colChan(col).?;
        try t.expectEqual(@as(?usize, col), r.colOf(ch));
    }
    try t.expectEqual(@as(?u8, null), r.colChan(r.colCount()));
}

// SPLIT's promise is that the SID columns are ALWAYS on screen and the
// crossing costs no key. Both halves are arithmetic, so both get pinned
// here: the block is present in the layout at any scroll position, and
// the column immediately left of the block is the column immediately
// left of the seam — LEFT/RIGHT walks straight across.
test "split: the SID block stays on screen however far the song scrolls" {
    var r = Rig.init();
    try r.setItChannels(40);
    try r.setModel(0, .mos8580); // 3 SID columns, block starts at col 40
    const n_cols = r.colCount(); // 43
    const cap = 8; // a terminal that fits eight columns

    for ([_]usize{ 0, 7, 20, 37 }) |scroll| {
        const lay = splitLayout(&r, true, scroll, 0, n_cols, cap);
        try t.expectEqual(@as(usize, 3), lay.n_pinned);
        try t.expectEqual(@as(usize, 40), lay.pin_first);
        try t.expect(lay.total() <= cap);
        // the pinned block is drawn, in order, at the tail of the screen
        for (0..3) |k| {
            try t.expectEqual(@as(usize, 40 + k), lay.colAt(lay.pin_at + k));
        }
        // and the scrolling side never shows a pinned column
        for (0..lay.left) |i| try t.expect(lay.colAt(i) < 40);
    }

    // the seam really is adjacent: at a scroll that reaches the block's
    // left neighbour, the slot before the seam IS column 39
    const lay = splitLayout(&r, true, 35, 0, n_cols, cap);
    try t.expectEqual(@as(usize, 39), lay.colAt(lay.pin_at - 1));
    try t.expect(lay.isSeam(lay.pin_at));
    try t.expectEqual(@as(usize, 40), lay.scroll_end); // '>' logic stops here
}

test "split: the pin never eats more than half, and degrades to plain" {
    var r = Rig.init();
    try r.setItChannels(8);
    for (0..MAX_SIDS) |c| try r.setModel(c, .mos8580); // 12 SID columns
    const n_cols = r.colCount(); // 20

    // a 10-column terminal: half is 5, so 5 of the 12 pin and the SD
    // side scrolls the rest (it is NOT allowed to swallow the song)
    const lay = splitLayout(&r, true, 0, 0, n_cols, 10);
    try t.expectEqual(@as(usize, 5), lay.n_pinned);
    try t.expectEqual(@as(usize, 5), lay.left);
    try t.expectEqual(@as(usize, 10), lay.total());

    // squeezed: the pin SHRINKS to the half-rule rather than refusing —
    // at two columns you still get one of the song and one of the chip
    const tiny = splitLayout(&r, true, 0, 0, n_cols, 2);
    try t.expectEqual(@as(usize, 1), tiny.n_pinned);
    try t.expectEqual(@as(usize, 1), tiny.left);
    // but a one-column terminal has nothing left to split, so: plain
    try t.expectEqual(@as(usize, 0), splitLayout(&r, true, 0, 0, n_cols, 1).n_pinned);
    // and so does a rig with nothing to pin
    const bare = Rig.init();
    try t.expectEqual(@as(usize, 0), splitLayout(&bare, true, 0, 0, 4, 8).n_pinned);
    // off is off
    try t.expectEqual(@as(usize, 0), splitLayout(&r, false, 0, 0, n_cols, 10).n_pinned);
}

// The half-rule is the pin's GUARANTEE, not its ceiling. m64's case: a
// three-column duet beside a six-column rig on a terminal that fits
// nine. Claiming exactly half pinned four and left two columns of the
// screen empty while 2:2 and 2:3 sat off-screen and unreachable.
test "split: the pin takes the slack the song does not need" {
    var r = Rig.init();
    try r.setItChannels(3);
    try r.setModel(0, .mos8580);
    try r.setModel(1, .mos6581); // 3 PCM + 6 SID = 9 columns
    const lay = splitLayout(&r, true, 0, 0, r.colCount(), 9);
    try t.expectEqual(@as(usize, 3), lay.left);
    try t.expectEqual(@as(usize, 6), lay.n_pinned); // ALL of it, not 4
    try t.expectEqual(@as(usize, 9), lay.total());
    try t.expect(!lay.pinHasMore());

    // ... but a WIDE song still only gets its half back
    try r.setItChannels(40);
    const wide = splitLayout(&r, true, 0, 0, r.colCount(), 9);
    try t.expectEqual(@as(usize, 4), wide.n_pinned);
    try t.expectEqual(@as(usize, 5), wide.left);
}

// When the block IS wider than the pin, the pin scrolls inside itself —
// otherwise the cursor walks off its right edge and vanishes, which is
// exactly what m64 hit on a four-chip rig.
test "split: the pinned side scrolls, and clamps at both ends" {
    var r = Rig.init();
    try r.setItChannels(40);
    for (0..MAX_SIDS) |c| try r.setModel(c, .mos8580); // 12 SID columns
    const n_cols = r.colCount();

    const a = splitLayout(&r, true, 0, 0, n_cols, 10);
    try t.expectEqual(@as(usize, 5), a.n_pinned);
    try t.expectEqual(@as(usize, 12), a.pin_total);
    try t.expect(a.pinHasMore());
    try t.expectEqual(@as(usize, 40), a.colAt(a.pin_at)); // first SD column

    // scrolled by 4: the pin shows block columns 4..8
    const b = splitLayout(&r, true, 0, 4, n_cols, 10);
    try t.expectEqual(@as(usize, 44), b.colAt(b.pin_at));
    try t.expectEqual(@as(usize, 48), b.colAt(b.pin_at + 4));

    // and it can never scroll past the end of the block
    const c = splitLayout(&r, true, 0, 99, n_cols, 10);
    try t.expectEqual(@as(usize, 7), c.pin_scroll); // 12 - 5
    try t.expectEqual(@as(usize, 51), c.colAt(c.pin_at + 4)); // the last one
    try t.expect(!c.pinHasMore());
}

// ---- XIII.a: THE DUST SLOTS ---------------------------------------

test "born unarmed: a rig with no DUST slot is the rig DUET always had" {
    const r = Rig.init();
    try t.expectEqual(@as(usize, 0), r.dustCount());
    try t.expectEqual(@as(u64, 0), r.dustMask());
    try t.expectEqual(@as(usize, 64), r.itCap()); // not 48
    try t.expectEqual(@as(usize, 4), r.colCount()); // the template's four
    try t.expectEqual(r.sdColStart(), r.rigColStart());
    try t.expectEqual(r.sdChanCount(), r.rigChanCount());
    // and every DUST channel reads as the plain IT column it is
    var b: [5]u8 = undefined;
    try t.expectEqualStrings("CH49", r.label(48, &b));
    try t.expectEqual(@as(?usize, null), r.dustSlotOf(48));
}

test "the fixed home extended: SYN1..4 tile 48..51, right under the chips" {
    try t.expectEqual(@as(usize, 48), DUST_BASE);
    try t.expectEqual(SD_BASE, DUST_BASE + MAX_DUST); // they abut exactly
    var seen: u64 = 0;
    for (0..MAX_DUST) |s| {
        try t.expectEqual(@as(u8, @intCast(DUST_BASE + s)), dustChan(s));
        seen |= @as(u64, 1) << @intCast(dustChan(s));
    }
    try t.expectEqual(@as(usize, MAX_DUST), @popCount(seen));
    try t.expectEqual(@as(u64, 0), seen & ((@as(u64, 1) << DUST_BASE) - 1));
}

test "one armed slot: a column between the PCM block and the chips" {
    var r = Rig.init();
    try r.setDust(0, true);
    try r.setModel(0, .mos8580);
    try t.expectEqual(@as(usize, 1), r.dustCount());
    try t.expectEqual(@as(usize, 4 + 1 + 3), r.colCount());

    // the view order is PCM · SYN · SD (DESIGN-DUST §5.1)
    var buf: [MAX_CHANNELS]u8 = undefined;
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 48, 52, 53, 54 }, r.columns(&buf));
    try t.expectEqual(@as(?usize, 4), r.colOf(48));
    try t.expectEqual(@as(?u8, 48), r.colChan(4));
    try t.expectEqual(@as(usize, 5), r.sdColStart()); // the chips moved right
    try t.expectEqual(@as(usize, 4), r.rigColStart()); // ... the rig side did not

    var b: [5]u8 = undefined;
    try t.expectEqualStrings("DUST1", r.label(48, &b)); // the s93 rename
    try t.expectEqualStrings("1:1", r.label(52, &b));
    try t.expectEqual(@as(u64, 1) << 48, r.dustMask());
    try t.expectEqual(@as(usize, 0), r.dustSlotOf(48).?);
}

test "a gap in the slots closes in the view, and parking never destroys" {
    var r = Rig.init();
    try r.setDust(1, true);
    try r.setDust(3, true);
    var buf: [MAX_CHANNELS]u8 = undefined;
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 49, 51 }, r.columns(&buf));
    try t.expectEqual(@as(?usize, 5), r.colOf(51));
    try t.expectEqual(@as(?usize, null), r.colOf(50)); // slot 2 is parked

    // park slot 1: the channel keeps its bytes and goes back to being
    // an IT column — nothing about the rig moved
    try r.setDust(1, false);
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 51 }, r.columns(&buf));
    var b: [5]u8 = undefined;
    try t.expectEqualStrings("CH50", r.label(49, &b));
    try r.setDust(1, true); // ... and back, exactly where it was
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 49, 51 }, r.columns(&buf));
}

test "XIV: the DUSK home is 40..47 and the view order is PCM/DUSK/DUST/SD" {
    var r = Rig.init();
    try r.setModel(0, .mos8580);
    try r.setDust(0, true);
    try r.setDusk(0, true);
    try r.setDusk(5, true);
    try t.expectEqual(@as(usize, 2), r.duskCount());
    try t.expectEqual(@as(usize, 4 + 2 + 1 + 3), r.colCount());

    var buf: [MAX_CHANNELS]u8 = undefined;
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 40, 45, 48, 52, 53, 54 }, r.columns(&buf));
    try t.expectEqual(@as(?usize, 4), r.colOf(40));
    try t.expectEqual(@as(?usize, 5), r.colOf(45));
    try t.expectEqual(@as(?u8, 45), r.colChan(5));
    try t.expectEqual(@as(usize, 4), r.rigColStart());
    try t.expectEqual(@as(usize, 6), r.dustColStart()); // DUSK sits in front
    try t.expectEqual(@as(usize, 7), r.sdColStart());

    var b: [5]u8 = undefined;
    try t.expectEqualStrings("DUSK1", r.label(40, &b));
    try t.expectEqualStrings("DUSK6", r.label(45, &b));
    try t.expectEqual((@as(u64, 1) << 40) | (@as(u64, 1) << 45), r.duskMask());
    try t.expectEqual(@as(usize, 5), r.duskSlotOf(45).?);
    try t.expectEqual(@as(?usize, null), r.duskSlotOf(41)); // parked = plain IT

    // parking never destroys, and the gap closes in the view
    try r.setDusk(0, false);
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 45, 48, 52, 53, 54 }, r.columns(&buf));
    try t.expectEqualStrings("CH41", r.label(40, &b));
}

test "XIV: the 40 cap is real, refuses both ways, and lifts when the last slot parks" {
    var r = Rig.init();
    try r.setItChannels(52);
    try t.expectError(Error.ItChannelsOverCap, r.setDusk(0, true));
    try t.expect(!r.duskOn(0)); // the refusal left no trace

    try r.setItChannels(40);
    try r.setDusk(3, true);
    try t.expectEqual(@as(usize, IT_CAP_DUSK), r.itCap());
    try t.expectError(Error.ItChannelsOverCap, r.setItChannels(41));
    try t.expectEqual(@as(u8, 40), r.it_channels);

    // a DUST slot on top does not lower it further — 40 is the floor
    try r.setDust(0, true);
    try t.expectEqual(@as(usize, IT_CAP_DUSK), r.itCap());
    try r.setDust(0, false);

    try r.setDusk(3, false);
    try t.expectEqual(@as(usize, MAX_CHANNELS), r.itCap()); // lifts whole
    try r.setItChannels(64);
}

test "the 48 cap is real, refuses both ways, and lifts when the last slot parks" {
    var r = Rig.init();
    try r.setItChannels(52);
    try t.expectError(Error.ItChannelsOverCap, r.setDust(0, true));
    try t.expect(!r.dustOn(0)); // the refusal left no trace

    try r.setItChannels(48);
    try r.setDust(0, true);
    try t.expectEqual(@as(usize, IT_CAP_DUST), r.itCap());
    try t.expectError(Error.ItChannelsOverCap, r.setItChannels(49));
    try t.expectEqual(@as(u8, 48), r.it_channels);

    // a chip on top does not lower it further — 48 is already under 52
    try r.setModel(0, .mos8580);
    try t.expectEqual(@as(usize, 48), r.itCap());
    // parking every slot hands the chips' own 52 back
    try r.setDust(0, false);
    try t.expectEqual(@as(usize, IT_CAP), r.itCap());
    try r.setItChannels(52);
    // ... and now the slot cannot come back until the IT side yields
    try t.expectError(Error.ItChannelsOverCap, r.setDust(0, true));
    try t.expectError(Error.DustSlotOutOfRange, r.setDust(MAX_DUST, true));
}

test "a free-form chip may not squat in an armed slot's home" {
    var r = Rig.init();
    try r.setItChannels(3);
    try r.setChans(0, .{ 47, 48, 49 }); // straight through the DUST homes
    try r.setModel(0, .mos8580);
    try t.expectError(Error.ChannelCollision, r.setDust(1, true));
    // the fixed home is fine, because the two blocks tile
    try r.setChans(0, homeChans(0));
    try r.setDust(1, true);
    try r.validate();
}

test "colChan and colOf round-trip over a full four-slot, four-chip rig" {
    var r = Rig.init();
    try r.setItChannels(8);
    for (0..MAX_DUST) |s| try r.setDust(s, true);
    for (0..MAX_SIDS) |c| try r.setModel(c, .mos8580);
    try t.expectEqual(@as(usize, 8 + 4 + 12), r.colCount());
    for (0..r.colCount()) |col| {
        const ch = r.colChan(col).?;
        try t.expectEqual(@as(?usize, col), r.colOf(ch));
    }
    try t.expectEqual(@as(?u8, null), r.colChan(r.colCount()));
}

test "split pins the whole rig side: the SYN columns never scroll away" {
    var r = Rig.init();
    try r.setItChannels(40);
    try r.setDust(0, true);
    try r.setModel(0, .mos8580); // 40 PCM + 1 SYN + 3 SID
    const n_cols = r.colCount();
    const lay = splitLayout(&r, true, 0, 0, n_cols, 10);
    try t.expectEqual(@as(usize, 4), lay.n_pinned); // SYN1 + the three voices
    try t.expectEqual(@as(usize, 40), lay.pin_first);
    try t.expectEqual(@as(usize, 40), lay.colAt(lay.pin_at)); // SYN1 first
    try t.expectEqual(@as(usize, 43), lay.colAt(lay.pin_at + 3));
}

test "model names round-trip the .zon spelling" {
    try t.expectEqualStrings("6581", Model.mos6581.name());
    try t.expectEqualStrings("8580", Model.mos8580.name());
    try t.expectEqual(@as(?Model, .mos6581), Model.parse("6581"));
    try t.expectEqual(@as(?Model, .mos8580), Model.parse("8580"));
    try t.expectEqual(@as(?Model, null), Model.parse("6582"));
}

// ---- X.2/X.3: THE FILE'S CHIPS ------------------------------------
// The one derivation the shape-aware cockpit turns on, so it is pinned
// here rather than discovered from a screenshot.

test "adoptFileChips: the module's count, no columns, and nothing derived moves" {
    var r = Rig.init();
    r.it_channels = 16;
    const two = r.adoptFileChips(2, .mos8580);
    try t.expectEqual(@as(usize, 2), two.activeCount());
    try t.expectEqual(@as(?Model, null), two.chips[2].model);
    // the whole point: file-owned voices are UNBOUND, so every derived
    // number behaves as if there were no chips on the grid at all
    try t.expectEqual(@as(u64, 0), two.sdMask());
    try t.expectEqual(@as(usize, 0), two.sdChanCount());
    try t.expectEqual(@as(usize, 16), two.colCount());
    try two.validate();
}

test "adoptFileChips: a declared model wins, the default fills the rest" {
    var r = Rig.init();
    r.chips[1].model = .mos6581; // as a .zon declared it
    r.chips[1].pan = -40;
    const two = r.adoptFileChips(2, .mos8580);
    try t.expectEqual(@as(?Model, .mos8580), two.chips[0].model);
    try t.expectEqual(@as(?Model, .mos6581), two.chips[1].model);
    try t.expectEqual(@as(i8, -40), two.chips[1].pan); // pan survives
}

test "adoptFileChips: shrinking parks the chips the module does not need" {
    const four = Rig.init().adoptFileChips(4, .mos8580);
    const one = four.adoptFileChips(1, .mos8580);
    try t.expectEqual(@as(usize, 1), one.activeCount());
    try one.validate();
}

test "adoptFileChips: a wide IT half is clamped under the SD block's home" {
    var r = Rig.init();
    r.it_channels = 60; // legal with no chip live (the whole 64)
    const one = r.adoptFileChips(1, .mos8580);
    try t.expectEqual(@as(u8, IT_CAP), one.it_channels);
    try one.validate(); // ... and the result is never an invalid rig
}

test "XXXV.7: whose column is it - driven, shown, hidden below CH41, hidden from CH41 up" {
    const all = ~@as(u64, 0);
    const from = struct {
        fn ch(n: u8) u64 { // CHn to CH64
            return ~@as(u64, 0) << @intCast(n - 1);
        }
    }.ch;
    // nothing on: the width alone says it. Narrow, a parked slot's home is silent
    var r = Rig.init();
    try t.expectEqual(from(41), r.notSamples());
    try t.expectEqual(from(41), r.silentMask());
    try t.expectEqual(from(5) & ~from(41), r.hiddenMask()); // ... and CH05-CH40 play on
    // as wide as its notes: what the grid shows is the samples'
    for ([_]u8{ 40, 41, 47, 52, 63 }) |w| {
        r.it_channels = w;
        try t.expectEqual(from(w + 1), r.notSamples());
        try t.expectEqual(0, r.hiddenMask());
    }
    r.it_channels = 64;
    try t.expectEqual(0, r.notSamples());
    try t.expectEqual(0, r.hiddenMask());

    // one on, the others parked: DUSK's home below DUST's cap, SID 2's beside SID 1's
    r = Rig.init();
    r.dust[1].on = true;
    try t.expectEqual(from(41), r.notSamples());
    try t.expectEqual(from(41) & ~(@as(u64, 1) << 49), r.silentMask());
    r.it_channels = 44; // legal with DUST on: CH41-CH44 are the samples'
    try t.expectEqual(from(45), r.notSamples());

    // a chip on CH04-CH06 is no home: driven while it is on, samples when it is off
    r = Rig.init();
    r.it_channels = 3;
    r.chips[0] = .{ .model = .mos8580, .chans = .{ 3, 4, 5 } };
    try t.expectEqual(from(41) | 0b111000, r.notSamples());
    try t.expectEqual(from(41), r.silentMask());
    r.chips[0].model = null;
    try t.expectEqual(from(41), r.notSamples());
    try t.expect(r.hiddenMask() & 0b111000 == 0b111000);

    // a co-play: CH52 is the last column its grid has, so a full one is all 64
    r = Rig.init();
    r.it_channels = 64;
    r = r.adoptFileChips(2, .mos8580);
    try t.expectEqual(@as(u8, IT_CAP), r.it_channels);
    try t.expectEqual(0, r.notSamples());
    try r.setItChannels(51);
    try t.expectEqual(from(52), r.silentMask());
    // ... and a duet's SIDs switched off, a module put beside it: silent still
    r = Rig.init().adoptFileChips(1, .mos8580);
    try t.expectEqual(from(41), r.silentMask());

    // every rig there is: the four answers share no column and leave none out,
    // and what the grid draws is never silent
    var prng = std.Random.DefaultPrng.init(0x357);
    const rnd = prng.random();
    for (0..20000) |_| {
        r = Rig.init();
        for (&r.chips) |*c| if (rnd.boolean()) {
            c.model = .mos6581;
        };
        for (&r.dust) |*d| d.on = rnd.int(u2) == 0;
        for (&r.dusk) |*d| d.on = rnd.int(u3) == 0;
        if (rnd.int(u3) == 0) r = r.adoptFileChips(1 + rnd.uintLessThan(usize, 4), .mos8580);
        try r.setItChannels(1 + rnd.uintLessThan(u8, @intCast(r.itCap())));
        var shown: u64 = 0;
        for (0..r.colCount()) |col| shown |= @as(u64, 1) << @intCast(r.colChan(col).?);
        try t.expectEqual(0, shown & (r.silentMask() | r.hiddenMask()));
        try t.expectEqual(all, r.drivenMask() | r.silentMask() | ~r.notSamples());
        try t.expectEqual(0, r.silentMask() & ~from(41));
        try t.expectEqual(0, r.hiddenMask() & r.notSamples());
        if (r.it_channels < r.itCap()) try t.expectEqual(all, shown | r.silentMask() | r.hiddenMask());
    }
}
