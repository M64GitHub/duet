//! SID-Wizard instrument editor core — the field walker, the value
//! router and the structural table ops, as a pure movy-free reducer in
//! the patedit.zig mold: state lives with the caller, effects come back
//! as values, and the unit tests run from the player test root.
//!
//! THE MODEL (m64's session-15 ratification):
//! - FOCUS SHIFT, no mode: the rack keeps the piano (letters jam there),
//!   RIGHT/ENTER moves the cursor INTO the editor — where nothing jams,
//!   so hex, 'g' and the structural keys are all free — and ESC (or LEFT
//!   off the first field) hands focus back.
//! - The cursor walks FIELDS across four panes: the HEADER parameter
//!   grid, then the WF / PULSE / FILTER tables. Left/Right cross pane
//!   boundaries exactly like patedit's stepField crosses channels, so
//!   the arrows alone reach everything and TAB stays the screen cycle.
//! - Numeric fields are SHIFT-ENTRY hex (the IT/patedit way); NIBBLE
//!   fields take one digit; ENTER toggles the flags and cycles the
//!   enums; Shift+arrows nudge (the LSDJ idiom the form kit started).
//! - SPACE is not ours: it plays the TEST NOTE (m64 chose manual
//!   auditioning over retrigger-on-edit) at the jam octave that [ and ]
//!   already move — except on the NAME field, which is text and takes
//!   every printable key, the file dialog's save-mode rule.
//!
//! THE BYTES ARE THE TRUTH. An instrument is self-referential: the two
//! table pointers, the three gate-off pointers and every $FE jump target
//! are INSTRUMENT-BASE-relative offsets (internal_docs/RESEARCH-SIDWIZARD.md —
//! "the 'relative to table' comments in SWM-spec.src are wrong; player
//! is ground truth"). Inserting or deleting a row therefore relocates
//! ALL of them under one rule — every stored pointer at or past the
//! splice moves with it — which is what makes a row insert an edit
//! instead of a silent corruption.
//!
//! LIVE EDITING. The slices this writes into — the S## pool and the
//! SWM's W## bank, BOTH of them (s44: the jam held a copy of the pair
//! and never heard an edit) — are read by the audio thread while the
//! song plays, and that is the point: an edit must be audible on the
//! next note. It is safe because every runtime read goes through
//! `SwInstrument.byte()`, which clamps at MAX_SIZE and returns $FF (=
//! table end) — no pointer the editor can produce is out of bounds.
//! `Patch` tells the caller how much has to land: single-byte edits
//! (the overwhelming majority) are one atomic store, and only the
//! structural ops republish the whole instrument, where the worst case
//! is one frame of the wrong row. That is exactly what a C64 does when
//! SID-Wizard edits an instrument under its own IRQ player.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const swinst = duet.sid.swinst;
const swmod = duet.sid.swmod;
const screens = @import("screens.zig");
const testfiles = duet.sid.testfiles; // tests only

pub const Ins = swinst.SwInstrument;

/// The real format cap: maxinstsize (128) is the whole slot INCLUDING
/// the 8-char name (SWM-spec.src line 12 + packdepack.inc's backwards
/// $FF search), so the body — data bytes plus the size byte that
/// replaces the last terminator — gets 120. The loader is looser (it
/// only guards its own buffer); the EDITOR holds the real line so what
/// we write still loads in SID-Wizard itself.
pub const MAX_BODY: u8 = swinst.MAX_SIZE - swinst.NAME_LEN; // 120
pub const MAX_INST_SIZE: u8 = MAX_BODY - 1; // 119 = data[0..size] + [size]

// ---------------------------------------------------------------- panes

pub const Pane = enum {
    header,
    wf,
    pw,
    flt,

    pub fn label(self: Pane) []const u8 {
        return switch (self) {
            .header => "HEADER",
            .wf => "WF-ARP-DETUNE",
            .pw => "PULSE",
            .flt => "FILTER",
        };
    }
};

pub const TABLES = [_]Pane{ .wf, .pw, .flt };

// --------------------------------------------------------- header fields

pub const HField = enum {
    name,
    ad_a,
    ad_d,
    sr_s,
    sr_r,
    hr_a,
    hr_d,
    hr_s,
    hr_r,
    hr_timer,
    hr_type,
    vib_amp,
    vib_rate,
    vib_delay,
    vib_type,
    octave,
    chord,
    arp_speed,
    ms_pw,
    ms_flt,
    frame1_wf,
    frame1_on,
    reset_pw,
    reset_flt,
    /// THE SLOT'S OWN VERBS on the title row (s37's SAVE, and its
    /// three neighbours since VIII.3b): they act on THIS instrument —
    /// the one whose editor is on screen, no ambiguity about which.
    /// Order matches `screens.SLOT_BTNS_FILE`, which is what the pane
    /// draws, so the arrows walk them in the order they appear.
    clear,
    clear_notes,
    load,
    save,
    /// ... and XVIII.h's [OSC], which acts on the PAGE and not on the
    /// slot: it shows and hides the scope band.
    osc,
};

/// How a field takes input.
const HKind = enum {
    name, // 8-char text: append + backspace, no mode
    nib_hi, // one hex digit replaces the high nibble
    nib_lo, // ... the low nibble
    byte, // shift-entry hex over the whole byte
    bits, // a masked sub-field (HR timer, vibrato type, arp speed)
    flag, // ENTER toggles; the bit reads as the ON state
    flag_inv, // ENTER toggles; the bit reads as the OFF state (reset switches)
    octaves, // a sign and one digit, SID-Wizard's own; semitones in the file
    button, // ENTER fires; no value, no typing (the SAVE button)
};

/// One header field: where it sits in the parameter grid (row/col drive
/// the arrow navigation, exactly like the form kit's widget grid) and
/// which bits of which instrument byte it owns.
const HSlot = struct {
    f: HField,
    row: u8,
    col: u8,
    kind: HKind,
    off: u8 = 0, // instrument data offset
    mask: u8 = 0xFF, // bits owned (bits/flag/flag_inv)
    shift: u3 = 0, // ... and where they sit
    cycle: u8 = 0, // ENTER wraps a `bits` field at this value (0 = mask)
};

const C = swinst;

/// The parameter grid, in reading order. Rows are screen rows; the
/// arrows walk this like any other grid, so nothing needs a TAB.
pub const HEADER = [_]HSlot{
    .{ .f = .name, .row = 0, .col = 0, .kind = .name },
    .{ .f = .clear, .row = 0, .col = 1, .kind = .button },
    .{ .f = .clear_notes, .row = 0, .col = 2, .kind = .button },
    .{ .f = .load, .row = 0, .col = 3, .kind = .button },
    .{ .f = .save, .row = 0, .col = 4, .kind = .button },
    .{ .f = .osc, .row = 0, .col = 5, .kind = .button },

    .{ .f = .ad_a, .row = 1, .col = 0, .kind = .nib_hi, .off = C.OFF_AD },
    .{ .f = .ad_d, .row = 1, .col = 1, .kind = .nib_lo, .off = C.OFF_AD },
    .{ .f = .sr_s, .row = 1, .col = 2, .kind = .nib_hi, .off = C.OFF_SR },
    .{ .f = .sr_r, .row = 1, .col = 3, .kind = .nib_lo, .off = C.OFF_SR },
    .{ .f = .hr_a, .row = 1, .col = 4, .kind = .nib_hi, .off = C.OFF_HR_AD },
    .{ .f = .hr_d, .row = 1, .col = 5, .kind = .nib_lo, .off = C.OFF_HR_AD },
    .{ .f = .hr_s, .row = 1, .col = 6, .kind = .nib_hi, .off = C.OFF_HR_SR },
    .{ .f = .hr_r, .row = 1, .col = 7, .kind = .nib_lo, .off = C.OFF_HR_SR },
    .{ .f = .hr_timer, .row = 1, .col = 8, .kind = .bits, .off = C.OFF_CTRL, .mask = 0x03, .cycle = 3 },
    .{ .f = .hr_type, .row = 1, .col = 9, .kind = .flag, .off = C.OFF_CTRL, .mask = 0x04, .shift = 2 },

    .{ .f = .vib_amp, .row = 2, .col = 0, .kind = .nib_hi, .off = C.OFF_VIB },
    .{ .f = .vib_rate, .row = 2, .col = 1, .kind = .nib_lo, .off = C.OFF_VIB },
    .{ .f = .vib_delay, .row = 2, .col = 2, .kind = .byte, .off = C.OFF_VIB_DELAY },
    .{ .f = .vib_type, .row = 2, .col = 3, .kind = .bits, .off = C.OFF_CTRL, .mask = 0x30, .shift = 4, .cycle = 4 },
    .{ .f = .octave, .row = 2, .col = 4, .kind = .octaves, .off = C.OFF_OCTAVE },
    .{ .f = .chord, .row = 2, .col = 5, .kind = .byte, .off = C.OFF_DEF_CHORD },

    .{ .f = .arp_speed, .row = 3, .col = 0, .kind = .bits, .off = C.OFF_ARP_SPEED, .mask = 0x3F, .cycle = 0x40 },
    .{ .f = .ms_pw, .row = 3, .col = 1, .kind = .flag, .off = C.OFF_ARP_SPEED, .mask = 0x40, .shift = 6 },
    .{ .f = .ms_flt, .row = 3, .col = 2, .kind = .flag, .off = C.OFF_ARP_SPEED, .mask = 0x80, .shift = 7 },

    .{ .f = .frame1_wf, .row = 4, .col = 0, .kind = .byte, .off = C.OFF_FRAME1_WF },
    .{ .f = .frame1_on, .row = 4, .col = 1, .kind = .flag, .off = C.OFF_CTRL, .mask = 0x08, .shift = 3 },
    .{ .f = .reset_pw, .row = 4, .col = 2, .kind = .flag_inv, .off = C.OFF_CTRL, .mask = 0x40, .shift = 6 },
    .{ .f = .reset_flt, .row = 4, .col = 3, .kind = .flag_inv, .off = C.OFF_CTRL, .mask = 0x80, .shift = 7 },
};

pub const HEADER_ROWS: u8 = 5;

/// Which slot verb a header BUTTON field is. The two lists are the same
/// four in the same order — pinned below, so adding a verb to one
/// without the other fails a test rather than drawing the wrong label.
pub fn slotVerbOf(f: HField) screens.SlotBtn {
    return switch (f) {
        .clear => .clear,
        .clear_notes => .clear_notes,
        .load => .load,
        .osc => .osc,
        else => .save,
    };
}

/// The title row's buttons, in the order the arrows walk them.
pub const SLOT_BTN_FIELDS = [_]HField{ .clear, .clear_notes, .load, .save, .osc };

pub fn slotOf(idx: usize) HSlot {
    return HEADER[@min(idx, HEADER.len - 1)];
}

/// s102 — is the cursor ON A TEXT FIELD (the NAME)? The one spot the
/// JAM-mode piano yields: text keeps its whole alphabet in both
/// modes, SPACE included. The table pane speaks hex only.
pub fn onTextField(ed: *const Editor) bool {
    return ed.cur.pane == .header and slotOf(ed.cur.idx).kind == .name;
}

pub fn indexOf(f: HField) usize {
    for (HEADER, 0..) |s, i| {
        if (s.f == f) return i;
    }
    return 0;
}

/// The field's value as the UI shows it (flags: 0/1 with the reset
/// switches already un-inverted; signed fields: the raw byte).
pub fn hvalue(inst: *const Ins, idx: usize) u8 {
    const s = slotOf(idx);
    const b = inst.data[s.off];
    return switch (s.kind) {
        .name => 0,
        .nib_hi => b >> 4,
        .nib_lo => b & 0x0F,
        .byte, .octaves => b,
        .bits => (b & s.mask) >> s.shift,
        .flag => @intFromBool(b & s.mask != 0),
        .flag_inv => @intFromBool(b & s.mask == 0),
        .button => 0,
    };
}

/// Store a UI value back into its bits. Returns the data offset touched
/// (the caller's atomic single-byte publish).
fn hstore(inst: *Ins, idx: usize, v: u8) u8 {
    const s = slotOf(idx);
    const old = inst.data[s.off];
    inst.data[s.off] = switch (s.kind) {
        .name, .button => old,
        .nib_hi => (old & 0x0F) | (v << 4),
        .nib_lo => (old & 0xF0) | (v & 0x0F),
        .byte, .octaves => v,
        .bits => (old & ~s.mask) | (@as(u8, @truncate(@as(u16, v) << s.shift)) & s.mask),
        .flag => if (v != 0) old | s.mask else old & ~s.mask,
        .flag_inv => if (v != 0) old & ~s.mask else old | s.mask,
    };
    return s.off;
}

// ------------------------------------------------------------ the octave

/// SID-Wizard's own limit, one digit.
pub const OCT_MAX = 7;

/// The instrument's shift in whole octaves, as SID-Wizard shows and types it.
/// The file counts semitones; null = no whole octave, which SID-Wizard's editor
/// cannot make and no tune we know has (DUET's own could, before 1.0).
pub fn octavesOf(inst: *const Ins) ?i8 {
    const semis = inst.octaveShift();
    return if (@rem(semis, 12) == 0) @divExact(semis, 12) else null;
}

fn setOctave(inst: *const Ins, semis: i16) Action {
    var out = inst.*;
    out.data[C.OFF_OCTAVE] = @bitCast(@as(i8, @intCast(std.math.clamp(semis, -OCT_MAX * 12, OCT_MAX * 12))));
    return .{ .write = .{ .inst = out, .patch = .{ .byte = .{ .off = C.OFF_OCTAVE, .val = out.data[C.OFF_OCTAVE] } } } };
}

/// The other sign (ENTER, as in SID-Wizard, and '-'). On a 0 it waits for the digit.
fn turnOctave(ed: *Editor, inst: *const Ins, typed: bool) Action {
    const now: i16 = inst.octaveShift();
    ed.minus = (typed or now == 0) and !ed.minus;
    return if (now != 0) setOctave(inst, -now) else .wait;
}

/// One key on OCTAVE. A digit keeps the sign that stands there, a '-' before it
/// makes it negative.
fn octaveKey(ed: *Editor, inst: *const Ins, ch: u8) Action {
    const now: i16 = inst.octaveShift();
    if (ch == '-') return turnOctave(ed, inst, true);
    const down = ed.minus or now < 0;
    ed.minus = false;
    return switch (ch) {
        '+' => setOctave(inst, @intCast(@abs(now))),
        '.' => setOctave(inst, 0),
        '0'...'0' + OCT_MAX => setOctave(inst, @as(i16, ch - '0') * @as(i16, if (down) -12 else 12)),
        '8', '9' => .{ .refuse = "OCTAVE goes from -7 to +7" },
        else => .pass,
    };
}

/// SHIFT and an arrow, whichever: one octave. From between two it goes to the next.
fn stepOctave(inst: *const Ins, delta: i16) Action {
    const now: i16 = inst.octaveShift();
    return setOctave(inst, 12 * if (delta > 0) @divFloor(now, 12) + 1 else -(@divFloor(-now, 12) + 1));
}

// ------------------------------------------------------------ the cursor

/// Where the editor's cursor sits. In the header `idx` indexes HEADER;
/// in a table it is the row (rows.len = the virtual APPEND slot, so an
/// empty table can still be typed into) and `col` the 0..2 byte.
pub const Cursor = struct {
    pane: Pane = .header,
    idx: usize = 0,
    col: usize = 0,
};

/// Editor state the caller owns (hud.State embeds one).
pub const Editor = struct {
    cur: Cursor = .{},
    /// The table pane the cursor last visited — where DOWN out of the
    /// header lands, so walking up and back down returns where you were.
    last_table: Pane = .wf,
    /// Rows scrolled off the top of the table columns.
    scroll: usize = 0,
    /// Where the next NAME character lands. Held here rather than
    /// re-derived from the name, because a trailing space is a real
    /// character while you type ("ZAP 5") and padding once you leave.
    name_len: u8 = 0,
    /// XXXI THE BOTTOM ROW: the cursor stands on the rarer verbs under
    /// the tables ([SHEET] first, `screens.RARE_BTNS`). DOWN off a
    /// table's append row lands here, UP goes back to where it left —
    /// `cur` is untouched while it stands here, so that is free. A flag
    /// and not a `Pane`: every pane switch in this file is a TABLE's
    /// geometry, and a row of buttons has none.
    on_rare: bool = false,
    /// A '-' typed on OCTAVE that waits for its digit: `-3` is typed as it is
    /// printed. Any other key, and leaving the field, forgets it.
    minus: bool = false,
};

/// Re-derive the state that hangs off WHERE the cursor is. Call after
/// any jump the reducer did not make itself (entering the editor,
/// selecting another instrument).
pub fn refocus(ed: *Editor, inst: *const Ins) void {
    ed.minus = false;
    clamp(ed, inst);
    if (ed.cur.pane == .header and slotOf(ed.cur.idx).kind == .name)
        ed.name_len = @intCast(inst.nameTrim().len);
}

// ---------------------------------------------------------- table layout

pub fn tableBase(inst: *const Ins, p: Pane) u8 {
    return switch (p) {
        .header => 0,
        .wf => C.WF_TABLE,
        .pw => inst.data[C.OFF_PW_PTR],
        .flt => inst.data[C.OFF_FLT_PTR],
    };
}

/// Offset of the table's $FF terminator (the filter table's is the byte
/// the size byte replaces on disk — restored at parse).
pub fn tableEnd(inst: *const Ins, p: Pane) u8 {
    return switch (p) {
        .header => 0,
        .wf => inst.data[C.OFF_PW_PTR] -| 1,
        .pw => inst.data[C.OFF_FLT_PTR] -| 1,
        .flt => inst.size,
    };
}

pub fn rowCount(inst: *const Ins, p: Pane) usize {
    if (p == .header) return 0;
    const base = tableBase(inst, p);
    const end = tableEnd(inst, p);
    if (end <= base) return 0;
    return (@as(usize, end) - base) / 3;
}

/// Instrument offset of a table row's first byte.
pub fn rowOffset(inst: *const Ins, p: Pane, row: usize) u8 {
    return @intCast(@as(usize, tableBase(inst, p)) + row * 3);
}

// ------------------------------------------------------------- $FE jumps
//
// A jump STORES an instrument-base offset but READS as a row number.
// SID-Wizard's editor does the conversion in both directions —
// displayer1.inc subtracts `commonsubs.jmtbase` and calls `div3acu`,
// datawriter.inc calls `multi3b` and adds the base back — so `FE 00`
// on its screen is the $10 in the file (m64's arp-major.swi catch).
// We speak rows too: telling the editor which ROW to jump to is the
// only useful question, and every one of the 149 jump rows in the
// 324-instrument corpus is row-aligned, so the two views agree
// exactly. It also explains the manual's "$FE Jump (>$40: itself)":
// that threshold is in THESE units — display row $40 is the raw $D0
// the stock instruments carry to park forever.

pub const JUMP: u8 = 0xFE;
/// A target from here up is the player's "halt here" and not a place.
pub const HALT: u8 = 0x80;

pub fn isJumpRow(inst: *const Ins, p: Pane, row: usize) bool {
    if (p == .header or row >= rowCount(inst, p)) return false;
    return inst.data[rowOffset(inst, p, row)] == JUMP;
}

/// Stored offset -> the row number the editor shows (6502 wrapping,
/// like the sbc/div3 pair it mirrors).
pub fn jumpRow(inst: *const Ins, p: Pane, raw: u8) u8 {
    return (raw -% tableBase(inst, p)) / 3;
}

/// ... and back, for what the user typed.
pub fn jumpRaw(inst: *const Ins, p: Pane, row: u8) u8 {
    return (row *% 3) +% tableBase(inst, p);
}

/// A table's cell as the editor prints it: its byte, and for a jump's
/// target the row it stands for (SID-Wizard shows it the same way; m64's
/// arp-major.swi catch).
pub fn shown(inst: *const Ins, p: Pane, row: usize, col: usize) u8 {
    const v = inst.data[rowOffset(inst, p, row) + col];
    return if (col == 1 and isJumpRow(inst, p, row)) jumpRow(inst, p, v) else v;
}

/// The gate-off pointer byte that belongs to a table.
fn gateoffField(p: Pane) u8 {
    return switch (p) {
        .wf => C.OFF_GATEOFF_WF,
        .pw => C.OFF_GATEOFF_PW,
        else => C.OFF_GATEOFF_FLT,
    };
}

/// Row a released note goes on from in a table, or null when its gate-off
/// pointer is unused (0) or names no place in it. `rowCount` = THE TABLE'S
/// END MARK, and that is a value of its own: the player goes there and
/// stops, and in the WF table every pointer but 0 leaves the gate open
/// (`swvoice.gateOff`), so the note rings on where 0 would release it.
pub fn gateoffRow(inst: *const Ins, p: Pane) ?usize {
    if (p == .header) return null;
    const ptr = inst.data[gateoffField(p)];
    const base = tableBase(inst, p);
    if (ptr == 0 or ptr < base or ptr > tableEnd(inst, p)) return null;
    return (@as(usize, ptr) - base) / 3;
}

// ------------------------------------------------------------ navigation

/// Vertical move. Header rows step through the parameter grid keeping
/// the nearest column; falling off the bottom enters the last-used
/// table, and rising off a table's first row returns to the header.
pub fn moveVert(ed: *Editor, inst: *const Ins, dy: i8) void {
    ed.minus = false;
    const c = &ed.cur;
    if (c.pane == .header) {
        const s = slotOf(c.idx);
        if (dy > 0 and s.row + 1 >= HEADER_ROWS) {
            c.pane = ed.last_table;
            c.idx = 0;
            c.col = @min(c.col, 2);
            return;
        }
        if (dy < 0 and s.row == 0) return;
        const want: u8 = if (dy > 0) s.row + 1 else s.row - 1;
        c.idx = nearestInRow(want, s.col);
        refocus(ed, inst);
        return;
    }
    if (ed.on_rare) {
        // UP walks back onto the table row DOWN left; the floor holds
        if (dy < 0) ed.on_rare = false;
        return;
    }
    // inside a table
    const n = rowCount(inst, c.pane); // n = the virtual append slot
    if (dy < 0) {
        if (c.idx == 0) {
            ed.last_table = c.pane;
            c.pane = .header;
            c.idx = nearestInRow(HEADER_ROWS - 1, @intCast(c.col));
            return;
        }
        c.idx -= 1;
    } else if (c.idx < n) {
        c.idx += 1;
    } else {
        ed.on_rare = true; // past the append row: THE BOTTOM ROW
    }
}

fn nearestInRow(row: u8, col: u8) usize {
    var best: usize = 0;
    var best_d: u16 = 0xFFFF;
    for (HEADER, 0..) |s, i| {
        if (s.row != row) continue;
        const d: u16 = if (s.col > col) s.col - col else col - s.col;
        if (d < best_d) {
            best_d = d;
            best = i;
        }
    }
    return best;
}

/// Horizontal move. In the header it walks the grid row; in the tables
/// it walks the three byte columns and CROSSES into the neighbouring
/// table at the edges — patedit's stepField rule, so the arrows alone
/// reach every field in the instrument.
pub fn moveHoriz(ed: *Editor, inst: *const Ins, dx: i8) void {
    ed.minus = false;
    if (ed.on_rare) return; // one button on the row: nowhere to walk
    const c = &ed.cur;
    if (c.pane == .header) {
        const s = slotOf(c.idx);
        var best: ?usize = null;
        for (HEADER, 0..) |o, i| {
            if (o.row != s.row) continue;
            const right = o.col > s.col;
            if (o.col == s.col or (dx > 0) != right) continue;
            if (best) |b| {
                const closer = if (dx > 0) o.col < HEADER[b].col else o.col > HEADER[b].col;
                if (closer) best = i;
            } else best = i;
        }
        if (best) |b| c.idx = b;
        refocus(ed, inst);
        return;
    }
    if (dx > 0) {
        if (c.col < 2) {
            c.col += 1;
            return;
        }
        if (nextTable(c.pane, 1)) |p| {
            c.pane = p;
            ed.last_table = p;
            c.col = 0;
            c.idx = @min(c.idx, rowCount(inst, p));
        }
    } else {
        if (c.col > 0) {
            c.col -= 1;
            return;
        }
        if (nextTable(c.pane, -1)) |p| {
            c.pane = p;
            ed.last_table = p;
            c.col = 2;
            c.idx = @min(c.idx, rowCount(inst, p));
        }
    }
}

fn nextTable(p: Pane, dir: i8) ?Pane {
    const i: i8 = switch (p) {
        .wf => 0,
        .pw => 1,
        .flt => 2,
        .header => return null,
    };
    const j = i + dir;
    if (j < 0 or j > 2) return null;
    return TABLES[@intCast(j)];
}

/// True when LEFT would leave the editor entirely (the caller hands
/// focus back to the rack — m64's ratified way out, alongside ESC).
pub fn atLeftEdge(ed: *const Editor) bool {
    if (ed.on_rare) return true; // the row's first button is its left edge
    return switch (ed.cur.pane) {
        .header => slotOf(ed.cur.idx).col == 0,
        .wf => ed.cur.col == 0,
        else => false,
    };
}

/// Keep the cursor inside the instrument after a structural change.
pub fn clamp(ed: *Editor, inst: *const Ins) void {
    if (ed.cur.pane == .header) {
        ed.cur.idx = @min(ed.cur.idx, HEADER.len - 1);
        return;
    }
    ed.cur.col = @min(ed.cur.col, 2);
    ed.cur.idx = @min(ed.cur.idx, rowCount(inst, ed.cur.pane));
}

// ------------------------------------------------------------- the edits

/// How much of the instrument the caller has to publish. Single-byte
/// edits are one atomic store into the live pool slot; only structural
/// ops need the whole value (see the module header).
pub const Patch = union(enum) {
    byte: struct { off: u8, val: u8 },
    name,
    whole,
};

pub const Write = struct {
    inst: Ins,
    patch: Patch,
    /// Set when the edit moved rows under the cursor.
    restructured: bool = false,
};

pub const Action = union(enum) {
    pass, // not this field's alphabet — fall through to the hotkeys
    write: Write,
    refuse: []const u8, // with the reason, always
    /// The key is taken and nothing is written yet: a minus that waits.
    wait,
    /// ENTER on one of the title row's SLOT BUTTONS: the CALLER runs
    /// the verb on the instrument this editor stands in (CLEAR and
    /// CLEAR+NOTES are the rack's own two, LOAD/SAVE the `.swi` pair).
    slot: screens.SlotBtn,
    /// ENTER on the header's CHORD field (s39): the caller steps the
    /// cursor into the chord table — the fx-picker idiom, ENTER on
    /// the field that NAMES a thing opens the thing.
    open_chords,
    /// ENTER in a table (s143c, m64: *"such special values should be
    /// pickable"*): the caller opens THE SPECIAL-BYTE PICKER for the
    /// cursor's table — JUMP, END, the chord call, the NOPs — and
    /// commits the pick through `pickSpecial`. ENTER inserted a row
    /// below until then; INS / SH+BKSP still insert above.
    pick_special,
};

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

/// One printable key on the field under the cursor.
pub fn key(ed: *Editor, inst: *const Ins, ch: u8) Action {
    if (ed.on_rare) return .pass; // a button takes no digits
    var out = inst.*;
    const c = ed.cur;
    if (c.pane == .header) {
        const s = slotOf(c.idx);
        switch (s.kind) {
            .name => {
                // text: append until full, BKSP (handled in `command`)
                // deletes. Every printable key belongs to the name —
                // the file dialog's save-mode rule, SPACE included.
                if (ch < 0x20 or ch > 0x7E) return .pass;
                if (ed.name_len >= swinst.NAME_LEN)
                    return .{ .refuse = "the name is full (8 characters)" };
                out.name[ed.name_len] = std.ascii.toUpper(ch);
                ed.name_len += 1;
                var i: usize = ed.name_len;
                while (i < swinst.NAME_LEN) : (i += 1) out.name[i] = ' ';
                return .{ .write = .{ .inst = out, .patch = .name } };
            },
            .octaves => return octaveKey(ed, inst, ch),
            .button => return .pass, // ENTER fires it; no alphabet
            .nib_hi, .nib_lo => {
                const nib = hexNibble(ch) orelse return .pass;
                const off = hstore(&out, c.idx, nib);
                return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
                    .off = off,
                    .val = out.data[off],
                } } } };
            },
            .byte, .bits => {
                if (ch == '.') {
                    const off = hstore(&out, c.idx, 0);
                    return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
                        .off = off,
                        .val = out.data[off],
                    } } } };
                }
                const nib = hexNibble(ch) orelse return .pass;
                const v: u8 = @truncate(@as(u16, hvalue(inst, c.idx)) << 4 | nib);
                const off = hstore(&out, c.idx, v);
                return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
                    .off = off,
                    .val = out.data[off],
                } } } };
            },
            .flag, .flag_inv => {
                // a flag takes 0/1 as well as ENTER, so the digit rows
                // never dead-end on it
                const v: u8 = switch (ch) {
                    '0' => 0,
                    '1' => 1,
                    else => return .pass,
                };
                const off = hstore(&out, c.idx, v);
                return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
                    .off = off,
                    .val = out.data[off],
                } } } };
            },
        }
    }
    // a table cell: shift-entry hex, '.' clears. Typing on the virtual
    // APPEND slot GROWS the table first — the way an empty table gets
    // its first row without reaching for a second key.
    const nib: ?u8 = hexNibble(ch);
    if (ch != '.' and nib == null) return .pass;
    const n = rowCount(inst, c.pane);
    if (c.idx >= n) {
        if (ch == '.') return .pass; // nothing to clear in the void
        var grown = insertRow(inst, c.pane, n) catch |err| return .{ .refuse = reason(err) };
        const off = rowOffset(&grown, c.pane, n) + @as(u8, @intCast(c.col));
        grown.data[off] = nib.?;
        return .{ .write = .{ .inst = grown, .patch = .whole, .restructured = true } };
    }
    const base_off = rowOffset(inst, c.pane, c.idx);
    const off = base_off + @as(u8, @intCast(c.col));
    const jump = inst.data[base_off] == JUMP;
    if (jump and c.col == 2) {
        // SID-Wizard refuses the third column on a jump row (the byte
        // is dead there) — consume it so no hotkey fires instead
        return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
            .off = off,
            .val = out.data[off],
        } } } };
    }
    if (jump and c.col == 1) {
        // the operand is a ROW NUMBER here, in and out
        const row: u8 = if (ch == '.')
            0
        else
            @truncate(@as(u16, jumpRow(inst, c.pane, out.data[off])) << 4 | nib.?);
        out.data[off] = jumpRaw(inst, c.pane, row);
        return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
            .off = off,
            .val = out.data[off],
        } } } };
    }
    out.data[off] = if (ch == '.') 0 else out.data[off] << 4 | nib.?;
    if (c.col == 0 and out.data[off] == JUMP and !jump) {
        // typing $FE INTO the command column zeroes the jump address
        // (datawriter.inc's `lda #0 ... cheatj1`) — a fresh jump points
        // at row 0 instead of inheriting whatever byte sat there
        out.data[base_off + 1] = tableBase(inst, c.pane);
        return .{ .write = .{ .inst = out, .patch = .whole } };
    }
    return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
        .off = off,
        .val = out.data[off],
    } } } };
}

/// The non-printable editor commands.
pub const Cmd = enum {
    activate, // ENTER: toggle a flag / cycle an enum / in a table, pick a special byte
    backspace, // NAME: drop the last character
    insert_row,
    delete_row,
    gate_off, // 'g': mark this row as the table's release entry
};

pub fn command(ed: *Editor, inst: *const Ins, cmd: Cmd) Action {
    // THE BOTTOM ROW: ENTER is its verb, and nothing else here touches
    // the table the cursor came from (INS/BKSP would edit a row unseen)
    if (ed.on_rare) return if (cmd == .activate) .{ .slot = screens.RARE_BTNS[0] } else .pass;
    var out = inst.*;
    const c = ed.cur;
    switch (cmd) {
        .activate => {
            if (c.pane == .header) {
                const s = slotOf(c.idx);
                if (s.f == .chord) return .open_chords; // s39: dive into the table it names
                switch (s.kind) {
                    .button => return .{ .slot = slotVerbOf(s.f) },
                    .octaves => return turnOctave(ed, inst, false),
                    .flag, .flag_inv => {
                        const off = hstore(&out, c.idx, hvalue(inst, c.idx) ^ 1);
                        return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
                            .off = off,
                            .val = out.data[off],
                        } } } };
                    },
                    .bits => {
                        const wrap: u16 = if (s.cycle != 0) s.cycle else @as(u16, s.mask >> s.shift) + 1;
                        const v: u8 = @intCast((@as(u16, hvalue(inst, c.idx)) + 1) % wrap);
                        const off = hstore(&out, c.idx, v);
                        return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
                            .off = off,
                            .val = out.data[off],
                        } } } };
                    },
                    else => return .pass,
                }
            }
            // in a table ENTER PICKS (s143c): the special bytes are a
            // list, not a row — the caller opens it, `pickSpecial` lands it
            return .pick_special;
        },
        .backspace => {
            if (c.pane != .header or slotOf(c.idx).kind != .name) return .pass;
            if (ed.name_len == 0) return .pass;
            ed.name_len -= 1;
            out.name[ed.name_len] = ' ';
            return .{ .write = .{ .inst = out, .patch = .name } };
        },
        .insert_row => {
            if (c.pane == .header) return .pass;
            return insertAt(inst, c.pane, c.idx);
        },
        .delete_row => {
            if (c.pane == .header) return .pass;
            if (c.idx >= rowCount(inst, c.pane)) return .{ .refuse = "no row here to delete" };
            const cut = deleteRow(inst, c.pane, c.idx) catch |err| return .{ .refuse = reason(err) };
            return .{ .write = .{ .inst = cut, .patch = .whole, .restructured = true } };
        },
        .gate_off => {
            if (c.pane == .header) return .pass;
            // the empty row below the last one is the END MARK, a place too
            const fld = gateoffField(c.pane);
            const here = rowOffset(inst, c.pane, @min(c.idx, rowCount(inst, c.pane)));
            // pressing it on the marked row clears the marker
            out.data[fld] = if (inst.data[fld] == here) 0 else here;
            return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
                .off = fld,
                .val = out.data[fld],
            } } } };
        },
    }
}

/// THE SPECIAL-BYTE PICKER's commit (s143c): land `byte` in column
/// `col` of the cursor's row — growing the table first on the append
/// slot, the way a typed digit does — and, for a JUMP, aim it at row 0
/// (what typing $FE does: datawriter.inc's `cheatj1`) and put the
/// cursor on the operand, so the target is the next thing typed. The
/// cursor otherwise lands on the picked byte, so the hint reads it.
pub fn pickSpecial(ed: *Editor, inst: *const Ins, col: u8, byte: u8) Action {
    const c = &ed.cur;
    if (c.pane == .header or col > 2) return .pass;
    const n = rowCount(inst, c.pane);
    var out = inst.*;
    var restructured = false;
    if (c.idx >= n) {
        out = insertRow(inst, c.pane, n) catch |err| return .{ .refuse = reason(err) };
        c.idx = n;
        restructured = true;
    }
    const base_off = rowOffset(&out, c.pane, c.idx);
    out.data[base_off + col] = byte;
    if (col == 0 and byte == JUMP) {
        out.data[base_off + 1] = tableBase(&out, c.pane); // row 0
        c.col = 1; // the operand is what you type next
        return .{ .write = .{ .inst = out, .patch = .whole, .restructured = restructured } };
    }
    c.col = col;
    if (restructured) return .{ .write = .{ .inst = out, .patch = .whole, .restructured = true } };
    return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
        .off = base_off + col,
        .val = byte,
    } } } };
}

fn insertAt(inst: *const Ins, p: Pane, row: usize) Action {
    const grown = insertRow(inst, p, row) catch |err| return .{ .refuse = reason(err) };
    return .{ .write = .{ .inst = grown, .patch = .whole, .restructured = true } };
}

/// Shift+arrow nudge: ±1 / ±16 on bytes, one octave on OCTAVE.
pub fn nudge(ed: *Editor, inst: *const Ins, delta: i16) Action {
    ed.minus = false;
    if (ed.on_rare) return .pass;
    var out = inst.*;
    const c = ed.cur;
    if (c.pane == .header) {
        const s = slotOf(c.idx);
        switch (s.kind) {
            .name, .button => return .pass,
            .octaves => return stepOctave(inst, delta),
            else => {
                const span: i16 = switch (s.kind) {
                    .nib_hi, .nib_lo => 16,
                    .flag, .flag_inv => 2,
                    .bits => @as(i16, s.mask >> s.shift) + 1,
                    else => 256,
                };
                const cur: i16 = hvalue(inst, c.idx);
                const v = @mod(cur + delta, span);
                const off = hstore(&out, c.idx, @intCast(v));
                return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
                    .off = off,
                    .val = out.data[off],
                } } } };
            },
        }
    }
    if (c.idx >= rowCount(inst, c.pane)) return .pass;
    const base_off = rowOffset(inst, c.pane, c.idx);
    const off = base_off + @as(u8, @intCast(c.col));
    if (inst.data[base_off] == JUMP and c.col == 1) {
        // nudge the ROW, not the byte (a row is three of them)
        const row = @mod(@as(i16, jumpRow(inst, c.pane, inst.data[off])) + delta, 256);
        out.data[off] = jumpRaw(inst, c.pane, @intCast(row));
        return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
            .off = off,
            .val = out.data[off],
        } } } };
    }
    const v = @mod(@as(i16, inst.data[off]) + delta, 256);
    out.data[off] = @intCast(v);
    return .{ .write = .{ .inst = out, .patch = .{ .byte = .{
        .off = off,
        .val = out.data[off],
    } } } };
}

// -------------------------------------------------------- structural ops

pub const EditError = error{ InstrumentFull, TableEmpty };

pub fn reason(err: EditError) []const u8 {
    return switch (err) {
        error.InstrumentFull => "instrument is full (120 bytes is the format's own cap)",
        error.TableEmpty => "the table has no rows",
    };
}

/// Splice three zero bytes into a table and RELOCATE every stored
/// pointer at or past the splice: the two table pointers, the three
/// gate-off pointers and every $FE jump target in all three tables.
/// They are all instrument-base offsets, so one rule covers them.
pub fn insertRow(inst: *const Ins, p: Pane, row: usize) EditError!Ins {
    if (p == .header) return error.TableEmpty;
    if (@as(usize, inst.size) + 3 > MAX_INST_SIZE) return error.InstrumentFull;
    const at = rowOffset(inst, p, @min(row, rowCount(inst, p)));

    var out = inst.*;
    // move [at .. size] (the tail INCLUDING the terminator) up by three
    var i: usize = inst.size;
    while (i >= at) : (i -= 1) {
        out.data[i + 3] = inst.data[i];
        if (i == 0) break;
    }
    out.data[at] = 0;
    out.data[at + 1] = 0;
    out.data[at + 2] = 0;
    out.size = inst.size + 3;
    // ... except the spliced table's OWN start, which is a boundary and
    // not a byte: inserting a first row must grow the table downward,
    // not push its base past the row it just gained.
    relocate(&out, at, 3, ownBase(p));
    return out;
}

/// The header byte that holds a table's start offset (WF's is hardwired
/// at $10, so it has none to move).
fn ownBase(p: Pane) ?u8 {
    return switch (p) {
        .pw => C.OFF_PW_PTR,
        .flt => C.OFF_FLT_PTR,
        else => null,
    };
}

/// Remove a row and relocate the same pointer set downwards. A gate-off
/// pointer that named the removed row follows to what took its place; with
/// no row after it, it is cleared (0 = unused). Every other one stays what it
/// was, the END MARK (`gateoffRow`) of this table and of the others too.
pub fn deleteRow(inst: *const Ins, p: Pane, row: usize) EditError!Ins {
    if (p == .header) return error.TableEmpty;
    const n = rowCount(inst, p);
    if (n == 0 or row >= n) return error.TableEmpty;
    const at = rowOffset(inst, p, row);

    var out = inst.*;
    var i: usize = at;
    while (i + 3 <= inst.size) : (i += 1) out.data[i] = inst.data[i + 3];
    out.size = inst.size - 3;
    out.data[out.size] = 0xFF; // the terminator the tail carried down
    var j: usize = @as(usize, out.size) + 1;
    while (j < swinst.MAX_SIZE) : (j += 1) out.data[j] = 0xFF;
    // (a boundary that sat ON the removed row stays put by itself — the
    // clamp in `shift` already parks it there)
    relocate(&out, at, -3, null);
    if (row == n - 1 and gateoffRow(inst, p) == row) out.data[gateoffField(p)] = 0;
    return out;
}

/// A table's row as it travels (XXXIV.3c): its three bytes, and for a jump
/// inside its own table the ROW it goes to in the second one (the end mark is
/// the row after the last) instead of an offset only its own instrument
/// understands. Any other target is `jump = false` and stands as it is.
pub const Row = struct { b: [3]u8 = @splat(0), jump: bool = false };

pub fn rowOf(inst: *const Ins, p: Pane, row: usize) Row {
    var r = Row{ .b = inst.data[rowOffset(inst, p, row)..][0..3].* };
    const to = r.b[1];
    const base = tableBase(inst, p);
    if (r.b[0] != JUMP or to >= HALT or to < base or to > tableEnd(inst, p) or (to - base) % 3 != 0) return r;
    r.b[1] = (to - base) / 3;
    r.jump = true;
    return r;
}

/// How many bytes the instrument would have with `n` rows in that table.
pub fn sizeWith(inst: *const Ins, p: Pane, n: usize) usize {
    return @as(usize, inst.size) - (tableEnd(inst, p) -| tableBase(inst, p)) + 3 * n;
}

/// The WHOLE table replaced, its gate-off with it (`gate`: null = unused, a
/// row, or `rows.len` = the end mark). What stands behind it moves, and every
/// pointer of the other two tables still means the row it meant.
pub fn replaceTable(inst: *const Ins, p: Pane, rows: []const Row, gate: ?u8) EditError!Ins {
    if (p == .header) return error.TableEmpty;
    const size = sizeWith(inst, p, rows.len);
    if (size > MAX_INST_SIZE) return error.InstrumentFull;
    const base = tableBase(inst, p);
    const old_end = tableEnd(inst, p);
    const end: u8 = @intCast(base + 3 * rows.len);

    var out = inst.*;
    out.size = @intCast(size);
    @memset(out.data[base..], 0xFF);
    // the end mark and everything behind it
    @memcpy(out.data[end .. size + 1], inst.data[old_end .. @as(usize, inst.size) + 1]);
    for (rows, 0..) |r, i| {
        const at = base + 3 * i;
        out.data[at..][0..3].* = r.b;
        if (r.jump) out.data[at + 1] = base + 3 * r.b[1];
    }

    // a pointer to the old end mark or behind it moves along; one before the
    // table stays, and so does what was never a place in this instrument
    const Moved = struct {
        from: u8,
        to: u8,
        last: u8,
        fn at(self: @This(), ptr: u8) u8 {
            return if (ptr < self.from or ptr > self.last) ptr else ptr - self.from + self.to;
        }
    };
    const m = Moved{ .from = old_end, .to = end, .last = inst.size };
    if (p == .wf) out.data[C.OFF_PW_PTR] = m.at(inst.data[C.OFF_PW_PTR]);
    if (p != .flt) out.data[C.OFF_FLT_PTR] = m.at(inst.data[C.OFF_FLT_PTR]);
    for (TABLES) |tp| {
        if (tp == p) continue;
        const f = gateoffField(tp);
        if (inst.data[f] != 0) out.data[f] = m.at(inst.data[f]);
        for (0..rowCount(&out, tp)) |r| {
            const o = rowOffset(&out, tp, r);
            if (out.data[o] == JUMP and out.data[o + 1] < HALT) out.data[o + 1] = m.at(out.data[o + 1]);
        }
    }
    out.data[gateoffField(p)] = if (gate) |g| base + 3 * g else 0;
    return out;
}

/// Move every instrument-relative pointer at or past `at` by `by`.
/// Table pointers first — the $FE walk needs the new geometry to find
/// the rows whose targets it is about to fix.
fn relocate(inst: *Ins, at: u8, by: i8, keep: ?u8) void {
    for ([_]u8{ C.OFF_PW_PTR, C.OFF_FLT_PTR }) |f| {
        if (keep == f and inst.data[f] == at) continue;
        inst.data[f] = shift(inst.data[f], at, by);
    }
    for ([_]u8{ C.OFF_GATEOFF_WF, C.OFF_GATEOFF_PW, C.OFF_GATEOFF_FLT }) |f| {
        if (inst.data[f] != 0) inst.data[f] = shift(inst.data[f], at, by);
    }
    for (TABLES) |tp| {
        const base = tableBase(inst, tp);
        const end = tableEnd(inst, tp);
        var off: usize = base;
        while (off + 3 <= end and off + 2 < swinst.MAX_SIZE) : (off += 3) {
            if (inst.data[off] != 0xFE) continue;
            // a halt is not a position — leave it exactly as written
            if (inst.data[off + 1] >= HALT) continue;
            inst.data[off + 1] = shift(inst.data[off + 1], at, by);
        }
    }
}

fn shift(ptr: u8, at: u8, by: i8) u8 {
    if (ptr < at) return ptr;
    if (by < 0 and ptr < at + 3) return at; // inside the removed row
    const v = @as(i16, ptr) + by;
    return @intCast(std.math.clamp(v, 0, 255));
}

/// SID-Wizard's OWN blank instrument — editor.asm `instbuffer`/`defIbas`,
/// the buffer its [NEW] starts from, name and all. Hermit's default is
/// the right blank canvas: one sawtooth WF row, empty pulse and filter
/// tables, hard restart armed.
pub fn blank() Ins {
    // ONE truth: swinst.defaultInstrument is SW's own editor buffer,
    // byte for byte (IV.3 moved it there so the NEW SWM template's W01
    // and the rack's NEW share it) — only the letter case differs: the
    // rack speaks uppercase (session 15).
    var inst = swinst.defaultInstrument();
    inst.name = "SAW-SOLO".*;
    return inst;
}

// -------------------------------------------------------- what it MEANS
//
// The comfort half of the editor (m64's rule: the UI explains itself).
// Every table byte gets a plain-language reading of what the PLAYER
// will do with it, live under the cursor.

/// SID control-register bits, high to low — the WF column's alphabet.
pub const WAVE_BITS = "NPST-RYG"; // noise pulse saw tri | test ring sync gate

pub fn describe(inst: *const Ins, cur: Cursor, buf: []u8) []const u8 {
    if (cur.pane == .header) return describeHeader(inst, cur.idx, buf);
    const n = rowCount(inst, cur.pane);
    if (cur.idx >= n) {
        // the release row can be the end mark, and this is where it is drawn
        if (gateoffRow(inst, cur.pane) == n) return if (cur.pane == .wf)
            "END is the release row: a released note rings on - hex types a row, ENTER picks a special byte"
        else
            "END is the release row: a release stops the table - hex types a row, ENTER picks a special byte";
        return "empty slot - type a hex digit, or ENTER picks a special byte (JUMP, END ...)";
    }
    const off = rowOffset(inst, cur.pane, cur.idx);
    const cmd = inst.data[off];
    const par = inst.data[off + 1];
    const c3 = inst.data[off + 2];
    // on a jump row the other two columns are the TARGET and dead
    // weight — reading the target as an arp value was the same mistake
    // as showing it raw (m64)
    if (cmd == JUMP and cur.col > 0)
        return if (cur.col == 1)
            jumpText(inst, cur.pane, off, par, buf)
        else
            "unused on a jump row (SID-Wizard will not type here either)";
    return switch (cur.pane) {
        .wf => switch (cur.col) {
            0 => describeWf(inst, cur, cmd, buf),
            1 => describeArp(par, buf),
            else => if (c3 == 0xFF)
                "detune: NOP (keeps the previous value)"
            else
                fmt(buf, "detune +{d} (${X:0>2}) added at write-out", .{ c3, c3 }),
        },
        .pw => switch (cur.col) {
            0, 1 => describePw(inst, cur, cmd, par, buf),
            else => describeKbTrack(c3, buf),
        },
        else => switch (cur.col) {
            0, 1 => describeFlt(inst, cur, cmd, par, buf),
            else => describeFltCol3(c3, buf),
        },
    };
}

fn fmt(buf: []u8, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, f, args) catch "";
}

/// A $FE target read back as a row of its own table (or the reason it
/// is not one).
fn jumpText(inst: *const Ins, p: Pane, here: u8, target: u8, buf: []u8) []const u8 {
    if (target == here) return "JUMP to itself: this row holds forever";
    const base = tableBase(inst, p);
    const end = tableEnd(inst, p);
    if (target >= end)
        return fmt(buf, "JUMP past row {X:0>2}: nothing is there, so the table parks (a HOLD)", .{
            jumpRow(inst, p, target),
        });
    if (target < base or (target - base) % 3 != 0)
        return fmt(buf, "JUMP ${X:0>2}: not the start of a row - the table would play out of step", .{target});
    return fmt(buf, "JUMP to row {X:0>2} (stored as ${X:0>2}, the offset the player uses)", .{
        (target - base) / 3, target,
    });
}

fn describeWf(inst: *const Ins, cur: Cursor, v: u8, buf: []u8) []const u8 {
    if (v == 0xFF) return "END: the table parks, waveform and pitch hold";
    if (v == 0xFE)
        return jumpText(inst, .wf, rowOffset(inst, .wf, cur.idx), inst.data[rowOffset(inst, .wf, cur.idx) + 1], buf);
    if (v <= 0x0F)
        return fmt(buf, "WAIT {d}: hold this row {d} calls, no waveform written", .{ v, @as(u16, v) + 1 });
    return fmt(buf, "waveform ${X:0>2} = {s}{s}{s}{s}{s}", .{
        v,
        waveName(v),
        if (v & 0x08 != 0) " +TEST" else "",
        if (v & 0x04 != 0) " +RING" else "",
        if (v & 0x02 != 0) " +SYNC" else "",
        if (v & 0x01 != 0) " +GATE" else " (gate off: the note releases)",
    });
}

/// The oscillator's voice, named the way a musician reads it.
pub fn waveName(v: u8) []const u8 {
    return switch (v & 0xF0) {
        0x10 => "TRIANGLE",
        0x20 => "SAWTOOTH",
        0x30 => "TRI+SAW",
        0x40 => "PULSE",
        0x50 => "TRI+PULSE",
        0x60 => "SAW+PULSE",
        0x70 => "TRI+SAW+PULSE",
        0x80 => "NOISE",
        0x00 => "silent (no waveform bit)",
        else => "combined",
    };
}

fn describeArp(v: u8, buf: []u8) []const u8 {
    var nb: [3]u8 = undefined;
    return switch (v) {
        0 => "arp: base note (no shift)",
        0x01...0x7E => fmt(buf, "arp: +{d} semitones from the pattern note", .{v}),
        0x7F => "arp: RUN THE CHORD (the instrument's default, or the one an FX selected)",
        0x80 => "arp: NOP - keeps the pitch the previous row set",
        0x81...0xDF => fmt(buf, "arp: ABSOLUTE {s} (ignores the pattern note)", .{
            swmod.noteText(v & 0x7F, &nb),
        }),
        else => fmt(buf, "arp: -{d} semitones from the pattern note", .{@as(u16, 256) - v}),
    };
}

fn describePw(inst: *const Ins, cur: Cursor, cmd: u8, par: u8, buf: []u8) []const u8 {
    if (cmd == 0xFF) return "END: the pulse width holds where it stands";
    if (cmd == 0xFE) return jumpText(inst, .pw, rowOffset(inst, .pw, cur.idx), par, buf);
    if (cmd >= 0x80) {
        const hi: u16 = cmd & 0x0F;
        return fmt(buf, "SET pulse width ${X:0>1}{X:0>2} (hi ${X:0>2}, lo ${X:0>2})", .{
            hi, par, cmd & 0x7F, par,
        });
    }
    if (cmd == 0) return "1-tick pause (still loads the keyboard-tracking column)";
    return fmt(buf, "SWEEP: add {d} to the pulse width, {d} times", .{
        @as(i16, @as(i8, @bitCast(par))), cmd,
    });
}

fn describeKbTrack(v: u8, buf: []u8) []const u8 {
    if (v == 0) return "keyboard tracking off";
    if (v < 0x80) return fmt(buf, "keyboard tracking ${X:0>2}: rises with the note", .{v});
    return fmt(buf, "keyboard tracking ${X:0>2}: falls with the note", .{v});
}

/// $D418 band bits, as the player composes them (cmd & $70).
pub fn bandName(cmd: u8) []const u8 {
    return switch (cmd & 0x70) {
        0x00 => "no band",
        0x10 => "LOWPASS",
        0x20 => "BANDPASS",
        0x30 => "LOW+BAND",
        0x40 => "HIGHPASS",
        0x50 => "NOTCH (low+high)",
        0x60 => "BAND+HIGH",
        else => "ALL BANDS",
    };
}

fn describeFlt(inst: *const Ins, cur: Cursor, cmd: u8, par: u8, buf: []u8) []const u8 {
    if (cmd == 0xFF) return "END: cutoff and resonance hold (row 0 = the instrument is UNFILTERED)";
    if (cmd == 0xFE) return jumpText(inst, .flt, rowOffset(inst, .flt, cur.idx), par, buf);
    if (cmd >= 0x80)
        return fmt(buf, "SET {s}, resonance {X:0>1}, cutoff ${X:0>2}", .{
            bandName(cmd), cmd & 0x0F, par,
        });
    if (cmd == 0 and par == 0 and cur.idx == 0)
        return "PASSIVE row 0: the voice is filtered but does not steer the filter";
    if (cmd == 0) return "1-tick pause (still loads the third column)";
    return fmt(buf, "SWEEP: add {d} to the cutoff, {d} times", .{
        @as(i16, @as(i8, @bitCast(par))), cmd,
    });
}

fn describeFltCol3(v: u8, buf: []u8) []const u8 {
    if (v >= 0x80 and v <= 0x8F)
        return fmt(buf, "filter-switch override: route voices {b:0>3} (replaces the whole $D417 nibble)", .{v & 0x0F});
    return describeKbTrack(v, buf);
}

fn describeHeader(inst: *const Ins, idx: usize, buf: []u8) []const u8 {
    const v = hvalue(inst, idx);
    return switch (slotOf(idx).f) {
        .name => "instrument name, 8 characters - ENTER to type it",
        .clear => "CLEAR: blank THIS slot and touch nothing else - every cell keeps the number it types",
        .clear_notes => "CLEAR+NOTES: blank the slot AND wipe every cell that used it - note, volume and effect",
        .load => "LOAD: copy a .swi from disk INTO this slot - the instrument moves in, the file is not linked",
        .save => "SAVE: write a copy of THIS instrument out as a .swi - the slot stays as it is, nothing links to the file",
        .osc => "OSC: the scope band - normal, large, held scale, off - it draws what the keyboard plays (ALT+O does the same)",
        .ad_a => fmt(buf, "ATTACK {X:0>1} - how fast the note reaches full volume", .{v}),
        .ad_d => fmt(buf, "DECAY {X:0>1} - the fall from peak down to the sustain level", .{v}),
        .sr_s => fmt(buf, "SUSTAIN {X:0>1} - the level the note holds while gated (8 = MIDI velocity)", .{v}),
        .sr_r => fmt(buf, "RELEASE {X:0>1} - the fade after gate-off", .{v}),
        .hr_a, .hr_d, .hr_s, .hr_r => "HARD-RESTART ADSR: written during the frames BEFORE the note, to empty the envelope",
        .hr_timer => fmt(buf, "{d} frame(s) of hard restart before the note starts (0 = none)", .{v}),
        .hr_type => if (v == 1)
            "STACCATO hard restart: waveform $18 (test+mute) during the HR frames"
        else
            "NORMAL hard restart: gate cleared, tables keep running",
        .vib_amp => fmt(buf, "vibrato amplitude {X:0>1} (0 = off)", .{v}),
        // SETVIBR loads VIBFREQU = 2*rate and DOVIBRA counts it DOWN, so
        // the nibble is a PERIOD: bigger is a longer cycle, not a quicker
        // one. Rate 0 never reloads the counter at all — every frame takes
        // the subtract branch and the pitch just walks away downwards.
        .vib_rate => if (v == 0)
            "vibrato rate 0 - no cycle: the pitch just drifts down (1 is fastest)"
        else
            fmt(buf, "vibrato rate {X:0>1} - {d} frames per cycle, so LOWER is faster", .{ v, @as(u16, v) * 2 }),
        .vib_delay => if (inst.ctrl().vib_type == 0)
            fmt(buf, "amplitude increment ${X:0>2} - how fast the swing grows (vibrato type INCREASING)", .{v})
        else
            fmt(buf, "vibrato delay ${X:0>2} frames after the note start", .{v}),
        .vib_type => switch (v) {
            0 => "vibrato INCREASING: the swing grows from nothing",
            1 => "vibrato NORMAL: full swing after the delay",
            2 => "vibrato DOWN-oriented: swings below the note",
            else => "vibrato UP-oriented: swings above the note",
        },
        .octave => if (octavesOf(inst)) |n| (if (n == 0)
            "OCTAVE 0: every note as it is written - 1-7 type it, '-' or ENTER turns the sign"
        else
            fmt(buf, "{d} octave{s} {s} - 0-7 type it, '-' or ENTER turns the sign", .{ @abs(n), if (@abs(n) == 1) "" else "s", if (n < 0) "down" else "up" })) else fmt(buf, "{d} semitones {s}, no whole octave - Shift+arrows go to the next one", .{ @abs(inst.octaveShift()), if (inst.octaveShift() < 0) "down" else "up" }),
        .chord => fmt(buf, "default chord {X:0>2} - what arp column $7F runs - ENTER edits the table", .{v}),
        .arp_speed => fmt(buf, "WF-table speed ${X:0>2}: every row is held {d} player call(s)", .{ v, @as(u16, v) + 1 }),
        .ms_pw => "in a multispeed tune, run the PULSE table at the full call rate",
        .ms_flt => "in a multispeed tune, run the FILTER table at the full call rate too",
        .frame1_wf => if (v == 0) "first-frame waveform $00: plays as $09 (gate+test), as in SID-Wizard" else fmt(buf, "first-frame waveform ${X:0>2} ($09 = gate+test, the oscillator-reset trick)", .{v}),
        .frame1_on => if (v == 1)
            "first-frame waveform ON: the byte above is written on the note's own frame"
        else
            "first-frame waveform OFF: the waveform is left alone until the table runs",
        .reset_pw => if (v == 1)
            "pulse table RESTARTS on every note"
        else
            "pulse table KEEPS RUNNING across notes (it restarts only when the row names an instrument)",
        .reset_flt => if (v == 1)
            "filter table RESTARTS on every note"
        else
            "filter table KEEPS RUNNING across notes (it restarts only when the row names an instrument)",
    };
}

// ---------------------------------------------------------------- tests

test "THE SLOT'S BUTTONS: the header's four plus [OSC], in the pane's own order" {
    // the grid and the drawn block must name the same verbs in the
    // same order, or ENTER on `[LOAD]` would fire SAVE
    try t.expectEqual(SLOT_BTN_FIELDS.len, screens.SLOT_BTNS_FILE.len);
    for (SLOT_BTN_FIELDS, screens.SLOT_BTNS_FILE) |f, want|
        try t.expectEqual(want, slotVerbOf(f));
    // they are all BUTTONS on row 0, walked left to right
    var col: u8 = 0;
    for (SLOT_BTN_FIELDS) |f| {
        const sl = HEADER[indexOf(f)];
        try t.expectEqual(HKind.button, sl.kind);
        try t.expectEqual(@as(u8, 0), sl.row);
        try t.expect(sl.col > col);
        col = sl.col;
    }
    // ... and ENTER on one is the verb, not a write
    var ed = Editor{};
    const inst = swinst.defaultInstrument();
    ed.cur = .{ .pane = .header, .idx = indexOf(.clear_notes) };
    const act = command(&ed, &inst, .activate);
    try t.expectEqual(screens.SlotBtn.clear_notes, act.slot);
    // the NAME beside them still takes text, not a verb
    ed.cur.idx = indexOf(.name);
    try t.expect(command(&ed, &inst, .activate) != .slot);
}

test "THE BOTTOM ROW: DOWN past a table's append row lands on [SHEET]" {
    const inst = swinst.defaultInstrument();
    var ed = Editor{};
    ed.cur = .{ .pane = .pw, .idx = rowCount(&inst, .pw), .col = 1 };
    moveVert(&ed, &inst, 1);
    try t.expect(ed.on_rare);
    try t.expectEqual(Pane.pw, ed.cur.pane); // the table cell is kept
    moveVert(&ed, &inst, 1); // the floor holds
    try t.expect(ed.on_rare);
    moveHoriz(&ed, &inst, 1); // one button: RIGHT holds
    try t.expect(ed.on_rare);
    try t.expect(atLeftEdge(&ed)); // ... and LEFT is the way out
    try t.expectEqual(screens.SlotBtn.sheet, command(&ed, &inst, .activate).slot);
    // nothing else on the row reaches the table under it
    try t.expectEqual(Action.pass, command(&ed, &inst, .delete_row));
    try t.expectEqual(Action.pass, command(&ed, &inst, .insert_row));
    try t.expectEqual(Action.pass, key(&ed, &inst, '7'));
    try t.expectEqual(Action.pass, nudge(&ed, &inst, 1));
    moveVert(&ed, &inst, -1);
    try t.expect(!ed.on_rare);
    try t.expectEqual(Pane.pw, ed.cur.pane);
    try t.expectEqual(rowCount(&inst, .pw), ed.cur.idx);
    try t.expectEqual(@as(usize, 1), ed.cur.col);
}

const t = std.testing;

fn loadCorpus(name: []const u8) !Ins {
    var buf: [4096]u8 = undefined;
    const bytes = try std.fs.cwd().readFile(name, &buf);
    return swinst.parseSwiFile(bytes);
}

/// A real tune, whatever its chips.
pub fn loadTune(path: []const u8) !*swmod.SwModule {
    const bytes = try std.fs.cwd().readFileAlloc(t.allocator, path, 1 << 20);
    defer t.allocator.free(bytes);
    return swmod.load(t.allocator, bytes);
}

test "blank(): SID-Wizard's own default instrument parses and re-reads" {
    const b = blank();
    try t.expectEqualStrings("SAW-SOLO", b.nameTrim());
    try t.expectEqual(@as(u8, 0x15), b.size);
    try t.expectEqual(@as(usize, 1), rowCount(&b, .wf));
    try t.expectEqual(@as(usize, 0), rowCount(&b, .pw));
    try t.expectEqual(@as(usize, 0), rowCount(&b, .flt));
    try t.expectEqual(@as(u8, 0x21), b.data[C.WF_TABLE]); // sawtooth + gate
    // and it survives the format's own round trip (body + size byte)
    const body = b.data[0 .. @as(usize, b.size) + 1];
    var copy: [128]u8 = undefined;
    @memcpy(copy[0..body.len], body);
    copy[b.size] = b.size; // the size byte takes the terminator's seat
    const back = try swinst.parseBody(copy[0..body.len], &b.name);
    try t.expectEqual(b.size, back.size);
    try t.expectEqualSlices(u8, b.data[0..b.size], back.data[0..back.size]);
}

test "insert/delete relocate every pointer: table ptrs, gate-offs, $FE targets" {
    var inst = blank();
    // build a WF table with a jump back to row 0, a PW row and a filter
    // row, then mark gate-off rows in all three
    inst = try insertRow(&inst, .wf, 1);
    inst.data[rowOffset(&inst, .wf, 1)] = 0xFE; // jump...
    inst.data[rowOffset(&inst, .wf, 1) + 1] = C.WF_TABLE; // ...to row 0
    inst = try insertRow(&inst, .pw, 0);
    inst = try insertRow(&inst, .flt, 0);
    inst.data[C.OFF_GATEOFF_WF] = rowOffset(&inst, .wf, 1);
    inst.data[C.OFF_GATEOFF_PW] = rowOffset(&inst, .pw, 0);
    inst.data[C.OFF_GATEOFF_FLT] = rowOffset(&inst, .flt, 0);
    const pw0 = inst.data[C.OFF_PW_PTR];
    const flt0 = inst.data[C.OFF_FLT_PTR];

    // insert ABOVE everything: every later pointer moves by three, the
    // jump target (row 0, at the splice) moves with the row it names
    var grown = try insertRow(&inst, .wf, 0);
    try t.expectEqual(pw0 + 3, grown.data[C.OFF_PW_PTR]);
    try t.expectEqual(flt0 + 3, grown.data[C.OFF_FLT_PTR]);
    try t.expectEqual(@as(u8, C.WF_TABLE + 3), grown.data[rowOffset(&grown, .wf, 2) + 1]);
    try t.expectEqual(@as(?usize, 2), gateoffRow(&grown, .wf)); // was row 1
    try t.expectEqual(@as(?usize, 0), gateoffRow(&grown, .pw));
    try t.expectEqual(@as(?usize, 0), gateoffRow(&grown, .flt));
    try t.expectEqual(inst.size + 3, grown.size);
    try t.expectEqual(@as(u8, 0xFF), grown.data[grown.size]); // terminator rode along

    // and deleting it puts everything back, byte for byte
    const shrunk = try deleteRow(&grown, .wf, 0);
    try t.expectEqual(inst.size, shrunk.size);
    try t.expectEqualSlices(
        u8,
        inst.data[0 .. @as(usize, inst.size) + 1],
        shrunk.data[0 .. @as(usize, shrunk.size) + 1],
    );
}

test "INS inserts ABOVE the cursor; ENTER PICKS (s80's catch, s143c's turn)" {
    // the `.insert_row` verb existed since s71 and NOTHING called it —
    // INS and SH+BKSP shipped wired to `.activate`, ENTER's then
    // insert-below. This is the routing pin the wiring never had — and
    // since s143c ENTER in a table opens THE SPECIAL-BYTE PICKER instead
    // of inserting: `.activate` answers `.pick_special`, nothing moves.
    var inst = blank();
    inst.data[C.WF_TABLE] = 0x21; // row 0 wears a value to displace
    var ed = Editor{ .cur = .{ .pane = .wf, .idx = 0, .col = 0 } };
    const above = command(&ed, &inst, .insert_row).write.inst;
    // the marked row slid DOWN: the new row 0 is blank, row 1 keeps $21
    try t.expectEqual(@as(u8, 0), above.data[rowOffset(&above, .wf, 0)]);
    try t.expectEqual(@as(u8, 0x21), above.data[rowOffset(&above, .wf, 1)]);
    try t.expectEqual(Action.pick_special, command(&ed, &inst, .activate));
    ed.cur.idx = 1; // the append slot picks too
    try t.expectEqual(Action.pick_special, command(&ed, &inst, .activate));
}

test "pickSpecial: the byte in ITS column, growth on the append slot, a JUMP aims at row 0 (s143c)" {
    var inst = blank();
    // the WF table's APPEND SLOT: the pick grows a row and lands there
    const n0 = rowCount(&inst, .wf);
    var ed = Editor{ .cur = .{ .pane = .wf, .idx = n0, .col = 0 } };
    const a = pickSpecial(&ed, &inst, 1, 0x7F).write;
    try t.expect(a.restructured);
    inst = a.inst;
    try t.expectEqual(n0 + 1, rowCount(&inst, .wf));
    try t.expectEqual(@as(u8, 0x7F), inst.data[rowOffset(&inst, .wf, n0) + 1]);
    try t.expectEqual(@as(usize, 1), ed.cur.col); // the cursor sits ON the picked byte
    try t.expectEqual(n0, ed.cur.idx);
    // a JUMP on the same row: the operand becomes row 0, the cursor the operand
    ed.cur.col = 2;
    const b = pickSpecial(&ed, &inst, 0, JUMP).write;
    try t.expect(!b.restructured);
    try t.expect(std.meta.activeTag(b.patch) == .whole); // two bytes moved
    inst = b.inst;
    try t.expectEqual(JUMP, inst.data[rowOffset(&inst, .wf, n0)]);
    try t.expectEqual(tableBase(&inst, .wf), inst.data[rowOffset(&inst, .wf, n0) + 1]);
    try t.expectEqual(@as(usize, 1), ed.cur.col);
    // the detune NOP in the third column of an existing row: one byte
    ed.cur.col = 0;
    const c = pickSpecial(&ed, &inst, 2, 0xFF).write;
    try t.expectEqual(@as(u8, 0xFF), c.patch.byte.val);
    try t.expectEqual(@as(u8, 0xFF), c.inst.data[rowOffset(&c.inst, .wf, n0) + 2]);
    try t.expectEqual(@as(usize, 2), ed.cur.col);
    // the filter table's switch override, picked from ITS append slot
    const nf = rowCount(&inst, .flt);
    ed.cur = .{ .pane = .flt, .idx = nf, .col = 0 };
    const d = pickSpecial(&ed, &inst, 2, 0x87).write;
    try t.expect(d.restructured);
    try t.expectEqual(@as(u8, 0x87), d.inst.data[rowOffset(&d.inst, .flt, nf) + 2]);
    // the header picks nothing
    ed.cur = .{};
    try t.expectEqual(Action.pass, pickSpecial(&ed, &inst, 0, 0xFF));
}

test "insert refuses at the format's cap, delete refuses an empty table" {
    var inst = blank();
    // 119 is the real ceiling: 120 body bytes minus the terminator
    while (@as(usize, inst.size) + 3 <= MAX_INST_SIZE) inst = try insertRow(&inst, .wf, 0);
    try t.expect(inst.size + 3 > MAX_INST_SIZE);
    try t.expectError(error.InstrumentFull, insertRow(&inst, .wf, 0));
    var empty = blank();
    try t.expectError(error.TableEmpty, deleteRow(&empty, .pw, 0));
    // a $FE halt target ($80+) is a convention, not a position: untouched
    empty.data[C.WF_TABLE] = 0xFE;
    empty.data[C.WF_TABLE + 1] = 0x80;
    const moved = try insertRow(&empty, .wf, 0);
    try t.expectEqual(@as(u8, 0x80), moved.data[rowOffset(&moved, .wf, 1) + 1]);
}

test "the walker crosses panes with the arrows alone" {
    var ed = Editor{};
    const inst = blank();
    try t.expectEqual(HField.name, slotOf(ed.cur.idx).f);
    moveVert(&ed, &inst, 1);
    try t.expectEqual(HField.ad_a, slotOf(ed.cur.idx).f);
    moveHoriz(&ed, &inst, 1);
    try t.expectEqual(HField.ad_d, slotOf(ed.cur.idx).f);
    // down the parameter grid and off the bottom lands in the WF table
    for (0..4) |_| moveVert(&ed, &inst, 1);
    try t.expectEqual(Pane.wf, ed.cur.pane);
    try t.expectEqual(@as(usize, 0), ed.cur.idx);
    // right off the WF table's last column crosses into PULSE
    for (0..3) |_| moveHoriz(&ed, &inst, 1);
    try t.expectEqual(Pane.pw, ed.cur.pane);
    try t.expectEqual(@as(usize, 0), ed.cur.col);
    for (0..3) |_| moveHoriz(&ed, &inst, 1);
    try t.expectEqual(Pane.flt, ed.cur.pane);
    // ... and clamps at the far edge
    for (0..4) |_| moveHoriz(&ed, &inst, 1);
    try t.expectEqual(Pane.flt, ed.cur.pane);
    try t.expectEqual(@as(usize, 2), ed.cur.col);
    // up from a table's first row returns to the parameter grid
    ed.cur = .{ .pane = .wf, .idx = 0, .col = 0 };
    moveVert(&ed, &inst, -1);
    try t.expectEqual(Pane.header, ed.cur.pane);
    try t.expectEqual(@as(u8, HEADER_ROWS - 1), slotOf(ed.cur.idx).row);
    // LEFT off the first column is the way out to the rack
    ed.cur = .{ .pane = .wf, .idx = 0, .col = 0 };
    try t.expect(atLeftEdge(&ed));
    ed.cur.col = 1;
    try t.expect(!atLeftEdge(&ed));
}

test "OCTAVE is a sign and one digit, whole octaves whatever the key" {
    var ed = Editor{};
    ed.cur = .{ .pane = .header, .idx = indexOf(.octave) };
    const Run = struct {
        fn go(e: *Editor, from: i8, keys: []const u8) i8 {
            var i = blank();
            i.data[C.OFF_OCTAVE] = @bitCast(from);
            refocus(e, &i); // a fresh visit: nothing waits
            for (keys) |ch| {
                const a = switch (ch) {
                    '>' => nudge(e, &i, 1),
                    '<' => nudge(e, &i, -1),
                    '^' => nudge(e, &i, 16),
                    'v' => nudge(e, &i, -16),
                    '\r' => command(e, &i, .activate),
                    else => key(e, &i, ch),
                };
                if (a == .write) i = a.write.inst;
            }
            return i.octaveShift();
        }
    };
    const cases = [_]struct { i8, []const u8, i8 }{
        .{ 0, "2", 24 },    .{ 0, "-3", -36 },   .{ 0, "3-", -36 },  .{ -24, "-3", -36 }, .{ 24, "-3", -36 },
        .{ -24, "3", -36 }, .{ -24, "\r3", 36 }, .{ 0, "\r3", -36 }, .{ 36, "\r", -36 },  .{ -36, "+", 36 },
        .{ -36, "0", 0 },   .{ -36, ".", 0 },    .{ 0, "8", 0 },     .{ 0, "9", 0 },      .{ 0, "--2", 24 },
        .{ 0, ">", 12 },    .{ 0, "<", -12 },    .{ 0, "^", 12 },    .{ 0, "v", -12 },    .{ 0, ">>>>>>>>>", 84 },
        .{ 2, ">", 12 },    .{ 2, "<", 0 },      .{ -13, ">", -12 }, .{ -13, "<", -24 },  .{ 0, "<<<<<<<<<", -84 },
    };
    for (cases) |c| {
        errdefer std.debug.print("from {d}, keys '{s}'\n", .{ c[0], c[1] });
        try t.expectEqual(c[2], Run.go(&ed, c[0], c[1]));
    }
    // a minus that waited is gone with the field
    var i = blank();
    try t.expectEqual(Action.wait, key(&ed, &i, '-'));
    moveHoriz(&ed, &i, 1);
    ed.cur.idx = indexOf(.octave);
    i = key(&ed, &i, '1').write.inst;
    try t.expectEqual(@as(?i8, 1), octavesOf(&i));
    i.data[C.OFF_OCTAVE] = 2;
    try t.expectEqual(@as(?i8, null), octavesOf(&i));
    try t.expectEqual(Action.pass, key(&ed, &i, 'x'));
}

test "header fields: nibbles take one digit, bytes shift, ENTER cycles" {
    var ed = Editor{};
    var inst = blank();
    // ATTACK nibble: 'c' replaces the high nibble of $03 alone
    ed.cur = .{ .pane = .header, .idx = indexOf(.ad_a) };
    const a = key(&ed, &inst, 'c').write;
    try t.expectEqual(@as(u8, 0xC0), a.inst.data[C.OFF_AD]);
    try t.expectEqual(@as(u8, C.OFF_AD), a.patch.byte.off); // one atomic store
    inst = a.inst;
    ed.cur.idx = indexOf(.ad_d);
    inst = key(&ed, &inst, '5').write.inst;
    try t.expectEqual(@as(u8, 0xC5), inst.data[C.OFF_AD]);
    // vibrato delay is a whole byte: shift-entry
    ed.cur.idx = indexOf(.vib_delay);
    inst = key(&ed, &inst, '4').write.inst;
    inst = key(&ed, &inst, 'e').write.inst;
    try t.expectEqual(@as(u8, 0x4E), inst.data[C.OFF_VIB_DELAY]);
    // ENTER cycles the vibrato type through its two bits, in place
    ed.cur.idx = indexOf(.vib_type);
    try t.expectEqual(@as(u8, 1), hvalue(&inst, ed.cur.idx));
    inst = command(&ed, &inst, .activate).write.inst;
    try t.expectEqual(@as(u8, 2), hvalue(&inst, ed.cur.idx));
    // ... and never disturbs its byte-mates (HR timer + frame-1 flag)
    try t.expectEqual(@as(u2, 2), inst.ctrl().hr_timer);
    try t.expectEqual(@as(u1, 1), inst.ctrl().frame1_wf);
    // the reset switches read INVERTED: bit clear = "resets on note"
    ed.cur.idx = indexOf(.reset_pw);
    try t.expectEqual(@as(u8, 1), hvalue(&inst, ed.cur.idx));
    inst = command(&ed, &inst, .activate).write.inst;
    try t.expectEqual(@as(u8, 0), hvalue(&inst, ed.cur.idx));
    try t.expectEqual(@as(u1, 1), inst.ctrl().pw_no_reset);
    // arp speed is six bits; its multispeed neighbours survive
    ed.cur.idx = indexOf(.ms_flt);
    inst = command(&ed, &inst, .activate).write.inst;
    ed.cur.idx = indexOf(.arp_speed);
    inst = key(&ed, &inst, '5').write.inst;
    try t.expectEqual(@as(u8, 5), inst.arpSpeed());
    try t.expect(inst.fltMultispeed());
    // ENTER on the CHORD field opens the chord table (s39) — the
    // fx-picker idiom; the field still shift-types hex like any byte
    ed.cur.idx = indexOf(.chord);
    try t.expectEqual(Action.open_chords, command(&ed, &inst, .activate));
    inst = key(&ed, &inst, '2').write.inst; // saw-solo's default 01 shifts
    try t.expectEqual(@as(u8, 0x12), inst.data[C.OFF_DEF_CHORD]);
}

test "the name field is text: it takes every printable key, BKSP deletes" {
    var ed = Editor{};
    var inst = blank();
    ed.cur = .{ .pane = .header, .idx = indexOf(.name) };
    refocus(&ed, &inst);
    for (0..8) |_| inst = command(&ed, &inst, .backspace).write.inst;
    try t.expectEqualStrings("", inst.nameTrim());
    for ("zap 5") |ch| inst = key(&ed, &inst, ch).write.inst;
    try t.expectEqualStrings("ZAP 5", inst.nameTrim()); // SPACE types here
    inst = command(&ed, &inst, .backspace).write.inst;
    try t.expectEqualStrings("ZAP", inst.nameTrim()); // a trailing space is padding again
    // ... but it was TYPED, so the next letter still lands after it —
    // which is the whole reason the edit position is state and not a trim
    for ("ABCD") |ch| inst = key(&ed, &inst, ch).write.inst;
    try t.expectEqualStrings("ZAP ABCD", inst.nameTrim());
    // and the ninth character is refused, not silently truncated
    try t.expect(std.meta.activeTag(key(&ed, &inst, 'X')) == .refuse);
}

test "table cells: typing on the append slot grows the table" {
    var ed = Editor{};
    var inst = blank();
    ed.cur = .{ .pane = .pw, .idx = 0, .col = 0 };
    try t.expectEqual(@as(usize, 0), rowCount(&inst, .pw));
    const grown = key(&ed, &inst, '8').write;
    try t.expect(grown.restructured);
    try t.expect(std.meta.activeTag(grown.patch) == .whole);
    inst = grown.inst;
    try t.expectEqual(@as(usize, 1), rowCount(&inst, .pw));
    try t.expectEqual(@as(u8, 0x08), inst.data[rowOffset(&inst, .pw, 0)]);
    // and the second digit shifts in as a plain single-byte edit
    const w = key(&ed, &inst, '8').write;
    try t.expect(!w.restructured);
    try t.expectEqual(@as(u8, 0x88), w.patch.byte.val);
    inst = w.inst;
    // '.' clears the byte; on the empty slot it has nothing to do
    inst = key(&ed, &inst, '.').write.inst;
    try t.expectEqual(@as(u8, 0), inst.data[rowOffset(&inst, .pw, 0)]);
    ed.cur.idx = 1;
    try t.expectEqual(Action.pass, key(&ed, &inst, '.'));
    // the filter table still sits right after the grown pulse table
    try t.expectEqual(@as(u8, 0xFF), inst.data[tableEnd(&inst, .pw)]);
    try t.expectEqual(@as(usize, 0), rowCount(&inst, .flt));
}

// m64's arp-major.swi catch: SID-Wizard shows that instrument's jump
// as `FE 00`, and the file holds $10 — the WF table's own base. Its
// editor divides by three and subtracts the base to display, and
// multiplies back to store (displayer1.inc / datawriter.inc), because
// the only useful question is WHICH ROW.
test "a $FE operand reads and writes as a ROW, not the offset it stores" {
    var ed = Editor{};
    var buf: [160]u8 = undefined;
    var inst = try loadCorpus("tests/corpus/sid-wizard/arp-major.swi");
    const off = rowOffset(&inst, .wf, 4);
    try t.expectEqual(JUMP, inst.data[off]);
    try t.expectEqual(@as(u8, 0x10), inst.data[off + 1]); // the raw byte
    try t.expectEqual(@as(u8, 0x00), jumpRow(&inst, .wf, 0x10)); // ... reads as row 0
    try t.expect(isJumpRow(&inst, .wf, 4));

    // typing "02" lands row 2 = base + 6, digit by digit
    ed.cur = .{ .pane = .wf, .idx = 4, .col = 1 };
    inst = key(&ed, &inst, '0').write.inst;
    inst = key(&ed, &inst, '2').write.inst;
    try t.expectEqual(@as(u8, C.WF_TABLE + 6), inst.data[off + 1]);
    try t.expectEqual(@as(u8, 2), jumpRow(&inst, .wf, inst.data[off + 1]));
    try t.expect(std.mem.indexOf(u8, describe(&inst, ed.cur, &buf), "JUMP to row 02") != null);

    // the nudge moves by ROWS (three bytes at a time)
    inst = nudge(&ed, &inst, 1).write.inst;
    try t.expectEqual(@as(u8, C.WF_TABLE + 9), inst.data[off + 1]);
    inst = nudge(&ed, &inst, -1).write.inst;
    try t.expectEqual(@as(u8, C.WF_TABLE + 6), inst.data[off + 1]);

    // the third column is dead on a jump row: consumed, never written
    ed.cur.col = 2;
    const before = inst;
    inst = key(&ed, &inst, 'f').write.inst;
    try t.expectEqualSlices(u8, &before.data, &inst.data);
    try t.expect(std.mem.indexOf(u8, describe(&inst, ed.cur, &buf), "unused") != null);

    // and typing $FE into a fresh row points it at row 0, not at the
    // byte that happened to be sitting there (datawriter.inc's rule)
    ed.cur = .{ .pane = .wf, .idx = 1, .col = 0 };
    inst.data[rowOffset(&inst, .wf, 1) + 1] = 0x77;
    inst = key(&ed, &inst, 'f').write.inst;
    inst = key(&ed, &inst, 'e').write.inst;
    const r1 = rowOffset(&inst, .wf, 1);
    try t.expectEqual(JUMP, inst.data[r1]);
    try t.expectEqual(@as(u8, C.WF_TABLE), inst.data[r1 + 1]);
    try t.expectEqual(@as(u8, 0), jumpRow(&inst, .wf, inst.data[r1 + 1]));
}

/// How many jump rows a set has. If the display could not reproduce the stored
/// byte of one, typing near it would corrupt it.
fn jumpsReadBack(set: testfiles.Set) !usize {
    var walk = try set.open(t.allocator);
    defer walk.close();
    var jumps: usize = 0;
    while (try walk.next()) |f| {
        defer t.allocator.free(f.bytes);
        const inst = try swinst.parseSwiFile(f.bytes);
        for (TABLES) |p| {
            for (0..rowCount(&inst, p)) |r| {
                if (!isJumpRow(&inst, p, r)) continue;
                const raw = inst.data[rowOffset(&inst, p, r) + 1];
                try t.expectEqual(raw, jumpRaw(&inst, p, jumpRow(&inst, p, raw)));
                jumps += 1;
            }
        }
    }
    return jumps;
}

test "every jump of m64's instruments and the named ones is row-aligned, so the row view is lossless" {
    for ([_]testfiles.Set{ testfiles.M64_INS, testfiles.NAMED_INS }) |set| _ = try jumpsReadBack(set);
}

test "every jump of SID-Wizard's 324 instruments is row-aligned: 149 $FE rows" {
    try t.expectEqual(@as(usize, 149), try jumpsReadBack(testfiles.ALL_INS));
}

test "'g' marks and unmarks the gate-off row of its own table" {
    var ed = Editor{};
    var inst = blank();
    inst = try insertRow(&inst, .wf, 1);
    ed.cur = .{ .pane = .wf, .idx = 1, .col = 0 };
    try t.expectEqual(@as(?usize, null), gateoffRow(&inst, .wf));
    inst = command(&ed, &inst, .gate_off).write.inst;
    try t.expectEqual(@as(?usize, 1), gateoffRow(&inst, .wf));
    inst = command(&ed, &inst, .gate_off).write.inst; // again = clear
    try t.expectEqual(@as(u8, 0), inst.data[C.OFF_GATEOFF_WF]);
    // deleting the marked row drops a marker that would dangle
    inst = command(&ed, &inst, .gate_off).write.inst;
    const cut = try deleteRow(&inst, .wf, 1);
    try t.expectEqual(@as(u8, 0), cut.data[C.OFF_GATEOFF_WF]);
    // the empty row below the last one is the end mark, also of a table
    // without any row
    for ([_]Pane{ .wf, .pw }) |p| {
        ed.cur = .{ .pane = p, .idx = rowCount(&inst, p), .col = 0 };
        var x = command(&ed, &inst, .gate_off).write.inst;
        try t.expectEqual(@as(?usize, rowCount(&inst, p)), gateoffRow(&x, p));
        try t.expectEqual(tableEnd(&inst, p), x.data[gateoffField(p)]);
        x = command(&ed, &x, .gate_off).write.inst; // again = clear
        try t.expectEqual(@as(u8, 0), x.data[gateoffField(p)]);
    }
    // refusals carry the reason
    ed.cur = .{ .pane = .pw, .idx = 0, .col = 0 };
    try t.expect(std.meta.activeTag(command(&ed, &inst, .delete_row)) == .refuse);
}

test "a gate-off on the END MARK is a value of its own, and every edit keeps it (XXXIV.3c)" {
    const sm = try loadTune("tests/corpus/swm/euphoria.swm");
    defer sm.deinit();
    const inst = &sm.instruments[7]; // W08 CUTE MEL
    try t.expectEqualStrings("CUTE MEL", inst.nameTrim());
    const rows = rowCount(inst, .wf);
    try t.expectEqual(@as(u8, 0x13), inst.data[C.OFF_GATEOFF_WF]);
    try t.expectEqual(tableEnd(inst, .wf), inst.data[C.OFF_GATEOFF_WF]);
    try t.expectEqual(@as(?usize, rows), gateoffRow(inst, .wf));
    var buf: [160]u8 = undefined;
    try t.expect(std.mem.indexOf(u8, describe(inst, .{ .pane = .wf, .idx = rows }, &buf), "rings on") != null);

    // any one row of any table deleted, or one put in anywhere: the end mark
    // is still the end mark, in the byte and not only on the screen
    for (TABLES) |p| for (0..rowCount(inst, p) + 1) |r| {
        const in = try insertRow(inst, p, r);
        try t.expectEqual(tableEnd(&in, .wf), in.data[C.OFF_GATEOFF_WF]);
        const back = try deleteRow(&in, p, r);
        try t.expectEqualDeep(inst.*, back);
        if (r == rowCount(inst, p)) continue;
        const cut = try deleteRow(inst, p, r);
        try t.expectEqual(tableEnd(&cut, .wf), cut.data[C.OFF_GATEOFF_WF]);
    };
    // the first digit on the append slot, a value, a picked byte
    var ed = Editor{ .cur = .{ .pane = .wf, .idx = rows, .col = 0 } };
    const typed = key(&ed, inst, '4').write.inst;
    try t.expectEqual(@as(?usize, rows + 1), gateoffRow(&typed, .wf));
    const picked = pickSpecial(&ed, &typed, 0, JUMP).write.inst;
    try t.expectEqual(@as(?usize, rows + 1), gateoffRow(&picked, .wf));

    // a table emptied row by row keeps one on its end mark; one on its LAST
    // row goes with that row, and one before it moves on to the next
    var x = blank();
    for (0..3) |_| x = try insertRow(&x, .flt, 0);
    x.data[C.OFF_GATEOFF_FLT] = tableEnd(&x, .flt);
    for (0..3) |_| x = try deleteRow(&x, .flt, 0);
    try t.expectEqual(@as(?usize, 0), gateoffRow(&x, .flt)); // empty, and on the end mark
    try t.expectEqual(x.size, x.data[C.OFF_GATEOFF_FLT]);
    for (0..2) |_| x = try insertRow(&x, .flt, 0);
    x.data[C.OFF_GATEOFF_FLT] = rowOffset(&x, .flt, 0);
    x = try deleteRow(&x, .flt, 0);
    try t.expectEqual(@as(?usize, 0), gateoffRow(&x, .flt)); // the row that followed
    x = try deleteRow(&x, .flt, 0);
    try t.expectEqual(@as(u8, 0), x.data[C.OFF_GATEOFF_FLT]);
}

test "the gate-offs of SID-Wizard's 70 tunes: 86 are used, 21 of them stand on the end mark" {
    var walk = try testfiles.ALL_TUNES.open(t.allocator);
    defer walk.close();
    var used: usize = 0;
    var ends: usize = 0;
    while (try walk.next()) |f| {
        defer t.allocator.free(f.bytes);
        const tune = try swmod.load(t.allocator, f.bytes);
        defer tune.deinit();
        for (tune.instruments[0..tune.instrumentCount()]) |*i| for (TABLES) |p| {
            if (i.data[gateoffField(p)] == 0) continue;
            used += 1;
            ends += @intFromBool(gateoffRow(i, p).? == rowCount(i, p));
        };
    }
    try t.expectEqual(@as(usize, 86), used);
    try t.expectEqual(@as(usize, 21), ends);
}

test "describe(): the hint line reads the bytes back as sentences" {
    var buf: [160]u8 = undefined;
    var inst = try loadCorpus("tests/corpus/sid-wizard/bass-drum.swi");
    // WF row 0 is $81 $D4: noise + gate, absolute pitch
    try t.expect(std.mem.indexOf(u8, describe(&inst, .{ .pane = .wf, .idx = 0, .col = 0 }, &buf), "NOISE") != null);
    const arp = describe(&inst, .{ .pane = .wf, .idx = 0, .col = 1 }, &buf);
    try t.expect(std.mem.indexOf(u8, arp, "ABSOLUTE") != null);
    try t.expect(std.mem.indexOf(u8, arp, "B-7") != null); // $D4 & $7F = $54
    // pulse row 0 sets the width
    try t.expect(std.mem.indexOf(u8, describe(&inst, .{ .pane = .pw, .idx = 0, .col = 0 }, &buf), "SET pulse width") != null);
    // a relative arp and a chord call
    inst.data[rowOffset(&inst, .wf, 0) + 1] = 0x0C;
    try t.expect(std.mem.indexOf(u8, describe(&inst, .{ .pane = .wf, .idx = 0, .col = 1 }, &buf), "+12 semitones") != null);
    inst.data[rowOffset(&inst, .wf, 0) + 1] = 0x7F;
    try t.expect(std.mem.indexOf(u8, describe(&inst, .{ .pane = .wf, .idx = 0, .col = 1 }, &buf), "CHORD") != null);
    inst.data[rowOffset(&inst, .wf, 0) + 1] = 0xFE;
    try t.expect(std.mem.indexOf(u8, describe(&inst, .{ .pane = .wf, .idx = 0, .col = 1 }, &buf), "-2 semitones") != null);
    // a jump reads back as the row it lands on
    inst.data[rowOffset(&inst, .wf, 1)] = 0xFE;
    inst.data[rowOffset(&inst, .wf, 1) + 1] = C.WF_TABLE;
    try t.expect(std.mem.indexOf(u8, describe(&inst, .{ .pane = .wf, .idx = 1, .col = 0 }, &buf), "JUMP to row 00") != null);
    // the empty slot says what to do
    try t.expect(std.mem.indexOf(u8, describe(&inst, .{ .pane = .flt, .idx = 99, .col = 0 }, &buf), "ENTER") != null);
    // and the header explains itself too
    try t.expect(std.mem.indexOf(u8, describe(&inst, .{ .pane = .header, .idx = indexOf(.sr_s) }, &buf), "SUSTAIN") != null);
    // the vibrato rate is a PERIOD (VIBFREQU = 2*rate), so the hint has to
    // say LOWER is faster and name the cycle it counts — it said the
    // opposite until m64 heard it against SID-Wizard
    inst.data[C.OFF_VIB] = 0x86; // amplitude 8, rate 6
    const vr = describe(&inst, .{ .pane = .header, .idx = indexOf(.vib_rate) }, &buf);
    try t.expect(std.mem.indexOf(u8, vr, "12 frames per cycle") != null);
    try t.expect(std.mem.indexOf(u8, vr, "LOWER is faster") != null);
    inst.data[C.OFF_VIB] = 0x80; // rate 0 is no cycle at all, not the fastest
    try t.expect(std.mem.indexOf(u8, describe(&inst, .{ .pane = .header, .idx = indexOf(.vib_rate) }, &buf), "drifts down") != null);
}

// The point of the whole session: an edit must be AUDIBLE. This runs
// the reducer's output through the real jam voice and reads the SID
// registers back — the byte typed into the table is the byte the chip
// receives, and it lands by the single-store path the audio thread can
// only ever see as old-or-new.
test "an edit reaches the chip: the byte the reducer writes IS what plays" {
    const swjam = duet.sid.swjam;
    const Fake = struct {
        regs: [32]u8 = @splat(0),
        pub fn write(self: *@This(), sid: usize, addr: u8, v: u8) void {
            _ = sid;
            if (addr < 32) self.regs[addr] = v;
        }
    };
    var ed = Editor{};
    var pool = [_]Ins{blank()};
    var jam = swjam.SwJam{ .pool = &pool };
    var fe = Fake{};

    // (jam notes round-robin the three voices, so each note below is
    // read from its own register block: 0, 7, 14)
    jam.pushNoteOn(0x30, 0);
    for (0..8) |_| jam.frame(&fe);
    try t.expectEqual(@as(u8, 0x21), fe.regs[4]); // sawtooth + gate
    try t.expectEqual(@as(u8, 0x00), fe.regs[5]); // AD straight off the header
    try t.expectEqual(@as(u8, 0xF4), fe.regs[6]); // SR

    // type "41" into WF row 0 while the voice is live — each keystroke
    // is ONE byte, published exactly the way the UI thread publishes it
    ed.cur = .{ .pane = .wf, .idx = 0, .col = 0 };
    for ("41") |ch| {
        const w = key(&ed, &pool[0], ch).write;
        try t.expect(!w.restructured);
        pool[0].data[w.patch.byte.off] = w.patch.byte.val;
    }
    jam.pushNoteOn(0x33, 0);
    for (0..8) |_| jam.frame(&fe);
    try t.expectEqual(@as(u8, 0x41), fe.regs[7 + 4]); // PULSE + gate, live

    // and a header nibble: ATTACK F reaches $D405's high nibble
    ed.cur = .{ .pane = .header, .idx = indexOf(.ad_a) };
    const w = key(&ed, &pool[0], 'f').write;
    pool[0].data[w.patch.byte.off] = w.patch.byte.val;
    jam.pushNoteOn(0x35, 0);
    for (0..8) |_| jam.frame(&fe);
    try t.expectEqual(@as(u8, 0xF0), fe.regs[14 + 5]);
}

fn everyRowHasAHint(set: testfiles.Set) !void {
    var walk = try set.open(t.allocator);
    defer walk.close();
    var hint: [160]u8 = undefined;
    while (try walk.next()) |f| {
        defer t.allocator.free(f.bytes);
        const inst = try swinst.parseSwiFile(f.bytes);
        // the editor's row geometry must agree with the loader's walk
        try t.expectEqual(inst.wfTable().len, rowCount(&inst, .wf));
        try t.expectEqual(inst.pwTable().len, rowCount(&inst, .pw));
        try t.expectEqual(inst.fltTable().len, rowCount(&inst, .flt));
        for (TABLES) |p| {
            var r: usize = 0;
            while (r <= rowCount(&inst, p)) : (r += 1) {
                for (0..3) |col| _ = describe(&inst, .{ .pane = p, .idx = r, .col = col }, &hint);
            }
        }
        for (0..HEADER.len) |i| _ = describe(&inst, .{ .pane = .header, .idx = i }, &hint);
    }
}

test "corpus: the walker and the hint line survive m64's instruments and the named ones" {
    for ([_]testfiles.Set{ testfiles.M64_INS, testfiles.NAMED_INS }) |set| try everyRowHasAHint(set);
}

test "corpus: the walker and the hint line survive all 324 instruments" {
    try everyRowHasAHint(testfiles.ALL_INS);
}

test "s102: onTextField — the NAME yields to text, the header values and tables do not" {
    var ed = Editor{};
    ed.cur = .{ .pane = .header, .idx = indexOf(.name) };
    try t.expect(onTextField(&ed));
    ed.cur.idx = indexOf(.ad_a); // a nibble pair: the piano may take it
    try t.expect(!onTextField(&ed));
    ed.cur = .{ .pane = .wf, .idx = indexOf(.name) };
    try t.expect(!onTextField(&ed)); // the tables speak hex only
}

// ------------------------------------- the writer meets the editor (XXI.c)
//
// Moved here from sid/swiwriter.zig: the writer's corpus round trip
// stays with the writer, but THESE two feed it the editor's own
// instruments — and a test body that imports the editor is a library
// file importing the app, which the module boundary forbids.

test "the editor's own instruments survive the round trip too" {
    const gpa = t.allocator;
    const swiwriter = duet.sid.swiwriter;
    // SID-Wizard's blank instrument, grown a row in every table — the
    // shape a brand-new .swi actually has when it reaches disk
    var inst = blank();
    inst = try insertRow(&inst, .wf, 1);
    inst = try insertRow(&inst, .pw, 0);
    inst = try insertRow(&inst, .flt, 0);
    inst.name = "NEWSOUND".*;

    const bytes = try swiwriter.write(gpa, &inst);
    defer gpa.free(bytes);
    try t.expectEqualSlices(u8, &swiwriter.LOAD_ADDR, bytes[0..2]);
    const back = try swinst.parseSwiFile(bytes);
    try t.expectEqual(inst.size, back.size);
    try t.expectEqualSlices(
        u8,
        inst.data[0 .. @as(usize, inst.size) + 1],
        back.data[0 .. @as(usize, back.size) + 1],
    );
    try t.expectEqualStrings("NEWSOUND", back.nameTrim());
    try t.expectEqual(@as(usize, 2), rowCount(&back, .wf));
    try t.expectEqual(@as(usize, 1), rowCount(&back, .pw));
    try t.expectEqual(@as(usize, 1), rowCount(&back, .flt));
}

test "refusals: an oversized body and broken pointers, each by name" {
    const gpa = t.allocator;
    const swiwriter = duet.sid.swiwriter;
    var big = blank();
    while (@as(usize, big.size) + 3 <= MAX_INST_SIZE)
        big = try insertRow(&big, .wf, 0);
    // the editor stops exactly at the line the writer would refuse
    const ok = try swiwriter.write(gpa, &big);
    gpa.free(ok);
    big.size += 3; // ... forced past it
    try t.expectError(swiwriter.Error.InstrumentTooBig, swiwriter.write(gpa, &big));

    var bent = blank();
    bent.data[swinst.OFF_FLT_PTR] = bent.data[swinst.OFF_PW_PTR]; // flt <= pw
    try t.expectError(swiwriter.Error.BadTablePointers, swiwriter.write(gpa, &bent));
}
