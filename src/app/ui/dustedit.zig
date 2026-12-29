//! THE DUST PATCH EDITOR (XIII.b) — the ninth movy-free reducer, in
//! `insedit`/`swiedit`'s mold: the state lives with the caller, the
//! effects come back as values, and the unit tests run from the player
//! root with no movy and no reSID in sight.
//!
//! WHAT IT EDITS. One `dust.Patch` out of the session's 32-patch bank.
//! `internal_docs/DESIGN-DUST.md` §6 is the authority; the shape is the I##
//! editor's: FACES behind a selector strip that is a STOP ON THE SAME
//! CURSOR (no key spent) —
//!
//!     VOICE · TABLES · MOD · MACRO
//!
//! VOICE and TABLES are real in XIII.b. MOD (the LFOs, the envelopes,
//! the route matrix) is XIII.c and MACRO is XIII.e, so they are
//! read-only cards that name their letter — the I.2b precedent, where
//! the envelope pages were cards until I.2c landed the node editor.
//!
//! THE NUMBER DIALECTS ARE THE HOUSE'S (m64, s83, on seeing the first
//! mockup): a REGISTER reads HEX and a QUANTITY decimal (the s48 rule),
//! the ADSR pair prints as four adjacent nibbles with no separator (the
//! SWI editor's own idiom), and a multi-byte value stays CONTIGUOUS —
//! `8800`, never `88 00`, because horizontal space is what four tables
//! side by side are short of.
//!
//! LSDJ VALUE EDITING, EVERYWHERE (m64's standing rule, s59, restated
//! for this editor): anything holding a value answers SHIFT+arrows —
//! LEFT/RIGHT nudge FINE (±1), UP/DOWN COARSE (±16, or the field's own
//! big step). Digits still type, and an enum cycles either way.
//!
//! THE EDIT IS APPLIED TO A COPY. `key`/`nudge`/`command` take the live
//! patch plus a scratch one, write the result into the scratch, and
//! return WHAT changed — so the caller can snapshot the before, store
//! the after into the live bank (which the audio thread reads live) and
//! push exactly one undo record. Nothing here touches the audio thread's
//! patch directly, and nothing here allocates.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const screens = @import("screens.zig"); // XXXI: THE BOTTOM ROW's verbs and hint
const signed = @import("signed.zig"); // `-12`, the minus first (XXXV.3)
const dust = duet.sid.dust;

pub const Patch = dust.Patch;
pub const Table = dust.Table;

// ---------------------------------------------------------------- faces

pub const Face = enum {
    voice,
    tables,
    mod,
    macro,
    /// XXX Phase 2b — the patch's FM section (layout B, m64's s173 ruling)
    fm,

    pub fn label(self: Face) []const u8 {
        return switch (self) {
            .voice => "VOICE",
            .tables => "TABLES",
            .mod => "MOD",
            .macro => "MACRO",
            .fm => "FM",
        };
    }

    /// Which letter builds it — what a read-only card says instead of
    /// pretending to be an editor.
    /// Which letter builds it — null once it is built. Every face is
    /// real as of XIII.e; the function stays because the NEXT engine
    /// (§4.2's dispatch key) may well arrive with a face of its own.
    pub fn pending(self: Face) ?[]const u8 {
        return switch (self) {
            .voice, .tables, .mod, .macro, .fm => null,
        };
    }
};

pub const N_FACES: usize = @typeInfo(Face).@"enum".fields.len;

// --------------------------------------------------------- the VOICE face

pub const Field = enum {
    name,
    // XV (m64's ruling, s109): no `model`. The chip a patch plays on is
    // the SLOT's fact — the cockpit's DUST ring — so this page has no
    // cell for it and the bank has no field for it.
    control_hz,
    volume,
    amp,
    // the three-voice grid, column-major per row
    wave1,
    wave2,
    wave3,
    pw1,
    pw2,
    pw3,
    adsr1,
    adsr2,
    adsr3,
    det1,
    det2,
    det3,
    on1,
    on2,
    on3,
    // the filter the note starts from
    cutoff,
    res,
    route,
    lp,
    bp,
    hp,
    // XIII.d — THE TOPOLOGIES. Appended, all of them: an undo record
    // addresses a field by its ORDINAL (`du_field`), so the ones that
    // already exist keep the number they had.
    mode,
    gate_src,
    hard_restart,
    hr_ms,
    chord1,
    chord2,
    chord3,
    strum,
    grain_hz,
    grain_adsr,
    grain_spread,
    // XIII.e++ — THE AMP ENVELOPE. Appended (the undo-ordinal law):
    // who shapes the note, and how a retrigger treats our envelope.
    amp_src,
    amp_trig,
    // s92 THE POLISH — THE ADSR DIGITS (m64's ask). Appended (the
    // undo-ordinal law): each SID envelope nibble is its OWN cursor
    // stop, so a digit types one nibble and LSDJ nudges it alone. The
    // combined adsr1/2/3 above are RETIRED from FIELDS but keep their
    // ordinal — an old undo record still restores the whole register.
    atk1, dec1, sus1, rel1,
    atk2, dec2, sus2, rel2,
    atk3, dec3, sus3, rel3,

    /// The voice a per-voice field belongs to, or null.
    pub fn voice(self: Field) ?usize {
        return switch (self) {
            .wave1, .pw1, .adsr1, .det1, .on1, .chord1 => 0,
            .wave2, .pw2, .adsr2, .det2, .on2, .chord2 => 1,
            .wave3, .pw3, .adsr3, .det3, .on3, .chord3 => 2,
            .atk1, .dec1, .sus1, .rel1 => 0,
            .atk2, .dec2, .sus2, .rel2 => 1,
            .atk3, .dec3, .sus3, .rel3 => 2,
            else => null,
        };
    }

    /// The envelope nibble a digit field addresses: 0 A .. 3 R (the
    /// register's own order, $D405 high nibble first).
    pub fn adsrNib(self: Field) ?u2 {
        return switch (self) {
            .atk1, .atk2, .atk3 => 0,
            .dec1, .dec2, .dec3 => 1,
            .sus1, .sus2, .sus3 => 2,
            .rel1, .rel2, .rel3 => 3,
            else => null,
        };
    }
};

/// How a field takes input. `.hex` is shift-entry hex (a register);
/// `.dec` a decimal quantity; `.sdec` a signed one; `.cycle` an enum;
/// `.flag` a switch; `.text` the name; `.rate` the one f32 on the page
/// (a clock, which nudges MULTIPLICATIVELY because that is how a rate
/// reads to the ear).
pub const Kind = enum { text, hex, dec, sdec, cycle, flag, rate };

pub const Slot = struct {
    f: Field,
    row: u8,
    col: u8,
    kind: Kind,
    min: i32 = 0,
    max: i32 = 0,
    /// Digits a hex field accepts (its width in nibbles).
    nibbles: u8 = 2,
    /// SHIFT+UP/DOWN's step; SHIFT+LEFT/RIGHT is always 1.
    coarse: i32 = 16,
};

/// The VOICE grid, in reading order. Row 0 is the title row, rows 2..6
/// the three-voice columns, row 7 the filter the note starts from.
///
/// COLUMNS COUNT IN EIGHTS (s92): the three voice bands sit at 0/8/16
/// so the ADSR row's four digit stops (band + 0..3) stay NEARER their
/// own voice's band than the next one — `moveVert` picks by column
/// distance, and a digit column one step wide broke that at spacing 1.
pub const FIELDS = [_]Slot{
    .{ .f = .name, .row = 0, .col = 0, .kind = .text },

    .{ .f = .control_hz, .row = 1, .col = 0, .kind = .dec, .min = 250, .max = 4000, .coarse = 250 },
    .{ .f = .volume, .row = 1, .col = 8, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    // XIII.e+ — THE PATCH'S OWN LEVEL, beside the chip's nibble on
    // purpose: they are two different things one word away from each
    // other, and the hint line says which is which.
    .{ .f = .amp, .row = 1, .col = 16, .kind = .dec, .max = dust.AMP_MAX, .coarse = 8 },

    // XIII.d — THE TOPOLOGY ROW: who the three voices are, who owns the
    // gate, and what the note spends before it starts.
    .{ .f = .mode, .row = 2, .col = 0, .kind = .cycle, .max = 1 },
    .{ .f = .gate_src, .row = 2, .col = 8, .kind = .cycle, .max = 1 },
    .{ .f = .hard_restart, .row = 2, .col = 16, .kind = .cycle, .max = 2 },
    .{ .f = .hr_ms, .row = 2, .col = 24, .kind = .dec, .min = 1, .max = dust.HR_MAX_MS, .coarse = 10 },

    .{ .f = .wave1, .row = 3, .col = 0, .kind = .hex, .max = 255, .nibbles = 2 },
    .{ .f = .wave2, .row = 3, .col = 8, .kind = .hex, .max = 255, .nibbles = 2 },
    .{ .f = .wave3, .row = 3, .col = 16, .kind = .hex, .max = 255, .nibbles = 2 },

    .{ .f = .pw1, .row = 4, .col = 0, .kind = .hex, .max = 4095, .nibbles = 3, .coarse = 256 },
    .{ .f = .pw2, .row = 4, .col = 8, .kind = .hex, .max = 4095, .nibbles = 3, .coarse = 256 },
    .{ .f = .pw3, .row = 4, .col = 16, .kind = .hex, .max = 4095, .nibbles = 3, .coarse = 256 },

    // s92 THE ADSR DIGITS: four one-nibble stops per voice, drawn as
    // one contiguous register (`08C0`, the number dialect) — the cursor
    // walks the digits, a keypress types ONE, LSDJ nudges ONE.
    .{ .f = .atk1, .row = 5, .col = 0, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .dec1, .row = 5, .col = 1, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .sus1, .row = 5, .col = 2, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .rel1, .row = 5, .col = 3, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .atk2, .row = 5, .col = 8, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .dec2, .row = 5, .col = 9, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .sus2, .row = 5, .col = 10, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .rel2, .row = 5, .col = 11, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .atk3, .row = 5, .col = 16, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .dec3, .row = 5, .col = 17, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .sus3, .row = 5, .col = 18, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .rel3, .row = 5, .col = 19, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    // XIII.e++ — WHO SHAPES THE NOTE, on the ADSR row where the answer
    // belongs: `chip` is the pair to its left; an envelope OWNS the
    // level (`level × env`, $00F0 held, the gate held past note-off)
    // and the four nibbles dim. RETRIG is the calc envelope's own
    // hard-restart question, one cell away.
    .{ .f = .amp_src, .row = 5, .col = 24, .kind = .cycle, .max = 2 },
    .{ .f = .amp_trig, .row = 5, .col = 32, .kind = .cycle, .max = 1 },

    .{ .f = .det1, .row = 6, .col = 0, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },
    .{ .f = .det2, .row = 6, .col = 8, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },
    .{ .f = .det3, .row = 6, .col = 16, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },

    // THE CHORD — intervals in SPACE, semitones, one per voice — and
    // THE STRUM beside them, because both are how a note ARRIVES.
    .{ .f = .chord1, .row = 7, .col = 0, .kind = .sdec, .min = -dust.CHORD_MAX, .max = dust.CHORD_MAX, .coarse = 12 },
    .{ .f = .chord2, .row = 7, .col = 8, .kind = .sdec, .min = -dust.CHORD_MAX, .max = dust.CHORD_MAX, .coarse = 12 },
    .{ .f = .chord3, .row = 7, .col = 16, .kind = .sdec, .min = -dust.CHORD_MAX, .max = dust.CHORD_MAX, .coarse = 12 },
    .{ .f = .strum, .row = 7, .col = 24, .kind = .dec, .max = dust.STRUM_MAX_MS, .coarse = 10 },

    .{ .f = .on1, .row = 8, .col = 0, .kind = .flag, .max = 1 },
    .{ .f = .on2, .row = 8, .col = 8, .kind = .flag, .max = 1 },
    .{ .f = .on3, .row = 8, .col = 16, .kind = .flag, .max = 1 },

    // THE GRAIN WINDOW — dim until the gate source says grain, because
    // until then neither number can reach the chip.
    .{ .f = .grain_hz, .row = 9, .col = 0, .kind = .rate },
    .{ .f = .grain_spread, .row = 9, .col = 8, .kind = .dec, .max = 100, .coarse = 10 },
    .{ .f = .grain_adsr, .row = 9, .col = 16, .kind = .hex, .max = 65535, .nibbles = 4, .coarse = 256 },

    .{ .f = .cutoff, .row = 10, .col = 0, .kind = .hex, .max = 2047, .nibbles = 3, .coarse = 128 },
    .{ .f = .res, .row = 10, .col = 8, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .route, .row = 10, .col = 16, .kind = .hex, .max = 7, .nibbles = 1, .coarse = 1 },
    .{ .f = .lp, .row = 10, .col = 24, .kind = .flag, .max = 1 },
    .{ .f = .bp, .row = 10, .col = 32, .kind = .flag, .max = 1 },
    .{ .f = .hp, .row = 10, .col = 40, .kind = .flag, .max = 1 },
};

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
        .control_hz => p.control_hz,
        .volume => p.volume,
        .amp => p.amp,
        .wave1, .wave2, .wave3 => p.wave_base[f.voice().?],
        .pw1, .pw2, .pw3 => p.pw[f.voice().?],
        .adsr1, .adsr2, .adsr3 => p.adsr[f.voice().?],
        .det1, .det2, .det3 => p.detune_cents[f.voice().?],
        .on1, .on2, .on3 => @intFromBool(p.voice_enable[f.voice().?]),
        .cutoff => p.filter_base.cutoff,
        .res => p.filter_base.resonance,
        .route => p.filter_base.route,
        .lp => @intFromBool(p.filter_base.lp),
        .bp => @intFromBool(p.filter_base.bp),
        .hp => @intFromBool(p.filter_base.hp),
        .mode => @intFromEnum(p.voice_mode),
        .gate_src => @intFromEnum(p.gate_source),
        .hard_restart => @intFromEnum(p.hard_restart),
        .hr_ms => p.hr_ms,
        .chord1, .chord2, .chord3 => p.chord[f.voice().?],
        .strum => p.strum_ms,
        // THE ONE FLOAT ON THIS PAGE rides its own bits through the
        // editor's i32: an undo record stores the word verbatim, so the
        // rate that comes back is the rate that went in, exactly.
        .grain_hz => @bitCast(p.grain_hz),
        .grain_adsr => p.grain_adsr,
        .grain_spread => p.grain_spread,
        .amp_src => @intFromEnum(p.amp_src),
        .amp_trig => @intFromEnum(p.amp_trig),
        // s92 — one nibble of the voice's ADSR register, A first
        .atk1, .dec1, .sus1, .rel1,
        .atk2, .dec2, .sus2, .rel2,
        .atk3, .dec3, .sus3, .rel3,
        => (p.adsr[f.voice().?] >> adsrShift(f)) & 0xF,
    };
}

/// How far a digit field's nibble sits from bit 0: A is the register's
/// top nibble ($D405 high), R its bottom ($D406 low).
fn adsrShift(f: Field) u4 {
    return @intCast(12 - @as(u8, f.adsrNib().?) * 4);
}

/// ... and back in, clamped onto its own rail.
pub fn store(p: *Patch, f: Field, raw: i32) void {
    // the combined ADSR words are RETIRED from FIELDS (s92 split them
    // into digits), so `indexOf` cannot find their rail — an old undo
    // record still restores the whole register through here
    switch (f) {
        .adsr1, .adsr2, .adsr3 => {
            p.adsr[f.voice().?] = @intCast(std.math.clamp(raw, 0, 65535));
            return;
        },
        else => {},
    }
    const s = FIELDS[indexOf(f)];
    // the rate is bits, not a quantity — clamping it as one would make
    // 96.0 Hz into something that is not a number at all
    if (s.kind == .rate) {
        p.grain_hz = clampGrainRate(@bitCast(raw));
        return;
    }
    const v = std.math.clamp(raw, s.min, s.max);
    switch (f) {
        .name => {},
        .control_hz => p.control_hz = @intCast(v),
        .volume => p.volume = @intCast(v),
        .amp => p.amp = @intCast(v),
        .wave1, .wave2, .wave3 => p.wave_base[f.voice().?] = @intCast(v),
        .pw1, .pw2, .pw3 => p.pw[f.voice().?] = @intCast(v),
        .adsr1, .adsr2, .adsr3 => p.adsr[f.voice().?] = @intCast(v),
        .det1, .det2, .det3 => p.detune_cents[f.voice().?] = @intCast(v),
        .on1, .on2, .on3 => p.voice_enable[f.voice().?] = v != 0,
        .cutoff => p.filter_base.cutoff = @intCast(v),
        .res => p.filter_base.resonance = @intCast(v),
        .route => p.filter_base.route = @intCast(v),
        .lp => p.filter_base.lp = v != 0,
        .bp => p.filter_base.bp = v != 0,
        .hp => p.filter_base.hp = v != 0,
        .mode => p.voice_mode = @enumFromInt(@as(u2, @intCast(@min(v, 1)))),
        .gate_src => p.gate_source = @enumFromInt(@as(u1, @intCast(@min(v, 1)))),
        .hard_restart => p.hard_restart = @enumFromInt(@as(u2, @intCast(@min(v, 2)))),
        .hr_ms => p.hr_ms = @intCast(v),
        .chord1, .chord2, .chord3 => p.chord[f.voice().?] = @intCast(v),
        .strum => p.strum_ms = @intCast(v),
        .grain_hz => {}, // handled above, in its own dialect
        .grain_adsr => p.grain_adsr = @intCast(v),
        .grain_spread => p.grain_spread = @intCast(v),
        .amp_src => p.amp_src = @enumFromInt(@as(u2, @intCast(@min(v, 2)))),
        .amp_trig => p.amp_trig = @enumFromInt(@as(u1, @intCast(@min(v, 1)))),
        .atk1, .dec1, .sus1, .rel1,
        .atk2, .dec2, .sus2, .rel2,
        .atk3, .dec3, .sus3, .rel3,
        => {
            const vi = f.voice().?;
            const sh = adsrShift(f);
            const mask = @as(u16, 0xF) << sh;
            p.adsr[vi] = (p.adsr[vi] & ~mask) | (@as(u16, @intCast(v)) << sh);
        },
    }
}

/// The grain clock's rails (§4.4's own numbers).
pub fn clampGrainRate(v: f32) f32 {
    if (!(v > 0)) return dust.GRAIN_MIN_HZ; // zero, negatives and NaN
    return std.math.clamp(v, dust.GRAIN_MIN_HZ, dust.GRAIN_MAX_HZ);
}

/// The grain rate as it reads on the face: one decimal, always.
pub fn grainRateText(p: *const Patch, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d:.1}", .{p.grain_hz}) catch "?";
}

// -------------------------------------------------------- the TABLES face

/// A table column's own cursor columns. The wave table is one value
/// (the control register IS the step); the others carry a mode beside
/// the number, and the filter's four fields each hold on their own.
pub fn stepCols(tb: Table) u8 {
    return switch (tb) {
        .wave => 1,
        .pitch, .pulse => 2,
        .filter => 4,
    };
}

/// THE TABLE HEADER is a 3x3 grid of stops (§6.2's "rate, len, loop,
/// dir, phase" laid out so LEFT/RIGHT and UP/DOWN both mean something):
///
///     RATE   UNIT   DIR
///     LEN    LOOP<  LOOP>
///     PH1    PH2    PH3
pub const HEAD_ROWS: u8 = 3;
pub const HEAD_COLS: u8 = 3;

pub const Head = enum { rate, unit, dir, len, loop_a, loop_b, ph1, ph2, ph3 };

pub fn headAt(row: u8, col: u8) Head {
    const i = @min(row, HEAD_ROWS - 1) * HEAD_COLS + @min(col, HEAD_COLS - 1);
    return @enumFromInt(@min(i, 8));
}

// ----------------------------------------------------------- the MOD face
//
// XIII.c. m64's ruling (s85): ONE STACKED PAGE THAT SCROLLS, with the
// RESOLUTION panel PINNED at the bottom — the console's own shape (an
// output section that never leaves the screen), one page over. The
// scrolling part is three small tables:
//
//     LFO A..D    shape · rate · unit · depth · retrig · quant · phase · fade
//     ENV A..B    delay · attack · hold · decay · sustain · release · curve · loop
//     ROUTE 1..8  source · destination · amount · curve
//
// which is fourteen rows of a uniform (row, column) grid. The cursor
// walks it the way it walks everything else here; the drawing decides
// what is on screen, never what exists.

pub const ModZone = enum(u2) { lfo, env, route };

pub const LFO_COLS: u8 = 8;
pub const ENV_COLS: u8 = 8;
pub const ROUTE_COLS: u8 = 4;
pub const MOD_ROWS: u8 = @intCast(dust.LFOS + dust.MOD_ENVS + dust.MOD_ROUTES);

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
    if (r < dust.LFOS)
        return .{ .zone = .lfo, .idx = r, .col = @min(col, LFO_COLS - 1) };
    if (r < dust.LFOS + dust.MOD_ENVS)
        return .{ .zone = .env, .idx = r - @as(u8, @intCast(dust.LFOS)), .col = @min(col, ENV_COLS - 1) };
    return .{
        .zone = .route,
        .idx = r - @as(u8, @intCast(dust.LFOS + dust.MOD_ENVS)),
        .col = @min(col, ROUTE_COLS - 1),
    };
}

/// The first row of each block — where the drawing puts its header, and
/// where a block's own name belongs.
pub fn modRowOf(zone: ModZone, idx: u8) u8 {
    return switch (zone) {
        .lfo => idx,
        .env => @as(u8, @intCast(dust.LFOS)) + idx,
        .route => @as(u8, @intCast(dust.LFOS + dust.MOD_ENVS)) + idx,
    };
}

pub fn modCols(row: u8) u8 {
    return switch (modAt(row, 0).zone) {
        .lfo => LFO_COLS,
        .env => ENV_COLS,
        .route => ROUTE_COLS,
    };
}

/// One MOD cell's alphabet and rails. The route AMOUNT's rail is the
/// DESTINATION's own (m64's ruling: the number is in the destination's
/// units), which is why this needs the patch.
pub fn modSpec(p: *const Patch, c: ModCell) Slot {
    const dummy: Field = .name; // the MOD face has no `Field`; `f` is unused
    return switch (c.zone) {
        .lfo => switch (@as(LfoCol, @enumFromInt(c.col))) {
            .shape => .{ .f = dummy, .row = 0, .col = 0, .kind = .cycle, .max = 7, .coarse = 1 },
            .rate => .{ .f = dummy, .row = 0, .col = 0, .kind = .rate },
            .unit => .{ .f = dummy, .row = 0, .col = 0, .kind = .cycle, .max = 2, .coarse = 1 },
            .depth => .{ .f = dummy, .row = 0, .col = 0, .kind = .sdec, .min = -100, .max = 100, .coarse = 10 },
            .retrig => .{ .f = dummy, .row = 0, .col = 0, .kind = .cycle, .max = 2, .coarse = 1 },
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
                const d = p.routes[@min(c.idx, dust.MOD_ROUTES - 1)].dst;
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

pub const N_SOURCES: usize = @typeInfo(dust.ModSource).@"enum".fields.len;
pub const N_DESTS: usize = @typeInfo(dust.ModDest).@"enum".fields.len;

/// The cell's value as the editor's own integer (the rate is the one
/// exception — it is an f32 and lives in `p.lfos[i].rate`).
pub fn modValue(p: *const Patch, c: ModCell) i32 {
    switch (c.zone) {
        .lfo => {
            const l = &p.lfos[@min(c.idx, dust.LFOS - 1)];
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
            const e = &p.mod_envs[@min(c.idx, dust.MOD_ENVS - 1)];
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
            const rt = &p.routes[@min(c.idx, dust.MOD_ROUTES - 1)];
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
/// DESTINATION on a route nobody has dialed seeds its amount, so the
/// route does something the moment it is addressed.
pub fn modStore(p: *Patch, c: ModCell, raw: i32) void {
    const s = modSpec(p, c);
    const v = std.math.clamp(raw, s.min, s.max);
    switch (c.zone) {
        .lfo => {
            const l = &p.lfos[@min(c.idx, dust.LFOS - 1)];
            switch (@as(LfoCol, @enumFromInt(c.col))) {
                .shape => l.shape = @enumFromInt(@as(u4, @intCast(v))),
                .rate => {},
                .unit => {
                    const to: dust.RateMode = @enumFromInt(@as(u2, @intCast(v)));
                    // THE UNIT CHANGES, THE SPEED DOES NOT (the tables'
                    // own law): the number converts rather than being
                    // reinterpreted.
                    if (to != l.rate_mode) {
                        l.rate = convertRate(l.rate, l.rate_mode, to);
                        l.rate_mode = to;
                    }
                },
                .depth => l.depth = @intCast(v),
                .retrig => l.retrig = @enumFromInt(@as(u2, @intCast(v))),
                .quant => l.quantize = @intCast(v),
                .phase => l.phase = @intCast(v),
                .fade => l.fade_ms = @intCast(v),
            }
        },
        .env => {
            const e = &p.mod_envs[@min(c.idx, dust.MOD_ENVS - 1)];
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
            const rt = &p.routes[@min(c.idx, dust.MOD_ROUTES - 1)];
            switch (@as(RouteCol, @enumFromInt(c.col))) {
                .src => rt.src = @enumFromInt(@as(u5, @intCast(v))),
                .dst => {
                    const to: dust.ModDest = @enumFromInt(@as(u6, @intCast(v)));
                    if (to != rt.dst) {
                        // the amount is in the DESTINATION's units, so a
                        // number dialed for one destination cannot mean
                        // anything on another: seed the new one, and
                        // re-rail an amount that was already dialed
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

// --------------------------------------------------------- the MACRO face
//
// XIII.e. THE COLUMN'S OWN PAGE: what the pattern can say to this
// patch, and where each thing it says lands. Seventeen rows of one
// uniform grid, because every row is the same object —
//
//     VEL          the vol column's binding (§5.2, m64's ruling s87)
//     M01..M16     the sixteen `SFx` slots (§5.4)
//
// and one `Bind` is `label · dest · min · max · curve`. The RANGES are
// the whole point: a full-span cutoff sweep is almost never musical, so
// a macro says where its 0 and its 127 land and the pattern only says
// how far between them it is.

pub const MACRO_ROWS: u8 = 1 + @as(u8, @intCast(dust.MACROS));
pub const MACRO_COLS: u8 = 5;
pub const MacroCol = enum(u8) { label, dest, min, max, curve };

/// Row 0 is VELOCITY's binding; rows 1.. are the sixteen macro slots.
/// One accessor, so nothing downstream has to remember the offset.
pub fn bindAt(p: *const Patch, row: u8) *const dust.Bind {
    if (row == 0) return &p.vel;
    return &p.macros[@min(row - 1, dust.MACROS - 1)];
}

pub fn bindOf(p: *Patch, row: u8) *dust.Bind {
    if (row == 0) return &p.vel;
    return &p.macros[@min(row - 1, dust.MACROS - 1)];
}

/// One MACRO cell's alphabet and rails. MIN and MAX are in the
/// DESTINATION's own units, exactly as a route's amount is (A20) — so
/// the rail comes off the destination and moves with it.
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
            const to: dust.ModDest = @enumFromInt(@as(u6, @intCast(v)));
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

// ------------------------------------------------------------ THE FM FACE
//
// XXX Phase 2b (m64's ruling, s173: LAYOUT B, one row per operator). The
// patch's `.fm` section on one page, in reading order:
//
//     FM      on      ALGO  BEND   RETRIG NOTE    row 0
//     CARRIER 1.00    FLOOR clamp  LOCK on        row 1
//             the algorithm's own line, dim
//     LINK    OP2>OP1 0.00    OP1>BEND 4.00 ...    row 2: its edges only
//
//     OP   WAVE   RATIO   FIXED   DETUNE A  D  S  R  FDBK  HEARD
//     OP1  sine   2.760   --      0      ...                  rows 3..6
//     SID                                            1.00     row 7
//
// Every number is FIXED-POINT on screen and the digits shift in the way
// every face's do (`2760` is a ratio of 2.760): the float lives in the
// patch, the integer is the face's. Below 100 columns the operator table
// scrolls SIDEWAYS under the cursor with OP pinned (s92's SCROLL BEFORE
// SACRIFICE) — and the scroll is STATELESS (s116's law: the cursor is the
// only input), `fmFirstCol` is the whole of it.

const fm = duet.sid.fm;

pub const FM_ROWS: u8 = 9;
pub const FM_LINK_ROW: u8 = 2;
/// Phase 3 (m64, s174: one SID row, one source each) — PW, CUT, SYNC
pub const FM_SIDIN_ROW: u8 = 3;
pub const FM_SIDIN_COLS: u8 = 5;
pub const FM_OP_ROW: u8 = 4; // OP1; OP2..OP4 follow
pub const FM_SID_ROW: u8 = 8;
pub const FM_OP_COLS: u8 = 10;
pub const FmCol = enum(u8) { wave, ratio, fixed, detune, a, d, s, r, fdbk, heard };

/// THE OPERATOR TABLE'S GEOMETRY, pane-relative: OP sits at 0 (pinned),
/// the ten value columns at these offsets and widths. It lives beside the
/// reducer because the sideways scroll is a pure function of it, pinned
/// by the reducer's own tests; the view draws from the same numbers.
pub const FM_TAB_OP_W: usize = 5; // "OP1" + two columns of air
pub const FM_COL_X = [FM_OP_COLS]usize{ 5, 12, 20, 28, 36, 42, 48, 53, 59, 66 };
pub const FM_COL_W = [FM_OP_COLS]usize{ 6, 6, 7, 6, 5, 5, 3, 5, 6, 6 };
pub const FM_COL_HDR = [FM_OP_COLS][]const u8{ "WAVE", "RATIO", "FIXED", "DETUNE", "A", "D", "S", "R", "FDBK", "HEARD" };
/// the whole table, OP to HEARD's right edge
pub const FM_TAB_W: usize = FM_COL_X[FM_OP_COLS - 1] + FM_COL_W[FM_OP_COLS - 1];

/// THE SIDEWAYS SCROLL: the first value column drawn, for a cursor on
/// column `cur` (null = the cursor is not in the table) in a pane `pane`
/// columns wide. Everything fits: 0. Otherwise the smallest first column
/// that still shows the cursor's whole cell — so walking RIGHT pushes the
/// table left only when it has to, and walking back LEFT gives it back as
/// soon as it can. No state: the same cursor and width draw the same page.
pub fn fmFirstCol(cur: ?u8, pane: usize) u8 {
    if (pane >= FM_TAB_W) return 0;
    const c = @min(cur orelse return 0, FM_OP_COLS - 1);
    const view = pane -| FM_TAB_OP_W;
    const right = FM_COL_X[c] + FM_COL_W[c];
    var f: u8 = 0;
    while (f < c and right - FM_COL_X[f] > view) f += 1;
    return f;
}

/// ... and how many columns from `first` fit whole in the pane.
pub fn fmColsShown(first: u8, pane: usize) u8 {
    const view = pane -| FM_TAB_OP_W;
    var n: u8 = 0;
    var k: usize = first;
    while (k < FM_OP_COLS) : (k += 1) {
        if (FM_COL_X[k] + FM_COL_W[k] - FM_COL_X[first] > view) break;
        n += 1;
    }
    return n;
}

/// One stop on the FM face. A LINK cell names the k-th edge the picked
/// algorithm DRAWS (its non-null edges, in its own order).
pub const FmCell = union(enum) {
    on,
    algo,
    retrig,
    carrier,
    floor,
    lock,
    link: u8,
    // Phase 3 — the SID IN row
    pw_src,
    pw_amt,
    cut_src,
    cut_amt,
    sync_src,
    op: struct { i: u8, col: FmCol },
    sid_heard,
};

/// The picked algorithm, load-clamped.
pub fn fmAlgo(p: *const Patch) fm.Algo {
    return fm.ALGOS[@min(@intFromEnum(p.fm.algo), fm.ALGOS.len - 1)];
}

/// How many LINK cells the picked algorithm draws.
pub fn fmEdgeCount(p: *const Patch) u8 {
    var n: u8 = 0;
    for (fmAlgo(p).edges) |e| {
        if (e != null) n += 1;
    }
    return n;
}

/// The k-th drawn edge's index into `edges` / `amt`.
pub fn fmEdgeIndex(p: *const Patch, k: u8) ?usize {
    var n: u8 = 0;
    for (fmAlgo(p).edges, 0..) |e, i| {
        if (e == null) continue;
        if (n == k) return i;
        n += 1;
    }
    return null;
}

pub fn fmEdge(p: *const Patch, k: u8) ?fm.Edge {
    return fmAlgo(p).edges[fmEdgeIndex(p, k) orelse return null];
}

/// Does anything in the picked algorithm go INTO the SID's register?
/// FLOOR and LOCK act there and nowhere else.
pub fn fmIntoSid(p: *const Patch) bool {
    for (fmAlgo(p).edges) |e| {
        if (e) |ed| if (ed.to == .sid) return true;
    }
    return false;
}

/// THE GREY RULE for an operator row: the algorithm draws no edge from or
/// to it, it does not feed itself, it is not heard and feeds none of the
/// SID IN targets — so nothing it is set to can reach the sound.
pub fn fmOpUsed(p: *const Patch, i: usize) bool {
    if (i >= fm.MAX_OPS) return false;
    if (p.fm.fb[i] != 0 or p.fm.out[i] != 0) return true;
    const me: dust.FmSrc = @enumFromInt(i + 1);
    if (p.fm.pw_src == me and p.fm.pw_amt != 0) return true;
    if (p.fm.cut_src == me and p.fm.cut_amt != 0) return true;
    if (p.fm.sync_src == me) return true;
    for (fmAlgo(p).edges) |e| {
        if (e) |ed| if (@intFromEnum(ed.from) == i or @intFromEnum(ed.to) == i) return true;
    }
    return false;
}

pub fn fmCols(p: *const Patch, row: u8) u8 {
    return switch (row) {
        0, 1 => 3,
        FM_LINK_ROW => @max(fmEdgeCount(p), 1),
        FM_SIDIN_ROW => FM_SIDIN_COLS,
        FM_SID_ROW => 1,
        else => FM_OP_COLS,
    };
}

/// The cell at a cursor position. The SID row has one cell, HEARD, which
/// sits under the operators' HEARD column — so `col` is ignored there and
/// the column the cursor came down on is kept for the way back up.
pub fn fmAt(p: *const Patch, row: u8, col: u8) FmCell {
    return switch (row) {
        0 => switch (col) {
            0 => .on,
            1 => .algo,
            else => .retrig,
        },
        1 => switch (col) {
            0 => .carrier,
            1 => .floor,
            else => .lock,
        },
        FM_LINK_ROW => .{ .link = @min(col, fmCols(p, FM_LINK_ROW) - 1) },
        FM_SIDIN_ROW => switch (col) {
            0 => .pw_src,
            1 => .pw_amt,
            2 => .cut_src,
            3 => .cut_amt,
            else => .sync_src,
        },
        FM_SID_ROW => .sid_heard,
        else => .{ .op = .{
            .i = @min(row, FM_SID_ROW - 1) - FM_OP_ROW,
            .col = @enumFromInt(@min(col, FM_OP_COLS - 1)),
        } },
    };
}

/// The cursor's table column, or null when it is not in the table (the
/// scroll's input). The SID row reads its HEARD.
pub fn fmTableCol(ed: *const Editor) ?u8 {
    if (offGrid(ed.zone) or ed.face != .fm) return null;
    if (ed.fm_row == FM_SID_ROW) return @intFromEnum(FmCol.heard);
    if (ed.fm_row < FM_OP_ROW) return null;
    return @min(ed.fm_col, FM_OP_COLS - 1);
}

/// Does a LINK cell write the SID's register (% of the note) rather than
/// an operator's phase (an FM index)?
pub fn fmLinkIntoSid(p: *const Patch, k: u8) bool {
    const e = fmEdge(p, k) orelse return false;
    return e.to == .sid;
}

/// THE EIGHT WAVES the WAVE cell cycles: the four shapes, then a pulse at
/// four duties. A pulse at any other duty (a `.zon` can carry one) shows
/// `pNN` and sits on the cycle at its nearest neighbour.
pub const FM_WAVES = 8;
const PULSE_DUTIES = [4]u8{ 10, 25, 75, 90 };

pub fn fmWaveIndex(o: *const dust.FmOp) i32 {
    return switch (o.wave) {
        .sine => 0,
        .tri => 1,
        .saw => 2,
        .square => 3,
        .pulse => if (o.duty < 18) 4 else if (o.duty <= 50) 5 else if (o.duty < 83) 6 else 7,
    };
}

fn fmSetWave(o: *dust.FmOp, idx: i32) void {
    switch (idx) {
        0 => o.wave = .sine,
        1 => o.wave = .tri,
        2 => o.wave = .saw,
        3 => o.wave = .square,
        else => {
            o.wave = .pulse;
            o.duty = PULSE_DUTIES[@intCast(std.math.clamp(idx, 4, 7) - 4)];
        },
    }
}

/// One FM cell's alphabet and rails, in the face's own fixed-point units:
/// CARRIER x100, RATIO x1000, FIXED x10 Hz, a LINK x100 as an FM index or
/// whole % into the SID, FDBK and HEARD x100. Coarse is SHIFT+UP/DOWN.
pub fn fmSpec(p: *const Patch, c: FmCell) Slot {
    const d: Field = .name; // this face has no `Field` (the MACRO idiom)
    return switch (c) {
        .on, .lock => .{ .f = d, .row = 0, .col = 0, .kind = .flag, .max = 1, .coarse = 1 },
        .algo => .{ .f = d, .row = 0, .col = 0, .kind = .cycle, .max = fm.ALGOS.len - 1, .coarse = 1 },
        .retrig => .{ .f = d, .row = 0, .col = 0, .kind = .cycle, .max = 1, .coarse = 1 },
        .floor => .{ .f = d, .row = 0, .col = 0, .kind = .cycle, .max = 2, .coarse = 1 },
        .carrier => .{ .f = d, .row = 0, .col = 0, .kind = .dec, .min = 1, .max = 6400, .coarse = 100 },
        .link => |k| if (fmLinkIntoSid(p, k))
            .{ .f = d, .row = 0, .col = 0, .kind = .sdec, .min = -10000, .max = 10000, .coarse = 10 }
        else
            .{ .f = d, .row = 0, .col = 0, .kind = .sdec, .min = -6400, .max = 6400, .coarse = 100 },
        .sid_heard => .{ .f = d, .row = 0, .col = 0, .kind = .sdec, .min = -1600, .max = 1600, .coarse = 10 },
        // the sources cycle --, OP1..OP4, SID; a SYNC takes an operator's
        // cycle, so it stops at OP4. The amounts are the registers' own
        // units, the VOICE face's PW and filter coarse steps
        .pw_src, .cut_src => .{ .f = d, .row = 0, .col = 0, .kind = .cycle, .max = 5, .coarse = 1 },
        .sync_src => .{ .f = d, .row = 0, .col = 0, .kind = .cycle, .max = 4, .coarse = 1 },
        .pw_amt => .{ .f = d, .row = 0, .col = 0, .kind = .sdec, .min = -dust.FM_PW_MAX, .max = dust.FM_PW_MAX, .coarse = 256 },
        .cut_amt => .{ .f = d, .row = 0, .col = 0, .kind = .sdec, .min = -dust.FM_CUT_MAX, .max = dust.FM_CUT_MAX, .coarse = 128 },
        .op => |o| switch (o.col) {
            .wave => .{ .f = d, .row = 0, .col = 0, .kind = .cycle, .max = FM_WAVES - 1, .coarse = 1 },
            .ratio => .{ .f = d, .row = 0, .col = 0, .kind = .dec, .min = 1, .max = 64000, .coarse = 1000 },
            .fixed => .{ .f = d, .row = 0, .col = 0, .kind = .dec, .min = 0, .max = 200000, .coarse = 100 },
            .detune => .{ .f = d, .row = 0, .col = 0, .kind = .sdec, .min = -2400, .max = 2400, .coarse = 100 },
            .a, .d, .r => .{ .f = d, .row = 0, .col = 0, .kind = .dec, .min = 0, .max = 65535, .coarse = 100 },
            .s => .{ .f = d, .row = 0, .col = 0, .kind = .dec, .min = 0, .max = 100, .coarse = 10 },
            .fdbk => .{ .f = d, .row = 0, .col = 0, .kind = .sdec, .min = -6400, .max = 6400, .coarse = 10 },
            .heard => .{ .f = d, .row = 0, .col = 0, .kind = .sdec, .min = -1600, .max = 1600, .coarse = 10 },
        },
    };
}

/// A float as the face's integer: scaled, rounded, railed — and a NaN or
/// an infinity from a hand-edited `.zon` reads 0, never a trap
/// (`@intFromFloat` out of range is undefined: GOTCHAS, `Slot.modI`).
fn fixOf(x: f32, scale: f64, s: Slot) i32 {
    if (!std.math.isFinite(x)) return std.math.clamp(0, s.min, s.max);
    const v = std.math.clamp(@round(@as(f64, x) * scale), @as(f64, @floatFromInt(s.min)), @as(f64, @floatFromInt(s.max)));
    return @intFromFloat(v);
}

fn linkScale(p: *const Patch, k: u8) f64 {
    return if (fmLinkIntoSid(p, k)) 1 else 100;
}

pub fn fmValue(p: *const Patch, c: FmCell) i32 {
    const s = fmSpec(p, c);
    const f = &p.fm;
    return switch (c) {
        .on => @intFromBool(f.on),
        .lock => @intFromBool(f.lock),
        .algo => @min(@intFromEnum(f.algo), fm.ALGOS.len - 1),
        .retrig => @intFromEnum(f.retrig),
        .floor => @intFromEnum(f.floor),
        .carrier => fixOf(f.carrier, 100, s),
        .link => |k| if (fmEdgeIndex(p, k)) |e| fixOf(f.amt[e], linkScale(p, k), s) else 0,
        .sid_heard => fixOf(f.out[fm.MAX_OPS], 100, s),
        .pw_src => @intFromEnum(f.pw_src),
        .cut_src => @intFromEnum(f.cut_src),
        .sync_src => @min(@intFromEnum(f.sync_src), 4),
        .pw_amt => std.math.clamp(f.pw_amt, s.min, s.max),
        .cut_amt => std.math.clamp(f.cut_amt, s.min, s.max),
        .op => |o| blk: {
            const op = &f.ops[@min(o.i, fm.MAX_OPS - 1)];
            const i = @min(o.i, fm.MAX_OPS - 1);
            break :blk switch (o.col) {
                .wave => fmWaveIndex(op),
                .ratio => fixOf(op.ratio, 1000, s),
                .fixed => fixOf(op.hz, 10, s),
                .detune => std.math.clamp(op.detune, s.min, s.max),
                .a => op.env[0],
                .d => op.env[1],
                .s => @min(op.env[2], 100),
                .r => op.env[3],
                .fdbk => fixOf(f.fb[i], 100, s),
                .heard => fixOf(f.out[i], 100, s),
            };
        },
    };
}

/// ... and back in: the one cell, railed, written as the patch's float.
/// ALGO goes through `FmPatch.setAlgo`, so a fresh pick brings its own
/// amounts and mix (an algorithm's links are not another's).
pub fn fmStore(p: *Patch, c: FmCell, raw: i32) void {
    const s = fmSpec(p, c);
    const v = std.math.clamp(raw, s.min, s.max);
    const vf: f32 = @floatFromInt(v);
    const f = &p.fm;
    switch (c) {
        .on => f.setOn(v != 0),
        .retrig => f.retrig = @enumFromInt(@as(u8, @intCast(v))),
        .lock => f.lock = v != 0,
        .algo => {
            const a: dust.FmAlgo = @enumFromInt(@as(u8, @intCast(v)));
            if (a != f.algo) f.setAlgo(a);
        },
        .floor => f.floor = @enumFromInt(@as(u2, @intCast(v))),
        .carrier => f.carrier = vf / 100,
        .link => |k| if (fmEdgeIndex(p, k)) |e| {
            f.amt[e] = @floatCast(@as(f64, vf) / linkScale(p, k));
        },
        .sid_heard => f.out[fm.MAX_OPS] = vf / 100,
        .pw_src => f.pw_src = @enumFromInt(@as(u8, @intCast(v))),
        .cut_src => f.cut_src = @enumFromInt(@as(u8, @intCast(v))),
        .sync_src => f.sync_src = @enumFromInt(@as(u8, @intCast(v))),
        .pw_amt => f.pw_amt = @intCast(v),
        .cut_amt => f.cut_amt = @intCast(v),
        .op => |o| {
            const i = @min(o.i, fm.MAX_OPS - 1);
            const op = &f.ops[i];
            switch (o.col) {
                .wave => fmSetWave(op, v),
                .ratio => op.ratio = vf / 1000,
                .fixed => op.hz = vf / 10,
                .detune => op.detune = @intCast(v),
                .a => op.env[0] = @intCast(v),
                .d => op.env[1] = @intCast(v),
                .s => op.env[2] = @intCast(v),
                .r => op.env[3] = @intCast(v),
                .fdbk => f.fb[i] = vf / 100,
                .heard => f.out[i] = vf / 100,
            }
        },
    }
}

/// What BACKSPACE, DELETE and `.` put back: the operator's own default
/// (`dust.FmOp{}`), and 0 for an amount — a link, a feedback or a level
/// at 0 is OFF, which is what clearing one means. ALGO has no clear.
fn fmClearValue(c: FmCell) ?i32 {
    const o0: dust.FmOp = .{};
    return switch (c) {
        .algo => null,
        .on, .retrig => 0,
        .lock => 1,
        .floor => 0,
        .carrier => 100,
        .link, .sid_heard => 0,
        .pw_src, .pw_amt, .cut_src, .cut_amt, .sync_src => 0,
        .op => |o| switch (o.col) {
            .wave => 0,
            .ratio => 1000,
            .fixed, .detune, .fdbk, .heard => 0,
            .a => o0.env[0],
            .d => o0.env[1],
            .s => o0.env[2],
            .r => o0.env[3],
        },
    };
}

/// Is this cell's value OFF — a link, a feedback or a level at 0, a FIXED
/// that follows the note? The face greys it (`theme.value_off`).
pub fn fmCellOff(p: *const Patch, c: FmCell) bool {
    return switch (c) {
        .link, .sid_heard => fmValue(p, c) == 0,
        // a target with no source, or a source with no amount, is off
        .pw_src, .pw_amt => p.fm.pw_src == .none or p.fm.pw_amt == 0,
        .cut_src, .cut_amt => p.fm.cut_src == .none or p.fm.cut_amt == 0,
        .sync_src => p.fm.sync_src == .none,
        .op => |o| switch (o.col) {
            .fixed, .fdbk, .heard => fmValue(p, c) == 0,
            // a fixed frequency overrides the ratio
            .ratio => fmValue(p, .{ .op = .{ .i = o.i, .col = .fixed } }) != 0,
            else => false,
        },
        else => false,
    };
}

/// A signed fixed-point integer as text: `-1.50`, `2.760`, `0.00`.
fn fixText(buf: []u8, v: i32, decimals: u8) []const u8 {
    const mag: u32 = @abs(v);
    const sign: []const u8 = if (v < 0) "-" else "";
    return switch (decimals) {
        1 => std.fmt.bufPrint(buf, "{s}{d}.{d}", .{ sign, mag / 10, mag % 10 }),
        3 => std.fmt.bufPrint(buf, "{s}{d}.{d:0>3}", .{ sign, mag / 1000, mag % 1000 }),
        else => std.fmt.bufPrint(buf, "{s}{d}.{d:0>2}", .{ sign, mag / 100, mag % 100 }),
    } catch "?";
}

pub fn floorName(fl: fm.Floor) []const u8 {
    return switch (fl) {
        .clamp => "clamp",
        .reflect => "reflect",
        .wrap => "wrap",
    };
}

pub fn fmWaveName(o: *const dust.FmOp, buf: []u8) []const u8 {
    return switch (o.wave) {
        .sine => "sine",
        .tri => "tri",
        .saw => "saw",
        .square => "square",
        .pulse => std.fmt.bufPrint(buf, "p{d}", .{@min(o.duty, 99)}) catch "pulse",
    };
}

/// The cell as the face draws it.
pub fn fmText(p: *const Patch, c: FmCell, buf: []u8) []const u8 {
    const v = fmValue(p, c);
    return switch (c) {
        .on, .lock => if (v != 0) "on" else "--",
        .algo => fmAlgo(p).name,
        .retrig => p.fm.retrig.label(),
        .floor => floorName(p.fm.floor),
        .carrier => fixText(buf, v, 2),
        .link => |k| if (fmLinkIntoSid(p, k))
            std.fmt.bufPrint(buf, "{d}", .{v}) catch "?"
        else
            fixText(buf, v, 2),
        .sid_heard => fixText(buf, v, 2),
        .pw_src => fmSrcName(p.fm.pw_src),
        .cut_src => fmSrcName(p.fm.cut_src),
        .sync_src => fmSrcName(p.fm.sync_src),
        .pw_amt, .cut_amt => std.fmt.bufPrint(buf, "{s}{d}", .{ @as([]const u8, if (v > 0) "+" else ""), v }) catch "?",
        .op => |o| switch (o.col) {
            .wave => fmWaveName(&p.fm.ops[@min(o.i, fm.MAX_OPS - 1)], buf),
            .ratio => fixText(buf, v, 3),
            .fixed => if (v == 0) "--" else fixText(buf, v, 1),
            .detune => std.fmt.bufPrint(buf, "{s}{d}", .{ @as([]const u8, if (v > 0) "+" else ""), v }) catch "?",
            .a, .d, .s, .r => std.fmt.bufPrint(buf, "{d}", .{v}) catch "?",
            .fdbk, .heard => fixText(buf, v, 2),
        },
    };
}

/// A node as the face spells it: `OP1`, `SID`, `BEND`.
pub fn nodeName(n: fm.Node) []const u8 {
    return switch (n) {
        .op1 => "OP1",
        .op2 => "OP2",
        .op3 => "OP3",
        .op4 => "OP4",
        .sid => "SID",
        .bend => "BEND",
    };
}

/// THE SID'S WAVE, as the SID row shows it — READ-ONLY on this face: the
/// VOICE face's WAVE row owns the $D404 byte (one fact, one owner, s86),
/// and FM rewrites only the frequency register. One name when the three
/// voices agree (`tri`), each voice's when they do not (`tri / saw / tri`);
/// a combined waveform in the VOICE face's own letters (`PS`), and the
/// ring, sync and test bits as words, because under FM they change the
/// sound as much as the shape does.
pub fn sidWaveText(p: *const Patch, buf: []u8) []const u8 {
    const same = p.wave_base[0] == p.wave_base[1] and p.wave_base[1] == p.wave_base[2];
    var n: usize = 0;
    for (0..3) |v| {
        if (same and v > 0) break;
        if (v > 0) n += (std.fmt.bufPrint(buf[n..], " / ", .{}) catch return buf[0..n]).len;
        n += (sidWaveName(p.wave_base[v], buf[n..]) catch return buf[0..n]).len;
    }
    return buf[0..n];
}

fn sidWaveName(b: u8, buf: []u8) ![]const u8 {
    // a combination spells its bits in the VOICE face's letters
    var lb: [4]u8 = undefined;
    var k: usize = 0;
    for (0..4) |i| {
        if (b & (@as(u8, 0x80) >> @intCast(i)) != 0) {
            lb[k] = WAVE_BITS[i];
            k += 1;
        }
    }
    const shape: []const u8 = switch (b & 0xF0) {
        0x00 => "none",
        0x10 => "tri",
        0x20 => "saw",
        0x40 => "pulse",
        0x80 => "noise",
        else => lb[0..k],
    };
    var n = (try std.fmt.bufPrint(buf, "{s}", .{shape})).len;
    if (b & 0x04 != 0) n += (try std.fmt.bufPrint(buf[n..], " ring", .{})).len;
    if (b & 0x02 != 0) n += (try std.fmt.bufPrint(buf[n..], " sync", .{})).len;
    if (b & 0x08 != 0) n += (try std.fmt.bufPrint(buf[n..], " test", .{})).len;
    return buf[0..n];
}

/// A SID IN source as the face spells it.
pub fn fmSrcName(s: dust.FmSrc) []const u8 {
    return switch (s) {
        .none => "--",
        .op1 => "OP1",
        .op2 => "OP2",
        .op3 => "OP3",
        .op4 => "OP4",
        .sid => "SID",
    };
}

/// `OP2>OP1`, the k-th edge's name.
pub fn fmEdgeName(p: *const Patch, k: u8, buf: []u8) []const u8 {
    const e = fmEdge(p, k) orelse return "";
    return std.fmt.bufPrint(buf, "{s}>{s}", .{ nodeName(e.from), nodeName(e.to) }) catch "?";
}

fn fmKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    const c = fmAt(p, ed.fm_row, ed.fm_col);
    const s = fmSpec(p, c);
    switch (s.kind) {
        .cycle, .flag => {
            if (ch == '.') {
                fmStore(out, c, fmClearValue(c) orelse return .pass);
                return .{ .write = .fm };
            }
            const d = hexNibble(ch) orelse return .pass;
            if (d > s.max) return .pass;
            fmStore(out, c, d);
            return .{ .write = .fm };
        },
        else => {
            if (ch == '.') {
                fmStore(out, c, fmClearValue(c) orelse 0);
                ed.typing = false;
                return .{ .write = .fm };
            }
            if (ch == '-' and s.kind != .sdec) return .pass;
            fmStore(out, c, signed.key(ed, ch, fmValue(p, c), 10) orelse return .pass);
            return .{ .write = .fm };
        },
    }
}

/// SHIFT+arrows on the FM face — LSDJ everywhere: LEFT/RIGHT one raw step
/// (0.001 of a ratio, 0.01 of an index), UP/DOWN the cell's coarse step
/// (a whole ratio, a whole index, a semitone, 100 ms). The enums cycle.
fn fmNudge(ed: *Editor, p: *const Patch, out: *Patch, delta: i32, coarse: bool) Action {
    const c = fmAt(p, ed.fm_row, ed.fm_col);
    const s = fmSpec(p, c);
    const step: i32 = if (coarse) s.coarse else 1;
    const v = fmValue(p, c) + delta * step;
    const next = if (s.kind == .cycle or s.kind == .flag)
        @mod(v, s.max + 1)
    else
        std.math.clamp(v, s.min, s.max);
    fmStore(out, c, next);
    return .{ .write = .fm };
}

/// The FM face's hint line: what the cell is, and what its number is
/// relative to (m64's rule — a number says what it is relative to).
fn describeFm(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    const c = fmAt(p, ed.fm_row, ed.fm_col);
    const off = !p.fm.on and c != .on;
    if (off and c != .algo)
        return "dim: FM is off (top left) - the patch is plain DUST";
    return switch (c) {
        .on => if (p.fm.on)
            "FM on: the operators below play this patch (saved v2)"
        else
            "FM off: plain DUST, saved v1 - ENTER, 1 or SHIFT+arrows turns it on",
        .algo => "a new ALGO resets the LINK amounts and HEARD levels",
        .retrig => switch (p.fm.retrig) {
            .gate => "a note over a held one does not strike the operators",
            .note => "every note strikes the operators, over a held one too",
        },
        .carrier => "the SID's pitch: the note x this (the operators keep the note)",
        .floor => if (!fmIntoSid(p))
            "dim: nothing in this ALGO goes into the SID's register"
        else
            "at 0 Hz the SID's register clamps, reflects or wraps (the 6502's add)",
        .lock => if (!fmIntoSid(p))
            "dim: nothing in this ALGO goes into the SID's register"
        else
            "PITCH LOCK: deep FM into the SID keeps the note in tune",
        .link => |k| blk: {
            const e = fmEdge(p, k) orelse break :blk "a link";
            var nb: [12]u8 = undefined;
            const name = fmEdgeName(p, k, &nb);
            const from = nodeName(e.from);
            if (name.len == 0) break :blk "a link";
            break :blk switch (e.to) {
                .sid => if (e.from == .sid)
                    std.fmt.bufPrint(buf, "{s} - the SID's sound into its own frequency: % of the note (100 = 0 Hz)", .{name})
                else
                    std.fmt.bufPrint(buf, "{s} - {s} into the SID's frequency: % of the note (100 = 0 Hz)", .{ name, from }),
                .bend => std.fmt.bufPrint(buf, "{s} - {s} bends the SID's output after the chip: an FM index (0 = off)", .{ name, from }),
                else => std.fmt.bufPrint(buf, "{s} - {s} moves {s}'s phase: an FM index (0 = off)", .{
                    name, if (e.from == .sid) "the SID's sound" else from, nodeName(e.to),
                }),
            } catch "a link";
        },
        .sid_heard => "the SID's level in the mix: 1.00 full, 0 not heard - its wave is set on VOICE",
        .pw_src => "PW: what swings each voice's pulse width every sample - an operator, or the SID's own sound",
        .pw_amt => if (p.fm.pw_src == .none)
            "dim: PW has no source - pick one to its left"
        else
            "how far, in pulse-width steps over VOICE's PW - on a pulse voice; a source AT the note barely moves the edge",
        .cut_src => "CUT: what swings the filter cutoff every sample - voice 1's operators (the chip has one filter)",
        .cut_amt => if (p.fm.cut_src == .none)
            "dim: CUT has no source - pick one to its left"
        else
            "how far, in cutoff units (0-2047) over the filter's own - heard through a voice the filter routes",
        .sync_src => if (p.fm.sync_src == .none)
            "SYNC: pick an operator - each of its cycles restarts the SID voice (hard sync)"
        else
            std.fmt.bufPrint(buf, "SYNC: {s}'s cycle restarts the SID - the pitch is {s}'s, CARRIER the timbre", .{
                fmSrcName(p.fm.sync_src), fmSrcName(p.fm.sync_src),
            }) catch "SYNC: hard sync",
        .op => |o| blk: {
            const n = @as(usize, o.i) + 1;
            if (!fmOpUsed(p, o.i) and o.col != .fdbk and o.col != .heard)
                break :blk std.fmt.bufPrint(buf, "dim: OP{d} is not in this ALGO - give it FDBK or HEARD to use it", .{n}) catch "dim";
            break :blk switch (o.col) {
                .wave => std.fmt.bufPrint(buf, "OP{d}'s wave: sine tri saw square, or a pulse at a duty (p10 p25 p75 p90)", .{n}),
                .ratio => if (fmCellOff(p, c))
                    std.fmt.bufPrint(buf, "dim: OP{d} has a FIXED frequency, so the ratio is not used", .{n})
                else
                    std.fmt.bufPrint(buf, "OP{d}'s frequency: the note x this ratio (1.000 = the note)", .{n}),
                .fixed => std.fmt.bufPrint(buf, "OP{d} at a fixed frequency, Hz - -- follows the note (. clears it)", .{n}),
                .detune => std.fmt.bufPrint(buf, "OP{d}'s detune, cents (100 = a semitone)", .{n}),
                .a => std.fmt.bufPrint(buf, "OP{d}'s attack, ms - from 0 to full", .{n}),
                .d => std.fmt.bufPrint(buf, "OP{d}'s decay, ms - from full down to S", .{n}),
                .s => std.fmt.bufPrint(buf, "OP{d}'s sustain, % of full - held while the note is", .{n}),
                .r => std.fmt.bufPrint(buf, "OP{d}'s release, ms - after the note ends", .{n}),
                .fdbk => std.fmt.bufPrint(buf, "OP{d} feeds back into its own phase: an FM index (0 = off)", .{n}),
                .heard => std.fmt.bufPrint(buf, "OP{d}'s level in the mix: 1.00 = a full SID voice, 0 = not heard", .{n}),
            } catch "the operator";
        },
    };
}

/// The LFO rails, in whichever unit the rate is spelled.
pub fn clampLfoRate(v: f32, mode: dust.RateMode) f32 {
    return switch (mode) {
        .hz => std.math.clamp(v, dust.LFO_MIN_HZ, dust.LFO_MAX_HZ),
        .per_tick, .per_row => std.math.clamp(v, dust.RATE_MIN_DIV, dust.RATE_MAX_DIV),
    };
}

// ------------------------------------------------------------- the cursor

/// `.syn` is THE SLOT SELECTOR's chip at the strip row's right end
/// (s92, m64: *"I can not reach the instance switcher with the
/// cursor"*) — a stop of its own, one RIGHT past the last face, the
/// subtune picker's idiom. The slot it picks is VIEW state
/// (`hud.State.dust_slot`), so the reducer only owns the cursor; the
/// caller owns the switch.
pub const Zone = enum { strip, syn, osc, head, steps, rare };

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
    /// THE STRIP is a cursor stop, not a key (the I## precedent).
    zone: Zone = .steps,
    /// VOICE: the index into FIELDS. Also where the strip's DOWN lands.
    cur: usize = 0,
    /// TABLES: which column, and where the cursor stands in it.
    tab: Table = .wave,
    head_row: u8 = 0,
    head_col: u8 = 0,
    row: u8 = 0,
    col: u8 = 0,
    /// PER-TABLE VIEWPORTS (m64's call, §6.2): four tables scrolling
    /// independently, so a long wave table does not drag the short
    /// filter one off the screen.
    scroll: [dust.TABLES]u8 = @splat(0),
    /// MOD: where the cursor stands on the fourteen-row stack, and how
    /// far that stack has scrolled under the pinned RESOLUTION panel.
    mod_row: u8 = 0,
    mod_col: u8 = 0,
    mod_scroll: u8 = 0,
    /// MACRO (XIII.e): the seventeen-row stack — VELOCITY, then the
    /// sixteen `SFx` slots — and how far it has scrolled.
    mac_row: u8 = 0,
    mac_col: u8 = 0,
    mac_scroll: u8 = 0,
    /// FM (XXX.2b): the eight-row face — FM/ALGO, CARRIER/FLOOR/LOCK, the
    /// LINKs, OP1..OP4, the SID — and the column. There is no scroll to
    /// keep: the sideways one is computed from these (`fmFirstCol`).
    fm_row: u8 = 0,
    fm_col: u8 = 0,
    /// How many characters of the cursor's LABEL have been typed (the
    /// patch name's own rule, one field over).
    label_len: u8 = 0,
    /// Follow the playhead on the cursor's column ('f'), off by default.
    follow: bool = false,
    /// The typing session (smpedit's rules): the first digit REPLACES,
    /// the rest shift in.
    typing: bool = false,
    digits: u8 = 0,
    sign: signed.Sign = .{},
    name_len: u8 = 0,
};

/// Is the cursor sitting on something that takes digits with nothing
/// typed yet? (The caller asks before letting a digit fall through to a
/// hotkey.)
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
    ed.label_len = @intCast(bindAt(p, ed.mac_row).labelTrim().len);
    ed.fm_row = @min(ed.fm_row, FM_ROWS - 1);
    if (ed.fm_row != FM_SID_ROW) ed.fm_col = @min(ed.fm_col, fmCols(p, ed.fm_row) - 1);
    if (ed.face != .tables and ed.zone == .head) ed.zone = .steps;
    if (ed.face != .voice and ed.zone == .rare) ed.zone = .steps; // the row is VOICE's
}

/// The APPEND ROW — one past the last step, where typing GROWS the
/// table (the SWI tables' idiom, and s80's ruling that a nudge on the
/// dots row BIRTHS the row). Never past the table's own capacity.
pub fn appendRow(p: *const Patch, tb: Table) u8 {
    const len = p.clockAt(tb).len;
    return if (len >= dust.TABLE_LEN) @intCast(dust.TABLE_LEN - 1) else len;
}

// ------------------------------------------------------------- navigation

/// UP/DOWN. Returns false when the move would leave the editor (the
/// caller hands the cursor back to the rack, ESC's road).
pub fn moveVert(ed: *Editor, p: *const Patch, dy: i8) bool {
    ed.typing = false;
    ed.digits = 0;
    if (ed.zone == .rare) {
        // UP walks back onto the field DOWN left; the floor holds
        if (dy < 0) ed.zone = .steps;
        return true;
    }
    if (onStrip(ed.zone)) {
        if (dy < 0) return false; // UP off the strip row: back to the rack
        ed.zone = if (ed.face == .tables) .head else .steps;
        return true;
    }
    if (ed.face == .mod) {
        // ONE STACKED PAGE: four LFOs, two envelopes, eight routes, and
        // the cursor walks straight down through all fourteen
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
        // the same stacked page, one face over: VELOCITY at the head,
        // then the sixteen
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
    if (ed.face == .fm) {
        // eight rows straight down. A row with fewer cells clamps the
        // column (the MOD face's rule); the SID row keeps it, because its
        // one cell sits under the HEARD column and UP should land back
        // where DOWN left
        if (dy < 0) {
            if (ed.fm_row == 0) {
                ed.zone = .strip;
                return true;
            }
            ed.fm_row -= 1;
        } else {
            ed.fm_row = @min(ed.fm_row + 1, FM_ROWS - 1);
        }
        if (ed.fm_row != FM_SID_ROW) ed.fm_col = @min(ed.fm_col, fmCols(p, ed.fm_row) - 1);
        return true;
    }
    if (ed.face != .tables) {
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
    if (ed.zone == .head) {
        if (dy < 0) {
            if (ed.head_row == 0) {
                ed.zone = .strip;
            } else ed.head_row -= 1;
        } else if (ed.head_row + 1 < HEAD_ROWS) {
            ed.head_row += 1;
        } else {
            ed.zone = .steps;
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

/// LEFT/RIGHT. On the TABLES face, walking off a column's edge steps to
/// the next TABLE — the four are one face, so the cursor crosses them
/// the way it crosses fields. Returns false when the move would leave
/// the editor to the left (the rack's road back).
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
        if (dx < 0) ed.zone = .strip else ed.zone = .syn;
        return true;
    }
    if (ed.zone == .strip) {
        // the strip's own LEFT/RIGHT turns the PAGE — the I## selector's
        // CLAMP, not a wrap (s92, m64's ask): LEFT off the first face
        // leaves for the patches list, the same left edge every face
        // body already has, so walking left always LANDS somewhere.
        // RIGHT past the LAST face steps onto [OSC], and one more onto
        // THE SLOT SELECTOR's chip.
        const n: i32 = @intCast(N_FACES);
        const i: i32 = @intFromEnum(ed.face) + dx;
        if (i < 0) return false;
        if (i >= n) {
            ed.zone = .osc;
            return true;
        }
        ed.face = @enumFromInt(@as(u3, @intCast(i)));
        clamp(ed, p);
        return true;
    }
    if (ed.face == .mod) {
        const wide = modCols(ed.mod_row);
        const want = @as(i32, ed.mod_col) + dx;
        if (want < 0) return false; // off the left edge: back to the rack
        if (want < wide) ed.mod_col = @intCast(want);
        return true;
    }
    if (ed.face == .macro) {
        const want = @as(i32, ed.mac_col) + dx;
        if (want < 0) return false; // off the left edge: back to the rack
        if (want < MACRO_COLS) ed.mac_col = @intCast(want);
        ed.label_len = @intCast(bindAt(p, ed.mac_row).labelTrim().len);
        return true;
    }
    if (ed.face == .fm) {
        // the SID row is one cell: it holds (LEFT out of it would land
        // in the rack from the far right of the table)
        if (ed.fm_row == FM_SID_ROW) return true;
        const want = @as(i32, ed.fm_col) + dx;
        if (want < 0) return false; // off the left edge: back to the rack
        if (want < fmCols(p, ed.fm_row)) ed.fm_col = @intCast(want);
        return true;
    }
    if (ed.face != .tables) {
        const cur = slotOf(ed.cur);
        if (dx < 0 and ed.cur == 0) return false; // out to the rack
        const want: i32 = @as(i32, cur.col) + dx;
        for (FIELDS, 0..) |s, i| {
            if (s.row == cur.row and s.col == want) {
                ed.cur = i;
                return true;
            }
        }
        // no neighbour on this row: walk the list itself, so no field is
        // ever unreachable by arrows alone
        if (dx > 0 and ed.cur + 1 < FIELDS.len) ed.cur += 1;
        if (dx < 0 and ed.cur > 0) ed.cur -= 1;
        return true;
    }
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
    if (nt >= dust.TABLES) return true; // the last table's right edge holds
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

// ---------------------------------------------------------------- edits

/// WHAT an edit touched — the caller turns this into one undo record
/// and one receipt.
pub const What = union(enum) {
    name,
    field: Field,
    clock: Table,
    step: struct { tab: Table, row: u8 },
    /// A structural row op: the whole table AND its clock moved.
    table: Table,
    // XIII.c — one whole LFO / envelope / route per record. The EQ's
    // rule: the target of the gesture is the OBJECT, because arming an
    // LFO by giving it a shape and then turning its rate is two presses
    // on one thing, and a diffed line reads better than four.
    lfo: u8,
    env: u8,
    route: u8,
    /// XIII.e — one whole BINDING per record, for the same reason: a
    /// macro is addressed and then ranged, which is three presses on
    /// one object. Row 0 is VELOCITY's.
    bind: u8,
    /// XXX.2b — the WHOLE FM section, one object per record: an
    /// algorithm is picked and then dialed, and the record is the
    /// section before and after (`FmPatch`, ~150 bytes).
    fm,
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

fn clampTo(v: i32, s: Slot) i32 {
    return std.math.clamp(v, s.min, s.max);
}

/// One printable key. `out` starts as a copy of `p` and ends as the
/// patch to store.
/// s102 — is the cursor ON A TEXT FIELD (the NAME, a macro LABEL)?
/// The one spot the JAM-mode piano yields: text keeps its whole
/// alphabet in both modes, SPACE included. Mirrors key()'s routing —
/// a cell answers true here exactly when key() would type into text.
pub fn onTextField(ed: *const Editor, p: *const Patch) bool {
    if (offGrid(ed.zone)) return false;
    if (ed.face == .macro)
        return macroSpec(p, @min(ed.mac_row, MACRO_ROWS - 1), @min(ed.mac_col, MACRO_COLS - 1)).kind == .text;
    if (ed.face == .voice) return slotOf(ed.cur).kind == .text;
    return false; // MOD and the tables speak hex/dec only
}

pub fn key(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    out.* = p.*;
    if (offGrid(ed.zone)) return .pass;
    if (ed.face == .macro) return macroKey(ed, p, out, ch);
    if (ed.face == .mod) return modKey(ed, p, out, ch);
    if (ed.face == .fm) return fmKey(ed, p, out, ch);
    if (ed.face == .voice) return voiceKey(ed, p, out, ch);
    if (ed.zone == .head) return headKey(ed, p, out, ch);
    return stepKey(ed, p, out, ch);
}

/// What one MOD edit changed, as the record its object wants.
fn modWhat(c: ModCell) What {
    return switch (c.zone) {
        .lfo => .{ .lfo = c.idx },
        .env => .{ .env = c.idx },
        .route => .{ .route = c.idx },
    };
}

/// One printable key on the MOD face. Every cell takes the dialect its
/// number is in: a time in MILLISECONDS is decimal, a phase is a
/// register and reads hex, an amount is decimal in the DESTINATION's own
/// units, and an enum takes the digit of the entry you want.
fn modKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    const c = modAt(ed.mod_row, ed.mod_col);
    const s = modSpec(p, c);
    const what = modWhat(c);
    if (s.kind == .rate) {
        const l = &out.lfos[@min(c.idx, dust.LFOS - 1)];
        const old = p.lfos[@min(c.idx, dust.LFOS - 1)];
        if (ch == '.') {
            l.rate = clampLfoRate(0, old.rate_mode);
            ed.typing = false;
            return .{ .write = what };
        }
        if (ch < '0' or ch > '9') return .pass;
        const d: f32 = @floatFromInt(ch - '0');
        const base: f32 = if (ed.typing) old.rate else 0;
        l.rate = clampLfoRate(base * 10 + d, old.rate_mode);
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

/// One printable key on the MACRO face. The LABEL takes text (the
/// patch name's own rule); the rest take the dialect their number is
/// in, which for MIN and MAX is the DESTINATION's own units.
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
            if (ed.label_len >= dust.BIND_LABEL)
                return .{ .refuse = "a macro label is full (12 characters)" };
            var lb = bindAt(p, row).label;
            lb[ed.label_len] = std.ascii.toUpper(ch);
            var i: usize = @as(usize, ed.label_len) + 1;
            while (i < dust.BIND_LABEL) : (i += 1) lb[i] = 0;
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
/// it says so instead of moving something else.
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

/// SHIFT+arrows on the MOD face — LSDJ everywhere, including the two
/// vocabularies (they cycle, and the picker on ENTER is the teacher).
fn modNudge(ed: *Editor, p: *const Patch, out: *Patch, delta: i32, coarse: bool) Action {
    const c = modAt(ed.mod_row, ed.mod_col);
    const s = modSpec(p, c);
    const what = modWhat(c);
    if (s.kind == .rate) {
        const old = p.lfos[@min(c.idx, dust.LFOS - 1)];
        const l = &out.lfos[@min(c.idx, dust.LFOS - 1)];
        if (coarse) {
            // a rate is MULTIPLICATIVE to the ear (the tables' own rule)
            const f: f32 = if (delta > 0) 2.0 else 0.5;
            l.rate = clampLfoRate(old.rate * f, old.rate_mode);
        } else {
            const step: f32 = if (old.rate_mode == .hz) 0.5 else 0.25;
            l.rate = clampLfoRate(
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

fn voiceKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    const s = slotOf(ed.cur);
    switch (s.kind) {
        // THE GRAIN CLOCK — the one f32 on this face. Digits shift in
        // decimally the way the LFO's own rate does, '.' zeroes it back
        // onto its floor.
        .rate => {
            if (ch == '.') {
                out.grain_hz = clampGrainRate(0);
                ed.typing = false;
                return .{ .write = .{ .field = s.f } };
            }
            if (ch < '0' or ch > '9') return .pass;
            const d: f32 = @floatFromInt(ch - '0');
            const base: f32 = if (ed.typing) p.grain_hz else 0;
            out.grain_hz = clampGrainRate(base * 10 + d);
            ed.typing = true;
            ed.digits +|= 1;
            return .{ .write = .{ .field = s.f } };
        },
        .text => {
            if (ch < 0x20 or ch > 0x7E) return .pass;
            if (ed.name_len >= dust.NAME_LEN)
                return .{ .refuse = "the patch name is full (24 characters)" };
            var n = p.name;
            n[ed.name_len] = std.ascii.toUpper(ch);
            var i: usize = ed.name_len + 1;
            while (i < dust.NAME_LEN) : (i += 1) n[i] = 0;
            out.name = n;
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
            const shifted = (old << 4) | @as(i32, d);
            const mask: i32 = (@as(i32, 1) << @intCast(@as(u8, s.nibbles) * 4)) - 1;
            store(out, s.f, clampTo(shifted & mask, s));
            ed.typing = true;
            ed.digits +|= 1;
            return .{ .write = .{ .field = s.f } };
        },
        .dec, .sdec => {
            if (ch == '.') {
                store(out, s.f, 0);
                ed.typing = false;
                return .{ .write = .{ .field = s.f } };
            }
            if (ch == '-' and s.kind != .sdec) return .pass;
            store(out, s.f, clampTo(signed.key(ed, ch, value(p, s.f), 10) orelse return .pass, s));
            return .{ .write = .{ .field = s.f } };
        },
    }
}

/// The table header's own alphabet: hex for the row addresses (len,
/// loop, phase — they ARE row numbers), decimal for the rate (a
/// quantity in Hz or in ticks), digits for the two enums.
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
                c.rate = convertRate(old.rate, old.rate_mode, c.rate_mode);
            } else {
                if (d > 3) return .pass;
                c.dir = @enumFromInt(@as(u2, @intCast(d)));
            }
            return .{ .write = .{ .clock = ed.tab } };
        },
        .len, .loop_a, .loop_b, .ph1, .ph2, .ph3 => {
            const d = hexNibble(ch) orelse {
                if (ch != '.') return .pass;
                setHead(c, h, 0);
                ed.typing = false;
                return .{ .write = .{ .clock = ed.tab } };
            };
            const cur: u32 = if (ed.typing) getHead(old, h) else 0;
            const v: u32 = (cur << 4) | @as(u32, d);
            setHead(c, h, @intCast(@min(v & 0xFF, dust.TABLE_LEN)));
            ed.typing = true;
            ed.digits +|= 1;
            return .{ .write = .{ .clock = ed.tab } };
        },
    }
}

fn getHead(c: *const dust.TableClock, h: Head) u32 {
    return switch (h) {
        .len => c.len,
        .loop_a => c.loop_start,
        .loop_b => c.loop_end,
        .ph1 => c.phase[0],
        .ph2 => c.phase[1],
        .ph3 => c.phase[2],
        else => 0,
    };
}

fn setHead(c: *dust.TableClock, h: Head, v: u8) void {
    switch (h) {
        .len => c.len = @min(v, dust.TABLE_LEN),
        .loop_a => c.loop_start = @min(v, dust.TABLE_LEN - 1),
        .loop_b => c.loop_end = @min(v, dust.TABLE_LEN - 1),
        .ph1 => c.phase[0] = @min(v, dust.TABLE_LEN - 1),
        .ph2 => c.phase[1] = @min(v, dust.TABLE_LEN - 1),
        .ph3 => c.phase[2] = @min(v, dust.TABLE_LEN - 1),
        else => {},
    }
}

pub fn clampRate(v: f32, mode: dust.RateMode) f32 {
    return switch (mode) {
        .hz => std.math.clamp(v, dust.RATE_MIN_HZ, dust.RATE_MAX_HZ),
        .per_tick, .per_row => std.math.clamp(v, dust.RATE_MIN_DIV, dust.RATE_MAX_DIV),
    };
}

/// THE UNIT CHANGES, THE SPEED DOES NOT. Switching a table from Hz to
/// ticks-per-step converts the number instead of reinterpreting it, so
/// the table keeps running at the speed you dialed and only the way it
/// is SPELLED changes. The conversion is at IT's NOMINAL tick — tempo
/// 125 is exactly 50 Hz — because the reducer has no transport; the
/// engine then follows the song's real one.
pub const NOMINAL_TICK_HZ: f32 = 50.0;
pub const NOMINAL_ROW_TICKS: f32 = 6.0;

pub fn convertRate(v: f32, from: dust.RateMode, to: dust.RateMode) f32 {
    if (from == to) return v;
    // everything through steps-per-second
    const hz: f32 = switch (from) {
        .hz => v,
        .per_tick => if (v > 0) NOMINAL_TICK_HZ / v else NOMINAL_TICK_HZ,
        .per_row => if (v > 0) NOMINAL_TICK_HZ / (v * NOMINAL_ROW_TICKS) else NOMINAL_TICK_HZ,
    };
    const out: f32 = switch (to) {
        .hz => hz,
        .per_tick => if (hz > 0) NOMINAL_TICK_HZ / hz else 1,
        .per_row => if (hz > 0) NOMINAL_TICK_HZ / (hz * NOMINAL_ROW_TICKS) else 1,
    };
    return clampRate(out, to);
}

/// A step's own alphabet. Typing on the APPEND ROW grows the table
/// first — the way an empty table gets its first row without reaching
/// for a second key (swiedit's rule, and s80's for the dots row).
fn stepKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    const grew = ed.row >= p.clockAt(ed.tab).len;
    if (grew) {
        if (ch == '.') return .pass; // nothing to clear in the void
        if (ed.row >= dust.TABLE_LEN)
            return .{ .refuse = "the table is full (64 steps)" };
        out.clockOf(ed.tab).len = ed.row + 1;
    }
    const applied = switch (ed.tab) {
        .wave => waveKey(ed, out, ch),
        .pitch => pitchKey(ed, p, out, ch, grew),
        .pulse => pulseKey(ed, p, out, ch, grew),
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

fn waveKey(ed: *Editor, out: *Patch, ch: u8) bool {
    const s = &out.wave[ed.row];
    if (ch == '.') {
        s.* = .{}; // `··` — the step says nothing and the held value stays
        ed.typing = false;
        return true;
    }
    const d = hexNibble(ch) orelse return false;
    const old: u8 = if (ed.typing and !s.hold) s.ctrl else 0;
    s.* = .{ .hold = false, .ctrl = (old << 4) | d };
    ed.typing = true;
    ed.digits +|= 1;
    return true;
}

fn pitchKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8, grew: bool) bool {
    const s = &out.pitch[ed.row];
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
    const v = signed.key(ed, ch, if (grew) 0 else p.pitch[ed.row].value, 10) orelse return false;
    s.value = @intCast(std.math.clamp(v, -max, max));
    return true;
}

fn pitchMax(m: dust.PitchMode) i32 {
    return switch (m) {
        .rel_semitone, .glide_to => 96,
        .abs_note => 120,
        .detune_cents => 9600,
    };
}

fn pulseKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8, grew: bool) bool {
    const s = &out.pulse[ed.row];
    if (ed.col == 0) {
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
    // a pulse width IS a register: hex, and contiguous (m64, s83)
    const v = signed.key(ed, ch, if (grew) 0 else p.pulse[ed.row].value, 16) orelse return false;
    s.value = @intCast(std.math.clamp(v, -4095, 4095));
    if (ch != '-' and s.mode == .hold) s.mode = .absolute; // a value wants a mode
    return true;
}

fn filterKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8, grew: bool) bool {
    const s = &out.filter[ed.row];
    const old = if (grew) dust.FilterStep{} else p.filter[ed.row];
    switch (ed.col) {
        0 => { // CUTOFF — 11 bits, hex
            if (ch == '.') {
                s.set_cutoff = false;
                ed.typing = false;
                return true;
            }
            const d = hexNibble(ch) orelse return false;
            const base: u32 = if (ed.typing and old.set_cutoff) old.cutoff else 0;
            s.cutoff = @intCast(@min((base << 4) | @as(u32, d), 2047));
            s.set_cutoff = true;
            ed.typing = true;
            ed.digits +|= 1;
            return true;
        },
        1 => { // RESONANCE — one nibble
            if (ch == '.') {
                s.set_res = false;
                return true;
            }
            const d = hexNibble(ch) orelse return false;
            s.res = @intCast(d);
            s.set_res = true;
            return true;
        },
        2 => { // MODE — the three filter bits as one digit (LP1 BP2 HP4)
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
        else => { // ROUTE — bit per voice
            if (ch == '.') {
                s.set_route = false;
                return true;
            }
            const d = hexNibble(ch) orelse return false;
            if (d > 7) return false;
            s.route = @intCast(d);
            s.set_route = true;
            return true;
        },
    }
}

// -------------------------------------------------------------- the nudge

/// SHIFT+arrows — LSDJ everywhere (m64's rule): `fine` is ±1 from
/// LEFT/RIGHT, coarse from UP/DOWN. Every value on this page answers,
/// including the enums (they cycle) and the append row (it births the
/// step first — s80's rule).
pub fn nudge(ed: *Editor, p: *const Patch, out: *Patch, delta: i32, coarse: bool) Action {
    ed.sign = .{};
    out.* = p.*;
    if (offGrid(ed.zone)) return .pass;
    ed.typing = false;
    ed.digits = 0;
    if (ed.face == .macro) return macroNudge(ed, p, out, delta, coarse);
    if (ed.face == .mod) return modNudge(ed, p, out, delta, coarse);
    if (ed.face == .fm) return fmNudge(ed, p, out, delta, coarse);
    if (ed.face == .voice) {
        const s = slotOf(ed.cur);
        if (s.kind == .text) return .pass;
        if (s.kind == .rate) {
            // a rate is MULTIPLICATIVE to the ear (the tables' own rule):
            // coarse doubles and halves, fine walks by a whole Hz
            out.grain_hz = clampGrainRate(if (coarse)
                p.grain_hz * (if (delta > 0) @as(f32, 2.0) else 0.5)
            else
                p.grain_hz + @as(f32, @floatFromInt(delta)));
            return .{ .write = .{ .field = s.f } };
        }
        const step: i32 = if (coarse) s.coarse else 1;
        const v = value(p, s.f) + delta * step;
        const wrapped = if (s.kind == .cycle or s.kind == .flag)
            @mod(v, s.max + 1)
        else
            clampTo(v, s);
        store(out, s.f, wrapped);
        return .{ .write = .{ .field = s.f } };
    }
    if (ed.zone == .head) return headNudge(ed, p, out, delta, coarse);
    return stepNudge(ed, p, out, delta, coarse);
}

fn headNudge(ed: *Editor, p: *const Patch, out: *Patch, delta: i32, coarse: bool) Action {
    const h = headAt(ed.head_row, ed.head_col);
    const c = out.clockOf(ed.tab);
    const old = p.clockAt(ed.tab);
    switch (h) {
        .rate => {
            // a rate is MULTIPLICATIVE to the ear: coarse doubles and
            // halves, fine walks by one of whatever the unit is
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
            const n: i32 = 3;
            const i = @mod(@as(i32, @intFromEnum(old.rate_mode)) + delta, n);
            c.rate_mode = @enumFromInt(@as(u2, @intCast(i)));
            c.rate = convertRate(old.rate, old.rate_mode, c.rate_mode);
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
            setHead(c, h, @intCast(std.math.clamp(v, 0, dust.TABLE_LEN)));
            return .{ .write = .{ .clock = ed.tab } };
        },
    }
}

fn stepNudge(ed: *Editor, p: *const Patch, out: *Patch, delta: i32, coarse: bool) Action {
    const grew = ed.row >= p.clockAt(ed.tab).len;
    if (grew) {
        // THE DOTS ROW BIRTHS THE ROW (s80): a nudge on the append slot
        // makes the step and moves it in one gesture
        if (ed.row >= dust.TABLE_LEN) return .{ .refuse = "the table is full (64 steps)" };
        out.clockOf(ed.tab).len = ed.row + 1;
    }
    const step: i32 = if (coarse) 16 else 1;
    switch (ed.tab) {
        .wave => {
            const s = &out.wave[ed.row];
            const base: i32 = if (s.hold) 0 else s.ctrl;
            s.* = .{
                .hold = false,
                .ctrl = @intCast(std.math.clamp(base + delta * step, 0, 255)),
            };
        },
        .pitch => {
            const s = &out.pitch[ed.row];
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
        .pulse => {
            const s = &out.pulse[ed.row];
            if (ed.col == 0) {
                const i = @mod(@as(i32, @intFromEnum(s.mode)) + delta, 3);
                s.mode = @enumFromInt(@as(u2, @intCast(i)));
            } else {
                const d: i32 = if (coarse) 256 else 1;
                s.value = @intCast(std.math.clamp(@as(i32, s.value) + delta * d, -4095, 4095));
                if (s.mode == .hold) s.mode = .absolute; // a value wants a mode
            }
        },
        .filter => {
            const s = &out.filter[ed.row];
            switch (ed.col) {
                0 => {
                    const d: i32 = if (coarse) 128 else 8;
                    s.cutoff = @intCast(std.math.clamp(@as(i32, s.cutoff) + delta * d, 0, 2047));
                    s.set_cutoff = true;
                },
                1 => {
                    s.res = @intCast(std.math.clamp(@as(i32, s.res) + delta, 0, 15));
                    s.set_res = true;
                },
                2 => {
                    var bits: i32 = @as(i32, @intFromBool(s.lp)) |
                        (@as(i32, @intFromBool(s.bp)) << 1) |
                        (@as(i32, @intFromBool(s.hp)) << 2);
                    bits = @mod(bits + delta, 8);
                    s.lp = bits & 1 != 0;
                    s.bp = bits & 2 != 0;
                    s.hp = bits & 4 != 0;
                    s.set_mode = true;
                },
                else => {
                    s.route = @intCast(@mod(@as(i32, s.route) + delta, 8));
                    s.set_route = true;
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
/// and a nudge on the dots row makes the row. What "empty" means is the
/// FORMAT's business — for DUST a born row is a HOLD, which is the step
/// that changes nothing.
pub const Cmd = enum { insert_below, insert_above, delete, backspace, clear, toggle_follow };

pub fn command(ed: *Editor, p: *const Patch, out: *Patch, cmd: Cmd) Action {
    ed.sign = .{};
    out.* = p.*;
    if (offGrid(ed.zone)) return .pass;
    if (ed.face == .macro) {
        const row = @min(ed.mac_row, MACRO_ROWS - 1);
        const col = @min(ed.mac_col, MACRO_COLS - 1);
        // BACKSPACE walks a LABEL back a character; everywhere else the
        // three clearing verbs zero the cell, and on DEST that is how a
        // binding is switched off (`none` is what an unbound one says).
        if (macroSpec(p, row, col).kind == .text) {
            if (cmd != .backspace) {
                if (cmd != .clear and cmd != .delete) return .pass;
                bindOf(out, row).setLabel("");
                ed.label_len = 0;
                return .{ .write = .{ .bind = row } };
            }
            if (ed.label_len == 0) return .pass;
            ed.label_len -= 1;
            var lb = bindAt(p, row).label;
            var i: usize = ed.label_len;
            while (i < dust.BIND_LABEL) : (i += 1) lb[i] = 0;
            bindOf(out, row).label = lb;
            return .{ .write = .{ .bind = row } };
        }
        if (cmd != .clear and cmd != .delete and cmd != .backspace) return .pass;
        macroStore(out, row, col, 0);
        return .{ .write = .{ .bind = row } };
    }
    if (ed.face == .fm) {
        // the three clearing verbs put the cell back: an amount to 0
        // (OFF), an operator field to `FmOp{}`'s own. ENTER inserts
        // nothing here — there are no rows to make — and turns a switch.
        if (cmd == .insert_below and fmSpec(p, fmAt(p, ed.fm_row, ed.fm_col)).kind == .flag)
            return nudge(ed, p, out, 1, false);
        if (cmd != .clear and cmd != .delete and cmd != .backspace) return .pass;
        const c = fmAt(p, ed.fm_row, ed.fm_col);
        fmStore(out, c, fmClearValue(c) orelse return .pass);
        ed.typing = false;
        ed.digits = 0;
        return .{ .write = .fm };
    }
    if (ed.face == .mod) {
        // BACKSPACE / DELETE clears the cell under the cursor — and on a
        // route's DESTINATION that is how a route is switched off, since
        // `none` is what an unaddressed route says.
        if (cmd != .clear and cmd != .delete and cmd != .backspace) return .pass;
        const c = modAt(ed.mod_row, ed.mod_col);
        if (modSpec(p, c).kind == .rate) {
            out.lfos[@min(c.idx, dust.LFOS - 1)].rate = 5.0;
        } else {
            modStore(out, c, 0);
        }
        return .{ .write = modWhat(c) };
    }
    if (cmd == .toggle_follow) {
        ed.follow = !ed.follow;
        return .pass; // a glance, nothing to record
    }
    if (ed.face == .voice) {
        const s = slotOf(ed.cur);
        // ENTER turns a switch: ON, LP, BP, HP (XXXV.4)
        if (cmd == .insert_below and s.kind == .flag) return nudge(ed, p, out, 1, false);
        if (cmd == .backspace and s.kind == .text) {
            if (ed.name_len == 0) return .pass;
            ed.name_len -= 1;
            var n = p.name;
            var i: usize = ed.name_len;
            while (i < dust.NAME_LEN) : (i += 1) n[i] = 0;
            out.name = n;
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
            if (c.len >= dust.TABLE_LEN)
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
    if (c.len >= dust.TABLE_LEN) return;
    const n = @min(at, c.len);
    switch (tb) {
        .wave => shiftUp(dust.WaveStep, &p.wave, n, c.len),
        .pitch => shiftUp(dust.PitchStep, &p.pitch, n, c.len),
        .pulse => shiftUp(dust.PulseStep, &p.pulse, n, c.len),
        .filter => shiftUp(dust.FilterStep, &p.filter, n, c.len),
    }
    c.len += 1;
    if (c.loop_start >= n) c.loop_start +|= 1;
    if (c.loop_end >= n and c.loop_end != 0) c.loop_end +|= 1;
}

pub fn deleteStep(p: *Patch, tb: Table, at: u8) void {
    const c = p.clockOf(tb);
    if (c.len == 0 or at >= c.len) return;
    switch (tb) {
        .wave => shiftDown(dust.WaveStep, &p.wave, at, c.len),
        .pitch => shiftDown(dust.PitchStep, &p.pitch, at, c.len),
        .pulse => shiftDown(dust.PulseStep, &p.pulse, at, c.len),
        .filter => shiftDown(dust.FilterStep, &p.filter, at, c.len),
    }
    c.len -= 1;
    if (c.loop_start > at) c.loop_start -= 1;
    if (c.loop_end > at and c.loop_end != 0) c.loop_end -= 1;
    c.loop_start = @min(c.loop_start, @max(c.len, 1) - 1);
}

pub fn clearStep(p: *Patch, tb: Table, at: u8) void {
    if (at >= dust.TABLE_LEN) return;
    switch (tb) {
        .wave => p.wave[at] = .{},
        .pitch => p.pitch[at] = .{},
        .pulse => p.pulse[at] = .{},
        .filter => p.filter[at] = .{},
    }
}

fn shiftUp(comptime T: type, arr: *[dust.TABLE_LEN]T, at: u8, len: u8) void {
    var i: usize = @min(len, dust.TABLE_LEN - 1);
    while (i > at) : (i -= 1) arr[i] = arr[i - 1];
    arr[at] = T{};
}

fn shiftDown(comptime T: type, arr: *[dust.TABLE_LEN]T, at: u8, len: u8) void {
    var i: usize = at;
    while (i + 1 < len) : (i += 1) arr[i] = arr[i + 1];
    if (len > 0) arr[len - 1] = T{};
}

// ------------------------------------------------------------- the reading

/// What the cursor is standing on, as a sentence — the "▸" hint line
/// every editor in this program wears. THE UI MUST EXPLAIN ITSELF, and
/// on this page that means naming the register a byte lands in and what
/// the number is relative to.
pub fn describe(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    // the strip's hint carries BOTH keys within the 80-column floor's
    // 53-character budget — DOWN is the footer's word, not repeated here
    if (ed.zone == .strip)
        return std.fmt.bufPrint(buf, "{s} - LEFT/RIGHT tab, SHIFT+LEFT/RIGHT DUST slot", .{
            ed.face.label(),
        }) catch "the tab strip";
    if (ed.zone == .syn)
        return "the DUST slot - SHIFT+LEFT/RIGHT picks the armed one";
    if (ed.zone == .rare) return screens.SHEET_HINT;
    if (ed.zone == .osc)
        return "OSC: the scope band - normal, large, held scale, off - it draws what the keyboard plays (ALT+O does the same)";
    if (ed.face == .mod) return describeMod(p, ed, buf);
    if (ed.face == .macro) return describeMacro(p, ed, buf);
    if (ed.face == .fm) return describeFm(p, ed, buf);
    if (ed.face == .voice) return describeField(p, slotOf(ed.cur).f);
    if (ed.zone == .head) return describeHead(p, ed, buf);
    return describeStep(p, ed, buf);
}

/// XIII.e — the MACRO face's hint line. Every cell says what its
/// number is relative to, because MIN and MAX are in the destination's
/// own units and nothing on screen can say that for them.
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

/// XV — no `buf` any more: the CHIP cell was the only field whose line
/// had a value formatted into it, and that cell is the cockpit's now.
fn describeField(p: *const Patch, f: Field) []const u8 {
    return switch (f) {
        .name => "the patch's name - what the D## list and the ins column call it; ENTER to type it",
        .control_hz => "the CONTROL clock, Hz: how often modulation is resolved (250-4000)",
        .volume => "$D418's low nibble, 0-F - the CHIP's volume, and it CLICKS when it moves (that is the digi trick)",
        .amp => "THIS PATCH's own level, 0-64, before the mixer - smooth, ramped, and where VELOCITY lands",
        .wave1, .wave2, .wave3 => "this voice's $D404 waveform bits - the value a note STARTS from (bit 0, the gate, is never yours)",
        .pw1, .pw2, .pw3 => "this voice's pulse width, hex, 000-FFF ($D402/3) - 800 is a square",
        .adsr1, .adsr2, .adsr3 => if (p.amp_src != .chip)
            "dim: an ENV owns the level (SRC, right) - the chip is held flat at $00F0"
        else if (p.gate_source == .grain)
            "dim under a GRAIN gate: the WINDOW's pair is on the chip, only R still applies"
        else
            "attack decay sustain release, one nibble each ($D405/6)",
        .det1, .det2, .det3 => "this voice's detune in CENTS - what three saws a few cents apart are made of",
        .on1, .on2, .on3 => "is this voice part of the patch at all",
        .cutoff => "the filter cutoff a note STARTS from, hex 000-7FF ($D415/6)",
        .res => "filter resonance, 0-F ($D417 high nibble)",
        .route => "voices into the filter (1 V1, 2 V2, 4 V3) - SILENT without LP, BP or HP",
        .lp => "low-pass on the way out ($D418 bit 4)",
        .bp => "band-pass ($D418 bit 5)",
        .hp => "high-pass ($D418 bit 6)",
        // XIII.d — THE TOPOLOGIES. Each sentence has to carry where the
        // thing it names actually lives, because two of them live on
        // other faces entirely.
        // THE FIRST CLAUSE IS THE WHOLE MESSAGE: at the 80-column floor
        // the pane truncates a hint around here, so nothing that only
        // the tail explains may be the point of the sentence.
        .mode => if (p.voice_mode == .chord)
            "CHORD: each voice takes its own interval below (an arp in TIME is a PITCH TABLE)"
        else
            "UNISON: one note on all three voices (a GRAIN cloud is the GATE, one field right)",
        .gate_src => if (p.gate_source == .grain)
            "GRAIN: the engine gates, and a wave step's own gate bit never reaches the chip"
        else
            "WAVE TABLE: bit 0 of each step IS the gate - the SID-Wizard idiom",
        .hard_restart => if (p.amp_src != .chip)
            "dim: an ENV owns the level, so there is no chip envelope left to restart"
        else switch (p.hard_restart) {
            .off => "no restart: a note starts wherever the envelope stood",
            .soft => "SOFT: gate down for the window; the envelope falls at its own release rate",
            .full => "FULL: gate down and the pair slammed, so the envelope hits zero first",
        },
        .hr_ms => if (p.amp_src != .chip)
            "dim: an ENV owns the level, so there is no chip envelope left to restart"
        else
            "the restart's window, ms - spent BEFORE the note (a jam note at its front)",
        .chord1, .chord2, .chord3 => "this voice's interval from the played note, SEMITONES (chord mode)",
        .strum => "each voice's gate rises this many ms after the one before it",
        .grain_hz => if (p.gate_source != .grain)
            "the grain clock - dim because the GATE above belongs to the wave table"
        else
            "THE GRAIN CLOCK: how often the window retriggers (useful to ~125 Hz)",
        .grain_adsr => if (p.gate_source != .grain)
            "the grain window - dim because the GATE above belongs to the wave table"
        else
            "the grain WINDOW, as the chip's own ADSR: 0000 = 2 ms up, 6 ms to nothing",
        .grain_spread => if (p.gate_source != .grain)
            "the stagger - dim because the GATE above belongs to the wave table"
        else if (p.grain_spread == 0)
            "0: all three windows on the same edge - one thick grain per period"
        else
            "the three voices stand this far apart, % of the period - the cloud's density",
        // XIII.e++ — the selector says what it changes, and each mode
        // says what it is doing NOW (§8j).
        .amp_src => switch (p.amp_src) {
            .chip => "CHIP: the SID's own ADSR shapes the note - pick ENV A/B and it OWNS the level",
            .env_a => "ENV A owns the level: LEVEL x envelope, gate held until it fades out",
            .env_b => "ENV B owns the level: LEVEL x envelope, gate held until it fades out",
        },
        .amp_trig => if (p.amp_src == .chip)
            "retrigger - dim until an ENV owns the level (SRC, one field left)"
        else if (p.amp_trig == .keep)
            "KEEP: a new note's envelope attacks from where it STANDS - legato"
        else
            "ZERO: a new note's envelope attacks from SILENCE - a clean hit per note",
        // s92 — each digit is its own stop, so each one says which
        // nibble it is; the dim states read as the combined field did
        .atk1, .dec1, .sus1, .rel1,
        .atk2, .dec2, .sus2, .rel2,
        .atk3, .dec3, .sus3, .rel3,
        => if (p.amp_src != .chip)
            "dim: an ENV owns the level (SRC, right) - the chip is held flat at $00F0"
        else if (p.gate_source == .grain and f.adsrNib().? != 3)
            "dim under a GRAIN gate: the WINDOW's pair is on the chip, only R still applies"
        else switch (f.adsrNib().?) {
            0 => "ATTACK, 0 fastest F slowest ($D405 high nibble) - the rise to full",
            1 => "DECAY, 0 fastest F slowest ($D405 low nibble) - the fall to sustain",
            2 => "SUSTAIN level, 0 silent F full ($D406 high nibble) - held while gated",
            3 => "RELEASE, 0 fastest F slowest ($D406 low nibble) - the fade after note-off",
        },
    };
}

/// THE MOD FACE, cursor stop by cursor stop. Every route sentence names
/// the UNIT its amount is counted in, because that number means nothing
/// without it (m64's rule, and the reason the amount is not a percent).
fn describeMod(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    const c = modAt(ed.mod_row, ed.mod_col);
    switch (c.zone) {
        .lfo => {
            const l = &p.lfos[@min(c.idx, dust.LFOS - 1)];
            return switch (@as(LfoCol, @enumFromInt(c.col))) {
                .shape => if (l.shape == .off)
                    "this LFO is OFF - give it a shape and it costs a control tick, not before"
                else
                    std.fmt.bufPrint(buf, "the LFO's own waveform: {s}", .{lfoShapeName(l.shape)}) catch "the shape",
                .rate => std.fmt.bufPrint(buf, "THE LFO'S CLOCK: {s} - one whole cycle", .{
                    lfoRateText(l, buf[80..]),
                }) catch "the LFO's own rate",
                .unit => "what the rate NUMBER means: Hz, ticks per CYCLE, or rows per CYCLE",
                .depth => "the LFO's own level, % of full swing - the route's AMOUNT says how much of it lands",
                .retrig => "free breathes across the notes, on note locks the phase to them",
                .quant => if (l.quantize == 0)
                    "0 is smooth; N quantises the output into N steps - chip character, dialed"
                else
                    std.fmt.bufPrint(buf, "the output steps in {d} levels instead of gliding", .{l.quantize}) catch "quantise",
                .phase => "where in the cycle it STARTS, 00-FF - two LFOs half a cycle apart",
                .fade => "the depth ramps in over this many ms from the note - vibrato after the attack",
            };
        },
        .env => {
            const e = &p.mod_envs[@min(c.idx, dust.MOD_ENVS - 1)];
            return switch (@as(EnvCol, @enumFromInt(c.col))) {
                .delay => "milliseconds before the envelope starts at all",
                .attack => "milliseconds from 0 to the top",
                .hold => "milliseconds held at the top before the decay",
                .decay => "milliseconds from the top down to SUSTAIN",
                .sustain => "the level the note holds at, PERCENT - a mod source, never the chip's ADSR",
                .release => "milliseconds from where it stood when the note let go, down to 0",
                .curve => "how the ramps bend: lin walks, exp starts slow, log arrives slow",
                .loop => if (e.loop)
                    "LOOP on: the decay's end goes back to the delay - a shape on repeat"
                else
                    "loop off: the decay lands on SUSTAIN and holds there",
            };
        },
        .route => {
            const rt = &p.routes[@min(c.idx, dust.MOD_ROUTES - 1)];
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

pub fn lfoShapeName(s: dust.LfoShape) []const u8 {
    return switch (s) {
        .off => "off",
        .tri => "triangle",
        .saw_up => "saw up",
        .saw_dn => "saw down",
        .pulse => "square",
        .sine => "sine",
        .s_and_h => "sample and hold",
        .rand_smooth => "smooth random",
    };
}

/// The LFO's rate with its unit — always, because a number must say what
/// it is relative to. The song-locked units are per CYCLE here, not per
/// step: an LFO at 1/row is one whole cycle every row.
pub fn lfoRateText(l: *const dust.Lfo, buf: []u8) []const u8 {
    return switch (l.rate_mode) {
        .hz => std.fmt.bufPrint(buf, "{d:.4} Hz", .{l.rate}) catch "? Hz",
        .per_tick => std.fmt.bufPrint(buf, "{d:.4} tick/cyc", .{l.rate}) catch "?/tick",
        .per_row => std.fmt.bufPrint(buf, "{d:.4} row/cyc", .{l.rate}) catch "?/row",
    };
}

// ------------------------------------------------------------ the picker
//
// §6.1: "ENTER opens pickers where a vocabulary wants teaching" — ten
// sources and twenty-two destinations are exactly that. The list itself
// lives in `fxpick` (one widget, every list in the program); this says
// WHICH list a cell opens and takes the answer back.

pub const Pick = enum { src, dst };

pub fn pickAt(ed: *const Editor) ?Pick {
    if (offGrid(ed.zone)) return null;
    // XIII.e — the MACRO face addresses the SAME vocabulary, so it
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
        const row = @min(ed.mac_row, MACRO_ROWS - 1);
        macroStore(out, row, @intFromEnum(MacroCol.dest), code);
        return .{ .write = .{ .bind = row } };
    }
    const c = modAt(ed.mod_row, ed.mod_col);
    if (c.zone != .route) return .pass;
    modStore(out, c, code);
    return .{ .write = modWhat(c) };
}

fn describeHead(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    const c = p.clockAt(ed.tab);
    return switch (headAt(ed.head_row, ed.head_col)) {
        .rate => std.fmt.bufPrint(buf, "THE CLOCK: {s} - this table's own speed, decoupled from the frame tick", .{
            rateText(c, buf[64..]),
        }) catch "this table's own clock",
        .unit => "Hz free-running  /tk ticks/step  /rw rows/step",
        .dir => "fwd forward  rev reverse  png ping-pong  rnd random",
        .len => std.fmt.bufPrint(buf, "how many steps this table has ({d}) - 0 disables it entirely", .{
            c.len,
        }) catch "the table's length",
        .loop_a => "where the loop starts - put it on the LAST step for a one-shot",
        .loop_b => "where the loop ends; 00 means the last step of the table",
        .ph1, .ph2, .ph3 => "this voice's READ OFFSET into the table - three grains, one table",
    };
}

/// The rate with its unit, always — a number must say what it is
/// relative to (m64's rule).
pub fn rateText(c: *const dust.TableClock, buf: []u8) []const u8 {
    return switch (c.rate_mode) {
        .hz => std.fmt.bufPrint(buf, "{d:.4} Hz", .{c.rate}) catch "? Hz",
        .per_tick => std.fmt.bufPrint(buf, "{d:.4}/tick", .{c.rate}) catch "?/tick",
        .per_row => std.fmt.bufPrint(buf, "{d:.4}/row", .{c.rate}) catch "?/row",
    };
}

/// The eight bits of $D404, high to low, as the wave column's tell.
pub const WAVE_BITS = "NPST-RYG"; // noise pulse saw tri | test ring sync gate

fn describeStep(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    const c = p.clockAt(ed.tab);
    if (ed.row >= c.len)
        return "the APPEND row: type a value or nudge it and the step is born";
    switch (ed.tab) {
        .wave => {
            const s = p.wave[ed.row];
            if (s.hold) return "a HOLD: this step says nothing and the waveform stays where the table left it";
            return std.fmt.bufPrint(
                buf,
                "${X:0>2} -> $D404: {s}{s}{s}{s}{s} gate {s}",
                .{
                    s.ctrl,
                    @as([]const u8, if (s.ctrl & 0x80 != 0) "noise " else ""),
                    @as([]const u8, if (s.ctrl & 0x40 != 0) "pulse " else ""),
                    @as([]const u8, if (s.ctrl & 0x20 != 0) "saw " else ""),
                    @as([]const u8, if (s.ctrl & 0x10 != 0) "triangle " else ""),
                    @as([]const u8, if (s.ctrl & 0x04 != 0) "ring " else ""),
                    @as([]const u8, if (s.ctrl & 1 != 0) "UP" else "down"),
                },
            ) catch "a control byte";
        },
        .pitch => {
            const s = p.pitch[ed.row];
            if (ed.col == 0) return "+ semitones  = absolute note  ~ cents  > glide to";
            return switch (s.mode) {
                .rel_semitone => std.fmt.bufPrint(buf, "{d} semitones off the played note", .{s.value}) catch "semitones",
                .abs_note => std.fmt.bufPrint(buf, "play IT note {d} instead of the one in the pattern", .{s.value}) catch "an absolute note",
                .detune_cents => std.fmt.bufPrint(buf, "{d} cents off the played note", .{s.value}) catch "cents",
                .glide_to => std.fmt.bufPrint(buf, "slide to {d} semitones across THIS step's own duration", .{s.value}) catch "a glide",
            };
        },
        .pulse => {
            const s = p.pulse[ed.row];
            if (ed.col == 0) return "- hold  = set the width  + add every step (a sweep)";
            return switch (s.mode) {
                .hold => "a HOLD: the width stays where the table left it",
                .absolute => std.fmt.bufPrint(buf, "set the pulse width to ${X:0>3}", .{@as(u16, @intCast(@max(s.value, 0)))}) catch "a width",
                .delta => std.fmt.bufPrint(buf, "add ${X} to the width every step - the sweep", .{@abs(s.value)}) catch "a sweep",
            };
        },
        .filter => {
            const s = p.filter[ed.row];
            return switch (ed.col) {
                0 => if (s.set_cutoff)
                    std.fmt.bufPrint(buf, "set the cutoff to ${X:0>3}", .{s.cutoff}) catch "a cutoff"
                else
                    "`...` - this step leaves the cutoff where it was ('.' holds, a digit sets)",
                1 => if (s.set_res)
                    std.fmt.bufPrint(buf, "set resonance to {X}", .{s.res}) catch "resonance"
                else
                    "`.` - this step leaves the resonance alone",
                2 => if (s.set_mode)
                    std.fmt.bufPrint(buf, "filter mode: {s}{s}{s}", .{
                        @as([]const u8, if (s.lp) "LP " else ""),
                        @as([]const u8, if (s.bp) "BP " else ""),
                        @as([]const u8, if (s.hp) "HP" else ""),
                    }) catch "the filter mode"
                else
                    "`.` - this step leaves the filter mode alone (1 LP, 2 BP, 4 HP)",
                else => if (s.set_route)
                    std.fmt.bufPrint(buf, "route: {s}{s}{s}", .{
                        @as([]const u8, if (s.route & 1 != 0) "V1 " else ""),
                        @as([]const u8, if (s.route & 2 != 0) "V2 " else ""),
                        @as([]const u8, if (s.route & 4 != 0) "V3" else ""),
                    }) catch "the route"
                else
                    "`.` - this step leaves the routing alone (bit per voice)",
            };
        },
    }
}

// ------------------------------------------------------------------ tests

const t = std.testing;

test "dustedit: the faces, and the strip is a cursor stop" {
    var p = dust.defaultPatch();
    var out = dust.defaultPatch();
    var ed = Editor{};
    refocus(&ed, &p);
    try t.expectEqual(Face.voice, ed.face);

    // UP from the top row lands on the strip; UP again leaves the editor
    ed.cur = indexOf(.name);
    try t.expect(moveVert(&ed, &p, -1));
    try t.expectEqual(Zone.strip, ed.zone);
    try t.expect(!moveVert(&ed, &p, -1));

    // the strip turns the page — and CLAMPS (s92, the I## selector's
    // rule): LEFT off the first face leaves for the patches list
    _ = moveHoriz(&ed, &p, 1);
    try t.expectEqual(Face.tables, ed.face);
    _ = moveHoriz(&ed, &p, -1);
    try t.expectEqual(Face.voice, ed.face);
    try t.expect(!moveHoriz(&ed, &p, -1));
    try t.expectEqual(Face.voice, ed.face);
    // ... and one RIGHT past the LAST face lands on XVIII.h's [OSC],
    // which m64 put BESIDE the faces (s116b) — so the cursor's walk is
    // the order the row reads. It is on the strip row for every road that
    // asks: no digit, no nudge, no picker, and UP leaves for the rack.
    // XXX.2b's FM is the last face now, one past MACRO.
    for (0..5) |_| _ = moveHoriz(&ed, &p, 1);
    try t.expectEqual(Face.fm, ed.face);
    try t.expectEqual(Zone.osc, ed.zone);
    try t.expect(onStrip(ed.zone));
    try t.expect(!moveVert(&ed, &p, -1));
    try t.expectEqual(Action.pass, key(&ed, &p, &out, '5'));
    try t.expectEqual(@as(?Pick, null), pickAt(&ed));
    // ... and one more RIGHT is THE SLOT SELECTOR's chip — a stop of
    // its own (s92, m64: "I can not reach the instance switcher with
    // the cursor"); the row's right edge holds there
    _ = moveHoriz(&ed, &p, 1);
    try t.expectEqual(Zone.syn, ed.zone);
    _ = moveHoriz(&ed, &p, 1);
    try t.expectEqual(Zone.syn, ed.zone);
    try t.expect(!moveVert(&ed, &p, -1));
    _ = moveHoriz(&ed, &p, -1);
    try t.expectEqual(Zone.osc, ed.zone);
    _ = moveHoriz(&ed, &p, -1);
    try t.expectEqual(Zone.strip, ed.zone);
    try t.expectEqual(Face.fm, ed.face);
    // DOWN from the chip steps into the face like the strip does
    ed.zone = .syn;
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(Zone.steps, ed.zone);
    ed.zone = .strip;
    ed.face = .voice;
    // ... and as of XIII.e every face is BUILT (XXX.2b's FM with them):
    // nothing on this strip is a card that names a letter any more
    for (std.enums.values(Face)) |f|
        try t.expectEqual(@as(?[]const u8, null), f.pending());
}

test "dustedit: THE BOTTOM ROW - DOWN off VOICE's last row, UP back, LEFT out" {
    var p = dust.defaultPatch();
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
    try t.expectEqual(Zone.steps, ed.zone);
    try t.expectEqual(left, ed.cur);
    // the row is VOICE's: another face clamps it away
    ed.zone = .rare;
    ed.face = .mod;
    clamp(&ed, &p);
    try t.expectEqual(Zone.steps, ed.zone);
}

test "dustedit: the VOICE grid types hex, nudges LSDJ, and clamps" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{};
    refocus(&ed, &p);

    // A PULSE WIDTH IS HEX AND CONTIGUOUS (m64, s83): 8 0 0 = $800
    ed.cur = indexOf(.pw1);
    _ = key(&ed, &p, &out, '8');
    p = out;
    _ = key(&ed, &p, &out, '0');
    p = out;
    _ = key(&ed, &p, &out, '0');
    p = out;
    try t.expectEqual(@as(u16, 0x800), p.pw[0]);

    // ... and the ADSR is four adjacent nibbles, EACH ITS OWN STOP
    // (s92): a digit types one nibble, the cursor walks to the next
    ed.typing = false;
    const digits = [4]Field{ .atk1, .dec1, .sus1, .rel1 };
    for (digits, "0A8C") |df, ch| {
        ed.cur = indexOf(df);
        ed.typing = false;
        _ = key(&ed, &p, &out, ch);
        p = out;
    }
    try t.expectEqual(@as(u16, 0x0A8C), p.adsr[0]);
    // LSDJ on one digit moves ONLY that nibble: fine +1 on R...
    ed.cur = indexOf(.rel1);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(@as(u16, 0x0A8D), p.adsr[0]);
    // ... coarse +4, clamped at the nibble's own F
    _ = nudge(&ed, &p, &out, 1, true);
    p = out;
    try t.expectEqual(@as(u16, 0x0A8F), p.adsr[0]);

    // SHIFT+arrows move everything (m64's standing rule): fine ±1...
    ed.cur = indexOf(.det2);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(@as(i8, -8), p.detune_cents[1]);
    // ... coarse by the field's own big step
    _ = nudge(&ed, &p, &out, -1, true);
    p = out;
    try t.expectEqual(@as(i8, -20), p.detune_cents[1]);

    // a rail is a rail: 1000 Hz walks down in 250s and stops at 250
    ed.cur = indexOf(.control_hz);
    for (0..5) |_| {
        _ = nudge(&ed, &p, &out, -1, true);
        p = out;
    }
    try t.expectEqual(@as(u16, 250), p.control_hz);
    // an enum cycles instead of clamping (this rode `.model` until XV
    // took that cell off the page — any two-stop `.cycle` proves it)
    ed.cur = indexOf(.mode);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(@as(u32, 1), @intFromEnum(p.voice_mode));
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(@as(u32, 0), @intFromEnum(p.voice_mode));
}

test "dustedit: typing on the append row births the step" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{ .face = .tables, .tab = .wave, .zone = .steps };
    refocus(&ed, &p);
    try t.expectEqual(@as(u8, 0), appendRow(&p, .wave));

    // an empty table gets its first row by being typed into
    const a = key(&ed, &p, &out, '4');
    try t.expectEqual(Table.wave, a.write.table);
    p = out;
    try t.expectEqual(@as(u8, 1), p.wave_clock.len);
    _ = key(&ed, &p, &out, '1');
    p = out;
    try t.expectEqual(@as(u8, 0x41), p.wave[0].ctrl);
    try t.expect(!p.wave[0].hold);

    // ... and a NUDGE on the dots row does the same (s80's rule)
    ed.row = 1;
    ed.typing = false;
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(@as(u8, 2), p.wave_clock.len);
    try t.expectEqual(@as(u8, 1), p.wave[1].ctrl);

    // '.' on a real step makes it a HOLD again
    ed.row = 0;
    _ = key(&ed, &p, &out, '.');
    p = out;
    try t.expect(p.wave[0].hold);
}

test "XXXV.4: ENTER turns a switch on the VOICE and FM faces, and makes no rows there" {
    const p = dust.defaultPatch();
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
        try t.expectEqual(Action{ .write = .{ .field = s.f } }, act);
        try t.expectEqual(1 - value(&p, s.f), value(&out, s.f));
        const on = out;
        _ = command(&ed, &on, &out, .insert_below); // ... and back
        try t.expectEqual(value(&p, s.f), value(&out, s.f));
    }
    try t.expectEqual(@as(usize, 6), turned); // ON 1-3, LP BP HP
}

test "dustedit: one sentence for every table - ENTER below, SH+BKSP above" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{ .face = .tables, .tab = .pitch, .zone = .steps };
    p.pitch_clock.len = 3;
    p.pitch[0] = .{ .mode = .rel_semitone, .value = 1 };
    p.pitch[1] = .{ .mode = .rel_semitone, .value = 2 };
    p.pitch[2] = .{ .mode = .rel_semitone, .value = 3 };
    p.pitch_clock.loop_start = 1;

    ed.row = 0;
    _ = command(&ed, &p, &out, .insert_below);
    p = out;
    try t.expectEqual(@as(u8, 4), p.pitch_clock.len);
    try t.expectEqual(@as(i16, 1), p.pitch[0].value);
    try t.expectEqual(@as(i16, 0), p.pitch[1].value); // the new one
    try t.expectEqual(@as(i16, 2), p.pitch[2].value);
    // A LOOP KEEPS POINTING AT THE STEP IT POINTED AT
    try t.expectEqual(@as(u8, 2), p.pitch_clock.loop_start);
    try t.expectEqual(@as(u8, 1), ed.row); // the cursor follows the insert

    ed.row = 0;
    _ = command(&ed, &p, &out, .insert_above);
    p = out;
    try t.expectEqual(@as(u8, 5), p.pitch_clock.len);
    try t.expectEqual(@as(i16, 0), p.pitch[0].value);
    try t.expectEqual(@as(i16, 1), p.pitch[1].value);

    // ... and BACKSPACE takes it away again
    _ = command(&ed, &p, &out, .backspace);
    p = out;
    try t.expectEqual(@as(u8, 4), p.pitch_clock.len);
    try t.expectEqual(@as(i16, 1), p.pitch[0].value);
    // deleting on the APPEND row is not a delete of anything
    ed.row = appendRow(&p, .pitch);
    const act = command(&ed, &p, &out, .backspace);
    try t.expectEqual(Action.pass, act);
}

test "dustedit: the table header - the clock, the loop, the phases" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{ .face = .tables, .tab = .wave, .zone = .head };

    // RATE: fine walks by one, coarse DOUBLES (a rate is multiplicative
    // to the ear)
    ed.head_row = 0;
    ed.head_col = 0;
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(@as(f32, 51), p.wave_clock.rate);
    _ = nudge(&ed, &p, &out, 1, true);
    p = out;
    try t.expectEqual(@as(f32, 102), p.wave_clock.rate);
    // ... and it rails at the engine's own ceiling
    for (0..12) |_| {
        _ = nudge(&ed, &p, &out, 1, true);
        p = out;
    }
    try t.expectEqual(dust.RATE_MAX_HZ, p.wave_clock.rate);

    // THE UNIT CHANGES, THE SPEED DOES NOT: 50 Hz becomes 1 tick/step
    p.wave_clock.rate = 50;
    p.wave_clock.rate_mode = .hz;
    ed.head_col = 1;
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(dust.RateMode.per_tick, p.wave_clock.rate_mode);
    try t.expectEqual(@as(f32, 1), p.wave_clock.rate);
    // ... and a row is six ticks of it
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(dust.RateMode.per_row, p.wave_clock.rate_mode);
    try t.expectApproxEqAbs(@as(f32, 1.0 / 6.0), p.wave_clock.rate, 0.01);

    // LEN, LOOP and PHASE are ROW ADDRESSES: hex in, clamped to the table
    ed.head_row = 1;
    ed.head_col = 0;
    _ = key(&ed, &p, &out, '1');
    p = out;
    _ = key(&ed, &p, &out, '0');
    p = out;
    try t.expectEqual(@as(u8, 0x10), p.wave_clock.len);
    ed.head_row = 2;
    ed.head_col = 1;
    ed.typing = false;
    _ = key(&ed, &p, &out, '8');
    p = out;
    try t.expectEqual(@as(u8, 8), p.wave_clock.phase[1]);
}

test "dustedit: the cursor crosses the four tables as one face" {
    var p = dust.defaultPatch();
    var ed = Editor{ .face = .tables, .tab = .wave, .zone = .steps };
    // the wave table is ONE column; walking right leaves it
    try t.expectEqual(@as(u8, 1), stepCols(.wave));
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Table.pitch, ed.tab);
    try t.expectEqual(@as(u8, 0), ed.col);
    _ = moveHoriz(&ed, &p, 1);
    try t.expectEqual(@as(u8, 1), ed.col); // pitch has two
    _ = moveHoriz(&ed, &p, 1);
    try t.expectEqual(Table.pulse, ed.tab);
    // ... and left off the FIRST table hands the cursor back to the rack
    ed.tab = .wave;
    ed.col = 0;
    try t.expect(!moveHoriz(&ed, &p, -1));

    // UP off row 0 is the header, UP off the header is the strip
    ed.zone = .steps;
    ed.row = 0;
    _ = moveVert(&ed, &p, -1);
    try t.expectEqual(Zone.head, ed.zone);
    try t.expectEqual(HEAD_ROWS - 1, ed.head_row);
    _ = moveVert(&ed, &p, -1);
    _ = moveVert(&ed, &p, -1);
    _ = moveVert(&ed, &p, -1);
    try t.expectEqual(Zone.strip, ed.zone);
}

test "dustedit: the filter step's four fields hold independently" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{ .face = .tables, .tab = .filter, .zone = .steps };
    p.filter_clock.len = 2;

    ed.row = 0;
    ed.col = 0;
    for ("400") |ch| {
        _ = key(&ed, &p, &out, ch);
        p = out;
    }
    try t.expectEqual(@as(u16, 0x400), p.filter[0].cutoff);
    try t.expect(p.filter[0].set_cutoff);
    try t.expect(!p.filter[0].set_res); // the others still say nothing

    ed.col = 2; // the mode digit: 1 LP, 2 BP, 4 HP
    _ = key(&ed, &p, &out, '5');
    p = out;
    try t.expect(p.filter[0].lp and p.filter[0].hp and !p.filter[0].bp);
    try t.expect(p.filter[0].set_mode);

    // '.' takes a field back to holding
    ed.col = 0;
    _ = key(&ed, &p, &out, '.');
    p = out;
    try t.expect(!p.filter[0].set_cutoff);
    try t.expect(p.filter[0].set_mode); // ... and only that field
}

test "dustedit: every cursor stop explains itself" {
    var p = dust.defaultPatch();
    var buf: [160]u8 = undefined;
    var ed = Editor{};
    // the VOICE face: every field says what register it lands in
    for (FIELDS) |s| {
        ed.cur = indexOf(s.f);
        try t.expect(describe(&p, &ed, &buf).len > 10);
    }
    // the TABLES face: the header's nine stops and each table's steps
    ed.face = .tables;
    ed.zone = .head;
    for (0..HEAD_ROWS) |r| {
        for (0..HEAD_COLS) |c| {
            ed.head_row = @intCast(r);
            ed.head_col = @intCast(c);
            try t.expect(describe(&p, &ed, &buf).len > 10);
        }
    }
    ed.zone = .steps;
    p.wave_clock.len = 1;
    p.pitch_clock.len = 1;
    p.pulse_clock.len = 1;
    p.filter_clock.len = 1;
    for ([_]Table{ .wave, .pitch, .pulse, .filter }) |tb| {
        ed.tab = tb;
        ed.row = 0;
        var c: u8 = 0;
        while (c < stepCols(tb)) : (c += 1) {
            ed.col = c;
            try t.expect(describe(&p, &ed, &buf).len > 10);
        }
    }
    // the MOD face: all fourteen rows, every column of each
    ed.face = .mod;
    var row: u8 = 0;
    while (row < MOD_ROWS) : (row += 1) {
        ed.mod_row = row;
        var col: u8 = 0;
        while (col < modCols(row)) : (col += 1) {
            ed.mod_col = col;
            try t.expect(describe(&p, &ed, &buf).len > 10);
        }
    }
    // the MACRO face: seventeen rows — VELOCITY, then the sixteen —
    // every column of each, and the two range columns must name the
    // DESTINATION'S own unit or the number means nothing
    ed.face = .macro;
    p.macros[0] = .{ .dest = .cutoff, .min = 0, .max = 1000 };
    var mrow: u8 = 0;
    while (mrow < MACRO_ROWS) : (mrow += 1) {
        ed.mac_row = mrow;
        var mcol: u8 = 0;
        while (mcol < MACRO_COLS) : (mcol += 1) {
            ed.mac_col = mcol;
            try t.expect(describe(&p, &ed, &buf).len > 10);
        }
    }
    ed.mac_row = 1; // M01, bound to the cutoff above
    ed.mac_col = @intFromEnum(MacroCol.max);
    try t.expect(std.mem.indexOf(u8, describe(&p, &ed, &buf), "cutoff units") != null);
    // ... and the two strip-row stops (s92: the chip is a stop too)
    ed.zone = .strip;
    try t.expect(describe(&p, &ed, &buf).len > 10);
    ed.zone = .syn;
    try t.expect(std.mem.indexOf(u8, describe(&p, &ed, &buf), "DUST slot") != null);
}

test "dustedit: the MOD face is one stacked page - 4 LFOs, 2 envs, 8 routes" {
    var p = dust.defaultPatch();
    var ed = Editor{ .face = .mod, .zone = .steps };
    try t.expectEqual(@as(u8, 14), MOD_ROWS);

    // the cursor walks straight down through all three blocks
    try t.expectEqual(ModZone.lfo, modAt(0, 0).zone);
    try t.expectEqual(ModZone.env, modAt(4, 0).zone);
    try t.expectEqual(@as(u8, 0), modAt(4, 0).idx);
    try t.expectEqual(ModZone.route, modAt(6, 0).zone);
    try t.expectEqual(@as(u8, 7), modAt(13, 0).idx);

    // UP off the first row is the strip; the last row holds
    ed.mod_row = 0;
    try t.expect(moveVert(&ed, &p, -1));
    try t.expectEqual(Zone.strip, ed.zone);
    _ = moveVert(&ed, &p, 1);
    for (0..20) |_| _ = moveVert(&ed, &p, 1);
    try t.expectEqual(MOD_ROWS - 1, ed.mod_row);

    // the column count follows the block: a route has four, an LFO eight
    ed.mod_col = 7;
    ed.mod_row = 0;
    _ = moveVert(&ed, &p, 1);
    try t.expectEqual(@as(u8, 7), ed.mod_col);
    ed.mod_row = 5;
    _ = moveVert(&ed, &p, 1); // into the routes
    try t.expectEqual(@as(u8, 3), ed.mod_col);

    // ... and LEFT off the first column hands the cursor back to the rack
    ed.mod_col = 0;
    try t.expect(!moveHoriz(&ed, &p, -1));
}

test "dustedit: an LFO takes digits, cycles and LSDJ nudges" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{ .face = .mod, .zone = .steps, .mod_row = 0 };

    // SHAPE cycles, and a digit picks the entry outright
    ed.mod_col = @intFromEnum(LfoCol.shape);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(dust.LfoShape.tri, p.lfos[0].shape);
    _ = key(&ed, &p, &out, '5');
    p = out;
    try t.expectEqual(dust.LfoShape.sine, p.lfos[0].shape);

    // THE RATE is a clock: fine walks, coarse DOUBLES and halves
    ed.mod_col = @intFromEnum(LfoCol.rate);
    try t.expectEqual(@as(f32, 5), p.lfos[0].rate);
    _ = nudge(&ed, &p, &out, 1, true);
    p = out;
    try t.expectEqual(@as(f32, 10), p.lfos[0].rate);
    _ = nudge(&ed, &p, &out, -1, false);
    p = out;
    try t.expectEqual(@as(f32, 9.5), p.lfos[0].rate);
    // ... and typing replaces it
    for ("25") |ch| {
        _ = key(&ed, &p, &out, ch);
        p = out;
    }
    try t.expectEqual(@as(f32, 25), p.lfos[0].rate);

    // THE UNIT CONVERTS THE SPEED instead of reinterpreting it
    ed.mod_col = @intFromEnum(LfoCol.unit);
    p.lfos[0].rate = 50;
    p.lfos[0].rate_mode = .hz;
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(dust.RateMode.per_tick, p.lfos[0].rate_mode);
    try t.expectEqual(@as(f32, 1), p.lfos[0].rate);

    // DEPTH is signed and rails at ±100
    ed.mod_col = @intFromEnum(LfoCol.depth);
    ed.typing = false;
    _ = nudge(&ed, &p, &out, -1, true);
    p = out;
    try t.expectEqual(@as(i8, 90), p.lfos[0].depth);
    for (0..30) |_| {
        _ = nudge(&ed, &p, &out, -1, true);
        p = out;
    }
    try t.expectEqual(@as(i8, -100), p.lfos[0].depth);

    // PHASE is a register: hex
    ed.mod_col = @intFromEnum(LfoCol.phase);
    ed.typing = false;
    for ("C0") |ch| {
        _ = key(&ed, &p, &out, ch);
        p = out;
    }
    try t.expectEqual(@as(u8, 0xC0), p.lfos[0].phase);

    // FADE is a quantity in milliseconds: decimal
    ed.mod_col = @intFromEnum(LfoCol.fade);
    ed.typing = false;
    for ("250") |ch| {
        _ = key(&ed, &p, &out, ch);
        p = out;
    }
    try t.expectEqual(@as(u16, 250), p.lfos[0].fade_ms);
}

test "dustedit: a route's amount is in its DESTINATION'S units, and seeds" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{ .face = .mod, .zone = .steps, .mod_row = 6 };

    // an unaddressed route is off, and its amount has no rail to speak of
    try t.expectEqual(dust.ModDest.none, p.routes[0].dst);
    ed.mod_col = @intFromEnum(RouteCol.dst);
    _ = nudge(&ed, &p, &out, 1, false); // -> cutoff
    p = out;
    try t.expectEqual(dust.ModDest.cutoff, p.routes[0].dst);
    // ADDRESSING A ROUTE SEEDS IT (the send's own rule): it does
    // something the moment it points somewhere
    try t.expectEqual(@as(i16, 400), p.routes[0].amount);

    // the amount's rail is the destination's own: cutoff units here...
    ed.mod_col = @intFromEnum(RouteCol.amount);
    for (0..40) |_| {
        _ = nudge(&ed, &p, &out, 1, true);
        p = out;
    }
    try t.expectEqual(@as(i16, 2047), p.routes[0].amount);

    // ... and re-pointing it at a NIBBLE re-rails the number, because
    // 2047 means nothing on a 4-bit resonance
    ed.mod_col = @intFromEnum(RouteCol.dst);
    modStore(&p, modAt(6, @intFromEnum(RouteCol.dst)), @intFromEnum(dust.ModDest.resonance));
    try t.expectEqual(@as(i16, 15), p.routes[0].amount);

    // BACKSPACE on the destination switches the route off entirely
    _ = command(&ed, &p, &out, .backspace);
    p = out;
    try t.expectEqual(dust.ModDest.none, p.routes[0].dst);
    try t.expectEqual(@as(i16, 0), p.routes[0].amount);
}

test "dustedit: the picker opens on the two vocabularies and nowhere else" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{ .face = .mod, .zone = .steps, .mod_row = 6 };

    ed.mod_col = @intFromEnum(RouteCol.src);
    try t.expectEqual(Pick.src, pickAt(&ed).?);
    ed.mod_col = @intFromEnum(RouteCol.dst);
    try t.expectEqual(Pick.dst, pickAt(&ed).?);
    ed.mod_col = @intFromEnum(RouteCol.amount);
    try t.expectEqual(@as(?Pick, null), pickAt(&ed));
    ed.mod_row = 0; // an LFO row has no vocabulary to teach
    ed.mod_col = 0;
    try t.expectEqual(@as(?Pick, null), pickAt(&ed));

    // a pick lands through the same store a typed digit uses, seeding
    // the amount exactly as the nudge road does
    ed.mod_row = 7;
    ed.mod_col = @intFromEnum(RouteCol.dst);
    const act = applyPick(&ed, &p, &out, @intFromEnum(dust.ModDest.detune_all));
    try t.expectEqual(@as(u8, 1), act.write.route);
    p = out;
    try t.expectEqual(dust.ModDest.detune_all, p.routes[1].dst);
    try t.expectEqual(@as(i16, 50), p.routes[1].amount); // cents, and musical
    try t.expectEqual(@as(u8, @intFromEnum(dust.ModDest.detune_all)), pickCur(&p, &ed));
}

test "dustedit: an envelope's times are milliseconds, its sustain a percent" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{ .face = .mod, .zone = .steps, .mod_row = 4 };

    ed.mod_col = @intFromEnum(EnvCol.attack);
    for ("500") |ch| {
        _ = key(&ed, &p, &out, ch);
        p = out;
    }
    try t.expectEqual(@as(u16, 500), p.mod_envs[0].attack_ms);

    ed.mod_col = @intFromEnum(EnvCol.sustain);
    ed.typing = false;
    try t.expectEqual(@as(u8, 100), p.mod_envs[0].sustain); // a fresh env is a constant
    _ = nudge(&ed, &p, &out, -1, true);
    p = out;
    try t.expectEqual(@as(u8, 90), p.mod_envs[0].sustain);

    ed.mod_col = @intFromEnum(EnvCol.loop);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expect(p.mod_envs[0].loop);

    // the record names the OBJECT, not the cell: one LFO, one envelope,
    // one route per record (the EQ's rule)
    ed.mod_row = 5;
    ed.mod_col = @intFromEnum(EnvCol.decay);
    const act = nudge(&ed, &p, &out, 1, true);
    try t.expectEqual(@as(u8, 1), act.write.env);
}

test "dustedit: XIII.d - the topology row, the chord, the strum" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{};
    refocus(&ed, &p);

    // the two vocabularies CYCLE on SHIFT+arrows like every other enum
    ed.cur = indexOf(.mode);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(dust.VoiceMode.chord, p.voice_mode);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(dust.VoiceMode.unison, p.voice_mode); // wraps

    ed.cur = indexOf(.gate_src);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(dust.GateSource.grain, p.gate_source);

    // three states, and the digit of the one you want also works
    ed.cur = indexOf(.hard_restart);
    _ = key(&ed, &p, &out, '2');
    p = out;
    try t.expectEqual(dust.HardRestart.full, p.hard_restart);

    // a QUANTITY reads decimal: milliseconds, typed and nudged
    ed.cur = indexOf(.hr_ms);
    ed.typing = false;
    for ("25") |ch| {
        _ = key(&ed, &p, &out, ch);
        p = out;
    }
    try t.expectEqual(@as(u16, 25), p.hr_ms);
    _ = nudge(&ed, &p, &out, -1, true);
    p = out;
    try t.expectEqual(@as(u16, 15), p.hr_ms);

    // the chord is SIGNED semitones, one per voice
    ed.cur = indexOf(.chord2);
    ed.typing = false;
    _ = key(&ed, &p, &out, '4');
    p = out;
    try t.expectEqual(@as(i8, 4), p.chord[1]);
    _ = nudge(&ed, &p, &out, 1, true); // an octave
    p = out;
    try t.expectEqual(@as(i8, 16), p.chord[1]);
    // ... and its rail is three octaves either way
    for (0..8) |_| {
        _ = nudge(&ed, &p, &out, 1, true);
        p = out;
    }
    try t.expectEqual(dust.CHORD_MAX, p.chord[1]);

    ed.cur = indexOf(.strum);
    ed.typing = false;
    for ("60") |ch| {
        _ = key(&ed, &p, &out, ch);
        p = out;
    }
    try t.expectEqual(@as(u16, 60), p.strum_ms);
}

test "dustedit: XIII.d - the grain clock is the one float on the face" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{};
    refocus(&ed, &p);
    ed.cur = indexOf(.grain_hz);
    try t.expectEqual(Kind.rate, slotOf(ed.cur).kind);

    // digits shift in decimally, the LFO rate's own dialect
    for ("120") |ch| {
        _ = key(&ed, &p, &out, ch);
        p = out;
    }
    try t.expectEqual(@as(f32, 120), p.grain_hz);

    // a rate is MULTIPLICATIVE to the ear: coarse halves and doubles
    _ = nudge(&ed, &p, &out, -1, true);
    p = out;
    try t.expectEqual(@as(f32, 60), p.grain_hz);
    // ... fine walks by a whole Hz
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(@as(f32, 61), p.grain_hz);
    // and the rails hold from both ends
    for (0..12) |_| {
        _ = nudge(&ed, &p, &out, 1, true);
        p = out;
    }
    try t.expectEqual(dust.GRAIN_MAX_HZ, p.grain_hz);
    ed.typing = false;
    _ = key(&ed, &p, &out, '.');
    p = out;
    try t.expectEqual(dust.GRAIN_MIN_HZ, p.grain_hz);

    // THE VALUE TRAVELS AS BITS, so an undo record carries it exactly
    p.grain_hz = 96.5;
    var q = dust.defaultPatch();
    store(&q, .grain_hz, value(&p, .grain_hz));
    try t.expectEqual(@as(f32, 96.5), q.grain_hz);
}

test "dustedit: XIII.e++ - SRC hands the level to an envelope, RETRIG cycles" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{};
    refocus(&ed, &p);

    // the selector cycles chip -> env A -> env B -> chip, and the digit
    // of the one you want also works
    ed.cur = indexOf(.amp_src);
    try t.expectEqual(Kind.cycle, slotOf(ed.cur).kind);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(dust.AmpSrc.env_a, p.amp_src);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(dust.AmpSrc.env_b, p.amp_src);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(dust.AmpSrc.chip, p.amp_src); // wraps
    _ = key(&ed, &p, &out, '1');
    p = out;
    try t.expectEqual(dust.AmpSrc.env_a, p.amp_src);

    // the retrigger is a TWO-WORD cycle, not a bare checkbox (§8j):
    // keep <-> zero, and it sits one cell right of the selector
    ed.cur = indexOf(.amp_trig);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(dust.AmpTrig.zero, p.amp_trig);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(dust.AmpTrig.keep, p.amp_trig);
    try t.expectEqual(indexOf(.amp_trig), indexOf(.amp_src) + 1);
}

test "dustedit: XIII.d - arrows reach every field on the VOICE face" {
    var p = dust.defaultPatch();
    var ed = Editor{};
    refocus(&ed, &p);
    // walk DOWN the rows and RIGHT along each: no field is unreachable
    var seen: [FIELDS.len]bool = @splat(false);
    var guard: usize = 0;
    while (guard < 256) : (guard += 1) {
        seen[ed.cur] = true;
        if (ed.cur + 1 >= FIELDS.len) break;
        if (!moveHoriz(&ed, &p, 1)) break;
    }
    ed.cur = 0;
    guard = 0;
    while (guard < 64) : (guard += 1) {
        seen[ed.cur] = true;
        _ = moveVert(&ed, &p, 1);
    }
    for (seen, 0..) |ok, i| {
        if (!ok) {
            std.debug.print("unreachable VOICE field: {s}\n", .{@tagName(FIELDS[i].f)});
            try t.expect(false);
        }
    }
}

// ------------------------------------------------------------- XIII.e

test "dustedit: the MACRO face is seventeen rows of one object" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{ .face = .macro, .zone = .steps };
    try t.expectEqual(@as(u8, 17), MACRO_ROWS);

    // ROW 0 IS VELOCITY'S, and it is the binding a fresh patch carries:
    // the patch's OWN level (s88 — the chip's nibble clicked)
    try t.expectEqual(dust.ModDest.amp, bindAt(&p, 0).dest);
    try t.expectEqual(@as(i16, -@as(i16, dust.AMP_MAX)), bindAt(&p, 0).min);
    try t.expectEqual(@as(i16, 0), bindAt(&p, 0).max);
    // ... and rows 1.. are the sixteen `SFx` slots, born addressing
    // nothing (a macro is what you bind; an unbound one is not a knob
    // that lies)
    for (1..MACRO_ROWS) |r| {
        try t.expectEqual(dust.ModDest.none, bindAt(&p, @intCast(r)).dest);
        try t.expect(!bindAt(&p, @intCast(r)).live());
    }

    // the cursor walks down through all seventeen and off the top to
    // the strip, exactly as the MOD face's fourteen do
    ed.mac_row = 0;
    try t.expect(moveVert(&ed, &p, -1));
    try t.expectEqual(Zone.strip, ed.zone);
    ed.zone = .steps;
    for (0..30) |_| _ = moveVert(&ed, &p, 1);
    try t.expectEqual(MACRO_ROWS - 1, ed.mac_row);
    // ... and LEFT off the first column leaves the editor for the rack
    ed.mac_col = 0;
    try t.expect(!moveHoriz(&ed, &p, -1));

    // ADDRESSING A DESTINATION SEEDS THE RANGE, so the binding does
    // something the moment it points somewhere (the route's own rule)
    ed.mac_row = 1;
    ed.mac_col = @intFromEnum(MacroCol.dest);
    _ = applyPick(&ed, &p, &out, @intFromEnum(dust.ModDest.cutoff));
    try t.expectEqual(@as(i16, 0), out.macros[0].min);
    try t.expectEqual(@as(i16, 400), out.macros[0].max); // cutoff's default
    try t.expect(out.macros[0].live());

    // ... and VELOCITY seeds the other way up, because full velocity
    // must stay INERT (a file with no vol column renders unchanged)
    p = dust.defaultPatch();
    p.vel = .{};
    out = p;
    ed.mac_row = 0;
    _ = applyPick(&ed, &p, &out, @intFromEnum(dust.ModDest.cutoff));
    try t.expectEqual(@as(i16, -400), out.vel.min);
    try t.expectEqual(@as(i16, 0), out.vel.max);
    try t.expectEqual(@as(f32, 0), out.vel.value(1.0));
}

test "dustedit: a macro's range is typed and nudged in its own units" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{ .face = .macro, .zone = .steps, .mac_row = 1 };
    p.macros[0] = .{ .dest = .cutoff, .min = 0, .max = 400 };

    // MAX takes digits decimally and rails on the DESTINATION's own max
    ed.mac_col = @intFromEnum(MacroCol.max);
    for ("1900") |ch| {
        const a = key(&ed, &p, &out, ch);
        try t.expect(a == .write);
        p = out;
    }
    try t.expectEqual(@as(i16, 1900), p.macros[0].max);
    // 2047 is the cutoff's rail; a fifth digit cannot pass it
    _ = key(&ed, &p, &out, '9');
    try t.expectEqual(@as(i16, 2047), out.macros[0].max);

    // a MINUS flips the sign in place — a macro that runs DOWNWARD is
    // min above max and nothing else changes
    p = out;
    ed.typing = false;
    _ = key(&ed, &p, &out, '-');
    try t.expectEqual(@as(i16, -2047), out.macros[0].max);

    // SHIFT+arrows: fine ±1, coarse the destination's own step
    p = dust.defaultPatch();
    p.macros[0] = .{ .dest = .cutoff, .min = 0, .max = 400 };
    out = p;
    _ = nudge(&ed, &p, &out, 1, false);
    try t.expectEqual(@as(i16, 401), out.macros[0].max);
    _ = nudge(&ed, &p, &out, 1, true);
    try t.expectEqual(@as(i16, 400 + 128), out.macros[0].max); // cutoff's coarse

    // BACKSPACE clears the cell, and on DEST that is how a binding is
    // switched off
    ed.mac_col = @intFromEnum(MacroCol.dest);
    _ = command(&ed, &p, &out, .backspace);
    try t.expectEqual(dust.ModDest.none, out.macros[0].dest);
}

test "dustedit: a macro LABEL types, backspaces and clears" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{ .face = .macro, .zone = .steps, .mac_row = 3 };
    ed.mac_col = @intFromEnum(MacroCol.label);
    refocus(&ed, &p);
    ed.face = .macro;
    ed.mac_row = 3;
    ed.mac_col = @intFromEnum(MacroCol.label);
    ed.label_len = 0;

    for ("pwm") |ch| {
        const a = key(&ed, &p, &out, ch);
        try t.expect(a == .write);
        p = out;
    }
    try t.expectEqualStrings("PWM", p.macros[2].labelTrim()); // upper, like the name
    _ = command(&ed, &p, &out, .backspace);
    try t.expectEqualStrings("PW", out.macros[2].labelTrim());
    p = out;
    _ = command(&ed, &p, &out, .clear);
    try t.expectEqual(@as(usize, 0), out.macros[2].labelTrim().len);
    // a full label refuses rather than silently dropping a character
    p = dust.defaultPatch();
    ed.label_len = dust.BIND_LABEL;
    const a = key(&ed, &p, &out, 'X');
    try t.expect(a == .refuse);
}

test "s102: onTextField — NAME and the macro LABEL are text, the rest is the piano's" {
    var p = dust.defaultPatch();
    var ed = Editor{}; // VOICE face, cur 0 = the NAME slot
    try t.expect(slotOf(0).kind == .text);
    try t.expect(onTextField(&ed, &p));
    ed.cur = 1; // a value slot: JAM's piano may take these keys
    try t.expect(!onTextField(&ed, &p));
    ed.zone = .strip; // the strip never types
    try t.expect(!onTextField(&ed, &p));
    // the MACRO face: exactly the label cells answer true
    ed = .{ .face = .macro, .zone = .steps };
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
    try t.expect(found_text);
}

// ------------------------------------------------------- XXX.2b THE FM FACE

fn fmPatch() Patch {
    var p = dust.defaultPatch();
    p.fm.on = true;
    p.fm.setAlgo(.bend);
    p.fm.ops[0].ratio = 2.76;
    return p;
}

fn fmEd(row: u8, col: u8) Editor {
    return .{ .face = .fm, .zone = .steps, .fm_row = row, .fm_col = col };
}

test "dustedit: the FM face walks nine rows, the SID row keeps the column" {
    var p = fmPatch();
    var ed = Editor{ .face = .fm, .zone = .strip };
    // DOWN off the strip lands on row 0, UP from row 0 goes back to it
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(Zone.steps, ed.zone);
    try t.expectEqual(FmCell.on, fmAt(&p, ed.fm_row, ed.fm_col));
    _ = moveHoriz(&ed, &p, 1);
    try t.expectEqual(FmCell.algo, fmAt(&p, ed.fm_row, ed.fm_col));
    for (0..2) |_| _ = moveHoriz(&ed, &p, 1); // row 0 has three cells: the edge holds
    try t.expectEqual(FmCell.retrig, fmAt(&p, ed.fm_row, ed.fm_col));
    _ = moveHoriz(&ed, &p, -1);
    _ = moveVert(&ed, &p, 1);
    try t.expectEqual(FmCell.floor, fmAt(&p, ed.fm_row, ed.fm_col));
    _ = moveHoriz(&ed, &p, 1);
    try t.expectEqual(FmCell.lock, fmAt(&p, ed.fm_row, ed.fm_col));
    // the LINK row is the algorithm's three edges (BEND: op2>op1,
    // op1>bend, op3>bend), so column 2 survives the step down
    _ = moveVert(&ed, &p, 1);
    try t.expectEqual(FmCell{ .link = 2 }, fmAt(&p, ed.fm_row, ed.fm_col));
    // Phase 3's SID IN row: five cells, PW / CUT / SYNC, column 2 is CUT's source
    _ = moveVert(&ed, &p, 1);
    try t.expectEqual(FmCell.cut_src, fmAt(&p, ed.fm_row, ed.fm_col));
    for (0..9) |_| _ = moveHoriz(&ed, &p, 1);
    try t.expectEqual(FmCell.sync_src, fmAt(&p, ed.fm_row, ed.fm_col));
    for (0..2) |_| _ = moveHoriz(&ed, &p, -1);
    // ... into the table, across it to HEARD
    _ = moveVert(&ed, &p, 1);
    try t.expectEqual(FM_OP_ROW, ed.fm_row);
    for (0..20) |_| _ = moveHoriz(&ed, &p, 1);
    try t.expectEqual(@as(u8, FM_OP_COLS - 1), ed.fm_col);
    // walk the column back to DETUNE, then down to the SID: its ONE cell
    // is HEARD, LEFT/RIGHT hold there, and UP returns to DETUNE
    for (0..6) |_| _ = moveHoriz(&ed, &p, -1);
    try t.expectEqual(@as(u8, @intFromEnum(FmCol.detune)), ed.fm_col);
    for (0..10) |_| _ = moveVert(&ed, &p, 1);
    try t.expectEqual(FM_SID_ROW, ed.fm_row);
    try t.expectEqual(FmCell.sid_heard, fmAt(&p, ed.fm_row, ed.fm_col));
    try t.expect(moveHoriz(&ed, &p, -1));
    try t.expectEqual(FM_SID_ROW, ed.fm_row);
    try t.expectEqual(@as(?u8, @intFromEnum(FmCol.heard)), fmTableCol(&ed));
    _ = moveVert(&ed, &p, -1);
    try t.expectEqual(FmCell{ .op = .{ .i = 3, .col = .detune } }, fmAt(&p, ed.fm_row, ed.fm_col));
    // LEFT off the table's first column leaves for the rack
    for (0..3) |_| _ = moveHoriz(&ed, &p, -1);
    try t.expect(!moveHoriz(&ed, &p, -1));
    // UP from row 0 is the strip
    ed.fm_row = 0;
    _ = moveVert(&ed, &p, -1);
    try t.expectEqual(Zone.strip, ed.zone);
}

test "dustedit: FM cells type fixed-point and nudge LSDJ, on their own rails" {
    var p = fmPatch();
    var out = p;
    // RATIO x1000: `2760` is 2.760, the digits shift in
    var ed = fmEd(FM_OP_ROW + 1, @intFromEnum(FmCol.ratio));
    for ("2760") |ch| {
        try t.expectEqual(Action{ .write = .fm }, key(&ed, &p, &out, ch));
        p = out;
    }
    try t.expectApproxEqAbs(@as(f32, 2.76), p.fm.ops[1].ratio, 1e-6);
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("2.760", fmText(&p, fmAt(&p, ed.fm_row, ed.fm_col), &buf));
    // fine is one raw step, coarse a whole ratio; the rails hold
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqualStrings("2.761", fmText(&p, fmAt(&p, ed.fm_row, ed.fm_col), &buf));
    _ = nudge(&ed, &p, &out, 1, true);
    p = out;
    try t.expectEqualStrings("3.761", fmText(&p, fmAt(&p, ed.fm_row, ed.fm_col), &buf));
    for (0..100) |_| {
        _ = nudge(&ed, &p, &out, -1, true);
        p = out;
    }
    try t.expectEqualStrings("0.001", fmText(&p, fmAt(&p, ed.fm_row, ed.fm_col), &buf));
    for (0..100) |_| {
        _ = nudge(&ed, &p, &out, 1, true);
        p = out;
    }
    try t.expectEqualStrings("64.000", fmText(&p, fmAt(&p, ed.fm_row, ed.fm_col), &buf));
    // `.` clears to the operator's own default
    _ = key(&ed, &p, &out, '.');
    p = out;
    try t.expectEqual(@as(f32, 1), p.fm.ops[1].ratio);

    // every coarse step the spec names, one nudge each
    const Case = struct { cell: FmCell, coarse: i32 };
    const cases = [_]Case{
        .{ .cell = .carrier, .coarse = 100 }, // 1.00
        .{ .cell = .{ .link = 0 }, .coarse = 100 }, // OP2>OP1: an index, 1.00
        .{ .cell = .{ .op = .{ .i = 0, .col = .detune } }, .coarse = 100 }, // a semitone
        .{ .cell = .{ .op = .{ .i = 0, .col = .a } }, .coarse = 100 }, // ms
        .{ .cell = .{ .op = .{ .i = 0, .col = .s } }, .coarse = 10 },
        .{ .cell = .{ .op = .{ .i = 0, .col = .fdbk } }, .coarse = 10 }, // 0.10
        .{ .cell = .{ .op = .{ .i = 0, .col = .heard } }, .coarse = 10 },
        .{ .cell = .sid_heard, .coarse = 10 },
    };
    for (cases) |cs| try t.expectEqual(cs.coarse, fmSpec(&p, cs.cell).coarse);
    // a link INTO the SID is whole % (±10000) with a coarse step of 10
    var q = p;
    q.fm.setAlgo(.sid_last); // op3>op2, op2>op1, op1>sid
    try t.expect(fmLinkIntoSid(&q, 2));
    try t.expectEqual(@as(i32, 10), fmSpec(&q, .{ .link = 2 }).coarse);
    try t.expectEqual(@as(i32, 10000), fmSpec(&q, .{ .link = 2 }).max);
    try t.expectEqualStrings("100", fmText(&q, .{ .link = 2 }, &buf));
    try t.expectEqualStrings("1.50", fmText(&q, .{ .link = 1 }, &buf));
    // S stops at 100, a signed cell takes `-`
    ed = fmEd(FM_OP_ROW, @intFromEnum(FmCol.s));
    for (0..20) |_| {
        _ = nudge(&ed, &p, &out, 1, true);
        p = out;
    }
    try t.expectEqual(@as(u16, 100), p.fm.ops[0].env[2]);
    ed = fmEd(FM_OP_ROW, @intFromEnum(FmCol.fdbk));
    for ("150") |ch| {
        _ = key(&ed, &p, &out, ch);
        p = out;
    }
    _ = key(&ed, &p, &out, '-');
    p = out;
    try t.expectApproxEqAbs(@as(f32, -1.5), p.fm.fb[0], 1e-6);
    try t.expectEqualStrings("-1.50", fmText(&p, fmAt(&p, ed.fm_row, ed.fm_col), &buf));
    // FIXED: 0 follows the note and reads `--`; x10 Hz otherwise
    ed = fmEd(FM_OP_ROW, @intFromEnum(FmCol.fixed));
    try t.expectEqualStrings("--", fmText(&p, fmAt(&p, ed.fm_row, ed.fm_col), &buf));
    for ("4400") |ch| {
        _ = key(&ed, &p, &out, ch);
        p = out;
    }
    try t.expectEqual(@as(f32, 440), p.fm.ops[0].hz);
    try t.expectEqualStrings("440.0", fmText(&p, fmAt(&p, ed.fm_row, ed.fm_col), &buf));
    // ... and the RATIO beside it greys: a fixed frequency overrides it
    try t.expect(fmCellOff(&p, .{ .op = .{ .i = 0, .col = .ratio } }));
    // a NaN from a hand-edited file reads 0 and never traps
    p.fm.carrier = std.math.nan(f32);
    try t.expectEqual(@as(i32, 1), fmValue(&p, .carrier));
}

test "XXXV.1: the FM face's RETRIG - its two words, the clear, and what the FM switch gives a new patch" {
    var p = fmPatch(); // a section somebody made, no word in it
    var out = p;
    var buf: [192]u8 = undefined;
    var ed = fmEd(0, 2);
    try t.expectEqual(FmCell.retrig, fmAt(&p, 0, 2));
    try t.expectEqualStrings("GATE", fmText(&p, .retrig, &buf));
    try t.expectEqualStrings("a note over a held one does not strike the operators", describe(&p, &ed, &buf));
    try t.expectEqual(Action{ .write = .fm }, nudge(&ed, &p, &out, 1, false));
    p = out;
    try t.expectEqualStrings("NOTE", fmText(&p, .retrig, &buf));
    try t.expectEqualStrings("every note strikes the operators, over a held one too", describe(&p, &ed, &buf));
    _ = nudge(&ed, &p, &out, 1, true); // two words: it wraps
    try t.expectEqual(dust.FmRetrig.gate, out.fm.retrig);
    try t.expectEqual(Action{ .write = .fm }, command(&ed, &p, &out, .backspace));
    try t.expectEqual(dust.FmRetrig.gate, out.fm.retrig);
    try t.expectEqual(Action{ .write = .fm }, key(&ed, &out, &p, '1'));
    try t.expectEqual(dust.FmRetrig.note, p.fm.retrig);
    try t.expectEqual(Action.pass, key(&ed, &p, &out, '2'));

    // FM switched on where nobody has been, by the digit and by the nudge
    p = dust.defaultPatch();
    ed = fmEd(0, 0);
    _ = key(&ed, &p, &out, '1');
    try t.expect(out.fm.on and out.fm.retrig == .note);
    _ = nudge(&ed, &p, &out, 1, false);
    try t.expect(out.fm.on and out.fm.retrig == .note);
    p = fmPatch();
    p.fm.on = false; // made and switched off: what it said it still says
    _ = key(&ed, &p, &out, '1');
    try t.expect(out.fm.on and out.fm.retrig == .gate);
}

test "dustedit: ALGO picks through setAlgo, and LINK draws its edges only" {
    var p = fmPatch();
    var out = p;
    p.fm.amt = .{ 9, 9, 9, 9 };
    var ed = fmEd(0, 1);
    _ = nudge(&ed, &p, &out, 1, false); // BEND -> FEEDBACK
    try t.expectEqual(dust.FmAlgo.feedback, out.fm.algo);
    // a fresh pick brings its OWN amounts and mix
    try t.expectEqual(fm.ALGOS[4].amt, out.fm.amt);
    try t.expectEqual(fm.ALGOS[4].out, out.fm.out);
    // the operators are not the algorithm's: they stay as dialed
    try t.expectEqual(p.fm.ops, out.fm.ops);
    // cycling wraps both ways
    p = out;
    _ = nudge(&ed, &p, &out, 2, false);
    try t.expectEqual(dust.FmAlgo.sid_last, out.fm.algo);
    // a typed digit is the algorithm's number
    _ = key(&ed, &p, &out, '3');
    try t.expectEqual(dust.FmAlgo.bend, out.fm.algo);
    // the LINK row's width is the picked algorithm's non-null edges
    const want = [_]u8{ 3, 2, 3, 3, 3, 3 };
    for (want, 0..) |n, a| {
        var q = p;
        q.fm.setAlgo(@enumFromInt(a));
        try t.expectEqual(n, fmEdgeCount(&q));
        try t.expectEqual(n, fmCols(&q, FM_LINK_ROW));
        // ... and a LINK names exactly its edge's amount
        for (0..n) |k| {
            const e = fmEdgeIndex(&q, @intCast(k)).?;
            try t.expect(fm.ALGOS[a].edges[e] != null);
        }
    }
    // the cursor on a LINK column the new algorithm lacks is clamped
    p.fm.setAlgo(.bend);
    ed = fmEd(FM_LINK_ROW, 2);
    p.fm.setAlgo(.sid_first); // two edges
    clamp(&ed, &p);
    try t.expectEqual(@as(u8, 1), ed.fm_col);
}

test "dustedit: WAVE cycles the eight, and a foreign duty reads pNN" {
    var p = fmPatch();
    var out = p;
    var buf: [8]u8 = undefined;
    const ed = fmEd(FM_OP_ROW, @intFromEnum(FmCol.wave));
    var e2 = ed;
    const names = [_][]const u8{ "sine", "tri", "saw", "square", "p10", "p25", "p75", "p90", "sine" };
    for (names) |nm| {
        try t.expectEqualStrings(nm, fmWaveName(&p.fm.ops[0], &buf));
        _ = nudge(&e2, &p, &out, 1, false);
        p = out;
    }
    p.fm.ops[0].wave = .pulse;
    p.fm.ops[0].duty = 40;
    try t.expectEqualStrings("p40", fmWaveName(&p.fm.ops[0], &buf));
    try t.expectEqual(@as(i32, 5), fmWaveIndex(&p.fm.ops[0])); // nearest: p25
    _ = nudge(&e2, &p, &out, 1, false);
    try t.expectEqual(@as(u8, 75), out.fm.ops[0].duty);
}

test "dustedit: the sideways scroll is stateless - its first column at 55 and 75" {
    // 100 columns leave the pane 75: the whole table, whatever the cursor
    try t.expect(FM_TAB_W <= 75);
    for (0..FM_OP_COLS) |k| try t.expectEqual(@as(u8, 0), fmFirstCol(@intCast(k), 75));
    try t.expectEqual(@as(u8, FM_OP_COLS), fmColsShown(0, 75));
    // 80 columns leave it 55: WAVE..S from the left, and the table moves
    // only once the cursor's cell would leave the pane
    const want = [FM_OP_COLS]u8{ 0, 0, 0, 0, 0, 0, 0, 1, 2, 3 };
    for (want, 0..) |f, k| {
        try t.expectEqual(f, fmFirstCol(@intCast(k), 55));
        // the cursor's whole cell is always shown
        try t.expect(k >= f and k < @as(usize, f) + fmColsShown(f, 55));
    }
    try t.expectEqual(@as(u8, 7), fmColsShown(0, 55)); // WAVE..S
    try t.expectEqual(@as(u8, 7), fmColsShown(3, 55)); // DETUNE..HEARD
    // no cursor in the table (rows 0..2, the strip): the table's head
    try t.expectEqual(@as(u8, 0), fmFirstCol(null, 55));
    // the SID row scrolls to its HEARD
    var ed = fmEd(FM_SID_ROW, 0);
    try t.expectEqual(@as(u8, 3), fmFirstCol(fmTableCol(&ed), 55));
    ed.fm_row = 1;
    try t.expectEqual(@as(?u8, null), fmTableCol(&ed));
}

test "dustedit: the FM greys - FM off, an unused operator, FLOOR/LOCK" {
    var p = fmPatch();
    // BEND uses op1..op3 (edges) and hears the SID: op4 is unused
    for (0..3) |i| try t.expect(fmOpUsed(&p, i));
    try t.expect(!fmOpUsed(&p, 3));
    // ... until it is heard or feeds itself
    p.fm.out[3] = 0.5;
    try t.expect(fmOpUsed(&p, 3));
    p.fm.out[3] = 0;
    p.fm.fb[3] = 0.25;
    try t.expect(fmOpUsed(&p, 3));
    // FLOOR and LOCK act only on a register something goes INTO
    try t.expect(!fmIntoSid(&p)); // BEND bends the output
    p.fm.setAlgo(.sid_last);
    try t.expect(fmIntoSid(&p));
    // an amount at 0 is OFF
    try t.expect(fmCellOff(&p, .{ .link = 0 })); // op3>op2 at 0
    try t.expect(!fmCellOff(&p, .{ .link = 1 }));
}

test "dustedit: every FM stop explains itself, and the clears put back defaults" {
    var buf: [192]u8 = undefined;
    for ([_]bool{ true, false }) |on| {
        for (0..fm.ALGOS.len) |a| {
            var p = fmPatch();
            p.fm.on = on;
            p.fm.setAlgo(@enumFromInt(a));
            for (0..FM_ROWS) |row| {
                for (0..fmCols(&p, @intCast(row))) |col| {
                    const ed = fmEd(@intCast(row), @intCast(col));
                    const d = describe(&p, &ed, &buf);
                    try t.expect(d.len > 12);
                    try t.expect(std.mem.indexOf(u8, d, "?") == null);
                }
            }
        }
    }
    // BACKSPACE on a link turns it off; on an envelope stage, FmOp{}'s own
    var p = fmPatch();
    var out = p;
    var ed = fmEd(FM_LINK_ROW, 1); // OP1>BEND 3.00
    try t.expectEqual(Action{ .write = .fm }, command(&ed, &p, &out, .backspace));
    try t.expectEqual(@as(f32, 0), out.fm.amt[1]);
    p.fm.ops[2].env[3] = 1234;
    ed = fmEd(FM_OP_ROW + 2, @intFromEnum(FmCol.r));
    _ = command(&ed, &p, &out, .delete);
    try t.expectEqual((dust.FmOp{}).env[3], out.fm.ops[2].env[3]);
    // ALGO has nothing to clear, and ENTER makes no rows here
    ed = fmEd(0, 1);
    try t.expectEqual(Action.pass, command(&ed, &p, &out, .clear));
    ed = fmEd(FM_OP_ROW, 0);
    try t.expectEqual(Action.pass, command(&ed, &p, &out, .insert_below));
    // the FM face is never a text field, never a picker
    try t.expect(!onTextField(&ed, &p));
    try t.expectEqual(@as(?Pick, null), pickAt(&ed));
}

test "dustedit: the SID row reads its wave off the VOICE face, never owns it" {
    var p = dust.defaultPatch(); // THREE SAWS: $20 on all three
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("saw", sidWaveText(&p, &buf));
    p.wave_base = .{ 0x10, 0x10, 0x10 };
    try t.expectEqualStrings("tri", sidWaveText(&p, &buf));
    // the voices disagree: each one's, in voice order
    p.wave_base = .{ 0x10, 0x20, 0x41 }; // the gate bit is never the patch's
    try t.expectEqualStrings("tri / saw / pulse", sidWaveText(&p, &buf));
    // a combined wave in the VOICE face's letters; ring/sync/test as words
    p.wave_base = .{ 0x64, 0x64, 0x64 };
    try t.expectEqualStrings("PS ring", sidWaveText(&p, &buf));
    p.wave_base = .{ 0x12, 0x18, 0x00 };
    try t.expectEqualStrings("tri sync / tri test / none", sidWaveText(&p, &buf));
    // a short buffer cuts, it never traps
    try t.expectEqualStrings("tri sync", sidWaveText(&p, buf[0..10]));
}

test "dustedit: Phase 3's SID IN row - sources cycle, amounts rail, the greys follow" {
    var p = fmPatch();
    var out = p;
    var buf: [16]u8 = undefined;
    // PW's source cycles --, OP1..OP4, SID and wraps; SYNC stops at OP4
    var ed = fmEd(FM_SIDIN_ROW, 0);
    const names = [_][]const u8{ "--", "OP1", "OP2", "OP3", "OP4", "SID", "--" };
    for (names) |nm| {
        try t.expectEqualStrings(nm, fmText(&p, .pw_src, &buf));
        _ = nudge(&ed, &p, &out, 1, false);
        p = out;
    }
    ed = fmEd(FM_SIDIN_ROW, 4);
    for (0..5) |_| {
        _ = nudge(&ed, &p, &out, 1, false);
        p = out;
    }
    try t.expectEqual(dust.FmSrc.none, p.fm.sync_src); // --, OP1..OP4, -- : no SID
    // the amounts are the registers' own units: PW +-4095 (coarse 256), CUT +-2047 (128)
    try t.expectEqual(@as(i32, 256), fmSpec(&p, .pw_amt).coarse);
    try t.expectEqual(@as(i32, 2047), fmSpec(&p, .cut_amt).max);
    ed = fmEd(FM_SIDIN_ROW, 1);
    for ("1500") |ch| {
        _ = key(&ed, &p, &out, ch);
        p = out;
    }
    try t.expectEqual(@as(i16, 1500), p.fm.pw_amt);
    try t.expectEqualStrings("+1500", fmText(&p, .pw_amt, &buf));
    // an amount with no source is OFF, and so is a source with no amount
    p.fm.pw_src = .none; // (the cycle above ended one past `--`, on OP1)
    try t.expect(fmCellOff(&p, .pw_amt));
    p.fm.pw_src = .op4;
    try t.expect(!fmCellOff(&p, .pw_amt));
    // ... and the operator it names is in use now, wherever the algorithm put it
    try t.expect(fmOpUsed(&p, 3));
    p.fm.pw_src = .none;
    try t.expect(!fmOpUsed(&p, 3)); // BEND has no edge to op4
    p.fm.sync_src = .op4;
    try t.expect(fmOpUsed(&p, 3));
    // the clears put a target back to off
    ed = fmEd(FM_SIDIN_ROW, 4);
    _ = command(&ed, &p, &out, .backspace);
    try t.expectEqual(dust.FmSrc.none, out.fm.sync_src);
}

test "a width typed into a step that holds sets it, one that adds goes on adding" {
    var p = dust.defaultPatch();
    var out = p;
    var ed = Editor{ .face = .tables, .tab = .pulse, .col = 1 };
    p.pulse_clock.len = 0;
    for ([_]dust.PulseMode{ .hold, .absolute, .delta }, [_]dust.PulseMode{ .absolute, .absolute, .delta }, 0..) |from, to, row| {
        ed.row = @intCast(row);
        refocus(&ed, &p);
        for ("100", 0..) |ch, i| {
            if (i == 1 and from != .hold) p.pulse[row].mode = from; // (the first digit gave birth to it)
            try t.expect(key(&ed, &p, &out, ch) == .write);
            p = out;
        }
        try t.expectEqual(to, p.pulse[row].mode);
        try t.expectEqual(@as(i16, 0x100), p.pulse[row].value);
    }
    // a minus alone is no value yet, and `.` takes the number, not the sign
    p.pulse[0] = .{};
    ed.row = 0;
    refocus(&ed, &p);
    if (key(&ed, &p, &out, '-') == .write) p = out;
    try t.expectEqual(dust.PulseMode.hold, p.pulse[0].mode);
    p.pulse[1].mode = .delta;
    ed.row = 1;
    refocus(&ed, &p);
    _ = key(&ed, &p, &out, '.');
    try t.expectEqual(dust.PulseMode.delta, out.pulse[1].mode);
}

test "XXXV.3: -12 as it is printed, on every face that has a signed number" {
    var p = dust.defaultPatch();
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
        var ed = Editor{ .cur = indexOf(s.f) };
        for ([_]i32{ 0, 7, -7 }) |from| {
            store(&p, s.f, from);
            try T.type_(&ed, &p, &out, "-12");
            try t.expectEqual(@as(i32, -12), value(&p, s.f));
        }
    }
    // MOD: an LFO's DEPTH and a route's amount
    var ed = Editor{ .face = .mod, .mod_col = @intFromEnum(LfoCol.depth) };
    try T.type_(&ed, &p, &out, "-12");
    try t.expectEqual(@as(i32, -12), modValue(&p, modAt(0, @intFromEnum(LfoCol.depth))));
    p.routes[0].dst = .freq_1;
    ed = .{ .face = .mod, .mod_row = modRowOf(.route, 0), .mod_col = @intFromEnum(RouteCol.amount) };
    try T.type_(&ed, &p, &out, "-12");
    try t.expectEqual(@as(i16, -12), p.routes[0].amount);
    // MACRO: MIN
    p.macros[0] = .{ .dest = .freq_1, .min = 0, .max = 5 };
    ed = .{ .face = .macro, .mac_row = 1, .mac_col = @intFromEnum(MacroCol.min) };
    try T.type_(&ed, &p, &out, "-12");
    try t.expectEqual(@as(i16, -12), p.macros[0].min);
    // TABLES: a step that is there, and one that the minus gives birth to
    ed = .{ .face = .tables, .tab = .pitch, .col = 1 };
    p.pitch_clock.len = 0;
    for (0..2) |row| {
        ed.row = @intCast(row);
        try T.type_(&ed, &p, &out, "-12");
        try t.expectEqual(@as(i16, -12), p.pitch[row].value);
    }
    ed = .{ .face = .tables, .tab = .pulse, .col = 1 };
    p.pulse[0].mode = .delta;
    try T.type_(&ed, &p, &out, "-1F");
    try t.expectEqual(@as(i16, -0x1F), p.pulse[0].value);
    // FM: a feedback of -1.50
    p.fm.on = true;
    ed = fmEd(FM_OP_ROW, @intFromEnum(FmCol.fdbk));
    try T.type_(&ed, &p, &out, "-150");
    try t.expectApproxEqAbs(@as(f32, -1.5), p.fm.fb[0], 1e-6);
    // BKSP takes the minus with it
    _ = command(&ed, &p, &out, .backspace);
    p = out;
    _ = key(&ed, &p, &out, '5');
    try t.expectApproxEqAbs(@as(f32, 0.05), out.fm.fb[0], 1e-6);
}
