//! THE FX TRANSLATE (XII.7 / M42) — m64's ask, verbatim: *"I look at
//! class05.it. It does a lot of effects. I wonder if we can translate
//! corresponding FX IT<->SID - with a special paste operation?"*
//!
//! XII.6 carried the NOTE across a seam. This carries the GESTURE, and
//! it is a pure movy-free reducer in the patsel mold: the decision is a
//! value, main.zig does the writing, and the tests run from the player
//! root.
//!
//! **ONE CANONICAL SET, FIVE SPELLINGS.** Five dialects would be twenty
//! pairwise maps; instead every cell decodes into a small set of
//! GESTURES that all five can talk about — glide, slide, vibrato,
//! arpeggio, cut, delay, volume, send, speed — and every dialect
//! encodes them back. A dialect that has no word for a gesture says so
//! with a REASON, and the reason is what the report prints. Nothing
//! here guesses: every SID correspondence below is quoted from
//! `internal_docs/RESEARCH-SIDWIZARD.md` or read out of `swvoice.zig`, which
//! mirrors the 6502.
//!
//! **THE UNITS ARE THE HARD PART, and they are all integer.** Three
//! families measure pitch motion three ways and a byte-for-byte copy
//! would be wrong every time:
//!
//!   * IT's `Exx`/`Fxx`/`Gxx` step `xx*4` units of 1/64 semitone per
//!     tick — `player.slideFreq` indexes `linear_slide_up[n/4]`, whose
//!     own comment reads *"65536 * 2^(i/192) — i in 1/16ths of a
//!     semitone"*. So IT `xx` is exactly `xx/16` semitone = **6.25*xx
//!     cents** per tick, with no rounding anywhere.
//!   * SW's speed byte is EXPONENTIAL: `setFmod(a)` looks up
//!     `EXPTABH[a/2 + DPITCH]`, which works out to a per-frame
//!     multiplier of `2^((a/2 - 107)/12)` — constant in musical terms
//!     at any pitch, which is what SID-Wizard calls a *calculated*
//!     slide.
//!   * DUST and DUSK count CENTS PER TICK straight (`dust.FX_CENTS_MAX`).
//!
//! So the canonical rate is **IT's own `xx` byte**, and the two
//! conversions off it are done by SEARCHING THE ENGINES' OWN TABLES
//! (`ptbl.linear_slide_up` and `swtables`) for the closest match rather
//! than by a formula with a float in it. That makes the translate exact,
//! deterministic on every platform, and impossible to drift from the
//! players — if a table moves, this moves with it.
//!
//! **THE VIBRATO RATE INVERTS**, which is the trap this file exists to
//! not fall into. IT's period is `64/speed` ticks (`vib_pos +%=
//! speed*4` over a 256-entry wave); SW's is `2*rate` frames
//! (`swvoice.setVibr`: `vib_frequ = f*2`). Bigger is FASTER in one and
//! SLOWER in the other, so `rate = 32/speed`. That lands IT's speed 8
//! on SW's rate 4 — the mode of SID-Wizard's own 324 example
//! instruments, which is the check that says the arithmetic is right.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const itf = duet.it.format;
const patedit = @import("patedit.zig");
const chordedit = @import("chordedit.zig");
const fxm = duet.audio.fx;
const dustm = duet.sid.dust;
const swtbl = duet.sid.swtables;
const ptbl = duet.player.tables;
const t = std.testing;

// --------------------------------------------------------- the dialects

/// THE FIVE, as the docs name them. `.sd` and `.swm` share every effect
/// byte — they are the same language in two documents — and fork on
/// exactly one thing: a real `.swm` row has no room for DUET's sends
/// (m64's ruling, `audio/fx.zig`), because all four of its bytes go to
/// a C64.
pub const Dialect = enum {
    it,
    sd,
    swm,
    dust,
    dusk,

    pub fn isSw(self: Dialect) bool {
        return self == .sd or self == .swm;
    }

    /// The word the report and the receipt print. `patedit.kindWord`
    /// says the same four things about a COLUMN; this adds the fifth,
    /// which is a DOCUMENT and so has no ColKind of its own.
    pub fn word(self: Dialect) []const u8 {
        return switch (self) {
            .it => "IT",
            .sd => "SID",
            .swm => "SW",
            .dust => "DUST",
            .dusk => "DUSK",
        };
    }

    /// The ColKind whose send bytes this dialect uses (`patedit.duetSend`
    /// forks on it). `.swm` has none — the caller checks first.
    pub fn sendKind(self: Dialect) patedit.ColKind {
        return switch (self) {
            .it => .it,
            .sd, .swm => .sd,
            .dust => .syn,
            .dusk => .dusk,
        };
    }
};

/// Which dialect a column speaks — the KIND says what the ins and fx
/// bytes mean, the DOCUMENT says which of the two SW faces it wears.
/// The same split `patsel.landsWhole` already makes.
pub fn dialectOf(kind: patedit.ColKind, doc_sw: bool) Dialect {
    if (doc_sw) return .swm;
    return switch (kind) {
        .it => .it,
        .sd => .sd,
        .syn => .dust,
        .dusk => .dusk,
    };
}

// ------------------------------------------------------ THE PITCH RUNG
//
// Everything below is integer and table-driven on purpose (see header).

/// The note the SW side is measured at. Any mid pitch does: SW's slide
/// step is a constant musical RATIO, so the choice only picks which
/// row of the table the rounding happens on.
const REF_PITCH: u8 = 48; // C-4 in SW's own index

/// `freq16(REF_PITCH)` — the denominator of every SW ratio here.
fn refFreq() u32 {
    return (@as(u32, swtbl.freqHi(REF_PITCH, 1)) << 8) | swtbl.freqLo(REF_PITCH, 1);
}

/// FREQMOD for a speed byte — `swvoice.setFmod` at REF_PITCH, mirrored
/// rather than called so this file stays free of voice state.
fn swFmod(a: u8) u32 {
    if (a == 0) return 0;
    const c: u8 = a & 1;
    const sum: u16 = @as(u16, a >> 1) + REF_PITCH + c;
    var idx: u8 = @truncate(sum);
    if (idx > 203) idx = 203; // the player's own clamp
    if (idx < swtbl.EXPTRESHOLD) return swtbl.exptabH(idx, 1);
    const n = idx - swtbl.EXPTRESHOLD;
    return (@as(u32, swtbl.freqHi(n, 1)) << 8) | swtbl.freqLo(n, 1);
}

/// The numerator of IT's own per-tick step: `linear_slide_up[xx]` is
/// `65536 * ratio`, so this is `65536 * (ratio - 1)`.
fn itNum(xx: u8) u32 {
    return ptbl.linear_slide_up[xx] - 65536;
}

/// IT's slide byte -> the SW speed byte that moves the pitch by the same
/// musical amount per frame. A search over SW's own curve: no formula,
/// no float, and it cannot disagree with the player.
pub fn itRateToSw(xx: u8) u8 {
    if (xx == 0) return 0;
    const want: i64 = @as(i64, itNum(xx)) * @as(i64, refFreq());
    var best: u8 = 1;
    var best_err: i64 = std.math.maxInt(i64);
    var a: u16 = 1;
    while (a <= 255) : (a += 1) {
        const got: i64 = @as(i64, swFmod(@intCast(a))) * 65536;
        const err: i64 = @intCast(@abs(want - got));
        if (err < best_err) {
            best_err = err;
            best = @intCast(a);
        }
    }
    return best;
}

/// ... and back. Same curve, same comparison, other axis.
pub fn swRateToIt(a: u8) u8 {
    if (a == 0) return 0;
    const want: i64 = @as(i64, swFmod(a)) * 65536;
    var best: u8 = 1;
    var best_err: i64 = std.math.maxInt(i64);
    var xx: u16 = 1;
    while (xx <= 255) : (xx += 1) {
        const got: i64 = @as(i64, itNum(@intCast(xx))) * @as(i64, refFreq());
        const err: i64 = @intCast(@abs(want - got));
        if (err < best_err) {
            best_err = err;
            best = @intCast(xx);
        }
    }
    return best;
}

/// IT's byte in DUST's and DUSK's unit. Exact by construction: IT's own
/// table is `2^(i/192)` with `i` in 1/16ths of a semitone, so one IT
/// step IS 6.25 cents. The cap is the byte's, and the caller says so.
pub fn itRateToCents(xx: u8) u8 {
    const c = (@as(u32, xx) * 25 + 2) / 4;
    return @intCast(@min(c, 255));
}

pub fn centsToItRate(cents: u8) u8 {
    return @intCast((@as(u32, cents) * 4 + 12) / 25);
}

/// True when `itRateToCents` had to clip — the report says it out loud
/// rather than letting a runaway slide land as a merely fast one.
pub fn centsClip(xx: u8) bool {
    return (@as(u32, xx) * 25 + 2) / 4 > 255;
}

// ------------------------------------------------------- THE VIBRATO RUNG

/// SW's most common vibrato rate — the mode of the low nibble of `+$05`
/// over SID-Wizard's own 324 example instruments (216 of them). It is
/// the rate a depth converts at when the real one is the INSTRUMENT's
/// (`$6x`/`$8x` set amplitude alone), which is the only place this file
/// has to assume anything.
pub const SW_NOMINAL_RATE: u4 = 4;

/// IT vibrato speed -> SW vibrato rate. The periods are reciprocal:
/// IT runs `64/speed` ticks per cycle, SW runs `2*rate` frames.
/// 0 means "the one already running" in BOTH dialects, and rides across.
pub fn itSpeedToSwRate(speed: u4) u4 {
    if (speed == 0) return 0;
    const r = (32 + @as(u32, speed) / 2) / @as(u32, speed);
    return @intCast(std.math.clamp(r, 1, 15));
}

pub fn swRateToItSpeed(rate: u4) u4 {
    if (rate == 0) return 0;
    const s = (32 + @as(u32, rate) / 2) / @as(u32, rate);
    return @intCast(std.math.clamp(s, 1, 15));
}

/// The peak deviation SW reaches, as `65536 * (ratio - 1)` — FREQMOD is
/// added once per frame for half a period, so the excursion is the
/// step times the rate (`swvoice.doVibra`, the triangle).
fn swPeak(amp: u4, rate: u4) i64 {
    const r: u32 = if (rate == 0) SW_NOMINAL_RATE else rate;
    return @as(i64, swFmod(@as(u8, amp) * 8)) * @as(i64, r) * 65536;
}

/// ... and IT's, in the same currency: its peak delta is `depth*4` units
/// of 1/64 semitone, which is index `depth` in the shared table.
fn itPeak(depth: u4) i64 {
    return @as(i64, itNum(depth)) * @as(i64, refFreq());
}

/// IT's depth nibble -> the SW amplitude nibble that swings as far.
pub fn itDepthToSwAmp(depth: u4, rate: u4) u4 {
    if (depth == 0) return 0;
    const want = itPeak(depth);
    var best: u4 = 1;
    var best_err: i64 = std.math.maxInt(i64);
    var a: u5 = 1;
    while (a <= 15) : (a += 1) {
        const err: i64 = @intCast(@abs(want - swPeak(@intCast(a), rate)));
        if (err < best_err) {
            best_err = err;
            best = @intCast(a);
        }
    }
    return best;
}

pub fn swAmpToItDepth(amp: u4, rate: u4) u4 {
    if (amp == 0) return 0;
    const want = swPeak(amp, rate);
    var best: u4 = 1;
    var best_err: i64 = std.math.maxInt(i64);
    var d: u5 = 1;
    while (d <= 15) : (d += 1) {
        const err: i64 = @intCast(@abs(want - itPeak(@intCast(d))));
        if (err < best_err) {
            best_err = err;
            best = @intCast(d);
        }
    }
    return best;
}

// ------------------------------------------------------------ THE GESTURES

/// What all five dialects can talk about. Every parameter is carried in
/// IT's own spelling — not because IT is special, but because a canon
/// needs ONE unit and IT's is the one with a table behind it.
pub const Gesture = union(enum) {
    /// glide to this row's note; `0` = at the speed already set
    porta: u8,
    slide_up: u8,
    slide_down: u8,
    /// `speed`/`depth` nibbles, `0` = "keep the one running" in both
    /// dialects that have a memory for it
    vibrato: struct { speed: u4, depth: u4 },
    /// the two offsets above the note, in semitones
    arp: struct { x: u4, y: u4 },
    /// end the note at this tick of the row
    note_cut: u8,
    /// hold the note back this many ticks
    note_delay: u8,
    /// this note's own level, 0..64
    volume: u8,
    /// the room's own four (M33) — the one command that means exactly
    /// the same thing in every dialect, and only the byte differs
    send: struct { unit: fxm.Unit, val: u8 },
    /// ticks per row (IT's `Axx` — and SW's tempo is the same axis)
    speed_ticks: u8,
    /// the whole song's level, 0..128
    main_vol: u8,
    /// the filter's cutoff, high byte
    cutoff: u8,

    /// Two gestures are the SAME ROW of the report when they are the
    /// same command, whatever their parameters.
    pub fn same(a: Gesture, b: Gesture) bool {
        return std.meta.activeTag(a) == std.meta.activeTag(b);
    }
};

/// Why a gesture did not cross — the report's right-hand column, and
/// the whole reason this feature can be trusted. Each one is a fact
/// about the destination, not an apology.
pub const Reason = enum {
    /// the destination has no word for it at all
    no_word,
    /// a SID note's length, shape and staccato are the INSTRUMENT's
    instrument_owns,
    /// a mod route does this on the synth side, not a cell
    route_owns,
    /// no per-voice volume ramp exists on a SID
    no_ramp,
    /// the console's CH strip owns it
    mixer_owns,
    /// the command reads a memory the block never set
    no_value,
    /// a sample-only gesture (offset, retrigger)
    pcm_only,
    /// SID-only: waveform, pulse, filter tables, detune
    sid_only,
    /// the orderlist's business, not a cell's
    song_scope,
    /// the IT side owns the tempo of a project
    it_owns_tempo,
    /// SW's note delay is the EXTRA driver's; NORMAL ignores it
    extra_driver,
    /// every byte of a .swm row goes to a C64
    no_room_on_swm,
    /// the chord table is full
    chords_full,
    /// the chord is not a plain three-note arpeggio
    chord_shape,
    /// the clip does not carry the column this would land in
    field_not_cut,
    /// the destination cell has ONE effect column and it is taken
    one_fx_column,

    pub fn text(self: Reason) []const u8 {
        return switch (self) {
            .no_word => "no counterpart",
            .instrument_owns => "the instrument's own",
            .route_owns => "a mod route does this",
            .no_ramp => "no per-voice volume ramp",
            .mixer_owns => "the mixer's CH strip owns it",
            .no_value => "no value set in the block",
            .pcm_only => "a sample-only gesture",
            .sid_only => "SID-only: tables and registers",
            .song_scope => "the orderlist's business",
            .it_owns_tempo => "the IT side owns the tempo",
            .extra_driver => "EXTRA driver only",
            .no_room_on_swm => "a .swm row is four C64 bytes",
            .chords_full => "the chord table is full",
            .chord_shape => "not a three-note chord",
            .field_not_cut => "that column is not in the clip",
            .one_fx_column => "the cell's one effect column was taken",
        };
    }
};

/// A gesture that crossed but left something behind. Same vocabulary,
/// used where a compound command is half-answered.
pub const Partial = enum {
    vol_slide_half,
    tick_lost,
    rate_clipped,

    pub fn text(self: Partial) []const u8 {
        return switch (self) {
            .vol_slide_half => "the volume slide does not cross",
            .tick_lost => "cuts at the row, not the tick",
            .rate_clipped => "clipped at the byte's top",
        };
    }
};

// --------------------------------------------------------------- reading

/// Which field of the SOURCE cell a gesture was read out of. The paste
/// may only move a gesture between COLUMNS inside a cell the clip is
/// already replacing, so main asks the clip whether it holds this one.
pub const Field = enum { note, ins, vol, fx };

pub const Outcome = union(enum) {
    g: Gesture,
    drop: Reason,
};

/// How the report SPELLS a source command — `Jxy`, `SCx`, `08`, `5x`,
/// `6x`. Built at decode time because only the decoder knows which of
/// the five languages it just read.
pub const Label = struct {
    b: [4]u8 = @splat(' '),
    n: u8 = 0,

    pub fn text(self: *const Label) []const u8 {
        return self.b[0..self.n];
    }

    pub fn eql(a: Label, b: Label) bool {
        return a.n == b.n and std.mem.eql(u8, a.b[0..a.n], b.b[0..b.n]);
    }
};

fn lab(s: []const u8) Label {
    var l = Label{};
    l.n = @intCast(@min(s.len, 4));
    @memcpy(l.b[0..l.n], s[0..l.n]);
    return l;
}

/// One thing read out of one cell.
pub const Read = struct {
    field: Field,
    label: Label,
    out: Outcome,
    partial: ?Partial = null,
};

/// Everything one cell had to say. Three at most: an SW phrase row can
/// carry a note-column FX, an ins-column small-FX and an fx-column one
/// at the same time — that is SID-Wizard's *"3 simultaneous
/// pattern-effects in track"*, straight out of its manual.
pub const Reading = struct {
    n: usize = 0,
    r: [3]Read = undefined,

    fn push(self: *Reading, f: Field, l: Label, o: Outcome, p: ?Partial) void {
        if (self.n >= self.r.len) return;
        self.r[self.n] = .{ .field = f, .label = l, .out = o, .partial = p };
        self.n += 1;
    }
};

/// THE EFFECT MEMORY, one per source column. IT's `H00`, `G00`, `E00`
/// and DUST's `E00` all mean *"the value I said last"*, and the player
/// keeps exactly this. Without it the reference tune's 553 `H00` cells
/// would translate to nothing at all; with it they carry the depth the
/// block's own first row set. It starts EMPTY on purpose — a block that
/// begins mid-phrase truly does not know, and the report says so
/// (`no_value`) instead of inventing a number.
pub const Mem = struct {
    porta: u8 = 0,
    up: u8 = 0,
    down: u8 = 0,
    /// the raw `Hxy` byte: speed high, depth low
    vib: u8 = 0,
};

// --------------------------------------------------------------- decode

/// IT's 26 letters, as the report spells them.
fn itLabel(fx: u8, param: u8) Label {
    if (fx == 19) { // S — the family is the sub-command
        var l = Label{ .n = 3 };
        l.b[0] = 'S';
        l.b[1] = "0123456789ABCDEF"[param >> 4];
        l.b[2] = 'x';
        return l;
    }
    var l = Label{ .n = 3 };
    l.b[0] = 'A' + @as(u8, @intCast(fx - 1));
    l.b[1] = 'x';
    l.b[2] = if (fx == 8 or fx == 10 or fx == 11 or fx == 12 or fx == 17 or fx == 21) 'y' else 'x';
    return l;
}

fn hexLabel(prefix: ?u8, v: u8) Label {
    const H = "0123456789ABCDEF";
    var l = Label{};
    if (prefix) |p| {
        l.b[0] = p;
        l.b[1] = H[v >> 4];
        l.b[2] = H[v & 0xF];
        l.n = 3;
    } else {
        l.b[0] = H[v >> 4];
        l.b[1] = H[v & 0xF];
        l.n = 2;
    }
    return l;
}

/// A small-FX family, drawn the way the picker does: `5x`, `8x`.
fn familyLabel(byte: u8) Label {
    const H = "0123456789ABCDEF";
    var l = Label{ .n = 2 };
    l.b[0] = H[byte >> 4];
    l.b[1] = 'x';
    return l;
}

/// Read one cell in its own language. `mem` is this source COLUMN's
/// running memory and is updated here; `chords` is the SOURCE
/// document's chord table, needed only to read `$07`/`$7x` back into an
/// arpeggio.
pub fn decode(d: Dialect, cell: itf.Cell, mem: *Mem, chords: []const u8) Reading {
    var out = Reading{};
    switch (d) {
        .it => decodeIt(&out, cell, mem),
        .sd, .swm => decodeSw(&out, d, cell, chords),
        .dust, .dusk => decodeSyn(&out, d, cell, mem),
    }
    return out;
}

fn decodeIt(out: *Reading, cell: itf.Cell, mem: *Mem) void {
    // the volume column first: a different FIELD, so both can fire
    switch (cell.volcmd) {
        .none => {},
        .vol => out.push(.vol, lab("vNN"), .{ .g = .{ .volume = @min(cell.volparam, 64) } }, null),
        .pan => out.push(.vol, lab("pNN"), .{ .drop = .no_word }, null),
        // `hx` is Hxy's depth at the remembered speed — the same shape
        // the canon already has
        .vibrato => out.push(.vol, lab("hx"), .{ .g = .{ .vibrato = .{
            .speed = 0,
            .depth = @intCast(@min(cell.volparam, 15)),
        } } }, null),
        // e/f store `x*4` into Exx/Fxx's own memory (the picker's own
        // line: "e01 = E04"), so the byte is four times the digit
        .porta_down => {
            const xx: u8 = @min(@as(u16, cell.volparam) * 4, 255);
            mem.down = xx;
            out.push(.vol, lab("ex"), .{ .g = .{ .slide_down = xx } }, null);
        },
        .porta_up => {
            const xx: u8 = @min(@as(u16, cell.volparam) * 4, 255);
            mem.up = xx;
            out.push(.vol, lab("fx"), .{ .g = .{ .slide_up = xx } }, null);
        },
        .tone_porta => out.push(.vol, lab("gx"), .{ .g = .{ .porta = volPortaSpeed(cell.volparam) } }, null),
        .fine_vol_up, .fine_vol_down, .vol_slide_up, .vol_slide_down => out.push(.vol, lab("cx"), .{ .drop = .no_ramp }, null),
    }

    if (cell.fx == 0) return;
    if (patedit.duetSend(.it, cell)) |s| {
        out.push(.fx, lab("a-d"), .{ .g = .{ .send = .{ .unit = s.unit, .val = s.val } } }, null);
        return;
    }
    const p = cell.fxparam;
    const l = itLabel(cell.fx, p);
    switch (cell.fx) {
        1 => out.push(.fx, l, .{ .g = .{ .speed_ticks = p } }, null), // Axx
        2, 3 => out.push(.fx, l, .{ .drop = .song_scope }, null), // Bxx Cxx
        4 => out.push(.fx, l, .{ .drop = .no_ramp }, null), // Dxy
        5, 6 => { // Exx Fxx — the $Ex/$Fx forms are a different gesture
            const fine = p >= 0xE0;
            if (fine) {
                out.push(.fx, l, .{ .drop = .no_word }, null);
            } else {
                const xx = if (p != 0) p else (if (cell.fx == 5) mem.down else mem.up);
                if (p != 0) {
                    if (cell.fx == 5) mem.down = p else mem.up = p;
                }
                if (xx == 0) {
                    out.push(.fx, l, .{ .drop = .no_value }, null);
                } else if (cell.fx == 5) {
                    out.push(.fx, l, .{ .g = .{ .slide_down = xx } }, null);
                } else {
                    out.push(.fx, l, .{ .g = .{ .slide_up = xx } }, null);
                }
            }
        },
        7, 12 => { // Gxx, and Lxy's glide half
            if (p != 0 and cell.fx == 7) mem.porta = p;
            const xx = if (cell.fx == 7 and p != 0) p else mem.porta;
            const part: ?Partial = if (cell.fx == 12) .vol_slide_half else null;
            if (xx == 0) {
                out.push(.fx, l, .{ .drop = .no_value }, part);
            } else {
                out.push(.fx, l, .{ .g = .{ .porta = xx } }, part);
            }
        },
        8, 21, 11 => { // Hxy, Uxy (we play it as H), and Kxy's vibrato half
            if (cell.fx != 11 and p != 0) mem.vib = p;
            const raw = if (cell.fx != 11 and p != 0) p else mem.vib;
            const part: ?Partial = if (cell.fx == 11) .vol_slide_half else null;
            if (raw == 0) {
                // NOT a loss on the SID side: a SID-Wizard instrument
                // carries its own vibrato rate and amplitude, so "the
                // usual vibrato" is what a bare note already does
                out.push(.fx, l, .{ .drop = .instrument_owns }, part);
            } else {
                out.push(.fx, l, .{ .g = .{ .vibrato = .{
                    .speed = @intCast(raw >> 4),
                    .depth = @intCast(raw & 0xF),
                } } }, part);
            }
        },
        9 => out.push(.fx, l, .{ .drop = .no_word }, null), // Ixy tremor
        10 => { // Jxy
            if (p == 0) {
                out.push(.fx, l, .{ .drop = .no_value }, null);
            } else {
                out.push(.fx, l, .{ .g = .{ .arp = .{
                    .x = @intCast(p >> 4),
                    .y = @intCast(p & 0xF),
                } } }, null);
            }
        },
        13 => out.push(.fx, l, .{ .drop = .mixer_owns }, null), // Mxx
        14, 16 => out.push(.fx, l, .{ .drop = .no_ramp }, null), // Nxy Pxy
        15 => out.push(.fx, l, .{ .drop = .pcm_only }, null), // Oxx
        17 => out.push(.fx, l, .{ .drop = .pcm_only }, null), // Qxy retrigger
        18 => out.push(.fx, l, .{ .drop = .no_ramp }, null), // Rxy tremolo
        19 => switch (p >> 4) { // the S family
            0xC => out.push(.fx, l, .{ .g = .{ .note_cut = p & 0xF } }, null),
            0xD => out.push(.fx, l, .{ .g = .{ .note_delay = p & 0xF } }, null),
            else => out.push(.fx, l, .{ .drop = .no_word }, null),
        },
        20 => out.push(.fx, l, .{ .drop = .no_word }, null), // Txx is BPM; Axx is the axis that crosses
        22 => out.push(.fx, l, .{ .g = .{ .main_vol = @min(p, 128) } }, null), // Vxx
        23 => out.push(.fx, l, .{ .drop = .no_ramp }, null), // Wxy
        24, 25 => out.push(.fx, l, .{ .drop = .no_word }, null), // Xxx Yxy
        26 => { // Zxx — the cutoff half of IT's macro pair
            if (p < 0x80) {
                out.push(.fx, l, .{ .g = .{ .cutoff = p *| 2 } }, null);
            } else {
                out.push(.fx, l, .{ .drop = .no_word }, null);
            }
        },
        else => out.push(.fx, l, .{ .drop = .no_word }, null),
    }
}

/// IT's `gx` volume-column porta reads a table of speeds; the picker's
/// own line spells it *"a speed off IT's own table (0 1 4 8 .. FF)"*.
fn volPortaSpeed(x: u8) u8 {
    const TBL = [10]u8{ 0, 1, 4, 8, 16, 32, 64, 96, 128, 255 };
    return TBL[@min(x, 9)];
}

fn decodeSw(out: *Reading, d: Dialect, cell: itf.Cell, chords: []const u8) void {
    // THE NOTE COLUMN's own FX — a phrase row only. An `.sd` column
    // stores an IT note (patedit's SW-in-IT dialect), so $6x/$78 cannot
    // be there at all.
    if (d == .swm) switch (cell.note) {
        0x60...0x6F => out.push(.note, familyLabel(0x60), .{ .g = .{ .vibrato = .{
            .speed = 0, // the instrument's rate — $6x sets amplitude alone
            .depth = swAmpToItDepth(@intCast(cell.note & 0xF), 0),
        } } }, null),
        0x78 => out.push(.note, hexLabel(null, 0x78), .{ .g = .{ .porta = 0 } }, null),
        0x79...0x7D => out.push(.note, hexLabel(null, cell.note), .{ .drop = .sid_only }, null),
        else => {}, // a note, or $7E which the note field itself carries
    };

    // THE INS COLUMN. `$40-$7F` is not an instrument at all but four
    // small-FX families (VII.5), so reading them here is not the
    // instrument travelling — it is an effect that happens to live in
    // that column.
    if (cell.ins >= 0x40 and cell.ins <= 0x7F) smallFx(out, .ins, cell.ins);

    // ... and the fx column.
    if (cell.fx == 0) return;
    if (d == .sd) {
        if (patedit.duetSend(.sd, cell)) |s| {
            out.push(.fx, lab("a-d"), .{ .g = .{ .send = .{ .unit = s.unit, .val = s.val } } }, null);
            return;
        }
    }
    if (cell.fx == patedit.SMALL_FX_ESCAPE and cell.fxparam >= 0x20) {
        smallFx(out, .fx, cell.fxparam);
        return;
    }
    const v = cell.fxparam;
    const l = hexLabel(null, cell.fx);
    switch (cell.fx) {
        0x01 => out.push(.fx, l, .{ .g = .{ .slide_up = swRateToIt(v) } }, null),
        0x02 => out.push(.fx, l, .{ .g = .{ .slide_down = swRateToIt(v) } }, null),
        0x03 => out.push(.fx, l, .{ .g = .{ .porta = swRateToIt(v) } }, null),
        0x07 => chordRead(out, .fx, l, chords, v),
        0x08 => out.push(.fx, l, .{ .g = .{ .vibrato = .{
            .speed = swRateToItSpeed(@intCast(v & 0xF)),
            .depth = swAmpToItDepth(@intCast(v >> 4), @intCast(v & 0xF)),
        } } }, null),
        0x0F => out.push(.fx, l, .{ .g = .{ .cutoff = v } }, null),
        0x10 => out.push(.fx, l, .{ .g = .{ .speed_ticks = v } }, null),
        0x11...0x15 => out.push(.fx, l, .{ .drop = .no_word }, null),
        0x1D, 0x1E => out.push(.fx, l, .{ .drop = .extra_driver }, null),
        else => out.push(.fx, l, .{ .drop = .sid_only }, null),
    }
}

/// One small-FX byte, from whichever column carried it.
fn smallFx(out: *Reading, f: Field, byte: u8) void {
    const l = familyLabel(byte);
    const x: u4 = @intCast(byte & 0xF);
    switch (byte & 0xF0) {
        // "$5x sustain = the note's volume" is SID-Wizard's own naming
        // of this family (fxpick.SMALL_FX, from the manual)
        0x50 => out.push(f, l, .{ .g = .{ .volume = @intCast((@as(u16, x) * 64 + 7) / 15) } }, null),
        0x70 => out.push(f, l, .{ .drop = .chord_shape }, null), // a chord number with no table read
        0x80 => out.push(f, l, .{ .g = .{ .vibrato = .{ .speed = 0, .depth = swAmpToItDepth(x, 0) } } }, null),
        0x90 => out.push(f, l, .{ .g = .{ .vibrato = .{ .speed = swRateToItSpeed(x), .depth = 0 } } }, null),
        0xA0 => out.push(f, l, .{ .g = .{ .main_vol = @as(u8, x) * 8 } }, null),
        else => out.push(f, l, .{ .drop = .sid_only }, null),
    }
}

/// `$07 nn` back into an arpeggio — the only decode that has to READ
/// the source document. A chord is a `Jxy` exactly when it is three
/// entries starting at the played note and looping, which is what this
/// translate writes in the other direction.
fn chordRead(out: *Reading, f: Field, l: Label, chords: []const u8, n: u8) void {
    if (n == 0 or n > chordedit.MAX_CHORD) {
        out.push(f, l, .{ .drop = .chord_shape }, null);
        return;
    }
    const v = chordedit.view(chords, n);
    if (!v.exists or v.entries.len != 3 or v.entries[0] != 0 or
        v.entries[1] > 15 or v.entries[2] > 15)
    {
        out.push(f, l, .{ .drop = .chord_shape }, null);
        return;
    }
    out.push(f, l, .{ .g = .{ .arp = .{
        .x = @intCast(v.entries[1]),
        .y = @intCast(v.entries[2]),
    } } }, null);
}

fn decodeSyn(out: *Reading, d: Dialect, cell: itf.Cell, mem: *Mem) void {
    if (cell.volcmd == .vol)
        out.push(.vol, lab("vNN"), .{ .g = .{ .volume = @min(cell.volparam, dustm.VEL_MAX) } }, null);
    if (cell.fx == 0) return;
    if (patedit.duetSend(d.sendKind(), cell)) |s| {
        out.push(.fx, lab("a-d"), .{ .g = .{ .send = .{ .unit = s.unit, .val = s.val } } }, null);
        return;
    }
    const p = cell.fxparam;
    const l = itLabel(cell.fx, p);
    switch (cell.fx) {
        dustm.FX_E, dustm.FX_F, dustm.FX_G => {
            const slot = switch (cell.fx) {
                dustm.FX_E => &mem.down,
                dustm.FX_F => &mem.up,
                else => &mem.porta,
            };
            if (p != 0) slot.* = centsToItRate(p);
            const xx = slot.*;
            if (xx == 0) {
                out.push(.fx, l, .{ .drop = .no_value }, null);
            } else switch (cell.fx) {
                dustm.FX_E => out.push(.fx, l, .{ .g = .{ .slide_down = xx } }, null),
                dustm.FX_F => out.push(.fx, l, .{ .g = .{ .slide_up = xx } }, null),
                else => out.push(.fx, l, .{ .g = .{ .porta = xx } }, null),
            }
        },
        dustm.FX_S => switch (p >> 4) {
            dustm.S_DELAY => out.push(.fx, l, .{ .g = .{ .note_delay = p & 0xF } }, null),
            else => out.push(.fx, l, .{ .drop = .route_owns }, null),
        },
        dustm.FX_Z => out.push(.fx, l, .{ .drop = .route_owns }, null),
        else => out.push(.fx, l, .{ .drop = .no_word }, null),
    }
}

// --------------------------------------------------------------- encode

pub const FxPair = struct { fx: u8, param: u8 };
pub const VolPair = struct { cmd: itf.VolCmd, param: u8 };

/// Where a gesture lands in the destination cell. A gesture may reach
/// for a DIFFERENT column than the one it came out of — IT keeps note
/// cut in the fx column and SID-Wizard keeps it in the note column —
/// and main only allows that inside a cell the clip is already
/// replacing, so a marked fx column can never start writing notes.
pub const Landing = struct {
    fx: ?FxPair = null,
    vol: ?VolPair = null,
    /// only when the note field has nothing in it after the crossing
    note_if_free: ?u8 = null,
    /// `$07 <the number main allocates for this chord>` — the pure side
    /// asks for a chord, the caller owns the table
    chord: ?[2]u8 = null,
    partial: ?Partial = null,
};

pub const Encoded = union(enum) {
    land: Landing,
    drop: Reason,
};

pub fn encode(d: Dialect, g: Gesture) Encoded {
    return switch (d) {
        .it => encodeIt(g),
        .sd, .swm => encodeSw(d, g),
        .dust, .dusk => encodeSyn(g),
    };
}

fn fxIdx(comptime c: u8) u8 {
    return c - 'A' + 1;
}

fn encodeIt(g: Gesture) Encoded {
    return switch (g) {
        .porta => |xx| .{ .land = .{ .fx = .{ .fx = fxIdx('G'), .param = xx } } },
        .slide_up => |xx| .{ .land = .{ .fx = .{ .fx = fxIdx('F'), .param = xx } } },
        .slide_down => |xx| .{ .land = .{ .fx = .{ .fx = fxIdx('E'), .param = xx } } },
        .vibrato => |v| if (v.speed == 0 and v.depth == 0)
            .{ .drop = .no_value }
        else
            .{ .land = .{ .fx = .{
                .fx = fxIdx('H'),
                .param = (@as(u8, v.speed) << 4) | v.depth,
            } } },
        .arp => |a| .{ .land = .{ .fx = .{
            .fx = fxIdx('J'),
            .param = (@as(u8, a.x) << 4) | a.y,
        } } },
        .note_cut => |tick| .{ .land = .{ .fx = .{
            .fx = fxIdx('S'),
            .param = 0xC0 | @as(u8, @min(tick, 15)),
        } } },
        .note_delay => |tick| .{ .land = .{ .fx = .{
            .fx = fxIdx('S'),
            .param = 0xD0 | @as(u8, @min(tick, 15)),
        } } },
        .volume => |v| .{ .land = .{ .vol = .{ .cmd = .vol, .param = @min(v, 64) } } },
        .send => |s| .{ .land = .{ .fx = .{
            .fx = fxm.sendFxByte(.it, s.unit),
            .param = fxm.sendParam(.it, s.unit, s.val),
        } } },
        .speed_ticks => |v| .{ .land = .{ .fx = .{ .fx = fxIdx('A'), .param = v } } },
        .main_vol => |v| .{ .land = .{ .fx = .{ .fx = fxIdx('V'), .param = @min(v, 128) } } },
        // IT's cutoff is the macro pair's default half, and its byte is
        // seven bits (the picker: "xx < $80 = cutoff (under SF0)")
        .cutoff => |v| .{ .land = .{ .fx = .{ .fx = fxIdx('Z'), .param = v / 2 } } },
    };
}

fn encodeSw(d: Dialect, g: Gesture) Encoded {
    return switch (g) {
        .porta => |xx| if (xx == 0)
            // "the speed already set" is the note column's own $78,
            // whose speed is the instrument's (research § note-FX)
            (if (d == .swm) Encoded{ .land = .{ .note_if_free = 0x78 } } else Encoded{ .drop = .no_value })
        else
            .{ .land = .{ .fx = .{ .fx = 0x03, .param = itRateToSw(xx) } } },
        .slide_up => |xx| .{ .land = .{ .fx = .{ .fx = 0x01, .param = itRateToSw(xx) } } },
        .slide_down => |xx| .{ .land = .{ .fx = .{ .fx = 0x02, .param = itRateToSw(xx) } } },
        .vibrato => |v| blk: {
            const rate = itSpeedToSwRate(v.speed);
            const amp = itDepthToSwAmp(v.depth, rate);
            if (rate == 0 and amp == 0) break :blk Encoded{ .drop = .instrument_owns };
            // the three faces of one command: both nibbles is the big-FX,
            // one nibble each is its small-FX half
            if (rate == 0) break :blk small(0x80 | @as(u8, amp));
            if (amp == 0) break :blk small(0x90 | @as(u8, rate));
            break :blk Encoded{ .land = .{ .fx = .{
                .fx = 0x08,
                .param = (@as(u8, amp) << 4) | rate,
            } } };
        },
        .arp => |a| .{ .land = .{ .chord = .{ a.x, a.y } } },
        // A SID note ends when its gate closes; there is no per-tick cut
        // to place. On a row with nothing in the note column that IS
        // the gate-off, and the tick is what gets lost.
        .note_cut => |tick| .{ .land = .{
            .note_if_free = if (d == .swm) 0x7E else itf.NOTE_OFF,
            .partial = if (tick != 0) .tick_lost else null,
        } },
        .note_delay => .{ .drop = .extra_driver },
        .volume => |v| small(0x50 | @as(u8, @intCast((@as(u16, @min(v, 64)) * 15 + 32) / 64))),
        .send => |s| if (d == .swm)
            Encoded{ .drop = .no_room_on_swm }
        else
            Encoded{ .land = .{ .fx = .{
                .fx = fxm.sendFxByte(.sd, s.unit),
                .param = fxm.sendParam(.sd, s.unit, s.val),
            } } },
        .speed_ticks => |v| .{ .land = .{ .fx = .{ .fx = 0x10, .param = v } } },
        .main_vol => |v| small(0xA0 | @as(u8, @min(v, 128) / 8)),
        .cutoff => |v| .{ .land = .{ .fx = .{ .fx = 0x0F, .param = v } } },
    };
}

/// A small-FX byte, wrapped in the SD dialect's `$17` escape.
fn small(byte: u8) Encoded {
    return .{ .land = .{ .fx = .{ .fx = patedit.SMALL_FX_ESCAPE, .param = byte } } };
}

fn encodeSyn(g: Gesture) Encoded {
    return switch (g) {
        .porta => |xx| synSlide(dustm.FX_G, xx),
        .slide_up => |xx| synSlide(dustm.FX_F, xx),
        .slide_down => |xx| synSlide(dustm.FX_E, xx),
        // the synths put vibrato where it belongs on a synth: an LFO
        // route into pitch, which a cell cannot spell (DESIGN-DUST §5.4)
        .vibrato => .{ .drop = .route_owns },
        .arp => .{ .drop = .no_word },
        .note_cut => .{ .land = .{ .note_if_free = itf.NOTE_OFF } },
        .note_delay => |tick| .{ .land = .{ .fx = .{
            .fx = dustm.FX_S,
            .param = (@as(u8, dustm.S_DELAY) << 4) | @min(tick, 15),
        } } },
        .volume => |v| .{ .land = .{ .vol = .{ .cmd = .vol, .param = @min(v, dustm.VEL_MAX) } } },
        .send => |s| .{ .land = .{ .fx = .{
            .fx = fxm.sendFxByte(.it, s.unit),
            .param = fxm.sendParam(.it, s.unit, s.val),
        } } },
        .speed_ticks => .{ .drop = .it_owns_tempo },
        .main_vol => .{ .drop = .mixer_owns },
        .cutoff => .{ .drop = .route_owns },
    };
}

fn synSlide(fx: u8, xx: u8) Encoded {
    if (xx == 0) return .{ .drop = .no_value };
    return .{ .land = .{
        .fx = .{ .fx = fx, .param = itRateToCents(xx) },
        .partial = if (centsClip(xx)) .rate_clipped else null,
    } };
}

// ---------------------------------------------------------- THE REPORT

/// How many distinct correspondences the popup lists. Past this the
/// counts are still exact — `n_over` says how many rows did not fit,
/// because a silent cap reads as "that was all of them" (GOTCHAS).
pub const ROWS_CAP: usize = 24;

pub const Row = struct {
    label: Label,
    out: Outcome,
    partial: ?Partial = null,
    /// what it BECAME, in the destination's spelling — only meaningful
    /// when `out` is a gesture
    dst: Label = .{},
    n: u32 = 0,
};

/// What one translate did, whole. Built while the paste walks, drawn
/// afterwards, and never re-derived — a snapshot, the save report's own
/// discipline, so it cannot move under the reader.
pub const Report = struct {
    from: Dialect = .it,
    to: Dialect = .it,
    rows: [ROWS_CAP]Row = undefined,
    n: usize = 0,
    n_over: usize = 0,
    translated: u32 = 0,
    dropped: u32 = 0,
    /// chords the arpeggio translate wrote into the destination table
    chords_new: u8 = 0,
    chord_first: u8 = 0,
    chord_last: u8 = 0,
    /// true once anything named a chord — the popup's `$7F` note is
    /// only worth printing when chords are actually in play
    chords_used: bool = false,

    pub fn any(self: *const Report) bool {
        return self.translated != 0 or self.dropped != 0;
    }

    /// One cell's worth of outcome. Rows merge on the SOURCE spelling
    /// and the OUTCOME, so `G0F` and `G02` are one row and a dropped
    /// `Hxy` never merges with a translated one.
    pub fn add(self: *Report, label: Label, out: Outcome, partial: ?Partial, dst: Label) void {
        switch (out) {
            .g => self.translated += 1,
            .drop => self.dropped += 1,
        }
        var i: usize = 0;
        while (i < self.n) : (i += 1) {
            const r = &self.rows[i];
            if (!Label.eql(r.label, label)) continue;
            const same = switch (out) {
                .g => |gg| r.out == .g and Gesture.same(r.out.g, gg),
                .drop => |rr| r.out == .drop and r.out.drop == rr,
            };
            if (!same) continue;
            r.n += 1;
            if (r.partial == null) r.partial = partial;
            return;
        }
        if (self.n >= ROWS_CAP) {
            self.n_over += 1;
            return;
        }
        self.rows[self.n] = .{ .label = label, .out = out, .partial = partial, .dst = dst, .n = 1 };
        self.n += 1;
    }

    pub fn noteChord(self: *Report, n: u8, is_new: bool) void {
        self.chords_used = true;
        if (!is_new) return;
        if (self.chords_new == 0) self.chord_first = n;
        self.chord_last = n;
        self.chords_new += 1;
    }
};

/// How the DESTINATION spells what it just wrote — the report's middle
/// column. Built from the landing, so it cannot claim a byte the paste
/// did not write.
pub fn dstLabel(d: Dialect, land: Landing) Label {
    if (land.chord != null) return lab("07nn");
    if (land.fx) |f| {
        if (d == .it or d == .dust or d == .dusk) {
            if (f.fx >= 1 and f.fx <= 26) {
                var l = Label{ .n = 3 };
                l.b[0] = 'A' + @as(u8, @intCast(f.fx - 1));
                l.b[1] = 'x';
                l.b[2] = 'x';
                if (f.fx == 19) { // the S family names its sub-command
                    l.b[1] = "0123456789ABCDEF"[f.param >> 4];
                    l.b[2] = 'x';
                }
                return l;
            }
            return lab("a-d");
        }
        if (f.fx == patedit.SMALL_FX_ESCAPE and f.param >= 0x20) return familyLabel(f.param);
        if (fxm.sendUnitOf(.sd, f.fx, 0) != null) return lab("a-d");
        return hexLabel(null, f.fx);
    }
    if (land.vol != null) return lab("vNN");
    if (land.note_if_free) |n| {
        if (n == 0x7E) return hexLabel(null, 0x7E);
        if (n == 0x78) return hexLabel(null, 0x78);
        return lab("===");
    }
    return .{};
}

// ----------------------------------------------------------- THE VIEW
//
// The report FORMATS here and only DRAWS in hud, the savereport shape:
// a dump can read every line without a terminal near it.

/// IT's 26, in its own order — what the effect DOES, in the words the
/// picker already uses. DUST and DUSK borrow this table because they
/// borrow IT's own numbering (`dust.FX_G` is `'G'-'A'+1`), and the four
/// letters they actually spell are the four that matter here.
const IT_NAMES = [26][]const u8{
    "speed",     "order jump", "break",     "vol slide", "slide down",
    "slide up",  "porta",      "vibrato",   "tremor",    "arpeggio",
    "vib+volsl", "porta+vol",  "chan vol",  "chan slide", "offset",
    "pan slide", "retrigger",  "tremolo",   "special",   "tempo",
    "fine vib",  "global vol", "gl vol sl", "set pan",   "panbrello",
    "macro",
};

const SYN_NAMES = [26][]const u8{
    "speed",     "order jump", "break",     "vol slide", "slide down",
    "slide up",  "glide",      "vibrato",   "tremor",    "arpeggio",
    "vib+volsl", "porta+vol",  "chan vol",  "chan slide", "offset",
    "pan slide", "retrigger",  "tremolo",   "special",   "tempo",
    "fine vib",  "global vol", "gl vol sl", "set pan",   "panbrello",
    "macro",
};

fn sxxName(sub: u8) []const u8 {
    return switch (sub) {
        0x3 => "vib wave",
        0x4 => "trem wave",
        0x5 => "pan wave",
        0x6 => "tick delay",
        0x7 => "past note",
        0x8 => "set pan",
        0xA => "high offset",
        0xB => "pat loop",
        0xC => "note cut",
        0xD => "note delay",
        0xE => "pat delay",
        0xF => "pick macro",
        else => "special",
    };
}

fn swBigName(fx: u8) []const u8 {
    return switch (fx) {
        0x01 => "slide up",
        0x02 => "slide down",
        0x03 => "porta",
        0x04 => "waveform",
        0x05 => "set AD",
        0x06 => "set SR",
        0x07 => "chord",
        0x08 => "vibrato",
        0x09 => "WF jump",
        0x0A => "PW jump",
        0x0B => "flt jump",
        0x0C => "arp speed",
        0x0D => "detune",
        0x0E => "pulse width",
        0x0F => "cutoff",
        0x10 => "tempo",
        0x11, 0x12 => "tempo prog",
        0x13, 0x14, 0x15 => "track tempo",
        0x16 => "vib type",
        0x1C => "cutoff shift",
        0x1D => "track delay",
        0x1E => "note delay",
        0x1F => "set D417",
        else => "SID reg",
    };
}

fn swSmallName(hi: u8) []const u8 {
    return switch (hi) {
        0x2 => "attack",
        0x3 => "decay",
        0x4 => "waveform",
        0x5 => "sustain",
        0x6 => "release",
        0x7 => "chord",
        0x8 => "vib depth",
        0x9 => "vib rate",
        0xA => "main vol",
        0xB => "flt band",
        0xC => "arp speed",
        0xD => "detune",
        0xE => "ctrl bits",
        0xF => "resonance",
        else => "small FX",
    };
}

fn hexVal(l: Label) u8 {
    var v: u8 = 0;
    for (l.b[0..l.n]) |ch| {
        const d: u8 = switch (ch) {
            '0'...'9' => ch - '0',
            'A'...'F' => ch - 'A' + 10,
            else => continue,
        };
        v = v *% 16 +% d;
    }
    return v;
}

/// What the report calls a source command, from the label the decoder
/// wrote. The label IS the identity — one table lookup per dialect, and
/// no second copy of the vocabulary to drift.
pub fn srcName(d: Dialect, l: Label) []const u8 {
    if (l.n == 0) return "";
    if (Label.eql(l, lab("a-d"))) return "SEND FX";
    switch (d) {
        .it, .dust, .dusk => {
            const tbl = if (d == .it) &IT_NAMES else &SYN_NAMES;
            if (l.b[0] >= 'A' and l.b[0] <= 'Z') {
                if (l.b[0] == 'S' and l.n == 3 and l.b[2] == 'x') return sxxName(hexVal(l));
                return tbl[l.b[0] - 'A'];
            }
            return switch (l.b[0]) {
                'v' => "volume",
                'p' => "pan",
                'h' => "vib depth",
                'e' => "slide down",
                'f' => "slide up",
                'g' => "porta",
                else => "vol slide",
            };
        },
        .sd, .swm => {
            if (l.n == 2 and l.b[1] == 'x') return swSmallName(hexVal(l) >> 4);
            const v = hexVal(l);
            if (v == 0x78) return "portamento";
            if (v >= 0x60 and v <= 0x6F) return "vibrato";
            if (v >= 0x79 and v <= 0x7D) return "sync/ring";
            return swBigName(v);
        },
    }
}

/// One report line. `LABEL  name  count  -> DST` for what crossed,
/// `LABEL  name  count     the reason` for what did not.
pub fn rowText(rep: *const Report, i: usize, buf: []u8) []const u8 {
    const row = rep.rows[i];
    const name = srcName(rep.from, row.label);
    return switch (row.out) {
        .g => std.fmt.bufPrint(buf, "{s:<4} {s:<11}{d:>5}  -> {s:<5}{s}", .{
            row.label.text(),
            name,
            row.n,
            row.dst.text(),
            if (row.partial) |p| p.text() else "",
        }) catch "",
        .drop => |why| std.fmt.bufPrint(buf, "{s:<4} {s:<11}{d:>5}     {s}", .{
            row.label.text(),
            name,
            row.n,
            why.text(),
        }) catch "",
    };
}

/// The line above the list: which way it went, and the two totals.
pub fn headline(rep: *const Report, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s} -> {s}   {d} ACROSS, {d} DROPPED", .{
        rep.from.word(), rep.to.word(), rep.translated, rep.dropped,
    }) catch "";
}

/// ... and the line below it, when the arpeggios built a bank. The
/// `$7F` half is not a footnote: `$07 nn` picks a chord and the
/// INSTRUMENT decides whether to run it, so a tune whose instruments
/// never call it will see the bytes and hear nothing.
pub fn chordLine(rep: *const Report, buf: []u8) ?[]const u8 {
    if (rep.chords_new == 0) return null;
    return std.fmt.bufPrint(buf, "CHORDS {X:0>2}-{X:0>2} WRITTEN - an instrument's arp table must call $7F", .{
        rep.chord_first, rep.chord_last,
    }) catch null;
}

// ------------------------------------------------------------------ tests

test "XII.7: the pitch rung round-trips through both engines' tables" {
    // IT's own unit is exact by construction: 6.25 cents a step
    try t.expectEqual(@as(u8, 100), itRateToCents(16));
    try t.expectEqual(@as(u8, 16), centsToItRate(100));
    try t.expectEqual(@as(u8, 6), itRateToCents(1));

    // the SW curve is monotone in the speed byte, which is what makes
    // the search below well-formed
    var prev: u32 = 0;
    var a: u16 = 1;
    while (a <= 200) : (a += 1) {
        const f = swFmod(@intCast(a));
        try t.expect(f >= prev);
        prev = f;
    }

    // ... and the two directions agree to within a step
    for ([_]u8{ 2, 4, 8, 15, 32, 64, 128 }) |xx| {
        const sw = itRateToSw(xx);
        const back = swRateToIt(sw);
        try t.expect(@abs(@as(i32, back) - @as(i32, xx)) <= 2);
    }
}

test "XII.7: SW's own portamento speed lands where the reference tune's does" {
    // $78's fixed speed is 110 (research § note-FX portamento); the
    // reference tune's most common glide is G0F. They should be neighbours.
    const g0f = itRateToSw(0x0F);
    try t.expect(g0f > 100 and g0f < 125);
}

test "XII.7: the vibrato rate INVERTS, and lands on SW's own mode" {
    // IT speed 8 -> SW rate 4, the mode of SID-Wizard's 324 examples
    try t.expectEqual(@as(u4, 4), itSpeedToSwRate(8));
    try t.expectEqual(@as(u4, 8), swRateToItSpeed(4));
    // faster in IT is a SMALLER rate in SW — the trap this pins
    try t.expect(itSpeedToSwRate(14) < itSpeedToSwRate(4));
    // 0 is "the one already running" on both sides
    try t.expectEqual(@as(u4, 0), itSpeedToSwRate(0));
    try t.expectEqual(@as(u4, 0), swRateToItSpeed(0));
    // and the depth converts near the identity, which is why a 1:1
    // nibble copy LOOKS right and is only wrong on the rate
    const amp = itDepthToSwAmp(4, 3);
    try t.expect(amp >= 3 and amp <= 5);
}

test "XII.7: the reference tune's four effects, IT -> SID" {
    var mem = Mem{};
    // J47 -> a chord [0,4,7]
    {
        const r = decode(.it, .{ .fx = 10, .fxparam = 0x47 }, &mem, &.{});
        try t.expectEqual(@as(usize, 1), r.n);
        const g = r.r[0].out.g;
        try t.expectEqual(@as(u4, 4), g.arp.x);
        try t.expectEqual(@as(u4, 7), g.arp.y);
        const e = encode(.sd, g);
        try t.expectEqual([2]u8{ 4, 7 }, e.land.chord.?);
    }
    // G0F -> $03 with a converted speed
    {
        const r = decode(.it, .{ .fx = 7, .fxparam = 0x0F }, &mem, &.{});
        const e = encode(.sd, r.r[0].out.g);
        try t.expectEqual(@as(u8, 0x03), e.land.fx.?.fx);
        try t.expect(e.land.fx.?.param > 100);
    }
    // SC4 -> a gate-off, and only where the note field is free
    {
        const r = decode(.it, .{ .fx = 19, .fxparam = 0xC4 }, &mem, &.{});
        try t.expectEqual(@as(u8, 4), r.r[0].out.g.note_cut);
        const e = encode(.swm, r.r[0].out.g);
        try t.expectEqual(@as(u8, 0x7E), e.land.note_if_free.?);
        try t.expectEqual(Partial.tick_lost, e.land.partial.?);
        try t.expect(e.land.fx == null); // never the fx column
    }
    // v30 -> the sustain family
    {
        const r = decode(.it, .{ .volcmd = .vol, .volparam = 0x30 }, &mem, &.{});
        const e = encode(.sd, r.r[0].out.g);
        try t.expectEqual(patedit.SMALL_FX_ESCAPE, e.land.fx.?.fx);
        try t.expectEqual(@as(u8, 0x50), e.land.fx.?.param & 0xF0);
    }
}

test "XII.7: HA4 then H00 - the memory is what makes 553 cells cross" {
    var mem = Mem{};
    const r = decode(.it, .{ .fx = 8, .fxparam = 0xA4 }, &mem, &.{});
    const first = r.r[0].out.g.vibrato;
    try t.expectEqual(@as(u4, 0xA), first.speed);
    // ... and the next row says only "the same"
    const r2 = decode(.it, .{ .fx = 8, .fxparam = 0x00 }, &mem, &.{});
    try t.expectEqual(first, r2.r[0].out.g.vibrato);
    // with no memory at all it is not a LOSS: a SID instrument carries
    // its own vibrato, so the honest word is that the instrument owns it
    var fresh = Mem{};
    const r3 = decode(.it, .{ .fx = 8, .fxparam = 0x00 }, &fresh, &.{});
    try t.expectEqual(Reason.instrument_owns, r3.r[0].out.drop);
}

test "XII.7: Kxy crosses its vibrato half and says what it left" {
    var mem = Mem{};
    _ = decode(.it, .{ .fx = 8, .fxparam = 0xA4 }, &mem, &.{});
    const r = decode(.it, .{ .fx = 11, .fxparam = 0x04 }, &mem, &.{});
    try t.expectEqual(@as(u4, 0xA), r.r[0].out.g.vibrato.speed);
    try t.expectEqual(Partial.vol_slide_half, r.r[0].partial.?);
}

test "XII.7: the SW side reads back into IT's own letters" {
    var mem = Mem{};
    // $08 43 -> Hxy, rate inverted on the way
    {
        const r = decode(.sd, .{ .fx = 0x08, .fxparam = 0x43 }, &mem, &.{});
        const v = r.r[0].out.g.vibrato;
        try t.expectEqual(@as(u4, 11), v.speed); // 32/3
        const e = encode(.it, r.r[0].out.g);
        try t.expectEqual(@as(u8, 8), e.land.fx.?.fx); // H
    }
    // the note column's $6x is a depth at the instrument's rate = H0y
    {
        const r = decode(.swm, .{ .note = 0x64 }, &mem, &.{});
        try t.expectEqual(@as(u4, 0), r.r[0].out.g.vibrato.speed);
        const e = encode(.it, r.r[0].out.g);
        try t.expectEqual(@as(u8, 0), e.land.fx.?.param >> 4); // H0y
    }
    // ... and $78 is G00, a glide at the speed already set
    {
        const r = decode(.swm, .{ .note = 0x78 }, &mem, &.{});
        try t.expectEqual(@as(u8, 0), r.r[0].out.g.porta);
        const e = encode(.it, r.r[0].out.g);
        try t.expectEqual(@as(u8, 7), e.land.fx.?.fx); // G
        try t.expectEqual(@as(u8, 0), e.land.fx.?.param);
    }
}

test "XII.7: a chord reads back as an arpeggio only when it IS one" {
    var mem = Mem{};
    // chord 1 = [0,4,7] looping, chord 2 = a four-note run
    const chords = [_]u8{ 0x00, 0x04, 0x07, 0x7F, 0x00, 0x03, 0x07, 0x0A, 0x7F };
    {
        const r = decode(.sd, .{ .fx = 0x07, .fxparam = 1 }, &mem, &chords);
        try t.expectEqual(@as(u4, 4), r.r[0].out.g.arp.x);
        try t.expectEqual(@as(u4, 7), r.r[0].out.g.arp.y);
    }
    {
        const r = decode(.sd, .{ .fx = 0x07, .fxparam = 2 }, &mem, &chords);
        try t.expectEqual(Reason.chord_shape, r.r[0].out.drop);
    }
}

test "XII.7: the synths take the letters they already spell" {
    var mem = Mem{};
    // IT's G10 is 100 cents a tick, which is DUST's own unit
    {
        const r = decode(.it, .{ .fx = 7, .fxparam = 0x10 }, &mem, &.{});
        const e = encode(.dust, r.r[0].out.g);
        try t.expectEqual(dustm.FX_G, e.land.fx.?.fx);
        try t.expectEqual(@as(u8, 100), e.land.fx.?.param);
    }
    // ... and vibrato is a ROUTE over there, which is a fact, not a gap
    {
        var m2 = Mem{};
        const r = decode(.it, .{ .fx = 8, .fxparam = 0xA4 }, &m2, &.{});
        try t.expectEqual(Reason.route_owns, encode(.dusk, r.r[0].out.g).drop);
    }
    // the four sends mean the same thing everywhere - only the byte moves
    {
        var m3 = Mem{};
        const it_cell = itf.Cell{
            .fx = fxm.sendFxByte(.it, .reverb),
            .fxparam = fxm.sendParam(.it, .reverb, 40),
        };
        const r = decode(.it, it_cell, &m3, &.{});
        const e = encode(.sd, r.r[0].out.g);
        try t.expectEqual(fxm.sendFxByte(.sd, .reverb), e.land.fx.?.fx);
        try t.expectEqual(@as(u8, 40), fxm.sendAmount(e.land.fx.?.param));
        // ... but a real .swm row has no spare byte for one
        try t.expectEqual(Reason.no_room_on_swm, encode(.swm, r.r[0].out.g).drop);
    }
}

test "XII.7: the report merges on the command, not the parameter" {
    var rep = Report{};
    rep.add(lab("Gxx"), .{ .g = .{ .porta = 0x0F } }, null, lab("03"));
    rep.add(lab("Gxx"), .{ .g = .{ .porta = 0x02 } }, null, lab("03"));
    rep.add(lab("Gxx"), .{ .drop = .no_value }, null, .{});
    try t.expectEqual(@as(usize, 2), rep.n); // translated and dropped are two rows
    try t.expectEqual(@as(u32, 2), rep.rows[0].n);
    try t.expectEqual(@as(u32, 2), rep.translated);
    try t.expectEqual(@as(u32, 1), rep.dropped);
}
