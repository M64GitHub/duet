//! DUSK's K## patch faces (block XIV) — the movy-free reducer behind
//! the rack's sixth section, dustedit's mold one bank over: state
//! lives with the caller (hud.State embeds an Editor), stores are
//! pure, and the unit tests run from the player test root.
//!
//! XIV.a shipped the VOICE face; XIV.b made TABLES real — the MORPH
//! and PITCH tables through XIII.b's scan-engine idiom (same clocks,
//! same directions, same entry gestures), plus the `alias` switch on
//! the VOICE face. XIV.c landed THE FILTER: the third table column
//! (cutoff/res/mode, DUST's filter-cell idiom minus the route the SVF
//! has no use for) and the FILTER BASE row on the VOICE face. XIV.d
//! landed THE MOD MATRIX — XIII.c's stacked page one bank over: four
//! LFOs, FOUR envelopes (c and d exist here, ruling 6), eight routes
//! on DUSK's own enums, plus AMP SRC on the VOICE face (§9 — an
//! envelope as the VCA, and then the nibble row dims). XIV.f made
//! MACRO real (the last card): the seventeen bindings, plus AMP TRIG
//! on the VOICE face (B7 — the glide's re-gate answer). All four
//! faces are whole:
//!
//!   VOICE   name · SAMPLE/FRAME/MORPH/ALIAS · the amp ADSR (the s92
//!           digit idiom) + AMP SRC + AMP TRIG · LEVEL · the FILTER
//!           base · the voice grid
//!   TABLES  MORPH + PITCH + FILTER live (per-NOTE-INSTANCE scanners)
//!   MOD     LFO A-D · ENV A-D · ROUTE 1-8, the RESOLUTION panel pinned
//!   MACRO   VEL + M01..M10 (hex): label · dest · min · max · curve,
//!           the NOW column reading the column's own state live
//!
//! THE SLOT SELECTOR IS THE JAM (the §6.1 law, one bank over): the
//! strip row wears `K01  DUSK ◀ n/8 ▶`, a cursor stop of its own, and
//! the jam always sounds the selected slot.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const screens = @import("screens.zig"); // XXXI: THE BOTTOM ROW's verbs and hint
const signed = @import("signed.zig"); // `-12`, the minus first (XXXV.3)
const dusk = duet.sid.dusk;
const dustedit = @import("dustedit.zig"); // convertRate — the unit changes, the speed does not

pub const Patch = dusk.Patch;
pub const Table = dusk.Table;

// ---------------------------------------------------------------- faces

pub const Face = enum {
    voice,
    tables,
    mod,
    macro,

    pub fn label(self: Face) []const u8 {
        return switch (self) {
            .voice => "VOICE",
            .tables => "TABLES",
            .mod => "MOD",
            .macro => "MACRO",
        };
    }
};

pub const N_FACES: usize = @typeInfo(Face).@"enum".fields.len;

// --------------------------------------------------------- the VOICE face

pub const Field = enum {
    name,
    /// S## the oscillator reads; $00 = the BUILT-IN morph table
    sample,
    frame_len,
    /// the morph position, a PERCENT across the frame axis (a quantity
    /// reads decimal — the s48 rule; the morph TABLE speaks the same
    /// percent, so the knob and the steps agree)
    morph,
    // the amp ADSR — the s92 digit idiom from birth: four one-nibble
    // cursor stops drawn as one contiguous register (`00F6`)
    atk,
    dec,
    sus,
    rel,
    /// LEVEL 0..64 (XIII.e+'s law) — the patch's own ramped gain
    amp,
    /// XIV.b — clean follows the pitch into the mips; raw reads the
    /// unfiltered frames on purpose
    alias,
    // XIV.c — the filter a note starts from. APPENDED (the undo-ordinal
    // law, dustedit's own comment): `du_field` records address a field
    // by its enum ordinal, so the existing ones keep their numbers.
    cutoff,
    res,
    lp,
    bp,
    hp,
    /// B14 — the oscillator's gain INTO the filter (64 = unity): low
    /// lets a self-oscillating whistle sing true, high is the squelch
    drive,
    /// XIV.d (§9) — who shapes the note: the SID nibbles, or one of
    /// the four envelopes as a VCA. APPENDED (the undo-ordinal law).
    amp_src,
    // XIV.e — THE VOICE GRID (§8's second half): the count, the rake,
    // the spread, the start phase, then eight interval and eight
    // detune cells (DUST's chord/det idiom, more rows). APPENDED.
    voices,
    strum,
    width,
    phase,
    int1,
    int2,
    int3,
    int4,
    int5,
    int6,
    int7,
    int8,
    det1,
    det2,
    det3,
    det4,
    det5,
    det6,
    det7,
    det8,
    /// XIV.f (B7) — what a `Gxx` that CONTINUES a released instance
    /// does to the amp: `keep` resumes from where the release stands,
    /// `zero` re-articulates. APPENDED (the undo-ordinal law).
    amp_trig,

    /// The envelope nibble a digit field addresses: 0 A .. 3 R.
    pub fn adsrNib(self: Field) ?u2 {
        return switch (self) {
            .atk => 0,
            .dec => 1,
            .sus => 2,
            .rel => 3,
            else => null,
        };
    }

    /// The grid voice a per-voice field addresses, 0-based (DUST's
    /// own helper, more rows).
    pub fn voice(self: Field) ?usize {
        return switch (self) {
            .int1, .det1 => 0,
            .int2, .det2 => 1,
            .int3, .det3 => 2,
            .int4, .det4 => 3,
            .int5, .det5 => 4,
            .int6, .det6 => 5,
            .int7, .det7 => 6,
            .int8, .det8 => 7,
            else => null,
        };
    }
};

/// How a field takes input (dustedit's kinds, the ones these faces
/// need). `.cycle` is a value whose label IS its state: a digit picks,
/// SHIFT+arrows walk it (the s59 form-kit kind); `.flag` is a switch
/// ('0'/'1' set it, a nudge toggles); `.rate` is the LFO's f32 clock
/// (decimal, unit-clamped); `.sdec` a signed decimal ('-' flips).
pub const Kind = enum { text, hex, dec, cycle, flag, rate, sdec };

pub const Slot = struct {
    f: Field,
    row: u8,
    col: u8,
    kind: Kind,
    min: i32 = 0,
    max: i32 = 0,
    nibbles: u8 = 2,
    coarse: i32 = 16,
};

/// The VOICE grid, in reading order. COLUMNS COUNT IN EIGHTS (the s92
/// rule) so the ADSR's four digit stops stay nearer their own row's
/// neighbours than the next band's.
pub const FIELDS = [_]Slot{
    .{ .f = .name, .row = 0, .col = 0, .kind = .text },

    // WHAT THE OSCILLATOR READS: the S## address (hex — an address),
    // the frame length and the morph knob (quantities — decimal), and
    // the alias switch (XIV.b).
    .{ .f = .sample, .row = 1, .col = 0, .kind = .hex, .max = 255, .nibbles = 2, .coarse = 4 },
    .{ .f = .frame_len, .row = 1, .col = 8, .kind = .dec, .min = dusk.FRAME_LEN_MIN, .max = dusk.FRAME_LEN_MAX, .coarse = 256 },
    .{ .f = .morph, .row = 1, .col = 16, .kind = .dec, .max = 100, .coarse = 10 },
    .{ .f = .alias, .row = 1, .col = 24, .kind = .cycle, .max = 1, .coarse = 1 },

    // THE AMP ADSR (m64's s93 ruling: DUST's cool ADSR, in software) —
    // four one-nibble stops, drawn contiguous, beside the LEVEL — and
    // XIV.d's AMP SRC (§9): pick an envelope and the nibbles dim.
    .{ .f = .atk, .row = 2, .col = 0, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .dec, .row = 2, .col = 1, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .sus, .row = 2, .col = 2, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .rel, .row = 2, .col = 3, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .amp, .row = 2, .col = 8, .kind = .dec, .max = dusk.AMP_MAX, .coarse = 8 },
    .{ .f = .amp_src, .row = 2, .col = 16, .kind = .cycle, .max = 4, .coarse = 1 },
    // XIV.f — the glide's re-gate answer, beside the SRC it retriggers
    .{ .f = .amp_trig, .row = 2, .col = 24, .kind = .cycle, .max = 1, .coarse = 1 },

    // XIV.c — THE FILTER BASE (DUST's row 10, minus the route): the
    // cutoff a note starts from, its resonance, and the three output
    // bits. No bit on = the SVF stands aside — the row's own honesty
    // dims cutoff and res while nothing can engage.
    .{ .f = .cutoff, .row = 3, .col = 0, .kind = .hex, .max = dusk.FILTER_CUTOFF_MAX, .nibbles = 3, .coarse = 128 },
    .{ .f = .res, .row = 3, .col = 8, .kind = .hex, .max = dusk.FILTER_RES_MAX, .nibbles = 2, .coarse = 16 },
    .{ .f = .lp, .row = 3, .col = 16, .kind = .flag, .max = 1 },
    .{ .f = .bp, .row = 3, .col = 24, .kind = .flag, .max = 1 },
    .{ .f = .hp, .row = 3, .col = 32, .kind = .flag, .max = 1 },
    // B14 — a gain is a QUANTITY (decimal, 64 = unity), beside the
    // outputs it feeds
    .{ .f = .drive, .row = 3, .col = 40, .kind = .dec, .max = dusk.DRIVE_MAX, .coarse = 16 },

    // XIV.e — THE VOICE GRID: the count (a quantity), the strum in ms,
    // the width across the slot's own field, the start-phase switch —
    // then the eight-cell interval and detune rows (DUST's chord/det
    // units and coarse steps, more columns).
    .{ .f = .voices, .row = 4, .col = 0, .kind = .dec, .min = 1, .max = @intCast(dusk.MAX_VOICES), .coarse = 1 },
    .{ .f = .strum, .row = 4, .col = 8, .kind = .dec, .max = dusk.STRUM_MAX_MS, .coarse = 10 },
    .{ .f = .width, .row = 4, .col = 16, .kind = .dec, .max = dusk.WIDTH_MAX, .coarse = 8 },
    .{ .f = .phase, .row = 4, .col = 24, .kind = .cycle, .max = 1, .coarse = 1 },
    .{ .f = .int1, .row = 5, .col = 0, .kind = .sdec, .min = -dusk.CHORD_MAX, .max = dusk.CHORD_MAX, .coarse = 12 },
    .{ .f = .int2, .row = 5, .col = 8, .kind = .sdec, .min = -dusk.CHORD_MAX, .max = dusk.CHORD_MAX, .coarse = 12 },
    .{ .f = .int3, .row = 5, .col = 16, .kind = .sdec, .min = -dusk.CHORD_MAX, .max = dusk.CHORD_MAX, .coarse = 12 },
    .{ .f = .int4, .row = 5, .col = 24, .kind = .sdec, .min = -dusk.CHORD_MAX, .max = dusk.CHORD_MAX, .coarse = 12 },
    .{ .f = .int5, .row = 5, .col = 32, .kind = .sdec, .min = -dusk.CHORD_MAX, .max = dusk.CHORD_MAX, .coarse = 12 },
    .{ .f = .int6, .row = 5, .col = 40, .kind = .sdec, .min = -dusk.CHORD_MAX, .max = dusk.CHORD_MAX, .coarse = 12 },
    .{ .f = .int7, .row = 5, .col = 48, .kind = .sdec, .min = -dusk.CHORD_MAX, .max = dusk.CHORD_MAX, .coarse = 12 },
    .{ .f = .int8, .row = 5, .col = 56, .kind = .sdec, .min = -dusk.CHORD_MAX, .max = dusk.CHORD_MAX, .coarse = 12 },
    .{ .f = .det1, .row = 6, .col = 0, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },
    .{ .f = .det2, .row = 6, .col = 8, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },
    .{ .f = .det3, .row = 6, .col = 16, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },
    .{ .f = .det4, .row = 6, .col = 24, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },
    .{ .f = .det5, .row = 6, .col = 32, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },
    .{ .f = .det6, .row = 6, .col = 40, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },
    .{ .f = .det7, .row = 6, .col = 48, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },
    .{ .f = .det8, .row = 6, .col = 56, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },
};

/// XIV.e's dimming honesty: at ONE voice the strum has nothing to
/// stagger, the width nothing to spread, the phase nothing to scatter
/// — the fields stay editable, the grey says they gate nothing yet.
pub fn polyDim(p: *const Patch) bool {
    return p.voices <= 1;
}

/// ... and a grid cell past the VOICES count reaches nothing (yet):
/// its numbers wait for the count to grow over them.
pub fn voiceCellDim(p: *const Patch, f: Field) bool {
    const vi = f.voice() orelse return false;
    return vi >= @max(p.voices, 1);
}

/// Can the SVF ever engage on this patch as dialed? — a base output
/// bit, or a filter-table step that could switch one on. The VOICE
/// face dims cutoff/res while this is false (the dimming honesty:
/// the knobs stay editable, the grey says they reach nothing yet).
pub fn filterCanEngage(p: *const Patch) bool {
    if (p.filter.engaged()) return true;
    const len = @min(p.filter_clock.len, dusk.TABLE_LEN);
    for (p.filter_steps[0..len]) |s| {
        if (s.set_mode and (s.lp or s.bp or s.hp)) return true;
    }
    return false;
}

pub fn slotOf(idx: usize) Slot {
    return FIELDS[@min(idx, FIELDS.len - 1)];
}

pub fn indexOf(f: Field) usize {
    for (FIELDS, 0..) |s, i| {
        if (s.f == f) return i;
    }
    return 0;
}

/// The field's value, as the editor's own number.
pub fn value(p: *const Patch, f: Field) i32 {
    return switch (f) {
        .name => 0,
        .sample => p.sample,
        .frame_len => p.frame_len,
        .morph => @intFromFloat(@round(std.math.clamp(p.morph, 0.0, 1.0) * 100.0)),
        .atk => p.nibA(),
        .dec => p.nibD(),
        .sus => p.nibS(),
        .rel => p.nibR(),
        .amp => p.amp,
        .alias => @intFromEnum(p.alias),
        .cutoff => p.filter.cutoff,
        .res => p.filter.resonance,
        .lp => @intFromBool(p.filter.lp),
        .bp => @intFromBool(p.filter.bp),
        .hp => @intFromBool(p.filter.hp),
        .drive => p.filter.drive,
        .amp_src => @intFromEnum(p.amp_src),
        .voices => p.voices,
        .strum => p.strum_ms,
        .width => p.width,
        .phase => @intFromEnum(p.phase),
        .int1, .int2, .int3, .int4, .int5, .int6, .int7, .int8 => p.interval[f.voice().?],
        .det1, .det2, .det3, .det4, .det5, .det6, .det7, .det8 => p.detune[f.voice().?],
        .amp_trig => @intFromEnum(p.amp_trig),
    };
}

/// Store a field, clamped onto its own rail. Pure — the caller owns the
/// undo record and the structural question (`structural` below).
pub fn store(p: *Patch, f: Field, raw: i32) void {
    const s = slotOf(indexOf(f));
    const v = std.math.clamp(raw, s.min, s.max);
    switch (f) {
        .name => {},
        .sample => p.sample = @intCast(v),
        .frame_len => p.frame_len = @intCast(v),
        .morph => p.morph = @as(f32, @floatFromInt(v)) / 100.0,
        .atk => p.adsr = (p.adsr & 0x0FFF) | (@as(u16, @intCast(v)) << 12),
        .dec => p.adsr = (p.adsr & 0xF0FF) | (@as(u16, @intCast(v)) << 8),
        .sus => p.adsr = (p.adsr & 0xFF0F) | (@as(u16, @intCast(v)) << 4),
        .rel => p.adsr = (p.adsr & 0xFFF0) | @as(u16, @intCast(v)),
        .amp => p.amp = @intCast(v),
        .alias => p.alias = @enumFromInt(@as(u1, @intCast(v))),
        .cutoff => p.filter.cutoff = @intCast(v),
        .res => p.filter.resonance = @intCast(v),
        .lp => p.filter.lp = v != 0,
        .bp => p.filter.bp = v != 0,
        .hp => p.filter.hp = v != 0,
        .drive => p.filter.drive = @intCast(v),
        .amp_src => p.amp_src = @enumFromInt(@as(u3, @intCast(@min(v, 4)))),
        .voices => p.voices = @intCast(v),
        .strum => p.strum_ms = @intCast(v),
        .width => p.width = @intCast(v),
        .phase => p.phase = @enumFromInt(@as(u1, @intCast(v))),
        .int1, .int2, .int3, .int4, .int5, .int6, .int7, .int8 => p.interval[f.voice().?] = @intCast(v),
        .det1, .det2, .det3, .det4, .det5, .det6, .det7, .det8 => p.detune[f.voice().?] = @intCast(v),
        .amp_trig => p.amp_trig = @enumFromInt(@as(u1, @intCast(v))),
    }
}

pub fn phaseLabel(m: dusk.PhaseMode) []const u8 {
    return switch (m) {
        .spread => "spread",
        .aligned => "align ",
    };
}

/// §9's dimming honesty: while an envelope owns the amp the four
/// nibble digits reach nothing (the machine runs CALC) — the VOICE
/// face greys them, the fields stay editable.
pub fn ampNibblesDim(p: *const Patch) bool {
    return p.amp_src != .adsr;
}

pub fn ampSrcLabel(s: dusk.AmpSrc) []const u8 {
    return switch (s) {
        .adsr => "adsr",
        .env_a => "env a",
        .env_b => "env b",
        .env_c => "env c",
        .env_d => "env d",
    };
}

pub fn ampTrigLabel(a: dusk.AmpTrig) []const u8 {
    return switch (a) {
        .keep => "keep",
        .zero => "zero",
    };
}

/// Does storing this field change WHAT THE FRAME MEMORY HOLDS? The
/// sample reference and the frame length rebuild the sets: the caller
/// has them follow the store (`followFrames`). Every other knob is live (the DUST law) — `alias` included: the mips are
/// always built, the switch only changes which level the read takes.
pub fn structural(f: Field) bool {
    return f == .sample or f == .frame_len;
}

// -------------------------------------------------------- the TABLES face

/// A table column's own cursor columns: mode beside the number for the
/// first two (the pitch column is DUST's own dialect, the morph column
/// its percent twin); the filter column is DUST's three — cutoff, res,
/// mode — each holding on its own `set_` flag.
pub fn stepCols(tb: Table) u8 {
    return switch (tb) {
        .morph, .pitch => 2,
        .filter => 3,
    };
}

/// THE TABLE HEADER is a 2x3 grid of stops — XIII.b's 3x3 minus the
/// per-voice phase row (DUSK's scanners are per NOTE INSTANCE, §7):
///
///     RATE   UNIT   DIR
///     LEN    LOOP<  LOOP>
pub const HEAD_ROWS: u8 = 2;
pub const HEAD_COLS: u8 = 3;

pub const Head = enum { rate, unit, dir, len, loop_a, loop_b };

pub fn headAt(row: u8, col: u8) Head {
    const i = @min(row, HEAD_ROWS - 1) * HEAD_COLS + @min(col, HEAD_COLS - 1);
    return @enumFromInt(@min(i, 5));
}

pub fn clampRate(v: f32, mode: dusk.RateMode) f32 {
    return dustedit.clampRate(v, mode);
}

/// The rate with its unit, always — a number must say what it is
/// relative to (m64's rule).
pub fn rateText(c: *const dusk.TableClock, buf: []u8) []const u8 {
    return switch (c.rate_mode) {
        .hz => std.fmt.bufPrint(buf, "{d:.4} Hz", .{c.rate}) catch "? Hz",
        .per_tick => std.fmt.bufPrint(buf, "{d:.4}/tick", .{c.rate}) catch "?/tick",
        .per_row => std.fmt.bufPrint(buf, "{d:.4}/row", .{c.rate}) catch "?/row",
    };
}

// ----------------------------------------------------------- the MOD face
//
// XIV.d — XIII.c's ruling one bank over: ONE STACKED PAGE THAT SCROLLS
// with the RESOLUTION panel pinned at the bottom. The stack is three
// small tables on a uniform (row, column) grid:
//
//     LFO A..D    shape · rate · unit · depth · retrig · quant · phase · fade
//     ENV A..D    delay · attack · hold · decay · sustain · release · curve · loop
//     ROUTE 1..8  source · destination · amount · curve
//
// Sixteen cursor rows (DUSK carries FOUR envelopes — ruling 6). The
// LFO/envelope columns are dust's to the letter (the shapes are dust's
// own structs, imported); the route columns speak DUSK's enums.

pub const ModZone = enum(u2) { lfo, env, route };

pub const LFO_COLS: u8 = 8;
pub const ENV_COLS: u8 = 8;
pub const ROUTE_COLS: u8 = 4;
pub const MOD_ROWS: u8 = @intCast(dusk.LFOS + dusk.MOD_ENVS + dusk.MOD_ROUTES);

pub const LfoCol = enum(u8) { shape, rate, unit, depth, retrig, quant, phase, fade };
pub const EnvCol = enum(u8) { delay, attack, hold, decay, sustain, release, curve, loop };
pub const RouteCol = enum(u8) { src, dst, amount, curve };

pub const ModCell = struct {
    zone: ModZone,
    /// which LFO / envelope / route, 0-based
    idx: u8,
    col: u8,
};

pub fn modAt(row: u8, col: u8) ModCell {
    const r = @min(row, MOD_ROWS - 1);
    if (r < dusk.LFOS)
        return .{ .zone = .lfo, .idx = r, .col = @min(col, LFO_COLS - 1) };
    if (r < dusk.LFOS + dusk.MOD_ENVS)
        return .{ .zone = .env, .idx = r - @as(u8, @intCast(dusk.LFOS)), .col = @min(col, ENV_COLS - 1) };
    return .{
        .zone = .route,
        .idx = r - @as(u8, @intCast(dusk.LFOS + dusk.MOD_ENVS)),
        .col = @min(col, ROUTE_COLS - 1),
    };
}

pub fn modRowOf(zone: ModZone, idx: u8) u8 {
    return switch (zone) {
        .lfo => idx,
        .env => @as(u8, @intCast(dusk.LFOS)) + idx,
        .route => @as(u8, @intCast(dusk.LFOS + dusk.MOD_ENVS)) + idx,
    };
}

pub fn modCols(row: u8) u8 {
    return switch (modAt(row, 0).zone) {
        .lfo => LFO_COLS,
        .env => ENV_COLS,
        .route => ROUTE_COLS,
    };
}

pub const N_SOURCES: usize = @typeInfo(dusk.ModSource).@"enum".fields.len;
pub const N_DESTS: usize = @typeInfo(dusk.ModDest).@"enum".fields.len;

/// One MOD cell's alphabet and rails. The route AMOUNT's rail is the
/// DESTINATION's own (the A20 law), which is why this needs the patch.
pub fn modSpec(p: *const Patch, c: ModCell) Slot {
    const dummy: Field = .name; // the MOD face has no `Field`; `f` is unused
    return switch (c.zone) {
        .lfo => switch (@as(LfoCol, @enumFromInt(c.col))) {
            .shape => .{ .f = dummy, .row = 0, .col = 0, .kind = .cycle, .max = 7, .coarse = 1 },
            .rate => .{ .f = dummy, .row = 0, .col = 0, .kind = .rate },
            .unit => .{ .f = dummy, .row = 0, .col = 0, .kind = .cycle, .max = 2, .coarse = 1 },
            .depth => .{ .f = dummy, .row = 0, .col = 0, .kind = .sdec, .min = -100, .max = 100, .coarse = 10 },
            .retrig => .{ .f = dummy, .row = 0, .col = 0, .kind = .cycle, .max = 1, .coarse = 1 },
            .quant => .{ .f = dummy, .row = 0, .col = 0, .kind = .dec, .max = 64, .coarse = 8 },
            .phase => .{ .f = dummy, .row = 0, .col = 0, .kind = .hex, .max = 255, .nibbles = 2, .coarse = 16 },
            .fade => .{ .f = dummy, .row = 0, .col = 0, .kind = .dec, .max = 60000, .coarse = 100 },
        },
        .env => switch (@as(EnvCol, @enumFromInt(c.col))) {
            .delay, .attack, .hold, .decay, .release => .{
                .f = dummy,
                .row = 0,
                .col = 0,
                .kind = .dec,
                .max = 60000,
                .coarse = 100,
            },
            .sustain => .{ .f = dummy, .row = 0, .col = 0, .kind = .dec, .max = 100, .coarse = 10 },
            .curve => .{ .f = dummy, .row = 0, .col = 0, .kind = .cycle, .max = 2, .coarse = 1 },
            .loop => .{ .f = dummy, .row = 0, .col = 0, .kind = .flag, .max = 1, .coarse = 1 },
        },
        .route => switch (@as(RouteCol, @enumFromInt(c.col))) {
            .src => .{ .f = dummy, .row = 0, .col = 0, .kind = .cycle, .max = @intCast(N_SOURCES - 1), .coarse = 1 },
            .dst => .{ .f = dummy, .row = 0, .col = 0, .kind = .cycle, .max = @intCast(N_DESTS - 1), .coarse = 1 },
            .amount => blk: {
                const d = p.routes[@min(c.idx, dusk.MOD_ROUTES - 1)].dst;
                break :blk .{
                    .f = dummy,
                    .row = 0,
                    .col = 0,
                    .kind = .sdec,
                    .min = -d.amountMax(),
                    .max = d.amountMax(),
                    .coarse = d.coarse(),
                };
            },
            .curve => .{ .f = dummy, .row = 0, .col = 0, .kind = .cycle, .max = 3, .coarse = 1 },
        },
    };
}

/// The cell's value as the editor's own integer (the rate is the one
/// exception — an f32 in `p.lfos[i].rate`).
pub fn modValue(p: *const Patch, c: ModCell) i32 {
    switch (c.zone) {
        .lfo => {
            const l = &p.lfos[@min(c.idx, dusk.LFOS - 1)];
            return switch (@as(LfoCol, @enumFromInt(c.col))) {
                .shape => @intFromEnum(l.shape),
                .rate => 0,
                .unit => @intFromEnum(l.rate_mode),
                .depth => l.depth,
                .retrig => @intFromEnum(l.retrig),
                .quant => l.quantize,
                .phase => l.phase,
                .fade => l.fade_ms,
            };
        },
        .env => {
            const e = &p.mod_envs[@min(c.idx, dusk.MOD_ENVS - 1)];
            return switch (@as(EnvCol, @enumFromInt(c.col))) {
                .delay => e.delay_ms,
                .attack => e.attack_ms,
                .hold => e.hold_ms,
                .decay => e.decay_ms,
                .sustain => e.sustain,
                .release => e.release_ms,
                .curve => @intFromEnum(e.curve),
                .loop => @intFromBool(e.loop),
            };
        },
        .route => {
            const rt = &p.routes[@min(c.idx, dusk.MOD_ROUTES - 1)];
            return switch (@as(RouteCol, @enumFromInt(c.col))) {
                .src => @intFromEnum(rt.src),
                .dst => @intFromEnum(rt.dst),
                .amount => rt.amount,
                .curve => @intFromEnum(rt.curve),
            };
        },
    }
}

/// ... and back in, clamped onto the cell's own rail. Picking a
/// DESTINATION on a route nobody has dialed SEEDS its amount (the M32
/// SEND_DEFAULT precedent) — a route that points somewhere and does
/// nothing is a knob that lies.
pub fn modStore(p: *Patch, c: ModCell, raw: i32) void {
    const s = modSpec(p, c);
    const v = std.math.clamp(raw, s.min, s.max);
    switch (c.zone) {
        .lfo => {
            const l = &p.lfos[@min(c.idx, dusk.LFOS - 1)];
            switch (@as(LfoCol, @enumFromInt(c.col))) {
                .shape => l.shape = @enumFromInt(@as(u4, @intCast(v))),
                .rate => {},
                .unit => {
                    const to: dusk.RateMode = @enumFromInt(@as(u2, @intCast(v)));
                    // THE UNIT CHANGES, THE SPEED DOES NOT (the tables'
                    // own law): the number converts.
                    if (to != l.rate_mode) {
                        l.rate = dustedit.convertRate(l.rate, l.rate_mode, to);
                        l.rate_mode = to;
                    }
                },
                .depth => l.depth = @intCast(v),
                // DUSK has no grain, so `on_grain` does not exist here:
                // the cycle is free (0) / on_note (1)
                .retrig => l.retrig = @enumFromInt(@as(u2, @intCast(@min(v, 1)))),
                .quant => l.quantize = @intCast(v),
                .phase => l.phase = @intCast(v),
                .fade => l.fade_ms = @intCast(v),
            }
        },
        .env => {
            const e = &p.mod_envs[@min(c.idx, dusk.MOD_ENVS - 1)];
            switch (@as(EnvCol, @enumFromInt(c.col))) {
                .delay => e.delay_ms = @intCast(v),
                .attack => e.attack_ms = @intCast(v),
                .hold => e.hold_ms = @intCast(v),
                .decay => e.decay_ms = @intCast(v),
                .sustain => e.sustain = @intCast(v),
                .release => e.release_ms = @intCast(v),
                .curve => e.curve = @enumFromInt(@as(u2, @intCast(v))),
                .loop => e.loop = v != 0,
            }
        },
        .route => {
            const rt = &p.routes[@min(c.idx, dusk.MOD_ROUTES - 1)];
            switch (@as(RouteCol, @enumFromInt(c.col))) {
                .src => rt.src = @enumFromInt(@as(u5, @intCast(v))),
                .dst => {
                    const to: dusk.ModDest = @enumFromInt(@as(u6, @intCast(v)));
                    if (to != rt.dst) {
                        // the amount is in the DESTINATION's units: seed
                        // a fresh one, re-rail a dialed one
                        rt.amount = if (rt.amount == 0)
                            to.defaultAmount()
                        else
                            @intCast(std.math.clamp(
                                @as(i32, rt.amount),
                                -to.amountMax(),
                                to.amountMax(),
                            ));
                        rt.dst = to;
                    }
                },
                .amount => rt.amount = @intCast(v),
                .curve => rt.curve = @enumFromInt(@as(u2, @intCast(v))),
            }
        },
    }
}

fn modWhat(c: ModCell) What {
    return switch (c.zone) {
        .lfo => .{ .lfo = c.idx },
        .env => .{ .env = c.idx },
        .route => .{ .route = c.idx },
    };
}

// --------------------------------------------------------- the MACRO face
//
// XIV.f — dustedit's page one bank over: what the pattern can say to
// this patch, and where each thing it says lands. Seventeen rows of
// one uniform grid (VEL, then M01..M10 hex — the sixteen `SFx`
// slots), one `Bind` per row: label · dest · min · max · curve. The
// RANGES are the whole point (§5.4): a full-span cutoff sweep is
// almost never musical, so a macro says where its 0 and its 127 land
// and the pattern only says how far between them it is.

pub const MACRO_ROWS: u8 = 1 + @as(u8, @intCast(dusk.MACROS));
pub const MACRO_COLS: u8 = 5;
pub const MacroCol = enum(u8) { label, dest, min, max, curve };

/// Row 0 is VELOCITY's binding; rows 1.. are the sixteen macro slots.
/// One accessor, so nothing downstream has to remember the offset.
pub fn bindAt(p: *const Patch, row: u8) *const dusk.Bind {
    if (row == 0) return &p.vel;
    return &p.macros[@min(row - 1, dusk.MACROS - 1)];
}

pub fn bindOf(p: *Patch, row: u8) *dusk.Bind {
    if (row == 0) return &p.vel;
    return &p.macros[@min(row - 1, dusk.MACROS - 1)];
}

/// One MACRO cell's alphabet and rails. MIN and MAX are in the
/// DESTINATION's own units, exactly as a route's amount is — the rail
/// comes off the destination and moves with it.
pub fn macroSpec(p: *const Patch, row: u8, col: u8) Slot {
    const dummy: Field = .name; // this face has no `Field` either
    const b = bindAt(p, row);
    return switch (@as(MacroCol, @enumFromInt(@min(col, MACRO_COLS - 1)))) {
        .label => .{ .f = dummy, .row = 0, .col = 0, .kind = .text },
        .dest => .{ .f = dummy, .row = 0, .col = 0, .kind = .cycle, .max = @intCast(N_DESTS - 1), .coarse = 1 },
        .min, .max => .{
            .f = dummy,
            .row = 0,
            .col = 0,
            .kind = .sdec,
            .min = -b.dest.amountMax(),
            .max = b.dest.amountMax(),
            .coarse = b.dest.coarse(),
        },
        .curve => .{ .f = dummy, .row = 0, .col = 0, .kind = .cycle, .max = 2, .coarse = 1 },
    };
}

pub fn macroValue(p: *const Patch, row: u8, col: u8) i32 {
    const b = bindAt(p, row);
    return switch (@as(MacroCol, @enumFromInt(@min(col, MACRO_COLS - 1)))) {
        .label => 0,
        .dest => @intFromEnum(b.dest),
        .min => b.min,
        .max => b.max,
        .curve => @intFromEnum(b.curve),
    };
}

/// ... and back in. ADDRESSING A DESTINATION SEEDS THE RANGE (the
/// route's own rule, one face over): a macro that points somewhere and
/// spans nothing is a knob that does nothing, so the first pick fills
/// 0..the destination's default amount and the binding is live.
pub fn macroStore(p: *Patch, row: u8, col: u8, raw: i32) void {
    const s = macroSpec(p, row, col);
    const v = std.math.clamp(raw, s.min, s.max);
    const b = bindOf(p, row);
    switch (@as(MacroCol, @enumFromInt(@min(col, MACRO_COLS - 1)))) {
        .label => {},
        .dest => {
            const to: dusk.ModDest = @enumFromInt(@as(u6, @intCast(v)));
            if (to == b.dest) return;
            if (b.min == 0 and b.max == 0) {
                // VELOCITY's own seeding is the other way up: full
                // velocity must stay INERT, so a fresh velocity binding
                // runs from −default to 0 and a macro from 0 to +default.
                if (row == 0) {
                    b.min = -to.defaultAmount();
                    b.max = 0;
                } else {
                    b.min = 0;
                    b.max = to.defaultAmount();
                }
            } else {
                // already dialed for somebody else: re-rail rather than
                // carry a number that means nothing here
                b.min = @intCast(std.math.clamp(@as(i32, b.min), -to.amountMax(), to.amountMax()));
                b.max = @intCast(std.math.clamp(@as(i32, b.max), -to.amountMax(), to.amountMax()));
            }
            b.dest = to;
        },
        .min => b.min = @intCast(v),
        .max => b.max = @intCast(v),
        .curve => b.curve = @enumFromInt(@as(u2, @intCast(v))),
    }
}

// ------------------------------------------------------------ the picker
//
// THE PICKER IS THE TEACHER (§6.1, one bank over): twelve sources and
// seven destinations are a vocabulary, so ENTER opens the fx-picker's
// popup with a teaching line per entry. The lists live in `fxpick`.

pub const Pick = enum { src, dst };

pub fn pickAt(ed: *const Editor) ?Pick {
    if (offGrid(ed.zone)) return null;
    // XIV.f — the MACRO face addresses the SAME vocabulary, so it
    // opens the same list: a binding is a route the pattern turns.
    if (ed.face == .macro) {
        return if (@as(MacroCol, @enumFromInt(@min(ed.mac_col, MACRO_COLS - 1))) == .dest)
            .dst
        else
            null;
    }
    if (ed.face != .mod) return null;
    const c = modAt(ed.mod_row, ed.mod_col);
    if (c.zone != .route) return null;
    return switch (@as(RouteCol, @enumFromInt(c.col))) {
        .src => .src,
        .dst => .dst,
        else => null,
    };
}

/// What the cell already holds, so reopening the picker starts there.
pub fn pickCur(p: *const Patch, ed: *const Editor) u8 {
    if (ed.face == .macro)
        return @intCast(@max(macroValue(p, ed.mac_row, ed.mac_col), 0));
    const c = modAt(ed.mod_row, ed.mod_col);
    return @intCast(@max(modValue(p, c), 0));
}

/// The pick, committed through the SAME store a typed digit uses — so
/// the seeded amount, the undo record and the receipt are identical
/// whichever road the value came in on.
pub fn applyPick(ed: *const Editor, p: *const Patch, out: *Patch, code: u8) Action {
    out.* = p.*;
    if (ed.face == .macro) {
        macroStore(out, @min(ed.mac_row, MACRO_ROWS - 1), ed.mac_col, code);
        return .{ .write = .{ .bind = @min(ed.mac_row, MACRO_ROWS - 1) } };
    }
    const c = modAt(ed.mod_row, ed.mod_col);
    if (c.zone != .route) return .pass;
    modStore(out, c, code);
    return .{ .write = modWhat(c) };
}

// ---------------------------------------------------------------- editor

/// `strip` = the face selector row; `syn` = the SLOT SELECTOR chip one
/// RIGHT past the last face (the s92 stop, one bank over); `head` = a
/// table's clock grid; `fields` = the VOICE grid, and on the TABLES
/// face the STEPS area (dustedit's `.steps`, under this file's older
/// name).
pub const Zone = enum { strip, syn, osc, head, fields, rare };

/// THE STRIP ROW's three stops: the face selector, the slot chip and
/// XVIII.h's [OSC] button. None of them takes a digit, a nudge or a
/// picker — they are one row of controls above the face — so the roads
/// that ask "is the cursor in the grid" ask this instead, once, and a
/// fourth stop cannot be forgotten on one of them.
pub fn onStrip(z: Zone) bool {
    return z == .strip or z == .syn or z == .osc;
}

/// XXXI THE BOTTOM ROW — `.rare`, the button row under the VOICE face
/// ([SHEET] first, `screens.RARE_BTNS`): DOWN off the face's last row
/// lands on it, UP goes back to the field it left (`cur` is kept).
/// Like the strip's three it holds no value, so every road that asks
/// "is the cursor on a cell" asks THIS — and the VOICE face's field
/// highlight with it (the bottom row sits ON the VOICE face).
pub fn offGrid(z: Zone) bool {
    return onStrip(z) or z == .rare;
}

/// The VOICE grid's last row — where DOWN steps onto THE BOTTOM ROW.
pub const VOICE_LAST_ROW: u8 = blk: {
    var m: u8 = 0;
    for (FIELDS) |f| m = @max(m, f.row);
    break :blk m;
};

pub const Editor = struct {
    face: Face = .voice,
    zone: Zone = .fields,
    /// the index into FIELDS; also where the strip's DOWN lands
    cur: usize = 0,
    /// TABLES: which column, and where the cursor stands in it.
    tab: Table = .morph,
    head_row: u8 = 0,
    head_col: u8 = 0,
    row: u8 = 0,
    col: u8 = 0,
    /// PER-TABLE VIEWPORTS (the XIII.b ruling): each table scrolls on
    /// its own, so a long morph table does not drag the pitch one off
    /// the screen.
    scroll: [dusk.TABLES]u8 = @splat(0),
    /// MOD (XIV.d): where the cursor stands on the sixteen-row stack,
    /// and how far it has scrolled under the pinned RESOLUTION panel.
    mod_row: u8 = 0,
    mod_col: u8 = 0,
    mod_scroll: u8 = 0,
    /// MACRO (XIV.f): the seventeen-row stack — VELOCITY, then the
    /// sixteen `SFx` slots — and how far it has scrolled.
    mac_row: u8 = 0,
    mac_col: u8 = 0,
    mac_scroll: u8 = 0,
    /// How many characters of the cursor row's LABEL have been typed
    /// (the patch name's own rule, one field over).
    label_len: u8 = 0,
    /// Follow the playhead on the cursor's column ('f'), off by default.
    follow: bool = false,
    /// The typing session (smpedit's rules): the first digit REPLACES.
    typing: bool = false,
    digits: u8 = 0,
    sign: signed.Sign = .{},
    name_len: u8 = 0,
};

pub fn entryEmpty(ed: *const Editor) bool {
    return !ed.typing or ed.digits == 0;
}

/// Re-derive what hangs off where the cursor is — after entering the
/// editor, or after the selection moved to another patch.
pub fn refocus(ed: *Editor, p: *const Patch) void {
    ed.typing = false;
    ed.digits = 0;
    ed.cur = @min(ed.cur, FIELDS.len - 1);
    ed.name_len = @intCast(p.nameTrim().len);
    ed.label_len = @intCast(bindAt(p, @min(ed.mac_row, MACRO_ROWS - 1)).labelTrim().len);
    clamp(ed, p);
}

pub fn clamp(ed: *Editor, p: *const Patch) void {
    ed.head_row = @min(ed.head_row, HEAD_ROWS - 1);
    ed.head_col = @min(ed.head_col, HEAD_COLS - 1);
    ed.col = @min(ed.col, stepCols(ed.tab) - 1);
    ed.row = @min(ed.row, appendRow(p, ed.tab));
    ed.mod_row = @min(ed.mod_row, MOD_ROWS - 1);
    ed.mod_col = @min(ed.mod_col, modCols(ed.mod_row) - 1);
    ed.mac_row = @min(ed.mac_row, MACRO_ROWS - 1);
    ed.mac_col = @min(ed.mac_col, MACRO_COLS - 1);
    if (ed.face != .tables and ed.zone == .head) ed.zone = .fields;
    if (ed.face != .voice and ed.zone == .rare) ed.zone = .fields; // the row is VOICE's
}

/// The APPEND ROW — one past the last step, where typing GROWS the
/// table (the SWI tables' idiom, and s80's ruling that a nudge on the
/// dots row BIRTHS the row). Never past the table's own capacity.
pub fn appendRow(p: *const Patch, tb: Table) u8 {
    const len = p.clockAt(tb).len;
    return if (len >= dusk.TABLE_LEN) @intCast(dusk.TABLE_LEN - 1) else len;
}

// ------------------------------------------------------------- navigation

/// UP/DOWN. Returns false when the move would leave the editor (the
/// caller hands the cursor back to the rack).
pub fn moveVert(ed: *Editor, p: *const Patch, dy: i8) bool {
    ed.typing = false;
    ed.digits = 0;
    if (ed.zone == .rare) {
        // UP walks back onto the field DOWN left; the floor holds
        if (dy < 0) ed.zone = .fields;
        return true;
    }
    if (onStrip(ed.zone)) {
        if (dy < 0) return false; // UP off the strip row: back to the rack
        ed.zone = if (ed.face == .tables) .head else .fields;
        return true;
    }
    if (ed.face == .mod) {
        if (dy < 0) {
            if (ed.mod_row == 0) {
                ed.zone = .strip;
                return true;
            }
            ed.mod_row -= 1;
        } else {
            ed.mod_row = @min(ed.mod_row + 1, MOD_ROWS - 1);
        }
        ed.mod_col = @min(ed.mod_col, modCols(ed.mod_row) - 1);
        return true;
    }
    if (ed.face == .macro) {
        if (dy < 0) {
            if (ed.mac_row == 0) {
                ed.zone = .strip;
                return true;
            }
            ed.mac_row -= 1;
        } else {
            ed.mac_row = @min(ed.mac_row + 1, MACRO_ROWS - 1);
        }
        ed.label_len = @intCast(bindAt(p, ed.mac_row).labelTrim().len);
        return true;
    }
    if (ed.face == .tables) {
        if (ed.zone == .head) {
            if (dy < 0) {
                if (ed.head_row == 0) {
                    ed.zone = .strip;
                } else ed.head_row -= 1;
            } else if (ed.head_row + 1 < HEAD_ROWS) {
                ed.head_row += 1;
            } else {
                ed.zone = .fields;
                ed.col = @min(ed.col, stepCols(ed.tab) - 1);
            }
            return true;
        }
        // the steps
        if (dy < 0) {
            if (ed.row == 0) {
                ed.zone = .head;
                ed.head_row = HEAD_ROWS - 1;
            } else ed.row -= 1;
        } else {
            ed.row = @min(ed.row + 1, appendRow(p, ed.tab));
        }
        return true;
    }
    // the VOICE grid walks by ROW, keeping the column where it can
    const cur = slotOf(ed.cur);
    if (dy < 0 and cur.row == 0) {
        ed.zone = .strip;
        return true;
    }
    if (dy > 0 and cur.row >= VOICE_LAST_ROW) {
        ed.zone = .rare; // past the last row: THE BOTTOM ROW
        return true;
    }
    const want: i32 = @as(i32, cur.row) + dy;
    if (want < 0) return true;
    var best: ?usize = null;
    for (FIELDS, 0..) |s, i| {
        if (s.row != want) continue;
        if (best == null or
            @abs(@as(i32, s.col) - @as(i32, cur.col)) <
                @abs(@as(i32, slotOf(best.?).col) - @as(i32, cur.col)))
            best = i;
    }
    if (best) |b| ed.cur = b;
    return true;
}

/// LEFT/RIGHT. On the TABLES face, walking off a column's edge steps to
/// the next TABLE — the two are one face, so the cursor crosses them
/// the way it crosses fields. Returns false when LEFT would leave the
/// editor for the rack list (the I## clamp, s92 — no wrap).
pub fn moveHoriz(ed: *Editor, p: *const Patch, dx: i8) bool {
    ed.typing = false;
    ed.digits = 0;
    if (ed.zone == .rare) {
        // one button on the row: LEFT is its left edge (the rack's road
        // back, as from the face's first column), RIGHT holds
        return dx > 0;
    }
    if (ed.zone == .syn) {
        // the chip: the row's right edge, so only LEFT moves — back
        // onto [OSC], which sits between it and the faces
        if (dx < 0) ed.zone = .osc;
        return true;
    }
    if (ed.zone == .osc) {
        // XVIII.h's button, beside MACRO (s116b): the walk is the
        // order the row READS, faces then [OSC] then the slot chip
        if (dx < 0) {
            ed.zone = .strip;
            ed.face = @enumFromInt(N_FACES - 1);
        } else ed.zone = .syn;
        return true;
    }
    if (ed.zone == .strip) {
        // usize, explicitly: @intFromEnum returns the tag's own u2 and
        // `cur + 1` would WRAP at the last face (GOTCHAS § Zig 0.15 —
        // the @min-narrowing family, an enum tag wide)
        const cur: usize = @intFromEnum(ed.face);
        if (dx < 0) {
            if (cur == 0) return false; // LEFT off VOICE: the rack list
            ed.face = @enumFromInt(cur - 1);
        } else {
            if (cur + 1 >= N_FACES) {
                ed.zone = .osc; // one RIGHT past the last face: [OSC]
            } else ed.face = @enumFromInt(cur + 1);
        }
        clamp(ed, p);
        return true;
    }
    if (ed.face == .mod) {
        const want: i32 = @as(i32, ed.mod_col) + dx;
        if (want < 0) return false; // out of the face, back to the rack
        ed.mod_col = @intCast(@min(want, @as(i32, modCols(ed.mod_row)) - 1));
        return true;
    }
    if (ed.face == .macro) {
        const want: i32 = @as(i32, ed.mac_col) + dx;
        if (want < 0) return false; // out of the face, back to the rack
        ed.mac_col = @intCast(@min(want, @as(i32, MACRO_COLS) - 1));
        ed.label_len = @intCast(bindAt(p, @min(ed.mac_row, MACRO_ROWS - 1)).labelTrim().len);
        return true;
    }
    if (ed.face == .tables) {
        const wide = if (ed.zone == .head) HEAD_COLS else stepCols(ed.tab);
        const at: i32 = if (ed.zone == .head) ed.head_col else ed.col;
        const want = at + dx;
        if (want >= 0 and want < wide) {
            if (ed.zone == .head) ed.head_col = @intCast(want) else ed.col = @intCast(want);
            return true;
        }
        // off the edge: the next table over
        const nt: i32 = @intFromEnum(ed.tab) + dx;
        if (nt < 0) return false; // out of the face, back to the rack
        if (nt >= dusk.TABLES) return true; // the last table's right edge holds
        ed.tab = @enumFromInt(@as(u2, @intCast(nt)));
        const nw = if (ed.zone == .head) HEAD_COLS else stepCols(ed.tab);
        if (ed.zone == .head) {
            ed.head_col = if (dx > 0) 0 else nw - 1;
        } else {
            ed.col = if (dx > 0) 0 else nw - 1;
            ed.row = @min(ed.row, appendRow(p, ed.tab));
        }
        return true;
    }
    const cur = slotOf(ed.cur);
    if (dx < 0 and ed.cur == 0) return false; // out to the rack
    var best: ?usize = null;
    for (FIELDS, 0..) |s, i| {
        if (s.row != cur.row) continue;
        if (dx > 0 and s.col <= cur.col) continue;
        if (dx < 0 and s.col >= cur.col) continue;
        if (best == null or
            @abs(@as(i32, s.col) - @as(i32, cur.col)) <
                @abs(@as(i32, slotOf(best.?).col) - @as(i32, cur.col)))
            best = i;
    }
    if (best) |b| ed.cur = b;
    return true;
}

// ---------------------------------------------------------- the reducer

pub const What = union(enum) {
    name,
    field: Field,
    /// One table's CLOCK, whole: rate, unit, dir, len, loop.
    clock: Table,
    /// One step of one table.
    step: struct { tab: Table, row: u8 },
    /// A structural row op: the whole table AND its clock moved.
    table: Table,
    // XIV.d — one whole modulator per record (the XIII.c rule: each is
    // a small fixed struct, so the store is a plain assignment and the
    // undo blob is the object).
    lfo: u8,
    env: u8,
    route: u8,
    /// XIV.f — one whole BINDING per record, for the same reason: a
    /// macro is addressed and then ranged, which is three presses on
    /// one object. Row 0 is VELOCITY's.
    bind: u8,
};

pub const Action = union(enum) {
    /// not this field's alphabet — the caller's hotkeys get the key
    pass,
    /// the scratch patch now holds the result; `what` names the change
    write: What,
    refuse: []const u8,
};

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

/// One printable key. `out` starts as a copy of `p` and ends as the
/// patch to store (dustedit's contract, one bank over).
/// s102 — is the cursor ON A TEXT FIELD (the NAME, a macro LABEL)?
/// The one spot the JAM-mode piano yields: text keeps its whole
/// alphabet in both modes, SPACE included. Mirrors key()'s routing —
/// a cell answers true here exactly when key() would type into text.
pub fn onTextField(ed: *const Editor, p: *const Patch) bool {
    if (offGrid(ed.zone)) return false;
    if (ed.face == .macro)
        return macroSpec(p, @min(ed.mac_row, MACRO_ROWS - 1), @min(ed.mac_col, MACRO_COLS - 1)).kind == .text;
    if (ed.face == .mod or ed.face == .tables) return false;
    return slotOf(ed.cur).kind == .text; // the VOICE face
}

pub fn key(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    out.* = p.*;
    if (offGrid(ed.zone)) return .pass;
    if (ed.face == .macro) return macroKey(ed, p, out, ch);
    if (ed.face == .mod) return modKey(ed, p, out, ch);
    if (ed.face == .tables) {
        if (ed.zone == .head) return headKey(ed, p, out, ch);
        return stepKey(ed, p, out, ch);
    }
    const s = slotOf(ed.cur);
    switch (s.kind) {
        .text => {
            if (ch < 0x20 or ch > 0x7E) return .pass;
            if (ed.name_len >= dusk.NAME_LEN) return .{ .write = .name };
            out.name[ed.name_len] = ch;
            ed.name_len += 1;
            return .{ .write = .name };
        },
        .cycle => {
            const d = hexNibble(ch) orelse return .pass;
            if (d > s.max) return .pass;
            store(out, s.f, d);
            return .{ .write = .{ .field = s.f } };
        },
        .flag => {
            const v: i32 = switch (ch) {
                '0' => 0,
                '1' => 1,
                else => return .pass,
            };
            store(out, s.f, v);
            return .{ .write = .{ .field = s.f } };
        },
        .hex => {
            if (ch == '.') {
                store(out, s.f, 0);
                ed.typing = false;
                return .{ .write = .{ .field = s.f } };
            }
            const d = hexNibble(ch) orelse return .pass;
            const old: i32 = if (ed.typing) value(p, s.f) else 0;
            const mask: i32 = (@as(i32, 1) << @intCast(@as(u8, s.nibbles) * 4)) - 1;
            store(out, s.f, ((old << 4) | @as(i32, d)) & mask);
            ed.typing = true;
            ed.digits +|= 1;
            return .{ .write = .{ .field = s.f } };
        },
        .dec => {
            if (ch == '.') {
                store(out, s.f, 0); // clamped onto the rail by store
                ed.typing = false;
                return .{ .write = .{ .field = s.f } };
            }
            if (ch < '0' or ch > '9') return .pass;
            const d: i32 = ch - '0';
            const old: i32 = if (ed.typing) value(p, s.f) else 0;
            const grown = old * 10 + d;
            // the ^G rule: a number that outgrew its rail starts over
            store(out, s.f, if (grown > s.max) d else grown);
            ed.typing = true;
            ed.digits +|= 1;
            return .{ .write = .{ .field = s.f } };
        },
        // XIV.e — the grid's interval/detune cells: dustedit's signed
        // decimal, '-' flips, '.' zeroes, store clamps onto the rail
        .sdec => {
            if (ch == '.') {
                store(out, s.f, 0);
                ed.typing = false;
                return .{ .write = .{ .field = s.f } };
            }
            store(out, s.f, signed.key(ed, ch, value(p, s.f), 10) orelse return .pass);
            return .{ .write = .{ .field = s.f } };
        },
        // no VOICE field speaks this one; it is the MOD face's kind
        .rate => return .pass,
    }
}

/// One printable key on the MOD face — dust's own reducer, one bank
/// over: every cell takes the dialect its kind names.
fn modKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    const c = modAt(ed.mod_row, ed.mod_col);
    const s = modSpec(p, c);
    const what = modWhat(c);
    if (s.kind == .rate) {
        const l = &out.lfos[@min(c.idx, dusk.LFOS - 1)];
        const old = p.lfos[@min(c.idx, dusk.LFOS - 1)];
        if (ch == '.') {
            l.rate = dustedit.clampLfoRate(0, old.rate_mode);
            ed.typing = false;
            return .{ .write = what };
        }
        if (ch < '0' or ch > '9') return .pass;
        const d: f32 = @floatFromInt(ch - '0');
        const base: f32 = if (ed.typing) old.rate else 0;
        l.rate = dustedit.clampLfoRate(base * 10 + d, old.rate_mode);
        ed.typing = true;
        ed.digits +|= 1;
        return .{ .write = what };
    }
    switch (s.kind) {
        .cycle, .flag => {
            const d = hexNibble(ch) orelse return .pass;
            if (d > s.max) return .pass;
            modStore(out, c, d);
            return .{ .write = what };
        },
        .hex => {
            if (ch == '.') {
                modStore(out, c, 0);
                ed.typing = false;
                return .{ .write = what };
            }
            const d = hexNibble(ch) orelse return .pass;
            const old: i32 = if (ed.typing) modValue(p, c) else 0;
            const mask: i32 = (@as(i32, 1) << @intCast(@as(u8, s.nibbles) * 4)) - 1;
            modStore(out, c, ((old << 4) | @as(i32, d)) & mask);
            ed.typing = true;
            ed.digits +|= 1;
            return .{ .write = what };
        },
        else => {
            if (ch == '.') {
                modStore(out, c, 0);
                ed.typing = false;
                return .{ .write = what };
            }
            if (ch == '-' and s.kind != .sdec) return .pass;
            modStore(out, c, signed.key(ed, ch, modValue(p, c), 10) orelse return .pass);
            return .{ .write = what };
        },
    }
}

/// One printable key on the MACRO face (dustedit's own, one bank
/// over). The LABEL takes text (the patch name's rule); the rest take
/// the dialect their number is in, which for MIN and MAX is the
/// DESTINATION's own units.
fn macroKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    const row = @min(ed.mac_row, MACRO_ROWS - 1);
    const col = @min(ed.mac_col, MACRO_COLS - 1);
    const s = macroSpec(p, row, col);
    const what = What{ .bind = row };
    switch (s.kind) {
        .text => {
            if (ch == '.') {
                bindOf(out, row).setLabel("");
                ed.label_len = 0;
                return .{ .write = what };
            }
            if (ch < 0x20 or ch > 0x7E) return .pass;
            if (ed.label_len >= dusk.BIND_LABEL)
                return .{ .refuse = "a macro label is full (12 characters)" };
            var lb = bindAt(p, row).label;
            lb[ed.label_len] = std.ascii.toUpper(ch);
            var i: usize = @as(usize, ed.label_len) + 1;
            while (i < dusk.BIND_LABEL) : (i += 1) lb[i] = 0;
            bindOf(out, row).label = lb;
            ed.label_len += 1;
            return .{ .write = what };
        },
        .cycle => {
            const d = hexNibble(ch) orelse return .pass;
            if (d > s.max) return .pass;
            macroStore(out, row, col, d);
            return .{ .write = what };
        },
        else => {
            if (ch == '.') {
                macroStore(out, row, col, 0);
                ed.typing = false;
                return .{ .write = what };
            }
            macroStore(out, row, col, signed.key(ed, ch, macroValue(p, row, col), 10) orelse return .pass);
            return .{ .write = what };
        },
    }
}

/// SHIFT+arrows on the MACRO face. The LABEL has nothing to nudge, so
/// it says so by passing instead of moving something else.
fn macroNudge(ed: *Editor, p: *const Patch, out: *Patch, delta: i32, coarse: bool) Action {
    const row = @min(ed.mac_row, MACRO_ROWS - 1);
    const col = @min(ed.mac_col, MACRO_COLS - 1);
    const s = macroSpec(p, row, col);
    if (s.kind == .text) return .pass;
    const step: i32 = if (coarse) s.coarse else 1;
    const v = macroValue(p, row, col) + delta * step;
    const wrapped = if (s.kind == .cycle)
        @mod(v, s.max + 1)
    else
        std.math.clamp(v, s.min, s.max);
    macroStore(out, row, col, wrapped);
    return .{ .write = .{ .bind = row } };
}

/// The table header's own alphabet: hex for the row addresses (len and
/// the loop ARE row numbers), decimal for the rate (a quantity in Hz
/// or in ticks), digits for the two enums.
fn headKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    const h = headAt(ed.head_row, ed.head_col);
    const c = out.clockOf(ed.tab);
    const old = p.clockAt(ed.tab);
    switch (h) {
        .rate => {
            if (ch == '.') {
                c.rate = 0;
                ed.typing = false;
                return .{ .write = .{ .clock = ed.tab } };
            }
            if (ch < '0' or ch > '9') return .pass;
            const d: f32 = @floatFromInt(ch - '0');
            const base: f32 = if (ed.typing) old.rate else 0;
            c.rate = clampRate(base * 10 + d, old.rate_mode);
            ed.typing = true;
            ed.digits +|= 1;
            return .{ .write = .{ .clock = ed.tab } };
        },
        .unit, .dir => {
            const d = hexNibble(ch) orelse return .pass;
            if (h == .unit) {
                if (d > 2) return .pass;
                c.rate_mode = @enumFromInt(@as(u2, @intCast(d)));
                // THE UNIT CHANGES, THE SPEED DOES NOT (XIII.b's law):
                // the number converts rather than being reinterpreted.
                c.rate = dustedit.convertRate(old.rate, old.rate_mode, c.rate_mode);
            } else {
                if (d > 3) return .pass;
                c.dir = @enumFromInt(@as(u2, @intCast(d)));
            }
            return .{ .write = .{ .clock = ed.tab } };
        },
        .len, .loop_a, .loop_b => {
            const d = hexNibble(ch) orelse {
                if (ch != '.') return .pass;
                setHead(c, h, 0);
                ed.typing = false;
                return .{ .write = .{ .clock = ed.tab } };
            };
            const cur: u32 = if (ed.typing) getHead(old, h) else 0;
            const v: u32 = (cur << 4) | @as(u32, d);
            setHead(c, h, @intCast(@min(v & 0xFF, dusk.TABLE_LEN)));
            ed.typing = true;
            ed.digits +|= 1;
            return .{ .write = .{ .clock = ed.tab } };
        },
    }
}

fn getHead(c: *const dusk.TableClock, h: Head) u32 {
    return switch (h) {
        .len => c.len,
        .loop_a => c.loop_start,
        .loop_b => c.loop_end,
        else => 0,
    };
}

fn setHead(c: *dusk.TableClock, h: Head, v: u8) void {
    switch (h) {
        .len => c.len = @min(v, dusk.TABLE_LEN),
        .loop_a => c.loop_start = @min(v, dusk.TABLE_LEN - 1),
        .loop_b => c.loop_end = @min(v, dusk.TABLE_LEN - 1),
        else => {},
    }
}

/// A step's own alphabet. Typing on the APPEND ROW grows the table
/// first — the way an empty table gets its first row without reaching
/// for a second key (swiedit's rule, and s80's for the dots row).
fn stepKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    const grew = ed.row >= p.clockAt(ed.tab).len;
    if (grew) {
        if (ch == '.') return .pass; // nothing to clear in the void
        if (ed.row >= dusk.TABLE_LEN)
            return .{ .refuse = "the table is full (64 steps)" };
        out.clockOf(ed.tab).len = ed.row + 1;
    }
    const applied = switch (ed.tab) {
        .morph => morphKey(ed, p, out, ch, grew),
        .pitch => pitchKey(ed, p, out, ch, grew),
        .filter => filterKey(ed, p, out, ch, grew),
    };
    if (!applied) {
        out.* = p.*; // the growth was speculative; take it back
        return .pass;
    }
    return .{ .write = if (grew)
        .{ .table = ed.tab }
    else
        .{ .step = .{ .tab = ed.tab, .row = ed.row } } };
}

fn morphKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8, grew: bool) bool {
    const s = &out.morph_steps[ed.row];
    if (ed.col == 0) { // the MODE column: hold, absolute, delta
        const d = hexNibble(ch) orelse return false;
        if (d > 2) return false;
        s.mode = @enumFromInt(@as(u2, @intCast(d)));
        return true;
    }
    if (ch == '.') {
        s.value = 0;
        ed.typing = false;
        return true;
    }
    // a morph position is a QUANTITY: decimal percent, the knob's own
    // dialect (typed input follows the display — s48)
    const v = signed.key(ed, ch, if (grew) 0 else p.morph_steps[ed.row].value, 10) orelse return false;
    s.value = @intCast(std.math.clamp(v, -100, 100));
    if (ch != '-' and s.mode == .hold) s.mode = .absolute; // a value wants a mode
    return true;
}

fn pitchKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8, grew: bool) bool {
    const s = &out.pitch_steps[ed.row];
    if (ed.col == 0) { // the MODE column
        const d = hexNibble(ch) orelse return false;
        if (d > 3) return false;
        s.mode = @enumFromInt(@as(u2, @intCast(d)));
        return true;
    }
    if (ch == '.') {
        s.value = 0;
        ed.typing = false;
        return true;
    }
    const max = pitchMax(s.mode);
    const v = signed.key(ed, ch, if (grew) 0 else p.pitch_steps[ed.row].value, 10) orelse return false;
    s.value = @intCast(std.math.clamp(v, -max, max));
    return true;
}

fn pitchMax(m: dusk.PitchMode) i32 {
    return switch (m) {
        .rel_semitone, .glide_to => 96,
        .abs_note => 120,
        .detune_cents => 9600,
    };
}

/// XIV.c — DUST's filter-cell alphabet minus the route: cutoff types
/// hex (shift-entry, 3 nibbles), res one nibble, mode one digit whose
/// bits are the outputs (1 LP, 2 BP, 4 HP). '.' clears a field's own
/// `set_` flag — the step stops saying that thing, and the held value
/// stays where the table last put it.
fn filterKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8, grew: bool) bool {
    const s = &out.filter_steps[ed.row];
    const old = if (grew) dusk.FilterStep{} else p.filter_steps[ed.row];
    switch (ed.col) {
        0 => { // CUTOFF — the 11-bit dialect, hex
            if (ch == '.') {
                s.set_cutoff = false;
                ed.typing = false;
                return true;
            }
            const d = hexNibble(ch) orelse return false;
            const base: u32 = if (ed.typing and old.set_cutoff) old.cutoff else 0;
            s.cutoff = @intCast(@min((base << 4) | @as(u32, d), dusk.FILTER_CUTOFF_MAX));
            s.set_cutoff = true;
            ed.typing = true;
            ed.digits +|= 1;
            return true;
        },
        1 => { // RESONANCE — the full byte (B14), shift-entry hex
            if (ch == '.') {
                s.set_res = false;
                ed.typing = false;
                return true;
            }
            const d = hexNibble(ch) orelse return false;
            const base: u32 = if (ed.typing and old.set_res) old.res else 0;
            s.res = @intCast(((base << 4) | @as(u32, d)) & 0xFF);
            s.set_res = true;
            ed.typing = true;
            ed.digits +|= 1;
            return true;
        },
        else => { // MODE — the three output bits as one digit
            if (ch == '.') {
                s.set_mode = false;
                return true;
            }
            const d = hexNibble(ch) orelse return false;
            if (d > 7) return false;
            s.lp = d & 1 != 0;
            s.bp = d & 2 != 0;
            s.hp = d & 4 != 0;
            s.set_mode = true;
            return true;
        },
    }
}

// -------------------------------------------------------------- the nudge

/// LSDJ nudge (the s59 law): SHIFT+LEFT/RIGHT fine, SHIFT+UP/DOWN
/// coarse — anything holding a value answers, the enums cycle, and the
/// append row births the step first (s80's rule).
pub fn nudge(ed: *Editor, p: *const Patch, out: *Patch, dir: i8, coarse: bool) Action {
    ed.sign = .{};
    out.* = p.*;
    if (offGrid(ed.zone)) return .pass;
    ed.typing = false;
    ed.digits = 0;
    const delta: i32 = dir;
    if (ed.face == .macro) return macroNudge(ed, p, out, delta, coarse);
    if (ed.face == .mod) return modNudge(ed, p, out, delta, coarse);
    if (ed.face == .tables) {
        if (ed.zone == .head) return headNudge(ed, p, out, delta, coarse);
        return stepNudge(ed, p, out, delta, coarse);
    }
    const s = slotOf(ed.cur);
    if (s.kind == .text) return .pass;
    const step: i32 = if (coarse) s.coarse else 1;
    const v = value(p, s.f) + step * delta;
    const wrapped = if (s.kind == .cycle or s.kind == .flag)
        @mod(v, s.max + 1)
    else
        std.math.clamp(v, s.min, s.max);
    store(out, s.f, wrapped);
    return .{ .write = .{ .field = s.f } };
}

/// The MOD face's nudge — dust's own (the s59 law: everything holding
/// a value answers; the enums cycle, the numbers clamp, the rate is
/// multiplicative to the ear on coarse).
fn modNudge(ed: *Editor, p: *const Patch, out: *Patch, delta: i32, coarse: bool) Action {
    const c = modAt(ed.mod_row, ed.mod_col);
    const s = modSpec(p, c);
    const what = modWhat(c);
    if (s.kind == .rate) {
        const old = p.lfos[@min(c.idx, dusk.LFOS - 1)];
        const l = &out.lfos[@min(c.idx, dusk.LFOS - 1)];
        if (coarse) {
            const f: f32 = if (delta > 0) 2.0 else 0.5;
            l.rate = dustedit.clampLfoRate(old.rate * f, old.rate_mode);
        } else {
            const step: f32 = if (old.rate_mode == .hz) 0.5 else 0.25;
            l.rate = dustedit.clampLfoRate(
                old.rate + @as(f32, @floatFromInt(delta)) * step,
                old.rate_mode,
            );
        }
        return .{ .write = what };
    }
    const step: i32 = if (coarse) s.coarse else 1;
    const v = modValue(p, c) + delta * step;
    const wrapped = if (s.kind == .cycle or s.kind == .flag)
        @mod(v, s.max + 1)
    else
        std.math.clamp(v, s.min, s.max);
    modStore(out, c, wrapped);
    return .{ .write = what };
}

fn headNudge(ed: *Editor, p: *const Patch, out: *Patch, delta: i32, coarse: bool) Action {
    const h = headAt(ed.head_row, ed.head_col);
    const c = out.clockOf(ed.tab);
    const old = p.clockAt(ed.tab);
    switch (h) {
        .rate => {
            // a rate is MULTIPLICATIVE to the ear (XIII.b's rule):
            // coarse doubles and halves, fine walks by one of the unit
            if (coarse) {
                const f: f32 = if (delta > 0) 2.0 else 0.5;
                c.rate = clampRate(old.rate * f, old.rate_mode);
            } else {
                const stepv: f32 = if (old.rate_mode == .hz) 1.0 else 0.25;
                c.rate = clampRate(old.rate + @as(f32, @floatFromInt(delta)) * stepv, old.rate_mode);
            }
            return .{ .write = .{ .clock = ed.tab } };
        },
        .unit => {
            const i = @mod(@as(i32, @intFromEnum(old.rate_mode)) + delta, 3);
            c.rate_mode = @enumFromInt(@as(u2, @intCast(i)));
            c.rate = dustedit.convertRate(old.rate, old.rate_mode, c.rate_mode);
            return .{ .write = .{ .clock = ed.tab } };
        },
        .dir => {
            const i = @mod(@as(i32, @intFromEnum(old.dir)) + delta, 4);
            c.dir = @enumFromInt(@as(u2, @intCast(i)));
            return .{ .write = .{ .clock = ed.tab } };
        },
        else => {
            const step: i32 = if (coarse) 16 else 1;
            const v = @as(i32, @intCast(getHead(old, h))) + delta * step;
            setHead(c, h, @intCast(std.math.clamp(v, 0, @as(i32, @intCast(dusk.TABLE_LEN)))));
            return .{ .write = .{ .clock = ed.tab } };
        },
    }
}

fn stepNudge(ed: *Editor, p: *const Patch, out: *Patch, delta: i32, coarse: bool) Action {
    const grew = ed.row >= p.clockAt(ed.tab).len;
    if (grew) {
        // THE DOTS ROW BIRTHS THE ROW (s80): a nudge on the append slot
        // makes the step and moves it in one gesture
        if (ed.row >= dusk.TABLE_LEN) return .{ .refuse = "the table is full (64 steps)" };
        out.clockOf(ed.tab).len = ed.row + 1;
    }
    switch (ed.tab) {
        .morph => {
            const s = &out.morph_steps[ed.row];
            if (ed.col == 0) {
                const i = @mod(@as(i32, @intFromEnum(s.mode)) + delta, 3);
                s.mode = @enumFromInt(@as(u2, @intCast(i)));
            } else {
                const d: i32 = if (coarse) 10 else 1;
                s.value = @intCast(std.math.clamp(@as(i32, s.value) + delta * d, -100, 100));
                if (s.mode == .hold) s.mode = .absolute; // a value wants a mode
            }
        },
        .pitch => {
            const s = &out.pitch_steps[ed.row];
            if (ed.col == 0) {
                const i = @mod(@as(i32, @intFromEnum(s.mode)) + delta, 4);
                s.mode = @enumFromInt(@as(u2, @intCast(i)));
            } else {
                const big: i32 = if (s.mode == .detune_cents) 100 else 12;
                const d: i32 = if (coarse) big else 1;
                s.value = @intCast(std.math.clamp(
                    @as(i32, s.value) + delta * d,
                    -pitchMax(s.mode),
                    pitchMax(s.mode),
                ));
            }
        },
        .filter => {
            const s = &out.filter_steps[ed.row];
            switch (ed.col) {
                0 => {
                    const d: i32 = if (coarse) 128 else 8;
                    s.cutoff = @intCast(std.math.clamp(
                        @as(i32, s.cutoff) + delta * d,
                        0,
                        dusk.FILTER_CUTOFF_MAX,
                    ));
                    s.set_cutoff = true;
                },
                1 => {
                    const d: i32 = if (coarse) 16 else 1;
                    s.res = @intCast(std.math.clamp(
                        @as(i32, s.res) + delta * d,
                        0,
                        dusk.FILTER_RES_MAX,
                    ));
                    s.set_res = true;
                },
                else => {
                    var bits: i32 = @as(i32, @intFromBool(s.lp)) |
                        (@as(i32, @intFromBool(s.bp)) << 1) |
                        (@as(i32, @intFromBool(s.hp)) << 2);
                    bits = @mod(bits + delta, 8);
                    s.lp = bits & 1 != 0;
                    s.bp = bits & 2 != 0;
                    s.hp = bits & 4 != 0;
                    s.set_mode = true;
                },
            }
        },
    }
    return .{ .write = if (grew)
        .{ .table = ed.tab }
    else
        .{ .step = .{ .tab = ed.tab, .row = ed.row } } };
}

// ------------------------------------------------------------ the commands

/// ONE SENTENCE FOR EVERY TABLE IN DUET (s80's ruling, carried here):
/// **ENTER inserts below, SHIFT+BACKSPACE above, BACKSPACE deletes**,
/// and a nudge on the dots row makes the row.
pub const Cmd = enum { insert_below, insert_above, delete, backspace, clear, toggle_follow };

pub fn command(ed: *Editor, p: *const Patch, out: *Patch, cmd: Cmd) Action {
    ed.sign = .{};
    out.* = p.*;
    if (offGrid(ed.zone)) return .pass;
    if (ed.face == .macro) return .pass;
    if (ed.face == .mod) {
        // BACKSPACE / DELETE clears the cell under the cursor — and on
        // a route's DESTINATION that is how a route is switched off,
        // since `none` is what an unaddressed route says (dust's rule).
        if (cmd != .clear and cmd != .delete and cmd != .backspace) return .pass;
        const c = modAt(ed.mod_row, ed.mod_col);
        if (modSpec(p, c).kind == .rate) {
            out.lfos[@min(c.idx, dusk.LFOS - 1)].rate = 5.0;
        } else {
            modStore(out, c, 0);
        }
        return .{ .write = modWhat(c) };
    }
    if (cmd == .toggle_follow) {
        if (ed.face != .tables) return .pass;
        ed.follow = !ed.follow;
        return .pass; // a glance, nothing to record
    }
    if (ed.face == .voice) {
        const s = slotOf(ed.cur);
        // ENTER turns a switch: LP, BP, HP (XXXV.4)
        if (cmd == .insert_below and s.kind == .flag) return nudge(ed, p, out, 1, false);
        if (cmd == .backspace and s.kind == .text) {
            if (ed.name_len == 0) return .pass;
            ed.name_len -= 1;
            out.name[ed.name_len] = ' ';
            return .{ .write = .name };
        }
        if (cmd == .clear or cmd == .delete) {
            if (s.kind == .text) return .pass;
            store(out, s.f, 0);
            return .{ .write = .{ .field = s.f } };
        }
        return .pass;
    }
    if (ed.zone == .head) return .pass;
    const c = p.clockAt(ed.tab);
    switch (cmd) {
        .insert_below, .insert_above => {
            if (c.len >= dusk.TABLE_LEN)
                return .{ .refuse = "the table is full (64 steps)" };
            const at: u8 = if (cmd == .insert_below) @min(ed.row + 1, c.len) else ed.row;
            insertStep(out, ed.tab, at);
            ed.row = at;
            return .{ .write = .{ .table = ed.tab } };
        },
        .delete, .backspace => {
            if (c.len == 0) return .pass;
            if (ed.row >= c.len) return .pass; // the append row holds nothing
            deleteStep(out, ed.tab, ed.row);
            ed.row = @min(ed.row, appendRow(out, ed.tab));
            return .{ .write = .{ .table = ed.tab } };
        },
        .clear => {
            if (ed.row >= c.len) return .pass;
            clearStep(out, ed.tab, ed.row);
            return .{ .write = .{ .step = .{ .tab = ed.tab, .row = ed.row } } };
        },
        else => return .pass,
    }
}

/// Make room at `at` and grow the table. The loop points follow the
/// insertion — a loop that pointed at a step still points at it.
pub fn insertStep(p: *Patch, tb: Table, at: u8) void {
    const c = p.clockOf(tb);
    if (c.len >= dusk.TABLE_LEN) return;
    const n = @min(at, c.len);
    switch (tb) {
        .morph => shiftUp(dusk.MorphStep, &p.morph_steps, n, c.len),
        .pitch => shiftUp(dusk.PitchStep, &p.pitch_steps, n, c.len),
        .filter => shiftUp(dusk.FilterStep, &p.filter_steps, n, c.len),
    }
    c.len += 1;
    if (c.loop_start >= n) c.loop_start +|= 1;
    if (c.loop_end >= n and c.loop_end != 0) c.loop_end +|= 1;
}

pub fn deleteStep(p: *Patch, tb: Table, at: u8) void {
    const c = p.clockOf(tb);
    if (c.len == 0 or at >= c.len) return;
    switch (tb) {
        .morph => shiftDown(dusk.MorphStep, &p.morph_steps, at, c.len),
        .pitch => shiftDown(dusk.PitchStep, &p.pitch_steps, at, c.len),
        .filter => shiftDown(dusk.FilterStep, &p.filter_steps, at, c.len),
    }
    c.len -= 1;
    if (c.loop_start > at) c.loop_start -= 1;
    if (c.loop_end > at and c.loop_end != 0) c.loop_end -= 1;
    c.loop_start = @min(c.loop_start, @max(c.len, 1) - 1);
}

pub fn clearStep(p: *Patch, tb: Table, at: u8) void {
    if (at >= dusk.TABLE_LEN) return;
    switch (tb) {
        .morph => p.morph_steps[at] = .{},
        .pitch => p.pitch_steps[at] = .{},
        .filter => p.filter_steps[at] = .{},
    }
}

fn shiftUp(comptime T: type, arr: *[dusk.TABLE_LEN]T, at: u8, len: u8) void {
    var i: usize = @min(len, dusk.TABLE_LEN - 1);
    while (i > at) : (i -= 1) arr[i] = arr[i - 1];
    arr[at] = T{};
}

fn shiftDown(comptime T: type, arr: *[dusk.TABLE_LEN]T, at: u8, len: u8) void {
    var i: usize = at;
    while (i + 1 < len) : (i += 1) arr[i] = arr[i + 1];
    if (len > 0) arr[len - 1] = T{};
}

// ------------------------------------------------------------- the hint

/// What the cursor is standing on, as a sentence (the DUST rule: the
/// hint line reads every stop back — a number must say what it is
/// relative to, and a mode must say what it costs).
pub fn describe(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    if (ed.zone == .strip) {
        return switch (ed.face) {
            .voice => "VOICE - the patch: what it reads, how it opens and ends, how loud, how filtered",
            .tables => "TABLES - MORPH, PITCH and FILTER scanned per NOTE: every note reads them from the top",
            .mod => "MOD - 4 LFOs (slot-wide) + 4 envelopes (per note) + 8 routes; the panel below says which layer did what",
            .macro => "MACRO - what the PATTERN can say to this patch: the vol column's binding + the 16 SFx slots",
        };
    }
    if (ed.zone == .syn) {
        return "THE SLOT SELECTOR - SHIFT+LEFT/RIGHT pick the armed slot the keys play; a digit 1-8 picks directly";
    }
    if (ed.zone == .rare) return screens.SHEET_HINT;
    if (ed.zone == .osc) {
        return "OSC: the scope band - normal, large, held scale, off - it draws what the keyboard plays (ALT+O does the same)";
    }
    if (ed.face == .macro) return describeMacro(p, ed, buf);
    if (ed.face == .mod) return describeMod(p, ed, buf);
    if (ed.face == .tables) {
        if (ed.zone == .head) return describeHead(p, ed, buf);
        return describeStep(p, ed, buf);
    }
    return switch (slotOf(ed.cur).f) {
        .name => "the patch's name - what the K## list shows; ENTER to type it",
        .sample => if (p.sample == 0)
            "SAMPLE $00 = the BUILT-IN morph table (saw>pulse>sine) - type a P## to play that sample"
        else
            std.fmt.bufPrint(buf, "SAMPLE P{X:0>2} - the frames come from this sample slot; $00 = the built-in table", .{p.sample}) catch "SAMPLE",
        .frame_len => std.fmt.bufPrint(buf, "FRAME LEN {d} samples per cycle - frames = sample len / this; 2048 is the Polyend standard", .{p.frame_len}) catch "FRAME LEN",
        .morph => std.fmt.bufPrint(buf, "MORPH {d}% across the frames - a blend of the two nearest, never a jump", .{value(p, .morph)}) catch "MORPH",
        .atk => "ATTACK nibble - the 6581's own times: 0 = 2 ms .. F = 8 s",
        .dec => "DECAY nibble - falls to SUSTAIN on the chip's curve: 0 = 6 ms .. F = 24 s",
        .sus => "SUSTAIN nibble - the level the note holds: F = full",
        .rel => "RELEASE nibble - the tail after the note lets go: 0 = 6 ms .. 6 = ~204 ms .. F = 24 s",
        .amp => std.fmt.bufPrint(buf, "LEVEL {d} of 64 - the patch's own gain, ramped; 64 is unity and costs nothing", .{p.amp}) catch "LEVEL",
        .alias => if (p.alias == .clean)
            "CLEAN: high notes read band-limited copies (mips) - no fizz two octaves up"
        else
            "RAW: every note reads the unfiltered frames - the aliasing IS the sound, on purpose",
        .cutoff => std.fmt.bufPrint(buf, "the CUTOFF a note starts from: hex 000-7FF = 20 Hz-20 kHz ({d} Hz here){s}", .{
            @as(u32, @intFromFloat(@round(dusk.cutoffHz(p.filter.cutoff)))),
            @as([]const u8, if (filterCanEngage(p)) "" else " - dimmed: no LP/BP/HP output is on"),
        }) catch "CUTOFF",
        .res => "RESONANCE 00-FF: 00 plain slope, B4 rings (Q 8), F0 the edge - PAST it the loop SELF-OSCILLATES",
        .lp => "LOW-PASS output. The outputs SUM (LP+HP is a notch); ALL OFF = no filter in the path",
        .bp => "BAND-PASS output. The outputs SUM; ALL OFF = no filter in the path",
        .hp => "HIGH-PASS output. The outputs SUM (LP+HP is a notch); ALL OFF = no filter in the path",
        .drive => std.fmt.bufPrint(buf, "DRIVE {d} into the filter (64 = unity): low sings a whistle TRUE, high bites - the squelch", .{p.filter.drive}) catch "DRIVE",
        .amp_src => if (p.amp_src == .adsr)
            "AMP SRC adsr: the four nibbles shape the note - pick an envelope and IT becomes the VCA"
        else
            std.fmt.bufPrint(buf, "AMP SRC {s}: this ENVELOPE shapes the note (the nibbles dim) - gate held until it ends", .{
                ampSrcLabel(p.amp_src),
            }) catch "AMP SRC",
        .voices => std.fmt.bufPrint(buf, "VOICES {d} of 8 oscillators per note - a NEW note picks the count up; the rows below shape them", .{
            p.voices,
        }) catch "VOICES",
        .strum => std.fmt.bufPrint(buf, "each voice starts {d} ms after the one before - the rake, left to right{s}", .{
            p.strum_ms,
            @as([]const u8, if (polyDim(p)) " - dimmed: one voice has nothing to stagger" else ""),
        }) catch "STRUM",
        .width => std.fmt.bufPrint(buf, "WIDTH {d} of 64 across the slot's own stereo - the far side only attenuates{s}", .{
            p.width,
            @as([]const u8, if (polyDim(p)) " - dimmed: one voice stays centred" else ""),
        }) catch "WIDTH",
        .phase => if (p.phase == .spread)
            "SPREAD: voices 2..n start at per-note random phases (voice 1 anchors) - no aligned-start comb"
        else
            "ALIGN: every oscillator starts at phase 0 - the coherent punch, on purpose",
        .int1, .int2, .int3, .int4, .int5, .int6, .int7, .int8 => std.fmt.bufPrint(
            buf,
            "voice {d}'s interval from the played note, SEMITONES - the chord from one cell{s}",
            .{
                slotOf(ed.cur).f.voice().? + 1,
                @as([]const u8, if (voiceCellDim(p, slotOf(ed.cur).f)) " - dimmed: past the VOICES count" else ""),
            },
        ) catch "INTERVAL",
        .det1, .det2, .det3, .det4, .det5, .det6, .det7, .det8 => std.fmt.bufPrint(
            buf,
            "voice {d}'s detune in CENTS - the fat; the default ladder is DUST's own, grown outward{s}",
            .{
                slotOf(ed.cur).f.voice().? + 1,
                @as([]const u8, if (voiceCellDim(p, slotOf(ed.cur).f)) " - dimmed: past the VOICES count" else ""),
            },
        ) catch "DETUNE",
        .amp_trig => if (p.amp_trig == .keep)
            "TRIG keep: a Gxx onto a released tail re-attacks from where the release STANDS - no click"
        else
            "TRIG zero: a Gxx onto a released tail re-articulates from SILENCE",
    };
}

/// The MACRO face's hint lines (dustedit's teacher, one bank over).
fn describeMacro(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    const row = @min(ed.mac_row, MACRO_ROWS - 1);
    const b = bindAt(p, row);
    const who: []const u8 = if (row == 0) "the vol column" else "Zxx";
    return switch (@as(MacroCol, @enumFromInt(@min(ed.mac_col, MACRO_COLS - 1)))) {
        .label => if (row == 0)
            "a name for the velocity binding (ENTER to type) - the vol column feeds it whatever you call it"
        else
            std.fmt.bufPrint(buf, "a name for macro {X:0>2} (ENTER to type) - SF{X:0>1} selects it, Zxx sends into it", .{
                @as(usize, row), @as(usize, row - 1) & 0xF,
            }) catch "the macro's name",
        .dest => if (b.dest == .none)
            std.fmt.bufPrint(buf, "what {s} moves - ENTER picks from the list, and nothing is bound yet", .{who}) catch "the destination"
        else
            std.fmt.bufPrint(buf, "{s} moves {s} ({s})", .{
                who, b.dest.label(), b.dest.target(),
            }) catch "the destination",
        .min => std.fmt.bufPrint(buf, "where {s} at ZERO lands, in {s}", .{
            who, b.dest.unit(),
        }) catch "the bottom of the range",
        .max => if (row == 0)
            std.fmt.bufPrint(buf, "where FULL velocity lands, in {s} - keep it at 0 and a full note is untouched", .{
                b.dest.unit(),
            }) catch "the top of the range"
        else
            std.fmt.bufPrint(buf, "where Z7F lands, in {s}", .{b.dest.unit()}) catch "the top of the range",
        .curve => "how the range is walked: lin even, exp slow at the bottom, log fast at the bottom",
    };
}

/// The MOD face's hint lines — dust's teacher, one bank over; the
/// scope split is said out loud where it matters.
fn describeMod(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    const c = modAt(ed.mod_row, ed.mod_col);
    switch (c.zone) {
        .lfo => {
            const l = &p.lfos[@min(c.idx, dusk.LFOS - 1)];
            return switch (@as(LfoCol, @enumFromInt(c.col))) {
                .shape => if (l.shape == .off)
                    "this LFO is OFF - give it a shape and it costs a control tick, not before"
                else
                    std.fmt.bufPrint(buf, "the LFO's own waveform: {s} - ONE per slot, shared by every sounding note", .{
                        dustedit.lfoShapeName(l.shape),
                    }) catch "the shape",
                .rate => std.fmt.bufPrint(buf, "THE LFO'S CLOCK: {s} - one whole cycle", .{
                    dustedit.lfoRateText(l, buf[80..]),
                }) catch "the LFO's own rate",
                .unit => "what the rate NUMBER means: Hz, ticks per CYCLE, or rows per CYCLE",
                .depth => "the LFO's own level, % of full swing - the route's AMOUNT says how much of it lands",
                .retrig => "free breathes across the notes; on note RESTARTS the shared run at every note-on",
                .quant => if (l.quantize == 0)
                    "0 is smooth; N quantises the output into N steps - chip character, dialed"
                else
                    std.fmt.bufPrint(buf, "the output steps in {d} levels instead of gliding", .{l.quantize}) catch "quantise",
                .phase => "where in the cycle it STARTS, 00-FF - two LFOs half a cycle apart",
                .fade => "the depth ramps in over this many ms from the note - vibrato after the attack",
            };
        },
        .env => {
            const e = &p.mod_envs[@min(c.idx, dusk.MOD_ENVS - 1)];
            return switch (@as(EnvCol, @enumFromInt(c.col))) {
                .delay => "milliseconds before the envelope starts - it runs PER NOTE, a tail keeps its own",
                .attack => "milliseconds from 0 to the top",
                .hold => "milliseconds held at the top before the decay",
                .decay => "milliseconds from the top down to SUSTAIN",
                .sustain => "the level the note holds at, PERCENT - a fresh envelope is a CONSTANT 100",
                .release => "milliseconds from where it stood when the note let go, down to 0",
                .curve => "how the ramps bend: lin walks, exp starts slow, log arrives slow",
                .loop => if (e.loop)
                    "LOOP on: the decay's end goes back to the delay - a shape on repeat"
                else
                    "loop off: the decay lands on SUSTAIN and holds there",
            };
        },
        .route => {
            const rt = &p.routes[@min(c.idx, dusk.MOD_ROUTES - 1)];
            return switch (@as(RouteCol, @enumFromInt(c.col))) {
                .src => std.fmt.bufPrint(buf, "{s}: {s} (ENTER picks from the list)", .{
                    rt.src.label(), rt.src.desc(),
                }) catch rt.src.desc(),
                .dst => if (rt.dst == .none)
                    "this route is OFF - ENTER opens the destinations, SHIFT+arrows cycle them"
                else
                    std.fmt.bufPrint(buf, "{s}: {s}", .{ rt.dst.label(), rt.dst.desc() }) catch rt.dst.desc(),
                .amount => if (rt.dst == .none)
                    "an amount needs a destination first - the number is in ITS units"
                else
                    std.fmt.bufPrint(buf, "how far the source moves {s}, in {s} (max {d})", .{
                        rt.dst.label(), rt.dst.unit(), rt.dst.amountMax(),
                    }) catch "the amount",
                .curve => switch (rt.curve) {
                    .lin => "lin: the source lands as it is",
                    .exp => "exp: squared - small moves stay small, big ones arrive",
                    .log => "log: rooted - it leaves the centre fast and flattens",
                    .bipolar => if (rt.src.unipolar())
                        "bipolar: re-centres this source so its middle is ZERO and it swings both ways"
                    else
                        "bipolar: this source already swings both ways, so it passes through",
                },
            };
        },
    }
}

fn describeHead(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    const c = p.clockAt(ed.tab);
    return switch (headAt(ed.head_row, ed.head_col)) {
        .rate => std.fmt.bufPrint(buf, "THE CLOCK: {s} - this table's own speed, per sounding note", .{
            rateText(c, buf[64..]),
        }) catch "this table's own clock",
        .unit => "Hz free-running  /tk ticks/step  /rw rows/step",
        .dir => "fwd forward  rev reverse  png ping-pong  rnd random",
        .len => std.fmt.bufPrint(buf, "how many steps this table has ({d}) - 0 disables it entirely", .{
            c.len,
        }) catch "the table's length",
        .loop_a => "where the loop starts - put it on the LAST step for a one-shot",
        .loop_b => "where the loop ends; 00 means the last step of the table",
    };
}

fn describeStep(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    const c = p.clockAt(ed.tab);
    if (ed.row >= c.len)
        return "the APPEND row: type a value or nudge it and the step is born";
    switch (ed.tab) {
        .morph => {
            const s = p.morph_steps[ed.row];
            if (ed.col == 0) return "- hold  = set the morph  + add every step (a sweep)";
            return switch (s.mode) {
                .hold => "a HOLD: the morph stays where the table left it (the knob seeded it at note-on)",
                .absolute => std.fmt.bufPrint(buf, "set the morph to {d}% of the frame axis", .{s.value}) catch "a position",
                .delta => std.fmt.bufPrint(buf, "add {d}% to the morph every step - the sweep IT cannot make", .{s.value}) catch "a sweep",
            };
        },
        .pitch => {
            const s = p.pitch_steps[ed.row];
            if (ed.col == 0) return "+ semitones  = absolute note  ~ cents  > glide to";
            return switch (s.mode) {
                .rel_semitone => std.fmt.bufPrint(buf, "{d} semitones off the played note", .{s.value}) catch "semitones",
                .abs_note => std.fmt.bufPrint(buf, "play IT note {d} instead of the one in the pattern", .{s.value}) catch "an absolute note",
                .detune_cents => std.fmt.bufPrint(buf, "{d} cents off the played note", .{s.value}) catch "cents",
                .glide_to => std.fmt.bufPrint(buf, "slide to {d} semitones across THIS step's own duration", .{s.value}) catch "a glide",
            };
        },
        .filter => {
            const s = p.filter_steps[ed.row];
            switch (ed.col) {
                0 => return if (s.set_cutoff)
                    std.fmt.bufPrint(buf, "set the cutoff to ${X:0>3} (~{d} Hz); '.' = leave it where the table put it", .{
                        s.cutoff, @as(u32, @intFromFloat(@round(dusk.cutoffHz(s.cutoff)))),
                    }) catch "the cutoff"
                else
                    "'.' - this step leaves the cutoff alone (hex sets it; HOLD IS NOT BASE)",
                1 => return if (s.set_res)
                    std.fmt.bufPrint(buf, "set the resonance to ${X:0>2} (C0 rings, FF self-oscillates)", .{s.res}) catch "the resonance"
                else
                    "'.' - this step leaves the resonance alone (hex 00-FF sets it)",
                else => return if (s.set_mode)
                    std.fmt.bufPrint(buf, "filter outputs: {s}{s}{s}- they SUM; 0 = the filter stands aside", .{
                        @as([]const u8, if (s.lp) "LP " else ""),
                        @as([]const u8, if (s.bp) "BP " else ""),
                        @as([]const u8, if (s.hp) "HP " else ""),
                    }) catch "the filter mode"
                else
                    "'.' - this step leaves the outputs alone (1 LP, 2 BP, 4 HP - bits, they sum)",
            }
        },
    }
}

// ------------------------------------------------------------------ tests

const t = std.testing;

test "duskedit: the fields round-trip through value/store on their rails" {
    var p = dusk.defaultPatch();
    store(&p, .sample, 7);
    try t.expectEqual(@as(i32, 7), value(&p, .sample));
    store(&p, .frame_len, 99999); // clamped onto the rail
    try t.expectEqual(@as(i32, dusk.FRAME_LEN_MAX), value(&p, .frame_len));
    store(&p, .morph, 50);
    try t.expectApproxEqAbs(@as(f32, 0.5), p.morph, 1e-6);
    try t.expectEqual(@as(i32, 50), value(&p, .morph));
    store(&p, .amp, 200);
    try t.expectEqual(@as(i32, dusk.AMP_MAX), value(&p, .amp));
    store(&p, .alias, 1);
    try t.expectEqual(dusk.Alias.raw, p.alias);
    try t.expectEqual(@as(i32, 1), value(&p, .alias));
}

test "duskedit: the ADSR digits write ONE nibble each, drawn contiguous" {
    var p = dusk.defaultPatch();
    try t.expectEqual(@as(u16, 0x00F6), p.adsr);
    store(&p, .atk, 0x2);
    store(&p, .dec, 0x8);
    store(&p, .sus, 0xC);
    store(&p, .rel, 0x9);
    try t.expectEqual(@as(u16, 0x28C9), p.adsr);
    try t.expectEqual(@as(i32, 0x2), value(&p, .atk));
    try t.expectEqual(@as(i32, 0x9), value(&p, .rel));
}

test "duskedit: sample and frame_len are STRUCTURAL, the knobs are live" {
    try t.expect(structural(.sample));
    try t.expect(structural(.frame_len));
    try t.expect(!structural(.morph));
    try t.expect(!structural(.atk));
    try t.expect(!structural(.amp));
    try t.expect(!structural(.alias)); // the mips are always built; raw is a read switch
}

test "duskedit: the strip clamps at VOICE and the selector sits past MACRO" {
    var p = dusk.defaultPatch();
    var ed = Editor{ .zone = .strip, .face = .voice };
    try t.expect(!moveHoriz(&ed, &p, -1)); // LEFT off VOICE leaves for the rack
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Face.tables, ed.face);
    ed.face = .macro;
    // XVIII.h — one RIGHT past the last face is [OSC], which m64 put
    // BESIDE MACRO (s116b) so the walk reads left to right. It is on
    // the strip row for every road that asks: no digit, no nudge, no
    // picker, and UP leaves for the rack.
    var out = dusk.defaultPatch();
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Zone.osc, ed.zone);
    try t.expect(onStrip(ed.zone));
    try t.expect(!moveVert(&ed, &p, -1));
    try t.expectEqual(Action.pass, key(&ed, &p, &out, '5'));
    try t.expectEqual(@as(?Pick, null), pickAt(&ed));
    // ... and one more is the SLOT SELECTOR, where the right edge holds
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Zone.syn, ed.zone);
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Zone.syn, ed.zone);
    try t.expect(moveHoriz(&ed, &p, -1));
    try t.expectEqual(Zone.osc, ed.zone);
    try t.expect(moveHoriz(&ed, &p, -1));
    try t.expectEqual(Zone.strip, ed.zone);
    try t.expectEqual(Face.macro, ed.face);
}

test "duskedit: the grid walks by row and the ADSR digits stay in their band" {
    var p = dusk.defaultPatch();
    var ed = Editor{};
    ed.cur = indexOf(.sample);
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(Field.atk, slotOf(ed.cur).f); // col 0 keeps col 0
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Field.dec, slotOf(ed.cur).f);
    try t.expect(moveVert(&ed, &p, -1));
    try t.expectEqual(Field.sample, slotOf(ed.cur).f); // nearest col wins
    ed.cur = indexOf(.name);
    try t.expect(moveVert(&ed, &p, -1));
    try t.expectEqual(Zone.strip, ed.zone); // UP off row 0: the strip
}

test "duskedit: THE BOTTOM ROW - DOWN off VOICE's last row, UP back, LEFT out" {
    var p = dusk.defaultPatch();
    var out = p;
    var ed = Editor{};
    // the last row's first field
    for (FIELDS, 0..) |f, i| {
        if (f.row == VOICE_LAST_ROW) {
            ed.cur = i;
            break;
        }
    }
    const left = ed.cur;
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(Zone.rare, ed.zone);
    try t.expect(offGrid(ed.zone) and !onStrip(ed.zone));
    try t.expect(moveVert(&ed, &p, 1)); // the floor holds
    try t.expectEqual(Zone.rare, ed.zone);
    // a button: no digit, no nudge, no picker, no row verb
    try t.expectEqual(Action.pass, key(&ed, &p, &out, '5'));
    try t.expectEqual(Action.pass, nudge(&ed, &p, &out, 1, false));
    try t.expectEqual(@as(?Pick, null), pickAt(&ed));
    var hb: [8]u8 = undefined;
    try t.expectEqualStrings(screens.SHEET_HINT, describe(&p, &ed, &hb));
    try t.expect(moveHoriz(&ed, &p, 1)); // RIGHT holds on the one button
    try t.expectEqual(Zone.rare, ed.zone);
    try t.expect(!moveHoriz(&ed, &p, -1)); // LEFT is the way out
    try t.expect(moveVert(&ed, &p, -1)); // UP lands where DOWN left
    try t.expectEqual(Zone.fields, ed.zone);
    try t.expectEqual(left, ed.cur);
    // the row is VOICE's: another face clamps it away
    ed.zone = .rare;
    ed.face = .mod;
    clamp(&ed, &p);
    try t.expectEqual(Zone.fields, ed.zone);
}

test "duskedit: the TABLES face walks head, steps, and across tables" {
    var p = dusk.defaultPatch();
    var ed = Editor{ .zone = .strip, .face = .tables };
    // DOWN from the strip lands on the HEAD grid (XIII.b's shape)
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(Zone.head, ed.zone);
    try t.expectEqual(@as(u8, 0), ed.head_row);
    // through the 2-row head onto the steps
    try t.expect(moveVert(&ed, &p, 1));
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(Zone.fields, ed.zone); // the steps area
    try t.expectEqual(@as(u8, 0), ed.row);
    // UP from step 0 climbs back into the head's last row
    try t.expect(moveVert(&ed, &p, -1));
    try t.expectEqual(Zone.head, ed.zone);
    try t.expectEqual(HEAD_ROWS - 1, ed.head_row);
    // RIGHT off the head's edge crosses to the PITCH table, then FILTER
    ed.head_col = HEAD_COLS - 1;
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Table.pitch, ed.tab);
    try t.expectEqual(@as(u8, 0), ed.head_col);
    ed.head_col = HEAD_COLS - 1;
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Table.filter, ed.tab); // XIV.c: the third table is real
    // the last table's right edge HOLDS; LEFT walks back
    ed.head_col = HEAD_COLS - 1;
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Table.filter, ed.tab);
    ed.head_col = 0;
    try t.expect(moveHoriz(&ed, &p, -1));
    try t.expectEqual(Table.pitch, ed.tab);
    try t.expect(moveHoriz(&ed, &p, -1));
    ed.head_col = 0;
    try t.expect(moveHoriz(&ed, &p, -1));
    try t.expectEqual(Table.morph, ed.tab);
    // LEFT off MORPH's edge leaves for the rack
    ed.head_col = 0;
    try t.expect(!moveHoriz(&ed, &p, -1));
}

test "duskedit: the filter step's three fields hold independently (XIV.c)" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .tables, .zone = .fields, .tab = .filter, .row = 0, .col = 0 };
    p.filter_clock.len = 2;
    // cutoff types hex, sets ONLY its own flag
    _ = key(&ed, &p, &out, '4');
    p = out;
    _ = key(&ed, &p, &out, '0');
    p = out;
    _ = key(&ed, &p, &out, '0');
    try t.expectEqual(@as(u16, 0x400), out.filter_steps[0].cutoff);
    try t.expect(out.filter_steps[0].set_cutoff);
    try t.expect(!out.filter_steps[0].set_res);
    try t.expect(!out.filter_steps[0].set_mode);
    // mode digit: 5 = LP+HP (the notch trick)
    p = out;
    ed.col = 2;
    _ = key(&ed, &p, &out, '5');
    try t.expect(out.filter_steps[0].lp and out.filter_steps[0].hp and !out.filter_steps[0].bp);
    try t.expect(out.filter_steps[0].set_mode);
    // '.' clears ONLY the cursor's field
    p = out;
    ed.col = 0;
    _ = key(&ed, &p, &out, '.');
    try t.expect(!out.filter_steps[0].set_cutoff);
    try t.expect(out.filter_steps[0].set_mode);
    // a nudge on the res column sets its flag; coarse walks by $10
    p = out;
    ed.col = 1;
    var act = nudge(&ed, &p, &out, 1, true);
    try t.expect(act == .write);
    try t.expect(out.filter_steps[0].set_res);
    try t.expectEqual(@as(u8, 16), out.filter_steps[0].res);
    // the append row births a filter step too (s80's rule)
    p = out;
    ed.row = 2;
    ed.col = 0;
    act = nudge(&ed, &p, &out, 1, false);
    try t.expect(act == .write);
    try t.expectEqual(@as(u8, 3), out.filter_clock.len);
    try t.expect(out.filter_steps[2].set_cutoff);
}

test "XXXV.4: ENTER turns LP, BP and HP, and nothing else on the VOICE face" {
    const p = dusk.defaultPatch();
    var ed = Editor{};
    var out: Patch = undefined;
    var turned: usize = 0;
    for (&FIELDS, 0..) |*s, i| {
        ed.cur = i;
        const act = command(&ed, &p, &out, .insert_below);
        if (s.kind != .flag) {
            try t.expectEqual(Action.pass, act);
            continue;
        }
        turned += 1;
        try t.expectEqual(1 - value(&p, s.f), value(&out, s.f));
    }
    try t.expectEqual(@as(usize, 3), turned);
}

test "duskedit: the VOICE filter base round-trips and the flags toggle" {
    var p = dusk.defaultPatch();
    store(&p, .cutoff, 0x7FF);
    try t.expectEqual(@as(i32, 2047), value(&p, .cutoff));
    store(&p, .cutoff, 99999); // clamped onto the register rail
    try t.expectEqual(@as(i32, 2047), value(&p, .cutoff));
    store(&p, .res, 0xFF);
    try t.expectEqual(@as(u8, 255), p.filter.resonance);
    store(&p, .res, 999); // clamped onto the byte rail
    try t.expectEqual(@as(u8, 255), p.filter.resonance);
    try t.expect(!filterCanEngage(&p)); // knobs dialed, no output on
    store(&p, .lp, 1);
    try t.expect(p.filter.lp);
    try t.expect(filterCanEngage(&p));
    // a flag NUDGE toggles 0/1 (the s59 law: everything answers)
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .voice, .zone = .fields };
    ed.cur = indexOf(.hp);
    _ = nudge(&ed, &p, &out, 1, false);
    try t.expect(out.filter.hp);
    p = out;
    _ = nudge(&ed, &p, &out, 1, false);
    try t.expect(!out.filter.hp); // wrapped around
    // ... and a table step that could switch a mode on counts as
    // engageable even when the base is all off
    var q = dusk.defaultPatch();
    q.filter_clock.len = 1;
    q.filter_steps[0] = .{ .lp = true, .set_mode = true };
    try t.expect(filterCanEngage(&q));
}

test "duskedit: typing on the append row BIRTHS the step (s80's rule)" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .tables, .zone = .fields, .tab = .morph, .row = 0, .col = 1 };
    // the table is empty: row 0 IS the append row; typing '5' grows it
    const act = key(&ed, &p, &out, '5');
    try t.expect(act == .write);
    try t.expectEqual(@as(u8, 1), out.morph_clock.len);
    try t.expectEqual(dusk.MorphMode.absolute, out.morph_steps[0].mode); // a value wants a mode
    try t.expectEqual(@as(i8, 5), out.morph_steps[0].value);
    // an unusable key on the append row takes the growth back
    p = out;
    ed.row = 1;
    const dead = key(&ed, &p, &out, 'x');
    try t.expect(dead == .pass);
    try t.expectEqual(@as(u8, 1), out.morph_clock.len);
}

test "duskedit: the pitch column speaks DUST's dialect and rails" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .tables, .zone = .fields, .tab = .pitch, .row = 0, .col = 0 };
    // mode digit 3 = glide_to
    _ = key(&ed, &p, &out, '3');
    try t.expectEqual(dusk.PitchMode.glide_to, out.pitch_steps[0].mode);
    p = out;
    ed.col = 1;
    _ = key(&ed, &p, &out, '9');
    p = out;
    _ = key(&ed, &p, &out, '9'); // 99 > the semitone rail: clamped to 96
    try t.expectEqual(@as(i16, 96), out.pitch_steps[0].value);
    // '-' flips the sign in place
    p = out;
    _ = key(&ed, &p, &out, '-');
    try t.expectEqual(@as(i16, -96), out.pitch_steps[0].value);
}

test "duskedit: the head edits clocks - and the unit converts, not reinterprets" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .tables, .zone = .head, .tab = .morph, .head_row = 0, .head_col = 1 };
    p.morph_clock.rate = 50.0; // 50 Hz
    _ = key(&ed, &p, &out, '1'); // unit -> per_tick
    try t.expectEqual(dusk.RateMode.per_tick, out.morph_clock.rate_mode);
    // 50 Hz at the nominal 50 Hz tick = 1 tick per step: the SPEED held
    try t.expectApproxEqAbs(@as(f32, 1.0), out.morph_clock.rate, 1e-5);
    // len types hex and clamps to the table's capacity
    ed.head_row = 1;
    ed.head_col = 0;
    _ = key(&ed, &p, &out, 'f');
    try t.expectEqual(@as(u8, 0xF), out.morph_clock.len);
}

test "duskedit: insert keeps the loop pointing at its step, delete pulls back" {
    var p = dusk.defaultPatch();
    p.morph_clock = .{ .len = 3, .loop_start = 1, .loop_end = 2 };
    p.morph_steps[0] = .{ .mode = .absolute, .value = 10 };
    p.morph_steps[1] = .{ .mode = .absolute, .value = 20 };
    p.morph_steps[2] = .{ .mode = .absolute, .value = 30 };
    insertStep(&p, .morph, 1);
    try t.expectEqual(@as(u8, 4), p.morph_clock.len);
    try t.expectEqual(@as(i8, 10), p.morph_steps[0].value);
    try t.expectEqual(dusk.MorphMode.hold, p.morph_steps[1].mode); // the newborn
    try t.expectEqual(@as(i8, 20), p.morph_steps[2].value);
    try t.expectEqual(@as(u8, 2), p.morph_clock.loop_start); // followed its step
    try t.expectEqual(@as(u8, 3), p.morph_clock.loop_end);
    deleteStep(&p, .morph, 1);
    try t.expectEqual(@as(u8, 3), p.morph_clock.len);
    try t.expectEqual(@as(i8, 20), p.morph_steps[1].value);
    try t.expectEqual(@as(u8, 1), p.morph_clock.loop_start);
}

test "duskedit: nudge births on the dots row and cycles the mode column" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .tables, .zone = .fields, .tab = .morph, .row = 0, .col = 1 };
    const act = nudge(&ed, &p, &out, 1, false);
    try t.expect(act == .write);
    try t.expectEqual(@as(u8, 1), out.morph_clock.len); // born
    try t.expectEqual(@as(i8, 1), out.morph_steps[0].value);
    try t.expectEqual(dusk.MorphMode.absolute, out.morph_steps[0].mode);
    p = out;
    ed.col = 0;
    _ = nudge(&ed, &p, &out, 1, false); // absolute -> delta
    try t.expectEqual(dusk.MorphMode.delta, out.morph_steps[0].mode);
}

test "duskedit mod: the stack is sixteen rows - and env c/d EXIST here" {
    try t.expectEqual(@as(u8, 16), MOD_ROWS);
    try t.expectEqual(ModZone.lfo, modAt(0, 0).zone);
    try t.expectEqual(ModZone.env, modAt(4, 0).zone);
    try t.expectEqual(@as(u8, 2), modAt(6, 0).idx); // ENV C (ruling 6)
    try t.expectEqual(@as(u8, 3), modAt(7, 0).idx); // ENV D
    try t.expectEqual(ModZone.route, modAt(8, 0).zone);
    try t.expectEqual(@as(u8, 7), modAt(15, 3).idx);
    try t.expectEqual(@as(u8, 8), modRowOf(.route, 0));
}

test "duskedit mod: picking a destination SEEDS the amount, re-pointing re-rails" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .mod, .zone = .fields, .mod_row = modRowOf(.route, 0), .mod_col = 1 };
    // the picker's road commits through the same store a digit uses
    const act = applyPick(&ed, &p, &out, @intFromEnum(dusk.ModDest.cutoff));
    try t.expect(act == .write);
    try t.expectEqual(dusk.ModDest.cutoff, out.routes[0].dst);
    try t.expectEqual(@as(i16, 400), out.routes[0].amount); // seeded, musical
    // re-point at the morph: 400 is over its 100 rail - re-railed
    p = out;
    _ = applyPick(&ed, &p, &out, @intFromEnum(dusk.ModDest.morph));
    try t.expectEqual(dusk.ModDest.morph, out.routes[0].dst);
    try t.expectEqual(@as(i16, 100), out.routes[0].amount);
    // drive is a destination (m64's s96 ask): seeded at 32
    var q = dusk.defaultPatch();
    var qout = dusk.defaultPatch();
    _ = applyPick(&ed, &q, &qout, @intFromEnum(dusk.ModDest.drive));
    try t.expectEqual(@as(i16, 32), qout.routes[0].amount);
}

test "duskedit mod: the route amount types signed decimal and clamps to the dst rail" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    p.routes[2] = .{ .src = .env_a, .dst = .pitch, .amount = 0 };
    var ed = Editor{ .face = .mod, .zone = .fields, .mod_row = modRowOf(.route, 2), .mod_col = 2 };
    _ = key(&ed, &p, &out, '9');
    p = out;
    _ = key(&ed, &p, &out, '9');
    p = out;
    _ = key(&ed, &p, &out, '9');
    p = out;
    _ = key(&ed, &p, &out, '9'); // 9999 > the 9600-cent rail: clamped
    try t.expectEqual(@as(i16, 9600), out.routes[2].amount);
    p = out;
    _ = key(&ed, &p, &out, '-');
    try t.expectEqual(@as(i16, -9600), out.routes[2].amount);
}

test "duskedit mod: the LFO row cycles, nudges, and the rate doubles on coarse" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .mod, .zone = .fields, .mod_row = 1, .mod_col = 0 };
    _ = key(&ed, &p, &out, '5'); // shape 5 = sine
    try t.expectEqual(dusk.LfoShape.sine, out.lfos[1].shape);
    p = out;
    ed.mod_col = 1; // the rate
    var act = nudge(&ed, &p, &out, 1, true);
    try t.expect(act == .write);
    try t.expectApproxEqAbs(@as(f32, 10.0), out.lfos[1].rate, 1e-5); // 5 doubled
    p = out;
    ed.mod_col = 4; // retrig: free <-> on_note (no grain in DUSK)
    act = nudge(&ed, &p, &out, 1, false);
    try t.expectEqual(dusk.LfoRetrig.free, out.lfos[1].retrig); // on_note wrapped to free
    p = out;
    act = nudge(&ed, &p, &out, 1, false);
    try t.expectEqual(dusk.LfoRetrig.on_note, out.lfos[1].retrig);
}

test "duskedit mod: BACKSPACE on the destination switches the route off" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    p.routes[0] = .{ .src = .lfo_a, .dst = .cutoff, .amount = 400 };
    var ed = Editor{ .face = .mod, .zone = .fields, .mod_row = modRowOf(.route, 0), .mod_col = 1 };
    const act = command(&ed, &p, &out, .backspace);
    try t.expect(act == .write);
    try t.expectEqual(dusk.ModDest.none, out.routes[0].dst);
    try t.expect(!out.routes[0].live());
}

test "duskedit mod: the envelope row edits per instance's shape" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .mod, .zone = .fields, .mod_row = modRowOf(.env, 3), .mod_col = 3 };
    _ = key(&ed, &p, &out, '2');
    p = out;
    _ = key(&ed, &p, &out, '5');
    p = out;
    _ = key(&ed, &p, &out, '0');
    try t.expectEqual(@as(u16, 250), out.mod_envs[3].decay_ms); // ENV D is real
    p = out;
    ed.mod_col = 7; // loop
    _ = nudge(&ed, &p, &out, 1, false);
    try t.expect(out.mod_envs[3].loop);
}

test "duskedit mod: pickAt answers only a route's src/dst cells" {
    var ed = Editor{ .face = .mod, .zone = .fields, .mod_row = 0, .mod_col = 0 };
    try t.expectEqual(@as(?Pick, null), pickAt(&ed)); // an LFO cell
    ed.mod_row = modRowOf(.route, 4);
    ed.mod_col = 0;
    try t.expectEqual(@as(?Pick, .src), pickAt(&ed));
    ed.mod_col = 1;
    try t.expectEqual(@as(?Pick, .dst), pickAt(&ed));
    ed.mod_col = 2;
    try t.expectEqual(@as(?Pick, null), pickAt(&ed));
    ed.zone = .strip;
    try t.expectEqual(@as(?Pick, null), pickAt(&ed));
}

test "duskedit mod: the face walks - strip down onto the stack, LEFT leaves" {
    var p = dusk.defaultPatch();
    var ed = Editor{ .face = .mod, .zone = .strip };
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(Zone.fields, ed.zone);
    try t.expectEqual(@as(u8, 0), ed.mod_row);
    ed.mod_row = MOD_ROWS - 1;
    try t.expect(moveVert(&ed, &p, 1)); // the last row holds
    try t.expectEqual(MOD_ROWS - 1, ed.mod_row);
    // the column clamps per block (a route has 4, an LFO 8)
    ed.mod_row = 0;
    ed.mod_col = 7;
    ed.mod_row = modRowOf(.route, 0);
    _ = moveVert(&ed, &p, 0);
    try t.expect(moveVert(&ed, &p, 1));
    try t.expect(ed.mod_col < ROUTE_COLS);
    try t.expect(!moveHoriz(&ed, &p, -1) or ed.mod_col > 0); // LEFT off col 0 leaves
    ed.mod_col = 0;
    try t.expect(!moveHoriz(&ed, &p, -1)); // ... for the rack
    ed.mod_row = 0;
    try t.expect(moveVert(&ed, &p, -1));
    try t.expectEqual(Zone.strip, ed.zone); // UP off row 0: the strip
}

test "duskedit: AMP SRC cycles the five owners and the nibbles dim honestly" {
    var p = dusk.defaultPatch();
    try t.expectEqual(@as(i32, 0), value(&p, .amp_src));
    try t.expect(!ampNibblesDim(&p));
    store(&p, .amp_src, 4);
    try t.expectEqual(dusk.AmpSrc.env_d, p.amp_src);
    try t.expect(ampNibblesDim(&p));
    try t.expectEqualStrings("env d", ampSrcLabel(p.amp_src));
    // the nudge wraps the cycle (the s59 law)
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .voice, .zone = .fields };
    ed.cur = indexOf(.amp_src);
    _ = nudge(&ed, &p, &out, 1, false);
    try t.expectEqual(dusk.AmpSrc.adsr, out.amp_src); // env_d wrapped around
    // ... and it is NOT structural: no rebuild for an amp owner swap
    try t.expect(!structural(.amp_src));
}

test "duskedit: XIV.e - the voice grid dials, clamps and dims honestly" {
    var p = dusk.defaultPatch();
    // the defaults: one voice, half width, spread phase, DUST's ladder
    try t.expectEqual(@as(i32, 1), value(&p, .voices));
    try t.expectEqual(@as(i32, dusk.WIDTH_DEFAULT), value(&p, .width));
    try t.expectEqual(@as(i32, 0), value(&p, .phase));
    try t.expectEqual(@as(i32, -9), value(&p, .det2));
    try t.expect(polyDim(&p)); // one voice: strum/width/phase gate nothing
    try t.expect(voiceCellDim(&p, .int2)); // ... and cell 2 waits
    try t.expect(!voiceCellDim(&p, .int1));

    // typed digits on VOICES land clamped (the store's rail is 1..8)
    store(&p, .voices, 7);
    try t.expectEqual(@as(u8, 7), p.voices);
    try t.expect(!polyDim(&p));
    try t.expect(!voiceCellDim(&p, .int7));
    try t.expect(voiceCellDim(&p, .int8));
    store(&p, .voices, 99);
    try t.expectEqual(@as(u8, 8), p.voices);
    store(&p, .voices, 0);
    try t.expectEqual(@as(u8, 1), p.voices); // never zero oscillators

    // the grid cells: signed, clamped onto DUST's own rails
    store(&p, .int3, 12);
    try t.expectEqual(@as(i8, 12), p.interval[2]);
    store(&p, .int3, 99);
    try t.expectEqual(dusk.CHORD_MAX, p.interval[2]);
    store(&p, .det4, -300);
    try t.expectEqual(@as(i8, -128), p.detune[3]);
    store(&p, .strum, 9999);
    try t.expectEqual(dusk.STRUM_MAX_MS, p.strum_ms);
    store(&p, .width, 200);
    try t.expectEqual(dusk.WIDTH_MAX, p.width);
    store(&p, .phase, 1);
    try t.expectEqual(dusk.PhaseMode.aligned, p.phase);

    // none of the grid is structural: no rebuild for a chord dial
    try t.expect(!structural(.voices));
    try t.expect(!structural(.int5));
    try t.expect(!structural(.width));
}

test "duskedit: XIV.e - the grid types through key() (sdec: digits, '-', '.')" {
    var p = dusk.defaultPatch();
    p.voices = 3;
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .voice, .zone = .fields };
    ed.cur = indexOf(.int2);
    // type "7": +7 semitones
    try t.expect(key(&ed, &p, &out, '7') == .write);
    try t.expectEqual(@as(i8, 7), out.interval[1]);
    p = out;
    // '-' flips it
    _ = key(&ed, &p, &out, '-');
    try t.expectEqual(@as(i8, -7), out.interval[1]);
    p = out;
    // typing continues the session: "-7" then '2' grows to -72, clamped
    _ = key(&ed, &p, &out, '2');
    try t.expectEqual(-dusk.CHORD_MAX, out.interval[1]);
    p = out;
    // '.' clears
    _ = key(&ed, &p, &out, '.');
    try t.expectEqual(@as(i8, 0), out.interval[1]);

    // the nudge walks a detune cell by DUST's coarse dozen
    p = dusk.defaultPatch();
    ed.cur = indexOf(.det1);
    _ = nudge(&ed, &p, &out, 1, true);
    try t.expectEqual(@as(i8, 12), out.detune[0]);

    // VOICES walks by one and clamps at the ends (never 0)
    p = dusk.defaultPatch();
    ed.cur = indexOf(.voices);
    _ = nudge(&ed, &p, &out, -1, false);
    try t.expectEqual(@as(u8, 1), out.voices);
    _ = nudge(&ed, &p, &out, 1, false);
    try t.expectEqual(@as(u8, 2), out.voices);
}

test "duskedit: XIV.e - the grid walks: WIDTH down lands on the nearest INT cell" {
    var p = dusk.defaultPatch();
    var ed = Editor{ .face = .voice, .zone = .fields };
    ed.cur = indexOf(.width); // row 4, col 16
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(Field.int3, slotOf(ed.cur).f); // col 16 aligns
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(Field.det3, slotOf(ed.cur).f);
    // DOWN off the last row lands on THE BOTTOM ROW (XXXI, no wrap) and
    // UP comes back to the cell it left
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(Zone.rare, ed.zone);
    try t.expect(moveVert(&ed, &p, -1));
    try t.expectEqual(Zone.fields, ed.zone);
    try t.expectEqual(Field.det3, slotOf(ed.cur).f);
    // LEFT walks the row; LEFT off cell 1 leaves for the rack
    ed.cur = indexOf(.det1);
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Field.det2, slotOf(ed.cur).f);
}

// ---- XIV.f THE DIALECT ---------------------------------------------

test "duskedit macro: a dest pick seeds the range - velocity's the inert way up" {
    var p = dusk.defaultPatch();
    // a macro seeds 0..+default: it DOES something the moment it is aimed
    macroStore(&p, 1, @intFromEnum(MacroCol.dest), @intFromEnum(dusk.ModDest.cutoff));
    try t.expectEqual(dusk.ModDest.cutoff, p.macros[0].dest);
    try t.expectEqual(@as(i16, 0), p.macros[0].min);
    try t.expectEqual(dusk.ModDest.cutoff.defaultAmount(), p.macros[0].max);
    try t.expect(p.macros[0].live());
    // VELOCITY's default range (-64..0) is already dialed, so a re-aim
    // RE-RAILS it (drive's rail holds -64); a zeroed one re-SEEDS the
    // inert way up: -default..0, full velocity untouched either way
    macroStore(&p, 0, @intFromEnum(MacroCol.dest), @intFromEnum(dusk.ModDest.drive));
    try t.expectEqual(dusk.ModDest.drive, p.vel.dest);
    try t.expectEqual(@as(i16, -64), p.vel.min);
    try t.expectEqual(@as(i16, 0), p.vel.max);
    p.vel = .{}; // range zeroed: the next aim seeds fresh
    macroStore(&p, 0, @intFromEnum(MacroCol.dest), @intFromEnum(dusk.ModDest.drive));
    try t.expectEqual(-dusk.ModDest.drive.defaultAmount(), p.vel.min);
    try t.expectEqual(@as(i16, 0), p.vel.max);
    // a re-aim of a DIALED range re-rails instead of re-seeding
    p.macros[0].min = -1200;
    p.macros[0].max = 1500;
    macroStore(&p, 1, @intFromEnum(MacroCol.dest), @intFromEnum(dusk.ModDest.morph));
    try t.expectEqual(@as(i16, -100), p.macros[0].min); // morph's rail
    try t.expectEqual(@as(i16, 100), p.macros[0].max);
}

test "duskedit macro: key() types the range and the label, one bind per record" {
    var p = dusk.defaultPatch();
    p.macros[2] = .{ .dest = .pitch, .min = 0, .max = 100 };
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .macro, .zone = .fields };
    ed.mac_row = 3; // M03
    ed.mac_col = @intFromEnum(MacroCol.max);
    // digits accumulate; '-' flips; the record names the BIND
    var act = key(&ed, &p, &out, '2');
    try t.expectEqual(duskedit_bind_tag(act), @as(?u8, 3));
    try t.expectEqual(@as(i16, 2), out.macros[2].max);
    p = out;
    act = key(&ed, &p, &out, '5');
    try t.expectEqual(@as(i16, 25), out.macros[2].max);
    p = out;
    act = key(&ed, &p, &out, '-');
    try t.expectEqual(@as(i16, -25), out.macros[2].max);
    // the label takes text, upper-cased, and full says so
    ed.mac_col = @intFromEnum(MacroCol.label);
    ed.label_len = 0;
    p = out;
    act = key(&ed, &p, &out, 'a');
    try t.expectEqualStrings("A", out.macros[2].labelTrim());
    // the nudge answers on every value cell (the s59 law)
    ed.mac_col = @intFromEnum(MacroCol.min);
    p = out;
    _ = nudge(&ed, &p, &out, 1, true);
    try t.expectEqual(dusk.ModDest.pitch.coarse(), @as(i32, out.macros[2].min));
}

fn duskedit_bind_tag(act: Action) ?u8 {
    return switch (act) {
        .write => |w| switch (w) {
            .bind => |i| i,
            else => null,
        },
        else => null,
    };
}

test "duskedit macro: pickAt opens the dest list, the face walks and scrolls" {
    var p = dusk.defaultPatch();
    var ed = Editor{ .face = .macro, .zone = .fields };
    ed.mac_row = 2;
    ed.mac_col = @intFromEnum(MacroCol.dest);
    try t.expectEqual(Pick.dst, pickAt(&ed).?);
    ed.mac_col = @intFromEnum(MacroCol.min);
    try t.expect(pickAt(&ed) == null);
    // the pick commits through the same store a digit uses
    var out = dusk.defaultPatch();
    ed.mac_col = @intFromEnum(MacroCol.dest);
    const act = applyPick(&ed, &p, &out, @intFromEnum(dusk.ModDest.amp));
    try t.expectEqual(@as(?u8, 2), duskedit_bind_tag(act));
    try t.expectEqual(dusk.ModDest.amp, out.macros[1].dest);
    // UP off row 0 leaves for the strip; DOWN walks the seventeen
    ed.mac_row = 0;
    try t.expect(moveVert(&ed, &p, -1));
    try t.expectEqual(Zone.strip, ed.zone);
    ed.zone = .fields;
    ed.mac_row = MACRO_ROWS - 1;
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(MACRO_ROWS - 1, ed.mac_row); // the last row holds
    // LEFT off the label leaves for the rack (the I## clamp)
    ed.mac_col = 0;
    try t.expect(!moveHoriz(&ed, &p, -1));
}

test "duskedit: AMP TRIG cycles keep|zero (B7's field, on the face)" {
    var p = dusk.defaultPatch();
    try t.expectEqual(dusk.AmpTrig.keep, p.amp_trig);
    store(&p, .amp_trig, 1);
    try t.expectEqual(dusk.AmpTrig.zero, p.amp_trig);
    try t.expectEqualStrings("zero", ampTrigLabel(p.amp_trig));
    try t.expect(!structural(.amp_trig));
    // the appended enum keeps every older ordinal (the undo law)
    try t.expectEqual(@as(usize, @intFromEnum(Field.det8) + 1), @intFromEnum(Field.amp_trig));
}

test "s102: onTextField — NAME and the macro LABEL are text, the rest is the piano's" {
    var p = dusk.defaultPatch();
    var ed = Editor{}; // VOICE face, .fields, cur 0 = the NAME slot
    try t.expect(slotOf(0).kind == .text);
    try t.expect(onTextField(&ed, &p));
    ed.cur = 1; // the S## address: hex — JAM's piano may take these keys
    try t.expect(!onTextField(&ed, &p));
    ed.zone = .strip; // the strip never types
    try t.expect(!onTextField(&ed, &p));
    // the MACRO face: exactly the label cells answer true — the
    // predicate must mirror macroSpec cell for cell
    ed = .{ .face = .macro };
    var found_text = false;
    var r: u8 = 0;
    while (r < MACRO_ROWS) : (r += 1) {
        var c: u8 = 0;
        while (c < MACRO_COLS) : (c += 1) {
            ed.mac_row = r;
            ed.mac_col = c;
            const is_text = macroSpec(&p, r, c).kind == .text;
            if (is_text) found_text = true;
            try t.expectEqual(is_text, onTextField(&ed, &p));
        }
    }
    try t.expect(found_text); // the face HAS a label cell to protect
}

test "XXXV.3: -12 as it is printed, on every face that has a signed number" {
    var p = dusk.defaultPatch();
    p.voices = 8;
    var out = p;
    const T = struct {
        fn type_(ed: *Editor, q: *Patch, o: *Patch, keys: []const u8) !void {
            refocus(ed, q);
            for (keys) |ch| {
                if (key(ed, q, o, ch) != .write) return error.NotTaken;
                q.* = o.*;
            }
        }
    };
    for (FIELDS) |s| {
        if (s.kind != .sdec) continue;
        var ed = Editor{ .face = .voice, .zone = .fields, .cur = indexOf(s.f) };
        for ([_]i32{ 0, 7, -7 }) |from| {
            store(&p, s.f, from);
            try T.type_(&ed, &p, &out, "-12");
            try t.expectEqual(@as(i32, -12), value(&p, s.f));
        }
    }
    p.routes[0].dst = .pitch;
    var ed = Editor{ .face = .mod, .zone = .fields, .mod_row = modRowOf(.route, 0), .mod_col = 2 };
    try T.type_(&ed, &p, &out, "-12");
    try t.expectEqual(@as(i16, -12), p.routes[0].amount);
    p.macros[0] = .{ .dest = .pitch, .min = 0, .max = 5 };
    ed = .{ .face = .macro, .zone = .fields, .mac_row = 1, .mac_col = @intFromEnum(MacroCol.min) };
    try T.type_(&ed, &p, &out, "-12");
    try t.expectEqual(@as(i16, -12), p.macros[0].min);
    ed = .{ .face = .tables, .zone = .fields, .tab = .pitch, .col = 1 };
    try T.type_(&ed, &p, &out, "-12");
    try t.expectEqual(@as(i16, -12), p.pitch_steps[0].value);
    // a morph step on `hold` takes a mode with its number, not with the minus
    ed.tab = .morph;
    p.morph_steps[0].mode = .hold;
    try T.type_(&ed, &p, &out, "-");
    try t.expectEqual(.hold, p.morph_steps[0].mode);
    try T.type_(&ed, &p, &out, "-12");
    try t.expectEqual(@as(i16, -12), p.morph_steps[0].value);
    try t.expectEqual(.absolute, p.morph_steps[0].mode);
}
