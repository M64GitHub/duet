//! Pattern editor core — field walker + per-field key router, a pure
//! movy-free reducer in the form-kit mold: state lives with the caller
//! (hud.State embeds an Editor), effects come back as values, and the
//! unit tests run from the player test root.
//!
//! THE MODEL (m64's session-11 ratification):
//! - EDIT-first: the pattern page boots editing; SPACE toggles JAM.
//! - Focus-follows-cursor: the field under the cursor captures exactly
//!   its own input alphabet — the note field takes the piano rows (plus
//!   '`' off, '1' cut, '~' fade, '.' clear — IT's keys, schism-verified;
//!   kitty spells '~' as shift+'`' and main.zig folds the pair), digit
//!   fields take their digits ('f' TYPES on a hex field), the IT fx
//!   column takes effect letters A-Z. Everything else returns .pass and
//!   falls through to the global hotkeys. Since VII.2 EVERY digit field
//!   on the grid is hex, the IT ins column included — the same letter is
//!   a digit in one field and a hotkey in the next, which is the s48
//!   rule (the FIELD owns the alphabet, not the screen).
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
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const itf = duet.it.format;
const swmod = duet.sid.swmod;
const swhy = duet.sid.swhybrid;
const fxm = duet.audio.fx;
const sdfx = duet.sid.sdfx; // the SD column's dialect — the engine's decoder (XXI.c)

// --------------------------------------------------------------- fields

/// Column kinds: plain IT channels, SID-bound (M7 hybrid) channels, and
/// — since block XIII — DUST's own SYN columns.
///
/// THE SYN DIALECT IS DUET'S OWN (DESIGN-DUST §3). A SYN cell is an IT
/// cell (note·ins·vol·fx·param) whose MEANING the synth defines: the
/// ins column is a PATCH ADDRESS (D01..D20), the vol column is
/// VELOCITY, and the fx column speaks DUST's vocabulary (XIII.e). The
/// FIELD SHAPE is IT's, which is why the walker treats the two alike —
/// nothing in it leaks into IT or SW semantics, and the oracles never
/// see it.
/// ... and — since block XIV — DUSK's own columns, the FOURTH dialect:
/// the ins column is a K## PATCH ADDRESS, the vol column will be
/// velocity (XIV.f), and the field shape is IT's, like SYN's.
pub const ColKind = enum { it, sd, syn, dusk };

pub const Field = enum { note, ins, vol, fx, param };

const IT_FIELDS = [_]Field{ .note, .ins, .vol, .fx, .param };
const SD_FIELDS = [_]Field{ .note, .ins, .fx, .param }; // param = big-FX val

pub fn fields(kind: ColKind) []const Field {
    return switch (kind) {
        .it, .syn, .dusk => &IT_FIELDS,
        .sd => &SD_FIELDS,
    };
}

/// The fields a column actually SHOWS. The narrow channel faces (^W,
/// session 19) draw the head of the list and stop — NOTE+INS keeps two,
/// NOTE keeps one — and the cursor walks exactly what is drawn: you can
/// only edit what you can see, so the field cap is the width's, not a
/// second setting. `cap` = 0 or anything past the end means "all".
pub fn fieldsCap(kind: ColKind, cap: usize) []const Field {
    const fs = fields(kind);
    if (cap == 0 or cap >= fs.len) return fs;
    return fs[0..cap];
}

/// The dialect's on-screen name. The zone jump, the paste refusals and
/// the CLIP chip all speak THIS word — one vocabulary, so a refusal
/// names the same thing the channel header does (`.syn` wears the
/// synth's name on the glass, the s93 rename).
pub fn kindWord(kind: ColKind) []const u8 {
    return switch (kind) {
        .it => "IT",
        .sd => "SID",
        .syn => "DUST",
        .dusk => "DUSK",
    };
}

/// Which dialect a pattern channel speaks. All three masks are the
/// rig's own (`sdMask`/`dustMask`/`duskMask`) and they can never
/// overlap — the fixed homes tile 40..63 exactly — so the order of the
/// tests is a readability choice, not a rule.
pub fn kindOf(chan: usize, sd_mask: u64, syn_mask: u64, dusk_mask: u64) ColKind {
    if (chan >= 64) return .it;
    if ((sd_mask >> @intCast(chan)) & 1 != 0) return .sd;
    if ((syn_mask >> @intCast(chan)) & 1 != 0) return .syn;
    if ((dusk_mask >> @intCast(chan)) & 1 != 0) return .dusk;
    return .it;
}

/// The field cursor: channel + index into that channel kind's list.
pub const FieldPos = struct { chan: usize, idx: usize };

/// Step Left/Right through fields, crossing channel boundaries; clamps
/// at the grid's edges. Vertical moves keep idx (clamped by clampIdx
/// when the kind shrinks — same-kind grids never need it). `cap` is the
/// channel face's field count (^W): at 1 this walk IS a channel hop,
/// which is the narrow view paying for itself.
/// (The walker takes the SD mask alone on purpose: what it needs to
/// know is how many FIELDS a column has, and only `.sd` has four. A
/// SYN column's shape is an IT column's, so `kindOf(.., 0)` here is
/// exact rather than approximate.)
pub fn stepField(pos: FieldPos, dir: i2, n_chans: usize, sd_mask: u64, cap: usize) FieldPos {
    const nf = fieldsCap(kindOf(pos.chan, sd_mask, 0, 0), cap).len;
    const idx = @min(pos.idx, nf - 1);
    if (dir > 0) {
        if (idx + 1 < nf) return .{ .chan = pos.chan, .idx = idx + 1 };
        if (pos.chan + 1 < n_chans) return .{ .chan = pos.chan + 1, .idx = 0 };
        return .{ .chan = pos.chan, .idx = idx };
    } else {
        if (idx > 0) return .{ .chan = pos.chan, .idx = idx - 1 };
        if (pos.chan > 0) {
            const pk = kindOf(pos.chan - 1, sd_mask, 0, 0);
            return .{ .chan = pos.chan - 1, .idx = fieldsCap(pk, cap).len - 1 };
        }
        return .{ .chan = pos.chan, .idx = 0 };
    }
}

/// Hop WHOLE COLUMNS — Ctrl+Left/Right, and the plain arrows while JAM
/// mode is on (nothing is being typed there, so stopping on every field
/// is only distance between you and the next channel). `n` is the
/// CH-HOP: 1 channel, or the project's own stride (2 for a duet's
/// stereo pairs, 3 to step chip by chip). The field index RIDES ALONG,
/// clamped into the target column's list, so a hop is reversible — and
/// an over-long hop lands on the edge column rather than doing nothing,
/// because the edge is where you were heading.
pub fn hopColumn(pos: FieldPos, dir: i2, n: usize, n_chans: usize, sd_mask: u64, cap: usize) FieldPos {
    if (n_chans == 0) return pos;
    const step = @max(n, 1);
    const last = n_chans - 1;
    const chan = if (dir > 0)
        @min(pos.chan + step, last)
    else
        pos.chan -| step;
    return .{ .chan = chan, .idx = clampIdx(pos.idx, kindOf(chan, sd_mask, 0, 0), cap) };
}

/// Clamp a field index into the channel kind's list (after channel
/// scroll jumps, grid changes, or a ^W width change).
pub fn clampIdx(idx: usize, kind: ColKind, cap: usize) usize {
    return @min(idx, fieldsCap(kind, cap).len - 1);
}

pub fn fieldAt(kind: ColKind, idx: usize) Field {
    const fs = fields(kind);
    return fs[@min(idx, fs.len - 1)];
}

// ------------------------------------------------------- THE END FACE

/// What a grid row IS for one column (M26). Since the row axis became
/// the UNION of the blocks on screen, a row can be past a particular
/// block's own end — a state the grid never had, and one it MUST draw,
/// because `··· ·· ····` on a row the phrase does not have is
/// indistinguishable from an empty row it does.
///
///   cell     - a real row of this block
///   end_rule - the FIRST row past it: where the boundary is drawn
///   past     - beyond that: paper, nothing else
pub const RowFace = enum { cell, end_rule, past };

/// The pure decision. `len` is the block's OWN length (an SW phrase's
/// rows, or the IT pattern's); a block that reports 0 has no end to
/// draw — the caller could not measure it, and inventing a boundary
/// there would be a guess.
pub fn rowFace(row: usize, len: usize) RowFace {
    if (len == 0 or row < len) return .cell;
    return if (row == len) .end_rule else .past;
}

// ------------------------------------------------------ SW-in-IT dialect
//
// The dialect's bytes and its decoder live in sid/sdfx.zig since XXI.c
// (THE MODULE BOUNDARY): the player and the SWM export READ them, which
// makes them an engine fact the library owns. The grid keeps the
// spellings, so every caller still says `patedit.decodeSdFx`.
pub const SMALL_FX_ESCAPE = sdfx.SMALL_FX_ESCAPE;
pub const SdFx = sdfx.SdFx;
pub const decodeSdFx = sdfx.decodeSdFx;

/// The byte the SD FX field displays and shift-types through: the
/// big-FX number, or the small-FX byte itself. A DUET send has no
/// hex face at all — it draws its LETTER (see `duetFxLetter`).
pub fn sdFxByte(cell: itf.Cell) u8 {
    return switch (decodeSdFx(cell)) {
        .none => 0,
        .big => |b| b.fx,
        .small => |s| s,
        .duet => 0,
    };
}

// ------------------------------------------------------- M33: the sends
//
// THE ONE QUESTION the grid asks about a cell, in one place: is this a
// DUET send, and if so which unit? The BYTE differs per dialect
// (fx.zig § the grid's sends) and the LETTER does not, which is why
// every drawing, dumping and picking path goes through here.

pub fn duetSend(kind: ColKind, cell: itf.Cell) ?struct { unit: fxm.Unit, val: u8 } {
    const d: fxm.Dialect = switch (kind) {
        // XIII.e — THE SYN COLUMN CLAIMS THE BYTES. A slot is a strip
        // (XIII.b+) with the same four sends every other strip has, and
        // the letters are IT's own — M33's two bytes past `Z` — because
        // a SYN cell IS an IT cell: same bytes, same colour, same
        // meaning, one strip over.
        //
        // XIV.f — and the DUSK column too: its strips landed at b+ and
        // the dialect letter claims the byte (the deferral's promise
        // kept, one synth over).
        .it, .syn, .dusk => .it,
        .sd => .sd,
    };
    const u = fxm.sendUnitOf(d, cell.fx, cell.fxparam) orelse return null;
    return .{ .unit = u, .val = fxm.sendAmount(cell.fxparam) };
}

/// `a`-`d`, the console's own send rows. The grid paints them in their
/// own colour (theme.fx_duet) so they cannot be read as IT's `Axx`.
pub fn duetFxLetter(unit: fxm.Unit) u8 {
    return fxm.sendLetterOf(unit);
}

/// The volume column's parameter ceiling, per command: v and p reach
/// 0-64, every command LETTER takes a single 0-9 digit (ITTECH's own
/// ranges — the writer packs them into the same byte space). One truth
/// for the digit path and for what an FX pick may inherit.
pub fn volMax(vc: itf.VolCmd) u8 {
    return switch (vc) {
        .none, .vol, .pan => 64,
        else => 9,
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
            // NOTE FADE (I.2d, postponed since s11): '~' is schism's own
            // spelling. A kitty terminal reports the key as '`'+shift —
            // main.zig folds that pair to '~' BEFORE the router, so both
            // spellings land here. Fade only differs from off in
            // instrument mode (the NNA/fadeout path); sample mode cuts.
            if (ch == '~') {
                c.note = itf.NOTE_FADE;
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
            // XIII: a SYN cell's ins column is a PATCH ADDRESS (D01..D20)
            // and reads hex for the same reason an I## does — an address
            // reads hex (s48). No rail: the bank's ceiling is how many
            // patches EXIST, and `dust.Slot.selectPatch` refuses the rest
            // rather than making the same keystroke mean two things in
            // two adjacent columns. XIV: a DUSK ins (K01..K20) is the
            // same law, one bank over.
            .it, .syn, .dusk => {
                if (ch == '.') {
                    c.ins = 0;
                    return .{ .write = .{ .cell = c } };
                }
                // VII.2: an instrument number is an ADDRESS, so it reads
                // HEX on both sides now — and s48's other half says typed
                // input follows the display, so 'a'-'f' are digits here
                // too. PLAIN shift, the way the param field and the SD
                // column beside it shift: the two digits on screen are
                // the last two typed, always. No 99 rail — IT's ceiling
                // is how many instruments EXIST, and the grid has never
                // policed that (nothing stops a 98 in a 3-sample song);
                // a rail here would only make the same keystrokes mean
                // different things in two adjacent columns.
                if (hexNibble(ch)) |nib| {
                    c.ins = c.ins << 4 | nib;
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
            // XIII.e — A SYN CELL'S VOL COLUMN IS VELOCITY, and only
            // that: 0..64, decimal, empty = full. IT's nine other
            // volume commands are pan slides and volume slides that
            // belong to a PCM voice, and a SYN column has no voice to
            // slide — so the digits here can only ever mean the one
            // number, which is why they never need a command letter
            // in front of them.
            if (kind == .syn) {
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
            }
            // IT only (the SD walker never lands here). Digits dial the
            // command THAT IS THERE — v/p their two-digit 0-64, every
            // command letter its single 0-9 (s43: before the FX picker
            // could place them, a digit silently turned any of them
            // back into a plain v, because a plain v was all you could
            // ever type; the picker is the key, the digits are the value).
            if (ch == '.') {
                c.volcmd = .none;
                c.volparam = 0;
                return .{ .write = .{ .cell = c } };
            }
            if (ch >= '0' and ch <= '9') {
                const d = ch - '0';
                if (volMax(c.volcmd) <= 9) {
                    c.volparam = d;
                } else {
                    const cur: u16 = if (c.volcmd == .none) 0 else c.volparam;
                    const v = cur * 10 + d;
                    if (c.volcmd == .none) c.volcmd = .vol;
                    c.volparam = if (v > 64) d else @intCast(v);
                }
                return .{ .write = .{ .cell = c } };
            }
            return .pass;
        },
        .fx => switch (kind) {
            // the SYN column's FX vocabulary is DUST's (`SFx`/`Zxx`,
            // XIII.e) and IT-LETTER shaped, so the alphabet is the same
            // here; which letters MEAN something is the dialect's call.
            // XIV: a DUSK cell types the same letters; its dialect
            // arrives at XIV.f and until then the bytes are data.
            .it, .syn, .dusk => {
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
                // M33: a send is an AMOUNT with a rail — 0..100, the
                // same 0..100 the console shows, written $00-$64. The
                // window RESTARTS rather than clamping when the next
                // digit would leave the range (the volume column's own
                // rule): the two digits on screen always say what will
                // play, and a cell can never hold a number the mixer
                // would quietly cut down.
                if (duetSend(kind, c)) |d| {
                    // the pair bit is STORAGE (fx.zig § the grid's
                    // sends): the digits dial the AMOUNT and the bit
                    // rides along untouched, so `b` never becomes `a`
                    // halfway through typing a number.
                    const nb: u16 = @as(u16, fxm.sendAmount(c.fxparam)) << 4 | nib;
                    const v: u8 = if (nb > fxm.SEND_MAX) nib else @intCast(nb);
                    c.fxparam = fxm.sendParam(if (kind == .sd) .sd else .it, d.unit, v);
                    return .{ .write = .{ .cell = c } };
                }
                c.fxparam = c.fxparam << 4 | nib;
                return .{ .write = .{ .cell = c } };
            }
            return .pass;
        },
    }
}

// ------------------------------------------------------------ SWM cells
// The same field walker + alphabets serve REAL SwModule rows — the
// .swm editor. Differences from SD cells: no $17 escape (an SWM row
// holds small-FX in its fx byte natively), the note byte is SW
// encoding (piano maps through the hybrid's it-12), and note-column
// FX bytes ($60-$7E: vib amp, porta, sync/ring, gates) that IT cells
// cannot express are PRESERVED unless the note field itself retypes.

/// A consumed key on an SWM cell: the new row + what to do next. The
/// caller stores it support-bytes-first / note-LAST (rows are read
/// live by the audio thread — the IT cells' torn-read discipline) and
/// routes the preview through the SID jam lane.
pub const SwWrite = struct {
    row: swmod.Row,
    advance: u8 = 0, // grid rows down after storing
    preview: ?u8 = null, // SW note to audition (W## jam path)
};

pub const SwAction = union(enum) { pass, write: SwWrite };

/// One printable key on an SWM cell's field. `stamp` is the 1-based
/// W## bank number the entry stamps into the ins column (0 = none).
pub fn swmKey(
    ed: *Editor,
    field: Field,
    row: swmod.Row,
    ch: u8,
    octave: u8,
    stamp: u8,
) SwAction {
    var r = row;
    switch (field) {
        .note => {
            if (ch == '.') {
                r.note = 0;
                return .{ .write = .{ .row = r, .advance = ed.step } };
            }
            if (ch == '`') { // === gate off (SW $7E)
                r.note = 0x7E;
                return .{ .write = .{ .row = r, .advance = ed.step } };
            }
            if (pianoSemitone(std.ascii.toLower(ch))) |semi| {
                const it_note = pianoNote(octave, semi);
                const swn = swhy.mapNote(it_note);
                r.note = swn;
                if (stamp != 0) r.ins = stamp;
                ed.last_note = it_note; // the LAST memory speaks IT
                return .{ .write = .{ .row = r, .advance = ed.step, .preview = swn } };
            }
            return .pass;
        },
        .ins => {
            if (ch == '.') {
                r.ins = 0;
                return .{ .write = .{ .row = r } };
            }
            if (hexNibble(ch)) |nib| {
                // $01-$3E bank / $3F legato / $40-$7F small-FX
                r.ins = (r.ins << 4 | nib) & 0x7F;
                return .{ .write = .{ .row = r } };
            }
            return .pass;
        },
        .fx => {
            if (ch == '.') {
                r.fx = 0;
                r.val = 0;
                return .{ .write = .{ .row = r } };
            }
            if (hexNibble(ch)) |nib| {
                const was_small = r.fx >= 0x20;
                r.fx = r.fx << 4 | nib;
                if (r.fx == 0 or (was_small and r.fx < 0x20)) r.val = 0;
                return .{ .write = .{ .row = r } };
            }
            return .pass;
        },
        .param => {
            // the big-FX value; under small/none the byte is dead —
            // consume hex quietly (the SD param rule), never corrupt
            if (r.fx == 0 or r.fx >= 0x20) {
                if (ch == '.' or hexNibble(ch) != null)
                    return .{ .write = .{ .row = r } };
                return .pass;
            }
            if (ch == '.') {
                r.val = 0;
                return .{ .write = .{ .row = r } };
            }
            if (hexNibble(ch)) |nib| {
                r.val = r.val << 4 | nib;
                return .{ .write = .{ .row = r } };
            }
            return .pass;
        },
        .vol => return .pass, // the SW walker has no vol stop
    }
}

/// Shift+arrow transpose on an SWM cell: ±1/±12 on notes 1..$5F, the
/// LSDJ empty-insert from the shared (IT-speaking) last note, gate-off
/// and note-FX bytes immune. Clamps at SW's rails (C-1..A#8).
pub fn swmTranspose(ed: *Editor, row: swmod.Row, delta: i8, stamp: u8) ?SwWrite {
    var r = row;
    // A `$6x` VIBRATO byte is not a PITCH, but it IS a VALUE, and its
    // amplitude nibble is the one number on the grid no keystroke could
    // reach (s50): the note column has no hex entry because the PIANO
    // owns the digits. So SH+LEFT/RIGHT nudges it — the key is dead on
    // this cell otherwise, and "the mark nudges like a value" is the
    // chord END mark's own rule. The OCTAVE pair means nothing on a
    // nibble, so it stays a no-op; the picker's drill is the other road.
    if (r.note >= 0x60 and r.note <= 0x6F) {
        if (delta != 1 and delta != -1) return null;
        const x: i16 = @as(i16, r.note & 0x0F) + delta;
        const nx: u8 = @intCast(std.math.clamp(x, 0, 0x0F));
        if (nx == (r.note & 0x0F)) return null; // at a rail: no record
        r.note = 0x60 | nx;
        return .{ .row = r };
    }
    const base: i16 = switch (r.note) {
        1...0x5F => @as(i16, r.note) + 12, // into IT note space
        0 => ed.last_note,
        else => return null, // === / note-FX are not pitches
    };
    const it_n: u8 = @intCast(std.math.clamp(base + delta, 13, 107));
    if (r.note == 0 and stamp != 0 and r.ins == 0) r.ins = stamp;
    r.note = it_n - 12;
    ed.last_note = it_n;
    return .{ .row = r, .preview = r.note };
}

/// Shift+arrow transpose on the cell under the cursor (its NOTE field:
/// `nudge` below picks by field):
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

// ------------------------------------------------- AN EFFECT IN ONE GO
//
// `0828` is typed as it is printed (XXXV.3): the number done, the cursor
// steps to its value; two digits of the value done, it is back on the number.
// The caller asks after a key it has STORED, never in the dry probe.

/// Does this cell's effect take a value? A SID one from $20 up is all number.
pub fn fxValued(kind: ColKind, cell: itf.Cell) bool {
    if (cell.fx == 0) return false;
    return kind != .sd or decodeSdFx(cell) != .small;
}

pub fn swFxValued(row: swmod.Row) bool {
    return row.fx > 0 and row.fx < 0x20;
}

/// THE TRIP from the number to the value and home again.
pub const Trip = struct {
    at: Place = .{},
    /// Digits typed into the field the cursor is in: 0 or 1, a second one ends it.
    digits: u8 = 0,
    /// Typing brought the cursor to the value, so typing takes it back.
    away: bool = false,

    /// Where it goes on. `pat` is the pattern, or an SW track's phrase.
    pub const Place = struct { page: u8 = 0, pat: usize = 0, chan: usize = 0, row: usize = 0, field: usize = 0 };
    pub const Step = enum { stay, to_value, home };

    /// `ch` has gone into `field` at `at`; `valued` asks what stands there now.
    pub fn typed(self: *Trip, at: Place, kind: ColKind, field: Field, ch: u8, valued: bool) Step {
        self.look(at);
        if ((field != .fx and field != .param) or ch == '.') {
            self.* = .{};
            return .stay;
        }
        self.at = at;
        self.digits += 1;
        // an IT effect is one letter, everything else two digits
        const whole = field == .fx and kind != .sd;
        if (self.digits < 2 and !whole) return .stay;
        if (field == .fx) return self.numberDone(at, valued);
        const home = self.away;
        self.* = .{};
        return if (home) .home else .stay;
    }

    /// The number stands there, typed or picked from the list.
    pub fn numberDone(self: *Trip, at: Place, valued: bool) Step {
        self.* = .{};
        if (!valued) return .stay;
        self.* = .{ .at = at, .away = true };
        self.at.field += 1;
        return .to_value;
    }

    /// The cursor stands here now: anywhere else than the trip, and it is over.
    pub fn look(self: *Trip, at: Place) void {
        if (!std.meta.eql(self.at, at)) self.* = .{};
    }
};

// ------------------------------------------------- SHIFT+arrows, by field
//
// "CHANGE THE VALUE UNDER THE CURSOR" (the LSDJ law) READS THE FIELD
// (m64, s181). Until then both transposes ran wherever the cursor stood,
// so SHIFT+RIGHT on an effect value moved the note three stops to its
// left. The NOTE field transposes; every number steps by 1 and by $10 -
// one hex digit, and TEN on the volume column, the grid's one decimal.
//
// A NUDGE NEVER EMPTIES A CELL. An address and an effect number stop at
// 01 (their 00 is "nothing here", and '.' is the key that says that);
// at a rail the answer is null, so the history gains no empty step.

/// One SHIFT+arrow press: LEFT/RIGHT fine, UP/DOWN `big`.
pub const Nudge = struct {
    dir: i8, // -1 / +1
    big: bool = false,

    pub fn semis(n: Nudge) i8 {
        return if (n.big) n.dir * 12 else n.dir;
    }
    fn hex(n: Nudge) i16 {
        return if (n.big) @as(i16, n.dir) * 0x10 else n.dir;
    }
    fn dec(n: Nudge) i16 {
        return if (n.big) @as(i16, n.dir) * 10 else n.dir;
    }
};

/// `v` moved by `d` inside lo..hi; null when it cannot move.
fn stepByte(v: u8, d: i16, lo: u8, hi: u8) ?u8 {
    const nv: u8 = @intCast(std.math.clamp(@as(i16, v) + d, lo, hi));
    return if (nv == v) null else nv;
}

/// ... for a number whose 0 means EMPTY: up from nothing starts it,
/// down from nothing is nothing, and down never gets back to 0.
fn stepNumber(v: u8, d: i16, hi: u8) ?u8 {
    if (v == 0 and d < 0) return null;
    return stepByte(v, d, 1, hi);
}

/// SHIFT+arrow on the field under the cursor, IT-stored cells (IT, SID,
/// DUST and DUSK columns). null = nothing to change (`nudgeWhy` says
/// why when the field holds no number).
pub fn nudge(ed: *Editor, kind: ColKind, field: Field, cell: itf.Cell, n: Nudge, stamp: u8) ?Write {
    var c = cell;
    switch (field) {
        .note => return transpose(ed, cell, n.semis(), stamp),
        // no 99 rail on the hex kinds, for the reason `key` has none;
        // an SD ins byte is seven bits
        .ins => c.ins = stepNumber(c.ins, n.hex(), if (kind == .sd) 0x7F else 0xFF) orelse return null,
        .vol => {
            // a DUST velocity is only ever a plain level (`key`'s rule)
            if (kind == .syn and c.volcmd != .vol) {
                c.volcmd = .none;
                c.volparam = 0;
            }
            const cur: u8 = if (c.volcmd == .none) 0 else c.volparam;
            c.volparam = stepByte(cur, n.dec(), 0, volMax(c.volcmd)) orelse return null;
            if (c.volcmd == .none) c.volcmd = .vol;
        },
        .fx => {
            if (kind != .sd) return null; // a letter
            const was_small = switch (decodeSdFx(c)) {
                .duet => return null, // a send's letter
                .small => true,
                .none, .big => false,
            };
            var nb = stepNumber(sdFxByte(c), n.hex(), 0xFF) orelse return null;
            // $17-$1B are not SW effects here: the small-FX escape and
            // DUET's sends live on them. The step goes over them.
            if (nb >= SMALL_FX_ESCAPE and nb <= 0x1B) nb = if (n.dir > 0) 0x1C else 0x16;
            if (nb < 0x20) {
                c.fx = nb;
                if (was_small) c.fxparam = 0;
            } else {
                c.fx = SMALL_FX_ESCAPE;
                c.fxparam = nb;
            }
        },
        .param => {
            if (c.fx == 0) return null; // no effect, no value
            if (kind == .sd and decodeSdFx(c) == .small) return null;
            if (duetSend(kind, c)) |d| {
                // the AMOUNT moves on its 0..100 rail; the pair bit rides
                const v = stepByte(d.val, n.hex(), 0, fxm.SEND_MAX) orelse return null;
                c.fxparam = fxm.sendParam(if (kind == .sd) .sd else .it, d.unit, v);
            } else {
                c.fxparam = stepByte(c.fxparam, n.hex(), 0, 0xFF) orelse return null;
            }
        },
    }
    return .{ .cell = c };
}

/// ... and on a real SWM row, where a small-FX lives in the fx byte.
pub fn swmNudge(ed: *Editor, field: Field, row: swmod.Row, n: Nudge, stamp: u8) ?SwWrite {
    var r = row;
    switch (field) {
        .note => return swmTranspose(ed, row, n.semis(), stamp),
        .ins => r.ins = stepNumber(r.ins, n.hex(), 0x7F) orelse return null,
        .fx => {
            const was_small = r.fx >= 0x20;
            r.fx = stepNumber(r.fx, n.hex(), 0xFF) orelse return null;
            if (was_small and r.fx < 0x20) r.val = 0;
        },
        .param => {
            if (r.fx == 0 or r.fx >= 0x20) return null;
            r.val = stepByte(r.val, n.hex(), 0, 0xFF) orelse return null;
        },
        .vol => return null, // the SW walker has no vol stop
    }
    return .{ .row = r };
}

/// Why SHIFT+arrows found no number here, for the status line. null =
/// it is a number (at its rail), or a note mark: nothing to explain.
pub fn nudgeWhy(kind: ColKind, field: Field, cell: itf.Cell) ?[]const u8 {
    return switch (field) {
        .fx => if (kind != .sd or decodeSdFx(cell) == .duet)
            "this is an effect LETTER - ENTER lists them; SHIFT+arrows move the value beside it"
        else
            null,
        .param => if (cell.fx == 0) NO_FX else if (kind == .sd and decodeSdFx(cell) == .small) SMALL_FX else null,
        else => null,
    };
}

pub fn swmNudgeWhy(field: Field, row: swmod.Row) ?[]const u8 {
    if (field != .param) return null;
    if (row.fx == 0) return NO_FX;
    return if (row.fx >= 0x20) SMALL_FX else null;
}

const NO_FX = "no effect on this row - set one first, then its value moves";
const SMALL_FX = "effects from 20 up carry their value in themselves - step the effect number";

// ------------------------------------------------------------------ tests

const t = std.testing;

test "M33: the sends decode on both dialects, and the value has a rail" {
    // the IT side: the four bytes past Z, spelled a-d
    for (fxm.IT_SEND_FX, 0..) |b, i| {
        const cell = itf.Cell{ .fx = b, .fxparam = fxm.sendParam(.it, @enumFromInt(i), 40) };
        const d = duetSend(.it, cell).?;
        try t.expectEqual(@as(usize, i), @intFromEnum(d.unit));
        try t.expectEqual(@as(u8, 40), d.val);
        try t.expectEqual(fxm.SEND_LETTERS[i], duetFxLetter(d.unit));
        // ... and the same byte on an SD column is NOT one of ours
        try t.expect(duetSend(.sd, cell) == null or b == 0x1B);
    }
    // the SD side: the SW player's dead aliases, same letters
    for (fxm.SD_SEND_FX, 0..) |b, i| {
        const cell = itf.Cell{ .fx = b, .fxparam = fxm.sendParam(.sd, @enumFromInt(i), 12) };
        switch (decodeSdFx(cell)) {
            .duet => |d| {
                try t.expectEqual(@as(usize, i), @intFromEnum(d.unit));
                try t.expectEqual(@as(u8, 12), d.val);
            },
            else => return error.NotADuetSend,
        }
        try t.expectEqual(@as(u8, 0), sdFxByte(cell)); // no hex face
    }
    // the escape and the big-FX road are untouched by the fork
    try t.expectEqual(@as(u8, 0x9C), sdFxByte(.{ .fx = SMALL_FX_ESCAPE, .fxparam = 0x9C }));
    try t.expectEqual(@as(u8, 0x03), sdFxByte(.{ .fx = 0x03, .fxparam = 0x40 }));

    // THE RAIL: a send is 0..100, so the window restarts rather than
    // ever standing on a number the mixer would cut down
    var ed = Editor{};
    var c = itf.Cell{ .fx = fxm.IT_SEND_FX[0] };
    inline for (.{ '6', '4' }) |k| {
        switch (key(&ed, .it, .param, c, k, 4, 0)) {
            .write => |w| c = w.cell,
            .pass => return error.KeyRefused,
        }
    }
    try t.expectEqual(@as(u8, 100), c.fxparam); // $64 exactly
    switch (key(&ed, .it, .param, c, '9', 4, 0)) {
        .write => |w| c = w.cell,
        .pass => return error.KeyRefused,
    }
    try t.expectEqual(@as(u8, 9), c.fxparam); // $649 would be 100+: restart
    // an ordinary IT param keeps its plain shift-entry
    var g = itf.Cell{ .fx = 7, .fxparam = 0x64 };
    switch (key(&ed, .it, .param, g, '9', 4, 0)) {
        .write => |w| g = w.cell,
        .pass => return error.KeyRefused,
    }
    try t.expectEqual(@as(u8, 0x49), g.fxparam);
}

test "field walker: IT five fields, SD four, boundaries cross channels" {
    // channels: 0 = IT, 1 = SD (mask bit 1)
    const mask: u64 = 0b10;
    var p = FieldPos{ .chan = 0, .idx = 0 };
    // walk right through the IT channel: note ins vol fx param
    for (0..4) |_| p = stepField(p, 1, 2, mask, 0);
    try t.expectEqual(Field.param, fieldAt(kindOf(p.chan, mask, 0, 0), p.idx));
    try t.expectEqual(@as(usize, 0), p.chan);
    // next right crosses into the SD channel at its note field
    p = stepField(p, 1, 2, mask, 0);
    try t.expectEqual(@as(usize, 1), p.chan);
    try t.expectEqual(Field.note, fieldAt(kindOf(p.chan, mask, 0, 0), p.idx));
    // SD walks note ins fx param — four stops, then clamps at the edge
    for (0..3) |_| p = stepField(p, 1, 2, mask, 0);
    try t.expectEqual(Field.param, fieldAt(kindOf(p.chan, mask, 0, 0), p.idx));
    const clamped = stepField(p, 1, 2, mask, 0);
    try t.expectEqual(p, clamped);
    // left from the SD note field lands on the IT param field
    p = .{ .chan = 1, .idx = 0 };
    p = stepField(p, -1, 2, mask, 0);
    try t.expectEqual(@as(usize, 0), p.chan);
    try t.expectEqual(Field.param, fieldAt(kindOf(p.chan, mask, 0, 0), p.idx));
    // SD has no vol stop
    for (fields(.sd)) |f| try t.expect(f != .vol);
}

// THE END FACE (M26): the axis belongs to the longest block on screen,
// so every shorter one has rows it does not have — and the difference
// between "empty row" and "no row" has to be drawable.
test "rowFace: a block's own end, on a shared axis" {
    // a 6-row phrase on a 48-row axis (clear-sky's own shape)
    try t.expectEqual(RowFace.cell, rowFace(0, 6));
    try t.expectEqual(RowFace.cell, rowFace(5, 6));
    try t.expectEqual(RowFace.end_rule, rowFace(6, 6)); // exactly one rule
    try t.expectEqual(RowFace.past, rowFace(7, 6));
    try t.expectEqual(RowFace.past, rowFace(47, 6));
    // the LONGEST block never wears a rule: the axis stops with it
    try t.expectEqual(RowFace.cell, rowFace(47, 48));
    // a 1-row phrase still gets its rule on row 1, not on row 0
    try t.expectEqual(RowFace.cell, rowFace(0, 1));
    try t.expectEqual(RowFace.end_rule, rowFace(1, 1));
    // unmeasurable = no boundary invented
    try t.expectEqual(RowFace.cell, rowFace(0, 0));
    try t.expectEqual(RowFace.cell, rowFace(999, 0));
}

// ^W narrows the channel face, and the walk narrows with it: the fields
// that stopped being DRAWN stop being stops. At NOTE width the ordinary
// LEFT/RIGHT walk IS a channel hop, which is the whole point.
test "narrow faces: the cursor walks exactly what is drawn" {
    const mask: u64 = 0b1100; // 0,1 IT — 2,3 SD
    try t.expectEqual(@as(usize, 5), fieldsCap(.it, 0).len); // 0 = all
    try t.expectEqual(@as(usize, 4), fieldsCap(.sd, 9).len); // past the end
    try t.expectEqual(@as(usize, 2), fieldsCap(.it, 2).len);
    try t.expectEqual(Field.ins, fieldsCap(.sd, 2)[1]);

    // NOTE+INS: note > ins > (next channel's) note
    var p = FieldPos{ .chan = 0, .idx = 0 };
    p = stepField(p, 1, 4, mask, 2);
    try t.expectEqual(FieldPos{ .chan = 0, .idx = 1 }, p);
    p = stepField(p, 1, 4, mask, 2);
    try t.expectEqual(FieldPos{ .chan = 1, .idx = 0 }, p);
    // ... and back, landing on the PREVIOUS column's last DRAWN field
    p = stepField(p, -1, 4, mask, 2);
    try t.expectEqual(FieldPos{ .chan = 0, .idx = 1 }, p);

    // NOTE: every step is a channel
    p = .{ .chan = 0, .idx = 0 };
    p = stepField(p, 1, 4, mask, 1);
    try t.expectEqual(FieldPos{ .chan = 1, .idx = 0 }, p);
    p = stepField(p, 1, 4, mask, 1);
    try t.expectEqual(FieldPos{ .chan = 2, .idx = 0 }, p);
    p = stepField(p, -1, 4, mask, 1);
    try t.expectEqual(FieldPos{ .chan = 1, .idx = 0 }, p);

    // a cursor parked on a field that just went away comes back in
    try t.expectEqual(@as(usize, 1), clampIdx(4, .it, 2));
    try t.expectEqual(@as(usize, 0), clampIdx(3, .sd, 1));
    // ... including through a hop
    const h = hopColumn(.{ .chan = 0, .idx = 4 }, 1, 1, 4, mask, 2);
    try t.expectEqual(FieldPos{ .chan = 1, .idx = 1 }, h);
}

test "column hop: Ctrl+arrows (and JAM's arrows) move by CHANNEL" {
    // 4 columns: 0,1 IT, 2,3 SD — the duet shape in miniature
    const mask: u64 = 0b1100;
    var p = FieldPos{ .chan = 0, .idx = 3 }; // IT fx field
    p = hopColumn(p, 1, 1, 4, mask, 0);
    try t.expectEqual(@as(usize, 1), p.chan);
    try t.expectEqual(@as(usize, 3), p.idx); // the field rides along
    // crossing into an SD column clamps the field into its shorter list
    p = .{ .chan = 1, .idx = 4 }; // IT param
    p = hopColumn(p, 1, 1, 4, mask, 0);
    try t.expectEqual(@as(usize, 2), p.chan);
    try t.expectEqual(@as(usize, 3), p.idx); // SD param, the last stop
    // a stride of 2 hops two columns; over the end lands ON the edge
    p = .{ .chan = 0, .idx = 0 };
    p = hopColumn(p, 1, 2, 4, mask, 0);
    try t.expectEqual(@as(usize, 2), p.chan);
    p = hopColumn(p, 1, 2, 4, mask, 0);
    try t.expectEqual(@as(usize, 3), p.chan);
    p = hopColumn(p, 1, 4, 4, mask, 0);
    try t.expectEqual(@as(usize, 3), p.chan); // already there: stays
    // and back down to column 0, never below it
    p = hopColumn(p, -1, 2, 4, mask, 0);
    try t.expectEqual(@as(usize, 1), p.chan);
    p = hopColumn(p, -1, 3, 4, mask, 0);
    try t.expectEqual(@as(usize, 0), p.chan);
    // a zero stride is still a move (the value can never strand you)
    p = hopColumn(p, 1, 0, 4, mask, 0);
    try t.expectEqual(@as(usize, 1), p.chan);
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
    // '`' off, '1' cut, '~' fade, '.' clear — no preview on any of them
    try t.expectEqual(itf.NOTE_OFF, key(&ed, .it, .note, cell, '`', 3, 0).write.cell.note);
    try t.expectEqual(itf.NOTE_CUT, key(&ed, .it, .note, cell, '1', 3, 0).write.cell.note);
    try t.expectEqual(itf.NOTE_FADE, key(&ed, .it, .note, cell, '~', 3, 0).write.cell.note);
    try t.expectEqual(@as(u8, 1), key(&ed, .it, .note, cell, '~', 3, 0).write.advance);
    const cl = key(&ed, .it, .note, cell, '.', 3, 0).write;
    try t.expectEqual(@as(u8, 0), cl.cell.note);
    try t.expectEqual(@as(?u8, null), cl.preview);
    // gap keys fall through to the hotkeys
    try t.expectEqual(Action.pass, key(&ed, .it, .note, cell, 'f', 3, 0));
    try t.expectEqual(Action.pass, key(&ed, .it, .note, cell, 'l', 3, 0));
    try t.expectEqual(Action.pass, key(&ed, .it, .note, cell, ';', 3, 0));
}

test "digit fields shift-type: BOTH ins columns hex (VII.2), vol clamps at 64" {
    var ed = Editor{};
    var cell = itf.Cell{};
    // IT ins: 1 then 3 -> $13; a third digit shifts ($13 -> $32)
    cell = key(&ed, .it, .ins, cell, '1', 3, 0).write.cell;
    cell = key(&ed, .it, .ins, cell, '3', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 0x13), cell.ins);
    cell = key(&ed, .it, .ins, cell, '2', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 0x32), cell.ins);
    // 'a'-'f' are DIGITS here since VII.2 (they used to fall through to
    // the hotkeys — the ONE behavior change the hex flip carries)
    cell = key(&ed, .it, .ins, cell, 'f', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 0x2F), cell.ins);
    // the two digits on screen are the last two typed, exactly like the
    // SD column beside it — and $63 is IT's own 99, typed as itself
    cell = .{};
    cell = key(&ed, .it, .ins, cell, '6', 3, 0).write.cell;
    cell = key(&ed, .it, .ins, cell, '3', 3, 0).write.cell;
    try t.expectEqual(@as(u8, 99), cell.ins);
    // '.' still clears
    try t.expectEqual(@as(u8, 0), key(&ed, .it, .ins, cell, '.', 3, 0).write.cell.ins);
    // a key in neither alphabet still falls through
    try t.expectEqual(Action.pass, key(&ed, .it, .ins, cell, 'z', 3, 0));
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

test "the vol column dials the command that IS there (s43)" {
    var ed = Editor{};
    // v and p take two digits to 64; the letters take one, 0-9
    try t.expectEqual(@as(u8, 64), volMax(.none));
    try t.expectEqual(@as(u8, 64), volMax(.pan));
    try t.expectEqual(@as(u8, 9), volMax(.tone_porta));
    // a picked pan dials as a pan — it does not fall back to a v
    var c = itf.Cell{ .volcmd = .pan, .volparam = 0 };
    c = key(&ed, .it, .vol, c, '3', 3, 0).write.cell;
    c = key(&ed, .it, .vol, c, '2', 3, 0).write.cell;
    try t.expectEqual(itf.VolCmd.pan, c.volcmd);
    try t.expectEqual(@as(u8, 32), c.volparam);
    // a picked command letter takes ONE digit, and keeps its command
    c = .{ .volcmd = .porta_up, .volparam = 0 };
    c = key(&ed, .it, .vol, c, '7', 3, 0).write.cell;
    try t.expectEqual(itf.VolCmd.porta_up, c.volcmd);
    try t.expectEqual(@as(u8, 7), c.volparam);
    c = key(&ed, .it, .vol, c, '2', 3, 0).write.cell; // replaces, never 72
    try t.expectEqual(@as(u8, 2), c.volparam);
    // an EMPTY cell still starts a plain volume (the old road, unmoved)
    c = key(&ed, .it, .vol, .{}, '5', 3, 0).write.cell;
    try t.expectEqual(itf.VolCmd.vol, c.volcmd);
    try t.expectEqual(@as(u8, 5), c.volparam);
    // ... and '.' clears the command whatever it was
    try t.expectEqual(itf.VolCmd.none, key(&ed, .it, .vol, c, '.', 3, 0).write.cell.volcmd);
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

test "swmKey: piano lands SW notes, hex fields shift, val guarded under small-FX" {
    var ed = Editor{};
    var row = swmod.Row{};
    // 'z' at octave 3 = IT 49 = SW $25, stamps W02, previews SW note
    const a = swmKey(&ed, .note, row, 'z', 3, 2);
    try t.expectEqual(@as(u8, 0x25), a.write.row.note);
    try t.expectEqual(@as(u8, 2), a.write.row.ins);
    try t.expectEqual(@as(u8, 0x25), a.write.preview.?);
    try t.expectEqual(@as(u8, 49), ed.last_note); // the LAST memory speaks IT
    // '`' = gate off, '.' clears; both advance
    try t.expectEqual(@as(u8, 0x7E), swmKey(&ed, .note, row, '`', 3, 0).write.row.note);
    row.note = 0x30;
    try t.expectEqual(@as(u8, 0), swmKey(&ed, .note, row, '.', 3, 0).write.row.note);
    // ins hex shifts, masked to 7 bits ('f' TYPES here)
    row = .{};
    row = swmKey(&ed, .ins, row, '3', 3, 0).write.row;
    row = swmKey(&ed, .ins, row, 'f', 3, 0).write.row;
    try t.expectEqual(@as(u8, 0x3F), row.ins); // legato
    // fx: big-FX keeps val typing; crossing small->big resets val
    row = .{};
    row = swmKey(&ed, .fx, row, '0', 3, 0).write.row;
    row = swmKey(&ed, .fx, row, '3', 3, 0).write.row;
    try t.expectEqual(@as(u8, 0x03), row.fx);
    row = swmKey(&ed, .param, row, '4', 3, 0).write.row;
    row = swmKey(&ed, .param, row, '8', 3, 0).write.row;
    try t.expectEqual(@as(u8, 0x48), row.val);
    // shift into small-FX: fx byte holds it natively, no escape
    row = swmKey(&ed, .fx, row, '9', 3, 0).write.row; // $03->$39
    row = swmKey(&ed, .fx, row, 'c', 3, 0).write.row; // $39->$9C small
    try t.expectEqual(@as(u8, 0x9C), row.fx);
    // under a small-FX the param field consumes hex quietly
    const before = row;
    row = swmKey(&ed, .param, row, 'f', 3, 0).write.row;
    try t.expectEqual(before, row);
    // typing back below $20 = big again with a FRESH val
    row = swmKey(&ed, .fx, row, '0', 3, 0).write.row; // $C0 small
    row = swmKey(&ed, .fx, row, '5', 3, 0).write.row; // $05 big
    try t.expectEqual(@as(u8, 0x05), row.fx);
    try t.expectEqual(@as(u8, 0), row.val);
    // gap keys pass everywhere (hotkeys keep working)
    try t.expectEqual(SwAction.pass, swmKey(&ed, .note, row, 'l', 3, 0));
    try t.expectEqual(SwAction.pass, swmKey(&ed, .ins, row, 'x', 3, 0));
}

test "swmTranspose: SW rails, empty-insert from the shared last note, FX immune" {
    var ed = Editor{ .last_note = 49 }; // IT C-4
    var row = swmod.Row{ .note = 0x25 }; // SW C-4
    const up = swmTranspose(&ed, row, 1, 0).?;
    try t.expectEqual(@as(u8, 0x26), up.row.note);
    try t.expectEqual(@as(u8, 50), ed.last_note); // IT space
    // empty inserts from last_note (IT 50 -> SW $26) + delta, stamps
    row = .{};
    const ins = swmTranspose(&ed, row, 12, 3).?;
    try t.expectEqual(@as(u8, 0x32), ins.row.note); // $26 + 12
    try t.expectEqual(@as(u8, 3), ins.row.ins);
    // clamps at SW's top rail (A#8 = $5F)
    row = .{ .note = 0x5F };
    try t.expectEqual(@as(u8, 0x5F), swmTranspose(&ed, row, 12, 0).?.row.note);
    // gate-off is not a pitch and not a value either
    row = .{ .note = 0x7E };
    try t.expectEqual(@as(?SwWrite, null), swmTranspose(&ed, row, 1, 0));
}

// s50: a $6x is not a PITCH but it IS a value, and its amplitude
// nibble is the one number on the grid no keystroke could reach — the
// note column has no hex entry because the piano owns the digits.
test "swmTranspose: SH+L/R dials the vibrato amplitude, clamped at both rails" {
    var ed = Editor{ .last_note = 49 };
    try t.expectEqual(@as(u8, 0x65), swmTranspose(&ed, .{ .note = 0x64 }, 1, 0).?.row.note);
    try t.expectEqual(@as(u8, 0x63), swmTranspose(&ed, .{ .note = 0x64 }, -1, 0).?.row.note);
    // the rails hold, and a nudge that cannot move records NOTHING
    try t.expectEqual(@as(?SwWrite, null), swmTranspose(&ed, .{ .note = 0x6F }, 1, 0));
    try t.expectEqual(@as(?SwWrite, null), swmTranspose(&ed, .{ .note = 0x60 }, -1, 0));
    try t.expectEqual(@as(u8, 0x6E), swmTranspose(&ed, .{ .note = 0x6F }, -1, 0).?.row.note);
    try t.expectEqual(@as(u8, 0x61), swmTranspose(&ed, .{ .note = 0x60 }, 1, 0).?.row.note);
    // the OCTAVE pair means nothing on a nibble — it stays a no-op
    try t.expectEqual(@as(?SwWrite, null), swmTranspose(&ed, .{ .note = 0x64 }, 12, 0));
    try t.expectEqual(@as(?SwWrite, null), swmTranspose(&ed, .{ .note = 0x64 }, -12, 0));
    // it never becomes a note, never stamps, never previews a pitch
    const w = swmTranspose(&ed, .{ .note = 0x64 }, 1, 7).?;
    try t.expectEqual(@as(u8, 0), w.row.ins);
    try t.expectEqual(@as(?u8, null), w.preview);
    try t.expectEqual(@as(u8, 49), ed.last_note); // the LAST memory is untouched
    // ... and the other note-FX bytes are still immune to all four
    for ([_]u8{ 0x78, 0x79, 0x7B, 0x7D, 0x7E }) |n|
        for ([_]i8{ 1, -1, 12, -12 }) |d|
            try t.expectEqual(@as(?SwWrite, null), swmTranspose(&ed, .{ .note = n }, d, 0));
}

test "noteText draws the vibrato amplitude, not a flat vib" {
    var b: [3]u8 = undefined;
    try t.expectEqualStrings("vb0", swmod.noteText(0x60, &b));
    try t.expectEqualStrings("vb5", swmod.noteText(0x65, &b));
    try t.expectEqualStrings("vbA", swmod.noteText(0x6A, &b));
    try t.expectEqualStrings("vbF", swmod.noteText(0x6F, &b));
    // the neighbours are unmoved
    try t.expectEqualStrings("prt", swmod.noteText(0x78, &b));
    try t.expectEqualStrings("===", swmod.noteText(0x7E, &b));
    try t.expectEqualStrings("C-5", swmod.noteText(0x31, &b));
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

test "XIII.e: a SYN cell's vol column is velocity, and only a number" {
    var ed = Editor{};
    const cell = itf.Cell{};

    // digits build the number, decimally, and it rails at 64
    var c = cell;
    for ("40") |ch| {
        c = key(&ed, .syn, .vol, c, ch, 3, 0).write.cell;
    }
    try t.expectEqual(itf.VolCmd.vol, c.volcmd);
    try t.expectEqual(@as(u16, 40), c.volparam);
    // 409 would be past the rail, so the last digit STARTS a new number
    const c2 = key(&ed, .syn, .vol, c, '9', 3, 0).write.cell;
    try t.expectEqual(@as(u16, 9), c2.volparam);

    // IT's nine other volume commands have no meaning on a SYN cell —
    // a slot has no PCM voice to pan or slide — so their letters are
    // not this column's alphabet at all
    for ("vpabcdefgh") |ch| try t.expect(key(&ed, .syn, .vol, c, ch, 3, 0) == .pass);
    // ... and '.' clears it back to no velocity, which IS full velocity
    const cleared = key(&ed, .syn, .vol, c, '.', 3, 0).write.cell;
    try t.expectEqual(itf.VolCmd.none, cleared.volcmd);

    // AND THE SEND LETTERS ARE THE COLUMN'S TOO (XIII.b+ gave the slot
    // a strip; this letter gives it the bytes): the same family past `Z` an
    // IT channel spells, because a SYN cell IS an IT cell.
    const send = itf.Cell{ .fx = itf.DUET_SEND_FX[0], .fxparam = 40 };
    try t.expect(duetSend(.syn, send) != null);
    try t.expectEqual(duetSend(.it, send).?.unit, duetSend(.syn, send).?.unit);
}

test "s181 nudge: only the NOTE field moves the note, on every kind of column" {
    var ed = Editor{};
    const c = itf.Cell{ .note = 49, .ins = 0x05, .volcmd = .vol, .volparam = 32, .fx = 4, .fxparam = 0x20 };
    inline for (.{ ColKind.it, .sd, .syn, .dusk }) |kind| {
        for (fields(kind)) |f| {
            for ([_]Nudge{ .{ .dir = 1 }, .{ .dir = -1 }, .{ .dir = 1, .big = true }, .{ .dir = -1, .big = true } }) |n| {
                const w = nudge(&ed, kind, f, c, n, 0) orelse {
                    // the only silent field here is the effect letter
                    try t.expect(f == .fx and kind != .sd);
                    try t.expect(nudgeWhy(kind, f, c) != null);
                    continue;
                };
                try t.expectEqual(f == .note, w.cell.note != c.note);
                try t.expectEqual(f == .note, w.preview != null);
            }
        }
    }
    // the SWM row, the same law
    const r = swmod.Row{ .note = 0x25, .ins = 0x05, .fx = 0x03, .val = 0x40 };
    for (fields(.sd)) |f| {
        const w = swmNudge(&ed, f, r, .{ .dir = 1 }, 0).?;
        try t.expectEqual(f == .note, w.row.note != r.note);
        try t.expectEqual(f == .note, w.preview != null);
    }
}

test "s181 nudge: 1 and $10 on hex, 1 and 10 on the decimal volume, no wrap" {
    var ed = Editor{};
    const right = Nudge{ .dir = 1 };
    const left = Nudge{ .dir = -1 };
    const up = Nudge{ .dir = 1, .big = true };
    const down = Nudge{ .dir = -1, .big = true };
    const c = itf.Cell{ .ins = 0x05, .volcmd = .vol, .volparam = 32, .fx = 4, .fxparam = 0xF8 };
    try t.expectEqual(@as(u8, 0x06), nudge(&ed, .it, .ins, c, right, 0).?.cell.ins);
    try t.expectEqual(@as(u8, 0x15), nudge(&ed, .it, .ins, c, up, 0).?.cell.ins);
    try t.expectEqual(@as(u8, 33), nudge(&ed, .it, .vol, c, right, 0).?.cell.volparam);
    try t.expectEqual(@as(u8, 42), nudge(&ed, .it, .vol, c, up, 0).?.cell.volparam);
    try t.expectEqual(@as(u8, 0xE8), nudge(&ed, .it, .param, c, down, 0).?.cell.fxparam);
    try t.expectEqual(@as(u8, 0xFF), nudge(&ed, .it, .param, c, up, 0).?.cell.fxparam);
    // at the rail: null, so no record
    const top = itf.Cell{ .ins = 0x7F, .volcmd = .vol, .volparam = 64, .fx = 4, .fxparam = 0xFF };
    try t.expectEqual(@as(?Write, null), nudge(&ed, .sd, .ins, top, right, 0));
    try t.expectEqual(@as(?Write, null), nudge(&ed, .it, .vol, top, up, 0));
    try t.expectEqual(@as(?Write, null), nudge(&ed, .it, .param, top, right, 0));
    // a volume LETTER keeps its letter and its 0-9 rail (s43's volMax)
    const g = itf.Cell{ .volcmd = .tone_porta, .volparam = 7 };
    const gu = nudge(&ed, .it, .vol, g, up, 0).?.cell;
    try t.expectEqual(itf.VolCmd.tone_porta, gu.volcmd);
    try t.expectEqual(@as(u8, 9), gu.volparam);
    // ... and an empty volume starts a plain level, never on the way down
    const v = nudge(&ed, .it, .vol, .{}, up, 0).?.cell;
    try t.expectEqual(itf.VolCmd.vol, v.volcmd);
    try t.expectEqual(@as(u8, 10), v.volparam);
    try t.expectEqual(@as(?Write, null), nudge(&ed, .it, .vol, .{}, left, 0));
}

test "s181 nudge: it never empties a cell, and never starts one downwards" {
    var ed = Editor{};
    const down = Nudge{ .dir = -1, .big = true };
    const left = Nudge{ .dir = -1 };
    // 05 - $10 is 01, not an erased instrument; 01 stays put
    try t.expectEqual(@as(u8, 1), nudge(&ed, .it, .ins, .{ .ins = 5 }, down, 0).?.cell.ins);
    try t.expectEqual(@as(?Write, null), nudge(&ed, .it, .ins, .{ .ins = 1 }, left, 0));
    try t.expectEqual(@as(?Write, null), nudge(&ed, .it, .ins, .{}, left, 0));
    try t.expectEqual(@as(u8, 1), swmNudge(&ed, .fx, .{ .fx = 5, .val = 0x40 }, down, 0).?.row.fx);
    try t.expectEqual(@as(?SwWrite, null), swmNudge(&ed, .ins, .{}, down, 0));
    // a value with no effect in front of it is not a value, and says so
    try t.expectEqual(@as(?Write, null), nudge(&ed, .it, .param, .{}, .{ .dir = 1 }, 0));
    try t.expect(nudgeWhy(.it, .param, .{}) != null);
    try t.expect(swmNudgeWhy(.param, .{}) != null);
}

test "s181 nudge: SID effects cross 1F/20 whole, and step over the escape and the sends" {
    var ed = Editor{};
    const right = Nudge{ .dir = 1 };
    const left = Nudge{ .dir = -1 };
    const up = Nudge{ .dir = 1, .big = true };
    // SD: no step from any plain effect may land on $17-$1B
    var b: u16 = 0;
    while (b <= 0xFF) : (b += 1) {
        const c = if (b < 0x20) itf.Cell{ .fx = @intCast(b), .fxparam = 0x10 } else itf.Cell{ .fx = SMALL_FX_ESCAPE, .fxparam = @intCast(b) };
        if (b >= 0x17 and b <= 0x1B) continue;
        for ([_]Nudge{ right, left, up, .{ .dir = -1, .big = true } }) |n| {
            const w = nudge(&ed, .sd, .fx, c, n, 0) orelse continue;
            const nb = sdFxByte(w.cell);
            try t.expect(nb != 0 and !(nb >= 0x17 and nb <= 0x1B));
            try t.expect(decodeSdFx(w.cell) != .duet);
            // the step really went the way the key points
            try t.expect(if (n.dir > 0) nb > b else nb < b);
        }
    }
    try t.expectEqual(@as(u8, 0x1C), sdFxByte(nudge(&ed, .sd, .fx, .{ .fx = 0x16 }, right, 0).?.cell));
    // small -> big starts the value at 00, as typing it does
    const big = nudge(&ed, .sd, .fx, .{ .fx = SMALL_FX_ESCAPE, .fxparam = 0x20 }, left, 0).?.cell;
    try t.expectEqual(SdFx{ .big = .{ .fx = 0x1F, .val = 0 } }, decodeSdFx(big));
    // the SWM row holds the byte itself
    const r = swmNudge(&ed, .fx, .{ .fx = 0x20, .val = 0x33 }, left, 0).?.row;
    try t.expectEqual(@as(u8, 0x1F), r.fx);
    try t.expectEqual(@as(u8, 0), r.val);
    try t.expectEqual(@as(u8, 0x17), swmNudge(&ed, .fx, .{ .fx = 0x16 }, right, 0).?.row.fx);
    try t.expectEqual(@as(?SwWrite, null), swmNudge(&ed, .param, .{ .fx = 0x76 }, right, 0));
    try t.expect(swmNudgeWhy(.param, .{ .fx = 0x76 }) != null);
}

test "s181 nudge: a send's amount stops at 100 and keeps its unit" {
    var ed = Editor{};
    const up = Nudge{ .dir = 1, .big = true };
    inline for (.{ .{ ColKind.it, fxm.Dialect.it, fxm.IT_SEND_FX }, .{ ColKind.sd, fxm.Dialect.sd, fxm.SD_SEND_FX } }) |k| {
        for (k[2], 0..) |fxb, i| {
            const unit: fxm.Unit = @enumFromInt(i);
            const c = itf.Cell{ .fx = fxb, .fxparam = fxm.sendParam(k[1], unit, 90) };
            const w = nudge(&ed, k[0], .param, c, up, 0).?.cell;
            const d = duetSend(k[0], w).?;
            try t.expectEqual(unit, d.unit);
            try t.expectEqual(@as(u8, 100), d.val);
            try t.expectEqual(@as(?Write, null), nudge(&ed, k[0], .param, w, up, 0));
            // its letter is a letter on the SID column too
            try t.expectEqual(@as(?Write, null), nudge(&ed, k[0], .fx, c, up, 0));
            try t.expect(nudgeWhy(k[0], .fx, c) != null);
        }
    }
}

// ------------------------------------------------- XXXV.3, an effect in one go

/// A column of its own under a cursor: what `main.zig` does with a key, without
/// the song. `sw` = a SID-Wizard track, the fifth kind.
const Typist = struct {
    kind: ColKind,
    sw: bool = false,
    cells: [4]itf.Cell = @splat(.{}),
    rows: [4]swmod.Row = @splat(.{}),
    row: usize = 0,
    field: usize = 0,
    page: u8 = 0,
    trip: Trip = .{},
    ed: Editor = .{},

    fn at(self: *const Typist) Trip.Place {
        return .{ .page = self.page, .row = self.row, .field = self.field };
    }
    fn go(self: *Typist, step: Trip.Step) void {
        switch (step) {
            .stay => {},
            .to_value => self.field += 1,
            .home => self.field -= 1,
        }
    }
    fn types(self: *Typist, keys: []const u8) !void {
        for (keys) |ch| {
            const f = fieldAt(self.kind, self.field);
            const valued = if (self.sw) blk: {
                self.rows[self.row] = swmKey(&self.ed, f, self.rows[self.row], ch, 3, 0).write.row;
                break :blk swFxValued(self.rows[self.row]);
            } else blk: {
                self.cells[self.row] = key(&self.ed, self.kind, f, self.cells[self.row], ch, 3, 0).write.cell;
                break :blk fxValued(self.kind, self.cells[self.row]);
            };
            self.go(self.trip.typed(self.at(), self.kind, f, ch, valued));
        }
    }
    /// The cursor goes there by hand, whatever comes in between.
    fn walk(self: *Typist, row: usize, field: Field) void {
        self.row = row;
        self.field = std.mem.indexOfScalar(Field, fields(self.kind), field).?;
        self.trip.look(self.at());
    }
    fn stands(self: *const Typist, field: Field, fx: u8, val: u8) !void {
        const got: [2]u8 = if (self.sw)
            .{ self.rows[self.row].fx, self.rows[self.row].val }
        else switch (self.kind) {
            .sd => switch (decodeSdFx(self.cells[self.row])) {
                .none => .{ 0, 0 },
                .big => |b| .{ b.fx, b.val },
                .small => |s| .{ s, 0 },
                .duet => |d| .{ 0xF0 + @as(u8, @intFromEnum(d.unit)), d.val },
            },
            else => .{ self.cells[self.row].fx, self.cells[self.row].fxparam },
        };
        try std.testing.expectEqual([2]u8{ fx, val }, got);
        try std.testing.expectEqual(field, fieldAt(self.kind, self.field));
    }
};

fn typists(comptime f: anytype) !void {
    for ([_]Typist{ .{ .kind = .sd }, .{ .kind = .sd, .sw = true } }) |x| {
        var ty = x;
        ty.walk(0, .fx);
        try f.sid(&ty);
    }
    for ([_]ColKind{ .it, .syn, .dusk }) |k| {
        var ty = Typist{ .kind = k };
        ty.walk(0, .fx);
        try f.letter(&ty);
    }
}

test "XXXV.3: 0828 DOWN 0A10, H46 DOWN C00 - an effect in one go, in all five kinds of column" {
    try typists(struct {
        fn sid(ty: *Typist) !void {
            try ty.types("08");
            try ty.stands(.param, 0x08, 0);
            try ty.types("28");
            try ty.stands(.fx, 0x08, 0x28);
            ty.walk(1, .fx);
            try ty.types("0A10");
            try ty.stands(.fx, 0x0A, 0x10);
            try ty.types("1F07"); // over it, at once
            try ty.stands(.fx, 0x1F, 0x07);
            // no value to go to
            ty.walk(2, .fx);
            try ty.types("95");
            try ty.stands(.fx, 0x95, 0);
            try ty.types("D4");
            try ty.stands(.fx, 0xD4, 0);
            try ty.types("0828"); // and one with a value over that
            try ty.stands(.fx, 0x08, 0x28);
            // 00 is no effect
            ty.walk(3, .fx);
            try ty.types("00");
            try ty.stands(.fx, 0, 0);
        }
        fn letter(ty: *Typist) !void {
            try ty.types("H");
            try ty.stands(.param, 8, 0);
            try ty.types("46");
            try ty.stands(.fx, 8, 0x46);
            ty.walk(1, .fx);
            try ty.types("C00");
            try ty.stands(.fx, 3, 0);
            try ty.types("H12"); // over it: two digits replace both
            try ty.stands(.fx, 8, 0x12);
        }
    });
}

test "XXXV.3: a send is an effect with a value, on both sides" {
    var sd = Typist{ .kind = .sd };
    sd.walk(0, .fx);
    try sd.types("1864"); // send A at 100
    try sd.stands(.fx, 0xF0, 100);
}

test "XXXV.3: whoever goes to the value by hand stays on it, and half a number is none" {
    try typists(struct {
        fn sid(ty: *Typist) !void {
            try ty.types("0828");
            ty.walk(0, .param); // RIGHT
            try ty.types("31");
            try ty.stands(.param, 0x08, 0x31);
            try ty.types("4");
            try ty.stands(.param, 0x08, 0x14); // the shift entry it always was
            // half a number, away and back: the next digit is a first one
            ty.walk(1, .fx);
            try ty.types("0");
            ty.walk(2, .fx);
            ty.walk(1, .fx);
            try ty.types("8");
            try ty.stands(.fx, 0x08, 0);
            // half a value, away and back: it was no visit by typing any more
            ty.walk(2, .fx);
            try ty.types("082");
            ty.walk(2, .fx);
            ty.walk(2, .param);
            try ty.types("33");
            try ty.stands(.param, 0x08, 0x33);
        }
        fn letter(ty: *Typist) !void {
            ty.walk(0, .param);
            try ty.types("46");
            try ty.stands(.param, 0, 0x46);
        }
    });
}

test "XXXV.3: what ends the trip" {
    try typists(struct {
        fn sid(ty: *Typist) !void {
            // `.` on the value: it is cleared, and the cursor stays from here on
            try ty.types("082");
            try ty.types(".");
            try ty.stands(.param, 0x08, 0);
            try ty.types("44");
            try ty.stands(.param, 0x08, 0x44);
            // ... and on half a number
            ty.walk(1, .fx);
            try ty.types("0.8");
            try ty.stands(.fx, 0x08, 0);
            try ends(ty, "08");
        }
        fn letter(ty: *Typist) !void {
            try ty.types("H.");
            try ty.stands(.param, 8, 0);
            try ty.types("44");
            try ty.stands(.param, 8, 0x44);
            try ends(ty, "H");
        }
        /// Another row, another page, another pattern, a key that is not its own.
        fn ends(ty: *Typist, fx: []const u8) !void {
            for (0..4) |how| {
                ty.walk(0, .fx);
                try ty.types(fx);
                switch (how) {
                    0 => {
                        ty.walk(1, .param); // DOWN
                        ty.walk(0, .param); // UP
                    },
                    1 => {
                        ty.page = 1;
                        ty.trip.look(ty.at());
                        ty.page = 0;
                        ty.trip.look(ty.at());
                    },
                    2 => ty.trip.look(.{ .pat = 7, .row = ty.row, .field = ty.field }),
                    else => ty.trip = .{}, // an undo, a new song
                }
                try ty.types("12");
                try std.testing.expectEqual(Field.param, fieldAt(ty.kind, ty.field));
            }
            // and none of it: home
            ty.walk(0, .fx);
            try ty.types(fx);
            for (0..100) |_| ty.trip.look(ty.at()); // however long it takes
            try ty.types("12");
            try std.testing.expectEqual(Field.fx, fieldAt(ty.kind, ty.field));
        }
    });
}

test "XXXV.3: an effect taken from the list, then its value" {
    try typists(struct {
        fn sid(ty: *Typist) !void {
            if (ty.sw) ty.rows[0].fx = 0x08 else ty.cells[0].fx = 0x08;
            ty.go(ty.trip.numberDone(ty.at(), true));
            try ty.types("28");
            try ty.stands(.fx, 0x08, 0x28);
            ty.go(ty.trip.numberDone(ty.at(), false)); // $95 has none
            try std.testing.expectEqual(Field.fx, fieldAt(ty.kind, ty.field));
        }
        fn letter(ty: *Typist) !void {
            ty.cells[0].fx = 8;
            ty.go(ty.trip.numberDone(ty.at(), true));
            try ty.types("28");
            try ty.stands(.fx, 8, 0x28);
        }
    });
}

test "XXXV.3: a note, a volume and an instrument number start no trip" {
    var ty = Typist{ .kind = .it };
    for ([_]Field{ .ins, .vol }) |f| {
        ty.walk(0, f);
        try ty.types("0123");
        try std.testing.expectEqual(f, fieldAt(.it, ty.field));
        try std.testing.expectEqual(Trip{}, ty.trip);
    }
}
