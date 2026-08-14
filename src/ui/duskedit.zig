//! DUSK's K## patch faces (block XIV, letter a) — the movy-free reducer
//! behind the rack's sixth section, dustedit's mold one bank over:
//! state lives with the caller (hud.State embeds an Editor), stores are
//! pure, and the unit tests run from the player test root.
//!
//! XIV.a ships the VOICE face whole and the other three as read-only
//! cards naming their letter (the XIII.b precedent — a card that says
//! which letter builds it, instead of pretending to be an editor):
//!
//!   VOICE   name · SAMPLE/FRAME/MORPH · the amp ADSR (the s92 digit
//!           idiom: four one-nibble stops drawn contiguous) · LEVEL
//!   TABLES  XIV.b — MORPH/PITCH/FILTER through the scan engine
//!   MOD     XIV.d — 4 LFOs, 4 envelopes, 8 routes
//!   MACRO   XIV.f — velocity + the sixteen SFx slots
//!
//! THE SLOT SELECTOR IS THE JAM (the §6.1 law, one bank over): the
//! strip row wears `K01  DUSK ◀ n/8 ▶`, a cursor stop of its own, and
//! the jam always sounds the selected slot.

const std = @import("std");
const dusk = @import("../sid/dusk.zig");

pub const Patch = dusk.Patch;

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
    /// pretending to be an editor (the XIII.b rule).
    pub fn pending(self: Face) ?[]const u8 {
        return switch (self) {
            .voice => null,
            .tables => "XIV.b - THE MORPH TABLE",
            .mod => "XIV.d - THE MOD MATRIX",
            .macro => "XIV.f - THE DIALECT",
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
    /// reads decimal — the s48 rule; the fixed-point precision arrives
    /// with the table, XIV.b)
    morph,
    // the amp ADSR — the s92 digit idiom from birth: four one-nibble
    // cursor stops drawn as one contiguous register (`00F6`)
    atk,
    dec,
    sus,
    rel,
    /// LEVEL 0..64 (XIII.e+'s law) — the patch's own ramped gain
    amp,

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
};

/// How a field takes input (dustedit's kinds, the ones this face needs).
pub const Kind = enum { text, hex, dec };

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
    // the frame length and the morph knob (quantities — decimal).
    .{ .f = .sample, .row = 1, .col = 0, .kind = .hex, .max = 255, .nibbles = 2, .coarse = 4 },
    .{ .f = .frame_len, .row = 1, .col = 8, .kind = .dec, .min = dusk.FRAME_LEN_MIN, .max = dusk.FRAME_LEN_MAX, .coarse = 256 },
    .{ .f = .morph, .row = 1, .col = 16, .kind = .dec, .max = 100, .coarse = 10 },

    // THE AMP ADSR (m64's s93 ruling: DUST's cool ADSR, in software) —
    // four one-nibble stops, drawn contiguous, beside the LEVEL.
    .{ .f = .atk, .row = 2, .col = 0, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .dec, .row = 2, .col = 1, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .sus, .row = 2, .col = 2, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .rel, .row = 2, .col = 3, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .amp, .row = 2, .col = 8, .kind = .dec, .max = dusk.AMP_MAX, .coarse = 8 },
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
        .sample => p.sample,
        .frame_len => p.frame_len,
        .morph => @intFromFloat(@round(std.math.clamp(p.morph, 0.0, 1.0) * 100.0)),
        .atk => p.nibA(),
        .dec => p.nibD(),
        .sus => p.nibS(),
        .rel => p.nibR(),
        .amp => p.amp,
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
    }
}

/// Does storing this field change WHAT THE FRAME MEMORY HOLDS? The
/// sample reference and the frame length rebuild the sets, which only
/// the device-stopped cycle may do — the caller runs it after the
/// store. Every other knob is live (the DUST law: no patch edit needs
/// a stop unless it owns memory).
pub fn structural(f: Field) bool {
    return f == .sample or f == .frame_len;
}

// ---------------------------------------------------------------- editor

/// `strip` = the face selector row; `syn` = the SLOT SELECTOR chip one
/// RIGHT past the last face (the s92 stop, one bank over); `fields` =
/// the VOICE grid.
pub const Zone = enum { strip, syn, fields };

pub const Editor = struct {
    face: Face = .voice,
    zone: Zone = .fields,
    /// the index into FIELDS; also where the strip's DOWN lands
    cur: usize = 0,
    /// The typing session (smpedit's rules): the first digit REPLACES.
    typing: bool = false,
    digits: u8 = 0,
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
}

// ------------------------------------------------------------- navigation

/// UP/DOWN. Returns false when the move would leave the editor (the
/// caller hands the cursor back to the rack).
pub fn moveVert(ed: *Editor, dy: i8) bool {
    ed.typing = false;
    ed.digits = 0;
    if (ed.zone == .strip or ed.zone == .syn) {
        if (dy < 0) return false; // UP off the strip row: back to the rack
        ed.zone = .fields;
        return true;
    }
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

/// LEFT/RIGHT. Returns false when LEFT would leave the first face's
/// strip for the rack list (the I## clamp, s92 — no wrap).
pub fn moveHoriz(ed: *Editor, dx: i8) bool {
    ed.typing = false;
    ed.digits = 0;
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
                ed.zone = .syn; // one RIGHT past the last face: the chip
            } else ed.face = @enumFromInt(cur + 1);
        }
        return true;
    }
    if (ed.zone == .syn) {
        if (dx < 0) {
            ed.zone = .strip;
            ed.face = @enumFromInt(N_FACES - 1);
        }
        return true;
    }
    const cur = slotOf(ed.cur);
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
pub fn key(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    out.* = p.*;
    if (ed.zone != .fields) return .pass;
    const s = slotOf(ed.cur);
    switch (s.kind) {
        .text => {
            if (ch < 0x20 or ch > 0x7E) return .pass;
            if (ed.name_len >= dusk.NAME_LEN) return .{ .write = .name };
            out.name[ed.name_len] = ch;
            ed.name_len += 1;
            return .{ .write = .name };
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
    }
}

/// LSDJ nudge (the s59 law): SHIFT+LEFT/RIGHT fine, SHIFT+UP/DOWN
/// coarse — anything holding a value answers.
pub fn nudge(ed: *Editor, p: *const Patch, out: *Patch, dir: i8, coarse: bool) Action {
    out.* = p.*;
    if (ed.zone != .fields) return .pass;
    const s = slotOf(ed.cur);
    if (s.kind == .text) return .pass;
    ed.typing = false;
    const step: i32 = if (coarse) s.coarse else 1;
    store(out, s.f, value(p, s.f) + step * dir);
    return .{ .write = .{ .field = s.f } };
}

/// BKSP on the name: one character off the tail; elsewhere it is not
/// this editor's key.
pub fn backspace(ed: *Editor, p: *const Patch, out: *Patch) Action {
    out.* = p.*;
    if (ed.zone != .fields or slotOf(ed.cur).kind != .text) return .pass;
    if (ed.name_len == 0) return .{ .write = .name };
    ed.name_len -= 1;
    out.name[ed.name_len] = ' ';
    return .{ .write = .name };
}

// ------------------------------------------------------------- the hint

/// What the cursor is standing on, as a sentence (the DUST rule: the
/// hint line reads every stop back — a number must say what it is
/// relative to, and a mode must say what it costs).
pub fn describe(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    if (ed.zone == .strip) {
        return if (ed.face.pending()) |letter|
            std.fmt.bufPrint(buf, "{s} arrives with {s} - VOICE is whole today", .{
                ed.face.label(), letter,
            }) catch "a later letter's face"
        else
            "VOICE - the patch: what it reads, how it opens and ends, how loud";
    }
    if (ed.zone == .syn) {
        return "THE SLOT SELECTOR - SHIFT+LEFT/RIGHT pick the armed slot the keys play; a digit 1-8 picks directly";
    }
    return switch (slotOf(ed.cur).f) {
        .name => "NAME - type to rename the patch; the rack lists it",
        .sample => if (p.sample == 0)
            "SAMPLE $00 = the BUILT-IN morph table (saw>pulse>sine) - type an S## to play the bank"
        else
            std.fmt.bufPrint(buf, "SAMPLE S{X:0>2} - the frames come from this sample slot; $00 = the built-in table", .{p.sample}) catch "SAMPLE",
        .frame_len => std.fmt.bufPrint(buf, "FRAME LEN {d} samples per cycle - frames = sample len / this; 2048 is the Polyend standard", .{p.frame_len}) catch "FRAME LEN",
        .morph => std.fmt.bufPrint(buf, "MORPH {d}%% across the frames - a blend of the two nearest, never a jump", .{value(p, .morph)}) catch "MORPH",
        .atk => "ATTACK nibble - the 6581's own times: 0 = 2 ms .. F = 8 s",
        .dec => "DECAY nibble - falls to SUSTAIN on the chip's curve: 0 = 6 ms .. F = 24 s",
        .sus => "SUSTAIN nibble - the level the note holds: F = full",
        .rel => "RELEASE nibble - the tail after the note lets go: 0 = 6 ms .. 6 = ~204 ms .. F = 24 s",
        .amp => std.fmt.bufPrint(buf, "LEVEL {d} of 64 - the patch's own gain, ramped; 64 is unity and costs nothing", .{p.amp}) catch "LEVEL",
    };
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
}

test "duskedit: the strip clamps at VOICE and the selector sits past MACRO" {
    var ed = Editor{ .zone = .strip, .face = .voice };
    try t.expect(!moveHoriz(&ed, -1)); // LEFT off VOICE leaves for the rack
    try t.expect(moveHoriz(&ed, 1));
    try t.expectEqual(Face.tables, ed.face);
    ed.face = .macro;
    try t.expect(moveHoriz(&ed, 1)); // one RIGHT past the last face...
    try t.expectEqual(Zone.syn, ed.zone); // ... is the SLOT SELECTOR
    try t.expect(moveHoriz(&ed, -1));
    try t.expectEqual(Zone.strip, ed.zone);
    try t.expectEqual(Face.macro, ed.face);
}

test "duskedit: the grid walks by row and the ADSR digits stay in their band" {
    var ed = Editor{};
    ed.cur = indexOf(.sample);
    try t.expect(moveVert(&ed, 1));
    try t.expectEqual(Field.atk, slotOf(ed.cur).f); // col 0 keeps col 0
    try t.expect(moveHoriz(&ed, 1));
    try t.expectEqual(Field.dec, slotOf(ed.cur).f);
    try t.expect(moveVert(&ed, -1));
    try t.expectEqual(Field.sample, slotOf(ed.cur).f); // nearest col wins
    ed.cur = indexOf(.name);
    try t.expect(moveVert(&ed, -1));
    try t.expectEqual(Zone.strip, ed.zone); // UP off row 0: the strip
}
