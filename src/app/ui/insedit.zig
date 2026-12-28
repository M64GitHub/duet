//! IT instrument editor core (I.2b) — the sub-page strip, the GENERAL
//! parameter walker and the 120-key SAMPLE MAP, as a pure movy-free
//! reducer in smpedit.zig's mold: state lives with the caller, effects
//! come back as values, and the unit tests run from the player root.
//!
//! THE SAME MODEL AS THE SAMPLE EDITOR (m64's session-15 ratification,
//! third ride): focus shift instead of a mode, arrows alone reach every
//! field, digits are decimal spreadsheet entry (first digit replaces),
//! SPACE tests, ESC hands back, and a HINT LINE reads the field under
//! the cursor back as a sentence — for an INSTRUMENT that sentence is
//! IT-semantics teaching: what NNA CONTINUE actually does to a channel,
//! when a fadeout fires, who wins when two default pans disagree.
//!
//! THE SUB-PAGE STRIP (settled for I.2, s26 — internal_docs/DESIGN.md M16): the I## detail
//! is five pages — GENERAL · MAP · VOL · PAN · PITCH — behind a
//! selector strip that is a STOP ON THE SAME CURSOR (the subtune-picker
//! precedent, no key spent): UP from the top row lands on it,
//! LEFT/RIGHT turn the page there, DOWN steps back into the content.
//! The envelope pages delegate to envedit.zig (I.2c) — this module
//! routes the keys and owns the strip, that one owns the graph.
//!
//! LIVE-EDIT SAFETY. Every GENERAL write is one scalar store into the
//! live `itf.Instrument` (fadeout is one u32), so the audio thread
//! reads the old value or the new one. A MAP row is a {note, sample}
//! pair without an atomic story — a note triggered in the one frame an
//! entry is mid-write can sound the old note on the new sample; that is
//! the same accepted class as smpedit's mid-update loop window, and an
//! edit is not a race the player can crash on (sampleForNote bounds-
//! checks the sample number it reads).

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const itf = duet.it.format;
const envedit = @import("envedit.zig");
const signed = @import("signed.zig"); // `-12`, the minus first (XXXV.3)
const screens = @import("screens.zig");

pub const Ins = itf.Instrument;

/// IT's instrument-name field is 26 bytes, last one the terminator —
/// 25 typeable characters, same as samples.
pub const NAME_MAX: usize = 25;

// ------------------------------------------------------------ sub-pages

pub const SubPage = enum {
    general,
    map,
    vol,
    pan,
    pitch,

    pub fn label(self: SubPage) []const u8 {
        return switch (self) {
            .general => "GENERAL",
            .map => "MAP",
            .vol => "VOL",
            .pan => "PAN",
            .pitch => "PITCH",
        };
    }

    /// The envelope this page shows, or null for the field pages.
    pub fn env(self: SubPage, ins: *const Ins) ?*const itf.Envelope {
        return switch (self) {
            .vol => &ins.vol_env,
            .pan => &ins.pan_env,
            .pitch => &ins.pitch_env,
            else => null,
        };
    }

    /// The envelope page's kind for envedit, or null off the graph.
    pub fn kind(self: SubPage) ?envedit.Kind {
        return switch (self) {
            .vol => .vol,
            .pan => .pan,
            .pitch => .pitch,
            else => null,
        };
    }
};

pub const N_SUBPAGES: usize = @typeInfo(SubPage).@"enum".fields.len;

// ---------------------------------------------------------------- fields

pub const Field = enum {
    name,
    /// THE SLOT'S OWN VERBS on the title row (VIII.3b). An I## has no
    /// file format of its own, so it gets the two that need none —
    /// `screens.SLOT_BTNS_PLAIN`, which is what the pane draws.
    b_clear,
    b_clear_notes,
    /// ... and XVIII.h's odd one out, which acts on the PAGE: [OSC]
    /// shows and hides the scope band. Every detail pane's button row
    /// ends with it (`screens.SLOT_BTNS_*`), so the walk that reaches
    /// CLEAR reaches it too.
    b_osc,

    nna,
    dct,
    dca,

    fadeout,
    global_vol,

    dfp_on,
    dfp,
    rand_vol,
    rand_pan,

    pps,
    ppc,

    ifc_on,
    ifc,
    ifr_on,
    ifr,

    /// XXXI THE BOTTOM ROW: the rarer verbs under GENERAL's grid (m64's
    /// ruling 7) — [SHEET] first. Order matches `screens.RARE_BTNS`.
    b_sheet,

    /// The three envelopes at a glance: ENTER opens a line's page, `e` is its switch.
    env_vol,
    env_pan,
    env_pitch,
};

/// The page behind an envelope's line on GENERAL, null for every other field.
pub fn pageOf(f: Field) ?SubPage {
    return switch (f) {
        .env_vol => .vol,
        .env_pan => .pan,
        .env_pitch => .pitch,
        else => null,
    };
}

/// How a field takes input. `.note` displays as a note name and nudges
/// in semitones; `.signed` allows a '-' sign (pitch-pan separation is
/// the format's one signed byte).
pub const Kind = enum { name, num, cycle, flag, note, signed, button, page };

pub const Slot = struct {
    f: Field,
    row: u8,
    col: u8,
    kind: Kind,
    max: i32 = 0,
    min: i32 = 0,
    states: u8 = 0,
};

/// The GENERAL parameter grid, in reading order.
pub const FIELDS = [_]Slot{
    .{ .f = .name, .row = 0, .col = 0, .kind = .name },
    .{ .f = .b_clear, .row = 0, .col = 1, .kind = .button },
    .{ .f = .b_clear_notes, .row = 0, .col = 2, .kind = .button },
    .{ .f = .b_osc, .row = 0, .col = 3, .kind = .button },

    .{ .f = .nna, .row = 1, .col = 0, .kind = .cycle, .states = 4 },
    .{ .f = .dct, .row = 1, .col = 1, .kind = .cycle, .states = 4 },
    .{ .f = .dca, .row = 1, .col = 2, .kind = .cycle, .states = 3 },

    .{ .f = .fadeout, .row = 2, .col = 0, .kind = .num, .max = 256 },
    .{ .f = .global_vol, .row = 2, .col = 1, .kind = .num, .max = 128 },

    .{ .f = .dfp_on, .row = 3, .col = 0, .kind = .flag },
    .{ .f = .dfp, .row = 3, .col = 1, .kind = .num, .max = 64 },
    .{ .f = .rand_vol, .row = 3, .col = 2, .kind = .num, .max = 100 },
    .{ .f = .rand_pan, .row = 3, .col = 3, .kind = .num, .max = 64 },

    .{ .f = .pps, .row = 4, .col = 0, .kind = .signed, .min = -32, .max = 32 },
    .{ .f = .ppc, .row = 4, .col = 1, .kind = .note, .max = 119 },

    .{ .f = .ifc_on, .row = 5, .col = 0, .kind = .flag },
    .{ .f = .ifc, .row = 5, .col = 1, .kind = .num, .max = 127 },
    .{ .f = .ifr_on, .row = 5, .col = 2, .kind = .flag },
    .{ .f = .ifr, .row = 5, .col = 3, .kind = .num, .max = 127 },

    .{ .f = .env_vol, .row = 6, .col = 0, .kind = .page },
    .{ .f = .env_pan, .row = 7, .col = 0, .kind = .page },
    .{ .f = .env_pitch, .row = 8, .col = 0, .kind = .page },

    .{ .f = .b_sheet, .row = 9, .col = 0, .kind = .button },
};

pub const ROWS: u8 = 10;

pub fn slotOf(idx: usize) Slot {
    return FIELDS[@min(idx, FIELDS.len - 1)];
}

/// s102 — is the cursor ON A TEXT FIELD (the NAME)? The one spot the
/// JAM-mode piano yields: text keeps its whole alphabet in both
/// modes, SPACE included. The map, the envelopes and the strip hold
/// no text.
pub fn onTextField(ed: *const Editor) bool {
    return !ed.on_strip and ed.sub == .general and
        slotOf(ed.cur.idx).kind == .name;
}

pub fn indexOf(f: Field) usize {
    for (FIELDS, 0..) |s, i| {
        if (s.f == f) return i;
    }
    return 0;
}

// -------------------------------------------------------------- context

/// What the page can offer the cursor right now — assembled in ONE
/// place (main.zig's bridge), because a context built twice drifts
/// (ordedit's rule). The map refuses sample numbers the song does not
/// have, the way the song screen refuses pattern numbers you cannot
/// play.
pub const Ctx = struct {
    samples: u8 = 0, // how many P## exist (map ceiling; 0 stays legal)
};

// ------------------------------------------------------------ the cursor

pub const Cursor = struct { idx: usize = 0 };

/// Editor state the caller owns (hud.State embeds one).
pub const Editor = struct {
    sub: SubPage = .general,
    /// The cursor stands on the SUB-PAGE STRIP (UP from the content's
    /// top row; DOWN steps back in).
    on_strip: bool = false,
    cur: Cursor = .{},
    /// MAP cursor: which played note (0..119), and which of the row's
    /// two columns (0 = sample, 1 = the note it plays).
    map_row: u8 = 60, // C-5 — where a map edit usually starts
    map_col: u8 = 0,
    map_scroll: u8 = 0,
    /// The envelope pages' node cursor + entry session (envedit's).
    env: envedit.Cursor = .{},
    // smpedit's decimal-entry session (see its Editor for the rules)
    name_len: u8 = 0,
    typing: bool = false,
    digits: u8 = 0,
    sign: signed.Sign = .{},
    /// A refusal with a number in it, which outlives the call that made it.
    why: [64]u8 = undefined,
};

pub fn entryEmpty(ed: *const Editor) bool {
    if (ed.on_strip) return false;
    if (ed.sub.kind() != null) return envedit.entryEmpty(&ed.env);
    if (!ed.typing or ed.digits != 0 or ed.sign.minus) return false;
    if (ed.sub == .map) return ed.map_col == 0;
    return ed.sub == .general and slotOf(ed.cur.idx).kind != .name;
}

fn digitCount(v: i32) u8 {
    var n: u8 = 1;
    var x: u32 = @abs(v);
    while (x >= 10) : (x /= 10) n += 1;
    return n;
}

/// ... and a sample's number, which is hex like every P##.
fn hexDigits(v: u8) u8 {
    return if (v > 0xF) 2 else 1;
}

/// Re-derive what hangs off where the cursor is. Call after any jump
/// the reducer did not make itself (entering the editor, selecting
/// another instrument). Keeps the sub-page — which page you were on is
/// exactly the thing worth remembering across instruments.
pub fn refocus(ed: *Editor, ins: *const Ins) void {
    ed.cur.idx = @min(ed.cur.idx, FIELDS.len - 1);
    ed.map_row = @min(ed.map_row, 119);
    ed.map_col = @min(ed.map_col, 1);
    ed.typing = false;
    ed.digits = 0;
    if (ed.sub.env(ins)) |env| envedit.clampCursor(&ed.env, env);
    if (ed.sub == .general and slotOf(ed.cur.idx).kind == .name)
        ed.name_len = @intCast(@min(ins.name.len, NAME_MAX));
}

// ------------------------------------------------------------ the values

pub fn value(ins: *const Ins, f: Field) i32 {
    return switch (f) {
        .name, .b_clear, .b_clear_notes, .b_osc, .b_sheet => 0,
        .env_vol, .env_pan, .env_pitch => @intFromBool(pageOf(f).?.env(ins).?.on),
        .nna => ins.nna,
        .dct => ins.dct,
        .dca => ins.dca,
        // shown in FILE units (what IT's own editor shows); memory keeps
        // it <<5 (the loader's normalization — see it/loader.zig)
        .fadeout => @intCast(ins.fadeout >> 5),
        .global_vol => ins.global_vol,
        // the instrument byte is INVERTED vs the sample's: bit7 SET
        // means DON'T use (ITTECH; the loader stores it raw)
        .dfp_on => @intFromBool(ins.default_pan & 0x80 == 0),
        .dfp => @min(ins.default_pan & 0x7F, 64),
        .rand_vol => ins.rand_vol,
        .rand_pan => ins.rand_pan,
        .pps => ins.pps,
        .ppc => @min(ins.ppc, 119),
        .ifc_on => @intFromBool(ins.filter_cutoff & 0x80 != 0),
        .ifc => ins.filter_cutoff & 0x7F,
        .ifr_on => @intFromBool(ins.filter_resonance & 0x80 != 0),
        .ifr => ins.filter_resonance & 0x7F,
    };
}

/// Write ONE field into the live instrument, clamped to what the format
/// holds. The only place an instrument's scalars change.
pub fn store(ins: *Ins, f: Field, v: i32) void {
    const u: u32 = @intCast(@max(v, 0));
    switch (f) {
        .name, .b_clear, .b_clear_notes, .b_osc, .b_sheet => {},
        .env_vol, .env_pan, .env_pitch => {}, // `Patch.env_of`: an envelope is stored whole
        .nna => ins.nna = @intCast(@min(u, 3)),
        .dct => ins.dct = @intCast(@min(u, 3)),
        .dca => ins.dca = @intCast(@min(u, 2)),
        // @as first: @min against a comptime 256 NARROWS its result to
        // u9, and the << 5 then wraps at 512 in ReleaseFast (GOTCHAS)
        .fadeout => ins.fadeout = @as(u32, @min(u, 256)) << 5,
        .global_vol => ins.global_vol = @intCast(@min(u, 128)),
        .dfp_on => ins.default_pan = (ins.default_pan & 0x7F) |
            (if (v != 0) @as(u8, 0) else 0x80),
        .dfp => ins.default_pan = (ins.default_pan & 0x80) | @as(u8, @intCast(@min(u, 64))),
        .rand_vol => ins.rand_vol = @intCast(@min(u, 100)),
        .rand_pan => ins.rand_pan = @intCast(@min(u, 64)),
        .pps => ins.pps = @intCast(std.math.clamp(v, -32, 32)),
        .ppc => ins.ppc = @intCast(@min(u, 119)),
        .ifc_on => ins.filter_cutoff = (ins.filter_cutoff & 0x7F) |
            (if (v != 0) @as(u8, 0x80) else 0),
        .ifc => ins.filter_cutoff = (ins.filter_cutoff & 0x80) | @as(u8, @intCast(@min(u, 127))),
        .ifr_on => ins.filter_resonance = (ins.filter_resonance & 0x7F) |
            (if (v != 0) @as(u8, 0x80) else 0),
        .ifr => ins.filter_resonance = (ins.filter_resonance & 0x80) | @as(u8, @intCast(@min(u, 127))),
    }
}

pub fn maxOf(s: Slot) i32 {
    return switch (s.kind) {
        .name, .button, .page => 0,
        .num, .note, .signed => s.max,
        .cycle => if (s.states > 0) @as(i32, s.states) - 1 else 1,
        .flag => 1,
    };
}

// ------------------------------------------------------------ navigation

pub fn moveVert(ed: *Editor, ins: *const Ins, dy: i8) void {
    if (ed.on_strip) {
        if (dy > 0) ed.on_strip = false;
        refocus(ed, ins);
        return;
    }
    switch (ed.sub) {
        .general => {
            const s = slotOf(ed.cur.idx);
            if (dy < 0 and s.row == 0) {
                ed.on_strip = true;
            } else if (dy > 0 and s.row + 1 >= ROWS) {
                return;
            } else {
                ed.cur.idx = nearestInRow(if (dy > 0) s.row + 1 else s.row - 1, s.col);
            }
        },
        .map => {
            if (dy < 0 and ed.map_row == 0) {
                ed.on_strip = true;
            } else {
                const nv = @as(i32, ed.map_row) + dy;
                ed.map_row = @intCast(std.math.clamp(nv, 0, 119));
            }
        },
        .vol, .pan, .pitch => {
            const env = ed.sub.env(ins).?;
            if (!envedit.moveVert(&ed.env, env, dy)) ed.on_strip = true;
        },
    }
    refocus(ed, ins);
}

/// Keep the map cursor's row on screen (the caller owns the scroll —
/// the rack's contract; main.zig's per-frame clamp calls this).
pub fn scrollFollowMap(ed: *Editor, vis: usize) void {
    if (vis == 0) return;
    if (ed.map_row < ed.map_scroll) ed.map_scroll = ed.map_row;
    if (@as(usize, ed.map_row) >= @as(usize, ed.map_scroll) + vis)
        ed.map_scroll = @intCast(@as(usize, ed.map_row) + 1 - @min(vis, 120));
}

/// A bigger vertical jump (PageUp/PageDown on the map walks an OCTAVE —
/// the map's natural stride).
pub fn movePage(ed: *Editor, ins: *const Ins, dy: i8) void {
    if (ed.on_strip or ed.sub != .map) return;
    const nv = @as(i32, ed.map_row) + @as(i32, dy) * 12;
    ed.map_row = @intCast(std.math.clamp(nv, 0, 119));
    refocus(ed, ins);
}

/// LEFT/RIGHT: turn the page on the strip, walk fields/columns below.
pub fn moveHoriz(ed: *Editor, ins: *const Ins, dx: i8) void {
    if (ed.on_strip) {
        const cur = @intFromEnum(ed.sub);
        const nv = std.math.clamp(@as(i32, cur) + dx, 0, @as(i32, N_SUBPAGES - 1));
        ed.sub = @enumFromInt(@as(u8, @intCast(nv)));
        refocus(ed, ins);
        return;
    }
    switch (ed.sub) {
        .general => {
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
        },
        .map => {
            const nv = std.math.clamp(@as(i32, ed.map_col) + dx, 0, 1);
            ed.map_col = @intCast(nv);
        },
        .vol, .pan, .pitch => envedit.moveHoriz(&ed.env, dx),
    }
    refocus(ed, ins);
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

/// True when LEFT would leave the editor entirely (focus back to the
/// rack): column 0 of the content, or the strip standing on its first
/// page — so LEFT walks pages down to GENERAL and then out, and the
/// left edge means the same thing everywhere.
pub fn atLeftEdge(ed: *const Editor) bool {
    if (ed.on_strip) return ed.sub == .general;
    return switch (ed.sub) {
        .general => slotOf(ed.cur.idx).col == 0,
        .map => ed.map_col == 0,
        .vol, .pan, .pitch => envedit.atLeftEdge(&ed.env),
    };
}

// ------------------------------------------------------------- the edits

pub const Set = struct { f: Field, v: i32 };

pub const Patch = union(enum) {
    set: Set,
    name: struct { buf: [NAME_MAX]u8, len: u8 },
    /// One map row's new value (the row is the played note, 0..119).
    map: struct { row: u8, note: u8, sample: u8 },
    /// The whole map at once ('a' spreads the cursor row's relation).
    map_all: [120]itf.NoteMapEntry,
    /// The sub-page's WHOLE envelope (envedit publishes values; the
    /// apply site records packed blobs and stores through storeSafe).
    env: itf.Envelope,
    /// ... and one from its line on GENERAL.
    env_of: struct { page: SubPage, env: itf.Envelope },
};

pub const Action = union(enum) {
    pass, // not this field's alphabet — fall through to the hotkeys
    write: Patch,
    refuse: []const u8, // with the reason, always
    /// ENTER on one of the title row's SLOT BUTTONS: the CALLER runs
    /// the verb on the instrument this editor stands in.
    slot: screens.SlotBtn,
    /// The key was for the cursor, and it has moved.
    moved,
};

/// Which slot verb a BUTTON field is (the swiedit/smpedit twin).
pub fn slotVerbOf(f: Field) screens.SlotBtn {
    return switch (f) {
        .b_clear => .clear,
        .b_osc => .osc,
        .b_sheet => .sheet,
        else => .clear_notes,
    };
}

/// The title row's buttons, in the order the arrows walk them.
pub const SLOT_BTN_FIELDS = [_]Field{ .b_clear, .b_clear_notes, .b_osc };
/// ... and THE BOTTOM ROW's (XXXI), paired with `screens.RARE_BTNS`.
pub const RARE_BTN_FIELDS = [_]Field{.b_sheet};

fn one(f: Field, v: i32) Action {
    return .{ .write = .{ .set = .{ .f = f, .v = v } } };
}

fn mapOne(ed: *const Editor, note: u8, sample: u8) Action {
    return .{ .write = .{ .map = .{ .row = ed.map_row, .note = note, .sample = sample } } };
}

fn digit(ch: u8) ?i32 {
    return if (ch >= '0' and ch <= '9') ch - '0' else null;
}

/// envedit speaks whole envelopes; fold its Action into ours.
fn envAct(a: envedit.Action) Action {
    return switch (a) {
        .pass => .pass,
        .write => |e| .{ .write = .{ .env = e } },
        .refuse => |why| .{ .refuse = why },
    };
}

/// One printable key on whatever the cursor stands on.
pub fn key(ed: *Editor, ins: *const Ins, ctx: Ctx, ch: u8) Action {
    if (ed.on_strip) return .pass; // the strip has no alphabet
    if (ed.sub == .map) return mapKey(ed, ins, ctx, ch);
    if (ed.sub.kind()) |k|
        return envAct(envedit.key(&ed.env, ed.sub.env(ins).?, k, ch));
    if (ed.sub != .general) return .pass;

    const s = slotOf(ed.cur.idx);
    // a BUTTON holds no value: every typing road declines it, or a
    // digit would push a before==after undo record (VIII.3b)
    if (s.kind == .button) return .pass;
    if (pageOf(s.f)) |page| {
        if (ch != 'e') return .pass;
        var nowhere = envedit.Cursor{};
        return switch (envedit.key(&nowhere, page.env(ins).?, page.kind().?, ch)) {
            .write => |env| .{ .write = .{ .env_of = .{ .page = page, .env = env } } },
            else => |a| envAct(a),
        };
    }
    if (s.kind == .name) {
        // text: every printable key belongs to the name, SPACE included
        if (ch < 0x20 or ch > 0x7E) return .pass;
        if (ed.name_len >= NAME_MAX)
            return .{ .refuse = "the name is full (25 characters)" };
        var p: Patch = .{ .name = .{ .buf = @splat(' '), .len = 0 } };
        const keep = @min(ins.name.len, @as(usize, ed.name_len));
        @memcpy(p.name.buf[0..keep], ins.name[0..keep]);
        p.name.buf[ed.name_len] = ch;
        ed.name_len += 1;
        p.name.len = ed.name_len;
        return .{ .write = p };
    }
    const cur = value(ins, s.f);
    if (ch == '.') {
        ed.typing = true;
        ed.digits = 0;
        ed.sign = .{};
        return one(s.f, 0);
    }
    if (s.kind == .signed) {
        // the other sign: pitch-pan drifts the OTHER way
        const v = signed.key(ed, ch, cur, 10) orelse return .pass;
        return one(s.f, std.math.clamp(v, -maxOf(s), maxOf(s)));
    }
    const d = digit(ch) orelse return .pass;
    if (s.kind == .cycle or s.kind == .flag) {
        const n = maxOf(s);
        if (d > n) return .{ .refuse = "no such setting here" };
        ed.typing = false;
        ed.digits = 0;
        return one(s.f, d);
    }
    // decimal entry, the spreadsheet rule (smpedit): first digit
    // replaces, the rest append
    const fresh = !ed.typing or ed.digits == 0;
    const base: i64 = if (fresh) 0 else @abs(cur);
    const raw: i64 = base * 10 + d;
    ed.typing = true;
    ed.digits = if (fresh) 1 else ed.digits + 1;
    const lim: i64 = @intCast(maxOf(s));
    return one(s.f, @intCast(@min(raw, lim)));
}

/// The map's alphabet: hex digits build a SAMPLE number on column 0, '.'
/// clears it, SHIFT+A spreads the row's relation over all 120 keys.
fn mapKey(ed: *Editor, ins: *const Ins, ctx: Ctx, ch: u8) Action {
    const e = ins.note_map[ed.map_row];
    if (ch == 'A') return spread(ed, ins);
    if (ch == '.') {
        if (ed.map_col != 0) return .pass;
        ed.typing = true;
        ed.digits = 0;
        ed.sign = .{};
        return mapOne(ed, e.note, 0);
    }
    if (ed.map_col != 0) // the note column nudges, not types
        return if (ch == 'a') .{ .refuse = "SHIFT+A spreads this row to every key" } else .pass;
    const d: u32 = switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        else => return .pass,
    };
    // two digits are a whole number: the next one begins another
    const fresh = !ed.typing or ed.digits == 0 or ed.digits >= 2;
    const raw: u32 = if (fresh) d else @as(u32, e.sample) * 16 + d;
    ed.typing = true;
    ed.digits = if (fresh) 1 else ed.digits + 1;
    if (raw > ctx.samples) {
        // a sample the song does not have is not one you meant (the
        // song screen's pattern-number rule) — but keep the session, so
        // typing "1" then "7" in a 3-sample song leaves 1, not 17
        ed.digits -|= 1;
        return .{ .refuse = std.fmt.bufPrint(&ed.why, "the last sample is P{X:0>2} - there is no P{X:0>2}", .{
            ctx.samples, raw,
        }) catch "no such sample" };
    }
    return mapOne(ed, e.note, @intCast(raw));
}

/// SHIFT+A — apply the cursor row's {sample, transpose} relation to every
/// key: THE way a one-sample instrument gets its whole map after the
/// sample number is typed once.
fn spread(ed: *Editor, ins: *const Ins) Action {
    const e = ins.note_map[ed.map_row];
    const offset: i32 = @as(i32, e.note) - @as(i32, ed.map_row);
    var p: Patch = .{ .map_all = undefined };
    for (&p.map_all, 0..) |*m, n| {
        m.* = .{
            .note = @intCast(std.math.clamp(@as(i32, @intCast(n)) + offset, 0, 119)),
            .sample = e.sample,
        };
    }
    ed.typing = false;
    ed.digits = 0;
    return .{ .write = p };
}

pub const Cmd = enum {
    activate, // ENTER: toggle a flag / walk a cycle / map: note = self / env: +node
    backspace, // NAME: drop a character; numbers: a digit; env: -node
};

pub fn command(ed: *Editor, ins: *const Ins, cmd: Cmd) Action {
    if (ed.on_strip) return .pass; // ENTER on the strip is DOWN's job (nav)
    if (ed.sub.kind()) |k| {
        const env = ed.sub.env(ins).?;
        return envAct(switch (cmd) {
            .activate => envedit.insert(&ed.env, env, k),
            .backspace => envedit.backspace(&ed.env, env, k),
        });
    }
    if (ed.sub == .map) {
        const e = ins.note_map[ed.map_row];
        switch (cmd) {
            .activate => {
                // reset the row: this key plays ITSELF (identity)
                ed.typing = false;
                ed.digits = 0;
                if (e.note == ed.map_row) return .{ .refuse = "already plays the written note" };
                return mapOne(ed, ed.map_row, e.sample);
            },
            .backspace => {
                if (ed.map_col != 0) return .pass;
                if (!ed.typing) ed.digits = hexDigits(e.sample);
                ed.typing = true;
                ed.sign = .{};
                if (ed.digits == 0) return .pass;
                ed.digits -= 1;
                return mapOne(ed, e.note, e.sample / 16);
            },
        }
    }
    if (ed.sub != .general) return .pass;
    const s = slotOf(ed.cur.idx);
    switch (cmd) {
        .activate => {
            switch (s.kind) {
                .button => return .{ .slot = slotVerbOf(s.f) },
                .page => { // onto its first node
                    ed.sub = pageOf(s.f).?;
                    ed.env = .{};
                    refocus(ed, ins);
                    return .moved;
                },
                .flag => return one(s.f, value(ins, s.f) ^ 1),
                .cycle => {
                    const n: i32 = if (s.states > 0) s.states else 2;
                    ed.typing = false;
                    ed.digits = 0;
                    return one(s.f, @mod(value(ins, s.f) + 1, n));
                },
                else => return .pass,
            }
        },
        .backspace => {
            if (s.kind == .name) {
                if (ed.name_len == 0) return .pass;
                var p: Patch = .{ .name = .{ .buf = @splat(' '), .len = 0 } };
                const keep = @min(ins.name.len, @as(usize, ed.name_len));
                @memcpy(p.name.buf[0..keep], ins.name[0..keep]);
                ed.name_len -= 1;
                p.name.buf[ed.name_len] = ' ';
                p.name.len = ed.name_len;
                return .{ .write = p };
            }
            if (s.kind == .cycle or s.kind == .flag or s.kind == .button or s.kind == .page) return .pass;
            if (ed.typing and ed.digits == 0 and ed.sign.minus) {
                ed.typing = false; // only the minus was there
                ed.sign = .{};
                return .pass;
            }
            if (!ed.typing) ed.digits = digitCount(value(ins, s.f));
            ed.typing = true;
            if (ed.digits <= 1) ed.sign = .{}; // the minus goes with the last digit
            if (ed.digits == 0) return .pass;
            ed.digits -= 1;
            return one(s.f, @divTrunc(value(ins, s.f), 10));
        },
    }
}

/// Shift+arrow nudge. Fields: ±1 fine, ±16 coarse (cycles wrap); the
/// pitch-pan CENTER's coarse step is an OCTAVE (it is a note). On the
/// map, the nudge works the COLUMN: sample ±1/±10, played note ±1
/// semitone / ±12 an octave. On the envelope pages the four arrows
/// DRAG THE NODE 2D — the caller's ±1 is the tick axis and its ±16
/// (the coarse pair) is the value axis, so the dot moves the way the
/// arrow points.
pub fn nudge(ed: *Editor, ins: *const Ins, ctx: Ctx, delta: i16) Action {
    if (ed.on_strip) return .pass;
    const coarse = delta > 1 or delta < -1;
    const dir: i32 = if (delta > 0) 1 else -1;
    if (ed.sub.kind()) |k| {
        const env = ed.sub.env(ins).?;
        const dtick: i8 = if (coarse) 0 else @intCast(dir);
        const dval: i8 = if (coarse) @intCast(dir) else 0;
        return envAct(envedit.nudge(&ed.env, env, k, dtick, dval));
    }
    if (ed.sub == .map) {
        const e = ins.note_map[ed.map_row];
        ed.typing = false;
        ed.digits = 0;
        if (ed.map_col == 0) {
            const step: i32 = if (coarse) dir * 16 else dir; // a hex number's first digit
            const nv = std.math.clamp(@as(i32, e.sample) + step, 0, @as(i32, ctx.samples));
            if (nv == e.sample) return .pass;
            return mapOne(ed, e.note, @intCast(nv));
        }
        const step: i32 = if (coarse) dir * 12 else dir;
        const nv = std.math.clamp(@as(i32, e.note) + step, 0, 119);
        if (nv == e.note) return .pass;
        return mapOne(ed, @intCast(nv), e.sample);
    }
    if (ed.sub != .general) return .pass;
    const s = slotOf(ed.cur.idx);
    if (s.kind == .name or s.kind == .button or s.kind == .page) return .pass;
    ed.typing = false;
    ed.digits = 0;
    const cur = value(ins, s.f);
    if (s.kind == .cycle or s.kind == .flag) {
        const n: i32 = maxOf(s) + 1;
        return one(s.f, @mod(cur + dir, n)); // switches WRAP
    }
    const step: i32 = if (s.kind == .note and coarse)
        dir * 12
    else if (coarse)
        dir * 16
    else
        dir;
    return one(s.f, std.math.clamp(cur + step, s.min, s.max));
}

// -------------------------------------------------------- what it MEANS
//
// The comfort half (m64's rule: the UI explains itself) — and for an
// instrument, the TEACHING half: these sentences are where IT's
// instrument semantics live on screen. Fields playback does not honor
// yet say so plainly, with the plan item that will (the smpedit
// auto-vibrato precedent).

pub fn describe(ins: *const Ins, ed: *const Editor, buf: []u8) []const u8 {
    if (ed.on_strip) return describeStrip(ins, ed.sub, buf);
    if (ed.sub == .map) return describeMap(ins, ed, buf);
    if (ed.sub.kind()) |k|
        return envedit.describe(&ed.env, ed.sub.env(ins).?, k, buf);
    const s = slotOf(ed.cur.idx);
    if (entryEmpty(ed))
        return fmt(buf, "{s}: empty - type the new number (the old one is gone)", .{fieldLabel(s.f)});
    const v = value(ins, s.f);
    return switch (s.f) {
        .name => "instrument name, 25 characters - ENTER to type it",
        .b_clear => "CLEAR: blank THIS slot and touch nothing else - every cell keeps the number it types",
        .b_clear_notes => "CLEAR+NOTES: blank the slot AND wipe every cell that used it - note, volume and effect",
        .b_osc => "OSC: the scope band - normal, large, held scale, off - it draws what the keyboard plays (ALT+O does the same)",
        .b_sheet => screens.SHEET_HINT,
        .env_vol, .env_pan, .env_pitch => fmt(buf, "{s}: {s}, {d} nodes - ENTER opens them, e switches it {s}", .{
            fieldLabel(s.f), @as([]const u8, if (v == 1) "on" else "off"), pageOf(s.f).?.env(ins).?.nodes, @as([]const u8, if (v == 1) "off" else "on"),
        }),
        .nna => switch (v) {
            0 => "NNA CUT: a new note on the channel stops this one dead",
            1 => "NNA CONTINUE: a new note moves this one to a background voice, still ringing",
            2 => "NNA NOTE-OFF: a new note RELEASES the old one (sustain ends, fade begins)",
            else => "NNA FADE: a new note fades the old one out at the FADEOUT rate",
        },
        .dct => switch (v) {
            0 => "DUPLICATE CHECK off: stacked identical notes all ring",
            1 => "DCT NOTE: the same written note again fires the DCA action on the old voice",
            2 => "DCT SAMPLE: the same sample again fires the DCA action (same instrument only)",
            else => "DCT INSTRUMENT: this instrument again fires the DCA action on the old voice",
        },
        .dca => fmt(buf, "DCA {s}: the voice DCT catches is {s}{s}", .{
            switch (v) {
                0 => @as([]const u8, "CUT"),
                1 => "NOTE-OFF",
                else => "FADE",
            },
            switch (v) {
                0 => @as([]const u8, "stopped dead"),
                1 => "released",
                else => "faded out",
            },
            @as([]const u8, if (ins.dct == 0) " - but DCT is OFF, so it never fires" else ""),
        }),
        .fadeout => if (v == 0)
            "FADEOUT 0: a released note with no volume envelope rings forever"
        else
            fmt(buf, "FADEOUT {d}: a released note reaches silence in ~{d} ticks (~{d:.1}s at 50 Hz)", .{
                v,                                                      @divTrunc(@as(i32, 1024), v) + 1, // 65536 / (file<<6)
                @as(f64, 1024.0) / (@as(f64, @floatFromInt(v)) * 50.0),
            }),
        .global_vol => fmt(buf, "INSTRUMENT VOLUME {d}/128 - scales every note this instrument plays", .{v}),
        .dfp_on => if (v == 1)
            fmt(buf, "DEFAULT PAN ON: notes move the channel to {s} - unless the sample sets its own", .{
                panName(value(ins, .dfp)),
            })
        else
            "DEFAULT PAN off: notes keep whatever pan the channel already has",
        .dfp => fmt(buf, "DEFAULT PAN {d} = {s} (0 left, 32 centre, 64 right){s}", .{
            v,                                                                                       panName(v),
            @as([]const u8, if (value(ins, .dfp_on) == 0) " - the switch beside it is OFF" else ""),
        }),
        .rand_vol => if (v == 0)
            "RANDOM VOLUME 0: every note starts at full strength"
        else
            fmt(buf, "RANDOM VOLUME {d}%: every note draws a fresh level within +-{d}% (IT caps at the gv ceiling)", .{ v, v }),
        .rand_pan => if (v == 0)
            "RANDOM PAN 0: every note lands where the pan says"
        else
            fmt(buf, "RANDOM PAN {d}: every note lands up to {d} pan steps off its pan, either side", .{ v, v }),
        .pps => if (v == 0)
            "PITCH-PAN 0: pitch does not move the pan ('-' flips the sign)"
        else blk: {
            var nb: [3]u8 = undefined;
            _ = itf.noteText(@intCast(value(ins, .ppc) + 1), &nb);
            break :blk fmt(buf, "PITCH-PAN {d}: notes above {s} drift {s} ('-' flips)", .{
                v,                                                                              &nb,
                @as([]const u8, if (v > 0) "right, below it left" else "left, below it right"),
            });
        },
        .ppc => blk: {
            var nb: [3]u8 = undefined;
            _ = itf.noteText(@intCast(v + 1), &nb);
            break :blk fmt(buf, "PITCH-PAN CENTER {s}: the key where the pitch-pan drift sits centred", .{&nb});
        },
        .ifc_on => if (v == 1)
            fmt(buf, "FILTER CUTOFF armed: every note opens the lowpass at {d}/127 (Zxx moves it)", .{
                value(ins, .ifc),
            })
        else
            "FILTER CUTOFF off: notes keep the channel's cutoff (Zxx or the previous sound's)",
        .ifc => fmt(buf, "FILTER CUTOFF {d}/127 - 0 dark, 127 open; 127 with no resonance = no filter{s}", .{
            v,
            @as([]const u8, if (value(ins, .ifc_on) == 0) " (switch OFF)" else ""),
        }),
        .ifr_on => if (v == 1)
            fmt(buf, "FILTER RESONANCE armed at {d}/127: the lowpass rings at its edge", .{
                value(ins, .ifr),
            })
        else
            "FILTER RESONANCE off: notes keep the channel's resonance",
        .ifr => fmt(buf, "FILTER RESONANCE {d}/127 - peak at the cutoff, 111+ screams{s}", .{
            v,
            @as([]const u8, if (value(ins, .ifr_on) == 0) " (switch OFF)" else ""),
        }),
    };
}

fn describeStrip(ins: *const Ins, sub: SubPage, buf: []u8) []const u8 {
    return switch (sub) {
        .general => "GENERAL - how this instrument behaves (DOWN edits; LEFT/RIGHT turn the page)",
        .map => "SAMPLE MAP - which sample each key plays, and at which note (DOWN edits)",
        .vol, .pan, .pitch => blk: {
            const e = sub.env(ins).?;
            const what: []const u8 = switch (sub) {
                .vol => "VOLUME ENVELOPE",
                .pan => "PAN ENVELOPE",
                else => if (e.filter) "FILTER ENVELOPE (the pitch slot, filter-flagged)" else "PITCH ENVELOPE",
            };
            if (!e.on)
                break :blk fmt(buf, "{s} - off (DOWN edits the nodes; 'e' arms it)", .{what});
            break :blk fmt(buf, "{s} - ON, {d} nodes{s}{s}{s} (DOWN edits the nodes)", .{
                what,                                                e.nodes,
                @as([]const u8, if (e.sustain) ", sustain" else ""), @as([]const u8, if (e.loop) ", loop" else ""),
                @as([]const u8, if (e.carry) ", carry" else ""),
            });
        },
    };
}

fn describeMap(ins: *const Ins, ed: *const Editor, buf: []u8) []const u8 {
    const e = ins.note_map[ed.map_row];
    var kb: [3]u8 = undefined;
    _ = itf.noteText(@intCast(@as(u32, ed.map_row) + 1), &kb);
    if (entryEmpty(ed))
        return fmt(buf, "{s}: empty - type the sample's number, hex (0 = none)", .{&kb});
    if (e.sample == 0)
        return fmt(buf, "{s} plays NOTHING (sample 0) - type a sample's number, hex", .{&kb});
    var nb: [3]u8 = undefined;
    _ = itf.noteText(@intCast(@as(u32, e.note) + 1), &nb);
    const off = @as(i32, e.note) - @as(i32, ed.map_row);
    var rel: [32]u8 = undefined;
    const rel_s: []const u8 = if (off == 0)
        "as written"
    else if (off == 12)
        "an octave up"
    else if (off == -12)
        "an octave down"
    else
        std.fmt.bufPrint(&rel, "{d} semitone{s} {s}", .{
            @abs(off),
            if (@abs(off) == 1) "" else "s",
            @as([]const u8, if (off > 0) "up" else "down"),
        }) catch "shifted";
    return fmt(buf, "{s} plays P{X:0>2} at {s} ({s}) - SHIFT+A spreads this to every key", .{
        &kb, e.sample, &nb, rel_s,
    });
}

fn fmt(buf: []u8, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, f, args) catch "";
}

pub fn fieldLabel(f: Field) []const u8 {
    return switch (f) {
        .name => "NAME",
        .b_clear => "CLEAR",
        .b_clear_notes => "CLEAR+NOTES",
        .b_osc => "OSC",
        .b_sheet => "SHEET",
        .env_vol => "VOLUME ENVELOPE",
        .env_pan => "PAN ENVELOPE",
        .env_pitch => "PITCH ENVELOPE",
        .nna => "NEW NOTE ACTION",
        .dct => "DUPLICATE CHECK",
        .dca => "DUPLICATE ACTION",
        .fadeout => "FADEOUT",
        .global_vol => "INSTRUMENT VOLUME",
        .dfp_on, .dfp => "DEFAULT PAN",
        .rand_vol => "RANDOM VOLUME",
        .rand_pan => "RANDOM PAN",
        .pps => "PITCH-PAN SEPARATION",
        .ppc => "PITCH-PAN CENTER",
        .ifc_on, .ifc => "FILTER CUTOFF",
        .ifr_on, .ifr => "FILTER RESONANCE",
    };
}

pub fn panName(v: i32) []const u8 {
    return if (v == 32) "CENTRE" else if (v < 32) "left of centre" else "right of centre";
}

// ---------------------------------------------------------------- tests

const t = std.testing;

test "THE SLOT'S BUTTONS: an I## gets the two that need no file" {
    try t.expectEqual(SLOT_BTN_FIELDS.len, screens.SLOT_BTNS_PLAIN.len);
    for (SLOT_BTN_FIELDS, screens.SLOT_BTNS_PLAIN) |f, want|
        try t.expectEqual(want, slotVerbOf(f));
    // ... and NOT the file pair: DUET has no .iti format, so offering
    // LOAD/SAVE here would be a button that could only ever refuse.
    // Three, since XVIII.h: the two verbs plus the page's own [OSC].
    try t.expectEqual(@as(usize, 3), SLOT_BTN_FIELDS.len);
    try t.expectEqual(screens.SlotBtn.osc, slotVerbOf(.b_osc));
    try t.expectEqual(RARE_BTN_FIELDS.len, screens.RARE_BTNS.len);
    for (RARE_BTN_FIELDS, screens.RARE_BTNS) |f, want|
        try t.expectEqual(want, slotVerbOf(f));
    var ed = Editor{};
    const ins = itf.blankInstrument();
    ed.cur.idx = indexOf(.b_clear);
    try t.expectEqual(screens.SlotBtn.clear, command(&ed, &ins, .activate).slot);
    try t.expectEqual(@as(i32, 0), value(&ins, .b_clear_notes));
    try t.expectEqual(Action.pass, key(&ed, &ins, .{}, '5'));
    try t.expectEqual(Action.pass, nudge(&ed, &ins, .{}, 1));
}

fn testIns() Ins {
    var ins = Ins{ .name = "lead" };
    for (&ins.note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    return ins;
}

const CTX = Ctx{ .samples = 3 };

fn applyPatch(ins: *Ins, p: Patch) void {
    switch (p) {
        .set => |s| store(ins, s.f, s.v),
        .name => {},
        .map => |m| ins.note_map[m.row] = .{ .note = m.note, .sample = m.sample },
        .map_all => |m| ins.note_map = m,
        // the envelope rides the one live store path (main does too)
        .env => |e| envedit.storeSafe(&ins.vol_env, e),
        .env_of => |o| envedit.storeSafe(@constCast(o.page.env(ins).?), o.env),
    }
}

test "the envelopes' lines: DOWN off CUTOFF walks them, ENTER opens the page, e is the switch" {
    var ins = testIns();
    for ([_]Field{ .env_vol, .env_pan, .env_pitch }, [_]SubPage{ .vol, .pan, .pitch }) |f, page| {
        var ed = Editor{};
        ed.cur.idx = indexOf(.ifr);
        while (slotOf(ed.cur.idx).f != f) moveVert(&ed, &ins, 1);
        try t.expect(atLeftEdge(&ed));
        const was = page.env(&ins).?.on;
        try expectWrite(&ins, key(&ed, &ins, .{}, 'e'));
        try t.expectEqual(!was, page.env(&ins).?.on);
        try t.expect(page.env(&ins).?.nodes >= envedit.NODES_MIN);
        // nothing else it could type, and no number to nudge
        for ("05s.l") |ch| try t.expectEqual(Action.pass, key(&ed, &ins, .{}, ch));
        try t.expectEqual(Action.pass, nudge(&ed, &ins, .{}, 1));
        try t.expectEqual(Action.pass, command(&ed, &ins, .backspace));
        try t.expectEqual(SubPage.general, ed.sub);
        try t.expectEqual(Action.moved, command(&ed, &ins, .activate));
        try t.expectEqual(page, ed.sub);
        try t.expect(!ed.on_strip and ed.env.node == 0);
    }
}

test "THE BOTTOM ROW: DOWN off the envelopes lands on [SHEET], UP walks back" {
    const ins = testIns();
    var ed = Editor{};
    ed.cur.idx = indexOf(.env_pitch);
    moveVert(&ed, &ins, 1);
    try t.expectEqual(Field.b_sheet, slotOf(ed.cur.idx).f);
    moveVert(&ed, &ins, 1); // the floor holds
    try t.expectEqual(Field.b_sheet, slotOf(ed.cur.idx).f);
    try t.expectEqual(screens.SlotBtn.sheet, command(&ed, &ins, .activate).slot);
    try t.expectEqual(Action.pass, key(&ed, &ins, .{}, '5'));
    try t.expectEqual(Action.pass, nudge(&ed, &ins, .{}, 1));
    moveVert(&ed, &ins, -1);
    try t.expectEqual(Field.env_pitch, slotOf(ed.cur.idx).f);
}

fn expectWrite(ins: *Ins, a: Action) !void {
    switch (a) {
        .write => |p| applyPatch(ins, p),
        else => return error.NotWritten,
    }
}

test "the GENERAL grid is walkable: arrows reach every field" {
    const ins = testIns();
    var ed = Editor{};
    var seen: [FIELDS.len]bool = @splat(false);
    var row: u8 = 0;
    while (row < ROWS) : (row += 1) {
        if (row > 0) moveVert(&ed, &ins, 1);
        var guard: usize = 0;
        while (guard < FIELDS.len) : (guard += 1) moveHoriz(&ed, &ins, -1);
        try t.expect(atLeftEdge(&ed));
        guard = 0;
        while (guard < FIELDS.len) : (guard += 1) {
            seen[ed.cur.idx] = true;
            moveHoriz(&ed, &ins, 1);
        }
    }
    for (seen) |s| try t.expect(s);
}

test "the strip is a stop: UP from the top, LEFT/RIGHT turn, DOWN re-enters" {
    const ins = testIns();
    var ed = Editor{};
    try t.expect(!ed.on_strip);
    moveVert(&ed, &ins, -1); // from the name row
    try t.expect(ed.on_strip);
    try t.expect(atLeftEdge(&ed)); // GENERAL: LEFT here exits to the rack
    moveHoriz(&ed, &ins, 1);
    try t.expectEqual(SubPage.map, ed.sub);
    try t.expect(!atLeftEdge(&ed) or !ed.on_strip);
    moveVert(&ed, &ins, 1); // DOWN into the map
    try t.expect(!ed.on_strip);
    moveVert(&ed, &ins, -1); // back up: the map's top row is wherever
    var guard: usize = 0; // the cursor was — walk it to 0 first
    while (guard < 130) : (guard += 1) moveVert(&ed, &ins, -1);
    try t.expect(ed.on_strip);
    // the envelope pages enter too (I.2c): DOWN lands on the node
    // cursor and UP from node 0 hands the strip back
    moveHoriz(&ed, &ins, 1);
    try t.expectEqual(SubPage.vol, ed.sub);
    moveVert(&ed, &ins, 1);
    try t.expect(!ed.on_strip);
    moveVert(&ed, &ins, -1);
    try t.expect(ed.on_strip);
    // ... and the strip clamps at PITCH
    moveHoriz(&ed, &ins, 1);
    moveHoriz(&ed, &ins, 1);
    moveHoriz(&ed, &ins, 1);
    try t.expectEqual(SubPage.pitch, ed.sub);
}

test "decimal entry clamps to the field: fadeout types in FILE units" {
    var ins = testIns();
    var ed = Editor{};
    ed.cur.idx = indexOf(.fadeout);
    for ("37") |ch| try expectWrite(&ins, key(&ed, &ins, CTX, ch));
    try t.expectEqual(@as(u32, 37 << 5), ins.fadeout); // memory keeps <<5
    try t.expectEqual(@as(i32, 37), value(&ins, .fadeout));
    for ("99") |ch| try expectWrite(&ins, key(&ed, &ins, CTX, ch));
    try t.expectEqual(@as(i32, 256), value(&ins, .fadeout)); // 3799 -> cap
}

test "the instrument pan switch is INVERTED on disk and honest on screen" {
    var ins = testIns();
    try t.expectEqual(@as(u8, 32 | 0x80), ins.default_pan); // don't use
    try t.expectEqual(@as(i32, 0), value(&ins, .dfp_on));
    store(&ins, .dfp_on, 1);
    try t.expectEqual(@as(u8, 32), ins.default_pan); // bit7 CLEAR = use
    try t.expectEqual(@as(i32, 1), value(&ins, .dfp_on));
    store(&ins, .dfp, 64);
    try t.expectEqual(@as(u8, 64), ins.default_pan);
    store(&ins, .dfp_on, 0);
    try t.expectEqual(@as(u8, 64 | 0x80), ins.default_pan); // value kept
}

test "pitch-pan separation: '-' flips, nudges clamp at ±32" {
    var ins = testIns();
    var ed = Editor{};
    ed.cur.idx = indexOf(.pps);
    for ("7") |ch| try expectWrite(&ins, key(&ed, &ins, CTX, ch));
    try t.expectEqual(@as(i8, 7), ins.pps);
    try expectWrite(&ins, key(&ed, &ins, CTX, '-'));
    try t.expectEqual(@as(i8, -7), ins.pps);
    var i: usize = 0;
    while (i < 5) : (i += 1) _ = try expectWrite(&ins, nudge(&ed, &ins, CTX, -16));
    try t.expectEqual(@as(i8, -32), ins.pps); // clamped, not wrapped
}

test "XXXV.3: -12 as it is printed, on the pitch-pan field and in a pan envelope" {
    var ins = testIns();
    var ed = Editor{};
    ed.cur.idx = indexOf(.pps);
    for ([_]i8{ 0, 7, -7 }) |from| {
        ins.pps = from;
        refocus(&ed, &ins);
        for ("-12") |ch| try expectWrite(&ins, key(&ed, &ins, CTX, ch));
        try t.expectEqual(@as(i8, -12), ins.pps);
        // BKSP takes the digits and then the minus, so what follows is a number
        try expectWrite(&ins, command(&ed, &ins, .backspace));
        try t.expectEqual(@as(i8, -1), ins.pps);
        try expectWrite(&ins, command(&ed, &ins, .backspace));
        try expectWrite(&ins, key(&ed, &ins, CTX, '5'));
        try t.expectEqual(@as(i8, 5), ins.pps);
    }
    // the box shows the number a lone minus has turned, never a blank
    refocus(&ed, &ins);
    try expectWrite(&ins, key(&ed, &ins, CTX, '-'));
    try t.expectEqual(@as(i8, -5), ins.pps);
    try t.expect(!entryEmpty(&ed));
    try t.expect(command(&ed, &ins, .backspace) == .pass);
    try expectWrite(&ins, key(&ed, &ins, CTX, '9'));
    try t.expectEqual(@as(i8, 9), ins.pps);
}

test "NNA cycles on ENTER, and a digit picks a state directly" {
    var ins = testIns();
    var ed = Editor{};
    ed.cur.idx = indexOf(.nna);
    try expectWrite(&ins, command(&ed, &ins, .activate));
    try t.expectEqual(@as(u8, 1), ins.nna); // continue
    try expectWrite(&ins, key(&ed, &ins, CTX, '3'));
    try t.expectEqual(@as(u8, 3), ins.nna); // fade
    try t.expect(key(&ed, &ins, CTX, '9') == .refuse);
}

test "map: digits type the sample, and the song's count is the ceiling" {
    var ins = testIns();
    var ed = Editor{ .sub = .map, .map_row = 60 };
    try expectWrite(&ins, key(&ed, &ins, CTX, '2'));
    try t.expectEqual(@as(u8, 2), ins.note_map[60].sample);
    // 2 then 9 would be 29 — beyond the 3 samples the ctx names
    try t.expect(key(&ed, &ins, CTX, '9') == .refuse);
    try t.expectEqual(@as(u8, 2), ins.note_map[60].sample);
    // '.' empties: sample 0 = this key plays nothing
    try expectWrite(&ins, key(&ed, &ins, CTX, '.'));
    try t.expectEqual(@as(u8, 0), ins.note_map[60].sample);
}

test "XXXV.5: the map's sample number is typed, taken back and refused in hex" {
    const ctx = Ctx{ .samples = 0x1A };
    var ins = testIns();
    var ed = Editor{ .sub = .map, .map_row = 60 };
    const Say = struct { keys: []const u8, want: u8 };
    for ([_]Say{ .{ .keys = "0a", .want = 0x0A }, .{ .keys = "1a", .want = 0x1A }, .{ .keys = "f", .want = 0x0F }, .{ .keys = "10", .want = 0x10 } }) |say| {
        ed.typing = false;
        for (say.keys) |ch| try expectWrite(&ins, key(&ed, &ins, ctx, ch));
        try t.expectEqual(say.want, ins.note_map[60].sample);
    }
    // two digits are a number, so one typed over another needs no BKSP
    for ("0a1a") |ch| try expectWrite(&ins, key(&ed, &ins, ctx, ch));
    try t.expectEqual(@as(u8, 0x1A), ins.note_map[60].sample);
    for ("10") |ch| try expectWrite(&ins, key(&ed, &ins, ctx, ch));
    // BKSP: one hex digit, on a number typed just now and on one that stood there
    try expectWrite(&ins, command(&ed, &ins, .backspace));
    try t.expectEqual(@as(u8, 0x01), ins.note_map[60].sample);
    ins.note_map[60].sample = 0x1A;
    ed.typing = false;
    try expectWrite(&ins, command(&ed, &ins, .backspace));
    try t.expectEqual(@as(u8, 0x01), ins.note_map[60].sample);
    try expectWrite(&ins, key(&ed, &ins, ctx, '9')); // ... and typing goes on there
    try t.expectEqual(@as(u8, 0x19), ins.note_map[60].sample);
    ed.typing = false;
    try expectWrite(&ins, key(&ed, &ins, ctx, '1'));
    const no = key(&ed, &ins, ctx, 'b');
    try t.expectEqualStrings("the last sample is P1A - there is no P1B", no.refuse);
    try t.expectEqual(@as(u8, 0x01), ins.note_map[60].sample);
    // SHIFT+UP/DOWN is the first digit, as on every hex number
    try expectWrite(&ins, nudge(&ed, &ins, ctx, 16));
    try t.expectEqual(@as(u8, 0x11), ins.note_map[60].sample);
    try expectWrite(&ins, nudge(&ed, &ins, ctx, -16));
    try t.expectEqual(@as(u8, 0x01), ins.note_map[60].sample);
    // no other letter is a digit, and the note column has none at all
    for ("ghzBF") |ch| try t.expect(key(&ed, &ins, ctx, ch) == .pass);
    ed.map_col = 1;
    for ("019bcdef") |ch| try t.expect(key(&ed, &ins, ctx, ch) == .pass);
    try t.expect(std.mem.indexOf(u8, key(&ed, &ins, ctx, 'a').refuse, "SHIFT+A") != null);
    try t.expectEqual(@as(u8, 0x01), ins.note_map[60].sample);
}

test "map: shift-nudges transpose the played note, ENTER resets it" {
    var ins = testIns();
    var ed = Editor{ .sub = .map, .map_row = 60, .map_col = 1 };
    try expectWrite(&ins, nudge(&ed, &ins, CTX, -16)); // coarse = an octave
    try t.expectEqual(@as(u8, 48), ins.note_map[60].note);
    try expectWrite(&ins, nudge(&ed, &ins, CTX, 1));
    try t.expectEqual(@as(u8, 49), ins.note_map[60].note);
    try expectWrite(&ins, command(&ed, &ins, .activate)); // identity
    try t.expectEqual(@as(u8, 60), ins.note_map[60].note);
    try t.expect(command(&ed, &ins, .activate) == .refuse); // already
    // the top of the keyboard clamps instead of wrapping
    ed.map_row = 119;
    var i: usize = 0;
    while (i < 12) : (i += 1) _ = nudge(&ed, &ins, CTX, 16);
    try t.expectEqual(@as(u8, 119), ins.note_map[119].note);
}

test "SHIFT+A spreads the cursor row's relation over all 120 keys, from both columns" {
    var ins = testIns();
    var ed = Editor{ .sub = .map, .map_row = 60 };
    // give C-5 the relation: sample 2, an octave down
    try expectWrite(&ins, key(&ed, &ins, CTX, '2'));
    ed.map_col = 1;
    try expectWrite(&ins, nudge(&ed, &ins, CTX, -16));
    var other = ins;
    try expectWrite(&ins, key(&ed, &ins, CTX, 'A'));
    ed.map_col = 0;
    try expectWrite(&other, key(&ed, &other, CTX, 'A'));
    for (ins.note_map, other.note_map) |a, b| try t.expectEqual(a, b);
    try t.expectEqual(@as(u8, 2), ins.note_map[0].sample);
    try t.expectEqual(@as(u8, 0), ins.note_map[0].note); // clamped at 0
    try t.expectEqual(@as(u8, 48), ins.note_map[60].note);
    try t.expectEqual(@as(u8, 107), ins.note_map[119].note);
    try t.expectEqual(@as(u8, 2), ins.note_map[119].sample);
}

test "every field describes itself, in every state" {
    var ins = testIns();
    var buf: [200]u8 = undefined;
    var ed = Editor{};
    for (0..FIELDS.len) |i| {
        ed.cur.idx = i;
        const s = slotOf(i);
        var v: i32 = s.min;
        const max = @min(maxOf(s), s.min + 8);
        while (v <= max) : (v += 1) {
            store(&ins, s.f, v);
            try t.expect(describe(&ins, &ed, &buf).len > 0);
        }
    }
    // the strip, on every page, envelopes on and off
    ed.on_strip = true;
    ins.vol_env.on = true;
    ins.vol_env.nodes = 4;
    ins.vol_env.sustain = true;
    ins.pitch_env.filter = true;
    for (std.enums.values(SubPage)) |sub| {
        ed.sub = sub;
        try t.expect(describe(&ins, &ed, &buf).len > 0);
    }
    // map rows: empty, identity, shifted
    ed.on_strip = false;
    ed.sub = .map;
    ed.map_row = 60;
    ins.note_map[60] = .{ .note = 60, .sample = 0 };
    try t.expect(describe(&ins, &ed, &buf).len > 0);
    ins.note_map[60] = .{ .note = 60, .sample = 1 };
    try t.expect(describe(&ins, &ed, &buf).len > 0);
    ins.note_map[60] = .{ .note = 45, .sample = 2 };
    try t.expect(std.mem.indexOf(u8, describe(&ins, &ed, &buf), "down") != null);
}

test "refocus keeps the sub-page and clamps every cursor it carries" {
    var ins = testIns();
    ins.vol_env.nodes = 3;
    var ed = Editor{ .sub = .vol, .on_strip = false };
    ed.env.node = 20; // another instrument had more nodes
    refocus(&ed, &ins);
    try t.expect(!ed.on_strip); // the env pages are content now (I.2c)
    try t.expectEqual(@as(u8, 2), ed.env.node);
    ed.sub = .map;
    ed.map_row = 200;
    refocus(&ed, &ins);
    try t.expectEqual(@as(u8, 119), ed.map_row);
}

test "the env pages delegate: a key comes back as a whole-envelope patch" {
    var ins = testIns();
    ins.vol_env = .{ .on = true, .nodes = 2 };
    ins.vol_env.points[0] = .{ .tick = 0, .value = 64 };
    ins.vol_env.points[1] = .{ .tick = 24, .value = 32 };
    var ed = Editor{ .sub = .vol, .env = .{ .node = 1, .col = 1 } };
    const a = key(&ed, &ins, CTX, '5');
    switch (a) {
        .write => |p| {
            try t.expect(p == .env);
            try t.expectEqual(@as(i8, 5), p.env.points[1].value);
            applyPatch(&ins, p);
        },
        else => return error.NotWritten,
    }
    try t.expectEqual(@as(i8, 5), ins.vol_env.points[1].value);
    // ENTER inserts through the same seam
    switch (command(&ed, &ins, .activate)) {
        .write => |p| try t.expectEqual(@as(u8, 3), p.env.nodes),
        else => return error.NotWritten,
    }
    // ... and 'e' with no envelope SEEDS one (the empty pitch slot),
    // the seed arriving INTACT through the union rewrap
    ed.sub = .pitch;
    switch (key(&ed, &ins, CTX, 'e')) {
        .write => |p| {
            try t.expect(p.env.on);
            try t.expectEqual(@as(u8, 2), p.env.nodes);
            try t.expectEqual(@as(u16, 24), p.env.points[1].tick);
        },
        else => return error.NotWritten,
    }
}

test "s102: onTextField — the NAME yields to text; strip, map and envelopes do not" {
    var ed = Editor{};
    ed.cur.idx = indexOf(.name);
    try t.expect(onTextField(&ed));
    ed.cur.idx = indexOf(.nna);
    try t.expect(!onTextField(&ed));
    ed.cur.idx = indexOf(.name);
    ed.on_strip = true;
    try t.expect(!onTextField(&ed));
    ed.on_strip = false;
    ed.sub = .map;
    try t.expect(!onTextField(&ed));
}
