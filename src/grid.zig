//! THE GRID SPELLING (block XXIII, letter d — s138; the authority is
//! internal_docs/DESIGN-WEB.md § 3.d).
//!
//! ONE place turns a pattern cell into the characters DUET draws.
//! Until this letter the tracker's grid owned the whole spelling —
//! `ui/hud.zig`'s three faces built the pieces inline, out of
//! `it/format.zig`'s three text helpers, `swmod.noteText`, the SD
//! decoder and a handful of `bufPrint`s — so a SECOND reader (the C
//! ABI's `duet_song_format_cell`, the web player's grid view) could
//! only ever have been a second copy of it. The spelling is an ENGINE
//! fact, the way the SD dialect was when XXI.c moved it down to
//! `sid/sdfx.zig`: it is what the file means, not how a terminal
//! paints it. So the characters live here and the COLOURS stay in the
//! app — `spell` hands back the pieces plus the four facts a palette
//! needs (a stop glyph, SW's legato mark, an instrument-column
//! small-FX, one of DUET's own sends), and `ui/hud.zig` draws exactly
//! what it drew before. lib-ab's page dumps are the proof.
//!
//! THREE DIALECTS, and they are the three faces the grid has:
//!
//!   .it   NOTE(3) INS(2) VOL(3) FX(1)PARAM(2)   — an IT channel, and
//!         a DUST or DUSK column too (those wear the IT face; only
//!         their effect PICKER differs)
//!   .sd   NOTE(3) INS(2) FX(2)PARAM(2)          — a SID channel of a
//!         hybrid: the SW-in-IT dialect, decoded through sdfx.zig
//!   .sw   NOTE(3) INS(2) FX(2)PARAM(2)          — a SID-Wizard
//!         module's own track
//!
//! An empty piece is an empty slice; the grid draws its width in dots
//! (`format` does the same, with the tracker's own `·`).
//!
//! No allocation, no state: `spell` writes into the caller's scratch
//! and returns slices into it. Reading a cell is a pure read of the
//! document — no lock, no atomic, nothing on the render road.

const std = @import("std");
const itf = @import("it/format.zig");
const swmod = @import("sid/swmod.zig");
const swhy = @import("sid/swhybrid.zig");
const sdfx = @import("sid/sdfx.zig");
const fxm = @import("audio/fx.zig");

/// Which spelling a column wears. The numbers are the C ABI's
/// (`duet_cell.dialect`) and the event ring's own DIALECT words.
pub const Dialect = enum(u8) { it = 0, sd = 1, sw = 2 };

/// One cell of a pattern, dialect-neutral: the bytes as the cell's own
/// dialect stores them, never converted. `duet_cell` in include/duet.h
/// is this struct's twin and capi.zig pins the two together.
pub const Cell = extern struct {
    dialect: u8 = @intFromEnum(Dialect.it),
    /// IT/SD: 0 empty · 1..120 note · 253/254/255 fade/cut/off.
    /// SW: 0 empty · 1..$5F note · $60+ the note-FX mnemonics.
    note: u8 = 0,
    /// IT: the instrument. SD/SW: $01-$3E pool select, $3F legato,
    /// $40+ an instrument-column small-FX.
    ins: u8 = 0,
    /// IT only: the volume column's command (`itf.VolCmd`), 0 = none.
    volcmd: u8 = 0,
    /// IT only: that command's parameter.
    vol: u8 = 0,
    /// IT: the effect letter's byte (1 = A). SD: the stored byte, the
    /// $17 escape included — `spell` decodes it. SW: 0 none, <$20 a
    /// big-FX, else a small-FX.
    effect: u8 = 0,
    param: u8 = 0,
    pad: u8 = 0,

    pub fn dial(self: Cell) Dialect {
        return switch (self.dialect) {
            1 => .sd,
            2 => .sw,
            else => .it,
        };
    }

    /// An IT pattern cell, in the dialect the channel wears.
    pub fn fromIt(c: itf.Cell, d: Dialect) Cell {
        return .{
            .dialect = @intFromEnum(d),
            .note = c.note,
            .ins = c.ins,
            .volcmd = @intFromEnum(c.volcmd),
            .vol = c.volparam,
            .effect = c.fx,
            .param = c.fxparam,
        };
    }

    /// A SID-Wizard pattern row (one track's phrase is one column).
    pub fn fromSw(r: swmod.Row) Cell {
        return .{
            .dialect = @intFromEnum(Dialect.sw),
            .note = r.note,
            .ins = r.ins,
            .effect = r.fx,
            .param = r.val,
        };
    }

    pub fn isEmpty(self: Cell) bool {
        return self.note == 0 and self.ins == 0 and self.volcmd == 0 and
            self.effect == 0 and self.param == 0;
    }
};

/// Where a cell's characters live while its caller holds `Pieces`.
/// 3 + 2 + 3 + 2 + 2 = the widest cell there is.
pub const Scratch = struct { b: [12]u8 = undefined };

/// One cell, spelled. Every field is a slice into the caller's
/// `Scratch` (or a static string), EMPTY when the cell has nothing
/// there — the grid draws that piece's width in dots.
pub const Pieces = struct {
    note: []const u8 = "",
    ins: []const u8 = "",
    /// IT only; always empty on an SD or SW cell.
    vol: []const u8 = "",
    /// The effect: 1 char on the IT face (the letter), 2 on the other
    /// two (the hex byte, or a send's letter and a space).
    fx: []const u8 = "",
    param: []const u8 = "",

    /// The note is a STOP glyph — `===` off, `^^^` cut, `~~~` fade,
    /// SW's own `===` gate-off. The grid draws those dim.
    note_stop: bool = false,
    /// The instrument piece is SW's legato mark (`L=`, byte $3F).
    ins_legato: bool = false,
    /// ... or an instrument-column small-FX ($40+), which is an
    /// EFFECT wearing the instrument's place.
    ins_smallfx: bool = false,
    /// The effect is one of DUET's own four sends — not the dialect's
    /// vocabulary at all, and coloured as its own thing.
    fx_duet: bool = false,
};

const HEX = "0123456789ABCDEF";

fn hex2(out: *[2]u8, v: u8) []const u8 {
    out[0] = HEX[v >> 4];
    out[1] = HEX[v & 15];
    return out;
}

/// THE ONE SPELLING. `s` holds the characters; the returned slices
/// point into it and live exactly as long as it does.
pub fn spell(cell: Cell, s: *Scratch) Pieces {
    const nb: *[3]u8 = s.b[0..3];
    const ib: *[2]u8 = s.b[3..5];
    const vb: *[3]u8 = s.b[5..8];
    const fb: *[2]u8 = s.b[8..10];
    const pb: *[2]u8 = s.b[10..12];
    return switch (cell.dial()) {
        .it => spellIt(cell, nb, ib, vb, fb, pb),
        .sd => spellSd(cell, nb, ib, fb, pb),
        .sw => spellSw(cell, nb, ib, fb, pb),
    };
}

fn spellIt(cell: Cell, nb: *[3]u8, ib: *[2]u8, vb: *[3]u8, fb: *[2]u8, pb: *[2]u8) Pieces {
    var p = Pieces{};
    if (cell.note != 0) {
        p.note = itf.noteText(cell.note, nb);
        p.note_stop = switch (cell.note) {
            itf.NOTE_OFF, itf.NOTE_CUT, itf.NOTE_FADE => true,
            else => false,
        };
    }
    // VII.2: hex, like the SD/SW columns beside it and like the rack
    // that names the slot. No clamp — two hex digits hold any byte a
    // file can carry, so a corrupt one shows itself.
    if (cell.ins != 0) p.ins = hex2(ib, cell.ins);
    const vc: itf.VolCmd = @enumFromInt(cell.volcmd);
    if (vc != .none) {
        p.vol = itf.volText(vc, cell.vol, vb);
        if (vc == .vol) vb[0] = ' '; // 'v' is the default — digits only
    }
    if (cell.effect != 0) {
        // fxText draws the letter and the two-digit parameter into one
        // three-char run; the grid's fx and param are separate FIELDS,
        // so they are handed over separately.
        var tmp: [3]u8 = undefined;
        const run = itf.fxText(cell.effect, cell.param, &tmp);
        fb[0] = run[0];
        pb[0] = run[1];
        pb[1] = run[2];
        p.fx = fb[0..1];
        p.param = pb[0..2];
        // M33: one of DUET's own four sends is not an IT effect at all
        p.fx_duet = itf.duetSendIndex(cell.effect, cell.param) != null;
    }
    return p;
}

/// The SID-Wizard face over an IT cell (m64: "display it like an
/// imported SWM"). SW note names ride the same `sw = it - 12` mapping
/// the audio path uses; the IT stop glyphs stay as they are.
fn spellSd(cell: Cell, nb: *[3]u8, ib: *[2]u8, fb: *[2]u8, pb: *[2]u8) Pieces {
    var p = Pieces{};
    switch (cell.note) {
        0 => {},
        1...120 => p.note = swmod.noteText(swhy.mapNote(cell.note), nb),
        else => {
            p.note = itf.noteText(cell.note, nb);
            p.note_stop = switch (cell.note) {
                itf.NOTE_OFF, itf.NOTE_CUT, itf.NOTE_FADE => true,
                else => false,
            };
        },
    }
    insPiece(&p, cell.ins, ib);
    switch (sdfx.decodeSdFx(.{ .fx = cell.effect, .fxparam = cell.param })) {
        .none => {},
        .big => |b| {
            p.fx = hex2(fb, b.fx);
            p.param = hex2(pb, b.val);
        },
        .small => |sm| p.fx = hex2(fb, sm),
        // M33: the same letter the IT columns show — this cell drives
        // the mixer, and a hex byte here would read as a SW command it
        // is not.
        .duet => |d| {
            fb[0] = fxm.sendLetterOf(d.unit);
            fb[1] = ' ';
            p.fx = fb;
            p.param = hex2(pb, d.val);
            p.fx_duet = true;
        },
    }
    return p;
}

/// A SID-Wizard module's own track: NOTE(3) INS(2) FX(4) — the fx run
/// is the big-FX byte and its parameter, or a small-FX byte alone.
fn spellSw(cell: Cell, nb: *[3]u8, ib: *[2]u8, fb: *[2]u8, pb: *[2]u8) Pieces {
    var p = Pieces{};
    if (cell.note != 0) {
        p.note = swmod.noteText(cell.note, nb);
        p.note_stop = std.mem.eql(u8, p.note, "===");
    }
    insPiece(&p, cell.ins, ib);
    if (cell.effect != 0) {
        p.fx = hex2(fb, cell.effect);
        if (cell.effect < 0x20) p.param = hex2(pb, cell.param);
    }
    return p;
}

/// The instrument piece the two SW faces share: $3F is the legato
/// mark, $40+ an instrument-column small-FX, the rest a pool slot.
fn insPiece(p: *Pieces, ins: u8, ib: *[2]u8) void {
    if (ins == 0) return;
    if (ins == 0x3F) {
        p.ins = "L=";
        p.ins_legato = true;
        return;
    }
    p.ins = hex2(ib, ins);
    p.ins_smallfx = ins >= 0x40;
}

// ------------------------------------------------------- the one line

/// The tracker's own empty-piece glyph (`ui/hud.zig`'s `drawPiece`).
pub const DOT = "·";

/// How wide each piece is, in CHARACTERS, and where it starts in the
/// line `format` writes — fixed per dialect, so a host that wants the
/// fields back out of the text slices it by these numbers.
pub const Layout = struct {
    note: usize,
    ins: usize,
    vol: usize,
    fx: usize,
    param: usize,
    /// The whole line's width in characters (single spaces between the
    /// note, the instrument and the rest).
    width: usize,
};

pub fn layoutOf(d: Dialect) Layout {
    return switch (d) {
        .it => .{ .note = 3, .ins = 2, .vol = 3, .fx = 1, .param = 2, .width = 14 },
        .sd, .sw => .{ .note = 3, .ins = 2, .vol = 0, .fx = 2, .param = 2, .width = 11 },
    };
}

/// The longest a formatted cell can be in BYTES: every piece a dot
/// (two bytes each) plus the spaces, plus a NUL for a C host.
pub const FORMAT_MAX: usize = 11 * 3 + 3 + 1;

/// ONE CELL AS THE GRID DRAWS IT — the pieces in their places, single
/// spaces between the three groups, `·` where a piece is empty.
/// Returns the slice written; `error.NoSpace` if `out` is too small
/// (`FORMAT_MAX` always fits).
///
/// The one place it is not simply dots: an SW cell whose effect is a
/// SMALL-FX has no parameter field at all, and the tracker leaves
/// those two columns blank rather than dotting them — a small-FX is
/// one byte, not a byte with an empty operand.
pub fn format(cell: Cell, out: []u8) ![]const u8 {
    var s: Scratch = .{};
    const p = spell(cell, &s);
    const d = cell.dial();
    const lay = layoutOf(d);
    var w: usize = 0;
    try piece(out, &w, p.note, lay.note, false);
    try one(out, &w, ' ');
    try piece(out, &w, p.ins, lay.ins, false);
    try one(out, &w, ' ');
    if (d == .it) {
        try piece(out, &w, p.vol, lay.vol, false);
        try one(out, &w, ' ');
    }
    try piece(out, &w, p.fx, lay.fx, false);
    try piece(out, &w, p.param, lay.param, d == .sw and p.fx.len > 0);
    return out[0..w];
}

fn one(out: []u8, w: *usize, ch: u8) !void {
    if (w.* + 1 > out.len) return error.NoSpace;
    out[w.*] = ch;
    w.* += 1;
}

fn piece(out: []u8, w: *usize, s: []const u8, width: usize, blank: bool) !void {
    if (s.len > 0) {
        if (w.* + s.len > out.len) return error.NoSpace;
        @memcpy(out[w.*..][0..s.len], s);
        w.* += s.len;
        return;
    }
    var i: usize = 0;
    while (i < width) : (i += 1) {
        if (blank) {
            try one(out, w, ' ');
        } else {
            if (w.* + DOT.len > out.len) return error.NoSpace;
            @memcpy(out[w.*..][0..DOT.len], DOT);
            w.* += DOT.len;
        }
    }
}

// ---------------------------------------------------------------- tests

const t = std.testing;

fn fmt(cell: Cell) ![]const u8 {
    const buf = struct {
        var b: [FORMAT_MAX]u8 = undefined;
    };
    return format(cell, &buf.b);
}

test "grid: the IT face — note, hex instrument, the volume column, letter + parameter" {
    var s: Scratch = .{};
    const p = spell(.{ .note = 61, .ins = 0x0A, .volcmd = @intFromEnum(itf.VolCmd.vol), .vol = 64, .effect = 1, .param = 0x08 }, &s);
    try t.expectEqualStrings("C-5", p.note);
    try t.expectEqualStrings("0A", p.ins);
    try t.expectEqualStrings(" 64", p.vol); // 'v' is the default — digits only
    try t.expectEqualStrings("A", p.fx);
    try t.expectEqualStrings("08", p.param);
    try t.expect(!p.note_stop and !p.fx_duet);
    try t.expectEqualStrings("C-5 0A  64 A08", try fmt(.{
        .note = 61,
        .ins = 0x0A,
        .volcmd = @intFromEnum(itf.VolCmd.vol),
        .vol = 64,
        .effect = 1,
        .param = 0x08,
    }));
    // a pan command keeps its letter
    const pan = spell(.{ .volcmd = @intFromEnum(itf.VolCmd.pan), .vol = 32 }, &s);
    try t.expectEqualStrings("p32", pan.vol);
    // an empty cell is dots, all the way across
    try t.expectEqualStrings("··· ·· ··· ···", try fmt(.{}));
    // the three stop glyphs say so
    for ([_]u8{ itf.NOTE_OFF, itf.NOTE_CUT, itf.NOTE_FADE }) |n| {
        try t.expect(spell(.{ .note = n }, &s).note_stop);
    }
}

test "grid: the IT face marks one of DUET's own sends, and draws its letter" {
    var s: Scratch = .{};
    const byte = fxm.IT_SEND_FX[@intFromEnum(fxm.Unit.reverb)];
    const par = fxm.sendParam(.it, .reverb, 40);
    const p = spell(.{ .note = 61, .effect = byte, .param = par }, &s);
    try t.expect(p.fx_duet);
    try t.expectEqualStrings("b", p.fx); // the send's own letter, not an IT effect
    try t.expectEqualStrings("28", p.param); // 40 decimal, as typed
}

test "grid: the SD face — SW note names, the legato mark, the small-FX escape, a send" {
    var s: Scratch = .{};
    const sd = @intFromEnum(Dialect.sd);
    // an IT note through the sw = it - 12 mapping the audio path uses
    var p = spell(.{ .dialect = sd, .note = 61, .ins = 0x02, .effect = 3, .param = 0x48 }, &s);
    try t.expectEqualStrings(swmod.noteText(swhy.mapNote(61), s.b[0..3]), p.note);
    try t.expectEqualStrings("02", p.ins);
    try t.expectEqualStrings("03", p.fx);
    try t.expectEqualStrings("48", p.param);
    // $3F is legato, $40+ an instrument-column small-FX
    p = spell(.{ .dialect = sd, .ins = 0x3F }, &s);
    try t.expectEqualStrings("L=", p.ins);
    try t.expect(p.ins_legato);
    p = spell(.{ .dialect = sd, .ins = 0x9F }, &s);
    try t.expect(p.ins_smallfx);
    // the $17 escape is invisible: the fx column shows the small-FX byte
    p = spell(.{ .dialect = sd, .effect = sdfx.SMALL_FX_ESCAPE, .param = 0x9F }, &s);
    try t.expectEqualStrings("9F", p.fx);
    try t.expectEqualStrings("", p.param);
    // ... and a send forks off to its letter
    p = spell(.{ .dialect = sd, .effect = fxm.SD_SEND_FX[0], .param = 0x40 }, &s);
    try t.expect(p.fx_duet);
    try t.expectEqualStrings("a ", p.fx);
    try t.expectEqualStrings("··· ·· ····", try fmt(.{ .dialect = sd }));
}

test "grid: the SW face — the note-FX mnemonics, and a small-FX has no parameter" {
    var s: Scratch = .{};
    const sw = @intFromEnum(Dialect.sw);
    var p = spell(.{ .dialect = sw, .note = 0x31, .ins = 0x02, .effect = 0x03, .param = 0x40 }, &s);
    try t.expectEqualStrings("C-5", p.note);
    try t.expectEqualStrings("03", p.fx);
    try t.expectEqualStrings("40", p.param);
    p = spell(.{ .dialect = sw, .note = 0x6A }, &s);
    try t.expectEqualStrings("vbA", p.note); // the vibrato amplitude, not a flat vib
    p = spell(.{ .dialect = sw, .note = 0x7E }, &s);
    try t.expect(p.note_stop);
    // a small-FX is one byte: the parameter columns stay BLANK, the way
    // the tracker's own grid leaves them
    try t.expectEqualStrings("··· ·· 9F  ", try fmt(.{ .dialect = sw, .effect = 0x9F }));
    try t.expectEqualStrings("··· ·· ····", try fmt(.{ .dialect = sw }));
}

test "grid: every dialect's line is exactly its layout's width" {
    var buf: [FORMAT_MAX]u8 = undefined;
    for ([_]Dialect{ .it, .sd, .sw }) |d| {
        const lay = layoutOf(d);
        const line = try format(.{ .dialect = @intFromEnum(d), .note = 61, .ins = 1, .effect = 1, .param = 1 }, &buf);
        try t.expectEqual(lay.width, try std.unicode.utf8CountCodepoints(line));
        const empty = try format(.{ .dialect = @intFromEnum(d) }, &buf);
        try t.expectEqual(lay.width, try std.unicode.utf8CountCodepoints(empty));
        try t.expect(empty.len <= FORMAT_MAX);
    }
}
