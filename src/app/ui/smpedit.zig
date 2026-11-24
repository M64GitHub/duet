//! IT sample editor core — the property walker, the value router and
//! the loop tools, as a pure movy-free reducer in swiedit.zig's mold:
//! state lives with the caller, effects come back as values, and the
//! unit tests run from the player test root.
//!
//! THE SAME MODEL AS THE SWI EDITOR (m64's session-15 ratification,
//! applied to PCM):
//! - FOCUS SHIFT, no mode: the rack keeps the piano, RIGHT/ENTER moves
//!   the cursor INTO the sample — where nothing jams, so digits, 'z' and
//!   SPACE are all free — and ESC (or LEFT off the first field) hands
//!   focus back.
//! - The cursor walks a PARAMETER GRID; arrows alone reach every field,
//!   so TAB stays the screen cycle.
//! - SPACE plays a TEST NOTE at the jam octave; Shift+SPACE is silence.
//! - A HINT LINE under the grid reads the value under the cursor back as
//!   a sentence. Where the SWI editor decodes hex, this one does
//!   ARITHMETIC the ear cares about: frames as seconds, a loop as its
//!   length, and — the reason loops click — how far the waveform JUMPS
//!   at the splice, with the nearest zero crossing named.
//!
//! WHAT IS DIFFERENT FROM THE INSTRUMENT SIDE. An .swi is a byte array
//! that points at itself, so its editor is mostly about relocation. A
//! sample is a struct of plain scalars beside an immutable block of PCM:
//! nothing here is self-referential, nothing moves, and THE DATA IS NEVER
//! TOUCHED (m64's call: properties and loops first, destructive ops get
//! their own pass). So the effects are simply "store this scalar", and
//! the pointers that matter — loop and sustain windows — are guarded at
//! the READ end, in Player.activeLoop, which refuses any window that is
//! not strictly inside the sample. That is this editor's version of
//! SwInstrument.byte(): no value the editor can produce can make the
//! audio thread read out of bounds, so edits land LIVE while the song
//! plays, which is the whole point of editing a loop by ear.
//!
//! DECIMAL, NOT HEX. Frames, Hz and 0-64 volumes are decimal everywhere
//! a tracker shows them, so entry is decimal too: the first digit typed
//! on a field REPLACES the value and the rest append (the spreadsheet
//! rule — a shift-entry that only ever appends can never leave a big
//! number once you type into it), BKSP drops a digit, '.' clears.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const itf = duet.it.format;
const screens = @import("screens.zig");

pub const Smp = itf.Sample;

/// IT's sample-name field is 26 bytes and every tracker leaves the last
/// one as the terminator, so 25 characters is what you can type.
pub const NAME_MAX: usize = 25;

/// A sane ceiling for C5 speed. IT stores u32; nothing musical goes near
/// this, and it keeps the pitch math away from its own overflow.
pub const MAX_C5: u32 = 999_999;

// ---------------------------------------------------------------- fields

pub const Field = enum {
    name,
    /// THE SLOT'S OWN VERBS on the title row (VIII.3b, m64's ask:
    /// *"the user chooses a sample by number and THERE can do: CLEAR,
    /// LOAD SAMPLE, SAVE"*; M40 adds [EDIT] — the data-ops popup).
    /// Order matches `screens.SLOT_BTNS_SMP`, which is what the pane
    /// draws.
    b_clear,
    b_clear_notes,
    b_load,
    b_save,
    b_edit,
    /// ... and XVIII.h's [OSC], which acts on the PAGE and not on the
    /// slot: it shows and hides the scope band.
    b_osc,

    c5speed,
    vol,
    global_vol,
    pan_on,
    pan,

    loop_mode,
    loop_begin,
    loop_end,

    sus_mode,
    sus_begin,
    sus_end,

    vib_type,
    vib_depth,
    vib_speed,
    vib_sweep,

    /// XXXI THE BOTTOM ROW: the rarer verbs under the grid (m64's
    /// ruling 7) — [SHEET] first. Order matches `screens.RARE_BTNS`.
    b_sheet,
};

/// How a field takes input.
pub const Kind = enum {
    name, // 25-char text: append + backspace, no mode
    button, // ENTER fires; no value, no typing (the slot's verbs)
    num, // decimal, own maximum
    frames, // a POSITION in the sample: max = length, 'z' snaps, coarse ±256
    hz, // C5 speed: the coarse nudge is a SEMITONE, not a number
    cycle, // ENTER walks the states; a digit picks one
    flag, // ENTER toggles; 0/1 type
};

/// One field: where it sits in the grid (row/col drive the arrows,
/// exactly like swiedit's HEADER and the form kit's widget grid), how it
/// takes input, and what bounds it.
pub const Slot = struct {
    f: Field,
    row: u8,
    col: u8,
    kind: Kind,
    max: u32 = 0, // .num ceiling (.frames uses the sample length)
    states: u8 = 0, // .cycle state count
};

/// The parameter grid, in reading order.
pub const FIELDS = [_]Slot{
    .{ .f = .name, .row = 0, .col = 0, .kind = .name },
    .{ .f = .b_clear, .row = 0, .col = 1, .kind = .button },
    .{ .f = .b_clear_notes, .row = 0, .col = 2, .kind = .button },
    .{ .f = .b_load, .row = 0, .col = 3, .kind = .button },
    .{ .f = .b_save, .row = 0, .col = 4, .kind = .button },
    .{ .f = .b_edit, .row = 0, .col = 5, .kind = .button },
    .{ .f = .b_osc, .row = 0, .col = 6, .kind = .button },

    .{ .f = .c5speed, .row = 1, .col = 0, .kind = .hz },
    .{ .f = .vol, .row = 1, .col = 1, .kind = .num, .max = 64 },
    .{ .f = .global_vol, .row = 1, .col = 2, .kind = .num, .max = 64 },
    .{ .f = .pan_on, .row = 1, .col = 3, .kind = .flag },
    .{ .f = .pan, .row = 1, .col = 4, .kind = .num, .max = 64 },

    .{ .f = .loop_mode, .row = 2, .col = 0, .kind = .cycle, .states = 3 },
    .{ .f = .loop_begin, .row = 2, .col = 1, .kind = .frames },
    .{ .f = .loop_end, .row = 2, .col = 2, .kind = .frames },

    .{ .f = .sus_mode, .row = 3, .col = 0, .kind = .cycle, .states = 3 },
    .{ .f = .sus_begin, .row = 3, .col = 1, .kind = .frames },
    .{ .f = .sus_end, .row = 3, .col = 2, .kind = .frames },

    .{ .f = .vib_type, .row = 4, .col = 0, .kind = .cycle, .states = 4 },
    .{ .f = .vib_depth, .row = 4, .col = 1, .kind = .num, .max = 64 },
    .{ .f = .vib_speed, .row = 4, .col = 2, .kind = .num, .max = 64 },
    .{ .f = .vib_sweep, .row = 4, .col = 3, .kind = .num, .max = 255 },

    .{ .f = .b_sheet, .row = 5, .col = 0, .kind = .button },
};

pub const ROWS: u8 = 6;

pub fn slotOf(idx: usize) Slot {
    return FIELDS[@min(idx, FIELDS.len - 1)];
}

/// s102 — is the cursor ON A TEXT FIELD (the NAME)? The one spot the
/// JAM-mode piano yields: text keeps its whole alphabet in both
/// modes, SPACE included.
pub fn onTextField(ed: *const Editor) bool {
    return slotOf(ed.cur.idx).kind == .name;
}

pub fn indexOf(f: Field) usize {
    for (FIELDS, 0..) |s, i| {
        if (s.f == f) return i;
    }
    return 0;
}

// ----------------------------------------------------------- the cursor

pub const Cursor = struct { idx: usize = 0 };

/// Editor state the caller owns (hud.State embeds one).
pub const Editor = struct {
    cur: Cursor = .{},
    /// Where the next NAME character lands (a trailing space is a real
    /// character while you type, padding once you leave — swiedit's rule).
    name_len: u8 = 0,
    /// True while digits are still building ONE number on this field.
    /// Any move clears it, so the next digit starts fresh instead of
    /// appending to a five-figure frame count.
    typing: bool = false,
    /// How many digits that number has. BKSP takes one away, and
    /// reaching ZERO means THE BOX IS EMPTY — it draws blank and the
    /// next digit starts a new number (m64's catch: deleting down to a
    /// single leftover digit used to strand it there forever, because
    /// every further keystroke appended behind it).
    digits: u8 = 0,
};

/// The box is focused, in an entry session, and holds nothing — the
/// state that must LOOK empty, or BKSP feels broken.
pub fn entryEmpty(ed: *const Editor) bool {
    return ed.typing and ed.digits == 0 and slotOf(ed.cur.idx).kind != .name;
}

fn digitCount(v: u32) u8 {
    var n: u8 = 1;
    var x = v;
    while (x >= 10) : (x /= 10) n += 1;
    return n;
}

/// Re-derive what hangs off WHERE the cursor is. Call after any jump the
/// reducer did not make itself (entering the editor, selecting another
/// sample).
pub fn refocus(ed: *Editor, smp: *const Smp) void {
    ed.cur.idx = @min(ed.cur.idx, FIELDS.len - 1);
    ed.typing = false;
    ed.digits = 0;
    if (slotOf(ed.cur.idx).kind == .name)
        ed.name_len = @intCast(@min(smp.name.len, NAME_MAX));
}

// ------------------------------------------------------------ the values

pub fn value(smp: *const Smp, f: Field) u32 {
    return switch (f) {
        .name, .b_clear, .b_clear_notes, .b_load, .b_save, .b_edit, .b_osc, .b_sheet => 0,
        .c5speed => smp.c5speed,
        .vol => smp.vol,
        .global_vol => smp.global_vol,
        .pan_on => @intFromBool(smp.default_pan & 0x80 != 0),
        .pan => @min(@as(u32, smp.default_pan & 0x7F), 64),
        .loop_mode => if (!smp.flags.loop) 0 else if (smp.flags.pingpong) @as(u32, 2) else 1,
        .loop_begin => smp.loop_begin,
        .loop_end => smp.loop_end,
        .sus_mode => if (!smp.flags.sustain) 0 else if (smp.flags.pingpong_sus) @as(u32, 2) else 1,
        .sus_begin => smp.sus_begin,
        .sus_end => smp.sus_end,
        .vib_type => smp.vib_type,
        .vib_depth => smp.vib_depth,
        .vib_speed => smp.vib_speed,
        .vib_sweep => smp.vib_rate,
    };
}

/// The value under the cursor, whatever field that is.
pub fn cursorValue(smp: *const Smp, ed: *const Editor) u32 {
    return value(smp, slotOf(ed.cur.idx).f);
}

/// Write ONE field into the live sample, clamped to what the format and
/// the mixer can hold. This is the only place a sample changes, and it
/// is a single scalar store — the audio thread reads either the old
/// value or the new one, never a torn pair (the loop WINDOW can still be
/// mid-update for one frame, which is exactly what activeLoop's guard is
/// for).
pub fn store(smp: *Smp, f: Field, v: u32) void {
    const len = smp.length;
    switch (f) {
        .name, .b_clear, .b_clear_notes, .b_load, .b_save, .b_edit, .b_osc, .b_sheet => {},
        .c5speed => smp.c5speed = std.math.clamp(v, 1, MAX_C5),
        .vol => smp.vol = @intCast(@min(v, 64)),
        .global_vol => smp.global_vol = @intCast(@min(v, 64)),
        .pan_on => smp.default_pan = (smp.default_pan & 0x7F) | (if (v != 0) @as(u8, 0x80) else 0),
        .pan => smp.default_pan = (smp.default_pan & 0x80) | @as(u8, @intCast(@min(v, 64))),
        .loop_mode => {
            smp.flags.pingpong = v == 2;
            smp.flags.loop = v != 0;
        },
        .loop_begin => smp.loop_begin = @min(v, len),
        .loop_end => smp.loop_end = @min(v, len),
        .sus_mode => {
            smp.flags.pingpong_sus = v == 2;
            smp.flags.sustain = v != 0;
        },
        .sus_begin => smp.sus_begin = @min(v, len),
        .sus_end => smp.sus_end = @min(v, len),
        .vib_type => smp.vib_type = @intCast(@min(v, 3)),
        .vib_depth => smp.vib_depth = @intCast(@min(v, 64)),
        .vib_speed => smp.vib_speed = @intCast(@min(v, 64)),
        .vib_sweep => smp.vib_rate = @intCast(@min(v, 255)),
    }
}

/// The field's ceiling (a position field is bounded by the PCM itself).
pub fn maxOf(smp: *const Smp, s: Slot) u32 {
    return switch (s.kind) {
        .name, .button => 0,
        .num => s.max,
        .frames => smp.length,
        .hz => MAX_C5,
        .cycle => if (s.states > 0) s.states - 1 else 1,
        .flag => 1,
    };
}

// ------------------------------------------------------------ navigation

pub fn moveVert(ed: *Editor, smp: *const Smp, dy: i8) void {
    const s = slotOf(ed.cur.idx);
    if (dy > 0 and s.row + 1 >= ROWS) return;
    if (dy < 0 and s.row == 0) return;
    ed.cur.idx = nearestInRow(if (dy > 0) s.row + 1 else s.row - 1, s.col);
    refocus(ed, smp);
}

pub fn moveHoriz(ed: *Editor, smp: *const Smp, dx: i8) void {
    const s = slotOf(ed.cur.idx);
    var best: ?usize = null;
    for (FIELDS, 0..) |o, i| {
        if (o.row != s.row) continue;
        const right = o.col > s.col;
        if (o.col == s.col or (dx > 0) != right) continue;
        if (best) |b| {
            const closer = if (dx > 0) o.col < FIELDS[b].col else o.col > FIELDS[b].col;
            if (closer) best = i;
        } else best = i;
    }
    if (best) |b| ed.cur.idx = b;
    refocus(ed, smp);
}

fn nearestInRow(row: u8, col: u8) usize {
    var best: usize = 0;
    var best_d: u16 = 0xFFFF;
    for (FIELDS, 0..) |s, i| {
        if (s.row != row) continue;
        const d: u16 = if (s.col > col) s.col - col else col - s.col;
        if (d < best_d) {
            best_d = d;
            best = i;
        }
    }
    return best;
}

/// True when LEFT would leave the editor entirely (the caller hands
/// focus back to the rack — ESC's twin, same as the SWI editor).
pub fn atLeftEdge(ed: *const Editor) bool {
    return slotOf(ed.cur.idx).col == 0;
}

// ------------------------------------------------------------- the edits

/// One scalar store. Several may travel together — a loop switched on
/// over an empty window brings its points with it — and the ORDER is
/// part of the contract: the window lands before the switch that arms
/// it, patedit's "support bytes first, note last" applied to a struct.
pub const Store = struct { f: Field, v: u32 };

pub const Patch = union(enum) {
    set: struct { items: [3]Store, n: u8 },
    name: struct { buf: [NAME_MAX]u8, len: u8 },
};

pub const Action = union(enum) {
    pass, // not this field's alphabet — fall through to the hotkeys
    write: Patch,
    refuse: []const u8, // with the reason, always
    /// ENTER on one of the title row's SLOT BUTTONS: the CALLER runs
    /// the verb on the sample this editor stands in.
    slot: screens.SlotBtn,
};

/// Which slot verb a BUTTON field is (the swiedit twin). Every button
/// is NAMED — the `else` is only the non-button fields' dead arm.
/// (M40's near-miss: a new button left to the old `else => .save`
/// would have mapped [EDIT] to SAVE without a compile error; the
/// SLOT_BTN_FIELDS pin below is what actually guards this.)
pub fn slotVerbOf(f: Field) screens.SlotBtn {
    return switch (f) {
        .b_clear => .clear,
        .b_clear_notes => .clear_notes,
        .b_load => .load,
        .b_save => .save,
        .b_edit => .edit,
        .b_osc => .osc,
        .b_sheet => .sheet,
        else => .save,
    };
}

/// The title row's buttons, in the order the arrows walk them.
pub const SLOT_BTN_FIELDS = [_]Field{ .b_clear, .b_clear_notes, .b_load, .b_save, .b_edit, .b_osc };
/// ... and THE BOTTOM ROW's (XXXI), paired with `screens.RARE_BTNS`.
pub const RARE_BTN_FIELDS = [_]Field{.b_sheet};

fn one(f: Field, v: u32) Action {
    return .{ .write = .{ .set = .{ .items = .{
        .{ .f = f, .v = v },
        undefined,
        undefined,
    }, .n = 1 } } };
}

fn three(a: Store, b: Store, c: Store) Action {
    return .{ .write = .{ .set = .{ .items = .{ a, b, c }, .n = 3 } } };
}

fn digit(ch: u8) ?u32 {
    return if (ch >= '0' and ch <= '9') ch - '0' else null;
}

/// One printable key on the field under the cursor.
pub fn key(ed: *Editor, smp: *const Smp, ch: u8) Action {
    const s = slotOf(ed.cur.idx);
    // a BUTTON holds no value: every typing road has to decline it, or
    // a digit would push a before==after undo record (VIII.3b)
    if (s.kind == .button) return .pass;
    if (s.kind == .name) {
        // text: every printable key belongs to the name, SPACE included
        // (the file dialog's save-mode rule)
        if (ch < 0x20 or ch > 0x7E) return .pass;
        if (ed.name_len >= NAME_MAX)
            return .{ .refuse = "the name is full (25 characters)" };
        var p: Patch = .{ .name = .{ .buf = @splat(' '), .len = 0 } };
        const keep = @min(smp.name.len, @as(usize, ed.name_len));
        @memcpy(p.name.buf[0..keep], smp.name[0..keep]);
        p.name.buf[ed.name_len] = ch;
        ed.name_len += 1;
        p.name.len = ed.name_len;
        return .{ .write = p };
    }
    // 'z' snaps a position to the nearest zero crossing — a letter of
    // its own, the way 'g' marks a gate-off row on the SID side
    if (ch == 'z' or ch == 'Z') return snap(ed, smp);
    const cur = value(smp, s.f);
    if (ch == '.') {
        // clear = an EMPTY box you type into, not a zero you type behind
        ed.typing = true;
        ed.digits = 0;
        return one(s.f, 0);
    }
    const d = digit(ch) orelse return .pass;
    if (s.kind == .cycle or s.kind == .flag) {
        // a digit picks a state directly, so the number row never
        // dead-ends on a switch
        const n = maxOf(smp, s);
        if (d > n) return .{ .refuse = "no such setting here" };
        ed.typing = false;
        ed.digits = 0;
        return applyField(smp, s.f, d);
    }
    // decimal entry: the first digit of an entry REPLACES, the rest
    // append — and an emptied box (digits == 0) is a first digit again
    const fresh = !ed.typing or ed.digits == 0;
    const raw: u64 = if (fresh) d else @as(u64, cur) * 10 + d;
    ed.typing = true;
    ed.digits = if (fresh) 1 else ed.digits + 1;
    const v: u32 = @intCast(@min(raw, @as(u64, maxOf(smp, s))));
    return applyField(smp, s.f, v);
}

/// A field write, plus the one place a single value drags others with
/// it: arming a loop whose window is empty gives it the whole sample,
/// because "LOOP: FORWARD" that loops nothing is a lie the UI would be
/// telling (and the mixer would just play through).
fn applyField(smp: *const Smp, f: Field, v: u32) Action {
    if (f == .loop_mode and v != 0 and smp.loop_end <= smp.loop_begin)
        return three(
            .{ .f = .loop_begin, .v = 0 },
            .{ .f = .loop_end, .v = smp.length },
            .{ .f = .loop_mode, .v = v },
        );
    if (f == .sus_mode and v != 0 and smp.sus_end <= smp.sus_begin)
        return three(
            .{ .f = .sus_begin, .v = 0 },
            .{ .f = .sus_end, .v = smp.length },
            .{ .f = .sus_mode, .v = v },
        );
    return one(f, v);
}

pub const Cmd = enum {
    activate, // ENTER: toggle a flag / walk an enum
    backspace, // NAME: drop a character. numbers: drop a digit
    snap, // 'z': the nearest zero crossing
};

pub fn command(ed: *Editor, smp: *const Smp, cmd: Cmd) Action {
    const s = slotOf(ed.cur.idx);
    switch (cmd) {
        .activate => {
            switch (s.kind) {
                .button => return .{ .slot = slotVerbOf(s.f) },
                .flag => return applyField(smp, s.f, value(smp, s.f) ^ 1),
                .cycle => {
                    const n: u32 = if (s.states > 0) s.states else 2;
                    ed.typing = false;
                    ed.digits = 0;
                    return applyField(smp, s.f, (value(smp, s.f) + 1) % n);
                },
                else => return .pass,
            }
        },
        .backspace => {
            if (s.kind == .name) {
                if (ed.name_len == 0) return .pass;
                var p: Patch = .{ .name = .{ .buf = @splat(' '), .len = 0 } };
                const keep = @min(smp.name.len, @as(usize, ed.name_len));
                @memcpy(p.name.buf[0..keep], smp.name[0..keep]);
                ed.name_len -= 1;
                p.name.buf[ed.name_len] = ' ';
                p.name.len = ed.name_len;
                return .{ .write = p };
            }
            if (s.kind == .cycle or s.kind == .flag) return .pass;
            // drop the last digit — what BKSP means in every number
            // field ever, and the way out of a mistyped frame count.
            // The LAST one leaves the box EMPTY rather than showing a 0
            // you would then have to type behind: one press from "1" and
            // the field is yours again.
            if (!ed.typing) ed.digits = digitCount(value(smp, s.f));
            ed.typing = true;
            if (ed.digits == 0) return .pass; // already empty
            ed.digits -= 1;
            return applyField(smp, s.f, value(smp, s.f) / 10);
        },
        .snap => return snap(ed, smp),
    }
}

/// Shift+arrow nudge. ±1 and ±16 on plain numbers (swiedit's steps);
/// positions move by whole HUNDREDS on the coarse step because a frame
/// is nothing at 44 kHz; and C5 speed's coarse step is a SEMITONE — the
/// only unit that field has ever really been in (the SWI editor's octave
/// shift steps by twelves for the same reason).
pub fn nudge(ed: *Editor, smp: *const Smp, delta: i16) Action {
    const s = slotOf(ed.cur.idx);
    if (s.kind == .name or s.kind == .button) return .pass;
    ed.typing = false;
    ed.digits = 0;
    const coarse = delta > 1 or delta < -1;
    const cur = value(smp, s.f);
    if (s.kind == .hz and coarse) {
        // one equal-tempered semitone, rounded — repeatable in both
        // directions (up then down returns to where it started)
        const f: f64 = @floatFromInt(cur);
        const step = if (delta > 0) f * 1.059463094 else f / 1.059463094;
        const v: u32 = @intFromFloat(@max(@round(step), 1));
        return one(s.f, @min(v, MAX_C5));
    }
    const step: i64 = switch (s.kind) {
        .frames => if (coarse) (if (delta > 0) @as(i64, 256) else -256) else delta,
        else => delta,
    };
    const max = maxOf(smp, s);
    if (s.kind == .cycle or s.kind == .flag) {
        // switches WRAP (there is no "past the end" of three states)
        const n: i64 = @as(i64, max) + 1;
        const v: i64 = @mod(@as(i64, cur) + (if (step > 0) @as(i64, 1) else -1), n);
        return applyField(smp, s.f, @intCast(v));
    }
    const v = std.math.clamp(@as(i64, cur) + step, 0, @as(i64, max));
    return applyField(smp, s.f, @intCast(v));
}

/// 'z' — move this position to the nearest frame where the waveform
/// crosses zero. Loops click because the two ends do not meet; landing
/// both on a crossing is the oldest fix in sampling.
fn snap(ed: *Editor, smp: *const Smp) Action {
    const s = slotOf(ed.cur.idx);
    if (s.kind != .frames) return .pass;
    if (smp.length == 0 or smp.data.len == 0)
        return .{ .refuse = "this slot has no PCM to search" };
    const cur = value(smp, s.f);
    const z = zeroCross(smp, cur) orelse
        return .{ .refuse = "no zero crossing within 8192 frames" };
    ed.typing = false;
    ed.digits = 0;
    if (z == cur) return .{ .refuse = "already on a zero crossing" };
    return one(s.f, z);
}

// -------------------------------------------------------- reading the PCM

/// Frames per channel actually backed by data (a header may claim more
/// than the file carried — the loader tolerates it, so we clamp).
pub fn frames(smp: *const Smp) u32 {
    if (smp.data.len == 0) return 0;
    const nch: usize = if (smp.channels == 2) 2 else 1;
    return @intCast(@min(@as(usize, smp.length), smp.data.len / nch));
}

/// The nearest frame where the waveform crosses zero, searched outward
/// from `pos`. Channel 0 decides for a stereo sample: a splice that is
/// silent on the left is silent enough on the right.
pub const SNAP_SPAN: u32 = 8192;

pub fn zeroCross(smp: *const Smp, pos: u32) ?u32 {
    const len = frames(smp);
    if (len < 2) return null;
    const start = @min(pos, len - 1);
    var d: u32 = 0;
    while (d <= SNAP_SPAN) : (d += 1) {
        if (start >= d and isCross(smp, start - d)) return start - d;
        if (start + d < len and isCross(smp, start + d)) return start + d;
        if (d > start and start + d >= len) break;
    }
    return null;
}

fn isCross(smp: *const Smp, i: u32) bool {
    const nch: usize = if (smp.channels == 2) 2 else 1;
    const b = smp.data[@as(usize, i) * nch];
    if (i == 0) return b == 0;
    const a = smp.data[(@as(usize, i) - 1) * nch];
    return b == 0 or (a < 0) != (b < 0);
}

/// How far the waveform JUMPS at a loop splice, as 0..1 of full scale —
/// the click, measured. A forward loop plays ..end-1 then begin.
pub fn spliceStep(smp: *const Smp, begin: u32, end: u32) f32 {
    const len = frames(smp);
    if (len == 0 or end == 0 or end > len or begin >= len) return 0;
    const nch: usize = if (smp.channels == 2) 2 else 1;
    const a: f32 = @floatFromInt(smp.data[(@as(usize, end) - 1) * nch]);
    const b: f32 = @floatFromInt(smp.data[@as(usize, begin) * nch]);
    return @abs(b - a) / 65536.0;
}

/// Peak envelope of the frame window [a, b) as 0..1 — what the waveform
/// display draws per pixel column. Long windows are SAMPLED (a whole
/// sample is scanned per frame otherwise, and a 5-second stereo take is
/// half a million reads); the peak of 64 evenly spread points is the
/// same picture at this resolution.
pub fn peak(smp: *const Smp, a: u32, b: u32) f32 {
    const len = frames(smp);
    if (len == 0) return 0;
    const from = @min(a, len - 1);
    const to = std.math.clamp(b, from + 1, len);
    const nch: usize = if (smp.channels == 2) 2 else 1;
    const span = to - from;
    const step: u32 = @max(span / 64, 1);
    var hi: u32 = 0;
    var i = from;
    while (i < to) : (i += step) {
        var c: usize = 0;
        while (c < nch) : (c += 1) {
            const v: u32 = @abs(@as(i32, smp.data[@as(usize, i) * nch + c]));
            if (v > hi) hi = v;
        }
    }
    return @as(f32, @floatFromInt(hi)) / 32768.0;
}

// -------------------------------------------------------- what it MEANS
//
// The comfort half (m64's rule: the UI explains itself). Every field
// gets a plain-language reading of what it does to the SOUND — and where
// the SWI editor decodes hex, this one does the arithmetic an ear cares
// about: frames as seconds, a loop as its length and pitch, a splice as
// the click it makes.

pub fn describe(smp: *const Smp, ed: *const Editor, buf: []u8) []const u8 {
    const s = slotOf(ed.cur.idx);
    // an emptied box has no value to explain yet — say what it wants
    if (entryEmpty(ed))
        return fmt(buf, "{s}: empty - type the new number (the old one is gone)", .{fieldLabel(s.f)});
    const v = value(smp, s.f);
    return switch (s.f) {
        .name => "sample name, 25 characters - ENTER to type it",
        .b_clear => "CLEAR: blank THIS slot and touch nothing else - every cell keeps the number it types",
        .b_clear_notes => "CLEAR+NOTES: blank the slot AND wipe every cell that used it - note, volume and effect",
        .b_load => "LOAD: read a .wav from disk INTO this slot - the part it plays comes straight back",
        .b_save => "SAVE: write THIS sample out as a .wav beside the song, at its own C5 rate",
        .b_edit => "EDIT: crop/reverse/normalize/fade the PCM on a copy - 'a' opens it too, ESC leaves the slot untouched",
        .b_osc => "OSC: the scope band - normal, large, held scale, off - it draws what the keyboard plays (ALT+O does the same)",
        .b_sheet => screens.SHEET_HINT,
        .c5speed => describeC5(smp, buf),
        .vol => fmt(buf, "DEFAULT VOLUME {d}/64 - what a cell with no volume column plays", .{v}),
        .global_vol => fmt(buf, "SAMPLE VOLUME {d}/64 - scales every note of this sample, on top of the cell", .{v}),
        .pan_on => if (v == 1)
            fmt(buf, "DEFAULT PAN ON: every note of this sample jumps the channel to {s}", .{
                panName(value(smp, .pan)),
            })
        else
            "DEFAULT PAN off: notes keep whatever pan the channel already has",
        .pan => fmt(buf, "DEFAULT PAN {d} = {s} (0 hard left, 32 centre, 64 hard right){s}", .{
            v, panName(v),
            @as([]const u8, if (value(smp, .pan_on) == 0) " - the switch beside it is OFF" else ""),
        }),
        .loop_mode => describeLoopMode(smp, v, false, buf),
        .sus_mode => describeLoopMode(smp, v, true, buf),
        .loop_begin, .loop_end, .sus_begin, .sus_end => describePoint(smp, s.f, v, buf),
        .vib_type => switch (v) {
            0 => "auto-vibrato SINE - a smooth swing above and below the note",
            1 => "auto-vibrato RAMP DOWN - the pitch slides down, then snaps back up",
            2 => "auto-vibrato SQUARE - the pitch flips straight between two values",
            else => "auto-vibrato RANDOM - a fresh offset every step, no pattern",
        },
        .vib_depth => fmt(buf, "auto-vibrato DEPTH {d}/64 - how far the pitch swings (0 = off)", .{v}),
        .vib_speed => fmt(buf, "auto-vibrato SPEED {d}/64 - how fast it swings", .{v}),
        .vib_sweep => if (v == 0)
            "auto-vibrato SWEEP 0 - full depth from the very first tick"
        else
            fmt(buf, "auto-vibrato SWEEP {d} - ticks of fade-in before the swing reaches full depth", .{v}),
    };
}

fn fmt(buf: []u8, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, f, args) catch "";
}

/// What a field is called when the sentence needs to name it.
pub fn fieldLabel(f: Field) []const u8 {
    return switch (f) {
        .name => "NAME",
        .b_clear => "CLEAR",
        .b_clear_notes => "CLEAR+NOTES",
        .b_load => "LOAD",
        .b_save => "SAVE",
        .b_edit => "EDIT",
        .b_osc => "OSC",
        .b_sheet => "SHEET",
        .c5speed => "C5 SPEED",
        .vol => "DEFAULT VOLUME",
        .global_vol => "SAMPLE VOLUME",
        .pan_on => "DEFAULT PAN",
        .pan => "DEFAULT PAN",
        .loop_mode => "LOOP",
        .loop_begin => "LOOP BEGIN",
        .loop_end => "LOOP END",
        .sus_mode => "SUSTAIN LOOP",
        .sus_begin => "SUSTAIN BEGIN",
        .sus_end => "SUSTAIN END",
        .vib_type => "AUTO-VIBRATO",
        .vib_depth => "AUTO-VIBRATO DEPTH",
        .vib_speed => "AUTO-VIBRATO SPEED",
        .vib_sweep => "AUTO-VIBRATO SWEEP",
    };
}

pub fn panName(v: u32) []const u8 {
    return if (v == 32) "CENTRE" else if (v < 32) "left of centre" else "right of centre";
}

/// Seconds a run of frames lasts when the sample plays at its own rate.
pub fn seconds(smp: *const Smp, n: u32) f64 {
    if (smp.c5speed == 0) return 0;
    return @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(smp.c5speed));
}

fn describeC5(smp: *const Smp, buf: []u8) []const u8 {
    const len = frames(smp);
    if (len == 0)
        return fmt(buf, "C5 SPEED {d} Hz - the rate a C-5 plays at (Shift+UP/DN = one semitone)", .{smp.c5speed});
    return fmt(buf, "C5 SPEED {d} Hz: a C-5 plays all {d} frames in {d:.3}s (Shift+UP/DN = one semitone)", .{
        smp.c5speed, len, seconds(smp, len),
    });
}

fn describeLoopMode(smp: *const Smp, v: u32, sus: bool, buf: []u8) []const u8 {
    const b = if (sus) smp.sus_begin else smp.loop_begin;
    const e = if (sus) smp.sus_end else smp.loop_end;
    const what: []const u8 = if (sus) "SUSTAIN LOOP" else "LOOP";
    if (v == 0)
        return if (sus)
            "SUSTAIN LOOP off: a held note runs straight into the main loop (or the end)"
        else
            "LOOP off: the sample plays once and stops - the note dies with the PCM";
    if (e <= b)
        return fmt(buf, "{s} armed over an EMPTY window ({d}..{d}) - it plays through until the points cross", .{ what, b, e });
    const n = e - b;
    const held: []const u8 = if (sus)
        " while the key is HELD; gate-off releases it"
    else
        " forever";
    if (v == 2)
        return fmt(buf, "{s} PING-PONG {d}..{d}: {d} frames ({d:.3}s) played forwards then backwards{s}", .{
            what, b, e, n, seconds(smp, n), held,
        });
    return fmt(buf, "{s} FORWARD {d}..{d}: {d} frames ({d:.3}s) repeat{s}", .{
        what, b, e, n, seconds(smp, n), held,
    });
}

/// A loop point reads as three things at once: where it is in time, what
/// it does to the loop, and — the reason anyone edits one by hand — how
/// badly the splice clicks and where the nearest clean cut is.
fn describePoint(smp: *const Smp, f: Field, v: u32, buf: []u8) []const u8 {
    const sus = f == .sus_begin or f == .sus_end;
    const is_end = f == .loop_end or f == .sus_end;
    const b = if (sus) smp.sus_begin else smp.loop_begin;
    const e = if (sus) smp.sus_end else smp.loop_end;
    const on = if (sus) smp.flags.sustain else smp.flags.loop;
    const what: []const u8 = if (sus)
        (if (is_end) "SUSTAIN END" else "SUSTAIN BEGIN")
    else
        (if (is_end) "LOOP END" else "LOOP BEGIN");
    if (frames(smp) == 0)
        return fmt(buf, "{s} {d} - this slot carries no PCM", .{ what, v });
    if (e <= b)
        return fmt(buf, "{s} {d} ({d:.3}s) - BEGIN {d} is not below END {d}, so nothing loops yet", .{
            what, v, seconds(smp, v), b, e,
        });
    if (!on)
        return fmt(buf, "{s} {d} ({d:.3}s) - the switch left of it is OFF, so this window is only stored", .{
            what, v, seconds(smp, v),
        });
    const step = spliceStep(smp, b, e);
    const z = zeroCross(smp, v);
    if (z) |zc| {
        if (zc != v) {
            const d: i64 = @as(i64, zc) - @as(i64, v);
            return fmt(buf, "{s} {d} ({d:.3}s) - splice jumps {d:.2} of full scale; {d} frames {s} is a zero crossing ('z')", .{
                what, v, seconds(smp, v), step, @abs(d),
                @as([]const u8, if (d < 0) "back" else "on"),
            });
        }
        return fmt(buf, "{s} {d} ({d:.3}s) - ON a zero crossing; the splice still jumps {d:.2} of full scale", .{
            what, v, seconds(smp, v), step,
        });
    }
    return fmt(buf, "{s} {d} ({d:.3}s) - the splice jumps {d:.2} of full scale", .{
        what, v, seconds(smp, v), step,
    });
}

// ---------------------------------------------------------------- tests

const t = std.testing;

test "THE SLOT'S BUTTONS: the sample pane's five, plus the page's [OSC]" {
    try t.expectEqual(SLOT_BTN_FIELDS.len, screens.SLOT_BTNS_SMP.len);
    for (SLOT_BTN_FIELDS, screens.SLOT_BTNS_SMP) |f, want|
        try t.expectEqual(want, slotVerbOf(f));
    try t.expectEqual(RARE_BTN_FIELDS.len, screens.RARE_BTNS.len);
    for (RARE_BTN_FIELDS, screens.RARE_BTNS) |f, want|
        try t.expectEqual(want, slotVerbOf(f));
    var ed = Editor{};
    const smp = Smp{};
    ed.cur.idx = indexOf(.b_load);
    try t.expectEqual(screens.SlotBtn.load, command(&ed, &smp, .activate).slot);
    // a button holds no VALUE and takes no digits — the grid's other
    // roads must not try to write one
    try t.expectEqual(@as(u32, 0), value(&smp, .b_save));
    try t.expectEqual(@as(u32, 0), maxOf(&smp, slotOf(indexOf(.b_save))));
    try t.expectEqual(Action.pass, key(&ed, &smp, '5'));
    try t.expectEqual(Action.pass, nudge(&ed, &smp, 1));
}

test "THE BOTTOM ROW: DOWN off the last row lands on [SHEET], UP walks back" {
    var data = [_]i16{0} ** 16;
    const smp = testSample(&data);
    var ed = Editor{};
    ed.cur.idx = indexOf(.vib_type);
    moveVert(&ed, &smp, 1);
    try t.expectEqual(Field.b_sheet, slotOf(ed.cur.idx).f);
    moveVert(&ed, &smp, 1); // the floor holds
    try t.expectEqual(Field.b_sheet, slotOf(ed.cur.idx).f);
    try t.expectEqual(screens.SlotBtn.sheet, command(&ed, &smp, .activate).slot);
    try t.expectEqual(Action.pass, key(&ed, &smp, '7'));
    moveVert(&ed, &smp, -1);
    try t.expectEqual(Field.vib_type, slotOf(ed.cur.idx).f);
    // from VIB's far column the walk still lands on the row's one stop
    ed.cur.idx = indexOf(.vib_sweep);
    moveVert(&ed, &smp, 1);
    try t.expectEqual(Field.b_sheet, slotOf(ed.cur.idx).f);
}

/// A little sample to edit: one cycle of a square-ish wave so zero
/// crossings sit at known frames.
fn testSample(data: []i16) Smp {
    return .{
        .name = "kick",
        .flags = .{ .has_data = true, .bits16 = true },
        .length = @intCast(data.len),
        .c5speed = 8000,
        .channels = 1,
        .data = data,
        .vol = 64,
        .global_vol = 64,
    };
}

test "the grid is walkable: arrows reach every field" {
    var data = [_]i16{0} ** 16;
    const smp = testSample(&data);
    var ed = Editor{};
    var seen: [FIELDS.len]bool = @splat(false);
    // walk every row, and every column within it
    var row: u8 = 0;
    while (row < ROWS) : (row += 1) {
        if (row > 0) moveVert(&ed, &smp, 1);
        var guard: usize = 0;
        while (guard < FIELDS.len) : (guard += 1) moveHoriz(&ed, &smp, -1);
        try t.expect(atLeftEdge(&ed));
        guard = 0;
        while (guard < FIELDS.len) : (guard += 1) {
            seen[ed.cur.idx] = true;
            moveHoriz(&ed, &smp, 1);
        }
    }
    for (seen) |s| try t.expect(s);
}

test "decimal entry: first digit replaces, the rest append" {
    var data = [_]i16{0} ** 40000;
    var smp = testSample(&data);
    var ed = Editor{};
    ed.cur.idx = indexOf(.loop_end);
    for ("12048") |ch| {
        switch (key(&ed, &smp, ch)) {
            .write => |p| apply(&smp, p),
            else => return error.NotWritten,
        }
    }
    try t.expectEqual(@as(u32, 12048), smp.loop_end);
    // moving away and back starts a NEW number instead of appending
    moveHoriz(&ed, &smp, -1);
    moveHoriz(&ed, &smp, 1);
    switch (key(&ed, &smp, '9')) {
        .write => |p| apply(&smp, p),
        else => return error.NotWritten,
    }
    try t.expectEqual(@as(u32, 9), smp.loop_end);
    // ... and BKSP drops a digit
    for ("99") |ch| {
        switch (key(&ed, &smp, ch)) {
            .write => |p| apply(&smp, p),
            else => return error.NotWritten,
        }
    }
    try t.expectEqual(@as(u32, 999), smp.loop_end);
    switch (command(&ed, &smp, .backspace)) {
        .write => |p| apply(&smp, p),
        else => return error.NotWritten,
    }
    try t.expectEqual(@as(u32, 99), smp.loop_end);
}

// m64's catch, first ride: BKSP down to a single leftover digit and
// that digit was stranded — every further keystroke appended BEHIND it
// (1 -> 14 -> 144 -> ...), so 11025 could never become 44100. BKSP now
// has a last press that leaves the box EMPTY, and an empty box takes
// the next digit as a first digit.
test "BKSP empties the box, and an empty box starts a new number" {
    var data = [_]i16{0} ** 16;
    var smp = testSample(&data);
    var ed = Editor{};
    ed.cur.idx = indexOf(.c5speed);
    smp.c5speed = 11025;
    for (0..4) |_| {
        switch (command(&ed, &smp, .backspace)) {
            .write => |p| apply(&smp, p),
            else => return error.NotWritten,
        }
    }
    try t.expectEqual(@as(u32, 1), smp.c5speed);
    try t.expect(!entryEmpty(&ed)); // one digit is still a number
    switch (command(&ed, &smp, .backspace)) {
        .write => |p| apply(&smp, p),
        else => return error.NotWritten,
    }
    try t.expect(entryEmpty(&ed)); // ... and now the box is empty
    for ("44100") |ch| {
        switch (key(&ed, &smp, ch)) {
            .write => |p| apply(&smp, p),
            else => return error.NotWritten,
        }
    }
    try t.expectEqual(@as(u32, 44100), smp.c5speed);
    try t.expect(!entryEmpty(&ed));
    // '.' reaches the same empty state in one key
    switch (key(&ed, &smp, '.')) {
        .write => |p| apply(&smp, p),
        else => return error.NotWritten,
    }
    try t.expect(entryEmpty(&ed));
    var buf: [200]u8 = undefined;
    try t.expect(std.mem.indexOf(u8, describe(&smp, &ed, &buf), "empty") != null);
    // moving away commits and leaves the entry session
    moveHoriz(&ed, &smp, 1);
    try t.expect(!entryEmpty(&ed));
}

test "positions clamp to the PCM, so no edit can point past the data" {
    var data = [_]i16{0} ** 100;
    var smp = testSample(&data);
    var ed = Editor{};
    ed.cur.idx = indexOf(.loop_begin);
    for ("99999") |ch| {
        switch (key(&ed, &smp, ch)) {
            .write => |p| apply(&smp, p),
            else => return error.NotWritten,
        }
    }
    try t.expectEqual(@as(u32, 100), smp.loop_begin);
}

test "arming a loop over an empty window gives it the whole sample" {
    var data = [_]i16{0} ** 512;
    var smp = testSample(&data);
    var ed = Editor{};
    ed.cur.idx = indexOf(.loop_mode);
    switch (command(&ed, &smp, .activate)) {
        .write => |p| {
            // the window lands BEFORE the switch that arms it
            try t.expectEqual(@as(u8, 3), p.set.n);
            try t.expectEqual(Field.loop_mode, p.set.items[2].f);
            apply(&smp, p);
        },
        else => return error.NotWritten,
    }
    try t.expect(smp.flags.loop);
    try t.expect(!smp.flags.pingpong);
    try t.expectEqual(@as(u32, 0), smp.loop_begin);
    try t.expectEqual(@as(u32, 512), smp.loop_end);
    // ... and the second press makes it ping-pong, keeping the window
    switch (command(&ed, &smp, .activate)) {
        .write => |p| apply(&smp, p),
        else => return error.NotWritten,
    }
    try t.expect(smp.flags.loop and smp.flags.pingpong);
    try t.expectEqual(@as(u32, 512), smp.loop_end);
    // ... and the third turns it off again
    switch (command(&ed, &smp, .activate)) {
        .write => |p| apply(&smp, p),
        else => return error.NotWritten,
    }
    try t.expect(!smp.flags.loop);
}

test "'z' snaps a loop point to the nearest zero crossing" {
    // +++++----- : the crossing sits at frame 5
    var data = [_]i16{ 1000, 2000, 3000, 2000, 1000, -1000, -2000, -3000, -2000, -1000 };
    var smp = testSample(&data);
    var ed = Editor{};
    ed.cur.idx = indexOf(.loop_end);
    smp.loop_end = 7;
    switch (key(&ed, &smp, 'z')) {
        .write => |p| apply(&smp, p),
        else => return error.NotWritten,
    }
    try t.expectEqual(@as(u32, 5), smp.loop_end);
    // pressed again it says so instead of pretending to move
    try t.expect(key(&ed, &smp, 'z') == .refuse);
    // ... and on the NAME it is just a letter: the text field owns
    // every printable key, so 'z' types (swiedit's rule)
    ed.cur.idx = indexOf(.name);
    refocus(&ed, &smp);
    switch (key(&ed, &smp, 'z')) {
        .write => |p| try t.expectEqualStrings("kickz", p.name.buf[0..p.name.len]),
        else => return error.NotTyped,
    }
    // a field with no position at all falls through to the hotkeys
    ed.cur.idx = indexOf(.vol);
    try t.expect(key(&ed, &smp, 'z') == .pass);
}

test "the C5 nudge is a semitone, and it comes back" {
    var data = [_]i16{0} ** 16;
    var smp = testSample(&data);
    var ed = Editor{};
    ed.cur.idx = indexOf(.c5speed);
    smp.c5speed = 8363;
    switch (nudge(&ed, &smp, 16)) {
        .write => |p| apply(&smp, p),
        else => return error.NotWritten,
    }
    try t.expectEqual(@as(u32, 8860), smp.c5speed); // 8363 * 2^(1/12)
    switch (nudge(&ed, &smp, -16)) {
        .write => |p| apply(&smp, p),
        else => return error.NotWritten,
    }
    try t.expectEqual(@as(u32, 8363), smp.c5speed);
    // the fine step is one Hz
    switch (nudge(&ed, &smp, 1)) {
        .write => |p| apply(&smp, p),
        else => return error.NotWritten,
    }
    try t.expectEqual(@as(u32, 8364), smp.c5speed);
}

test "the name types, backspaces and stops at 25" {
    var data = [_]i16{0} ** 16;
    var smp = testSample(&data);
    var buf: [NAME_MAX]u8 = undefined;
    var ed = Editor{};
    refocus(&ed, &smp);
    try t.expectEqual(@as(u8, 4), ed.name_len);
    var n: usize = 0;
    for ("x") |ch| {
        switch (key(&ed, &smp, ch)) {
            .write => |p| {
                n = p.name.len;
                @memcpy(buf[0..n], p.name.buf[0..n]);
                smp.name = buf[0..n];
            },
            else => return error.NotWritten,
        }
    }
    try t.expectEqualStrings("kickx", smp.name);
    switch (command(&ed, &smp, .backspace)) {
        .write => |p| {
            n = p.name.len;
            @memcpy(buf[0..n], p.name.buf[0..n]);
            smp.name = buf[0..n];
        },
        else => return error.NotWritten,
    }
    try t.expectEqualStrings("kick", smp.name);
    ed.name_len = NAME_MAX;
    try t.expect(key(&ed, &smp, 'q') == .refuse);
}

test "every field describes itself, in every state" {
    var data = [_]i16{ 1000, -1000, 0, 500, -500, 0, 100, -100 };
    var smp = testSample(&data);
    var buf: [200]u8 = undefined;
    var ed = Editor{};
    for (0..FIELDS.len) |i| {
        ed.cur.idx = i;
        const s = slotOf(i);
        var v: u32 = 0;
        const max = @min(maxOf(&smp, s), 8);
        while (v <= max) : (v += 1) {
            store(&smp, s.f, v);
            try t.expect(describe(&smp, &ed, &buf).len > 0);
        }
    }
    // ... including the states an armed loop can be in
    store(&smp, .loop_mode, 1);
    store(&smp, .loop_begin, 2);
    store(&smp, .loop_end, 6);
    for ([_]Field{ .loop_begin, .loop_end, .loop_mode }) |f| {
        ed.cur.idx = indexOf(f);
        try t.expect(describe(&smp, &ed, &buf).len > 0);
    }
    // an empty slot must not divide by its own length
    var empty = Smp{ .c5speed = 8363 };
    for (0..FIELDS.len) |i| {
        ed.cur.idx = i;
        try t.expect(describe(&empty, &ed, &buf).len > 0);
    }
}

test "the splice step measures the click" {
    var data = [_]i16{ 0, 16384, 0, -16384, 0, 32767 };
    const smp = testSample(&data);
    // ..end-1 (frame 4 = 0) then begin (frame 0 = 0): no jump at all
    try t.expectApproxEqAbs(@as(f32, 0), spliceStep(&smp, 0, 5), 0.001);
    // ..frame 5 (32767) then frame 0 (0): half of full scale
    try t.expectApproxEqAbs(@as(f32, 0.5), spliceStep(&smp, 0, 6), 0.001);
}

/// Test-only mirror of what main.zig's bridge does with a patch.
fn apply(smp: *Smp, p: Patch) void {
    switch (p) {
        .set => |s| for (s.items[0..s.n]) |it| store(smp, it.f, it.v),
        .name => {},
    }
}

test "s102: onTextField — the NAME yields to text, a value slot does not" {
    var ed = Editor{};
    ed.cur.idx = indexOf(.name);
    try t.expect(onTextField(&ed));
    ed.cur.idx = indexOf(.c5speed);
    try t.expect(!onTextField(&ed));
}
