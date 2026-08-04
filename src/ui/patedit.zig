//! Pattern editor core — field walker + per-field key router, a pure
//! movy-free reducer in the form-kit mold: state lives with the caller
//! (hud.State embeds an Editor), effects come back as values, and the
//! unit tests run from the player test root.
//!
//! THE MODEL (m64's session-11 ratification):
//! - EDIT-first: the pattern page boots editing; SPACE toggles JAM.
//! - Focus-follows-cursor: the field under the cursor captures exactly
//!   its own input alphabet — the note field takes the piano rows (plus
//!   '`' off, '1' cut, '.' clear — IT's keys, schism-verified), digit
//!   fields take their digits ('f' TYPES on a hex field), the IT fx
//!   column takes effect letters A-Z. Everything else returns .pass and
//!   falls through to the global hotkeys.
//! - The cursor walks FIELDS, not channel entries: IT columns
//!   NOTE > INS > VOL > FX > PARAM, SID (M7 hybrid) columns
//!   NOTE > INS > FX > VAL. Left/Right cross channel boundaries.
//! - Digit fields are SHIFT-ENTRY (the IT way): each keystroke shifts
//!   the value left and inserts low — no pending state, no commit step.
//!
//! THE SW-IN-IT DIALECT (SD columns store SID-Wizard bytes in IT cells):
//!   note     IT encoding (1..120, 255 off / 254 cut / 253 fade) — the
//!            hybrid maps at the boundary (sw = it - 12), so transpose,
//!            dumps and the M7 corpus stay uniform.
//!   ins      SW ins byte VERBATIM: $01-$3E pool index, $3F legato,
//!            $40-$7F ins-column small-FX (wf/sustain/release/chord).
//!   vol      unused on SD (m64: no volume on SID voices).
//!   fx+param SW big-FX $01-$1F + value VERBATIM — the IT format's
//!            fx & 0x1f window fits the big-FX space exactly.
//!   fx=$17   THE SMALL-FX ESCAPE: carries an fx-column small-FX byte
//!            ($20-$FF) in fxparam. $17-$1B are dead aliases of $1C in
//!            the real SW player, so real vocabulary is never shadowed;
//!            display and playback decode through decodeSdFx — the
//!            escape is invisible everywhere but the stored bytes.

const std = @import("std");
const itf = @import("../it/format.zig");

// --------------------------------------------------------------- fields

/// Column kinds: plain IT channels vs SID-bound (M7 hybrid) channels.
pub const ColKind = enum { it, sd };

pub const Field = enum { note, ins, vol, fx, param };

const IT_FIELDS = [_]Field{ .note, .ins, .vol, .fx, .param };
const SD_FIELDS = [_]Field{ .note, .ins, .fx, .param }; // param = big-FX val

pub fn fields(kind: ColKind) []const Field {
    return switch (kind) {
        .it => &IT_FIELDS,
        .sd => &SD_FIELDS,
    };
}

pub fn kindOf(chan: usize, sd_mask: u64) ColKind {
    if (chan < 64 and (sd_mask >> @intCast(chan)) & 1 != 0) return .sd;
    return .it;
}

/// The field cursor: channel + index into that channel kind's list.
pub const FieldPos = struct { chan: usize, idx: usize };

/// Step Left/Right through fields, crossing channel boundaries; clamps
/// at the grid's edges. Vertical moves keep idx (clamped by clampIdx
/// when the kind shrinks — same-kind grids never need it).
pub fn stepField(pos: FieldPos, dir: i2, n_chans: usize, sd_mask: u64) FieldPos {
    const nf = fields(kindOf(pos.chan, sd_mask)).len;
    const idx = @min(pos.idx, nf - 1);
    if (dir > 0) {
        if (idx + 1 < nf) return .{ .chan = pos.chan, .idx = idx + 1 };
        if (pos.chan + 1 < n_chans) return .{ .chan = pos.chan + 1, .idx = 0 };
        return .{ .chan = pos.chan, .idx = idx };
    } else {
        if (idx > 0) return .{ .chan = pos.chan, .idx = idx - 1 };
        if (pos.chan > 0) {
            const pk = kindOf(pos.chan - 1, sd_mask);
            return .{ .chan = pos.chan - 1, .idx = fields(pk).len - 1 };
        }
        return .{ .chan = pos.chan, .idx = 0 };
    }
}

/// Clamp a field index into the channel kind's list (after channel
/// scroll jumps or grid changes).
pub fn clampIdx(idx: usize, kind: ColKind) usize {
    return @min(idx, fields(kind).len - 1);
}

pub fn fieldAt(kind: ColKind, idx: usize) Field {
    const fs = fields(kind);
    return fs[@min(idx, fs.len - 1)];
}

// ------------------------------------------------------ SW-in-IT dialect

/// fx=$17 carries an fx-column small-FX byte in fxparam (see header).
pub const SMALL_FX_ESCAPE: u8 = 0x17;

pub const SdFx = union(enum) {
    none,
    big: struct { fx: u8, val: u8 }, // $01-$1F + parameter
    small: u8, // $20-$FF
};

pub fn decodeSdFx(cell: itf.Cell) SdFx {
    if (cell.fx == 0) return .none;
    if (cell.fx == SMALL_FX_ESCAPE and cell.fxparam >= 0x20)
        return .{ .small = cell.fxparam };
    return .{ .big = .{ .fx = cell.fx, .val = cell.fxparam } };
}

/// The byte the SD FX field displays and shift-types through: the
/// big-FX number, or the small-FX byte itself.
pub fn sdFxByte(cell: itf.Cell) u8 {
    return switch (decodeSdFx(cell)) {
        .none => 0,
        .big => |b| b.fx,
        .small => |s| s,
    };
}

// ---------------------------------------------------------------- piano

/// Tracker-piano mapping: two QWERTY rows -> semitones above the base
/// octave (z-row = base, q-row = base+1, i/9/o/0/p spill into +2).
/// Identical to schism's kbd_get_note key set.
pub fn pianoSemitone(ch: u8) ?u8 {
    return switch (ch) {
        'z' => 0, 's' => 1, 'x' => 2, 'd' => 3, 'c' => 4, 'v' => 5,
        'g' => 6, 'b' => 7, 'h' => 8, 'n' => 9, 'j' => 10, 'm' => 11,
        'q' => 12, '2' => 13, 'w' => 14, '3' => 15, 'e' => 16, 'r' => 17,
        '5' => 18, 't' => 19, '6' => 20, 'y' => 21, '7' => 22, 'u' => 23,
        'i' => 24, '9' => 25, 'o' => 26, '0' => 27, 'p' => 28,
        else => null,
    };
}

/// IT internal note for a piano key at the given base octave
/// (octave 3, 'z' -> 49 = C-4; same pitch the jam paths play).
pub fn pianoNote(octave: u8, semi: u8) u8 {
    const n: u16 = @as(u16, octave) * 12 + semi + 13;
    return @intCast(@min(n, 120));
}

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

// -------------------------------------------------------------- reducer

/// Editor state the caller owns.
pub const Editor = struct {
    last_note: u8 = 49, // C-4 — the LSDJ insert on empty transpose
    step: u8 = 1, // rows the cursor advances after note entry
};

/// A key the field consumed: the new cell value plus what to do next.
/// The caller stores the cell (note byte LAST — the audio thread reads
/// pattern memory live; a note landing after its ins/fx means a torn
/// read can only see the OLD note with new support bytes, never a new
/// note without them), moves the cursor, and routes the preview.
pub const Write = struct {
    cell: itf.Cell,
    advance: u8 = 0, // rows down after storing
    preview: ?u8 = null, // IT note to audition via the jam paths
};

pub const Action = union(enum) {
    pass, // not this field's alphabet — fall through to hotkeys
    write: Write,
};

/// One printable key on the field under the cursor. `stamp` is the
/// instrument number the caller's per-kind LAST memory would write
/// here (0 = none): pool index on SD columns, sample/instrument number
/// on IT columns.
pub fn key(
    ed: *Editor,
    kind: ColKind,
    field: Field,
    cell: itf.Cell,
    ch: u8,
    octave: u8,
    stamp: u8,
) Action {
    var c = cell;
    switch (field) {
        .note => {
            if (ch == '.') {
                c.note = 0;
                return .{ .write = .{ .cell = c, .advance = ed.step } };
            }
            if (ch == '`') {
                c.note = itf.NOTE_OFF;
                return .{ .write = .{ .cell = c, .advance = ed.step } };
            }
            if (ch == '1') {
                c.note = itf.NOTE_CUT;
                return .{ .write = .{ .cell = c, .advance = ed.step } };
            }
            if (pianoSemitone(std.ascii.toLower(ch))) |semi| {
                const n = pianoNote(octave, semi);
                c.note = n;
                if (stamp != 0) c.ins = stamp;
                ed.last_note = n;
                return .{ .write = .{ .cell = c, .advance = ed.step, .preview = n } };
            }
            return .pass;
        },
        .ins => switch (kind) {
            .it => {
                if (ch == '.') {
                    c.ins = 0;
                    return .{ .write = .{ .cell = c } };
                }
                if (ch >= '0' and ch <= '9') {
                    c.ins = (c.ins *% 10 +% (ch - '0')) % 100;
                    return .{ .write = .{ .cell = c } };
                }
                return .pass;
            },
            .sd => {
                if (ch == '.') {
                    c.ins = 0;
                    return .{ .write = .{ .cell = c } };
                }
                if (hexNibble(ch)) |nib| {
                    // SW ins byte: $01-$3E ins / $3F legato / $40-$7F
                    // small-FX; bit7 is the file's continuation flag
                    c.ins = (c.ins << 4 | nib) & 0x7F;
                    return .{ .write = .{ .cell = c } };
                }
                return .pass;
            },
        },
        .vol => {
            // IT only (the SD walker never lands here): plain volume v0
            if (ch == '.') {
                c.volcmd = .none;
                c.volparam = 0;
                return .{ .write = .{ .cell = c } };
            }
            if (ch >= '0' and ch <= '9') {
                const d = ch - '0';
                const cur: u16 = if (c.volcmd == .vol) c.volparam else 0;
                const v = cur * 10 + d;
                c.volcmd = .vol;
                c.volparam = if (v > 64) d else @intCast(v);
                return .{ .write = .{ .cell = c } };
            }
            return .pass;
        },
        .fx => switch (kind) {
            .it => {
                if (ch == '.') {
                    c.fx = 0;
                    c.fxparam = 0; // canonical: no param without a command
                    return .{ .write = .{ .cell = c } };
                }
                if (std.ascii.isAlphabetic(ch)) {
                    c.fx = std.ascii.toUpper(ch) - 'A' + 1;
                    return .{ .write = .{ .cell = c } };
                }
                return .pass;
            },
            .sd => {
                if (ch == '.') {
                    c.fx = 0;
                    c.fxparam = 0;
                    return .{ .write = .{ .cell = c } };
                }
                if (hexNibble(ch)) |nib| {
                    const was_small = decodeSdFx(c) == .small;
                    const nb = sdFxByte(c) << 4 | nib;
                    if (nb == 0) {
                        c.fx = 0;
                        c.fxparam = 0;
                    } else if (nb < 0x20) {
                        c.fx = nb; // big-FX: fxparam is its value
                        if (was_small) c.fxparam = 0;
                    } else {
                        c.fx = SMALL_FX_ESCAPE;
                        c.fxparam = nb;
                    }
                    return .{ .write = .{ .cell = c } };
                }
                return .pass;
            },
        },
        .param => {
            // SD: the big-FX value; under a small-FX the byte IS the
            // small-FX (stored in fxparam) — consume quietly, never
            // corrupt it, never leak hex to the hotkeys
            if (kind == .sd and decodeSdFx(c) == .small) {
                if (ch == '.' or hexNibble(ch) != null)
                    return .{ .write = .{ .cell = c } };
                return .pass;
            }
            if (ch == '.') {
                c.fxparam = 0;
                return .{ .write = .{ .cell = c } };
            }
            if (hexNibble(ch)) |nib| {
                c.fxparam = c.fxparam << 4 | nib;
                return .{ .write = .{ .cell = c } };
            }
            return .pass;
        },
    }
}

/// Shift+arrow transpose on the cell under the cursor (any field):
/// ±1 semitone / ±12 octave on a real note; on an EMPTY note inserts
/// the last entered note first, then applies (m64's LSDJ rule) —
/// stamping the instrument only when the cell has none. Off/cut/fade
/// markers are left alone (returns null).
pub fn transpose(ed: *Editor, cell: itf.Cell, delta: i8, stamp: u8) ?Write {
    var c = cell;
    const base: i16 = switch (c.note) {
        1...120 => c.note,
        0 => ed.last_note,
        else => return null, // === / ^^^ / ~~~ are not pitches
    };
    const n: u8 = @intCast(std.math.clamp(base + delta, 1, 120));
    if (c.note == 0 and stamp != 0 and c.ins == 0) c.ins = stamp;
    c.note = n;
    ed.last_note = n;
    return .{ .cell = c, .preview = n };
}

// ------------------------------------------------------------------ tests

const t = std.testing;

test "field walker: IT five fields, SD four, boundaries cross channels" {
    // channels: 0 = IT, 1 = SD (mask bit 1)
    const mask: u64 = 0b10;
    var p = FieldPos{ .chan = 0, .idx = 0 };
    // walk right through the IT channel: note ins vol fx param
    for (0..4) |_| p = stepField(p, 1, 2, mask);
    try t.expectEqual(Field.param, fieldAt(kindOf(p.chan, mask), p.idx));
    try t.expectEqual(@as(usize, 0), p.chan);
    // next right crosses into the SD channel at its note field
    p = stepField(p, 1, 2, mask);
    try t.expectEqual(@as(usize, 1), p.chan);
    try t.expectEqual(Field.note, fieldAt(kindOf(p.chan, mask), p.idx));
    // SD walks note ins fx param — four stops, then clamps at the edge
    for (0..3) |_| p = stepField(p, 1, 2, mask);
    try t.expectEqual(Field.param, fieldAt(kindOf(p.chan, mask), p.idx));
    const clamped = stepField(p, 1, 2, mask);
    try t.expectEqual(p, clamped);
    // left from the SD note field lands on the IT param field
    p = .{ .chan = 1, .idx = 0 };
    p = stepField(p, -1, 2, mask);
    try t.expectEqual(@as(usize, 0), p.chan);
    try t.expectEqual(Field.param, fieldAt(kindOf(p.chan, mask), p.idx));
    // SD has no vol stop
    for (fields(.sd)) |f| try t.expect(f != .vol);
}

test "note field: piano writes note+stamp and previews; IT keys off/cut/clear" {
    var ed = Editor{};
    var cell = itf.Cell{};
    // 'z' at octave 3 = C-4 = IT 49, stamps ins 3, advances by step
    const a = key(&ed, .it, .note, cell, 'z', 3, 3);
    const w = a.write;
    try t.expectEqual(@as(u8, 49), w.cell.note);
    try t.expectEqual(@as(u8, 3), w.cell.ins);
    try t.expectEqual(@as(u8, 1), w.advance);
    try t.expectEqual(@as(u8, 49), w.preview.?);
    try t.expectEqual(@as(u8, 49), ed.last_note);
    // no stamp -> ins untouched
    cell.ins = 7;
    const b = key(&ed, .it, .note, cell, 'q', 3, 0);
    try t.expectEqual(@as(u8, 61), b.write.cell.note); // C-5
    try t.expectEqual(@as(u8, 7), b.write.cell.ins);
    // '`' off, '1' cut, '.' clear — no preview on any of them
    try t.expectEqual(itf.NOTE_OFF, key(&ed, .it, .note, cell, '`', 3, 0).write.cell.note);
    try t.expectEqual(itf.NOTE_CUT, key(&ed, .it, .note, cell, '1', 3, 0).write.cell.note);
    const cl = key(&ed, .it, .note, cell, '.', 3, 0).write;
    try t.expectEqual(@as(u8, 0), cl.cell.note);
    try t.expectEqual(@as(?u8, null), cl.preview);
    // gap keys fall through to the hotkeys
    try t.expectEqual(Action.pass, key(&ed, .it, .note, cell, 'f', 3, 0));
    try t.expectEqual(Action.pass, key(&ed, .it, .note, cell, 'l', 3, 0));
    try t.expectEqual(Action.pass, key(&ed, .it, .note, cell, ';', 3, 0));
}

test "digit fields shift-type: IT decimal, SD hex, vol clamps at 64" {
    var ed = Editor{};
    var cell = itf.Cell{};
    // IT ins: 1 then 3 -> 13; a third digit shifts (3 -> 32)
    cell = key(&ed, .it, .ins, cell, '1', 3, 0).write.cell;
    cell = key(&ed, .it, .ins, cell, '3', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 13), cell.ins);
    cell = key(&ed, .it, .ins, cell, '2', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 32), cell.ins);
    // letters are NOT the IT ins alphabet ('f' stays a hotkey)
    try t.expectEqual(Action.pass, key(&ed, .it, .ins, cell, 'f', 3, 0));
    // SD ins is hex — 'f' TYPES here (m64's alphabet-capture example)
    var sd = itf.Cell{};
    sd = key(&ed, .sd, .ins, sd, '3', 3, 0).write.cell;
    sd = key(&ed, .sd, .ins, sd, 'f', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 0x3F), sd.ins); // legato
    // vol: 6,4 -> 64; then 9 overflows -> restarts at 9
    var vc = itf.Cell{};
    vc = key(&ed, .it, .vol, vc, '6', 3, 0).write.cell;
    vc = key(&ed, .it, .vol, vc, '4', 3, 0).write.cell;
    try t.expectEqual(itf.VolCmd.vol, vc.volcmd);
    try t.expectEqual(@as(u8, 64), vc.volparam);
    vc = key(&ed, .it, .vol, vc, '9', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 9), vc.volparam);
    // '.' clears the vol field
    vc = key(&ed, .it, .vol, vc, '.', 3, 0).write.cell;
    try t.expectEqual(itf.VolCmd.none, vc.volcmd);
}

test "IT fx field: letters are effects (v/g/q captured), digits pass" {
    var ed = Editor{};
    var cell = itf.Cell{};
    cell = key(&ed, .it, .fx, cell, 'g', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 7), cell.fx); // Gxx tone porta
    cell = key(&ed, .it, .fx, cell, 'V', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 22), cell.fx); // Vxx global volume
    try t.expectEqual(Action.pass, key(&ed, .it, .fx, cell, '3', 3, 0));
    // param is hex shift-entry
    cell.fxparam = 0;
    cell = key(&ed, .it, .param, cell, '4', 3, 0).write.cell;
    cell = key(&ed, .it, .param, cell, 'a', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 0x4A), cell.fxparam);
    // '.' clears fx AND its param (canonical cells)
    cell = key(&ed, .it, .fx, cell, '.', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 0), cell.fx);
    try t.expectEqual(@as(u8, 0), cell.fxparam);
}

test "SD fx dialect: big-FX verbatim, small-FX rides the $17 escape" {
    var ed = Editor{};
    var cell = itf.Cell{};
    // 0,3 -> big-FX $03 tone portamento; val types into param
    cell = key(&ed, .sd, .fx, cell, '0', 3, 0).write.cell;
    cell = key(&ed, .sd, .fx, cell, '3', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 0x03), cell.fx);
    cell = key(&ed, .sd, .param, cell, '4', 3, 0).write.cell;
    cell = key(&ed, .sd, .param, cell, '8', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 0x48), cell.fxparam);
    try t.expectEqual(SdFx{ .big = .{ .fx = 3, .val = 0x48 } }, decodeSdFx(cell));
    // shift onward: 3 then 9,f -> small-FX $9F (vib rate) via the escape
    cell = key(&ed, .sd, .fx, cell, '9', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 0x39), sdFxByte(cell));
    cell = key(&ed, .sd, .fx, cell, 'f', 3, 0).write.cell;
    try t.expectEqual(SMALL_FX_ESCAPE, cell.fx);
    try t.expectEqual(@as(u8, 0x9F), cell.fxparam);
    try t.expectEqual(SdFx{ .small = 0x9F }, decodeSdFx(cell));
    // under a small-FX the param field consumes hex quietly (the byte
    // in fxparam IS the small-FX — it must never be corrupted)
    const before = cell;
    cell = key(&ed, .sd, .param, cell, 'f', 3, 0).write.cell;
    try t.expectEqual(before, cell);
    // typing back below $20 returns to big-FX with a fresh val
    cell = key(&ed, .sd, .fx, cell, '0', 3, 0).write.cell; // $9F<<4|0 = $F0
    cell = key(&ed, .sd, .fx, cell, '0', 3, 0).write.cell; // $F0<<4|0 = $00
    try t.expectEqual(SdFx.none, decodeSdFx(cell));
    cell = key(&ed, .sd, .fx, cell, '1', 3, 0).write.cell;
    try t.expectEqual(SdFx{ .big = .{ .fx = 1, .val = 0 } }, decodeSdFx(cell));
}

test "transpose: semitone/octave, LSDJ insert on empty, markers immune" {
    var ed = Editor{};
    var cell = itf.Cell{ .note = 49 }; // C-4
    const up = transpose(&ed, cell, 1, 0).?;
    try t.expectEqual(@as(u8, 50), up.cell.note);
    try t.expectEqual(@as(u8, 50), up.preview.?);
    const oct = transpose(&ed, up.cell, -12, 0).?;
    try t.expectEqual(@as(u8, 38), oct.cell.note);
    try t.expectEqual(@as(u8, 38), ed.last_note);
    // empty cell: inserts last_note THEN applies, stamps when ins == 0
    cell = itf.Cell{};
    const ins = transpose(&ed, cell, 1, 5).?;
    try t.expectEqual(@as(u8, 39), ins.cell.note); // 38 + 1
    try t.expectEqual(@as(u8, 5), ins.cell.ins);
    // existing ins is never overwritten by transpose
    cell = itf.Cell{ .ins = 9 };
    const keep = transpose(&ed, cell, -1, 5).?;
    try t.expectEqual(@as(u8, 9), keep.cell.ins);
    // clamp at the rails
    cell = itf.Cell{ .note = 120 };
    try t.expectEqual(@as(u8, 120), transpose(&ed, cell, 12, 0).?.cell.note);
    // off/cut/fade are not pitches
    cell = itf.Cell{ .note = itf.NOTE_OFF };
    try t.expectEqual(@as(?Write, null), transpose(&ed, cell, 1, 0));
}
