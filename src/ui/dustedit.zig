//! THE DUST PATCH EDITOR (XIII.b) — the ninth movy-free reducer, in
//! `insedit`/`swiedit`'s mold: the state lives with the caller, the
//! effects come back as values, and the unit tests run from the player
//! root with no movy and no reSID in sight.
//!
//! WHAT IT EDITS. One `dust.Patch` out of the session's 32-patch bank.
//! `docs/DESIGN-DUST.md` §6 is the authority; the shape is the I##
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
const dust = @import("../sid/dust.zig");

pub const Patch = dust.Patch;
pub const Table = dust.Table;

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

    /// Which letter builds it — what a read-only card says instead of
    /// pretending to be an editor.
    pub fn pending(self: Face) ?[]const u8 {
        return switch (self) {
            .voice, .tables => null,
            .mod => "XIII.c",
            .macro => "XIII.e",
        };
    }
};

pub const N_FACES: usize = @typeInfo(Face).@"enum".fields.len;

// --------------------------------------------------------- the VOICE face

pub const Field = enum {
    name,
    model,
    control_hz,
    volume,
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

    /// The voice a per-voice field belongs to, or null.
    pub fn voice(self: Field) ?usize {
        return switch (self) {
            .wave1, .pw1, .adsr1, .det1, .on1 => 0,
            .wave2, .pw2, .adsr2, .det2, .on2 => 1,
            .wave3, .pw3, .adsr3, .det3, .on3 => 2,
            else => null,
        };
    }
};

/// How a field takes input. `.hex` is shift-entry hex (a register);
/// `.dec` a decimal quantity; `.sdec` a signed one; `.cycle` an enum;
/// `.flag` a switch; `.text` the name.
pub const Kind = enum { text, hex, dec, sdec, cycle, flag };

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
pub const FIELDS = [_]Slot{
    .{ .f = .name, .row = 0, .col = 0, .kind = .text },
    .{ .f = .model, .row = 0, .col = 1, .kind = .cycle, .max = 1 },

    .{ .f = .control_hz, .row = 1, .col = 0, .kind = .dec, .min = 250, .max = 4000, .coarse = 250 },
    .{ .f = .volume, .row = 1, .col = 1, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },

    .{ .f = .wave1, .row = 2, .col = 0, .kind = .hex, .max = 255, .nibbles = 2 },
    .{ .f = .wave2, .row = 2, .col = 1, .kind = .hex, .max = 255, .nibbles = 2 },
    .{ .f = .wave3, .row = 2, .col = 2, .kind = .hex, .max = 255, .nibbles = 2 },

    .{ .f = .pw1, .row = 3, .col = 0, .kind = .hex, .max = 4095, .nibbles = 3, .coarse = 256 },
    .{ .f = .pw2, .row = 3, .col = 1, .kind = .hex, .max = 4095, .nibbles = 3, .coarse = 256 },
    .{ .f = .pw3, .row = 3, .col = 2, .kind = .hex, .max = 4095, .nibbles = 3, .coarse = 256 },

    .{ .f = .adsr1, .row = 4, .col = 0, .kind = .hex, .max = 65535, .nibbles = 4, .coarse = 256 },
    .{ .f = .adsr2, .row = 4, .col = 1, .kind = .hex, .max = 65535, .nibbles = 4, .coarse = 256 },
    .{ .f = .adsr3, .row = 4, .col = 2, .kind = .hex, .max = 65535, .nibbles = 4, .coarse = 256 },

    .{ .f = .det1, .row = 5, .col = 0, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },
    .{ .f = .det2, .row = 5, .col = 1, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },
    .{ .f = .det3, .row = 5, .col = 2, .kind = .sdec, .min = -128, .max = 127, .coarse = 12 },

    .{ .f = .on1, .row = 6, .col = 0, .kind = .flag, .max = 1 },
    .{ .f = .on2, .row = 6, .col = 1, .kind = .flag, .max = 1 },
    .{ .f = .on3, .row = 6, .col = 2, .kind = .flag, .max = 1 },

    .{ .f = .cutoff, .row = 7, .col = 0, .kind = .hex, .max = 2047, .nibbles = 3, .coarse = 128 },
    .{ .f = .res, .row = 7, .col = 1, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .route, .row = 7, .col = 2, .kind = .hex, .max = 7, .nibbles = 1, .coarse = 1 },
    .{ .f = .lp, .row = 7, .col = 3, .kind = .flag, .max = 1 },
    .{ .f = .bp, .row = 7, .col = 4, .kind = .flag, .max = 1 },
    .{ .f = .hp, .row = 7, .col = 5, .kind = .flag, .max = 1 },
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
        .model => @intFromEnum(p.model),
        .control_hz => p.control_hz,
        .volume => p.volume,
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
    };
}

/// ... and back in, clamped onto its own rail.
pub fn store(p: *Patch, f: Field, raw: i32) void {
    const s = FIELDS[indexOf(f)];
    const v = std.math.clamp(raw, s.min, s.max);
    switch (f) {
        .name => {},
        .model => p.model = @enumFromInt(@as(u1, @intCast(@min(v, 1)))),
        .control_hz => p.control_hz = @intCast(v),
        .volume => p.volume = @intCast(v),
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
    }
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

// ------------------------------------------------------------- the cursor

pub const Zone = enum { strip, head, steps };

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
    /// Follow the playhead on the cursor's column ('f'), off by default.
    follow: bool = false,
    /// The typing session (smpedit's rules): the first digit REPLACES,
    /// the rest shift in.
    typing: bool = false,
    digits: u8 = 0,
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
    if (ed.face != .tables and ed.zone == .head) ed.zone = .steps;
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
    if (ed.zone == .strip) {
        if (dy < 0) return false; // UP off the strip: back to the rack
        ed.zone = if (ed.face == .tables) .head else .steps;
        return true;
    }
    if (ed.face != .tables) {
        // the VOICE grid walks by ROW, keeping the column where it can
        const cur = slotOf(ed.cur);
        if (dy < 0 and cur.row == 0) {
            ed.zone = .strip;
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
    if (ed.zone == .strip) {
        // the strip's own LEFT/RIGHT turns the PAGE (the selector idiom)
        const n: i32 = @intCast(N_FACES);
        var i: i32 = @intFromEnum(ed.face) + dx;
        if (i < 0) i = n - 1;
        if (i >= n) i = 0;
        ed.face = @enumFromInt(@as(u2, @intCast(i)));
        clamp(ed, p);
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
pub fn key(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    out.* = p.*;
    if (ed.zone == .strip) return .pass;
    if (ed.face == .mod or ed.face == .macro) return .pass;
    if (ed.face == .voice) return voiceKey(ed, p, out, ch);
    if (ed.zone == .head) return headKey(ed, p, out, ch);
    return stepKey(ed, p, out, ch);
}

fn voiceKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    const s = slotOf(ed.cur);
    switch (s.kind) {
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
            if (ch == '-' and s.kind == .sdec) {
                store(out, s.f, -value(p, s.f));
                return .{ .write = .{ .field = s.f } };
            }
            if (ch < '0' or ch > '9') return .pass;
            const d: i32 = ch - '0';
            const old: i32 = if (ed.typing) value(p, s.f) else 0;
            const neg = old < 0;
            const mag = @as(i32, @intCast(@abs(old))) * 10 + d;
            const v = if (neg) -mag else mag;
            store(out, s.f, clampTo(v, s));
            ed.typing = true;
            ed.digits +|= 1;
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
    if (ch == '-') {
        s.value = -s.value;
        return true;
    }
    if (ch < '0' or ch > '9') return false;
    const d: i32 = ch - '0';
    const old: i32 = if (ed.typing and !grew) p.pitch[ed.row].value else 0;
    const neg = old < 0;
    const mag = @min(@as(i32, @intCast(@abs(old))) * 10 + d, pitchMax(s.mode));
    s.value = @intCast(if (neg) -mag else mag);
    ed.typing = true;
    ed.digits +|= 1;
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
    if (ch == '-') {
        s.value = -s.value;
        return true;
    }
    // a pulse width IS a register: hex, and contiguous (m64, s83)
    const d = hexNibble(ch) orelse return false;
    const old: i32 = if (ed.typing and !grew) p.pulse[ed.row].value else 0;
    const neg = old < 0;
    const mag = @min((@as(i32, @intCast(@abs(old))) << 4) | @as(i32, d), @as(i32, 4095));
    s.value = @intCast(if (neg) -mag else mag);
    ed.typing = true;
    ed.digits +|= 1;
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
    out.* = p.*;
    if (ed.zone == .strip) return .pass;
    if (ed.face == .mod or ed.face == .macro) return .pass;
    ed.typing = false;
    ed.digits = 0;
    if (ed.face == .voice) {
        const s = slotOf(ed.cur);
        if (s.kind == .text) return .pass;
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
    out.* = p.*;
    if (ed.zone == .strip or ed.face == .mod or ed.face == .macro) return .pass;
    if (cmd == .toggle_follow) {
        ed.follow = !ed.follow;
        return .pass; // a glance, nothing to record
    }
    if (ed.face == .voice) {
        const s = slotOf(ed.cur);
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
    if (ed.zone == .strip)
        return std.fmt.bufPrint(buf, "{s} - LEFT/RIGHT pick a face, DOWN steps in", .{
            ed.face.label(),
        }) catch "the face selector";
    if (ed.face == .mod) return "the LFOs, the mod envelopes and the route matrix arrive in XIII.c";
    if (ed.face == .macro) return "the sixteen SFx macro slots arrive in XIII.e";
    if (ed.face == .voice) return describeField(p, slotOf(ed.cur).f, buf);
    if (ed.zone == .head) return describeHead(p, ed, buf);
    return describeStep(p, ed, buf);
}

fn describeField(p: *const Patch, f: Field, buf: []u8) []const u8 {
    return switch (f) {
        .name => "the patch's name - what the rack and the ins column call it",
        .model => std.fmt.bufPrint(buf, "the chip THIS PATCH plays on: {s} (applied at note-on)", .{
            p.model.name(),
        }) catch "the patch's own chip model",
        .control_hz => "the CONTROL clock, Hz: how often modulation is resolved (250-4000)",
        .volume => "$D418's low nibble - the chip's master volume, 0-F",
        .wave1, .wave2, .wave3 => "this voice's $D404 waveform bits - the value a note STARTS from (bit 0, the gate, is never yours)",
        .pw1, .pw2, .pw3 => "this voice's pulse width, hex, 000-FFF ($D402/3) - 800 is a square",
        .adsr1, .adsr2, .adsr3 => "attack decay sustain release, one nibble each ($D405/6)",
        .det1, .det2, .det3 => "this voice's detune in CENTS - what three saws a few cents apart are made of",
        .on1, .on2, .on3 => "is this voice part of the patch at all",
        .cutoff => "the filter cutoff a note STARTS from, hex 000-7FF ($D415/6)",
        .res => "filter resonance, 0-F ($D417 high nibble)",
        .route => "which voices go through the filter: bit per voice (1 V1, 2 V2, 4 V3)",
        .lp => "low-pass on the way out ($D418 bit 4)",
        .bp => "band-pass ($D418 bit 5)",
        .hp => "high-pass ($D418 bit 6)",
    };
}

fn describeHead(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    const c = p.clockAt(ed.tab);
    return switch (headAt(ed.head_row, ed.head_col)) {
        .rate => std.fmt.bufPrint(buf, "THE CLOCK: {s} - this table's own speed, decoupled from the frame tick", .{
            rateText(c, buf[64..]),
        }) catch "this table's own clock",
        .unit => "what the rate NUMBER means: Hz (free-running), ticks per step, or rows per step",
        .dir => "which way the scan walks: forward, reverse, ping-pong, or random inside the loop",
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
            if (ed.col == 0) return "how this step reads: semitones, an absolute note, cents, or a glide to";
            return switch (s.mode) {
                .rel_semitone => std.fmt.bufPrint(buf, "{d} semitones off the played note", .{s.value}) catch "semitones",
                .abs_note => std.fmt.bufPrint(buf, "play IT note {d} instead of the one in the pattern", .{s.value}) catch "an absolute note",
                .detune_cents => std.fmt.bufPrint(buf, "{d} cents off the played note", .{s.value}) catch "cents",
                .glide_to => std.fmt.bufPrint(buf, "slide to {d} semitones across THIS step's own duration", .{s.value}) catch "a glide",
            };
        },
        .pulse => {
            const s = p.pulse[ed.row];
            if (ed.col == 0) return "hold, set the width, or add to it every step (a sweep)";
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
    var ed = Editor{};
    refocus(&ed, &p);
    try t.expectEqual(Face.voice, ed.face);

    // UP from the top row lands on the strip; UP again leaves the editor
    ed.cur = indexOf(.name);
    try t.expect(moveVert(&ed, &p, -1));
    try t.expectEqual(Zone.strip, ed.zone);
    try t.expect(!moveVert(&ed, &p, -1));

    // the strip turns the page, and it wraps
    _ = moveHoriz(&ed, &p, 1);
    try t.expectEqual(Face.tables, ed.face);
    _ = moveHoriz(&ed, &p, -1);
    try t.expectEqual(Face.voice, ed.face);
    _ = moveHoriz(&ed, &p, -1);
    try t.expectEqual(Face.macro, ed.face);
    // ... and the two unbuilt faces say which letter builds them
    try t.expectEqualStrings("XIII.e", Face.macro.pending().?);
    try t.expectEqual(@as(?[]const u8, null), Face.tables.pending());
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

    // ... and the ADSR is four adjacent nibbles, no separator
    ed.cur = indexOf(.adsr1);
    ed.typing = false;
    for ("0A8C") |ch| {
        _ = key(&ed, &p, &out, ch);
        p = out;
    }
    try t.expectEqual(@as(u16, 0x0A8C), p.adsr[0]);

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
    // an enum cycles instead of clamping
    ed.cur = indexOf(.model);
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(@as(u32, 1), @intFromEnum(p.model));
    _ = nudge(&ed, &p, &out, 1, false);
    p = out;
    try t.expectEqual(@as(u32, 0), @intFromEnum(p.model));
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
    // the two faces that are not built yet name their own letter
    ed.face = .mod;
    try t.expect(std.mem.indexOf(u8, describe(&p, &ed, &buf), "XIII.c") != null);
    ed.face = .macro;
    try t.expect(std.mem.indexOf(u8, describe(&p, &ed, &buf), "XIII.e") != null);
}
