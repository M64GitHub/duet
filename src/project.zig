//! Project file — DUET's own CONTAINER (block XVII, s113).
//!
//! A project is a ZON text file that holds the session's own data and
//! names the DOCUMENTS it plays. **A container is not a format** (m64,
//! s112): DUET has a container, and every artifact inside it that the
//! world already has a format for *is* that format, unmodified — the
//! song is a real `.it` that OpenMPT opens, an instrument written out
//! is a real `.swi`, an export is a real `.swm`.
//!
//! THE PROJECT IS THE CONTAINER, AND NOTHING IT HOLDS IS A LINK
//! (`internal_docs/SETTLED.md`). The SW instrument bank is *inside* the file:
//! `.swi_bank` carries each S## slot's `.swi` BODY as hex, positional,
//! all 36 slots, holes spelled `.{}`. `.from` beside it is the origin
//! LABEL — a basename with no directory part, so it cannot be resolved
//! and therefore cannot be written to; the bug is unrepresentable, not
//! merely forbidden. This is IT's own `filename` field exactly
//! (`it/format.zig:126`): stored, displayed, written, byte-identity
//! tested, and resolved by nothing.
//!
//! A DOCUMENT stays a FILE. `.it` and a co-play `.swm` sit beside the
//! `.zon`, because in a co-play project the `.swm` genuinely IS song
//! data. The SID side is EITHER/OR by design (m64, session 5):
//!   .swm = "song.swm"            — SW songs: SID notes live in SWM
//!                                  patterns (IT+SWM co-playback = M8,
//!                                  IT is the timing master there)
//!   .swi_bank = .{ ... }         — hybrid: SID notes live in the IT
//!     .sid_channels = .{ 4,5,6 }   pattern on these channels (M7)
//! Never both, never auto-converted: where the SID notes live is the
//! user's model of the song, not a side effect of loading a file.
//!
//! Example (the `.it` path is relative to the project file; the bank
//! is not a path at all):
//!   .{
//!       .version = 11,
//!       .name = "Neon Skyline",
//!       .author = "m64",
//!       .it = "skyline.it",
//!       .swi_bank = .{
//!           .{ .data = "a104...", .from = "bass.swi" },
//!           .{},                  // S02 exists and holds nothing
//!           ...                   // ... all 36, every time
//!       },
//!       .sid_channels = .{ 4, 5 },
//!       .sid_model = "8580",
//!   }

const std = @import("std");
const sidrig = @import("sid/rig.zig");
const dsp = @import("audio/dsp.zig");
const fx = @import("audio/fx.zig"); // THE SEND FX (M32) — knobs the room saves
const dustm = @import("sid/dust.zig"); // DUST (XIII) — the patch bank lives here
const duskm = @import("sid/dusk.zig"); // DUSK (XIV) — the K## bank lives here
/// XVII — the SW instrument bank travels INSIDE the container now, so
/// the reader parses one. `swinst.zig` imports nothing but `std` (it is
/// a pure format module, like `it/format.zig`), and the WRITE side takes
/// bytes rather than instruments on purpose: `.data` is the `.swi`
/// writer's own output, so there is exactly one encoding of an
/// instrument in DUET and nothing here re-invents it.
const swinst = @import("sid/swinst.zig");
const events = @import("events.zig"); // THE MARKERS' type (XXI.d, v12)

/// v4 (s93): the `.dusk` block — NEW VOCABULARY SHIPS WITH A VERSION
/// BUMP. v5 (s94, XIV.b): a K## patch may carry `.alias` and a
/// `.tables` block (MORPH + PITCH through the scan engine) — the same
/// law, the same gate (A40, the writer-side law): an s90-era build must refuse a
/// file it would otherwise silently strip the wavetable synth from.
/// v6 (s95, XIV.b+): the `.mixer` block's `.dusk` strips + `.dusk_send`
/// — an older build would silently strip a DUSK mix instead.
/// v7 (s96, XIV.c): a K## patch may carry `.filter` (the SVF base) and
/// its `.tables` block a `.filter` table — an older build would strip
/// the filter and render the raw oscillator as if nothing was lost.
/// v8 (s97, XIV.d): a K## patch may carry `.amp_src` and a `.mod` block
/// (4 LFOs, 4 DAHDSR envelopes, 8 routes — DUSK's own enums) — an older
/// build would strip the whole matrix and render the patch inert.
/// v9 (s98, XIV.e): a K## patch may carry the VOICE GRID —
/// `.voices`/`.interval`/`.detune`/`.strum_ms`/`.width`/`.phase` — an
/// older build would collapse every chord to its root note.
/// v10 (s99, XIV.f): a K## patch may carry `.vel` (the vol column's
/// binding), sparse `.macros` (the sixteen `SFx` slots) and
/// `.amp_trig` (the glide's re-gate answer) — an older build would
/// strip the dialect's bindings and render every velocity flat.
/// v11 (s113, XVII.A1): **THE CONTAINER** — `.swi_bank` carries the SW
/// instruments' BODIES instead of `.swi` carrying paths to them. The
/// bump is the same law as every one above it, from the other side: an
/// s112-era build reading a v11 file would find no `.swi` and open the
/// project with an empty instrument bank, silently.
/// v12 (s131, XXI.d): **THE MARKERS** — `.markers`, the sync table the
/// event ring fires for a demo or a game (`.{ .pattern, .row, .chan,
/// .value }`, ruled s125b). An older build would strip the table and
/// play the song with its sync points gone, silently — the same law.
/// v13 (s173, XXX): **DUST'S FM** — a D## patch may carry `.fm` (the
/// algorithm, four operators, the amounts, the mix) and is then written
/// `.engine = 2`. An older build would strip the FM and play a different
/// sound under the same name, silently — the same law.
/// v14 (s174, XXX.2c): **FM AS DESTINATIONS** — a D## route or binding
/// may point at `.fm_link_1..4` / `.fm_ratio_1..4` (m64: per operator).
/// An older build would refuse the literal as a parse error with the
/// wrong story; the bump makes it refuse the file as newer, in words.
/// v15 (s174, XXX Phase 3): **THE SID IN ROW** — a D## patch's `.fm` may
/// carry `.pw_src/.pw_amt`, `.cut_src/.cut_amt` and `.sync_src` (FM onto
/// the pulse width, the cutoff, and a hard sync). An older build would
/// drop the fields — `ignore_unknown_fields` — and play the patch
/// without them, silently: the same law.
/// v16 (s174, XXX Phase 3+): `.fm_carrier`, `.fm_pw_amt`, `.fm_cut_amt`
/// as a route's or a binding's destination — new vocabulary, the bump.
/// v17 (s188, XXXV.1): **RETRIG** — a D## patch's `.fm` may carry
/// `.retrig = .note` (every note strikes the operators). Absent it is
/// `.gate`, what every file before it plays; an older build would drop the
/// word and let the bells of a melody fade.
/// v18 (XXXV.3b): **TIGHT** — `.sid_timing = "tight"`: samples and SID
/// hit together. Absent it is EXACT, SID-Wizard's own timing, what every file
/// before it plays; an older build would drop the word and play the SID half
/// a tick late.
pub const VERSION = 18;

/// THE S## ADDRESS SPACE, on disk. 36 = `swexport.MAX_SW_INSTRUMENTS` =
/// `SwiPool.CAP` in main.zig; it is spelled here rather than imported
/// because the FILE's shape must not move when a rig does (that is the
/// slot law's whole point), and the two are pinned equal by a test.
pub const SWI_SLOTS: usize = 36;

/// The pattern editor's channel hop can be big, but not so big that one
/// press crosses the whole song — 16 is two full duets' worth of columns.
pub const MAX_HOP: u8 = 16;

/// THE CCH-HOP's resting stride (m64, IX.6). It was **1** for as long as
/// the grid was four columns wide, which made Ctrl+Left/Right an exact
/// twin of the bare arrows — a key that did nothing you could see. IX.1
/// gave a fresh song sixteen columns and the papercut became obvious, so
/// the stride now matches P-HOP's four: one press crosses a duet's PCM
/// side, four cross the whole default grid. A project that never wrote
/// `.chan_hop` never expressed an opinion, so it takes this.
///
/// **1 again since s177** (m64's ruling): the fresh grid is FOUR columns
/// again (`sidrig.DEFAULT_IT_CHANNELS`), so IX.6's premise is gone — a
/// stride of four would cross the whole grid in one press. In EDIT mode
/// the bare arrows walk FIELDS, so a hop of one is still a key you can
/// see: one channel per press. A project saved at IX.6's four wrote
/// nothing and now opens at 1; one saved at any other stride is untouched.
pub const DEFAULT_CHAN_HOP: u8 = 1;

pub fn clampHop(n: u8) u8 {
    return std.math.clamp(n, 1, MAX_HOP);
}

/// One chip of the v2 rig. `channels` is 1-based like sid_channels was;
/// absent means the fixed home for that slot, which is what the cockpit
/// writes — it is spelled out anyway so the file stays readable and so
/// free-form M7 bindings have somewhere to live.
const RawChip = struct {
    model: ?[]const u8 = null, // "6581" | "8580"; absent = PARKED
    pan: i8 = 0, // -100 left .. +100 right (DUET-side monitor)
    channels: []const u8 = &.{}, // 1-based, order = voice
};

/// ONE S## SLOT ON DISK (v11, XVII.A1) — read and written in the same
/// shape, the OutDust rule: exactly one description of a slot on disk.
///
/// `data` IS the `.swi` file, hex-encoded: the exact bytes
/// `--resave out.swi` writes, so `swinst.parseSwiFile` reads a slot and
/// the writer's 324/324 byte-identity test is INHERITED rather than
/// re-earned. Lowercase, no separators, even length.
///
/// A HOLE IS `.{}` — DECLARED, not inferred. A slot with no `.data` is
/// empty; a slot with `.data` is occupied whatever its bytes say. The
/// old form deduced emptiness from content; v11 has the FILE say it,
/// which is strictly better for a block whose whole subject is that a
/// slot's identity is its NUMBER.
///
/// `from` is the origin LABEL and never a path: a basename, kept
/// because it identifies an instrument against the library on disk and
/// prefills the save dialog. There is NO third name — the instrument's
/// own 8-char SW name lives inside the body, where `.swi` and `.swm`
/// both carry it.
const RawSwiSlot = struct {
    data: []const u8 = "",
    from: []const u8 = "",
};

/// The on-disk shape (everything optional so v0 files stay minimal).
const Raw = struct {
    version: u32 = VERSION,
    name: []const u8 = "",
    author: []const u8 = "",
    comment: []const u8 = "",
    it: ?[]const u8 = null,
    swm: ?[]const u8 = null,
    /// v11 (XVII.A1): THE SW INSTRUMENT BANK, bodies and all. Positional
    /// and 36 long when it is written at all; a project with NO SW
    /// instrument writes no bank, exactly as `.dust`/`.dusk` write
    /// nothing when unarmed (m64's call, s113).
    swi_bank: []const RawSwiSlot = &.{},
    /// v10 and older: the bank as PATHS to `.swi` files elsewhere on
    /// disk — the reference model block XVII exists to end, because a
    /// save wrote through into every folder it pointed at.
    ///
    /// THE READ ROAD IS GONE (XVII.A4); this field is DECLARED so that
    /// it can be REFUSED, and for no other reason. `ignore_unknown_
    /// fields` is on below, so deleting it would not raise anything: a
    /// v10 project would load cleanly, silently, with its entire
    /// instrument bank dropped — the exact failure `internal_docs/GOTCHAS.md`
    /// records as *"a stale exe LOADS the new file cleanly and plays it
    /// wrong, instead of refusing"*. It is the mirror of the too-new
    /// version gate, pointing backwards.
    ///
    /// Nothing here resolves a path or opens a file any more, which
    /// makes `load()` the last road that ever touched a file somewhere
    /// else on disk — now closed. *A project is self-contained* stops
    /// being a convention and becomes an invariant.
    swi: []const []const u8 = &.{},
    /// v2: the chip inventory + how many PCM columns are live.
    sids: []const RawChip = &.{},
    it_channels: ?u8 = null,
    /// v3 additive (s64): THE SAMPLING KNOB — how reSID turns the chip's
    /// MHz into the device's kHz, rig-wide. Absent = `interpolate`, what
    /// DUET has always played, so every project written before this
    /// sounds exactly as it did.
    sid_quality: ?[]const u8 = null,
    /// v18 (XXXV.3b): when a SID note's tone comes, "tight" or "exact".
    /// Absent = EXACT.
    sid_timing: ?[]const u8 = null,
    /// How many channels Ctrl+Left/Right hops in the pattern editor.
    /// A view preference, but a per-SONG one: the stride that fits a
    /// grid follows from how that grid is laid out. Absent = 1.
    chan_hop: ?u8 = null,
    pat_hop: ?u8 = null,
    /// v1 and older: ONE chip, spelled as a channel list and a model.
    /// Still read (a v1 project must keep opening); migrated into
    /// `sids[0]` below, and never written again.
    sid_channels: []const u8 = &.{}, // 1-based pattern channels, order = voice
    sid_model: ?[]const u8 = null, // "6581" | "8580"
    /// v3: THE ROOM (M17) — the mixer's saved knobs. Absent = a virgin
    /// room; every entry inside is optional the same way, so the file
    /// carries only what the user dialed (omit-when-virgin).
    mixer: ?RawMixer = null,
    /// v3 additive (I.4d): THE BOUNCE's resting knobs. Absent = virgin.
    bounce: ?RawExport = null,
    /// v3 additive (s37): the session chord table, packed bytes as an
    /// int list (u16 on disk — a u8 slice is a STRING to ZON, the
    /// sid_channels lesson). Absent = empty.
    chords: []const u16 = &.{},
    /// v3 additive (XIII): DUST's armed slots. Absent = BORN UNARMED,
    /// which is every project written before the synth existed and
    /// every one written since that never armed one.
    dust: ?RawDust = null,
    /// v4 (XIV): DUSK — the wavetable synth's armed slots + K## bank.
    /// Absent = BORN UNARMED, the same law one block over.
    dusk: ?RawDusk = null,
    /// v12 (XXI.d): THE MARKERS — the sync table. Absent = none. The
    /// file speaks the grid's numbers: `.pattern` and `.row` as the
    /// grid shows them (from 0), `.chan` 1-based like `.sid_channels`.
    markers: []const RawMarker = &.{},
};

/// One sync marker on disk (v12). Every field defaults so a hand-written
/// table can be sparse; the reader load-clamps and skips what no grid
/// could show (a channel past 64, a pattern past the format's 200).
const RawMarker = struct {
    pattern: u8 = 0,
    row: u16 = 0,
    chan: u8 = 1,
    value: u16 = 0,
};

/// DUST's `.zon` block. Only ARMED slots are written — absence IS
/// parked, the slot law's own spelling — and each carries the one other
/// fact the SLOT owns: which patch it plays.
///
/// XIII.b adds THE BANK. Only NON-BLANK patches appear, for the same
/// reason: a blank D## IS the default patch (THREE SAWS), so absence
/// carries it exactly. Inside a patch every field defaults to the
/// runtime's own, so a file holds only what a hand has moved — and
/// `ignore_unknown_fields` plus the `engine` byte mean a patch written
/// by a later DUST opens here with what this build understands.
const RawDust = struct {
    slots: []const RawDustSlot = &.{},
    patches: []const RawPatch = &.{},
};
const RawDustSlot = struct {
    /// 1-based, SYN1..SYN4 (the file speaks the screen's numbers)
    slot: u8,
    /// 1-based, D01..D20 hex on screen. Absent = D01.
    patch: u8 = 1,
    /// XV (m64's ruling, s109) — THE CHIP THIS SLOT PLAYS ON, in the
    /// `.sids[]` spelling. Absent = 6581, which is what every DUST patch
    /// ever saved already sounded like, so no older file changes.
    ///
    /// It lives HERE and not in the patch because the model is hardware
    /// and a patch is sound. Files written before s109 may still spell
    /// `.model` inside a D## block; `ignore_unknown_fields` drops it.
    model: ?[]const u8 = null,
};

/// DUSK's `.zon` block (XIV) — RawDust's law one bank over: only ARMED
/// slots, only NON-BLANK patches (a blank K## IS the default patch,
/// AFTERGLOW), every field the runtime's own default so a file holds
/// only what a hand has moved.
const RawDusk = struct {
    slots: []const RawDuskSlot = &.{},
    patches: []const RawDuskPatch = &.{},
};
const RawDuskSlot = struct {
    /// 1-based, DUSK1..DUSK8 (the file speaks the screen's numbers)
    slot: u8,
    /// 1-based, K01..K20 hex on screen. Absent = K01.
    patch: u8 = 1,
};
/// One K## patch on disk — read and written in the SAME shape (the
/// OutDust rule: exactly one description of a patch on disk).
const RawDuskPatch = struct {
    idx: u8,
    /// THE TYPE + VERSION dispatch key, first.
    engine: u8 = duskm.ENGINE_DUSK_V1,
    name: []const u8 = "",
    /// S## the oscillator reads; $00 = the BUILT-IN morph table.
    sample: u8 = 0,
    frame_len: u16 = duskm.FRAME_LEN_DEFAULT,
    /// the SID-nibble amp ADSR, four nibbles as one u16 (`0x00F6`)
    adsr: u16 = 0x00F6,
    amp: u8 = duskm.AMP_MAX,
    morph: f32 = 0.0,
    /// v5 (XIV.b): `clean` reads the band-limited mips, `raw` the
    /// unfiltered frames. Absent = clean, which is every pre-b file.
    alias: duskm.Alias = .clean,
    /// v7 (XIV.c): the SVF base a note starts from. Absent = no output
    /// selected = the filter stands aside (every pre-c file).
    filter: ?RawDuskFilter = null,
    /// v8 (XIV.d): who shapes the note — the SID nibbles, or one of
    /// the four envelopes as a VCA (§9). Absent = adsr, every pre-d file.
    amp_src: duskm.AmpSrc = .adsr,
    /// v8 (XIV.d): the mod matrix, sparse — only what a hand has moved.
    mod: ?RawDuskMod = null,
    /// v9 (XIV.e): THE VOICE GRID (§8's second half). Every default is
    /// the runtime's own — absence carries a one-voice patch exactly,
    /// which is every pre-e file.
    voices: u8 = 1,
    interval: [duskm.MAX_VOICES]i8 = @splat(0),
    detune: [duskm.MAX_VOICES]i8 = duskm.DETUNE_LADDER,
    strum_ms: u16 = 0,
    width: u8 = duskm.WIDTH_DEFAULT,
    phase: duskm.PhaseMode = .spread,
    /// v10 (XIV.f): THE DIALECT's bindings. `vel` ABSENT is the binding
    /// a fresh patch carries (amp, −64..0, inert at full velocity);
    /// `macros` is sparse — an unbound slot is not written at all; and
    /// `amp_trig` is B7's glide re-gate answer (absent = keep).
    vel: ?RawDuskBind = null,
    macros: ?[]const RawDuskBind = null,
    amp_trig: duskm.AmpTrig = .keep,
    /// v5 (XIV.b): the tables (+ FILTER since v7). Absent = all empty.
    tables: ?RawDuskTables = null,
};

/// XIV.f — one DUSK binding on disk (`RawBind` one bank over: DUSK's
/// own destination enum). Sparse and 1-based; the velocity binding
/// writes its own field and leaves `idx` alone.
const RawDuskBind = struct {
    /// 1-based, M01..M10 (hex) on the MACRO face.
    idx: u8 = 0,
    /// null = unnamed (the RawBind rule)
    label: ?[]const u8 = null,
    dest: duskm.ModDest = .none,
    /// where the input's 0 and its top land, in `dest`'s own units
    min: i16 = 0,
    max: i16 = 0,
    curve: duskm.BindCurve = .lin,
};

/// XIV.d — DUSK's modulation on disk. The LFO and envelope SHAPES are
/// dust's own structs (imported as data), so their raw mirrors are
/// REUSED verbatim (`RawLfo`/`RawModEnv` below); the ROUTE speaks
/// DUSK's own source/destination enums, serialized BY NAME (A21's law:
/// a `.zon` written by any build opens in any other).
const RawDuskRoute = struct {
    /// 1-based, the matrix's own row number
    idx: u8,
    src: duskm.ModSource = .lfo_a,
    dst: duskm.ModDest = .none,
    /// in the DESTINATION's own units (cutoff units, res steps, drive
    /// steps, % of the frame axis, cents, level steps)
    amount: i16 = 0,
    curve: duskm.RouteCurve = .lin,
};

const RawDuskMod = struct {
    lfos: []const RawLfo = &.{},
    envs: []const RawModEnv = &.{},
    routes: []const RawDuskRoute = &.{},
};

/// The filter base on disk (XIV.c) — DUST's `RawFilterBase` minus the
/// route the SVF has no use for, plus B14's byte-wide `res` and the
/// `drive` (64 = unity). Load-clamped onto the register rails.
const RawDuskFilter = struct {
    cutoff: u16 = 1024,
    res: u8 = 0,
    drive: u8 = duskm.DRIVE_UNITY,
    lp: bool = false,
    bp: bool = false,
    hp: bool = false,
};

/// One DUSK table on disk — the DUST `RawTable` minus the per-voice
/// `phase` offsets (DUSK's scanners are per NOTE INSTANCE, §7 — there
/// is no phase to write).
fn RawDuskTable(comptime Step: type) type {
    return struct {
        len: u8 = 0,
        loop_start: u8 = 0,
        loop_end: u8 = 0,
        dir: dustm.ScanDir = .fwd,
        rate_mode: dustm.RateMode = .hz,
        rate: f32 = 50.0,
        steps: []const Step = &.{},
    };
}

const RawDuskTables = struct {
    morph: ?RawDuskTable(duskm.MorphStep) = null,
    pitch: ?RawDuskTable(duskm.PitchStep) = null,
    /// v7 (XIV.c) — the step type is DUSK's own `FilterStep` (DUST's
    /// minus route), plain ints and bools with runtime defaults.
    filter: ?RawDuskTable(duskm.FilterStep) = null,
};

/// One table's clock and its steps. The step types are DUST's own — they
/// are plain structs of ints, bools and enums, they carry the runtime
/// defaults, and ZON writes an unmoved one as `.{}`, so the file says
/// what the table says and nothing more. (Fixed-size arrays serialize as
/// containers, so the `[]const u8`-is-a-string gotcha does not reach
/// `phase`; only SLICES of u8 are strings to ZON.)
fn RawTable(comptime Step: type) type {
    return struct {
        len: u8 = 0,
        loop_start: u8 = 0,
        loop_end: u8 = 0,
        dir: dustm.ScanDir = .fwd,
        rate_mode: dustm.RateMode = .hz,
        rate: f32 = 50.0,
        phase: [3]u8 = @splat(0),
        steps: []const Step = &.{},
    };
}

const RawTables = struct {
    wave: ?RawTable(dustm.WaveStep) = null,
    pitch: ?RawTable(dustm.PitchStep) = null,
    pulse: ?RawTable(dustm.PulseStep) = null,
    filter: ?RawTable(dustm.FilterStep) = null,
};

const RawFilterBase = struct {
    cutoff: u16 = 1024,
    res: u8 = 0,
    route: u8 = 0,
    lp: bool = false,
    bp: bool = false,
    hp: bool = false,
};

/// XIII.c — THE MODULATION, sparse and 1-based like every other index
/// this file writes (`.sids[]`, `.syn[]`): only an LFO, envelope or
/// route a hand has MOVED appears, because absence carries the default
/// exactly. Every field defaults to the runtime's own, so a file holds
/// what was dialed and nothing else.
const RawLfo = struct {
    /// 1-based, LFO A..D on screen
    idx: u8,
    shape: dustm.LfoShape = .off,
    rate_mode: dustm.RateMode = .hz,
    rate: f32 = 5.0,
    phase: u8 = 0,
    retrig: dustm.LfoRetrig = .on_note,
    quantize: u8 = 0,
    fade_ms: u16 = 0,
    depth: i8 = 100,
};

const RawModEnv = struct {
    /// 1-based, ENV A..B on screen
    idx: u8,
    delay_ms: u16 = 0,
    attack_ms: u16 = 0,
    hold_ms: u16 = 0,
    decay_ms: u16 = 0,
    /// percent
    sustain: u8 = 100,
    release_ms: u16 = 0,
    curve: dustm.Curve = .lin,
    loop: bool = false,
};

const RawRoute = struct {
    /// 1-based, the matrix's own row number
    idx: u8,
    src: dustm.ModSource = .lfo_a,
    dst: dustm.ModDest = .none,
    /// in the DESTINATION's own units (cents, cutoff units, % ...)
    amount: i16 = 0,
    curve: dustm.RouteCurve = .lin,
};

const RawMod = struct {
    lfos: []const RawLfo = &.{},
    envs: []const RawModEnv = &.{},
    routes: []const RawRoute = &.{},
};

/// XIII.e — ONE BINDING, as the file spells it: the sixteen `SFx` macro
/// slots and the one VELOCITY carries, in the same shape because they
/// are the same thing with different inputs. Sparse and 1-based like
/// everything else here; the velocity binding writes its own field and
/// leaves `idx` alone.
const RawBind = struct {
    /// 1-based, M01..M16 on the MACRO face.
    idx: u8 = 0,
    /// null = unnamed (an empty label writes nothing — the slice-default
    /// lesson: a zero-length slice field always serializes)
    label: ?[]const u8 = null,
    dest: dustm.ModDest = .none,
    /// where the input's 0 and its top land, in `dest`'s own units
    min: i16 = 0,
    max: i16 = 0,
    curve: dustm.BindCurve = .lin,
};

const RawPatch = struct {
    /// 1-based D01..D20 — the file speaks the screen's numbers.
    idx: u8,
    /// The TYPE + VERSION dispatch key, first (§4.2).
    engine: u8 = dustm.ENGINE_DUST_V1,
    name: []const u8 = "",
    /// XV (s109) — A VESTIGE, READ AND IGNORED. Patches carried a chip
    /// model until m64 ruled they never should have: hardware is the
    /// SLOT's (`RawDustSlot.model`), sound is the patch's. The field
    /// stays declared so an older `.zon` keeps parsing where it stands;
    /// nothing reads it into the bank and nothing ever writes it again.
    model: ?[]const u8 = null,
    control_hz: u16 = 1000,
    volume: u8 = 15,
    /// XIII.e+ — the patch's own output level, 0..64 (64 = unity, and
    /// exactly what an untouched patch says, so it is never written).
    amp: u8 = 64,
    /// XIII.e++ — who shapes the note: `chip` (the SID's own ADSR, the
    /// default — absent carries every pre-§8j file exactly) or a mod
    /// envelope that OWNS the level; and how a retrigger treats it
    /// (`keep` = attack from where it stands, `zero` = from silence).
    /// Enums serialize BY NAME, so both are additive.
    amp_src: dustm.AmpSrc = .chip,
    amp_trig: dustm.AmpTrig = .keep,
    /// Per voice, all three: waveform base, pulse width, the AD/SR
    /// register pair packed AD<<8|SR, enable, detune in cents.
    wave_base: [3]u8 = @splat(0x20),
    pw: [3]u16 = @splat(2048),
    adsr: [3]u16 = @splat(0x08C8),
    enable: [3]bool = @splat(true),
    detune: [3]i8 = .{ 0, -9, 9 },
    filter: RawFilterBase = .{},
    /// XIII.d — THE TOPOLOGIES. Every one of them defaulted, so absence
    /// carries the shape XIII.c shipped exactly: unison, the wave table
    /// owning the gate, no restart, no strum, no grain.
    voice_mode: dustm.VoiceMode = .unison,
    gate_source: dustm.GateSource = .wave_table,
    hard_restart: dustm.HardRestart = .off,
    hr_ms: u16 = 8,
    /// semitones from the played note, per voice (chord mode)
    chord: [3]i8 = @splat(0),
    strum_ms: u16 = 0,
    grain_hz: f32 = 96.0,
    grain_adsr: u16 = 0,
    /// XIII.d+ — the stagger, % of the grain period. 0 = all three
    /// windows on the same edge, which is what XIII.d shipped.
    grain_spread: u8 = 0,
    tables: ?RawTables = null,
    /// XIII.c: absent = BORN STILL (four LFOs off, two constant
    /// envelopes, eight routes addressing nothing).
    mod: ?RawMod = null,
    /// XIII.e — THE DIALECT. `vel` ABSENT is the binding a fresh patch
    /// carries (master volume, −15..0, inert at full velocity), so a
    /// file that never touched it says nothing and reads back the same;
    /// `macros` is sparse, and an unbound slot is not written at all
    /// (null, not an empty list — a zero-length slice field always
    /// serializes, the XIV.f discovery; optional is the omission).
    vel: ?RawBind = null,
    macros: ?[]const RawBind = null,
    /// XXX (s173) — DUST'S FM, the section as the patch holds it (fixed
    /// size, enums by name). ABSENT = born off, which is every v1 patch;
    /// a patch with it ON is written `engine = 2`.
    fm: ?dustm.FmPatch = null,
};

/// One fader / one EQ, as the file spells them. `on` is the BYPASS
/// switch (a dialed-but-bypassed stage keeps its values across a save —
/// that is what makes A/B survive the session).
const RawFader = struct { on: bool = false, db: f32 = 0 };
const RawEq = struct {
    on: bool = false,
    lo: f32 = 0,
    mid: f32 = 0,
    hi: f32 = 0,
};
const RawStrip = struct { fader: RawFader = .{}, eq: RawEq = .{} };

/// The master dynamics (I.3e), the file's spelling. Defaults mirror
/// `dsp.Comp`/`dsp.Lim` so an absent field reads as the virgin knob.
const RawComp = struct {
    on: bool = false,
    thr: f32 = -18.0,
    ratio: f32 = 2.0,
    atk: f32 = 10.0,
    rel: f32 = 200.0,
    mk: f32 = 0.0,
};
const RawLim = struct { on: bool = false, ceil: f32 = -0.3 };

const RawMixer = struct {
    it_sum: RawStrip = .{},
    master: RawStrip = .{},
    /// the MASTER chain's dynamics (comp then limiter, after the fader)
    comp: ?RawComp = null,
    lim: ?RawLim = null,
    /// sparse, 1-based chip index — only dialed chips appear
    sids: []const struct {
        chip: u8,
        fader: RawFader = .{},
        eq: RawEq = .{},
    } = &.{},
    /// DUST's four strips (XIII.b+), the same shape one slot over —
    /// sparse, 1-based, only dialed slots appear. The PAN lives HERE
    /// and not in `.dust`: a chip's pan is a rig fact only because it
    /// predates the console, and DUST's is a mix fact from birth.
    syn: []const struct {
        slot: u8,
        fader: RawFader = .{},
        eq: RawEq = .{},
        pan: i8 = 0,
    } = &.{},
    /// DUSK's eight (XIV.b+, v6) — the pot is a BALANCE over the
    /// slot's own stereo, so the field says so (§8's strip-chain law).
    dusk: []const struct {
        slot: u8,
        fader: RawFader = .{},
        eq: RawEq = .{},
        bal: i8 = 0,
    } = &.{},
    /// sparse, 1-based channel — only dialed channels appear
    chan_eq: []const struct {
        ch: u8,
        on: bool = false,
        lo: f32 = 0,
        mid: f32 = 0,
        hi: f32 = 0,
    } = &.{},
    /// the per-voice SID mutes, 1-based chip:voice pairs — a ROOM fact
    /// (the .it's bit 7 on SID-bound channels is the pan-disable
    /// interchange convention and cannot double as a user mute)
    sid_mute: []const struct { chip: u8, voice: u8 } = &.{},
    /// THE SENDS (M32), sparse and 1-based — only a strip that feeds
    /// something appears, and each entry names the units by their own
    /// short names rather than by A/B/C/D, so a hand-read `.zon` says
    /// what it does.
    chan_send: []const RawSend = &.{},
    chip_send: []const RawSend = &.{},
    syn_send: []const RawSend = &.{},
    dusk_send: []const RawSend = &.{},
    sum_send: ?RawSendAmt = null,
    /// ... and the four units the buses feed.
    fx: ?RawFx = null,
};

/// One strip's four send amounts (0..100).
const RawSendAmt = struct {
    dly: u8 = 0,
    rev: u8 = 0,
    cho: u8 = 0,
    drv: u8 = 0,
};
/// ... with the strip it belongs to (1-based channel or chip).
const RawSend = struct {
    idx: u8,
    dly: u8 = 0,
    rev: u8 = 0,
    cho: u8 = 0,
    drv: u8 = 0,
};

/// The four units, the file's spelling. Every default mirrors the
/// runtime knob, so an absent field reads as the virgin one.
/// A RETURN STRIP's EQ (XI.2) — the console's three bands, spelled the
/// way every other EQ in the file is. Absent = the virgin one.
const RawRetEq = struct {
    on: bool = false,
    lo: f32 = 0,
    mid: f32 = 0,
    hi: f32 = 0,
};
const RawDelay = struct {
    on: bool = false,
    sync: bool = true,
    rows2: u8 = 6,
    ms: u16 = 375,
    fdbk: u8 = 40,
    tone: i8 = 0,
    mode: ?[]const u8 = null,
    width: u8 = 100,
    to_rev: u8 = 0,
    duck: u8 = 0,
    ret: f32 = 0,
    ret_eq: ?RawRetEq = null,
};
const RawReverb = struct {
    on: bool = false,
    space: ?[]const u8 = null,
    decay: u8 = 60,
    damp: u8 = 40,
    pre: u8 = 20,
    width: u8 = 100,
    locut: u8 = 20,
    duck: u8 = 0,
    ret: f32 = 0,
    ret_eq: ?RawRetEq = null,
};
const RawChorus = struct {
    on: bool = false,
    rate: u8 = 30,
    depth: u8 = 40,
    voices: u8 = 3,
    spread: u8 = 100,
    fdbk: i8 = 0,
    tone: i8 = 0,
    duck: u8 = 0,
    ret: f32 = 0,
    ret_eq: ?RawRetEq = null,
};
const RawDrive = struct {
    on: bool = false,
    shape: ?[]const u8 = null,
    drive: u8 = 30,
    tone: i8 = 0,
    bits: u8 = 8,
    rate_div: u8 = 1,
    duck: u8 = 0,
    ret: f32 = 0,
    ret_eq: ?RawRetEq = null,
};
const RawFx = struct {
    delay: ?RawDelay = null,
    reverb: ?RawReverb = null,
    chorus: ?RawChorus = null,
    drive: ?RawDrive = null,
};

/// THE BOUNCE's resting knobs (M18, I.4d): what the export popup
/// remembers across saves — the fiftieth bounce remembers the
/// forty-ninth. Allocation-free so the Session owns a plain copy;
/// virgin writes nothing. NO undo scope (the chan_hop precedent:
/// saved for comfort, not an edit you travel through in ^U).
pub const ExportCfg = struct {
    /// 0 = AUTO (the length field's own spelling)
    seconds: u32 = 0,
    fade: u32 = 0,
    /// the honesty switch parked on BARE SONG
    bare: bool = false,
    float32: bool = false,
    /// 0 MIX · 1 STEMS · 2 MIX+STEMS
    write: u8 = 0,
    /// ticked strips, 1-based console order; empty = derive the
    /// default (everything unmuted and non-empty) at popup open
    stems: [60]u8 = @splat(0),
    stems_len: u8 = 0,

    pub fn virgin(c: *const ExportCfg) bool {
        return c.seconds == 0 and c.fade == 0 and !c.bare and
            !c.float32 and c.write == 0 and c.stems_len == 0;
    }
};

/// The file's spelling of the bounce knobs (all optional — an absent
/// field reads as the virgin knob, the mixer block's convention).
const RawExport = struct {
    seconds: u32 = 0,
    fade: u32 = 0,
    bare: bool = false,
    float32: bool = false,
    write: u8 = 0,
    stems: []const u8 = &.{},
};

/// Clamp a room dB into its knob's range (the loader-sanitizes house
/// rule): faders -60..+12, EQ bands ±12. NaN lands on 0.
fn clampDb(db: f32, lo: f32, hi: f32) f32 {
    // NaN lands on 0 CLAMPED — for the dB knobs that is plain 0, for
    // the dynamics' ratio/ms knobs it is the low rail, never garbage
    if (std.math.isNan(db)) return std.math.clamp(0, lo, hi);
    return std.math.clamp(db, lo, hi);
}

fn faderOf(r: RawFader) dsp.Fader {
    return .{ .on = r.on, .db = clampDb(r.db, -60.0, 12.0) };
}

fn eqOf(on: bool, lo: f32, mid: f32, hi: f32) dsp.Eq {
    return .{
        .on = on,
        .lo_db = clampDb(lo, -12.0, 12.0),
        .mid_db = clampDb(mid, -12.0, 12.0),
        .hi_db = clampDb(hi, -12.0, 12.0),
    };
}

/// Resolve the file's mixer block into the runtime Room + the mute set.
fn buildRoom(raw: *const Raw, room: *dsp.Room, sid_mute: *u16) void {
    const mx = raw.mixer orelse return;
    room.it_sum = .{
        .fader = faderOf(mx.it_sum.fader),
        .eq = eqOf(mx.it_sum.eq.on, mx.it_sum.eq.lo, mx.it_sum.eq.mid, mx.it_sum.eq.hi),
    };
    room.master = .{
        .fader = faderOf(mx.master.fader),
        .eq = eqOf(mx.master.eq.on, mx.master.eq.lo, mx.master.eq.mid, mx.master.eq.hi),
    };
    if (mx.comp) |c| room.comp = .{
        .on = c.on,
        .thr_db = clampDb(c.thr, dsp.COMP_THR_MIN, 0),
        .ratio = clampDb(c.ratio, dsp.COMP_RATIO_MIN, dsp.COMP_RATIO_MAX),
        .atk_ms = clampDb(c.atk, dsp.COMP_ATK_MIN, dsp.COMP_ATK_MAX),
        .rel_ms = clampDb(c.rel, dsp.COMP_REL_MIN, dsp.COMP_REL_MAX),
        .mk_db = clampDb(c.mk, 0, dsp.COMP_MK_MAX),
    };
    if (mx.lim) |l| room.lim = .{
        .on = l.on,
        .ceil_db = clampDb(l.ceil, dsp.LIM_CEIL_MIN, 0),
    };
    for (mx.sids) |s| {
        if (s.chip < 1 or s.chip > sidrig.MAX_SIDS) continue;
        room.chips[s.chip - 1] = .{
            .fader = faderOf(s.fader),
            .eq = eqOf(s.eq.on, s.eq.lo, s.eq.mid, s.eq.hi),
        };
    }
    for (mx.syn) |s| {
        if (s.slot < 1 or s.slot > sidrig.MAX_DUST) continue;
        room.dust[s.slot - 1] = .{
            .fader = faderOf(s.fader),
            .eq = eqOf(s.eq.on, s.eq.lo, s.eq.mid, s.eq.hi),
        };
        room.dust_pan[s.slot - 1] = @intCast(std.math.clamp(
            @as(i16, s.pan),
            -100,
            100,
        ));
    }
    for (mx.dusk) |s| {
        if (s.slot < 1 or s.slot > sidrig.MAX_DUSK) continue;
        room.dusk[s.slot - 1] = .{
            .fader = faderOf(s.fader),
            .eq = eqOf(s.eq.on, s.eq.lo, s.eq.mid, s.eq.hi),
        };
        room.dusk_bal[s.slot - 1] = @intCast(std.math.clamp(
            @as(i16, s.bal),
            -100,
            100,
        ));
    }
    for (mx.chan_eq) |c| {
        if (c.ch < 1 or c.ch > sidrig.MAX_CHANNELS) continue;
        room.chan_eq[c.ch - 1] = eqOf(c.on, c.lo, c.mid, c.hi);
    }
    for (mx.sid_mute) |v| {
        if (v.chip < 1 or v.chip > sidrig.MAX_SIDS) continue;
        if (v.voice < 1 or v.voice > sidrig.VOICES) continue;
        sid_mute.* |= @as(u16, 1) <<
            @intCast((@as(usize, v.chip) - 1) * 3 + v.voice - 1);
    }
    // THE SENDS (M32) — clamped to the knob's own rail on the way in
    for (mx.chan_send) |e| {
        if (e.idx < 1 or e.idx > sidrig.MAX_CHANNELS) continue;
        room.chan_send[e.idx - 1] = sendAmts(e.dly, e.rev, e.cho, e.drv);
    }
    for (mx.chip_send) |e| {
        if (e.idx < 1 or e.idx > sidrig.MAX_SIDS) continue;
        room.chip_send[e.idx - 1] = sendAmts(e.dly, e.rev, e.cho, e.drv);
    }
    for (mx.syn_send) |e| {
        if (e.idx < 1 or e.idx > sidrig.MAX_DUST) continue;
        room.dust_send[e.idx - 1] = sendAmts(e.dly, e.rev, e.cho, e.drv);
    }
    for (mx.dusk_send) |e| {
        if (e.idx < 1 or e.idx > sidrig.MAX_DUSK) continue;
        room.dusk_send[e.idx - 1] = sendAmts(e.dly, e.rev, e.cho, e.drv);
    }
    if (mx.sum_send) |e| room.sum_send = sendAmts(e.dly, e.rev, e.cho, e.drv);
    if (mx.fx) |f| buildFx(&f, &room.fx);
}

fn sendAmts(dly: u8, rev: u8, cho: u8, drv: u8) [fx.N_UNITS]u8 {
    return .{
        @min(dly, fx.SEND_MAX),
        @min(rev, fx.SEND_MAX),
        @min(cho, fx.SEND_MAX),
        @min(drv, fx.SEND_MAX),
    };
}

/// A name the file spells that this build does not know falls back to
/// the DEFAULT rather than refusing the project (the loader-sanitizes
/// house rule — a `.zon` from a newer DUET still opens).
/// The name is OPTIONAL on the way in for a reason the crash taught:
/// `std.zon.parse.free` walks every field and frees what looks like a
/// slice, INCLUDING one the parser never allocated because the file
/// omitted it and the struct's default filled it in — so a non-empty
/// string default is an invalid free waiting for the first hand-edited
/// `.zon` (GOTCHAS § The .zon). Absent = the default, spelled here.
fn enumOf(comptime T: type, name: ?[]const u8, dflt: T) T {
    const n = name orelse return dflt;
    return std.meta.stringToEnum(T, n) orelse dflt;
}

fn retEqOf(raw: ?RawRetEq) dsp.Eq {
    const e = raw orelse return .{};
    return eqOf(e.on, e.lo, e.mid, e.hi);
}

fn buildFx(raw: *const RawFx, k: *fx.Knobs) void {
    if (raw.delay) |d| k.delay = .{
        .on = d.on,
        .sync = d.sync,
        .rows2 = std.math.clamp(d.rows2, 1, 32),
        .ms = std.math.clamp(d.ms, fx.MS_MIN, fx.MS_MAX),
        .fdbk = @min(d.fdbk, 95),
        .tone = std.math.clamp(d.tone, -50, 50),
        .mode = enumOf(fx.DelayMode, d.mode, .ping),
        .width = @min(d.width, 100),
        .to_rev = @min(d.to_rev, 100),
        .duck = @min(d.duck, 100),
        .ret_db = clampDb(d.ret, fx.RET_MIN_DB, fx.RET_MAX_DB),
        .ret_eq = retEqOf(d.ret_eq),
    };
    if (raw.reverb) |v| k.reverb = .{
        .on = v.on,
        .space = enumOf(fx.Space, v.space, .plate),
        .decay = @min(v.decay, 100),
        .damp = @min(v.damp, 100),
        .pre_ms = @min(v.pre, 200),
        .width = @min(v.width, 100),
        .locut = @min(v.locut, 100),
        .duck = @min(v.duck, 100),
        .ret_db = clampDb(v.ret, fx.RET_MIN_DB, fx.RET_MAX_DB),
        .ret_eq = retEqOf(v.ret_eq),
    };
    if (raw.chorus) |c| k.chorus = .{
        .on = c.on,
        .rate = @min(c.rate, 100),
        .depth = @min(c.depth, 100),
        .voices = std.math.clamp(c.voices, 2, 4),
        .spread = @min(c.spread, 100),
        .fdbk = std.math.clamp(c.fdbk, -95, 95),
        .tone = std.math.clamp(c.tone, -50, 50),
        .duck = @min(c.duck, 100),
        .ret_db = clampDb(c.ret, fx.RET_MIN_DB, fx.RET_MAX_DB),
        .ret_eq = retEqOf(c.ret_eq),
    };
    if (raw.drive) |d| k.drive = .{
        .on = d.on,
        .shape = enumOf(fx.Shape, d.shape, .soft),
        .drive = @min(d.drive, 100),
        .tone = std.math.clamp(d.tone, -50, 50),
        .bits = std.math.clamp(d.bits, 1, 16),
        .rate_div = std.math.clamp(d.rate_div, 1, 64),
        .duck = @min(d.duck, 100),
        .ret_db = clampDb(d.ret, fx.RET_MIN_DB, fx.RET_MAX_DB),
        .ret_eq = retEqOf(d.ret_eq),
    };
}

pub const Error = error{
    ProjectParse,
    ProjectBothSwmAndSwi,
    ProjectChannelsWithoutSwi,
    ProjectBadChannels,
    ProjectBadModel,
    /// `.sid_quality` spelled as something reSID has no method for.
    ProjectBadQuality,
    /// `.sid_timing` that is neither "exact" nor "tight".
    ProjectBadTiming,
    /// XVII — a `.swi_bank` slot whose `.data` is not hex, or is hex
    /// that is not a `.swi`. The bank is the instruments themselves now,
    /// so this refuses instead of emptying the slot (`buildSwiBank`).
    ProjectBadSwiBank,
    /// XVII.A4 — a v10-or-older project whose `.swi` LINKS instruments
    /// rather than holding them. Refused rather than absorbed, and
    /// refused rather than ignored: ignoring it would open the project
    /// silently missing every SID instrument it names.
    ProjectLegacySwiPaths,
    ProjectNothingReferenced,
    ProjectVersionTooNew,
    OutOfMemory,
};

/// ONE S## SLOT, resolved — what the session's pool is built from.
/// A hole arrives as `swinst.blankInstrument()` with an empty label,
/// which is exactly the resting state of a pool slot, so the container
/// and the runtime agree without a second emptiness concept.
pub const SwiSlot = struct {
    inst: swinst.SwInstrument,
    /// the origin LABEL: a basename, never a path (see RawSwiSlot)
    from: []const u8 = "",
};

pub const Project = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    author: []const u8,
    comment: []const u8,
    /// The song files the container names, EXACTLY as it spells them
    /// ("song.it", "../x.swm"): relative to the `.zon`'s own directory
    /// by convention, and it is the HOST that joins them — a library
    /// has no filesystem to resolve against (XXI.b; before it the
    /// reader resolved these and kept `raw_*` twins for the round trip,
    /// the "../song.it" gotcha). A save writes them back as they came.
    it: ?[]const u8,
    swm: ?[]const u8,
    /// XVII — THE SW INSTRUMENT BANK, by value. Either EMPTY (this
    /// project has no SW instruments, which is most of them) or exactly
    /// `SWI_SLOTS` long: the address space, holes included, in the
    /// arena. Nothing here is a path and nothing here is resolved.
    swi_bank: []const SwiSlot,
    sid_channels: []const u8, // validated, 1-based — chip 0, v1 shape
    sid_model: ?[]const u8,
    /// The `.version` the FILE carried — what --resave reports migrating
    /// from. Everything else here is already version-agnostic.
    version_in: u32,
    /// THE RIG: the resolved chip inventory (channels here are 0-based,
    /// as everything below the file format is). A v1 project arrives
    /// here as a single chip, so nothing downstream has to know which
    /// version it was read from.
    rig: sidrig.Rig,
    /// Did the FILE spell `.it_channels` out? When it did not, the rig
    /// above carries an inference — and the caller, who has the module
    /// the inference was about, measures the song instead (IX.1). Same
    /// rule as an `.it` open: *if the file says, obey; if not, measure.*
    it_channels_declared: bool,
    /// The pattern editor's channel hop (Ctrl+Left/Right), clamped to
    /// 1..MAX_HOP. Never 0 — a stride of zero is a key that does nothing.
    chan_hop: u8,
    /// THE PATTERN HOP: how far Ctrl+'+' / Ctrl+'-' walk the pattern
    /// list. Saved for the same reason the CH-HOP is — the stride that
    /// suits a song is a fact about that song's shape, not a glance.
    pat_hop: u8,
    /// THE ROOM (M17): the mixer's saved knobs. A file without a
    /// `.mixer` block arrives virgin — the pre-mixer code paths.
    room: dsp.Room,
    /// Per-voice SID mutes (bit chip*3+voice) — the room's saved mute
    /// set; see RawMixer.sid_mute for why it is not the .it's bit 7.
    sid_mute: u16,
    /// THE BOUNCE's resting knobs (M18). Absent block = all-virgin.
    bounce: ExportCfg,
    /// THE SESSION CHORD TABLE (s37): packed bytes, load-clamped to
    /// the 255-byte format rail. Absent = empty.
    chords: [255]u8,
    chords_len: usize,
    /// XIII.b — DUST'S PATCH BANK, all 32 slots, in the arena (a bank
    /// by value would put ~48 KB inside every Project). EMPTY when the
    /// file carried no `.patches` at all, which is the same session as
    /// one full of default patches — absence IS the default (§the slot
    /// law) — so the caller can skip the copy entirely.
    dust_bank: []const dustm.Patch,
    /// XIV — DUSK's K## BANK, the same contract one bank over.
    dusk_bank: []const duskm.Patch,
    /// XXI.d — THE MARKERS (v12), in the arena, 0-based like everything
    /// below the file format; empty when the file carried none.
    markers: []const events.Marker,

    pub fn deinit(self: *Project) void {
        self.arena.deinit();
    }
};

// ------------------------------------------------- the refusal, in words
//
// XIII.f — THE ENGINE-VERSION DISCIPLINE's reader half. A refusal must
// SPEAK: the CLI prints the full diagnostic to stderr, but a running
// session OWNS the terminal, so the status line is the only road the
// reason has onto the screen. `parse` leaves its failure here in words
// short enough for that line, plus the parser's own full report for a
// host that has a stderr. XXI.b: this used to be a process global
// (`test_diag.note()`); a library has no globals, so the caller hands one in
// — or passes null and takes the error code alone.

pub const Diag = struct {
    note_buf: [96]u8 = undefined,
    note_len: usize = 0,
    /// the ZON parser's whole report ("line:col: expected ..."), when
    /// the refusal was the grammar's; "" otherwise
    full_buf: [512]u8 = undefined,
    full_len: usize = 0,

    /// Why the last `parse` refused — "" when it did not (or died
    /// before it had a reason). The status line's sentence.
    pub fn note(self: *const Diag) []const u8 {
        return self.note_buf[0..self.note_len];
    }

    /// The parser's full diagnostic, for a stderr.
    pub fn full(self: *const Diag) []const u8 {
        return self.full_buf[0..self.full_len];
    }

    pub fn clear(self: *Diag) void {
        self.note_len = 0;
        self.full_len = 0;
    }

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.note_buf);
        w.print(fmt, args) catch {}; // truncated is still the reason
        self.note_len = w.buffered().len;
    }

    /// The parse diagnostic, whole — and its FIRST LINE as the note,
    /// which is the one that names an unknown enum literal, the trap
    /// GOTCHAS records: a future ModSource/ModDest name is a hard parse
    /// error to this build, and the name IS the story ("expected enum
    /// literal" + where).
    fn setParse(self: *Diag, d: *const std.zon.parse.Diagnostics) void {
        var w: std.Io.Writer = .fixed(&self.full_buf);
        w.print("{f}", .{d.*}) catch {};
        self.full_len = w.buffered().len;
        var line = self.full();
        if (std.mem.indexOfScalar(u8, line, '\n')) |nl| line = line[0..nl];
        const n = @min(line.len, self.note_buf.len);
        @memcpy(self.note_buf[0..n], line[0..n]);
        self.note_len = n;
    }
};

fn noteSet(diag: ?*Diag, comptime fmt: []const u8, args: anytype) void {
    if (diag) |d| d.set(fmt, args);
}

/// The `.version = N` integer, found TEXTUALLY — only to order the
/// too-new refusal ahead of the grammar. An unknown enum literal is a
/// hard parse error (GOTCHAS), so a file written by a newer DUET would
/// otherwise die as a syntax accident before the version check could
/// say the true reason. Null = the file spells no version (Raw's
/// default applies, and the parser decides everything).
fn preScanVersion(src: []const u8) ?u32 {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, src, i, ".version")) |at| {
        i = at + 1;
        var j = at + ".version".len;
        while (j < src.len and (src[j] == ' ' or src[j] == '\t')) j += 1;
        if (j >= src.len or src[j] != '=') continue;
        j += 1;
        while (j < src.len and (src[j] == ' ' or src[j] == '\t')) j += 1;
        const s = j;
        while (j < src.len and src[j] >= '0' and src[j] <= '9') j += 1;
        if (j == s) continue;
        return std.fmt.parseInt(u32, src[s..j], 10) catch null;
    }
    return null;
}

/// Parse + validate a project file's BYTES. All returned strings live
/// in the project's arena. XXI.b: the one read this used to do is the
/// caller's (a library reads bytes, the tracker reads files); `diag`
/// takes the refusal's words, or is null.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, diag: ?*Diag) Error!Project {
    if (diag) |d| d.clear();
    // the ZON parser wants a sentinel; the caller's bytes need not carry one
    const src = gpa.dupeZ(u8, bytes) catch return error.OutOfMemory;
    defer gpa.free(src);

    // the version gate BEFORE the grammar (XIII.f): a too-new file
    // refuses AS a too-new file, whatever vocabulary it carries
    if (preScanVersion(src)) |v| {
        if (v > VERSION) {
            noteSet(diag, "written by a newer DUET (file v{d}, this build reads v{d})", .{ v, VERSION });
            return error.ProjectVersionTooNew;
        }
    }

    var pdiag: std.zon.parse.Diagnostics = .{};
    defer pdiag.deinit(gpa);
    // THE PARSER UNROLLS EVERY FIELD OF EVERY STRUCT IT MEETS at
    // comptime, so the default 1000-branch quota is spent by the shape
    // of `Raw` itself: XIII.d's eight new patch fields were the ones
    // that crossed it, and the error names std's own parse.zig rather
    // than anything here (internal_docs/GOTCHAS.md § The .zon). The writer has
    // carried the same line since M18.
    @setEvalBranchQuota(20000);
    const raw = std.zon.parse.fromSlice(Raw, gpa, src, &pdiag, .{
        .ignore_unknown_fields = true, // forward compat: newer fields load
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            if (diag) |d| d.setParse(&pdiag);
            return error.ProjectParse;
        },
    };
    defer std.zon.parse.free(gpa, raw);

    // ---- validation --------------------------------------------------
    if (raw.version > VERSION) {
        // the pre-scan's belt has a suspender: a spelling the scan
        // missed still refuses with the same words
        noteSet(diag, "written by a newer DUET (file v{d}, this build reads v{d})", .{ raw.version, VERSION });
        return error.ProjectVersionTooNew;
    }
    // XVII.A4 — THE LEGACY PATH FORM, ANSWERED. Before the grammar's
    // own complaints, because "your instruments are not in this file"
    // is the reason, and any other message would send someone hunting
    // for a typo. It keys on the list being NON-EMPTY, never on the
    // version: plenty of old projects wrote `.swi = .{}`, which links
    // to nothing and must keep loading untouched.
    if (raw.swi.len > 0) {
        // ... and the sentence names the road back, because after this
        // commit there is no converter left: open the `.it` and load
        // the instruments into the S## slots the old file listed, in
        // its order, then save once.
        noteSet(diag, "pre-v11: links {d} .swi file(s) instead of holding them - open the .it and load them into S##", .{raw.swi.len});
        return error.ProjectLegacySwiPaths;
    }
    // the SID side stays EITHER/OR
    const has_bank = raw.swi_bank.len > 0;
    if (raw.swm != null and has_bank) return error.ProjectBothSwmAndSwi;
    if (raw.it == null and raw.swm == null and !has_bank)
        return error.ProjectNothingReferenced;
    // channels need somewhere for SID notes to live: an swi bank, or an
    // IT song with RESERVED columns (the duet template — instruments
    // arrive later). Channels next to an .swm stay invalid (either/or).
    if (raw.sid_channels.len > 0 and (raw.swm != null or
        (!has_bank and raw.it == null)))
        return error.ProjectChannelsWithoutSwi;
    // v11's bank is THE ADDRESS SPACE: a file may spell fewer slots than
    // 36 (a hand-edited one, or a future DUET with a smaller pool would
    // be its own version), but never more than the pool can hold
    if (raw.swi_bank.len > SWI_SLOTS) return error.ProjectBadSwiBank;
    if (raw.sid_channels.len > 3) return error.ProjectBadChannels;
    for (raw.sid_channels, 0..) |ch, i| {
        if (ch < 1 or ch > 64) return error.ProjectBadChannels;
        for (raw.sid_channels[0..i]) |prev| {
            if (prev == ch) return error.ProjectBadChannels;
        }
    }
    if (raw.sid_model) |m| {
        if (sidrig.Model.parse(m) == null) return error.ProjectBadModel;
    }
    if (raw.sids.len > sidrig.MAX_SIDS) return error.ProjectBadChannels;
    for (raw.sids) |ch| {
        if (ch.model) |m| {
            if (sidrig.Model.parse(m) == null) return error.ProjectBadModel;
        }
        if (ch.channels.len > sidrig.VOICES) return error.ProjectBadChannels;
        for (ch.channels) |n| {
            if (n < 1 or n > 64) return error.ProjectBadChannels;
        }
    }
    if (raw.it_channels) |n| {
        if (n == 0 or n > 64) return error.ProjectBadChannels;
    }
    if (raw.sid_quality) |q| {
        if (sidrig.Quality.parse(q) == null) return error.ProjectBadQuality;
    }
    if (raw.sid_timing) |w| {
        if (sidrig.Timing.parse(w) == null) return error.ProjectBadTiming;
    }
    if (raw.dust) |d| {
        if (d.slots.len > sidrig.MAX_DUST) return error.ProjectBadChannels;
        for (d.slots) |sl| {
            if (sl.slot < 1 or sl.slot > sidrig.MAX_DUST)
                return error.ProjectBadChannels;
        }
    }
    if (raw.dusk) |d| {
        if (d.slots.len > sidrig.MAX_DUSK) return error.ProjectBadChannels;
        for (d.slots) |sl| {
            if (sl.slot < 1 or sl.slot > sidrig.MAX_DUSK)
                return error.ProjectBadChannels;
        }
    }

    // ---- resolve into the arena -------------------------------------
    // THE ARENA IS THE PROJECT'S FROM THE FIRST BYTE (s128b). It used
    // to be a local, copied INTO the struct literal ahead of the dupes
    // that followed it — and an ArenaAllocator's `allocator()` points
    // at the struct it was taken from, so every allocation landed on
    // the local's list and `deinit` walked the copy's empty one: every
    // project ever read leaked whole (both synth banks live in here),
    // in the app and in every test, unseen because the test gate is
    // ReleaseFast and `std.testing.allocator` only counts in Debug.
    // Allocate THROUGH the field; the value returned carries the list.
    var p = Project{
        .arena = std.heap.ArenaAllocator.init(gpa),
        .name = "",
        .author = "",
        .comment = "",
        .it = null,
        .swm = null,
        .swi_bank = &.{},
        .sid_channels = &.{},
        .sid_model = null,
        .version_in = raw.version,
        .rig = buildRig(&raw),
        .it_channels_declared = raw.it_channels != null,
        .chan_hop = clampHop(raw.chan_hop orelse DEFAULT_CHAN_HOP),
        .pat_hop = clampHop(raw.pat_hop orelse 4),
        .room = .{},
        .sid_mute = 0,
        .bounce = .{},
        .chords = @splat(0),
        .chords_len = 0,
        .dust_bank = &.{},
        .dusk_bank = &.{},
        .markers = &.{},
    };
    errdefer p.arena.deinit();
    const a = p.arena.allocator();
    p.name = try a.dupe(u8, raw.name);
    p.author = try a.dupe(u8, raw.author);
    p.comment = try a.dupe(u8, raw.comment);
    p.sid_channels = try a.dupe(u8, raw.sid_channels);
    p.dust_bank = try buildDustBank(&raw, a);
    p.dusk_bank = try buildDuskBank(&raw, a);
    p.markers = try buildMarkers(&raw, a);
    buildRoom(&raw, &p.room, &p.sid_mute);
    // the session chord table (s37): bytes load-clamped to the rail
    for (raw.chords) |cb| {
        if (cb > 255) continue;
        if (p.chords_len >= p.chords.len) break;
        p.chords[p.chords_len] = @intCast(cb);
        p.chords_len += 1;
    }
    if (raw.bounce) |b| {
        // load-clamp onto the knob rails (the clampDb house rule)
        p.bounce.seconds = @min(b.seconds, 99 * 60 + 59);
        p.bounce.fade = @min(b.fade, 30);
        p.bounce.bare = b.bare;
        p.bounce.float32 = b.float32;
        p.bounce.write = @min(b.write, 2);
        for (b.stems) |sp| {
            if (sp == 0 or sp > 56) continue;
            if (p.bounce.stems_len >= p.bounce.stems.len) break;
            p.bounce.stems[p.bounce.stems_len] = sp;
            p.bounce.stems_len += 1;
        }
    }
    if (raw.it) |f| p.it = try a.dupe(u8, f);
    if (raw.swm) |f| p.swm = try a.dupe(u8, f);
    if (raw.sid_model) |m| p.sid_model = try a.dupe(u8, m);
    if (raw.swi_bank.len > 0) p.swi_bank = try buildSwiBank(&raw, a, diag);
    return p;
}

/// Hex, lowercase, no separators — `.data`'s alphabet. Rejects an odd
/// length and anything outside `[0-9a-fA-F]`; the body itself is judged
/// by `parseSwiFile`, one floor down.
fn hexDecode(a: std.mem.Allocator, hex: []const u8) !?[]u8 {
    if (hex.len == 0 or hex.len % 2 != 0) return null;
    const out = try a.alloc(u8, hex.len / 2);
    for (out, 0..) |*b, i| {
        const hi = std.fmt.charToDigit(hex[i * 2], 16) catch return null;
        const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch return null;
        b.* = hi << 4 | lo;
    }
    return out;
}

/// XVII.A1 — THE BANK, from the file. Always `SWI_SLOTS` long whatever
/// the file spelled (a short list leaves the slots above it empty; the
/// address space does not move with the document).
///
/// A BODY THAT WILL NOT READ IS A REFUSAL, not a silent hole. The old
/// path form could afford "slot left empty" because the `.swi` was
/// still sitting on disk untouched — here the body IS the instrument,
/// and emptying the slot would hand the next save a file with the sound
/// quietly gone. So the load stops and says which slot.
fn buildSwiBank(raw: *const Raw, a: std.mem.Allocator, diag: ?*Diag) Error![]const SwiSlot {
    const bank = try a.alloc(SwiSlot, SWI_SLOTS);
    for (bank) |*s| s.* = .{ .inst = swinst.blankInstrument() };
    for (raw.swi_bank, 0..) |slot, i| {
        if (slot.data.len == 0) continue; // a DECLARED hole
        const body = (hexDecode(a, slot.data) catch return error.OutOfMemory) orelse {
            noteSet(diag, "S{X:0>2}: .data is not hex ({d} chars)", .{ i + 1, slot.data.len });
            return error.ProjectBadSwiBank;
        };
        bank[i] = .{
            .inst = swinst.parseSwiFile(body) catch |err| {
                noteSet(diag, "S{X:0>2}: .data is not a .swi ({s})", .{ i + 1, @errorName(err) });
                return error.ProjectBadSwiBank;
            },
            .from = try a.dupe(u8, std.fs.path.basename(slot.from)),
        };
    }
    return bank;
}

/// Resolve the file's SID side into a Rig, whichever version wrote it.
/// v2 reads `sids` + `it_channels`; v1 (and every project saved before
/// session 17) migrates its `sid_channels` + `sid_model` pair into chip
/// 0, keeping its free-form binding exactly where it pointed. The IT
/// column count of a v1 file is inferred the same way main.zig infers
/// it for `--sid-channels`: the PCM columns are the ones BELOW the
/// lowest bound SID channel.
fn buildRig(raw: *const Raw) sidrig.Rig {
    var r = sidrig.Rig.init();
    var limit: usize = if (raw.it_channels) |n| n else 64;
    // THE SAMPLING KNOB rides the rig because it IS rig inventory: what
    // the chips sound like. Absent, or unparseable in a hand-edited
    // file, leaves the default the loader already validated (s64).
    if (raw.sid_quality) |q| r.quality = sidrig.Quality.parse(q) orelse r.quality;
    if (raw.sid_timing) |w| r.timing = sidrig.Timing.parse(w) orelse r.timing;

    if (raw.sids.len > 0) {
        for (raw.sids, 0..) |c, i| {
            if (c.channels.len > 0) {
                var cs: [sidrig.VOICES]u8 = @splat(sidrig.UNBOUND);
                for (c.channels, 0..) |n, v| cs[v] = n - 1; // 1-based on disk
                r.chips[i].chans = cs;
            }
            r.chips[i].pan = c.pan;
            if (c.model) |m| r.chips[i].model = sidrig.Model.parse(m);
        }
    } else if (raw.sid_channels.len > 0) {
        var cs: [sidrig.VOICES]u8 = @splat(sidrig.UNBOUND);
        for (raw.sid_channels, 0..) |n, v| {
            if (v >= sidrig.VOICES) break;
            cs[v] = n - 1;
        }
        r.chips[0].chans = cs;
        r.chips[0].model = if (raw.sid_model) |m|
            sidrig.Model.parse(m) orelse .mos8580
        else
            .mos8580;
    }

    // XIII — THE DUST SLOTS. They are rig inventory like the chips, so
    // they live on the Rig and travel with it; the patch pointer is
    // clamped onto the bank's own rail (the loader-sanitizes rule).
    if (raw.dust) |d| {
        for (d.slots) |sl| {
            if (sl.slot < 1 or sl.slot > sidrig.MAX_DUST) continue;
            const i = @as(usize, sl.slot) - 1;
            r.dust[i].on = true;
            r.dust[i].patch = if (sl.patch == 0) 0 else @min(sl.patch - 1, 31);
            // XV — the slot's own chip; absent (every file before s109)
            // is 6581, the default the field already carries
            if (sl.model) |m| {
                r.dust[i].model = sidrig.Model.parse(m) orelse .mos6581;
            }
        }
    }

    // XIV — THE DUSK SLOTS, the same law one block lower.
    if (raw.dusk) |d| {
        for (d.slots) |sl| {
            if (sl.slot < 1 or sl.slot > sidrig.MAX_DUSK) continue;
            const i = @as(usize, sl.slot) - 1;
            r.dusk[i].on = true;
            r.dusk[i].patch = if (sl.patch == 0) 0 else @min(sl.patch - 1, 31);
        }
    }

    // X.5 — A PROJECT THAT NAMES AN SW MODULE HAS NO SD COLUMNS
    // (s58). Its `.sids` entries describe the MODULE's chips: a model
    // and a pan, and channels are not theirs to have. `Rig.init` seeds
    // every chip at its fixed home, so an entry that omits `.channels`
    // would otherwise inherit CH53-55 — which reads back as a bound
    // voice, refuses the launch as "--sid-channels cannot combine with
    // a .swm", and claims three columns in a co-play grid that must not
    // have any. Unbinding them here is the file's own meaning, and the
    // session's `adoptFileChips` then parks whatever the module does
    // not need.
    if (raw.swm != null) {
        for (&r.chips) |*c| c.chans = @splat(sidrig.UNBOUND);
    }
    if (raw.it_channels == null) {
        for (r.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch < sidrig.MAX_CHANNELS) limit = @min(limit, @as(usize, ch));
            }
        }
        if (limit == 64) limit = 4; // no chips: the template's four
    }
    // the cap is the RIG's now (48 with a DUST slot armed, 52 with only
    // chips, 64 with neither) — a file declaring both is clamped with
    // no complaint, the adoptFileChips precedent
    r.it_channels = @intCast(@max(@as(usize, 1), @min(limit, r.itCap())));
    // A hand-edited file can still describe an impossible rig; fall back
    // to the migration's own answer rather than refusing to open it.
    r.validate() catch {
        r.it_channels = 1;
        r.validate() catch {
            r = sidrig.Rig.init();
        };
    };
    return r;
}

/// The leading `//` block of a project file, verbatim (blank lines
/// between comment lines kept). Everything from the first non-comment,
/// non-blank line on belongs to the ZON body. `--resave` carries this
/// across so a hand-authored project keeps the paragraph that explains
/// what it is — stringify can only emit values.
pub fn leadingComment(src: []const u8) []const u8 {
    var end: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        const nl = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
        const line = std.mem.trim(u8, src[i..nl], " \t\r");
        if (line.len != 0 and !std.mem.startsWith(u8, line, "//")) break;
        i = if (nl < src.len) nl + 1 else src.len;
        if (line.len != 0) end = i; // trailing blank lines are not header
    }
    return src[0..end];
}

// ------------------------------------------------------------------ save

/// ONE S## SLOT going OUT (XVII.A1). `body` is the real `.swi` file's
/// bytes — `swiwriter.write`'s own output, hex-encoded here and nowhere
/// else — and an EMPTY body is the hole. The writer takes BYTES rather
/// than a `SwInstrument` on purpose: it is the `.swi` writer that owns
/// how an instrument becomes a file, and its byte-identity test is what
/// makes this field trustworthy.
pub const SwiOut = struct {
    body: []const u8 = "",
    /// the origin label; a basename is all that is ever stored, and the
    /// writer trims any directory part off whatever it is handed
    from: []const u8 = "",
};

/// What a save writes. Paths must already be relative to the .zon's
/// own directory (or absolute) — the caller decides that policy.
pub const SaveSpec = struct {
    name: []const u8 = "",
    author: []const u8 = "",
    /// The project's own note to itself. load() has always read this;
    /// save() used to drop it on the floor, so every F10 over a
    /// commented project quietly erased the comment.
    comment: []const u8 = "",
    it: ?[]const u8 = null,
    swm: ?[]const u8 = null,
    /// XVII — THE SW BANK, positional. Pass the whole address space and
    /// let the writer decide what to spell: a bank with nothing in it
    /// writes no `.swi_bank` at all, and one with anything in it writes
    /// all `SWI_SLOTS` entries, holes and all (m64, s113).
    swi_bank: []const SwiOut = &.{},
    /// Raw text written ABOVE the ZON body — the leading `//` block a
    /// hand-authored project carries (the corpus demos explain
    /// themselves there). std.zon.stringify cannot emit comments, so a
    /// round trip has to carry them across verbatim or lose them.
    header: []const u8 = "",
    /// The rig, saved as `.it_channels` + `.sids`. A rig with no live
    /// chip and the default column count emits neither, so a plain IT
    /// project stays as short as it ever was.
    rig: sidrig.Rig = sidrig.Rig.init(),
    /// Does `.it_channels` go in the file at all (IX.1)? A live chip
    /// always declares it; without one the field used to be dropped on
    /// the floor unconditionally, so a pure-IT project could not
    /// remember its own width. The VALUE always comes from `rig` — this
    /// is only the omit-when-virgin question, and it belongs to the
    /// CALLER because only the caller knows what a load would infer
    /// instead: a save compares the rig against the module's own
    /// derived width, a `--resave` declares exactly what the source
    /// file declared.
    declare_it_channels: bool = false,
    /// The pattern editor's channel hop. The default writes nothing;
    /// every other stride does (IX.6, and since s177 that includes 4).
    chan_hop: u8 = DEFAULT_CHAN_HOP,
    pat_hop: u8 = 4,
    /// THE ROOM (M17). Virgin writes nothing; a dialed-but-bypassed
    /// stage writes `{ on = false, values }` so A/B survives the save.
    room: dsp.Room = .{},
    sid_mute: u16 = 0,
    /// THE BOUNCE's resting knobs (M18/I.4d). Virgin writes nothing.
    bounce: ExportCfg = .{},
    /// THE SESSION CHORD TABLE (s37): the duet's packed chords —
    /// played by the hybrid/jam, handed to the SWM export. Empty
    /// writes nothing.
    chords: []const u8 = &.{},
    /// XIII.b — DUST's patch bank. Only NON-BLANK patches are written
    /// (a blank D## IS the default patch), so a session that armed a
    /// slot and touched nothing writes slots and no bank at all.
    dust_bank: []const dustm.Patch = &.{},
    /// XIV — DUSK's K## bank, the same contract.
    dusk_bank: []const duskm.Patch = &.{},
    /// XXI.d — THE MARKERS. Empty writes nothing.
    markers: []const events.Marker = &.{},
};

/// XXI.d — THE MARKERS, from the file: the grid's numbers made 0-based,
/// load-clamped (a channel past 64 or a pattern past 200 is skipped —
/// no grid could draw it), capped at the table's capacity.
fn buildMarkers(raw: *const Raw, a: std.mem.Allocator) Error![]const events.Marker {
    if (raw.markers.len == 0) return &.{};
    const out = try a.alloc(events.Marker, @min(raw.markers.len, events.MAX_MARKERS));
    var n: usize = 0;
    for (raw.markers) |rm| {
        if (n >= out.len) break;
        if (rm.chan < 1 or rm.chan > 64 or rm.pattern >= 200 or rm.row >= 256) continue;
        out[n] = .{ .pattern = rm.pattern, .row = rm.row, .chan = rm.chan - 1, .value = rm.value };
        n += 1;
    }
    return out[0..n];
}

/// The DUST slots a save writes — read straight off the rig, so the
/// caller never has to remember they exist. BORN UNARMED writes
/// nothing at all.
fn dustVirgin(r: *const sidrig.Rig) bool {
    return r.dustCount() == 0;
}

fn duskVirgin(r: *const sidrig.Rig) bool {
    return r.duskCount() == 0;
}

/// XIV — THE K## BANK, from the file. buildDustBank's contract one bank
/// over: every slot exists, absence IS the default patch, every number
/// arrives LOAD-CLAMPED onto its editor's rail.
fn buildDuskBank(raw: *const Raw, a: std.mem.Allocator) Error![]const duskm.Patch {
    const d = raw.dusk orelse return &.{};
    if (d.patches.len == 0) return &.{};
    const bank = try a.alloc(duskm.Patch, duskm.PATCHES);
    for (bank) |*slot| slot.* = duskm.defaultPatch();
    for (d.patches) |rp| {
        if (rp.idx < 1 or rp.idx > duskm.PATCHES) continue;
        const p = &bank[@as(usize, rp.idx) - 1];
        p.engine = rp.engine;
        p.setName(rp.name);
        p.sample = rp.sample;
        p.frame_len = std.math.clamp(rp.frame_len, duskm.FRAME_LEN_MIN, duskm.FRAME_LEN_MAX);
        p.adsr = rp.adsr;
        p.amp = @min(rp.amp, duskm.AMP_MAX);
        p.morph = if (std.math.isFinite(rp.morph))
            std.math.clamp(rp.morph, 0.0, 1.0)
        else
            0.0;
        p.alias = rp.alias;
        // v8 (XIV.d) — the amp owner and the matrix, load-clamped like
        // everything else here: a hand-written `.zon` can say anything
        p.amp_src = rp.amp_src;
        if (rp.mod) |md| loadDuskMod(md, p);
        // v10 (XIV.f) — the dialect's bindings. Absent `vel` keeps the
        // default (inert at full — a file that never touched it says
        // nothing and reads back the same); the macros are sparse.
        p.amp_trig = rp.amp_trig;
        if (rp.vel) |rb| p.vel = loadDuskBind(rb);
        for (rp.macros orelse &.{}) |rb| {
            if (rb.idx < 1 or rb.idx > duskm.MACROS) continue;
            p.macros[@as(usize, rb.idx) - 1] = loadDuskBind(rb);
        }
        // v9 (XIV.e) — the voice grid, load-clamped onto the editor's
        // own rails (a hand-written `.zon` can say anything)
        p.voices = @intCast(std.math.clamp(
            @as(i32, rp.voices),
            1,
            @as(i32, @intCast(duskm.MAX_VOICES)),
        ));
        for (rp.interval, 0..) |iv, k| p.interval[k] = @intCast(std.math.clamp(
            @as(i32, iv),
            -@as(i32, duskm.CHORD_MAX),
            @as(i32, duskm.CHORD_MAX),
        ));
        p.detune = rp.detune;
        p.strum_ms = @min(rp.strum_ms, duskm.STRUM_MAX_MS);
        p.width = @min(rp.width, duskm.WIDTH_MAX);
        p.phase = rp.phase;
        // v7 (XIV.c) — the SVF base, clamped onto the register rails
        // (res is the FULL BYTE since B14 — the u8 is its own rail)
        if (rp.filter) |f| {
            p.filter = .{
                .cutoff = @min(f.cutoff, duskm.FILTER_CUTOFF_MAX),
                .resonance = f.res,
                .drive = f.drive,
                .lp = f.lp,
                .bp = f.bp,
                .hp = f.hp,
            };
        }
        // v5 (XIV.b) — the tables (+ FILTER since v7), load-clamped
        const tabs = rp.tables orelse continue;
        if (tabs.morph) |tb| loadDuskTable(tb, &p.morph_clock, &p.morph_steps);
        if (tabs.pitch) |tb| loadDuskTable(tb, &p.pitch_clock, &p.pitch_steps);
        if (tabs.filter) |tb| {
            loadDuskTable(tb, &p.filter_clock, &p.filter_steps);
            // the step's own rails: a hand-written cutoff can say anything
            for (&p.filter_steps) |*s| s.cutoff = @min(s.cutoff, duskm.FILTER_CUTOFF_MAX);
        }
    }
    return bank;
}

/// XIV.d — DUSK's modulation off the file, every number LOAD-CLAMPED
/// onto the rail its editor uses (dust's `loadMod`, one bank over —
/// the routes on DUSK's own enums and rails).
fn loadDuskMod(md: RawDuskMod, p: *duskm.Patch) void {
    for (md.lfos) |rl| {
        if (rl.idx < 1 or rl.idx > duskm.LFOS) continue;
        p.lfos[@as(usize, rl.idx) - 1] = .{
            .shape = rl.shape,
            .rate_mode = rl.rate_mode,
            .rate = if (std.math.isFinite(rl.rate)) rl.rate else 5.0,
            .phase = rl.phase,
            .retrig = rl.retrig,
            .quantize = rl.quantize,
            .fade_ms = rl.fade_ms,
            .depth = @intCast(std.math.clamp(@as(i32, rl.depth), -100, 100)),
        };
    }
    for (md.envs) |re| {
        if (re.idx < 1 or re.idx > duskm.MOD_ENVS) continue;
        p.mod_envs[@as(usize, re.idx) - 1] = .{
            .delay_ms = re.delay_ms,
            .attack_ms = re.attack_ms,
            .hold_ms = re.hold_ms,
            .decay_ms = re.decay_ms,
            .sustain = @min(re.sustain, 100),
            .release_ms = re.release_ms,
            .curve = re.curve,
            .loop = re.loop,
        };
    }
    for (md.routes) |rr| {
        if (rr.idx < 1 or rr.idx > duskm.MOD_ROUTES) continue;
        const max = rr.dst.amountMax();
        p.routes[@as(usize, rr.idx) - 1] = .{
            .src = rr.src,
            .dst = rr.dst,
            .amount = @intCast(std.math.clamp(@as(i32, rr.amount), -max, max)),
            .curve = rr.curve,
        };
    }
}

/// XIV.f — one DUSK binding out (dust's `outBind` one bank over).
/// BY POINTER: `labelTrim` returns a slice INTO the binding (the
/// GOTCHAS round-trip lesson — a by-value copy dies at the return).
fn outDuskBind(b: *const duskm.Bind, idx: u8) RawDuskBind {
    return .{
        .idx = idx,
        .label = if (b.labelTrim().len == 0) null else b.labelTrim(),
        .dest = b.dest,
        .min = b.min,
        .max = b.max,
        .curve = b.curve,
    };
}

/// ... and back in, clamped onto its destination's own rail.
fn loadDuskBind(rb: RawDuskBind) duskm.Bind {
    var b = duskm.Bind{ .dest = rb.dest, .curve = rb.curve };
    b.setLabel(rb.label orelse "");
    const max = rb.dest.amountMax();
    b.min = @intCast(std.math.clamp(@as(i32, rb.min), -max, max));
    b.max = @intCast(std.math.clamp(@as(i32, rb.max), -max, max));
    return b;
}

/// One DUSK table off the file (XIV.b): the clock, then as many steps
/// as the file carries — DUST's `loadTable` minus the phase row. Steps
/// past `len` are kept (a table shortened to audition must lose
/// nothing), and a longer length simply scans over defaults.
fn loadDuskTable(
    raw: anytype,
    clock: *duskm.TableClock,
    steps: anytype,
) void {
    clock.* = .{
        .len = @min(raw.len, duskm.TABLE_LEN),
        .loop_start = @min(raw.loop_start, duskm.TABLE_LEN - 1),
        .loop_end = @min(raw.loop_end, duskm.TABLE_LEN - 1),
        .dir = raw.dir,
        .rate_mode = raw.rate_mode,
        .rate = if (std.math.isFinite(raw.rate)) raw.rate else 50.0,
    };
    for (raw.steps, 0..) |s, i| {
        if (i >= steps.len) break;
        steps[i] = s;
    }
}

/// Has any DUSK table been touched? (A patch whose tables are all
/// default writes no `.tables` block at all — omit-when-virgin.)
fn duskTablesVirgin(p: *const duskm.Patch) bool {
    const blank = duskm.Patch{};
    return std.meta.eql(p.morph_clock, blank.morph_clock) and
        std.meta.eql(p.pitch_clock, blank.pitch_clock) and
        std.meta.eql(p.filter_clock, blank.filter_clock) and
        std.meta.eql(p.morph_steps, blank.morph_steps) and
        std.meta.eql(p.pitch_steps, blank.pitch_steps) and
        std.meta.eql(p.filter_steps, blank.filter_steps);
}

/// One DUSK table, out — DUST's `outTable` rule: the steps written run
/// to the LAST AUTHORED ONE, not to `len`; null when the table has
/// neither a clock nor a step.
fn outDuskTable(clock: duskm.TableClock, steps: anytype) ?RawDuskTable(@TypeOf(steps[0])) {
    const Step = @TypeOf(steps[0]);
    var n: usize = 0;
    for (steps, 0..) |s, i| {
        if (!std.meta.eql(s, Step{})) n = i + 1;
    }
    n = @max(n, clock.len);
    if (n == 0 and std.meta.eql(clock, duskm.TableClock{})) return null;
    return .{
        .len = clock.len,
        .loop_start = clock.loop_start,
        .loop_end = clock.loop_end,
        .dir = clock.dir,
        .rate_mode = clock.rate_mode,
        .rate = clock.rate,
        .steps = steps[0..n],
    };
}

/// XIII.b — THE BANK, from the file. Every slot exists (the slot law),
/// every absent one IS the default patch, and every number arrives
/// LOAD-CLAMPED onto the rail its editor uses: a hand-edited `.zon`
/// can say anything, and nothing downstream of here should have to ask
/// whether a length is inside its table.
fn buildDustBank(raw: *const Raw, a: std.mem.Allocator) Error![]const dustm.Patch {
    const d = raw.dust orelse return &.{};
    if (d.patches.len == 0) return &.{};
    const bank = try a.alloc(dustm.Patch, dustm.PATCHES);
    for (bank) |*slot| slot.* = dustm.defaultPatch();
    for (d.patches) |rp| {
        if (rp.idx < 1 or rp.idx > dustm.PATCHES) continue;
        const p = &bank[@as(usize, rp.idx) - 1];
        p.engine = rp.engine;
        p.setName(rp.name);
        // XXX — the FM section; its numbers are clamped where they are
        // played (FmPatch.graph), so a hand-written one cannot run away
        if (rp.fm) |f| p.fm = f;
        // XV — `rp.model` is READ AND DROPPED (m64's ruling, s109). A
        // patch never owned a chip; the SLOT does. Older files may still
        // spell one and this is where it stops.
        p.control_hz = std.math.clamp(rp.control_hz, 250, 4000);
        p.volume = @intCast(@min(rp.volume, 15));
        p.amp = @min(rp.amp, dustm.AMP_MAX);
        p.amp_src = rp.amp_src;
        p.amp_trig = rp.amp_trig;
        p.wave_base = rp.wave_base;
        for (rp.pw, 0..) |v, i| p.pw[i] = @min(v, 4095);
        p.adsr = rp.adsr;
        p.voice_enable = rp.enable;
        p.detune_cents = rp.detune;
        p.filter_base = .{
            .cutoff = @min(rp.filter.cutoff, 2047),
            .resonance = @intCast(@min(rp.filter.res, 15)),
            .route = @intCast(@min(rp.filter.route, 7)),
            .lp = rp.filter.lp,
            .bp = rp.filter.bp,
            .hp = rp.filter.hp,
        };
        // XIII.d, load-clamped like everything else here: a hand-written
        // `.zon` can say anything, and the audio thread must never have
        // to ask whether a grain rate is a number.
        p.voice_mode = rp.voice_mode;
        p.gate_source = rp.gate_source;
        p.hard_restart = rp.hard_restart;
        p.hr_ms = std.math.clamp(rp.hr_ms, dustm.HR_MIN_MS, dustm.HR_MAX_MS);
        for (rp.chord, 0..) |v, i| p.chord[i] = @intCast(std.math.clamp(
            @as(i32, v),
            -@as(i32, dustm.CHORD_MAX),
            @as(i32, dustm.CHORD_MAX),
        ));
        p.strum_ms = @min(rp.strum_ms, dustm.STRUM_MAX_MS);
        p.grain_hz = if (std.math.isFinite(rp.grain_hz))
            std.math.clamp(rp.grain_hz, dustm.GRAIN_MIN_HZ, dustm.GRAIN_MAX_HZ)
        else
            96.0;
        p.grain_adsr = rp.grain_adsr;
        p.grain_spread = @min(rp.grain_spread, 100);
        if (rp.mod) |md| loadMod(md, p);
        // XIII.e — the dialect. Absent `vel` keeps the default binding
        // the patch was born with (a file says nothing about what it
        // never touched); the macros are sparse and 1-based.
        if (rp.vel) |rb| p.vel = loadBind(rb);
        for (rp.macros orelse &.{}) |rb| {
            if (rb.idx < 1 or rb.idx > dustm.MACROS) continue;
            p.macros[@as(usize, rb.idx) - 1] = loadBind(rb);
        }
        const tabs = rp.tables orelse continue;
        if (tabs.wave) |tb| loadTable(tb, p.clockOf(.wave), &p.wave);
        if (tabs.pitch) |tb| loadTable(tb, p.clockOf(.pitch), &p.pitch);
        if (tabs.pulse) |tb| loadTable(tb, p.clockOf(.pulse), &p.pulse);
        if (tabs.filter) |tb| loadTable(tb, p.clockOf(.filter), &p.filter);
    }
    return bank;
}

/// The modulation off the file, every number LOAD-CLAMPED onto the rail
/// its editor uses — a hand-written `.zon` can say anything, and the
/// audio thread should never have to ask whether a depth is in range.
fn loadMod(md: RawMod, p: *dustm.Patch) void {
    for (md.lfos) |rl| {
        if (rl.idx < 1 or rl.idx > dustm.LFOS) continue;
        p.lfos[@as(usize, rl.idx) - 1] = .{
            .shape = rl.shape,
            .rate_mode = rl.rate_mode,
            .rate = if (std.math.isFinite(rl.rate)) rl.rate else 5.0,
            .phase = rl.phase,
            .retrig = rl.retrig,
            .quantize = rl.quantize,
            .fade_ms = rl.fade_ms,
            .depth = @intCast(std.math.clamp(@as(i32, rl.depth), -100, 100)),
        };
    }
    for (md.envs) |re| {
        if (re.idx < 1 or re.idx > dustm.MOD_ENVS) continue;
        p.mod_envs[@as(usize, re.idx) - 1] = .{
            .delay_ms = re.delay_ms,
            .attack_ms = re.attack_ms,
            .hold_ms = re.hold_ms,
            .decay_ms = re.decay_ms,
            .sustain = @min(re.sustain, 100),
            .release_ms = re.release_ms,
            .curve = re.curve,
            .loop = re.loop,
        };
    }
    for (md.routes) |rr| {
        if (rr.idx < 1 or rr.idx > dustm.MOD_ROUTES) continue;
        const max = rr.dst.amountMax();
        p.routes[@as(usize, rr.idx) - 1] = .{
            .src = rr.src,
            .dst = rr.dst,
            .amount = @intCast(std.math.clamp(@as(i32, rr.amount), -max, max)),
            .curve = rr.curve,
        };
    }
}

/// XIII.e — one binding out. `idx` is 0 on the velocity binding, which
/// has a field of its own and no list to be sparse in.
///
/// BY POINTER, and it matters: `labelTrim` returns a SLICE INTO the
/// binding, so a by-value parameter would hand the writer a view of a
/// copy that dies at the return — the label came out as the stack's
/// leftovers, and the round-trip caught it (GOTCHAS).
fn outBind(b: *const dustm.Bind, idx: u8) RawBind {
    return .{
        .idx = idx,
        .label = if (b.labelTrim().len == 0) null else b.labelTrim(),
        .dest = b.dest,
        .min = b.min,
        .max = b.max,
        .curve = b.curve,
    };
}

/// XIII.e — one binding in, clamped onto its destination's own rail.
fn loadBind(rb: RawBind) dustm.Bind {
    var b = dustm.Bind{ .dest = rb.dest, .curve = rb.curve };
    b.setLabel(rb.label orelse "");
    const max = rb.dest.amountMax();
    b.min = @intCast(std.math.clamp(@as(i32, rb.min), -max, max));
    b.max = @intCast(std.math.clamp(@as(i32, rb.max), -max, max));
    return b;
}

/// Has any of the four tables been touched? (A patch whose tables are
/// all default writes no `.tables` block at all.)
fn dustTablesVirgin(p: *const dustm.Patch) bool {
    const blank = dustm.Patch{};
    return std.meta.eql(p.wave_clock, blank.wave_clock) and
        std.meta.eql(p.pitch_clock, blank.pitch_clock) and
        std.meta.eql(p.pulse_clock, blank.pulse_clock) and
        std.meta.eql(p.filter_clock, blank.filter_clock) and
        std.meta.eql(p.wave, blank.wave) and
        std.meta.eql(p.pitch, blank.pitch) and
        std.meta.eql(p.pulse, blank.pulse) and
        std.meta.eql(p.filter, blank.filter);
}

/// One table, out. The steps written run to the LAST AUTHORED ONE, not
/// to `len`: shortening a table to audition part of it must not delete
/// the tail on the next save (§6.2's own rule, one layer down). Null
/// when the table has neither a clock nor a step — the file stays quiet
/// about what nobody wrote.
fn outTable(clock: dustm.TableClock, steps: anytype) ?RawTable(@TypeOf(steps[0])) {
    const Step = @TypeOf(steps[0]);
    var n: usize = 0;
    for (steps, 0..) |s, i| {
        if (!std.meta.eql(s, Step{})) n = i + 1;
    }
    n = @max(n, clock.len);
    if (n == 0 and std.meta.eql(clock, dustm.TableClock{})) return null;
    return .{
        .len = clock.len,
        .loop_start = clock.loop_start,
        .loop_end = clock.loop_end,
        .dir = clock.dir,
        .rate_mode = clock.rate_mode,
        .rate = clock.rate,
        .phase = clock.phase,
        .steps = steps[0..n],
    };
}

/// One table off the file: the clock, then as many steps as the file
/// carries. Steps PAST `len` are kept (a table shortened to audition
/// must lose nothing — §6.2), and a length longer than the steps given
/// simply scans over defaults.
fn loadTable(
    raw: anytype,
    clock: *dustm.TableClock,
    steps: anytype,
) void {
    clock.* = .{
        .len = @min(raw.len, dustm.TABLE_LEN),
        .loop_start = @min(raw.loop_start, dustm.TABLE_LEN - 1),
        .loop_end = @min(raw.loop_end, dustm.TABLE_LEN - 1),
        .dir = raw.dir,
        .rate_mode = raw.rate_mode,
        .rate = if (std.math.isFinite(raw.rate)) raw.rate else 50.0,
        .phase = .{
            @min(raw.phase[0], dustm.TABLE_LEN - 1),
            @min(raw.phase[1], dustm.TABLE_LEN - 1),
            @min(raw.phase[2], dustm.TABLE_LEN - 1),
        },
    };
    for (raw.steps, 0..) |s, i| {
        if (i >= steps.len) break;
        steps[i] = s;
    }
}

pub const SaveError = error{ ProjectWrite, OutOfMemory };

/// A project file's BYTES (the config.zig std.zon.stringify recipe).
/// What parse() accepts, serialize() emits — the round-trip test pins
/// it. The on-disk mirror carries sid_channels as u16 so stringify
/// emits the documented `.{ 5, 6, 7 }` container instead of a "\x05.."
/// string (u8 slices are strings to ZON); the parser accepts both.
/// XXI.b: the one write this used to do is the caller's — the app
/// writes the file the user named (SETTLED § the container). The
/// caller frees the slice.
pub fn serialize(gpa: std.mem.Allocator, spec: SaveSpec) SaveError![]u8 {
    const OutChip = struct {
        model: ?[]const u8 = null,
        pan: i8 = 0,
        channels: []const u16 = &.{},
    };
    const OutFader = struct { on: bool = false, db: f32 = 0 };
    const OutEq = struct { on: bool = false, lo: f32 = 0, mid: f32 = 0, hi: f32 = 0 };
    const OutStrip = struct { fader: ?OutFader = null, eq: ?OutEq = null };
    const OutMixChip = struct { chip: u8, fader: ?OutFader = null, eq: ?OutEq = null };
    // DUST's strip (XIII.b+): the chip's, plus the PAN it owns.
    const OutMixSyn = struct {
        slot: u8,
        fader: ?OutFader = null,
        eq: ?OutEq = null,
        pan: ?i8 = null,
    };
    // ... and DUSK's (XIV.b+, v6): the pot is a BALANCE (§8's law).
    const OutMixDusk = struct {
        slot: u8,
        fader: ?OutFader = null,
        eq: ?OutEq = null,
        bal: ?i8 = null,
    };
    const OutChanEq = struct { ch: u8, on: bool, lo: f32, mid: f32, hi: f32 };
    const OutVoice = struct { chip: u8, voice: u8 };
    const OutComp = struct { on: bool, thr: f32, ratio: f32, atk: f32, rel: f32, mk: f32 };
    const OutLim = struct { on: bool, ceil: f32 };
    const OutSend = struct { idx: u8, dly: u8 = 0, rev: u8 = 0, cho: u8 = 0, drv: u8 = 0 };
    const OutSendAmt = struct { dly: u8 = 0, rev: u8 = 0, cho: u8 = 0, drv: u8 = 0 };
    const OutDelay = struct {
        on: bool,
        sync: bool,
        rows2: u8,
        ms: u16,
        fdbk: u8,
        tone: i8,
        mode: []const u8,
        width: u8,
        to_rev: u8,
        duck: u8,
        ret: f32,
        ret_eq: ?OutEq = null,
    };
    const OutReverb = struct {
        on: bool,
        space: []const u8,
        decay: u8,
        damp: u8,
        pre: u8,
        width: u8,
        locut: u8,
        duck: u8,
        ret: f32,
        ret_eq: ?OutEq = null,
    };
    const OutChorus = struct {
        on: bool,
        rate: u8,
        depth: u8,
        voices: u8,
        spread: u8,
        fdbk: i8,
        tone: i8,
        duck: u8,
        ret: f32,
        ret_eq: ?OutEq = null,
    };
    const OutDrive = struct {
        on: bool,
        shape: []const u8,
        drive: u8,
        tone: i8,
        bits: u8,
        rate_div: u8,
        duck: u8,
        ret: f32,
        ret_eq: ?OutEq = null,
    };
    const OutFx = struct {
        delay: ?OutDelay = null,
        reverb: ?OutReverb = null,
        chorus: ?OutChorus = null,
        drive: ?OutDrive = null,
    };
    const OutMixer = struct {
        it_sum: ?OutStrip = null,
        master: ?OutStrip = null,
        comp: ?OutComp = null,
        lim: ?OutLim = null,
        sids: ?[]const OutMixChip = null,
        syn: ?[]const OutMixSyn = null,
        dusk: ?[]const OutMixDusk = null,
        chan_eq: ?[]const OutChanEq = null,
        sid_mute: ?[]const OutVoice = null,
        chan_send: ?[]const OutSend = null,
        chip_send: ?[]const OutSend = null,
        syn_send: ?[]const OutSend = null,
        dusk_send: ?[]const OutSend = null,
        sum_send: ?OutSendAmt = null,
        fx: ?OutFx = null,
    };
    const OutBounce = struct {
        seconds: ?u32 = null,
        fade: ?u32 = null,
        bare: ?bool = null,
        float32: ?bool = null,
        write: ?u8 = null,
        // u16 on disk: a u8 slice is a STRING to ZON (the sid_channels
        // lesson) — the parser accepts the int list into u8 fine
        stems: ?[]const u16 = null,
    };
    // XV — `model` written only when it is NOT the default, the whole
    // file's own rule: a 6581 slot spells nothing and every project
    // saved before s109 re-reads byte for byte.
    const OutDustSlot = struct { slot: u8, patch: u8 = 1, model: ?[]const u8 = null };
    // the bank is written in the SAME shape it is read (RawPatch), so
    // there is exactly one description of a patch on disk
    const OutDust = struct {
        slots: []const OutDustSlot,
        patches: ?[]const RawPatch = null,
    };
    const OutDuskSlot = struct { slot: u8, patch: u8 = 1 };
    const OutDusk = struct {
        slots: []const OutDuskSlot,
        patches: ?[]const RawDuskPatch = null,
    };
    const Out = struct {
        version: u32,
        name: []const u8,
        author: []const u8 = "",
        // optional so an empty one is OMITTED rather than written as
        // `.comment = ""` on every project that never had one
        comment: ?[]const u8 = null,
        it: ?[]const u8 = null,
        swm: ?[]const u8 = null,
        /// XVII — written in the SAME shape it is read (RawSwiSlot), so
        /// there is exactly one description of a slot on disk. Absent =
        /// this project has no SW instruments; present = all 36.
        swi_bank: ?[]const RawSwiSlot = null,
        it_channels: ?u8 = null,
        sids: ?[]const OutChip = null,
        /// Written only when it is NOT the default (s64) — a project
        /// that never touched the switch keeps the bytes it had, so
        /// every round-trip pinned before this session still matches.
        sid_quality: ?[]const u8 = null,
        /// ... and this one only when it is TIGHT.
        sid_timing: ?[]const u8 = null,
        chan_hop: ?u8 = null,
        pat_hop: ?u8 = null,
        mixer: ?OutMixer = null,
        bounce: ?OutBounce = null,
        /// XIII: absent unless a slot is armed (BORN UNARMED).
        dust: ?OutDust = null,
        /// XIV: DUSK, the same law.
        dusk: ?OutDusk = null,
        // u16 on disk: a u8 slice is a STRING to ZON (the sid_channels
        // lesson, third application)
        chords: ?[]const u16 = null,
        /// XXI.d (v12): the sync table, in the SAME shape it is read
        /// (RawMarker) — absent when the song carries none.
        markers: ?[]const RawMarker = null,
    };
    const H = struct {
        fn outFader(f: dsp.Fader) ?OutFader {
            if (!f.on and f.db == 0) return null;
            return .{ .on = f.on, .db = f.db };
        }
        fn outEq(e: dsp.Eq) ?OutEq {
            if (e.virgin()) return null;
            return .{ .on = e.on, .lo = e.lo_db, .mid = e.mid_db, .hi = e.hi_db };
        }
        fn outStrip(s: dsp.Strip) ?OutStrip {
            if (s.virgin()) return null;
            return .{ .fader = outFader(s.fader), .eq = outEq(s.eq) };
        }
        fn outComp(c: dsp.Comp) ?OutComp {
            if (c.virgin()) return null;
            return .{
                .on = c.on,
                .thr = c.thr_db,
                .ratio = c.ratio,
                .atk = c.atk_ms,
                .rel = c.rel_ms,
                .mk = c.mk_db,
            };
        }
        fn outLim(l: dsp.Lim) ?OutLim {
            if (l.virgin()) return null;
            return .{ .on = l.on, .ceil = l.ceil_db };
        }
        fn anySend(a: [fx.N_UNITS]u8) bool {
            for (a) |v| {
                if (v != 0) return true;
            }
            return false;
        }
        fn outFx(k: fx.Knobs) ?OutFx {
            if (k.virgin()) return null;
            return .{
                .delay = if (k.delay.virgin()) null else .{
                    .on = k.delay.on,
                    .sync = k.delay.sync,
                    .rows2 = k.delay.rows2,
                    .ms = k.delay.ms,
                    .fdbk = k.delay.fdbk,
                    .tone = k.delay.tone,
                    .mode = @tagName(k.delay.mode),
                    .width = k.delay.width,
                    .to_rev = k.delay.to_rev,
                    .duck = k.delay.duck,
                    .ret = k.delay.ret_db,
                    .ret_eq = if (k.delay.ret_eq.virgin()) null else .{
                        .on = k.delay.ret_eq.on,
                        .lo = k.delay.ret_eq.lo_db,
                        .mid = k.delay.ret_eq.mid_db,
                        .hi = k.delay.ret_eq.hi_db,
                    },
                },
                .reverb = if (k.reverb.virgin()) null else .{
                    .on = k.reverb.on,
                    .space = @tagName(k.reverb.space),
                    .decay = k.reverb.decay,
                    .damp = k.reverb.damp,
                    .pre = k.reverb.pre_ms,
                    .width = k.reverb.width,
                    .locut = k.reverb.locut,
                    .duck = k.reverb.duck,
                    .ret = k.reverb.ret_db,
                    .ret_eq = if (k.reverb.ret_eq.virgin()) null else .{
                        .on = k.reverb.ret_eq.on,
                        .lo = k.reverb.ret_eq.lo_db,
                        .mid = k.reverb.ret_eq.mid_db,
                        .hi = k.reverb.ret_eq.hi_db,
                    },
                },
                .chorus = if (k.chorus.virgin()) null else .{
                    .on = k.chorus.on,
                    .rate = k.chorus.rate,
                    .depth = k.chorus.depth,
                    .voices = k.chorus.voices,
                    .spread = k.chorus.spread,
                    .fdbk = k.chorus.fdbk,
                    .tone = k.chorus.tone,
                    .duck = k.chorus.duck,
                    .ret = k.chorus.ret_db,
                    .ret_eq = if (k.chorus.ret_eq.virgin()) null else .{
                        .on = k.chorus.ret_eq.on,
                        .lo = k.chorus.ret_eq.lo_db,
                        .mid = k.chorus.ret_eq.mid_db,
                        .hi = k.chorus.ret_eq.hi_db,
                    },
                },
                .drive = if (k.drive.virgin()) null else .{
                    .on = k.drive.on,
                    .shape = @tagName(k.drive.shape),
                    .drive = k.drive.drive,
                    .tone = k.drive.tone,
                    .bits = k.drive.bits,
                    .rate_div = k.drive.rate_div,
                    .duck = k.drive.duck,
                    .ret = k.drive.ret_db,
                    .ret_eq = if (k.drive.ret_eq.virgin()) null else .{
                        .on = k.drive.ret_eq.on,
                        .lo = k.drive.ret_eq.lo_db,
                        .mid = k.drive.ret_eq.mid_db,
                        .hi = k.drive.ret_eq.hi_db,
                    },
                },
            };
        }
    };

    // Chips are written up to the LAST live one, so a rig using only
    // chip 1 stays a one-entry list while a rig with chip 3 parked in
    // the middle keeps its slot numbering (the index IS the chip).
    var chips: [sidrig.MAX_SIDS]OutChip = @splat(.{});
    var chans16: [sidrig.MAX_SIDS][sidrig.VOICES]u16 = undefined;
    var n_chips: usize = 0;
    for (spec.rig.chips, 0..) |c, i| {
        var n: usize = 0;
        for (c.chans) |ch| {
            if (ch >= sidrig.MAX_CHANNELS) continue;
            chans16[i][n] = @as(u16, ch) + 1; // 1-based on disk
            n += 1;
        }
        chips[i] = .{
            .model = if (c.model) |m| m.name() else null,
            .pan = c.pan,
            .channels = chans16[i][0..n],
        };
        if (c.model != null) n_chips = i + 1;
    }

    // XVII — THE SW BANK. One allocation holds every body's hex (the
    // Out structs only borrow), sized to what is actually there rather
    // than to a guessed ceiling.
    var swi_slots: [SWI_SLOTS]RawSwiSlot = @splat(.{});
    var n_swi: usize = 0; // the highest OCCUPIED slot + 1 — 0 = no bank
    var hex_len: usize = 0;
    for (spec.swi_bank) |s| hex_len += s.body.len * 2;
    const hex_buf = try gpa.alloc(u8, hex_len);
    defer gpa.free(hex_buf);
    {
        var at: usize = 0;
        for (spec.swi_bank, 0..) |s, i| {
            if (i >= SWI_SLOTS or s.body.len == 0) continue; // a hole
            const hex = hex_buf[at..][0 .. s.body.len * 2];
            at += hex.len;
            for (s.body, 0..) |b, k| _ = std.fmt.bufPrint(hex[k * 2 ..][0..2], "{x:0>2}", .{b}) catch {};
            // the label is a BASENAME by construction, not by trust:
            // whatever a caller hands over loses its directory part here,
            // which is what makes the write-through bug unrepresentable
            swi_slots[i] = .{ .data = hex, .from = std.fs.path.basename(s.from) };
            n_swi = i + 1;
        }
    }

    // THE ROOM: sparse, omit-when-virgin (M17). Buffers live out here
    // because the Out structs only borrow slices.
    var mix_chips: [sidrig.MAX_SIDS]OutMixChip = undefined;
    var n_mix_chips: usize = 0;
    for (spec.room.chips, 0..) |s, i| {
        if (s.virgin()) continue;
        mix_chips[n_mix_chips] = .{
            .chip = @intCast(i + 1),
            .fader = H.outFader(s.fader),
            .eq = H.outEq(s.eq),
        };
        n_mix_chips += 1;
    }
    var mix_syn: [sidrig.MAX_DUST]OutMixSyn = undefined;
    var n_mix_syn: usize = 0;
    for (spec.room.dust, 0..) |s, i| {
        const pan = spec.room.dust_pan[i];
        if (s.virgin() and pan == 0) continue;
        mix_syn[n_mix_syn] = .{
            .slot = @intCast(i + 1),
            .fader = H.outFader(s.fader),
            .eq = H.outEq(s.eq),
            .pan = if (pan != 0) pan else null,
        };
        n_mix_syn += 1;
    }
    var mix_dusk: [sidrig.MAX_DUSK]OutMixDusk = undefined;
    var n_mix_dusk: usize = 0;
    for (spec.room.dusk, 0..) |s, i| {
        const bal = spec.room.dusk_bal[i];
        if (s.virgin() and bal == 0) continue;
        mix_dusk[n_mix_dusk] = .{
            .slot = @intCast(i + 1),
            .fader = H.outFader(s.fader),
            .eq = H.outEq(s.eq),
            .bal = if (bal != 0) bal else null,
        };
        n_mix_dusk += 1;
    }
    var mix_ceq: [sidrig.MAX_CHANNELS]OutChanEq = undefined;
    var n_mix_ceq: usize = 0;
    for (spec.room.chan_eq, 0..) |e, i| {
        if (e.virgin()) continue;
        mix_ceq[n_mix_ceq] = .{
            .ch = @intCast(i + 1),
            .on = e.on,
            .lo = e.lo_db,
            .mid = e.mid_db,
            .hi = e.hi_db,
        };
        n_mix_ceq += 1;
    }
    var mix_mutes: [12]OutVoice = undefined;
    var n_mix_mutes: usize = 0;
    for (0..12) |b| {
        if (spec.sid_mute & (@as(u16, 1) << @intCast(b)) == 0) continue;
        mix_mutes[n_mix_mutes] = .{
            .chip = @intCast(b / 3 + 1),
            .voice = @intCast(b % 3 + 1),
        };
        n_mix_mutes += 1;
    }
    // the sends: sparse, only strips that actually feed a unit
    var send_ch: [sidrig.MAX_CHANNELS]OutSend = undefined;
    var n_send_ch: usize = 0;
    for (spec.room.chan_send, 0..) |a, i| {
        if (!H.anySend(a)) continue;
        send_ch[n_send_ch] = .{
            .idx = @intCast(i + 1),
            .dly = a[0],
            .rev = a[1],
            .cho = a[2],
            .drv = a[3],
        };
        n_send_ch += 1;
    }
    var send_chip: [sidrig.MAX_SIDS]OutSend = undefined;
    var n_send_chip: usize = 0;
    for (spec.room.chip_send, 0..) |a, i| {
        if (!H.anySend(a)) continue;
        send_chip[n_send_chip] = .{
            .idx = @intCast(i + 1),
            .dly = a[0],
            .rev = a[1],
            .cho = a[2],
            .drv = a[3],
        };
        n_send_chip += 1;
    }
    var send_syn: [sidrig.MAX_DUST]OutSend = undefined;
    var n_send_syn: usize = 0;
    for (spec.room.dust_send, 0..) |a, i| {
        if (!H.anySend(a)) continue;
        send_syn[n_send_syn] = .{
            .idx = @intCast(i + 1),
            .dly = a[0],
            .rev = a[1],
            .cho = a[2],
            .drv = a[3],
        };
        n_send_syn += 1;
    }
    var send_dusk: [sidrig.MAX_DUSK]OutSend = undefined;
    var n_send_dusk: usize = 0;
    for (spec.room.dusk_send, 0..) |a, i| {
        if (!H.anySend(a)) continue;
        send_dusk[n_send_dusk] = .{
            .idx = @intCast(i + 1),
            .dly = a[0],
            .rev = a[1],
            .cho = a[2],
            .drv = a[3],
        };
        n_send_dusk += 1;
    }
    var bounce_stems: [60]u16 = undefined;
    for (spec.bounce.stems[0..spec.bounce.stems_len], 0..) |v, i| bounce_stems[i] = v;
    var chords16: [255]u16 = undefined;
    const n_chords = @min(spec.chords.len, chords16.len);
    for (spec.chords[0..n_chords], 0..) |v, i| chords16[i] = v;
    // XXI.d — the markers, the grid's numbers again (the channel 1-based)
    var mk: [events.MAX_MARKERS]RawMarker = undefined;
    const n_mk = @min(spec.markers.len, mk.len);
    for (spec.markers[0..n_mk], 0..) |m, i| mk[i] = .{
        .pattern = m.pattern,
        .row = m.row,
        .chan = m.chan + 1,
        .value = m.value,
    };
    const out_bounce: ?OutBounce = if (spec.bounce.virgin()) null else .{
        .seconds = if (spec.bounce.seconds != 0) spec.bounce.seconds else null,
        .fade = if (spec.bounce.fade != 0) spec.bounce.fade else null,
        .bare = if (spec.bounce.bare) true else null,
        .float32 = if (spec.bounce.float32) true else null,
        .write = if (spec.bounce.write != 0) spec.bounce.write else null,
        .stems = if (spec.bounce.stems_len > 0)
            bounce_stems[0..spec.bounce.stems_len]
        else
            null,
    };

    const room_virgin = spec.room.virgin() and spec.sid_mute == 0;
    const out_mixer: ?OutMixer = if (room_virgin) null else .{
        .it_sum = H.outStrip(spec.room.it_sum),
        .master = H.outStrip(spec.room.master),
        .comp = H.outComp(spec.room.comp),
        .lim = H.outLim(spec.room.lim),
        .sids = if (n_mix_chips > 0) mix_chips[0..n_mix_chips] else null,
        .syn = if (n_mix_syn > 0) mix_syn[0..n_mix_syn] else null,
        .dusk = if (n_mix_dusk > 0) mix_dusk[0..n_mix_dusk] else null,
        .chan_eq = if (n_mix_ceq > 0) mix_ceq[0..n_mix_ceq] else null,
        .sid_mute = if (n_mix_mutes > 0) mix_mutes[0..n_mix_mutes] else null,
        .chan_send = if (n_send_ch > 0) send_ch[0..n_send_ch] else null,
        .chip_send = if (n_send_chip > 0) send_chip[0..n_send_chip] else null,
        .syn_send = if (n_send_syn > 0) send_syn[0..n_send_syn] else null,
        .dusk_send = if (n_send_dusk > 0) send_dusk[0..n_send_dusk] else null,
        .sum_send = if (H.anySend(spec.room.sum_send)) .{
            .dly = spec.room.sum_send[0],
            .rev = spec.room.sum_send[1],
            .cho = spec.room.sum_send[2],
            .drv = spec.room.sum_send[3],
        } else null,
        .fx = H.outFx(spec.room.fx),
    };

    var dslots: [sidrig.MAX_DUST]OutDustSlot = undefined;
    var n_dust: usize = 0;
    for (spec.rig.dust, 0..) |d, i| {
        if (!d.on) continue;
        dslots[n_dust] = .{
            .slot = @intCast(i + 1),
            .patch = d.patch +| 1,
            .model = if (d.model != .mos6581) d.model.name() else null,
        };
        n_dust += 1;
    }
    // THE BANK (XIII.b). The step slices point straight INTO the caller's
    // patches — nothing is copied, and every patch that has never been
    // touched is simply not here.
    var dpatches: [dustm.PATCHES]RawPatch = undefined;
    // ... and XIII.c's modulation, which needs backing storage of its
    // own because RawMod holds slices into it.
    var dlfos: [dustm.PATCHES][dustm.LFOS]RawLfo = undefined;
    var denvs: [dustm.PATCHES][dustm.MOD_ENVS]RawModEnv = undefined;
    var drts: [dustm.PATCHES][dustm.MOD_ROUTES]RawRoute = undefined;
    var dmac: [dustm.PATCHES][dustm.MACROS]RawBind = undefined;
    var n_patch: usize = 0;
    for (spec.dust_bank, 0..) |*p, i| {
        if (i >= dustm.PATCHES or p.isBlank()) continue;
        // sparse, and only what a hand has MOVED: an LFO still shaped
        // `off` is the default, so absence carries it exactly
        var nl: usize = 0;
        for (p.lfos, 0..) |l, k| {
            if (std.meta.eql(l, dustm.Lfo{})) continue;
            dlfos[n_patch][nl] = .{
                .idx = @intCast(k + 1),
                .shape = l.shape,
                .rate_mode = l.rate_mode,
                .rate = l.rate,
                .phase = l.phase,
                .retrig = l.retrig,
                .quantize = l.quantize,
                .fade_ms = l.fade_ms,
                .depth = l.depth,
            };
            nl += 1;
        }
        var ne: usize = 0;
        for (p.mod_envs, 0..) |e, k| {
            if (std.meta.eql(e, dustm.ModEnv{})) continue;
            denvs[n_patch][ne] = .{
                .idx = @intCast(k + 1),
                .delay_ms = e.delay_ms,
                .attack_ms = e.attack_ms,
                .hold_ms = e.hold_ms,
                .decay_ms = e.decay_ms,
                .sustain = e.sustain,
                .release_ms = e.release_ms,
                .curve = e.curve,
                .loop = e.loop,
            };
            ne += 1;
        }
        var nr: usize = 0;
        for (p.routes, 0..) |rt, k| {
            if (std.meta.eql(rt, dustm.ModRoute{})) continue;
            drts[n_patch][nr] = .{
                .idx = @intCast(k + 1),
                .src = rt.src,
                .dst = rt.dst,
                .amount = rt.amount,
                .curve = rt.curve,
            };
            nr += 1;
        }
        // XIII.e — the sixteen, sparse: an unbound slot is an absence
        var nm: usize = 0;
        for (&p.macros, 0..) |*b, k| {
            if (std.meta.eql(b.*, dustm.Bind{})) continue;
            dmac[n_patch][nm] = outBind(b, @intCast(k + 1));
            nm += 1;
        }
        dpatches[n_patch] = .{
            .idx = @intCast(i + 1),
            .engine = p.engineFor(),
            .name = p.nameTrim(),
            .control_hz = p.control_hz,
            .volume = p.volume,
            .amp = p.amp,
            .amp_src = p.amp_src,
            .amp_trig = p.amp_trig,
            .wave_base = p.wave_base,
            .pw = p.pw,
            .adsr = p.adsr,
            .enable = p.voice_enable,
            .detune = p.detune_cents,
            .filter = .{
                .cutoff = p.filter_base.cutoff,
                .res = p.filter_base.resonance,
                .route = p.filter_base.route,
                .lp = p.filter_base.lp,
                .bp = p.filter_base.bp,
                .hp = p.filter_base.hp,
            },
            .voice_mode = p.voice_mode,
            .gate_source = p.gate_source,
            .hard_restart = p.hard_restart,
            .hr_ms = p.hr_ms,
            .chord = p.chord,
            .strum_ms = p.strum_ms,
            .grain_hz = p.grain_hz,
            .grain_adsr = p.grain_adsr,
            .grain_spread = p.grain_spread,
            .tables = if (dustTablesVirgin(p)) null else .{
                .wave = outTable(p.wave_clock, &p.wave),
                .pitch = outTable(p.pitch_clock, &p.pitch),
                .pulse = outTable(p.pulse_clock, &p.pulse),
                .filter = outTable(p.filter_clock, &p.filter),
            },
            .mod = if (nl == 0 and ne == 0 and nr == 0) null else .{
                .lfos = dlfos[n_patch][0..nl],
                .envs = denvs[n_patch][0..ne],
                .routes = drts[n_patch][0..nr],
            },
            .vel = if (std.meta.eql(p.vel, dustm.defaultVelBind()))
                null
            else
                outBind(&p.vel, 0),
            .macros = if (nm == 0) null else dmac[n_patch][0..nm],
            .fm = if (std.meta.eql(p.fm, dustm.FmPatch{})) null else p.fm,
        };
        n_patch += 1;
    }

    // XIV — DUSK's slots + K## bank, the DUST writer one bank over:
    // sparse, only what a hand has moved.
    var kslots: [sidrig.MAX_DUSK]OutDuskSlot = undefined;
    var n_dusk: usize = 0;
    for (spec.rig.dusk, 0..) |d, i| {
        if (!d.on) continue;
        kslots[n_dusk] = .{ .slot = @intCast(i + 1), .patch = d.patch +| 1 };
        n_dusk += 1;
    }
    var kpatches: [duskm.PATCHES]RawDuskPatch = undefined;
    var n_kpatch: usize = 0;
    // v8 (XIV.d) — the matrix, sparse: an LFO still shaped `off` is the
    // default, so absence carries it exactly (the dust writer's law)
    var klfos: [duskm.PATCHES][duskm.LFOS]RawLfo = undefined;
    var kenvs: [duskm.PATCHES][duskm.MOD_ENVS]RawModEnv = undefined;
    var krts: [duskm.PATCHES][duskm.MOD_ROUTES]RawDuskRoute = undefined;
    // v10 (XIV.f) — the sixteen `SFx` bindings, sparse like the routes
    var kmac: [duskm.PATCHES][duskm.MACROS]RawDuskBind = undefined;
    for (spec.dusk_bank, 0..) |*p, i| {
        if (i >= duskm.PATCHES or p.isBlank()) continue;
        var nl: usize = 0;
        for (p.lfos, 0..) |l, k| {
            if (std.meta.eql(l, duskm.Lfo{})) continue;
            klfos[n_kpatch][nl] = .{
                .idx = @intCast(k + 1),
                .shape = l.shape,
                .rate_mode = l.rate_mode,
                .rate = l.rate,
                .phase = l.phase,
                .retrig = l.retrig,
                .quantize = l.quantize,
                .fade_ms = l.fade_ms,
                .depth = l.depth,
            };
            nl += 1;
        }
        var ne: usize = 0;
        for (p.mod_envs, 0..) |e, k| {
            if (std.meta.eql(e, duskm.ModEnv{})) continue;
            kenvs[n_kpatch][ne] = .{
                .idx = @intCast(k + 1),
                .delay_ms = e.delay_ms,
                .attack_ms = e.attack_ms,
                .hold_ms = e.hold_ms,
                .decay_ms = e.decay_ms,
                .sustain = e.sustain,
                .release_ms = e.release_ms,
                .curve = e.curve,
                .loop = e.loop,
            };
            ne += 1;
        }
        var nr: usize = 0;
        for (p.routes, 0..) |rt, k| {
            if (std.meta.eql(rt, duskm.ModRoute{})) continue;
            krts[n_kpatch][nr] = .{
                .idx = @intCast(k + 1),
                .src = rt.src,
                .dst = rt.dst,
                .amount = rt.amount,
                .curve = rt.curve,
            };
            nr += 1;
        }
        // v10 (XIV.f) — the sixteen, sparse: an unbound slot is an absence
        var nm: usize = 0;
        for (&p.macros, 0..) |*b, k| {
            if (std.meta.eql(b.*, duskm.Bind{})) continue;
            kmac[n_kpatch][nm] = outDuskBind(b, @intCast(k + 1));
            nm += 1;
        }
        kpatches[n_kpatch] = .{
            .idx = @intCast(i + 1),
            .engine = p.engine,
            .name = p.nameTrim(),
            .sample = p.sample,
            .frame_len = p.frame_len,
            .adsr = p.adsr,
            .amp = p.amp,
            .morph = p.morph,
            .alias = p.alias,
            // v8 (XIV.d) — who shapes the note, and the matrix
            .amp_src = p.amp_src,
            .mod = if (nl == 0 and ne == 0 and nr == 0) null else .{
                .lfos = klfos[n_kpatch][0..nl],
                .envs = kenvs[n_kpatch][0..ne],
                .routes = krts[n_kpatch][0..nr],
            },
            // v9 (XIV.e) — the voice grid (defaults omit themselves)
            .voices = p.voices,
            .interval = p.interval,
            .detune = p.detune,
            .strum_ms = p.strum_ms,
            .width = p.width,
            .phase = p.phase,
            // v10 (XIV.f) — the dialect's bindings, only what a hand moved
            .vel = if (std.meta.eql(p.vel, duskm.defaultVelBind()))
                null
            else
                outDuskBind(&p.vel, 0),
            .macros = if (nm == 0) null else kmac[n_kpatch][0..nm],
            .amp_trig = p.amp_trig,
            // v7 (XIV.c) — the filter base, only when a hand moved it
            .filter = if (std.meta.eql(p.filter, duskm.FilterBase{})) null else .{
                .cutoff = p.filter.cutoff,
                .res = p.filter.resonance,
                .drive = p.filter.drive,
                .lp = p.filter.lp,
                .bp = p.filter.bp,
                .hp = p.filter.hp,
            },
            // v5 (XIV.b) — only what a hand has moved
            .tables = if (duskTablesVirgin(p)) null else .{
                .morph = outDuskTable(p.morph_clock, p.morph_steps[0..]),
                .pitch = outDuskTable(p.pitch_clock, p.pitch_steps[0..]),
                .filter = outDuskTable(p.filter_clock, p.filter_steps[0..]),
            },
        };
        n_kpatch += 1;
    }

    const out = Out{
        .version = VERSION,
        .name = spec.name,
        .author = spec.author,
        .comment = if (spec.comment.len > 0) spec.comment else null,
        .it = spec.it,
        .swm = spec.swm,
        // ALL 36, or none at all (m64, s113): the moment one slot holds
        // something the whole address space is spelled, holes included,
        // because the slot law is the point — but a project with no SW
        // instrument carries no bank, the way an unarmed `.dust` does.
        .swi_bank = if (n_swi > 0) swi_slots[0..SWI_SLOTS] else null,
        .it_channels = if (n_chips > 0 or spec.declare_it_channels)
            spec.rig.it_channels
        else
            null,
        .sids = if (n_chips > 0) chips[0..n_chips] else null,
        .sid_quality = if (spec.rig.quality != .interpolate)
            spec.rig.quality.name()
        else
            null,
        .sid_timing = if (spec.rig.timing == .tight) spec.rig.timing.name() else null,
        // the default hop writes nothing: a file gains a line only when
        // the song asked for one
        .chan_hop = if (spec.chan_hop != DEFAULT_CHAN_HOP) clampHop(spec.chan_hop) else null,
        .pat_hop = if (spec.pat_hop != 4) clampHop(spec.pat_hop) else null,
        .mixer = out_mixer,
        .bounce = out_bounce,
        .chords = if (n_chords > 0) chords16[0..n_chords] else null,
        .markers = if (n_mk > 0) mk[0..n_mk] else null,
        .dust = if (dustVirgin(&spec.rig) and n_patch == 0) null else .{
            .slots = dslots[0..n_dust],
            .patches = if (n_patch > 0) dpatches[0..n_patch] else null,
        },
        .dusk = if (duskVirgin(&spec.rig) and n_kpatch == 0) null else .{
            .slots = kslots[0..n_dusk],
            .patches = if (n_kpatch > 0) kpatches[0..n_kpatch] else null,
        },
    };
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    if (spec.header.len > 0) {
        aw.writer.writeAll(spec.header) catch return error.OutOfMemory;
        if (spec.header[spec.header.len - 1] != '\n')
            aw.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    // the writer walks the Out tree at COMPTIME, and M32's four FX
    // structs pushed it past the default quota — a bigger document,
    // not a loop (GOTCHAS § Zig 0.15)
    @setEvalBranchQuota(20000);
    std.zon.stringify.serialize(out, .{
        .emit_default_optional_fields = false,
    }, &aw.writer) catch return error.OutOfMemory;
    aw.writer.writeByte('\n') catch return error.OutOfMemory;
    return aw.toOwnedSlice() catch return error.OutOfMemory;
}

// ------------------------------------------------------------------ tests

/// The tests' own file roads (XXI.b): the library reads and writes
/// BYTES, so a test that names a corpus file or a tmp path does the
/// I/O itself — the app's two wrappers, in miniature — and keeps the
/// diagnostic the app would have shown.
var test_diag: Diag = .{};

fn testLoad(gpa: std.mem.Allocator, path: []const u8) Error!Project {
    const src = std.fs.cwd().readFileAlloc(gpa, path, 1 << 20) catch return error.ProjectParse;
    defer gpa.free(src);
    return parse(gpa, src, &test_diag);
}

fn testSave(gpa: std.mem.Allocator, path: []const u8, spec: SaveSpec) SaveError!void {
    const bytes = try serialize(gpa, spec);
    defer gpa.free(bytes);
    std.fs.cwd().writeFile(.{ .sub_path = path, .data = bytes }) catch return error.ProjectWrite;
}

fn parseInline(gpa: std.mem.Allocator, comptime zon: [:0]const u8) Error!Project {
    return parse(gpa, zon, &test_diag);
}

test "s128b: the arena the reader hands back OWNS what it allocated" {
    // The copy-before-allocate leak (see parse): a Project whose arena
    // never saw its own dupes reports a capacity of 0 and frees
    // nothing on deinit. This pin holds in ReleaseFast too, where the
    // testing allocator cannot count leaks.
    const gpa = std.testing.allocator;
    var p = try parseInline(gpa,
        \\.{ .name = "owned", .author = "m64", .it = "song.it" }
    );
    defer p.deinit();
    try std.testing.expect(p.arena.queryCapacity() > 0);
    try std.testing.expectEqualStrings("owned", p.name);
}

test "project: hybrid form parses, the .it resolves to the project dir" {
    const gpa = std.testing.allocator;
    var p = try parseInline(gpa,
        \\.{
        \\    .name = "Test Song",
        \\    .author = "m64",
        \\    .it = "song.it",
        \\    .sid_channels = .{ 4, 5 },
        \\    .sid_model = "8580",
        \\}
    );
    defer p.deinit();
    try std.testing.expectEqualStrings("Test Song", p.name);
    try std.testing.expect(p.it != null);
    // the SPELLING, untouched: joining it to the file's directory is the host's job
    try std.testing.expectEqualStrings("song.it", p.it.?);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5 }, p.sid_channels);
}

// ------------------------------------------------- XVII, THE CONTAINER

/// A project file written at runtime (the bank's hex cannot be a
/// comptime literal).
fn parseText(gpa: std.mem.Allocator, zon: []const u8) Error!Project {
    return parse(gpa, zon, &test_diag);
}

fn hexOf(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const out = try gpa.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |b, i| _ = try std.fmt.bufPrint(out[i * 2 ..][0..2], "{x:0>2}", .{b});
    return out;
}

test "XVII: a v11 bank carries the instrument itself, positionally" {
    const gpa = std.testing.allocator;
    const body = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/bass-drum.swi", 4096);
    defer gpa.free(body);
    const hex = try hexOf(gpa, body);
    defer gpa.free(hex);

    // S01 occupied, S02 a DECLARED hole, S03 occupied — the hole is the
    // point: it must not close and renumber what sits above it
    const src = try std.fmt.allocPrint(gpa,
        \\.{{ .version = 11, .name = "bank", .it = "a.it", .swi_bank = .{{
        \\    .{{ .data = "{s}", .from = "bass-drum.swi" }},
        \\    .{{}},
        \\    .{{ .data = "{s}" }},
        \\}} }}
    , .{ hex, hex });
    defer gpa.free(src);

    var p = try parseText(gpa, src);
    defer p.deinit();
    // ALWAYS the whole address space, however many slots the file spelled
    try std.testing.expectEqual(SWI_SLOTS, p.swi_bank.len);
    try std.testing.expect(std.mem.startsWith(u8, p.swi_bank[0].inst.nameTrim(), "DRUMBASS"));
    try std.testing.expectEqualStrings("bass-drum.swi", p.swi_bank[0].from);
    try std.testing.expect(p.swi_bank[1].inst.isBlank()); // the hole held
    try std.testing.expect(std.mem.startsWith(u8, p.swi_bank[2].inst.nameTrim(), "DRUMBASS"));
    try std.testing.expectEqualStrings("", p.swi_bank[2].from); // no label = fine
    try std.testing.expect(p.swi_bank[35].inst.isBlank());
}

test "XVII: a body that will not read REFUSES, it does not empty the slot" {
    const gpa = std.testing.allocator;
    // odd length, then hex that is not a .swi — a silently emptied slot
    // would hand the next save a project with the sound gone
    try std.testing.expectError(error.ProjectBadSwiBank, parseText(gpa,
        \\.{ .version = 11, .it = "a.it", .swi_bank = .{ .{ .data = "abc" } } }
    ));
    try std.testing.expectError(error.ProjectBadSwiBank, parseText(gpa,
        \\.{ .version = 11, .it = "a.it", .swi_bank = .{ .{}, .{ .data = "0011" } } }
    ));
    // ... and the refusal SAYS WHICH SLOT (XIII.f's rule)
    try std.testing.expect(std.mem.startsWith(u8, test_diag.note(), "S02:"));
}

test "XVII: `.from` is a LABEL — a directory part cannot survive a save" {
    const gpa = std.testing.allocator;
    const body = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/bass-drum.swi", 4096);
    defer gpa.free(body);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &pbuf);
    const out = try std.fs.path.join(gpa, &.{ dir, "p.zon" });
    defer gpa.free(out);

    var bank: [SWI_SLOTS]SwiOut = @splat(.{});
    // the caller hands over a PATH; what lands in the file is a basename
    bank[1] = .{ .body = body, .from = "../elsewhere/bass-drum.swi" };
    try testSave(gpa, out, .{ .name = "b", .it = "a.it", .swi_bank = &bank });

    const text = try std.fs.cwd().readFileAlloc(gpa, out, 1 << 20);
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"bass-drum.swi\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "elsewhere") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "..") == null);

    // ... and it round-trips: same slot, same instrument, same label
    var p = try testLoad(gpa, out);
    defer p.deinit();
    try std.testing.expectEqual(SWI_SLOTS, p.swi_bank.len);
    try std.testing.expect(p.swi_bank[0].inst.isBlank());
    try std.testing.expect(std.mem.startsWith(u8, p.swi_bank[1].inst.nameTrim(), "DRUMBASS"));
    try std.testing.expectEqualStrings("bass-drum.swi", p.swi_bank[1].from);
}

test "XVII: an empty bank writes NO .swi_bank, a used one writes all 36" {
    const gpa = std.testing.allocator;
    const body = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/bass-drum.swi", 4096);
    defer gpa.free(body);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &pbuf);
    const out = try std.fs.path.join(gpa, &.{ dir, "p.zon" });
    defer gpa.free(out);

    // no SW instrument at all: the field is absent, exactly as an
    // unarmed `.dust` block is (m64's call, s113)
    var bank: [SWI_SLOTS]SwiOut = @splat(.{});
    try testSave(gpa, out, .{ .name = "b", .it = "a.it", .swi_bank = &bank });
    {
        const text = try std.fs.cwd().readFileAlloc(gpa, out, 1 << 20);
        defer gpa.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "swi_bank") == null);
    }

    // one instrument in the LAST slot: all 36 entries, 35 of them holes
    bank[SWI_SLOTS - 1] = .{ .body = body, .from = "bass-drum.swi" };
    try testSave(gpa, out, .{ .name = "b", .it = "a.it", .swi_bank = &bank });
    {
        const text = try std.fs.cwd().readFileAlloc(gpa, out, 1 << 20);
        defer gpa.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "swi_bank") != null);
        try std.testing.expectEqual(@as(usize, SWI_SLOTS - 1), std.mem.count(u8, text, ".{},"));
    }
    var p = try testLoad(gpa, out);
    defer p.deinit();
    try std.testing.expect(std.mem.startsWith(u8, p.swi_bank[SWI_SLOTS - 1].inst.nameTrim(), "DRUMBASS"));
}

test "XVII: a migrated corpus project holds its instruments, labels and all" {
    const gpa = std.testing.allocator;
    // bam1 spelled four `../swi/*.swi` references until XVII.A4a
    var p = try testLoad(gpa, "tests/corpus/hybrid/bam1.zon");
    defer p.deinit();
    try std.testing.expectEqual(SWI_SLOTS, p.swi_bank.len);
    try std.testing.expectEqualStrings("bass-stchoir.swi", p.swi_bank[0].from);
    try std.testing.expectEqualStrings("arp-major.swi", p.swi_bank[1].from);
    try std.testing.expectEqualStrings("kick-hardcor.swi", p.swi_bank[3].from);
    try std.testing.expect(!p.swi_bank[3].inst.isBlank());
    try std.testing.expect(p.swi_bank[4].inst.isBlank());
    // the label is a BASENAME even though the file used to say
    // "../swi/x.swi": what is held cannot be resolved, and so cannot be
    // written to. The bug is unrepresentable, not merely forbidden.
    for (p.swi_bank) |s| try std.testing.expect(std.mem.indexOf(u8, s.from, "/") == null);
}

test "XVII.A4: the legacy path form is REFUSED, and it says why" {
    const gpa = std.testing.allocator;
    // THE POINT OF KEEPING THE FIELD DECLARED. `ignore_unknown_fields`
    // is on, so deleting `.swi` from Raw would make this file load
    // CLEANLY with its whole instrument bank gone and nothing said.
    try std.testing.expectError(error.ProjectLegacySwiPaths, parseInline(gpa,
        \\.{ .version = 10, .it = "a.it", .swi = .{ "bass.swi", "lead.swi" } }
    ));
    try std.testing.expect(std.mem.indexOf(u8, test_diag.note(), "links 2 .swi file") != null);
    // the sentence fits the status line WHOLE — a truncated reason is
    // how you get someone hunting for a typo (the note buffer is 96)
    try std.testing.expect(test_diag.note().len < 96);
    try std.testing.expect(std.mem.indexOf(u8, test_diag.note(), "pre-v11") != null);

    // it keys on the list being NON-EMPTY, never on the version: plenty
    // of old projects wrote `.swi = .{}`, which links to nothing
    {
        var p = try parseInline(gpa,
            \\.{ .version = 2, .it = "a.it", .swi = .{} }
        );
        defer p.deinit();
        try std.testing.expectEqual(@as(usize, 0), p.swi_bank.len);
    }
    // ... which is exactly the four corpus files A4a left alone
    for ([_][]const u8{
        "tests/corpus/coplay/co-demo.zon",
        "tests/corpus/dusk/acid-demo.zon",
        "tests/corpus/dusk/acid-demo2.zon",
        "tests/corpus/swm/congabeat.zon",
    }) |f| {
        var p = try testLoad(gpa, f);
        p.deinit();
    }
}

test "XVII.A4: load() opens NO file but the .zon itself" {
    const gpa = std.testing.allocator;
    // THE INVARIANT, checked the only way a unit test can: a project
    // whose siblings do not exist still loads completely. Before XVII
    // the `.swi` list was read here, so this file could only ever load
    // with holes in it — the last road that touched a file somewhere
    // else on disk, now closed.
    var p = try parseInline(gpa,
        \\.{ .version = 11, .name = "orphan", .it = "nowhere.it",
        \\   .swi_bank = .{ .{ .from = "gone.swi", .data = "a1041a0f000088000001010020270000000941fb00410000410400410700fe1000ff8d000020d000ff275049414e4f415232" } } }
    );
    defer p.deinit();
    try std.testing.expectEqualStrings("PIANOAR2", p.swi_bank[0].inst.nameTrim()[0..8]);
    try std.testing.expectEqualStrings("gone.swi", p.swi_bank[0].from);
    // the `.it` is still a PATH — a document stays a file — but load()
    // does not open it either; the caller does, and reports its own
    try std.testing.expect(p.it != null);
}

// XVII — THE MIGRATION'S OWN PROOF, and it keeps earning its keep long
// after the migration is done: every corpus project that carries SW
// instruments is loaded, written back out, and loaded again — and the
// two banks must agree slot for slot, body AND label. Then it is
// written a THIRD time and the bytes must be identical, so the writer
// is its own fixed point and a resave can never drift.
//
// It ran once as a shell A/B (`--resave` + `--render` + `cmp`); m64
// asked for it in the battery instead, where it runs every session.
// The walk is deliberately over the DIRECTORY rather than a list, so a
// corpus project added later is covered without anyone remembering —
// and `seen` is asserted at the end, so the test cannot quietly cover
// nothing if the walk ever stops finding files.
test "XVII: every corpus project round-trips with its whole bank intact" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    const tdir = try tmp.dir.realpath(".", &dbuf);
    const out = try std.fs.path.join(gpa, &.{ tdir, "rt.zon" });
    defer gpa.free(out);

    var corpus = try std.fs.cwd().openDir("tests/corpus", .{ .iterate = true });
    defer corpus.close();
    var walk = try corpus.walk(gpa);
    defer walk.deinit();

    var seen: usize = 0;
    while (try walk.next()) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.basename, ".zon")) continue;
        const path = try std.fs.path.join(gpa, &.{ "tests/corpus", e.path });
        defer gpa.free(path);

        var p = try testLoad(gpa, path);
        defer p.deinit();
        if (p.swi_bank.len == 0) continue; // no SW instruments to lose
        seen += 1;

        // out and back
        const bank = try gpa.alloc(SwiOut, p.swi_bank.len);
        defer {
            for (bank) |s| {
                if (s.body.len > 0) gpa.free(s.body);
            }
            gpa.free(bank);
        }
        for (bank, p.swi_bank) |*o, s| o.* = if (s.inst.isBlank())
            .{}
        else
            .{ .body = try swiBytes(gpa, &s.inst), .from = s.from };
        try testSave(gpa, out, .{ .name = p.name, .it = p.it, .rig = p.rig, .swi_bank = bank });

        var q = try testLoad(gpa, out);
        defer q.deinit();
        try std.testing.expectEqual(p.swi_bank.len, q.swi_bank.len);
        for (p.swi_bank, q.swi_bank, 0..) |a, b, i| {
            errdefer std.debug.print("{s}: S{X:0>2} did not survive\n", .{ path, i + 1 });
            try std.testing.expectEqualStrings(a.from, b.from);
            // the INSTRUMENT itself, byte for byte — not its name, which
            // several corpus instruments share
            try std.testing.expectEqualSlices(
                u8,
                std.mem.asBytes(&a.inst),
                std.mem.asBytes(&b.inst),
            );
        }

        // ... and the writer is a FIXED POINT: same bank in, same bytes
        const once = try std.fs.cwd().readFileAlloc(gpa, out, 1 << 20);
        defer gpa.free(once);
        try testSave(gpa, out, .{ .name = q.name, .it = q.it, .rig = q.rig, .swi_bank = bank });
        const twice = try std.fs.cwd().readFileAlloc(gpa, out, 1 << 20);
        defer gpa.free(twice);
        try std.testing.expectEqualStrings(once, twice);
    }
    // the corpus holds five projects with SW instruments (hybrid x4 +
    // coplay/co3); if this ever reads 0 the walk broke, not the format
    try std.testing.expect(seen >= 5);
}

/// The `.swi` writer, inlined for the tests above — `swiwriter.zig` is
/// not imported here on purpose (the write side of the container takes
/// BYTES, so the exe hands them over), and a test that has an
/// instrument still needs to turn one into a body.
fn swiBytes(gpa: std.mem.Allocator, inst: *const swinst.SwInstrument) ![]u8 {
    const size: usize = inst.size;
    var out = try gpa.alloc(u8, 2 + size + 1 + swinst.NAME_LEN);
    out[0] = 0xA1;
    out[1] = 0x04;
    @memcpy(out[2 .. 2 + size], inst.data[0..size]);
    out[2 + size] = inst.size;
    @memcpy(out[2 + size + 1 ..], &inst.name);
    return out;
}

test "project: it+swm co-playback form (corpus co-demo.zon)" {
    const gpa = std.testing.allocator;
    var p = try testLoad(gpa, "tests/corpus/coplay/co-demo.zon");
    defer p.deinit();
    try std.testing.expect(p.it != null);
    try std.testing.expect(std.mem.endsWith(u8, p.it.?, "co-demo.it"));
    try std.testing.expect(p.swm != null);
    try std.testing.expect(std.mem.endsWith(u8, p.swm.?, "congabeat.swm"));
    try std.testing.expectEqual(@as(usize, 0), p.swi_bank.len);
    try std.testing.expectEqual(@as(usize, 0), p.sid_channels.len);
    // both referenced files exist relative to the project dir — joined
    // here the way the host joins them (the library never does)
    const itp = try std.fs.path.join(gpa, &.{ "tests/corpus/coplay", p.it.? });
    defer gpa.free(itp);
    const swp = try std.fs.path.join(gpa, &.{ "tests/corpus/coplay", p.swm.? });
    defer gpa.free(swp);
    try std.fs.cwd().access(itp, .{});
    try std.fs.cwd().access(swp, .{});
}

test "project: swm form; both-sources and orphan channels are rejected" {
    const gpa = std.testing.allocator;
    var p = try parseInline(gpa,
        \\.{ .name = "SW", .swm = "tune.swm" }
    );
    defer p.deinit();
    try std.testing.expect(p.swm != null);
    try std.testing.expectEqual(@as(usize, 0), p.swi_bank.len);

    try std.testing.expectError(error.ProjectBothSwmAndSwi, parseInline(gpa,
        \\.{ .it = "a.it", .swm = "b.swm", .swi_bank = .{ .{ .data = "00" } } }
    ));
    // reserved columns: channels on a plain .it are LEGAL since M9 (the
    // duet template saves before any .swi arrives)
    {
        var rp = try parseInline(gpa,
            \\.{ .it = "a.it", .sid_channels = .{ 5, 6, 7 } }
        );
        defer rp.deinit();
        try std.testing.expectEqualSlices(u8, &.{ 5, 6, 7 }, rp.sid_channels);
    }
    // ...but channels next to an .swm stay invalid (either/or)
    try std.testing.expectError(error.ProjectChannelsWithoutSwi, parseInline(gpa,
        \\.{ .swm = "b.swm", .sid_channels = .{ 4 } }
    ));
    try std.testing.expectError(error.ProjectBadChannels, parseInline(gpa,
        \\.{ .it = "a.it", .swi_bank = .{ .{ .data = "00" } }, .sid_channels = .{ 4, 4 } }
    ));
    try std.testing.expectError(error.ProjectNothingReferenced, parseInline(gpa,
        \\.{ .name = "empty" }
    ));
    try std.testing.expectError(error.ProjectBadModel, parseInline(gpa,
        \\.{ .it = "a.it", .sid_model = "6582" }
    ));
}

test "project: save -> load round-trip (what we emit, we accept)" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zon_path = try std.fmt.bufPrint(&pbuf, "{s}/jam.zon", .{dir});

    const body = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/sid-wizard/bass-drum.swi", 4096);
    defer gpa.free(body);
    var bank: [SWI_SLOTS]SwiOut = @splat(.{});
    bank[0] = .{ .body = body, .from = "bass.swi" };
    bank[2] = .{ .body = body, .from = "/abs/lead.swi" };
    try testSave(gpa, zon_path, .{
        .name = "untitled",
        .author = "m64",
        .it = "jam.it",
        .swi_bank = &bank,
        .rig = templateRig(),
    });

    var p = try testLoad(gpa, zon_path);
    defer p.deinit();
    try std.testing.expectEqualStrings("untitled", p.name);
    try std.testing.expectEqualStrings("m64", p.author);
    try std.testing.expectEqualStrings("jam.it", p.it.?);
    try std.testing.expectEqual(SWI_SLOTS, p.swi_bank.len);
    try std.testing.expectEqualStrings("bass.swi", p.swi_bank[0].from);
    try std.testing.expect(p.swi_bank[1].inst.isBlank());
    try std.testing.expectEqualStrings("lead.swi", p.swi_bank[2].from); // no dir part
    try std.testing.expectEqual(@as(usize, 1), p.rig.activeCount());
    try std.testing.expectEqualSlices(u8, &.{ 4, 5, 6 }, &p.rig.chips[0].chans);
    try std.testing.expectEqual(@as(u8, 4), p.rig.it_channels);
}

/// The duet template's rig, as the tests below want it: chip 0 on the
/// old free-form SD05-07 (0-based 4,5,6) under four PCM columns.
fn templateRig() sidrig.Rig {
    var r = sidrig.Rig.init();
    r.it_channels = 4;
    r.chips[0].chans = .{ 4, 5, 6 };
    r.chips[0].model = .mos8580;
    return r;
}

test "project: the room round-trips — and a virgin room writes nothing" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zon_path = try std.fmt.bufPrint(&pbuf, "{s}/mix.zon", .{dir});

    // a dialed room: sum fader armed, chip 2 dialed-but-BYPASSED (the
    // A/B state must survive), one channel EQ, one voice muted
    var room: dsp.Room = .{};
    room.it_sum.fader = .{ .on = true, .db = -3.0 };
    room.chips[1].fader = .{ .on = false, .db = 2.0 };
    room.chan_eq[2] = .{ .on = true, .lo_db = 2, .mid_db = 0, .hi_db = -4 };
    room.master.eq = .{ .on = true, .lo_db = 0, .mid_db = 1, .hi_db = 0 };
    // the dynamics (I.3e): a live comp, a dialed-but-bypassed limiter
    room.comp = .{ .on = true, .thr_db = -20, .ratio = 4, .atk_ms = 3, .rel_ms = 400, .mk_db = 2.5 };
    room.lim = .{ .on = false, .ceil_db = -1.0 };
    try testSave(gpa, zon_path, .{
        .name = "mixed",
        .it = "mix.it",
        .room = room,
        .sid_mute = 0b000_000_010, // chip 1 voice 2
    });
    var p = try testLoad(gpa, zon_path);
    defer p.deinit();
    try std.testing.expectEqual(@as(u32, VERSION), p.version_in);
    try std.testing.expect(p.room.it_sum.fader.on);
    try std.testing.expectEqual(@as(f32, -3.0), p.room.it_sum.fader.db);
    try std.testing.expect(!p.room.chips[1].fader.on); // bypassed…
    try std.testing.expectEqual(@as(f32, 2.0), p.room.chips[1].fader.db); // …but dialed
    try std.testing.expect(p.room.chips[0].virgin());
    try std.testing.expect(p.room.chan_eq[2].on);
    try std.testing.expectEqual(@as(f32, -4.0), p.room.chan_eq[2].hi_db);
    try std.testing.expect(p.room.chan_eq[3].virgin());
    try std.testing.expect(p.room.master.eq.on);
    try std.testing.expect(p.room.comp.on);
    try std.testing.expectEqual(@as(f32, -20.0), p.room.comp.thr_db);
    try std.testing.expectEqual(@as(f32, 4.0), p.room.comp.ratio);
    try std.testing.expectEqual(@as(f32, 2.5), p.room.comp.mk_db);
    try std.testing.expect(!p.room.lim.on); // bypassed…
    try std.testing.expectEqual(@as(f32, -1.0), p.room.lim.ceil_db); // …but dialed
    try std.testing.expectEqual(@as(u16, 0b000_000_010), p.sid_mute);

    // save it back from what load returned: the second file equals the
    // first byte for byte (the resave-losslessness the .zon lives by)
    var pbuf2: [std.fs.max_path_bytes]u8 = undefined;
    const zon2 = try std.fmt.bufPrint(&pbuf2, "{s}/mix2.zon", .{dir});
    try testSave(gpa, zon2, .{
        .name = "mixed",
        .it = "mix.it",
        .room = p.room,
        .sid_mute = p.sid_mute,
    });
    const a = try tmp.dir.readFileAlloc(gpa, "mix.zon", 1 << 16);
    defer gpa.free(a);
    const b = try tmp.dir.readFileAlloc(gpa, "mix2.zon", 1 << 16);
    defer gpa.free(b);
    try std.testing.expectEqualStrings(a, b);

    // a VIRGIN room writes no .mixer block at all
    var pbuf3: [std.fs.max_path_bytes]u8 = undefined;
    const zon3 = try std.fmt.bufPrint(&pbuf3, "{s}/plain.zon", .{dir});
    try testSave(gpa, zon3, .{ .name = "plain", .it = "p.it" });
    const c = try tmp.dir.readFileAlloc(gpa, "plain.zon", 1 << 16);
    defer gpa.free(c);
    try std.testing.expect(std.mem.indexOf(u8, c, "mixer") == null);
    var q = try testLoad(gpa, zon3);
    defer q.deinit();
    try std.testing.expect(q.room.virgin());
    try std.testing.expectEqual(@as(u16, 0), q.sid_mute);
}

// XIII.b+ — THE SYN STRIPS in the file. Same three laws as the room
// above, one strip kind over: what is dialed round-trips, an undialed
// slot writes nothing, and the PAN lives HERE (a mix fact) rather than
// in the `.dust` block beside the slot's arm bit.
test "project: DUST's strips round-trip, and an undialed slot writes nothing" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zon_path = try std.fmt.bufPrint(&pbuf, "{s}/syn.zon", .{dir});

    var room: dsp.Room = .{};
    room.dust[0].fader = .{ .on = true, .db = -4.5 };
    room.dust[0].eq = .{ .on = true, .lo_db = 3, .mid_db = 0, .hi_db = -2 };
    room.dust_pan[0] = -40;
    room.dust[2].fader = .{ .on = false, .db = 1.5 }; // dialed, bypassed
    room.dust_pan[3] = 65; // pan ONLY: still a dialed strip
    room.dust_send[0] = .{ 25, 0, 0, 0 };
    try testSave(gpa, zon_path, .{ .name = "syn", .it = "syn.it", .room = room });

    var p = try testLoad(gpa, zon_path);
    defer p.deinit();
    try std.testing.expect(p.room.dust[0].fader.on);
    try std.testing.expectEqual(@as(f32, -4.5), p.room.dust[0].fader.db);
    try std.testing.expectEqual(@as(f32, -2.0), p.room.dust[0].eq.hi_db);
    try std.testing.expectEqual(@as(i8, -40), p.room.dust_pan[0]);
    try std.testing.expect(!p.room.dust[2].fader.on); // bypassed…
    try std.testing.expectEqual(@as(f32, 1.5), p.room.dust[2].fader.db); // …dialed
    try std.testing.expect(p.room.dust[1].virgin());
    try std.testing.expectEqual(@as(i8, 0), p.room.dust_pan[1]);
    try std.testing.expectEqual(@as(i8, 65), p.room.dust_pan[3]);
    try std.testing.expectEqual(@as(u8, 25), p.room.dust_send[0][0]);

    // resave-losslessness: the second file is the first, byte for byte
    var pbuf2: [std.fs.max_path_bytes]u8 = undefined;
    const zon2 = try std.fmt.bufPrint(&pbuf2, "{s}/syn2.zon", .{dir});
    try testSave(gpa, zon2, .{ .name = "syn", .it = "syn.it", .room = p.room });
    const a = try tmp.dir.readFileAlloc(gpa, "syn.zon", 1 << 16);
    defer gpa.free(a);
    const b = try tmp.dir.readFileAlloc(gpa, "syn2.zon", 1 << 16);
    defer gpa.free(b);
    try std.testing.expectEqualStrings(a, b);
    // slot 2 is in the file (dialed-but-bypassed survives), slot 2's
    // NEIGHBOUR is not — absence IS virgin, the slot law's own spelling
    try std.testing.expect(std.mem.indexOf(u8, a, ".syn = ") != null);
    try std.testing.expect(std.mem.indexOf(u8, a, ".slot = 2") == null);
    try std.testing.expect(std.mem.indexOf(u8, a, ".syn_send = ") != null);
    // ... and a room dialed everywhere EXCEPT DUST writes no `.syn`
    var room2: dsp.Room = .{};
    room2.master.fader = .{ .on = true, .db = 1.0 };
    var pbuf3: [std.fs.max_path_bytes]u8 = undefined;
    const zon3 = try std.fmt.bufPrint(&pbuf3, "{s}/nosyn.zon", .{dir});
    try testSave(gpa, zon3, .{ .name = "nosyn", .it = "n.it", .room = room2 });
    const c = try tmp.dir.readFileAlloc(gpa, "nosyn.zon", 1 << 16);
    defer gpa.free(c);
    try std.testing.expect(std.mem.indexOf(u8, c, ".syn") == null);
}

// XIV.b+ — DUSK's strips in the file (v6): the DUST test's laws one
// bank over, with the pot spelled `.bal` because it IS one (§8).
test "project: DUSK's strips round-trip, and an undialed slot writes nothing" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zon_path = try std.fmt.bufPrint(&pbuf, "{s}/dk.zon", .{dir});

    var room: dsp.Room = .{};
    room.dusk[0].fader = .{ .on = true, .db = -3.0 };
    room.dusk[0].eq = .{ .on = true, .lo_db = 2, .mid_db = 0, .hi_db = 0 };
    room.dusk_bal[0] = -70;
    room.dusk_bal[7] = 70; // bal ONLY on the last slot: still a dialed strip
    room.dusk_send[1] = .{ 0, 30, 0, 0 };
    try testSave(gpa, zon_path, .{ .name = "dk", .it = "dk.it", .room = room });

    var p = try testLoad(gpa, zon_path);
    defer p.deinit();
    try std.testing.expect(p.room.dusk[0].fader.on);
    try std.testing.expectEqual(@as(f32, -3.0), p.room.dusk[0].fader.db);
    try std.testing.expectEqual(@as(f32, 2.0), p.room.dusk[0].eq.lo_db);
    try std.testing.expectEqual(@as(i8, -70), p.room.dusk_bal[0]);
    try std.testing.expectEqual(@as(i8, 70), p.room.dusk_bal[7]);
    try std.testing.expect(p.room.dusk[1].virgin());
    try std.testing.expectEqual(@as(u8, 30), p.room.dusk_send[1][1]);

    // resave-losslessness, byte for byte
    var pbuf2: [std.fs.max_path_bytes]u8 = undefined;
    const zon2 = try std.fmt.bufPrint(&pbuf2, "{s}/dk2.zon", .{dir});
    try testSave(gpa, zon2, .{ .name = "dk", .it = "dk.it", .room = p.room });
    const a = try tmp.dir.readFileAlloc(gpa, "dk.zon", 1 << 16);
    defer gpa.free(a);
    const b = try tmp.dir.readFileAlloc(gpa, "dk2.zon", 1 << 16);
    defer gpa.free(b);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(std.mem.indexOf(u8, a, ".dusk = ") != null);
    try std.testing.expect(std.mem.indexOf(u8, a, ".bal = -70") != null);
    try std.testing.expect(std.mem.indexOf(u8, a, ".dusk_send = ") != null);
    // ... and a room dialed everywhere EXCEPT DUSK writes no `.dusk`
    // inside `.mixer` (the arm block elsewhere still spells `.dusk` —
    // scope the probe to the mixer's text)
    var room2: dsp.Room = .{};
    room2.dust_pan[0] = 10;
    var pbuf3: [std.fs.max_path_bytes]u8 = undefined;
    const zon3 = try std.fmt.bufPrint(&pbuf3, "{s}/nodk.zon", .{dir});
    try testSave(gpa, zon3, .{ .name = "nodk", .it = "n.it", .room = room2 });
    const c = try tmp.dir.readFileAlloc(gpa, "nodk.zon", 1 << 16);
    defer gpa.free(c);
    try std.testing.expect(std.mem.indexOf(u8, c, ".dusk") == null);
}

test "project: reserved-columns save (no swi yet) loads back" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zon_path = try std.fmt.bufPrint(&pbuf, "{s}/t.zon", .{dir});
    try testSave(gpa, zon_path, .{ .name = "untitled", .it = "t.it", .rig = templateRig() });
    var p = try testLoad(gpa, zon_path);
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 1), p.rig.activeCount());
    try std.testing.expectEqual(@as(usize, 0), p.swi_bank.len);
}

// A project written before session 17 has ONE chip spelled as a channel
// list and a model. It must keep opening, land on chip 0 with its
// free-form binding intact, and infer its PCM column count the way the
// CLI does — the columns BELOW the lowest SID channel.
test "project: a v1 file migrates into chip 0, binding and all" {
    const gpa = std.testing.allocator;
    const src =
        \\.{ .version = 1, .name = "old", .it = "a.it",
        \\   .sid_channels = .{ 5, 6, 7 }, .sid_model = "6581" }
    ;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zon_path = try std.fmt.bufPrint(&pbuf, "{s}/v1.zon", .{dir});
    try std.fs.cwd().writeFile(.{ .sub_path = zon_path, .data = src });

    var p = try testLoad(gpa, zon_path);
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 1), p.rig.activeCount());
    try std.testing.expectEqual(@as(?sidrig.Model, .mos6581), p.rig.chips[0].model);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5, 6 }, &p.rig.chips[0].chans);
    try std.testing.expectEqual(@as(u8, 4), p.rig.it_channels); // below SD05
    try std.testing.expectEqual(@as(u64, 0b1110000), p.rig.sdMask());
    // and the v1 fields still read, for the code that has not moved yet
    try std.testing.expectEqualSlices(u8, &.{ 5, 6, 7 }, p.sid_channels);
}

// The v2 shape: several chips, per-chip models and pan, the fixed home.
test "project: a multi-chip rig round-trips with its models and pan" {
    const gpa = std.testing.allocator;
    var r = sidrig.Rig.init();
    r.it_channels = 8;
    r.chips[0].model = .mos8580;
    r.chips[0].pan = -40;
    r.chips[2].model = .mos6581; // chip 2 live, chip 1 PARKED in between
    r.chips[2].pan = 55;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zon_path = try std.fmt.bufPrint(&pbuf, "{s}/rig.zon", .{dir});
    try testSave(gpa, zon_path, .{ .name = "rig", .it = "r.it", .rig = r });

    var p = try testLoad(gpa, zon_path);
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 2), p.rig.activeCount());
    try std.testing.expectEqual(@as(u8, 8), p.rig.it_channels);
    try std.testing.expectEqual(@as(?sidrig.Model, .mos8580), p.rig.chips[0].model);
    try std.testing.expectEqual(@as(?sidrig.Model, null), p.rig.chips[1].model);
    try std.testing.expectEqual(@as(?sidrig.Model, .mos6581), p.rig.chips[2].model);
    try std.testing.expectEqual(@as(i8, -40), p.rig.chips[0].pan);
    try std.testing.expectEqual(@as(i8, 55), p.rig.chips[2].pan);
    // the fixed home survives the trip, and the view still packs the
    // parked chip's gap closed
    try std.testing.expectEqualSlices(u8, &.{ 52, 53, 54 }, &p.rig.chips[0].chans);
    try std.testing.expectEqualSlices(u8, &.{ 58, 59, 60 }, &p.rig.chips[2].chans);
    try std.testing.expectEqual(@as(usize, 14), p.rig.colCount());
    try std.testing.expectEqual(@as(?usize, 11), p.rig.colOf(58));
}

// --resave over a project is the MIGRATION (v1 -> v2 then, v10 -> v11
// now), so it has to be lossless in the directions stringify cannot
// help with: the leading `//` block (the corpus demos explain
// themselves there) and the .comment field, which load() has always
// read and save() used to drop on the floor — every F10 over a
// commented project quietly erased it.
test "project: a round trip keeps the header comment and the .comment" {
    const gpa = std.testing.allocator;
    const src =
        \\// duetracker project — the paragraph that explains it
        \\// second line, kept verbatim
        \\
        \\.{ .version = 1, .name = "old", .comment = "a note to self",
        \\   .it = "a.it",
        \\   .sid_channels = .{ 5, 6, 7 }, .sid_model = "6581" }
    ;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const in_path = try std.fmt.bufPrint(&pbuf, "{s}/in.zon", .{dir});
    try std.fs.cwd().writeFile(.{ .sub_path = in_path, .data = src });

    const head = leadingComment(src);
    try std.testing.expect(std.mem.startsWith(u8, head, "// duetracker"));
    try std.testing.expect(std.mem.endsWith(u8, head, "verbatim\n"));

    var p = try testLoad(gpa, in_path);
    defer p.deinit();
    var obuf: [std.fs.max_path_bytes]u8 = undefined;
    const out_path = try std.fmt.bufPrint(&obuf, "{s}/out.zon", .{dir});
    try testSave(gpa, out_path, .{
        .name = p.name,
        .author = p.author,
        .comment = p.comment,
        .it = p.it, // the SPELLING travels — it is all the reader keeps now
        .rig = p.rig,
        .header = head,
    });

    const written = try std.fs.cwd().readFileAlloc(gpa, out_path, 1 << 20);
    defer gpa.free(written);
    try std.testing.expect(std.mem.startsWith(u8, written, "// duetracker project"));
    try std.testing.expect(std.mem.indexOf(u8, written, "second line, kept verbatim") != null);
    // ... and a v11 write never emits the legacy field, whatever it read
    try std.testing.expect(std.mem.indexOf(u8, written, ".swi =") == null);

    var q = try testLoad(gpa, out_path);
    defer q.deinit();
    try std.testing.expectEqual(@as(u32, VERSION), q.version_in);
    try std.testing.expectEqualStrings("a note to self", q.comment);
    try std.testing.expectEqualStrings("old", q.name);
    // and the rig came across unchanged, free-form binding and all
    try std.testing.expectEqual(@as(?sidrig.Model, .mos6581), q.rig.chips[0].model);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5, 6 }, &q.rig.chips[0].chans);
    try std.testing.expectEqual(@as(u8, 4), q.rig.it_channels);
}

// The CCH-HOP is a per-SONG view preference (session 19): the stride that
// fits a grid follows from how that grid is laid out, so it travels with
// the project — but only when it is not the default.
test "project: the channel hop round-trips, clamps, and stays silent at the default" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/hop.zon", .{dir});

    try testSave(gpa, path, .{ .name = "hop", .it = "h.it", .chan_hop = 3 });
    {
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(@as(u8, 3), p.chan_hop);
    }
    // default: no line in the file, and it reads back as the default
    try testSave(gpa, path, .{ .name = "hop", .it = "h.it" });
    const written = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
    defer gpa.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, ".chan_hop") == null);
    {
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(DEFAULT_CHAN_HOP, p.chan_hop);
    }
    // ... and a DELIBERATE 4 now writes, which it could not while 4 was
    // the default (IX.6 to s177): the stride a song wants is a decision
    // either way
    try std.testing.expect(DEFAULT_CHAN_HOP != 4);
    try testSave(gpa, path, .{ .name = "hop", .it = "h.it", .chan_hop = 4 });
    {
        const w4 = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
        defer gpa.free(w4);
        try std.testing.expect(std.mem.indexOf(u8, w4, ".chan_hop = 4") != null);
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(@as(u8, 4), p.chan_hop);
    }
    // a hand-edited 0 or 200 still opens: a stride is clamped, never a
    // key that does nothing (or that leaves the song in one press)
    try std.fs.cwd().writeFile(.{
        .sub_path = path,
        .data = ".{ .it = \"h.it\", .chan_hop = 0 }",
    });
    {
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(@as(u8, 1), p.chan_hop);
    }
    try std.fs.cwd().writeFile(.{
        .sub_path = path,
        .data = ".{ .it = \"h.it\", .chan_hop = 200 }",
    });
    {
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(MAX_HOP, p.chan_hop);
    }
}

test "project: the sampling knob round-trips, and the default writes nothing" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/q.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setModel(0, .mos8580);
    rig.quality = .resample;
    try testSave(gpa, path, .{ .name = "q", .it = "q.it", .rig = rig });
    {
        const w = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
        defer gpa.free(w);
        try std.testing.expect(std.mem.indexOf(u8, w, ".sid_quality = \"resample\"") != null);
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(sidrig.Quality.resample, p.rig.quality);
    }
    // THE DEFAULT IS SILENT: every .zon written before s64 has no such
    // line, and every one written after it that never touched the switch
    // must still not — that is what keeps the pinned round trips byte-identical
    rig.quality = .interpolate;
    try testSave(gpa, path, .{ .name = "q", .it = "q.it", .rig = rig });
    {
        const w = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
        defer gpa.free(w);
        try std.testing.expect(std.mem.indexOf(u8, w, ".sid_quality") == null);
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(sidrig.Quality.interpolate, p.rig.quality);
    }
    // a file with no knob at all sounds like DUET always has
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = ".{ .it = \"q.it\" }" });
    {
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(sidrig.Quality.interpolate, p.rig.quality);
    }
    // ... and a spelling reSID has no method for is REFUSED at the door,
    // not silently played as something else
    try std.fs.cwd().writeFile(.{
        .sub_path = path,
        .data = ".{ .it = \"q.it\", .sid_quality = \"resample-fast\" }",
    });
    try std.testing.expectError(Error.ProjectBadQuality, testLoad(gpa, path));
}

// XXXV.3b — TIGHT. The word stands in the file only when it is on, so a
// project that never turned it is the file it was, but for the version.
test "project: TIGHT round-trips, EXACT writes nothing, and a v17 file is EXACT" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/t.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setModel(0, .mos8580);
    try std.testing.expectEqual(sidrig.Timing.exact, rig.timing); // never on by itself
    for ([_]sidrig.Timing{ .tight, .exact }) |want| {
        rig.timing = want;
        try testSave(gpa, path, .{ .name = "t", .it = "t.it", .rig = rig });
        const w = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
        defer gpa.free(w);
        try std.testing.expectEqual(want == .tight, std.mem.indexOf(u8, w, ".sid_timing = \"tight\"") != null);
        try std.testing.expectEqual(want == .tight, std.mem.indexOf(u8, w, "sid_timing") != null);
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(want, p.rig.timing);
    }
    // a file from before the switch, opened and saved
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = ".{ .version = 17, .it = \"t.it\", .sids = .{.{ .model = \"8580\" }} }" });
    {
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(sidrig.Timing.exact, p.rig.timing);
        try testSave(gpa, path, .{ .name = "t", .it = "t.it", .rig = p.rig });
        const w = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
        defer gpa.free(w);
        try std.testing.expect(std.mem.indexOf(u8, w, "sid_timing") == null);
    }
    // a word it does not know is refused, not played as one of the two
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = ".{ .it = \"t.it\", .sid_timing = \"tigth\" }" });
    try std.testing.expectError(Error.ProjectBadTiming, testLoad(gpa, path));
}

// XIII.a — the `.dust` block's first form. Three laws in one test:
// BORN UNARMED writes nothing, an armed slot round-trips with its patch
// pointer, and the IT side is clamped under the slots' fixed home the
// way a live chip already clamps it under theirs.
test "project: the DUST block round-trips, and an unarmed rig writes nothing" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/d.zon", .{dir});

    // BORN UNARMED: not one byte about DUST in a project that has none
    var rig = sidrig.Rig.init();
    try testSave(gpa, path, .{ .name = "d", .it = "d.it", .rig = rig });
    {
        const w = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
        defer gpa.free(w);
        try std.testing.expect(std.mem.indexOf(u8, w, ".dust") == null);
    }

    // two slots armed, one of them pointing at D03
    try rig.setDust(0, true);
    try rig.setDust(2, true);
    rig.setDustPatch(2, 2); // 0-based here, D03 on screen
    try testSave(gpa, path, .{ .name = "d", .it = "d.it", .rig = rig });
    const written = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
    defer gpa.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, ".dust") != null);
    {
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(@as(usize, 2), p.rig.dustCount());
        try std.testing.expect(p.rig.dust[0].on);
        try std.testing.expect(!p.rig.dust[1].on); // absence IS parked
        try std.testing.expect(p.rig.dust[2].on);
        try std.testing.expectEqual(@as(u8, 0), p.rig.dust[0].patch);
        try std.testing.expectEqual(@as(u8, 2), p.rig.dust[2].patch);
        // save -> load -> save is byte-identical
        var p2: [std.fs.max_path_bytes]u8 = undefined;
        const path2 = try std.fmt.bufPrint(&p2, "{s}/d2.zon", .{dir});
        try testSave(gpa, path2, .{ .name = "d", .it = "d.it", .rig = p.rig });
        const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
        defer gpa.free(w2);
        try std.testing.expectEqualStrings(written, w2);
    }

    // a hand-edited file that declares both a wide IT side and a slot
    // is CLAMPED onto the rails rather than refused
    try std.fs.cwd().writeFile(.{
        .sub_path = path,
        .data = ".{ .it = \"d.it\", .it_channels = 60, " ++
            ".dust = .{ .slots = .{ .{ .slot = 1 } } } }",
    });
    {
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(@as(u8, sidrig.IT_CAP_DUST), p.rig.it_channels);
        try p.rig.validate();
    }
    // ... and a slot number the format has no room for is REFUSED
    try std.fs.cwd().writeFile(.{
        .sub_path = path,
        .data = ".{ .it = \"d.it\", .dust = .{ .slots = .{ .{ .slot = 9 } } } }",
    });
    try std.testing.expectError(Error.ProjectBadChannels, testLoad(gpa, path));
}

// XIV.a — the `.dusk` block: the DUST block's three laws one bank over,
// plus the K## patch fields' own round trip and load-clamps.
test "project: the DUSK block + K## bank round-trip, unarmed writes nothing" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/k.zon", .{dir});

    // BORN UNARMED: not one byte about DUSK in a project that has none
    var rig = sidrig.Rig.init();
    try testSave(gpa, path, .{ .name = "k", .it = "k.it", .rig = rig });
    {
        const w = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
        defer gpa.free(w);
        try std.testing.expect(std.mem.indexOf(u8, w, ".dusk") == null);
    }

    // three slots armed across the eight, one pointing at K04, and an
    // authored patch in K02
    try rig.setDusk(0, true);
    try rig.setDusk(4, true);
    try rig.setDusk(7, true);
    rig.setDuskPatch(4, 3); // 0-based here, K04 on screen
    var bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch());
    bank[1].setName("GLASS PAD");
    bank[1].sample = 7;
    bank[1].frame_len = 1024;
    bank[1].adsr = 0x28C9;
    bank[1].amp = 48;
    bank[1].morph = 0.25;
    try testSave(gpa, path, .{ .name = "k", .it = "k.it", .rig = rig, .dusk_bank = &bank });
    const written = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
    defer gpa.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, ".dusk") != null);
    {
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(@as(usize, 3), p.rig.duskCount());
        try std.testing.expect(p.rig.dusk[0].on);
        try std.testing.expect(!p.rig.dusk[1].on); // absence IS parked
        try std.testing.expect(p.rig.dusk[4].on);
        try std.testing.expect(p.rig.dusk[7].on);
        try std.testing.expectEqual(@as(u8, 3), p.rig.dusk[4].patch);
        // the bank: K02 carries the hand's work, K01 is blank (absent)
        try std.testing.expectEqual(duskm.PATCHES, p.dusk_bank.len);
        try std.testing.expect(p.dusk_bank[0].isBlank());
        const got = &p.dusk_bank[1];
        try std.testing.expectEqualStrings("GLASS PAD", got.nameTrim());
        try std.testing.expectEqual(@as(u8, 7), got.sample);
        try std.testing.expectEqual(@as(u16, 1024), got.frame_len);
        try std.testing.expectEqual(@as(u16, 0x28C9), got.adsr);
        try std.testing.expectEqual(@as(u8, 48), got.amp);
        try std.testing.expectApproxEqAbs(@as(f32, 0.25), got.morph, 1e-6);
        // save -> load -> save is byte-identical
        var p2buf: [std.fs.max_path_bytes]u8 = undefined;
        const path2 = try std.fmt.bufPrint(&p2buf, "{s}/k2.zon", .{dir});
        try testSave(gpa, path2, .{ .name = "k", .it = "k.it", .rig = p.rig, .dusk_bank = p.dusk_bank });
        const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
        defer gpa.free(w2);
        try std.testing.expectEqualStrings(written, w2);
    }

    // a hand-edited file: the IT side clamps under the DUSK home, and
    // the patch numbers clamp onto their rails rather than being trusted
    try std.fs.cwd().writeFile(.{
        .sub_path = path,
        .data = ".{ .it = \"k.it\", .it_channels = 60, " ++
            ".dusk = .{ .slots = .{ .{ .slot = 1 } }, .patches = .{ " ++
            ".{ .idx = 1, .frame_len = 60000, .amp = 200, .morph = 7.5 } } } }",
    });
    {
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(@as(u8, sidrig.IT_CAP_DUSK), p.rig.it_channels);
        try p.rig.validate();
        try std.testing.expectEqual(duskm.FRAME_LEN_MAX, p.dusk_bank[0].frame_len);
        try std.testing.expectEqual(duskm.AMP_MAX, p.dusk_bank[0].amp);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), p.dusk_bank[0].morph, 1e-6);
    }
    // ... and a slot number the format has no room for is REFUSED
    try std.fs.cwd().writeFile(.{
        .sub_path = path,
        .data = ".{ .it = \"k.it\", .dusk = .{ .slots = .{ .{ .slot = 9 } } } }",
    });
    try std.testing.expectError(Error.ProjectBadChannels, testLoad(gpa, path));
}

// XIV.b — the K## tables + the alias switch: v5's vocabulary under
// v4's three laws (omit-when-virgin, byte round-trip, load-clamped).
test "project: the DUSK tables and alias round-trip, and virgin tables write nothing" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/kt.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setDusk(0, true);
    var bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch());
    // K01: only the NAME moved — the file must carry the patch but NO
    // `.tables` block and no `.alias` line
    bank[0].setName("PLAIN");
    // K02: a morph sweep, a pitch arp, and the raw switch
    bank[1].setName("SWEPT");
    bank[1].alias = .raw;
    bank[1].morph_clock = .{ .len = 2, .rate_mode = .per_tick, .rate = 1, .dir = .pingpong };
    bank[1].morph_steps[0] = .{ .mode = .absolute, .value = 10 };
    bank[1].morph_steps[1] = .{ .mode = .delta, .value = -5 };
    bank[1].pitch_clock = .{ .len = 3, .loop_start = 1, .rate = 800 };
    bank[1].pitch_steps[0] = .{ .mode = .rel_semitone, .value = 0 };
    bank[1].pitch_steps[1] = .{ .mode = .rel_semitone, .value = 12 };
    bank[1].pitch_steps[2] = .{ .mode = .glide_to, .value = -12 };

    try testSave(gpa, path, .{ .name = "kt", .it = "kt.it", .rig = rig, .dusk_bank = &bank });
    const written = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
    defer gpa.free(written);
    // the virgin patch stays quiet about what nobody wrote
    try std.testing.expect(std.mem.indexOf(u8, written, ".version = 18") != null);

    try std.testing.expect(std.mem.indexOf(u8, written, "PLAIN") != null);
    const plain_at = std.mem.indexOf(u8, written, "PLAIN").?;
    const swept_at = std.mem.indexOf(u8, written, "SWEPT").?;
    const between = written[plain_at..swept_at];
    try std.testing.expect(std.mem.indexOf(u8, between, ".tables") == null);
    try std.testing.expect(std.mem.indexOf(u8, between, ".alias") == null);

    var p = try testLoad(gpa, path);
    defer p.deinit();
    const got = &p.dusk_bank[1];
    try std.testing.expectEqual(duskm.Alias.raw, got.alias);
    try std.testing.expectEqual(@as(u8, 2), got.morph_clock.len);
    try std.testing.expectEqual(duskm.ScanDir.pingpong, got.morph_clock.dir);
    try std.testing.expectEqual(duskm.RateMode.per_tick, got.morph_clock.rate_mode);
    try std.testing.expectEqual(duskm.MorphMode.delta, got.morph_steps[1].mode);
    try std.testing.expectEqual(@as(i8, -5), got.morph_steps[1].value);
    try std.testing.expectEqual(@as(u8, 3), got.pitch_clock.len);
    try std.testing.expectEqual(@as(u8, 1), got.pitch_clock.loop_start);
    try std.testing.expectEqual(duskm.PitchMode.glide_to, got.pitch_steps[2].mode);
    try std.testing.expectEqual(@as(i16, -12), got.pitch_steps[2].value);
    try std.testing.expect(p.dusk_bank[0].isBlank() == false); // the name moved
    // save -> load -> save is byte-identical
    var p2buf: [std.fs.max_path_bytes]u8 = undefined;
    const path2 = try std.fmt.bufPrint(&p2buf, "{s}/kt2.zon", .{dir});
    try testSave(gpa, path2, .{ .name = "kt", .it = "kt.it", .rig = p.rig, .dusk_bank = p.dusk_bank });
    const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
    defer gpa.free(w2);
    try std.testing.expectEqualStrings(written, w2);

    // a hand-edited table is CLAMPED onto its rails, never trusted
    try std.fs.cwd().writeFile(.{
        .sub_path = path,
        .data = ".{ .it = \"kt.it\", .dusk = .{ .slots = .{ .{ .slot = 1 } }, .patches = .{ " ++
            ".{ .idx = 1, .tables = .{ .morph = .{ .len = 200, .loop_start = 99, .rate = 1.0e30 } } } } } }",
    });
    var q = try testLoad(gpa, path);
    defer q.deinit();
    try std.testing.expectEqual(@as(u8, duskm.TABLE_LEN), q.dusk_bank[0].morph_clock.len);
    try std.testing.expectEqual(@as(u8, duskm.TABLE_LEN - 1), q.dusk_bank[0].morph_clock.loop_start);
    try std.testing.expect(std.math.isFinite(q.dusk_bank[0].morph_clock.rate));
}

// XIV.c — the filter: v7's vocabulary under the same three laws.
test "project: the DUSK filter base and table round-trip (v7)" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/kf.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setDusk(0, true);
    var bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch());
    // K01: only the name — no `.filter` line, no `.tables` block
    bank[0].setName("DRYONE");
    // K02: a base LP + a cutoff sweep whose step 1 also flips the mode
    bank[1].setName("WETONE");
    bank[1].filter = .{ .cutoff = 0x180, .resonance = 0xC0, .drive = 96, .lp = true };
    bank[1].filter_clock = .{ .len = 2, .rate_mode = .per_row, .rate = 1 };
    bank[1].filter_steps[0] = .{ .cutoff = 0x100, .set_cutoff = true };
    bank[1].filter_steps[1] = .{ .lp = true, .hp = true, .set_mode = true, .res = 0xFF, .set_res = true };

    try testSave(gpa, path, .{ .name = "kf", .it = "kf.it", .rig = rig, .dusk_bank = &bank });
    const written = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
    defer gpa.free(written);
    // the dry patch stays quiet about the filter nobody dialed
    const dry_at = std.mem.indexOf(u8, written, "DRYONE").?;
    const wet_at = std.mem.indexOf(u8, written, "WETONE").?;
    try std.testing.expect(std.mem.indexOf(u8, written[dry_at..wet_at], ".filter") == null);
    try std.testing.expect(std.mem.indexOf(u8, written[wet_at..], ".filter") != null);

    var p = try testLoad(gpa, path);
    defer p.deinit();
    const got = &p.dusk_bank[1];
    try std.testing.expectEqual(@as(u16, 0x180), got.filter.cutoff);
    try std.testing.expectEqual(@as(u8, 0xC0), got.filter.resonance);
    try std.testing.expectEqual(@as(u8, 96), got.filter.drive);
    try std.testing.expect(got.filter.lp and !got.filter.bp and !got.filter.hp);
    try std.testing.expectEqual(@as(u8, 2), got.filter_clock.len);
    try std.testing.expectEqual(duskm.RateMode.per_row, got.filter_clock.rate_mode);
    try std.testing.expect(got.filter_steps[0].set_cutoff and !got.filter_steps[0].set_mode);
    try std.testing.expectEqual(@as(u16, 0x100), got.filter_steps[0].cutoff);
    try std.testing.expect(got.filter_steps[1].set_mode and got.filter_steps[1].lp and got.filter_steps[1].hp);
    try std.testing.expectEqual(@as(u8, 0xFF), got.filter_steps[1].res); // self-osc survives the disk
    // save -> load -> save is byte-identical
    var p2buf: [std.fs.max_path_bytes]u8 = undefined;
    const path2 = try std.fmt.bufPrint(&p2buf, "{s}/kf2.zon", .{dir});
    try testSave(gpa, path2, .{ .name = "kf", .it = "kf.it", .rig = p.rig, .dusk_bank = p.dusk_bank });
    const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
    defer gpa.free(w2);
    try std.testing.expectEqualStrings(written, w2);

    // a hand-edited filter is CLAMPED onto the register rails
    try std.fs.cwd().writeFile(.{
        .sub_path = path,
        .data = ".{ .it = \"kf.it\", .dusk = .{ .slots = .{ .{ .slot = 1 } }, .patches = .{ " ++
            ".{ .idx = 1, .filter = .{ .cutoff = 60000, .res = 99, .lp = true }, " ++
            ".tables = .{ .filter = .{ .len = 1, .steps = .{ .{ .cutoff = 60000, .set_cutoff = true } } } } } } } }",
    });
    var q = try testLoad(gpa, path);
    defer q.deinit();
    try std.testing.expectEqual(duskm.FILTER_CUTOFF_MAX, q.dusk_bank[0].filter.cutoff);
    // res is the FULL BYTE (B14): 99 is a legal value, not an overflow —
    // the u8 on disk is its own rail
    try std.testing.expectEqual(@as(u8, 99), q.dusk_bank[0].filter.resonance);
    try std.testing.expectEqual(duskm.FILTER_CUTOFF_MAX, q.dusk_bank[0].filter_steps[0].cutoff);
}

test "project: the DUSK mod matrix and amp_src round-trip (v8)" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/km.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setDusk(0, true);
    var bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch());
    // K01: only a name — no `.mod` block, no `.amp_src` line at all
    bank[0].setName("QUIETONE");
    // K02: an LFO into the morph, envelope D (c/d EXIST here, ruling 6)
    // owning the amp, and the accent route on the DRIVE (m64's s96 ask)
    bank[1].setName("MOVING");
    bank[1].amp_src = .env_d;
    bank[1].lfos[0] = .{ .shape = .sine, .rate = 0.4, .fade_ms = 250, .depth = 80 };
    bank[1].mod_envs[3] = .{ .attack_ms = 5, .decay_ms = 900, .sustain = 30, .release_ms = 400 };
    bank[1].routes[0] = .{ .src = .lfo_a, .dst = .morph, .amount = 40 };
    bank[1].routes[7] = .{ .src = .velocity, .dst = .drive, .amount = 191, .curve = .exp };

    try testSave(gpa, path, .{ .name = "km", .it = "km.it", .rig = rig, .dusk_bank = &bank });
    const written = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
    defer gpa.free(written);
    // omit-when-virgin: the quiet patch says nothing about the matrix
    const quiet_at = std.mem.indexOf(u8, written, "QUIETONE").?;
    const moving_at = std.mem.indexOf(u8, written, "MOVING").?;
    try std.testing.expect(std.mem.indexOf(u8, written[quiet_at..moving_at], ".mod") == null);
    try std.testing.expect(std.mem.indexOf(u8, written[quiet_at..moving_at], ".amp_src") == null);
    try std.testing.expect(std.mem.indexOf(u8, written[moving_at..], ".amp_src = .env_d") != null);
    // enums travel BY NAME (A21): the file is readable prose
    try std.testing.expect(std.mem.indexOf(u8, written[moving_at..], ".src = .velocity") != null);
    try std.testing.expect(std.mem.indexOf(u8, written[moving_at..], ".dst = .drive") != null);

    var p = try testLoad(gpa, path);
    defer p.deinit();
    const got = &p.dusk_bank[1];
    try std.testing.expectEqual(duskm.AmpSrc.env_d, got.amp_src);
    try std.testing.expectEqual(duskm.LfoShape.sine, got.lfos[0].shape);
    try std.testing.expectEqual(@as(u16, 250), got.lfos[0].fade_ms);
    try std.testing.expectEqual(@as(i8, 80), got.lfos[0].depth);
    try std.testing.expectEqual(@as(u16, 900), got.mod_envs[3].decay_ms);
    try std.testing.expectEqual(@as(u8, 30), got.mod_envs[3].sustain);
    try std.testing.expectEqual(duskm.ModDest.morph, got.routes[0].dst);
    try std.testing.expectEqual(@as(i16, 40), got.routes[0].amount);
    try std.testing.expectEqual(duskm.ModSource.velocity, got.routes[7].src);
    try std.testing.expectEqual(duskm.ModDest.drive, got.routes[7].dst);
    try std.testing.expectEqual(duskm.RouteCurve.exp, got.routes[7].curve);
    // save -> load -> save is byte-identical
    var p2buf: [std.fs.max_path_bytes]u8 = undefined;
    const path2 = try std.fmt.bufPrint(&p2buf, "{s}/km2.zon", .{dir});
    try testSave(gpa, path2, .{ .name = "km", .it = "km.it", .rig = p.rig, .dusk_bank = p.dusk_bank });
    const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
    defer gpa.free(w2);
    try std.testing.expectEqualStrings(written, w2);

    // a hand-edited route lands on the DESTINATION's own rail, and an
    // out-of-range index is dropped rather than trusted
    try std.fs.cwd().writeFile(.{
        .sub_path = path,
        .data = ".{ .it = \"km.it\", .dusk = .{ .slots = .{ .{ .slot = 1 } }, .patches = .{ " ++
            ".{ .idx = 1, .mod = .{ .routes = .{ " ++
            ".{ .idx = 1, .src = .note, .dst = .pitch, .amount = 30000 }, " ++
            ".{ .idx = 9, .src = .lfo_a, .dst = .cutoff, .amount = 5 } } } } } } }",
    });
    var q = try testLoad(gpa, path);
    defer q.deinit();
    try std.testing.expectEqual(@as(i16, 9600), q.dusk_bank[0].routes[0].amount); // the cents rail
    try std.testing.expectEqual(duskm.ModDest.none, q.dusk_bank[0].routes[7].dst); // idx 9 dropped
}

test "project: the DUSK voice grid round-trips (v9), a one-voice patch writes none" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/kp.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setDusk(0, true);
    var bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch());
    // K01: a name and nothing of the grid — no `.voices` line at all
    bank[0].setName("ONEVOICE");
    // K02: the whole grid dialed — a strummed wide minor7 chord
    bank[1].setName("POLY");
    bank[1].voices = 4;
    bank[1].interval = .{ 0, 3, 7, 10, 0, 0, 0, 0 };
    bank[1].detune = .{ 0, -5, 5, -11, 18, -27, 27, -36 };
    bank[1].strum_ms = 35;
    bank[1].width = 64;
    bank[1].phase = .aligned;

    try testSave(gpa, path, .{ .name = "kp", .it = "kp.it", .rig = rig, .dusk_bank = &bank });
    const written = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
    defer gpa.free(written);
    // omit-when-virgin: the one-voice patch says nothing of the grid
    const one_at = std.mem.indexOf(u8, written, "ONEVOICE").?;
    const poly_at = std.mem.indexOf(u8, written, "POLY").?;
    try std.testing.expect(std.mem.indexOf(u8, written[one_at..poly_at], ".voices") == null);
    try std.testing.expect(std.mem.indexOf(u8, written[one_at..poly_at], ".width") == null);
    try std.testing.expect(std.mem.indexOf(u8, written[poly_at..], ".voices = 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, written[poly_at..], ".phase = .aligned") != null);

    var p = try testLoad(gpa, path);
    defer p.deinit();
    try std.testing.expectEqual(@as(u8, 1), p.dusk_bank[0].voices);
    const got = &p.dusk_bank[1];
    try std.testing.expectEqual(@as(u8, 4), got.voices);
    try std.testing.expectEqual(@as(i8, 10), got.interval[3]);
    try std.testing.expectEqual(@as(i8, -11), got.detune[3]);
    try std.testing.expectEqual(@as(u16, 35), got.strum_ms);
    try std.testing.expectEqual(@as(u8, 64), got.width);
    try std.testing.expectEqual(duskm.PhaseMode.aligned, got.phase);
    // save -> load -> save is byte-identical
    var p2buf: [std.fs.max_path_bytes]u8 = undefined;
    const path2 = try std.fmt.bufPrint(&p2buf, "{s}/kp2.zon", .{dir});
    try testSave(gpa, path2, .{ .name = "kp", .it = "kp.it", .rig = p.rig, .dusk_bank = p.dusk_bank });
    const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
    defer gpa.free(w2);
    try std.testing.expectEqualStrings(written, w2);

    // hand-authored garbage lands on the rails: voices clamps to 8,
    // an interval to +-36, the strum to 500, the width to 64
    try std.fs.cwd().writeFile(.{
        .sub_path = path,
        .data = ".{ .it = \"kp.it\", .dusk = .{ .slots = .{ .{ .slot = 1 } }, .patches = .{ " ++
            ".{ .idx = 1, .voices = 99, .interval = .{ 90, -90, 0, 0, 0, 0, 0, 0 }, " ++
            ".strum_ms = 9999, .width = 200 } } } }",
    });
    var q = try testLoad(gpa, path);
    defer q.deinit();
    try std.testing.expectEqual(@as(u8, duskm.MAX_VOICES), q.dusk_bank[0].voices);
    try std.testing.expectEqual(duskm.CHORD_MAX, q.dusk_bank[0].interval[0]);
    try std.testing.expectEqual(-duskm.CHORD_MAX, q.dusk_bank[0].interval[1]);
    try std.testing.expectEqual(duskm.STRUM_MAX_MS, q.dusk_bank[0].strum_ms);
    try std.testing.expectEqual(duskm.WIDTH_MAX, q.dusk_bank[0].width);
}

// XIV.f — THE DIALECT's bindings on disk: the untouched velocity
// binding and unbound macros write NOTHING, a dialed set round-trips
// to the byte, and a hand-written range lands clamped on its
// destination's rail.
test "project: the DUSK dialect bindings round-trip (v10), untouched ones write none" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    var p2buf: [std.fs.max_path_bytes]u8 = undefined;
    const path1 = try std.fmt.bufPrint(&pbuf, "{s}/kd.zon", .{dir});
    const path2 = try std.fmt.bufPrint(&p2buf, "{s}/kd2.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setDusk(0, true);
    var bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch());
    // K01: a name only — no `.vel`, no `.macros`, no `.amp_trig` line
    bank[0].setName("QUIET");
    // K02: the dialect dialed — a re-pointed velocity, two macros, zero trig
    bank[1].setName("SPEAKS");
    bank[1].vel = .{ .dest = .cutoff, .min = -600, .max = 0 };
    bank[1].macros[0] = .{ .dest = .morph, .min = 0, .max = 100 };
    bank[1].macros[0].setLabel("SWEEP");
    bank[1].macros[15] = .{ .dest = .drive, .min = 16, .max = 200, .curve = .exp };
    bank[1].amp_trig = .zero;

    try testSave(gpa, path1, .{ .name = "kd", .it = "kd.it", .rig = rig, .dusk_bank = &bank });
    const written = try std.fs.cwd().readFileAlloc(gpa, path1, 1 << 20);
    defer gpa.free(written);
    const quiet_at = std.mem.indexOf(u8, written, "QUIET").?;
    const speaks_at = std.mem.indexOf(u8, written, "SPEAKS").?;
    try std.testing.expect(std.mem.indexOf(u8, written[quiet_at..speaks_at], ".vel") == null);
    try std.testing.expect(std.mem.indexOf(u8, written[quiet_at..speaks_at], ".macros") == null);
    try std.testing.expect(std.mem.indexOf(u8, written[quiet_at..speaks_at], ".amp_trig") == null);
    // enums travel BY NAME (A21): the file is readable prose
    try std.testing.expect(std.mem.indexOf(u8, written[speaks_at..], ".dest = .cutoff") != null);
    try std.testing.expect(std.mem.indexOf(u8, written[speaks_at..], "SWEEP") != null);
    try std.testing.expect(std.mem.indexOf(u8, written[speaks_at..], ".amp_trig = .zero") != null);

    var p = try testLoad(gpa, path1);
    defer p.deinit();
    try std.testing.expect(std.meta.eql(p.dusk_bank[0].vel, duskm.defaultVelBind()));
    const got = &p.dusk_bank[1];
    try std.testing.expectEqual(duskm.ModDest.cutoff, got.vel.dest);
    try std.testing.expectEqual(@as(i16, -600), got.vel.min);
    try std.testing.expectEqualStrings("SWEEP", got.macros[0].labelTrim());
    try std.testing.expectEqual(duskm.ModDest.drive, got.macros[15].dest);
    try std.testing.expectEqual(duskm.BindCurve.exp, got.macros[15].curve);
    try std.testing.expectEqual(duskm.AmpTrig.zero, got.amp_trig);
    // save -> load -> save is byte-identical
    try testSave(gpa, path2, .{ .name = "kd", .it = "kd.it", .rig = p.rig, .dusk_bank = p.dusk_bank });
    const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
    defer gpa.free(w2);
    try std.testing.expectEqualStrings(written, w2);

    // a hand-written range lands clamped on its destination's rail
    try std.fs.cwd().writeFile(.{
        .sub_path = path1,
        .data = ".{ .it = \"kd.it\", .dusk = .{ .slots = .{ .{ .slot = 1 } }, .patches = .{ " ++
            ".{ .idx = 1, .vel = .{ .dest = .pitch, .min = -30000, .max = 30000 }, " ++
            ".macros = .{ .{ .idx = 99, .dest = .amp, .max = 64 } } } } } }",
    });
    var q = try testLoad(gpa, path1);
    defer q.deinit();
    try std.testing.expectEqual(@as(i16, -9600), q.dusk_bank[0].vel.min);
    try std.testing.expectEqual(@as(i16, 9600), q.dusk_bank[0].vel.max);
    // idx 99 is out of the sixteen: dropped, not wrapped
    for (q.dusk_bank[0].macros) |b| try std.testing.expect(b.dest == .none);
}

// XV (m64's ruling, s109) — THE CHIP IS THE SLOT'S. It round-trips on
// the slot row, it is written only when it is not the 6581 default (so
// every project saved before s109 re-reads byte for byte), and a `.model`
// left inside an old D## patch block is read and DROPPED.
test "project: a DUST slot's chip round-trips; a patch's old one is ignored" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/m.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setDust(0, true); // 6581, the fresh default
    try rig.setDust(2, true);
    rig.dust[2].model = .mos8580;
    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    try testSave(gpa, path, .{ .name = "m", .it = "m.it", .rig = rig, .dust_bank = &bank });
    {
        const w = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
        defer gpa.free(w);
        // exactly ONE model spelling: the default is silence, as ever
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, w, ".model = \"8580\""));
        try std.testing.expect(std.mem.indexOf(u8, w, "\"6581\"") == null);
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(sidrig.Model.mos6581, p.rig.dust[0].model);
        try std.testing.expectEqual(sidrig.Model.mos8580, p.rig.dust[2].model);
    }

    // a pre-s109 file: the chip sat inside the D## block. It parses (the
    // reader ignores unknown and vestigial fields alike) and lands
    // NOWHERE — the slot keeps its own default, which is what that file
    // played on anyway, because nothing ever read the patch's copy.
    const old =
        \\.{
        \\    .version = 10,
        \\    .name = "old",
        \\    .it = "old.it",
        \\    .dust = .{
        \\        .slots = .{ .{ .slot = 1, .patch = 2 } },
        \\        .patches = .{ .{ .idx = 2, .name = "WAS 8580", .model = "8580" } },
        \\    },
        \\}
    ;
    const opath = try std.fmt.bufPrint(&pbuf, "{s}/old.zon", .{dir});
    try std.fs.cwd().writeFile(.{ .sub_path = opath, .data = old });
    var q = try testLoad(gpa, opath);
    defer q.deinit();
    try std.testing.expect(q.rig.dust[0].on);
    try std.testing.expectEqual(sidrig.Model.mos6581, q.rig.dust[0].model);
    // the patch itself still loaded — only its chip went
    try std.testing.expectEqual(dustm.PATCHES, q.dust_bank.len);
    try std.testing.expectEqualStrings("WAS 8580", q.dust_bank[1].nameTrim());
}

// XIII.b — THE BANK. The same three laws one level down: a bank of
// untouched patches writes nothing (a blank D## IS the default patch),
// an authored one round-trips to the byte, and a hand-edited file is
// clamped onto the rails rather than trusted.
test "project: the DUST patch bank round-trips, and blank patches write nothing" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/b.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setDust(0, true);
    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());

    // a bank nobody has touched: the slots go in the file, the patches
    // do not — 32 untouched patches say exactly what absence says
    try testSave(gpa, path, .{ .name = "b", .it = "b.it", .rig = rig, .dust_bank = &bank });
    {
        const w = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
        defer gpa.free(w);
        try std.testing.expect(std.mem.indexOf(u8, w, ".slots") != null);
        try std.testing.expect(std.mem.indexOf(u8, w, ".patches") == null);
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expectEqual(@as(usize, 0), p.dust_bank.len);
    }

    // ... and now author one: a name, a voice knob, and a wave table
    // with a loop and a rate
    bank[1].setName("PULSE CHATTER");
    bank[1].pw[0] = 0x800;
    bank[1].wave_clock = .{ .len = 3, .loop_start = 1, .rate_mode = .per_tick, .rate = 2 };
    bank[1].wave[0] = .{ .hold = false, .ctrl = 0x41 };
    bank[1].wave[1] = .{ .hold = false, .ctrl = 0x21 };
    bank[1].wave[2] = .{ .hold = false, .ctrl = 0x40 };
    bank[1].pitch_clock = .{ .len = 2, .dir = .pingpong };
    bank[1].pitch[1] = .{ .mode = .rel_semitone, .value = 7 };
    try testSave(gpa, path, .{ .name = "b", .it = "b.it", .rig = rig, .dust_bank = &bank });
    const written = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
    defer gpa.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, "PULSE CHATTER") != null);
    // ONE patch, not thirty-two: absence IS the default
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, ".idx ="));
    // ... and only the two tables that hold something
    try std.testing.expect(std.mem.indexOf(u8, written, ".pulse") == null);

    var p = try testLoad(gpa, path);
    defer p.deinit();
    try std.testing.expectEqual(dustm.PATCHES, p.dust_bank.len);
    const got = &p.dust_bank[1];
    try std.testing.expectEqualStrings("PULSE CHATTER", got.nameTrim());
    try std.testing.expectEqual(@as(u16, 0x800), got.pw[0]);
    try std.testing.expectEqual(@as(u8, 3), got.wave_clock.len);
    try std.testing.expectEqual(@as(u8, 1), got.wave_clock.loop_start);
    try std.testing.expectEqual(dustm.RateMode.per_tick, got.wave_clock.rate_mode);
    try std.testing.expectEqual(@as(f32, 2), got.wave_clock.rate);
    try std.testing.expectEqual(@as(u8, 0x41), got.wave[0].ctrl);
    try std.testing.expect(!got.wave[0].hold);
    try std.testing.expect(got.wave[3].hold); // past the end: still blank
    try std.testing.expectEqual(dustm.ScanDir.pingpong, got.pitch_clock.dir);
    try std.testing.expectEqual(@as(i16, 7), got.pitch[1].value);
    // D01 was never touched, so it IS the default patch
    try std.testing.expect(p.dust_bank[0].isBlank());

    // save -> load -> save is byte-identical
    var p2buf: [std.fs.max_path_bytes]u8 = undefined;
    const path2 = try std.fmt.bufPrint(&p2buf, "{s}/b2.zon", .{dir});
    try testSave(gpa, path2, .{
        .name = "b",
        .it = "b.it",
        .rig = p.rig,
        .dust_bank = p.dust_bank,
    });
    const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
    defer gpa.free(w2);
    try std.testing.expectEqualStrings(written, w2);

    // A TABLE SHORTENED TO AUDITION MUST NOT LOSE ITS TAIL (§6.2): the
    // rows past `len` keep their data through a save
    var short = bank;
    short[1].wave_clock.len = 1;
    try testSave(gpa, path2, .{ .name = "b", .it = "b.it", .rig = rig, .dust_bank = &short });
    {
        var p3 = try testLoad(gpa, path2);
        defer p3.deinit();
        try std.testing.expectEqual(@as(u8, 1), p3.dust_bank[1].wave_clock.len);
        try std.testing.expectEqual(@as(u8, 0x40), p3.dust_bank[1].wave[2].ctrl);
    }

    // a hand-edited file is CLAMPED, never trusted: a length past the
    // table, a cutoff past 11 bits, a control clock out of its rails
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = 
        \\.{ .it = "b.it", .dust = .{ .slots = .{ .{ .slot = 1 } }, .patches = .{
        \\  .{ .idx = 1, .control_hz = 9000, .volume = 200,
        \\     .filter = .{ .cutoff = 9999, .res = 99 },
        \\     .tables = .{ .wave = .{ .len = 200, .phase = .{ 99, 0, 0 } } } },
        \\  .{ .idx = 99 } } } }
    });
    {
        var p4 = try testLoad(gpa, path);
        defer p4.deinit();
        const q = &p4.dust_bank[0];
        try std.testing.expectEqual(@as(u16, 4000), q.control_hz);
        try std.testing.expectEqual(@as(u4, 15), q.volume);
        try std.testing.expectEqual(@as(u16, 2047), q.filter_base.cutoff);
        try std.testing.expectEqual(@as(u4, 15), q.filter_base.resonance);
        try std.testing.expectEqual(@as(u8, dustm.TABLE_LEN), q.wave_clock.len);
        try std.testing.expectEqual(@as(u8, dustm.TABLE_LEN - 1), q.wave_clock.phase[0]);
    }
}

test "project: DUST's MODULATION round-trips, and a still patch writes none" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/m.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setDust(0, true);
    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());

    // a patch with a name but no modulation writes no `.mod` block:
    // BORN STILL is what absence means (XIII.c)
    bank[0].setName("QUIET");
    try testSave(gpa, path, .{ .name = "m", .it = "m.it", .rig = rig, .dust_bank = &bank });
    {
        const w = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
        defer gpa.free(w);
        try std.testing.expect(std.mem.indexOf(u8, w, ".mod") == null);
    }

    // ... and now dial one of each: an LFO, an envelope, two routes
    bank[0].lfos[1] = .{
        .shape = .s_and_h,
        .rate_mode = .per_row,
        .rate = 2,
        .phase = 0x40,
        .retrig = .free,
        .quantize = 8,
        .fade_ms = 250,
        .depth = -60,
    };
    bank[0].mod_envs[0] = .{
        .delay_ms = 10,
        .attack_ms = 200,
        .decay_ms = 400,
        .sustain = 30,
        .release_ms = 600,
        .curve = .exp,
        .loop = true,
    };
    bank[0].routes[0] = .{ .src = .lfo_b, .dst = .pw_all, .amount = 800, .curve = .bipolar };
    bank[0].routes[3] = .{ .src = .env_a, .dst = .detune_all, .amount = -150 };
    try testSave(gpa, path, .{ .name = "m", .it = "m.it", .rig = rig, .dust_bank = &bank });
    const written = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
    defer gpa.free(written);
    // SPARSE: one LFO of four, one envelope of two, two routes of eight
    try std.testing.expect(std.mem.indexOf(u8, written, ".s_and_h") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, ".pw_all") != null);
    // the patch's own, plus one LFO, one envelope and two routes
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, written, ".idx ="));

    var p = try testLoad(gpa, path);
    defer p.deinit();
    const got = &p.dust_bank[0];
    try std.testing.expectEqual(dustm.LfoShape.s_and_h, got.lfos[1].shape);
    try std.testing.expectEqual(dustm.RateMode.per_row, got.lfos[1].rate_mode);
    try std.testing.expectEqual(@as(u8, 0x40), got.lfos[1].phase);
    try std.testing.expectEqual(dustm.LfoRetrig.free, got.lfos[1].retrig);
    try std.testing.expectEqual(@as(i8, -60), got.lfos[1].depth);
    try std.testing.expectEqual(dustm.LfoShape.off, got.lfos[0].shape); // untouched
    try std.testing.expectEqual(@as(u16, 400), got.mod_envs[0].decay_ms);
    try std.testing.expectEqual(dustm.Curve.exp, got.mod_envs[0].curve);
    try std.testing.expect(got.mod_envs[0].loop);
    try std.testing.expectEqual(dustm.ModDest.pw_all, got.routes[0].dst);
    try std.testing.expectEqual(@as(i16, 800), got.routes[0].amount);
    try std.testing.expectEqual(dustm.RouteCurve.bipolar, got.routes[0].curve);
    try std.testing.expectEqual(@as(i16, -150), got.routes[3].amount);
    try std.testing.expectEqual(dustm.ModDest.none, got.routes[1].dst); // ... and the gap

    // save -> load -> save is byte-identical
    var p2buf: [std.fs.max_path_bytes]u8 = undefined;
    const path2 = try std.fmt.bufPrint(&p2buf, "{s}/m2.zon", .{dir});
    try testSave(gpa, path2, .{
        .name = "m",
        .it = "m.it",
        .rig = p.rig,
        .dust_bank = p.dust_bank,
    });
    const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
    defer gpa.free(w2);
    try std.testing.expectEqualStrings(written, w2);

    // a hand-written file is CLAMPED: an amount past its destination's
    // own rail, a depth past 100 %, a sustain past 100
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = 
        \\.{ .it = "m.it", .dust = .{ .slots = .{ .{ .slot = 1 } }, .patches = .{
        \\  .{ .idx = 1, .mod = .{
        \\     .lfos = .{ .{ .idx = 1, .shape = .tri, .depth = 120 } },
        \\     .envs = .{ .{ .idx = 1, .sustain = 200 } },
        \\     .routes = .{ .{ .idx = 1, .dst = .resonance, .amount = 9000 },
        \\                  .{ .idx = 9, .dst = .cutoff, .amount = 1 } } } } } } }
    });
    {
        var p3 = try testLoad(gpa, path);
        defer p3.deinit();
        const q = &p3.dust_bank[0];
        try std.testing.expectEqual(@as(i8, 100), q.lfos[0].depth);
        try std.testing.expectEqual(@as(u8, 100), q.mod_envs[0].sustain);
        try std.testing.expectEqual(@as(i16, 15), q.routes[0].amount); // resonance is a nibble
    }
}

test "project: an empty comment and an empty rig write nothing at all" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/plain.zon", .{dir});
    try testSave(gpa, path, .{ .name = "plain", .it = "p.it" });
    const written = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
    defer gpa.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, ".comment") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, ".sids") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, ".it_channels") == null);
}

test "project: a chipless project can declare its own IT CHANNELS (IX.1)" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/wide.zon", .{dir});

    // no chips, but a width the song itself would NOT answer with: the
    // field used to be dropped on the floor whenever the rig was empty,
    // so a pure-IT project could never remember how wide it was.
    var r = sidrig.Rig.init();
    r.it_channels = 24;
    try testSave(gpa, path, .{ .name = "wide", .it = "w.it", .rig = r, .declare_it_channels = true });
    {
        const written = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
        defer gpa.free(written);
        try std.testing.expect(std.mem.indexOf(u8, written, ".it_channels = 24") != null);
        try std.testing.expect(std.mem.indexOf(u8, written, ".sids") == null);
    }
    // ... and it comes back declared, so the loader hands it through
    // instead of letting the caller measure the song (IX.1)
    {
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expect(p.it_channels_declared);
        try std.testing.expectEqual(@as(u8, 24), p.rig.it_channels);
    }
    // the same rig with the flag down writes nothing and loads
    // UNDECLARED — which is what tells the caller to measure
    try testSave(gpa, path, .{ .name = "wide", .it = "w.it", .rig = r });
    {
        const written = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
        defer gpa.free(written);
        try std.testing.expect(std.mem.indexOf(u8, written, ".it_channels") == null);
    }
    {
        var p = try testLoad(gpa, path);
        defer p.deinit();
        try std.testing.expect(!p.it_channels_declared);
    }
}

test "project: the session chord table round-trips — empty writes nothing" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir.realpathAlloc(gpa, ".") catch unreachable;
    defer gpa.free(root);
    const p1 = std.fs.path.join(gpa, &.{ root, "c.zon" }) catch unreachable;
    defer gpa.free(p1);
    const p2 = std.fs.path.join(gpa, &.{ root, "c2.zon" }) catch unreachable;
    defer gpa.free(p2);
    const p3 = std.fs.path.join(gpa, &.{ root, "cv.zon" }) catch unreachable;
    defer gpa.free(p3);

    // chord 1 = [0C 10] RET · chord 2 = [] LOOP (chordedit's own fixture)
    const table = [_]u8{ 0x0C, 0x10, 0x7E, 0x7F };
    try testSave(gpa, p1, .{ .name = "c", .it = "song.it", .chords = &table });
    var pr = try testLoad(gpa, p1);
    defer pr.deinit();
    try std.testing.expectEqual(@as(usize, 4), pr.chords_len);
    try std.testing.expectEqualSlices(u8, &table, pr.chords[0..pr.chords_len]);

    // save -> load -> save = byte identity (the bounce block's bar)
    try testSave(gpa, p2, .{ .name = "c", .it = pr.it.?, .chords = pr.chords[0..pr.chords_len] });
    const a = std.fs.cwd().readFileAlloc(gpa, p1, 1 << 20) catch unreachable;
    defer gpa.free(a);
    const b = std.fs.cwd().readFileAlloc(gpa, p2, 1 << 20) catch unreachable;
    defer gpa.free(b);
    try std.testing.expectEqualStrings(a, b);

    // an empty table writes NO key at all
    try testSave(gpa, p3, .{ .name = "cv", .it = "song.it" });
    const v = std.fs.cwd().readFileAlloc(gpa, p3, 1 << 20) catch unreachable;
    defer gpa.free(v);
    try std.testing.expect(std.mem.indexOf(u8, v, "chords") == null);
}

test "project: the bounce block round-trips — and a virgin one writes nothing" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = tmp.dir.realpathAlloc(gpa, ".") catch unreachable;
    defer gpa.free(root);
    const p1 = std.fs.path.join(gpa, &.{ root, "b.zon" }) catch unreachable;
    defer gpa.free(p1);
    const p2 = std.fs.path.join(gpa, &.{ root, "b2.zon" }) catch unreachable;
    defer gpa.free(p2);
    const p3 = std.fs.path.join(gpa, &.{ root, "v.zon" }) catch unreachable;
    defer gpa.free(p3);

    var cfg = ExportCfg{ .seconds = 204, .fade = 5, .float32 = true, .write = 2 };
    cfg.stems[0] = 1;
    cfg.stems[1] = 4;
    cfg.stems_len = 2;
    try testSave(gpa, p1, .{ .name = "b", .it = "song.it", .bounce = cfg });
    var pr = try testLoad(gpa, p1);
    defer pr.deinit();
    try std.testing.expectEqual(@as(u32, 204), pr.bounce.seconds);
    try std.testing.expectEqual(@as(u32, 5), pr.bounce.fade);
    try std.testing.expect(!pr.bounce.bare);
    try std.testing.expect(pr.bounce.float32);
    try std.testing.expectEqual(@as(u8, 2), pr.bounce.write);
    try std.testing.expectEqual(@as(u8, 2), pr.bounce.stems_len);
    try std.testing.expectEqual(@as(u8, 1), pr.bounce.stems[0]);
    try std.testing.expectEqual(@as(u8, 4), pr.bounce.stems[1]);

    // save -> load -> save = byte identity (the mixer block's own bar)
    try testSave(gpa, p2, .{ .name = "b", .it = pr.it.?, .bounce = pr.bounce });
    const a = std.fs.cwd().readFileAlloc(gpa, p1, 1 << 20) catch unreachable;
    defer gpa.free(a);
    const b = std.fs.cwd().readFileAlloc(gpa, p2, 1 << 20) catch unreachable;
    defer gpa.free(b);
    try std.testing.expectEqualStrings(a, b);

    // a virgin bounce writes NO key at all
    try testSave(gpa, p3, .{ .name = "v", .it = "song.it" });
    const v = std.fs.cwd().readFileAlloc(gpa, p3, 1 << 20) catch unreachable;
    defer gpa.free(v);
    try std.testing.expect(std.mem.indexOf(u8, v, "bounce") == null);
}

test "project: hand-authored bounce garbage lands on the rails" {
    const gpa = std.testing.allocator;
    var p = try parseInline(gpa,
        \\.{
        \\    .name = "clamp",
        \\    .it = "x.it",
        \\    .bounce = .{
        \\        .seconds = 999999,
        \\        .fade = 99,
        \\        .write = 9,
        \\        .stems = .{ 0, 7, 200 },
        \\    },
        \\}
    );
    defer p.deinit();
    try std.testing.expectEqual(@as(u32, 99 * 60 + 59), p.bounce.seconds);
    try std.testing.expectEqual(@as(u32, 30), p.bounce.fade);
    try std.testing.expectEqual(@as(u8, 2), p.bounce.write);
    // 0 and 200 are not strips; only the 7 survives
    try std.testing.expectEqual(@as(u8, 1), p.bounce.stems_len);
    try std.testing.expectEqual(@as(u8, 7), p.bounce.stems[0]);
}

test "project: XIII.d's TOPOLOGY round-trips, and a unison patch writes none" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "{s}/m.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setDust(0, true);
    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());

    // BORN AS XIII.c LEFT IT: a patch nobody has re-shaped writes not
    // one topology line, so a file from the letter before opens as the
    // file it was
    bank[0].setName("PLAIN");
    try testSave(gpa, path, .{ .name = "m", .it = "m.it", .rig = rig, .dust_bank = &bank });
    {
        const w = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
        defer gpa.free(w);
        try std.testing.expect(std.mem.indexOf(u8, w, "voice_mode") == null);
        try std.testing.expect(std.mem.indexOf(u8, w, "grain") == null);
        try std.testing.expect(std.mem.indexOf(u8, w, "chord") == null);
    }

    // ... and now every one of them, dialed
    bank[0].voice_mode = .chord;
    bank[0].chord = .{ 0, 4, 7 };
    bank[0].gate_source = .grain;
    bank[0].grain_hz = 72.5;
    bank[0].grain_adsr = 0x0130;
    bank[0].hard_restart = .full;
    bank[0].hr_ms = 12;
    bank[0].strum_ms = 40;
    bank[0].grain_spread = 33;
    try testSave(gpa, path, .{ .name = "m", .it = "m.it", .rig = rig, .dust_bank = &bank });
    const written = try std.fs.cwd().readFileAlloc(gpa, path, 1 << 20);
    defer gpa.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, ".voice_mode = .chord") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, ".gate_source = .grain") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, ".hard_restart = .full") != null);

    var p = try testLoad(gpa, path);
    defer p.deinit();
    const got = &p.dust_bank[0];
    try std.testing.expectEqual(dustm.VoiceMode.chord, got.voice_mode);
    try std.testing.expectEqual([3]i8{ 0, 4, 7 }, got.chord);
    try std.testing.expectEqual(dustm.GateSource.grain, got.gate_source);
    try std.testing.expectEqual(@as(f32, 72.5), got.grain_hz);
    try std.testing.expectEqual(@as(u16, 0x0130), got.grain_adsr);
    try std.testing.expectEqual(dustm.HardRestart.full, got.hard_restart);
    try std.testing.expectEqual(@as(u16, 12), got.hr_ms);
    try std.testing.expectEqual(@as(u16, 40), got.strum_ms);
    try std.testing.expectEqual(@as(u8, 33), got.grain_spread);

    // save -> load -> save is byte-identical
    var p2buf: [std.fs.max_path_bytes]u8 = undefined;
    const path2 = try std.fmt.bufPrint(&p2buf, "{s}/m2.zon", .{dir});
    try testSave(gpa, path2, .{
        .name = "m",
        .it = "m.it",
        .rig = p.rig,
        .dust_bank = p.dust_bank,
    });
    const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
    defer gpa.free(w2);
    try std.testing.expectEqualStrings(written, w2);

    // a hand-written file is CLAMPED onto the rails the editor uses: an
    // interval past three octaves, a strum past half a second, a grain
    // rate past the engine's own ceiling
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = 
        \\.{ .it = "m.it", .dust = .{ .slots = .{ .{ .slot = 1 } }, .patches = .{
        \\  .{ .idx = 1, .chord = .{ 99, -99, 0 }, .strum_ms = 9000,
        \\     .grain_hz = 4.0e3, .hr_ms = 9000, .grain_spread = 200 } } } }
    });
    {
        var p3 = try testLoad(gpa, path);
        defer p3.deinit();
        const q = &p3.dust_bank[0];
        try std.testing.expectEqual(dustm.CHORD_MAX, q.chord[0]);
        try std.testing.expectEqual(-dustm.CHORD_MAX, q.chord[1]);
        try std.testing.expectEqual(dustm.STRUM_MAX_MS, q.strum_ms);
        try std.testing.expectEqual(dustm.GRAIN_MAX_HZ, q.grain_hz);
        try std.testing.expectEqual(dustm.HR_MAX_MS, q.hr_ms);
        try std.testing.expectEqual(@as(u8, 100), q.grain_spread);
    }
}

test "project: XIII.e++'s AMP ENVELOPE round-trips, and .chip writes nothing" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var fpbuf: [std.fs.max_path_bytes]u8 = undefined;
    const fpath = try std.fmt.bufPrint(&fpbuf, "{s}/m.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setDust(0, true);
    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());

    // `.chip` is the default: a patch that never picked an envelope
    // writes not one amp_src line, so every pre-§8j file reads back as
    // the file it was
    bank[0].setName("PLAIN");
    try testSave(gpa, fpath, .{ .name = "m", .it = "m.it", .rig = rig, .dust_bank = &bank });
    {
        const w = try std.fs.cwd().readFileAlloc(gpa, fpath, 1 << 20);
        defer gpa.free(w);
        try std.testing.expect(std.mem.indexOf(u8, w, "amp_src") == null);
        try std.testing.expect(std.mem.indexOf(u8, w, "amp_trig") == null);
    }

    // ... and dialed, both travel by NAME
    bank[0].amp_src = .env_a;
    bank[0].amp_trig = .zero;
    try testSave(gpa, fpath, .{ .name = "m", .it = "m.it", .rig = rig, .dust_bank = &bank });
    const written = try std.fs.cwd().readFileAlloc(gpa, fpath, 1 << 20);
    defer gpa.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, ".amp_src = .env_a") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, ".amp_trig = .zero") != null);

    var p = try testLoad(gpa, fpath);
    defer p.deinit();
    try std.testing.expectEqual(dustm.AmpSrc.env_a, p.dust_bank[0].amp_src);
    try std.testing.expectEqual(dustm.AmpTrig.zero, p.dust_bank[0].amp_trig);

    // save -> load -> save is byte-identical
    var p2buf: [std.fs.max_path_bytes]u8 = undefined;
    const path2 = try std.fmt.bufPrint(&p2buf, "{s}/m2.zon", .{dir});
    try testSave(gpa, path2, .{
        .name = "m",
        .it = "m.it",
        .rig = p.rig,
        .dust_bank = p.dust_bank,
    });
    const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
    defer gpa.free(w2);
    try std.testing.expectEqualStrings(written, w2);
}

test "project: XIII.f — a too-new file refuses BY VERSION, whatever vocabulary it carries" {
    const gpa = std.testing.allocator;
    // THE TRAP (GOTCHAS § the .zon): an unknown enum literal is a hard
    // parse error, so without the pre-scan this file would die as a
    // syntax accident before the version check ran. With it, the
    // version says the true reason FIRST — the reader half of the
    // engine-version discipline: a future DUET bumps `.version` when
    // it writes vocabulary we cannot parse, and we refuse the file AS
    // a newer file, in words.
    // (the version in the file is VERSION + 1, spelled out — bump it
    // when VERSION moves, or this test rots into testing nothing)
    try std.testing.expectError(error.ProjectVersionTooNew, parseInline(gpa,
        \\.{
        \\    .version = 19,
        \\    .it = "x.it",
        \\    .dust = .{ .patches = .{.{ .idx = 1, .amp_src = .env_from_the_future }} },
        \\}
    ));
    try std.testing.expect(std.mem.indexOf(u8, test_diag.note(), "newer DUET") != null);
    try std.testing.expect(std.mem.indexOf(u8, test_diag.note(), "v18") != null);

    // vocabulary alone — the file that slips through without a bump —
    // still refuses, and the note NAMES the literal: never a shrug
    try std.testing.expectError(error.ProjectParse, parseInline(gpa,
        \\.{
        \\    .version = 3,
        \\    .it = "x.it",
        \\    .dust = .{ .patches = .{.{ .idx = 1, .amp_src = .env_from_the_future }} },
        \\}
    ));
    try std.testing.expect(std.mem.indexOf(u8, test_diag.note(), "env_from_the_future") != null);

    // a load that succeeds clears the note
    var p = try parseInline(gpa,
        \\.{ .version = 3, .it = "x.it" }
    );
    p.deinit();
    try std.testing.expectEqual(@as(usize, 0), test_diag.note().len);
}

test "project: XIV.g — a foreign K## engine byte travels byte-verbatim" {
    // XIII.f's pin, one bank over: LEFT ALONE means a v2 DUSK patch
    // survives a v1 build's save byte for byte — the belt for a file
    // that arrives without the version bump the DISCIPLINE demands.
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var fpbuf: [std.fs.max_path_bytes]u8 = undefined;
    const fpath = try std.fmt.bufPrint(&fpbuf, "{s}/k.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setDusk(0, true);
    var bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch());
    bank[0].engine = 2; // a patch from a DUSK we have not written yet
    bank[0].setName("FROM THE FUTURE");
    try testSave(gpa, fpath, .{ .name = "k", .it = "k.it", .rig = rig, .dusk_bank = &bank });
    const written = try std.fs.cwd().readFileAlloc(gpa, fpath, 1 << 20);
    defer gpa.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, ".engine = 2") != null);

    var p = try testLoad(gpa, fpath);
    defer p.deinit();
    try std.testing.expectEqual(@as(u8, 2), p.dusk_bank[0].engine);

    var p2buf: [std.fs.max_path_bytes]u8 = undefined;
    const path2 = try std.fmt.bufPrint(&p2buf, "{s}/k2.zon", .{dir});
    try testSave(gpa, path2, .{
        .name = "k",
        .it = "k.it",
        .rig = p.rig,
        .dusk_bank = p.dusk_bank,
    });
    const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
    defer gpa.free(w2);
    try std.testing.expectEqualStrings(written, w2);
}

test "project: XIII.f — a foreign engine byte travels byte-verbatim" {
    // The write half of `an unknown engine byte plays nothing at all`
    // (dust.zig): LEFT ALONE means the byte goes back out exactly as it
    // came in, so a v2 patch survives a v1 build's save — minus fields
    // v1 never parsed, which is why the DISCIPLINE makes a v2-writing
    // build bump `.version` (then a v1 build refuses the whole file and
    // never gets to half-keep it; this path is the belt for the file
    // that arrives unbumped anyway).
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var fpbuf: [std.fs.max_path_bytes]u8 = undefined;
    const fpath = try std.fmt.bufPrint(&fpbuf, "{s}/m.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setDust(0, true);
    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    bank[0].engine = 3; // a patch from a DUST we have not written yet (2 is FM, s173)
    bank[0].setName("FROM THE FUTURE");
    try testSave(gpa, fpath, .{ .name = "m", .it = "m.it", .rig = rig, .dust_bank = &bank });
    const written = try std.fs.cwd().readFileAlloc(gpa, fpath, 1 << 20);
    defer gpa.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, ".engine = 3") != null);

    var p = try testLoad(gpa, fpath);
    defer p.deinit();
    try std.testing.expectEqual(@as(u8, 3), p.dust_bank[0].engine);

    // save -> load -> save is byte-identical: the byte neither migrates
    // nor vanishes on a build that does not know it
    var p2buf: [std.fs.max_path_bytes]u8 = undefined;
    const path2 = try std.fmt.bufPrint(&p2buf, "{s}/m2.zon", .{dir});
    try testSave(gpa, path2, .{
        .name = "m",
        .it = "m.it",
        .rig = p.rig,
        .dust_bank = p.dust_bank,
    });
    const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
    defer gpa.free(w2);
    try std.testing.expectEqualStrings(written, w2);
}

test "v13: DUST's FM section round-trips, stamps engine 2, and a patch without it writes none" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var fpbuf: [std.fs.max_path_bytes]u8 = undefined;
    const fpath = try std.fmt.bufPrint(&fpbuf, "{s}/fm.zon", .{dir});

    var rig = sidrig.Rig.init();
    try rig.setDust(0, true);
    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    bank[0].setName("PLAIN");
    bank[0].pw[0] = 1000;
    bank[1].setName("BELL");
    bank[1].fm.on = true;
    bank[1].fm.setAlgo(.digital);
    bank[1].fm.ops[1] = .{ .wave = .tri, .ratio = 3.5, .detune = -7, .env = .{ 0, 900, 0, 300 } };
    bank[1].fm.fb[1] = 0.8;
    bank[1].fm.carrier = 2;
    bank[1].fm.floor = .reflect;
    try testSave(gpa, fpath, .{ .name = "fm", .it = "fm.it", .rig = rig, .dust_bank = &bank });
    const written = try std.fs.cwd().readFileAlloc(gpa, fpath, 1 << 20);
    defer gpa.free(written);
    // only the FM patch carries the section, and only it is engine 2
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, ".fm ="));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, ".engine = 2"));
    try std.testing.expect(std.mem.indexOf(u8, written, ".version = 18") != null);

    var p = try testLoad(gpa, fpath);
    defer p.deinit();
    try std.testing.expect(std.meta.eql(bank[1].fm, p.dust_bank[1].fm));
    try std.testing.expectEqual(dustm.ENGINE_DUST_V2, p.dust_bank[1].engine);
    try std.testing.expect(std.meta.eql(dustm.FmPatch{}, p.dust_bank[0].fm));
    try std.testing.expectEqual(dustm.ENGINE_DUST_V1, p.dust_bank[0].engine);

    // FM switched off again writes v1 and no section
    var b2 = bank;
    b2[1].fm = .{};
    const path2 = try std.fmt.bufPrint(&fpbuf, "{s}/fm2.zon", .{dir});
    try testSave(gpa, path2, .{ .name = "fm", .it = "fm.it", .rig = rig, .dust_bank = &b2 });
    const w2 = try std.fs.cwd().readFileAlloc(gpa, path2, 1 << 20);
    defer gpa.free(w2);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, w2, ".fm ="));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, w2, ".engine = 2"));
}

test "v14/v16: a route and a binding into DUST's FM round-trip by name" {
    const gpa = std.testing.allocator;
    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    bank[0].fm.on = true;
    bank[0].routes[0] = .{ .src = .lfo_a, .dst = .fm_link_2, .amount = -250 };
    bank[0].macros[3] = .{ .dest = .fm_ratio_4, .min = 0, .max = 10 };
    // v16's three ride the same road
    bank[0].routes[1] = .{ .src = .lfo_b, .dst = .fm_carrier, .amount = 50 };
    bank[0].macros[4] = .{ .dest = .fm_pw_amt, .min = 0, .max = 800 };
    bank[0].macros[5] = .{ .dest = .fm_cut_amt, .min = -400, .max = 0 };
    var rig = sidrig.Rig.init();
    try rig.setDust(0, true);
    const v = try serialize(gpa, .{ .name = "fmd", .it = "fmd.it", .rig = rig, .dust_bank = &bank });
    defer gpa.free(v);
    try std.testing.expect(std.mem.indexOf(u8, v, ".version = 18") != null);
    try std.testing.expect(std.mem.indexOf(u8, v, ".fm_link_2") != null);
    try std.testing.expect(std.mem.indexOf(u8, v, ".fm_ratio_4") != null);
    const vz = try gpa.dupeZ(u8, v);
    defer gpa.free(vz);
    var p = try parse(gpa, vz, &test_diag);
    defer p.deinit();
    try std.testing.expect(std.meta.eql(bank[0].routes[0], p.dust_bank[0].routes[0]));
    try std.testing.expectEqual(dustm.ModDest.fm_ratio_4, p.dust_bank[0].macros[3].dest);
    try std.testing.expectEqual(@as(i16, 10), p.dust_bank[0].macros[3].max);
    try std.testing.expect(std.meta.eql(bank[0].routes[1], p.dust_bank[0].routes[1]));
    try std.testing.expectEqual(dustm.ModDest.fm_pw_amt, p.dust_bank[0].macros[4].dest);
    try std.testing.expectEqual(dustm.ModDest.fm_cut_amt, p.dust_bank[0].macros[5].dest);
}

test "v15: the FM section's SID IN row round-trips, and an untouched one writes nothing" {
    const gpa = std.testing.allocator;
    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    bank[0].fm.on = true;
    bank[0].fm.pw_src = .sid;
    bank[0].fm.pw_amt = -1500;
    bank[0].fm.cut_src = .op3;
    bank[0].fm.cut_amt = 400;
    bank[0].fm.sync_src = .op2;
    bank[1].fm.on = true; // FM on, the row untouched
    var rig = sidrig.Rig.init();
    try rig.setDust(0, true);
    const v = try serialize(gpa, .{ .name = "sidin", .it = "s.it", .rig = rig, .dust_bank = &bank });
    defer gpa.free(v);
    try std.testing.expect(std.mem.indexOf(u8, v, ".version = 18") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, v, ".sync_src"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, v, ".pw_src"));
    const vz = try gpa.dupeZ(u8, v);
    defer gpa.free(vz);
    var p = try parse(gpa, vz, &test_diag);
    defer p.deinit();
    try std.testing.expect(std.meta.eql(bank[0].fm, p.dust_bank[0].fm));
    try std.testing.expect(std.meta.eql(bank[1].fm, p.dust_bank[1].fm));
}

test "v17: RETRIG - a v16 file reads GATE and is saved without the word, a new FM section says NOTE" {
    const gpa = std.testing.allocator;
    var old = try parseInline(gpa,
        \\.{
        \\    .version = 16,
        \\    .it = "x.it",
        \\    .dust = .{ .patches = .{.{ .idx = 1, .engine = 2, .fm = .{ .on = true, .algo = .digital } }} },
        \\}
    );
    defer old.deinit();
    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    bank[0] = old.dust_bank[0];
    try std.testing.expect(bank[0].fm.on);
    try std.testing.expectEqual(dustm.FmRetrig.gate, bank[0].fm.retrig);
    var rig = sidrig.Rig.init();
    try rig.setDust(0, true);
    const v = try serialize(gpa, .{ .name = "r", .it = "r.it", .rig = rig, .dust_bank = &bank });
    defer gpa.free(v);
    try std.testing.expect(std.mem.indexOf(u8, v, ".fm =") != null);
    try std.testing.expect(std.mem.indexOf(u8, v, ".retrig") == null);

    bank[1].fm.setOn(true); // FM switched on in a fresh patch
    const w = try serialize(gpa, .{ .name = "r", .it = "r.it", .rig = rig, .dust_bank = &bank });
    defer gpa.free(w);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, w, ".retrig = .note"));
    const wz = try gpa.dupeZ(u8, w);
    defer gpa.free(wz);
    var p = try parse(gpa, wz, &test_diag);
    defer p.deinit();
    try std.testing.expect(std.meta.eql(bank[0].fm, p.dust_bank[0].fm));
    try std.testing.expect(std.meta.eql(bank[1].fm, p.dust_bank[1].fm));
}

test "v12: the markers round-trip, the grid's numbers on disk, a table absent writes nothing" {
    const gpa = std.testing.allocator;
    const table = [_]events.Marker{
        .{ .pattern = 2, .row = 16, .chan = 3, .value = 512 },
        .{ .pattern = 0, .row = 0, .chan = 0, .value = 0 },
        .{ .pattern = 5, .row = 255, .chan = 63, .value = 65535 },
    };
    const v = try serialize(gpa, .{ .name = "sync", .it = "song.it", .markers = &table });
    defer gpa.free(v);
    try std.testing.expect(std.mem.indexOf(u8, v, ".version = 18") != null);
    try std.testing.expect(std.mem.indexOf(u8, v, ".markers = .{") != null);
    try std.testing.expect(std.mem.indexOf(u8, v, ".chan = 4") != null); // 1-based on disk
    try std.testing.expect(std.mem.indexOf(u8, v, ".value = 512") != null);
    var pr = try parse(gpa, v, null);
    defer pr.deinit();
    try std.testing.expectEqual(@as(usize, 3), pr.markers.len);
    try std.testing.expectEqual(table[0], pr.markers[0]);
    try std.testing.expectEqual(table[2], pr.markers[2]);
    // no markers: no table in the file at all
    const w = try serialize(gpa, .{ .name = "quiet", .it = "song.it" });
    defer gpa.free(w);
    try std.testing.expect(std.mem.indexOf(u8, w, "markers") == null);
    // load-clamp: a channel past 64 and a pattern past 200 are skipped
    const bad =
        \\.{ .version = 12, .it = "a.it", .markers = .{ .{ .chan = 65, .row = 1 }, .{ .pattern = 200 }, .{ .pattern = 1, .row = 2, .chan = 1, .value = 9 } } }
    ;
    var pb = try parse(gpa, bad, null);
    defer pb.deinit();
    try std.testing.expectEqual(@as(usize, 1), pb.markers.len);
    try std.testing.expectEqual(@as(u16, 9), pb.markers[0].value);
    try std.testing.expectEqual(@as(u8, 0), pb.markers[0].chan);
}
