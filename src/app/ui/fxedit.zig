//! THE CONSOLE'S TWO FX FACES (M32, reshaped in XI.2) — a pure
//! movy-free reducer in the mixedit/patedit mold: the cursor lives with
//! the caller, effects come back as VALUES, and the unit tests run from
//! the player test root with no terminal anywhere near them.
//!
//! TAB walks the console's three faces — THE MIXER, THE SENDS, FX AND
//! RETURN SETTINGS — and the two here are the second and third.
//!
//! THE SENDS FACE. The console's own strips (`CH01..CHnn`, the live
//! chips, the IT-SUM) scroll across the whole width, each carrying four
//! SEND amounts — A DELAY · B REVERB · C CHORUS · D DRIVE, 0..100.
//! MASTER and DYN are absent: you cannot send the mix into itself.
//! Nothing is pinned, so the sends get every column the terminal has.
//!
//! THE SETTINGS FACE. One BLOCK per unit, four of them side by side,
//! and each block is TWO COLUMNS: the unit's RETURN STRIP on the left
//! (its meter above, then the console's own rows — level, mute, solo,
//! EQ) and the unit's KNOBS on the right. A return is a strip like any
//! other, so it wears the strip vocabulary; the unit beside it is the
//! thing the strip is the return OF.
//!
//! WHY THE RETURN'S LEVEL IS THE STRIP'S FADER. Until XI.2 a return was
//! a `RET` row inside the unit's tower. A fader on a strip and that row
//! are ONE FACT DRAWN TWICE (m64's own rule), so the row MOVED: same
//! `ret_db`, same 0.5 dB steps, now the first row of the strip it
//! belongs to.
//!
//! WHAT MUTE MEANS BESIDE BYPASS. They are different facts and the page
//! keeps both: BYPASS is the unit's own switch (saved, the tail dies,
//! the unit stops costing anything), MUTE drops what comes BACK while
//! the unit keeps running — so a muted reverb keeps ringing under the
//! mix and unmuting reveals the tail mid-air. Mute is a GLANCE, never
//! saved, exactly like a chip strip's on the console face.
//!
//! EVERY KNOB IS THE ROOM'S. Sends, unit knobs and the returns' EQs
//! alike ride the `.zon` under scope `.mixer` (the console's own),
//! speak their own dialect, and are BORN at the values `fx.zig` calls
//! virgin. Nudging a bypassed unit ARMS it (envedit's arm-by-shaping
//! rule, the fader's and the EQ's): dialing a knob IS the intent to
//! hear it.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const dsp = duet.audio.dsp;
const fx = duet.audio.fx;
const ordedit = @import("ordedit.zig"); // PAN_MUTE_BIT — the song's own mute
const mixedit = @import("mixedit.zig"); // faderText/bandText — one console dialect
const screens = @import("screens.zig");

pub const MAX_STRIPS = 52 + 4 + 4 + 8 + 1; // channels + chips + DUST + DUSK + IT-SUM

/// The four units, in the order both faces name them.
pub const UNITS = [_]fx.Unit{ .delay, .reverb, .chorus, .drive };

/// The console's two FX faces, in TAB order.
pub const Face = enum(u8) { sends, settings };
pub const N_FACES = 2;

pub fn faceOf(i: u8) Face {
    return if (i == 0) .sends else .settings;
}

/// What ENTER puts back on a send row that was never dialed.
pub const SEND_DEFAULT: u8 = 35;
pub const SEND_STEP: u8 = 1;
pub const SEND_STEP_COARSE: u8 = 10;
pub const RET_STEP: f32 = 0.5;
pub const RET_STEP_COARSE: f32 = 3.0;
/// CRUSH's decimation walks a ladder — every stop is an octave down.
pub const RATE_LADDER = [_]u8{ 1, 2, 4, 8, 16, 32, 64 };

pub const Ref = union(enum) {
    chan: u8,
    chip: u8,
    /// an ARMED DUST slot (XIII.b+) — a strip like any other, so it
    /// pours into the four units like any other
    syn: u8,
    /// ... and an ARMED DUSK slot (XIV.b+), the same argument one bank
    /// over — its tap is the placed STEREO, but a send neither knows
    /// nor cares what shape its strip poured
    dusk: u8,
    it_sum,
    /// a unit's RETURN STRIP (the settings face's left column)
    ret: fx.Unit,
    /// ... and its KNOBS (the right one)
    unit: fx.Unit,
};

/// The slots a cursor can stand on. The four send rows are shared by
/// every sending strip and the eight return rows by every return; each
/// unit's knobs have their own list.
pub const Slot = enum {
    send_dly,
    send_rev,
    send_cho,
    send_drv,
    // THE RETURN STRIP — one vocabulary, all four units (which one is
    // the cursor's REF, exactly as a send row's strip is)
    ret_meter,
    ret_lvl,
    ret_mute,
    ret_solo,
    ret_eq,
    ret_lo,
    ret_mid,
    ret_hi,
    // DELAY
    d_state,
    d_time,
    d_sync,
    d_fdbk,
    d_tone,
    d_mode,
    d_width,
    d_torev,
    d_duck,
    // REVERB
    r_state,
    r_space,
    r_decay,
    r_damp,
    r_pre,
    r_width,
    r_locut,
    r_duck,
    // CHORUS
    c_state,
    c_rate,
    c_depth,
    c_voices,
    c_spread,
    c_fdbk,
    c_tone,
    c_duck,
    // DRIVE
    v_state,
    v_shape,
    v_drive,
    v_tone,
    v_bits,
    v_rate,
    v_duck,
};

const SEND_SLOTS = [_]Slot{ .send_dly, .send_rev, .send_cho, .send_drv };
/// The return strip's rows: the meter's own switch directly under the
/// bar it describes, then the console's own strip rows (the IT-SUM's
/// list — a return has no PAN; its width lives in the unit's knobs).
const RET_SLOTS = [_]Slot{
    .ret_meter, .ret_lvl, .ret_mute, .ret_solo,
    .ret_eq,    .ret_lo,  .ret_mid,  .ret_hi,
};
const DELAY_SLOTS = [_]Slot{
    .d_state, .d_time,  .d_sync,  .d_fdbk, .d_tone,
    .d_mode,  .d_width, .d_torev, .d_duck,
};
const REVERB_SLOTS = [_]Slot{
    .r_state, .r_space, .r_decay, .r_damp,
    .r_pre,   .r_width, .r_locut, .r_duck,
};
const CHORUS_SLOTS = [_]Slot{
    .c_state, .c_rate, .c_depth, .c_voices,
    .c_spread, .c_fdbk, .c_tone, .c_duck,
};
const DRIVE_SLOTS = [_]Slot{
    .v_state, .v_shape, .v_drive, .v_tone,
    .v_bits,  .v_rate,  .v_duck,
};

/// The deepest column a face has, which is where its value band starts.
pub fn slotRows(face: Face) usize {
    return switch (face) {
        .sends => SEND_SLOTS.len,
        .settings => @max(RET_SLOTS.len, DELAY_SLOTS.len),
    };
}

pub fn slotsOf(ref: Ref) []const Slot {
    return switch (ref) {
        .chan, .chip, .syn, .dusk, .it_sum => &SEND_SLOTS,
        .ret => &RET_SLOTS,
        .unit => |u| switch (u) {
            .delay => &DELAY_SLOTS,
            .reverb => &REVERB_SLOTS,
            .chorus => &CHORUS_SLOTS,
            .drive => &DRIVE_SLOTS,
        },
    };
}

/// Which unit a KNOB slot belongs to (the view dims by section, and
/// ENTER anywhere in a knob column is THAT unit's bypass). The return
/// rows answer `null`: they are shared, and the ref names the unit.
pub fn unitOf(slot: Slot) ?fx.Unit {
    return switch (slot) {
        .send_dly, .send_rev, .send_cho, .send_drv => null,
        .ret_meter, .ret_lvl, .ret_mute, .ret_solo, .ret_eq, .ret_lo, .ret_mid, .ret_hi => null,
        .d_state, .d_time, .d_sync, .d_fdbk, .d_tone, .d_mode, .d_width, .d_torev, .d_duck => .delay,
        .r_state, .r_space, .r_decay, .r_damp, .r_pre, .r_width, .r_locut, .r_duck => .reverb,
        .c_state, .c_rate, .c_depth, .c_voices, .c_spread, .c_fdbk, .c_tone, .c_duck => .chorus,
        .v_state, .v_shape, .v_drive, .v_tone, .v_bits, .v_rate, .v_duck => .drive,
    };
}

/// Is this a section's own STATE row — the switch whose value is the
/// word `ON`/`BYP`? That word is the news on a bypassed unit, so it is
/// never dimmed, and on a unit's own row the LABEL is its name (which
/// the page draws in the unit's colour).
pub fn isStateSlot(slot: Slot) bool {
    return switch (slot) {
        .d_state, .r_state, .c_state, .v_state, .ret_eq => true,
        else => false,
    };
}

/// Is this one of the return strip's rows?
pub fn isRetSlot(slot: Slot) bool {
    return switch (slot) {
        .ret_meter, .ret_lvl, .ret_mute, .ret_solo, .ret_eq, .ret_lo, .ret_mid, .ret_hi => true,
        else => false,
    };
}

/// Which of a strip's four sends a send slot names.
pub fn sendIndex(slot: Slot) ?usize {
    return switch (slot) {
        .send_dly => 0,
        .send_rev => 1,
        .send_cho => 2,
        .send_drv => 3,
        else => null,
    };
}

pub const Ctx = struct {
    it_channels: u8 = 0,
    chips: [4]bool = @splat(false),
    syn: [4]bool = @splat(false), // the armed DUST slots (XIII.b+)
    dusk: [8]bool = @splat(false), // ... and DUSK's eight (XIV.b+)
    has_module: bool = false,
    hop: u8 = 1,
    /// which face this is
    face: Face = .sends,
};

/// The strip list: the send-capable strips on the sends face, and on
/// the settings face each unit's RETURN then its KNOBS, so walking
/// right reads a unit at a time. List order IS walk order.
pub fn strips(ctx: Ctx, buf: *[MAX_STRIPS]Ref) []Ref {
    var n: usize = 0;
    switch (ctx.face) {
        .sends => {
            if (ctx.has_module) {
                var c: u8 = 0;
                while (c < @min(ctx.it_channels, 52)) : (c += 1) {
                    buf[n] = .{ .chan = c };
                    n += 1;
                }
            }
            for (ctx.chips, 0..) |on, i| {
                if (on) {
                    buf[n] = .{ .chip = @intCast(i) };
                    n += 1;
                }
            }
            for (ctx.syn, 0..) |on, i| {
                if (on) {
                    buf[n] = .{ .syn = @intCast(i) };
                    n += 1;
                }
            }
            for (ctx.dusk, 0..) |on, i| {
                if (on) {
                    buf[n] = .{ .dusk = @intCast(i) };
                    n += 1;
                }
            }
            if (ctx.has_module) {
                buf[n] = .it_sum;
                n += 1;
            }
        },
        .settings => {
            for (UNITS) |u| {
                buf[n] = .{ .ret = u };
                n += 1;
                buf[n] = .{ .unit = u };
                n += 1;
            }
        },
    }
    return buf[0..n];
}

/// THE ZONES (IX.4's gesture). The sends face has the console's own
/// runs — the CH strips, the chips, the IT-SUM.
///
/// The console's third zone is its OUTPUT SECTION, and the obvious
/// translation — "the sum and the units" — is wrong here: the IT-SUM
/// is a SENDING STRIP like every channel and chip (one knob for the
/// whole PCM side). Lumping them made ALT+RIGHT land on the sum while
/// the receipt said THE UNITS, which is m64's *"it does not jump over
/// into the FX sections"* exactly: the jump worked, the destination was
/// one strip short (s65).
///
/// The settings face's runs are the UNITS — one stop each, landing on
/// the return, so ALT+arrows walk DELAY -> REVERB -> CHORUS -> DRIVE.
pub fn zoneStarts(ctx: Ctx, out: *[screens.MAX_ZONES]usize) []const usize {
    if (ctx.face == .settings) {
        for (UNITS, 0..) |_, i| out[i] = i * 2;
        return out[0..UNITS.len];
    }
    const runs = [_]usize{
        if (ctx.has_module) @min(ctx.it_channels, 52) else 0,
        blk: {
            var c: usize = 0;
            for (ctx.chips) |on| {
                if (on) c += 1;
            }
            break :blk c;
        },
        blk: {
            var c: usize = 0;
            for (ctx.syn) |on| {
                if (on) c += 1;
            }
            break :blk c;
        },
        blk: {
            var c: usize = 0;
            for (ctx.dusk) |on| {
                if (on) c += 1;
            }
            break :blk c;
        },
        if (ctx.has_module) 1 else 0, // the IT-SUM, its own stop
    };
    var n: usize = 0;
    var at: usize = 0;
    for (runs) |len| {
        if (len == 0) continue;
        out[n] = at;
        n += 1;
        at += len;
    }
    return out[0..n];
}

/// TAB's walk: the console, the sends, the settings, and back out.
/// `null` means "leave this page" — main.zig lands on the mixer.
pub fn tabNext(face: u8) ?u8 {
    return if (face + 1 < N_FACES) face + 1 else null;
}

/// Where a strip's sends live in the room.
pub fn sendRefOf(ref: Ref) ?dsp.SendRef {
    return switch (ref) {
        .chan => |c| .{ .chan = c },
        .chip => |c| .{ .chip = c },
        .syn => |s| .{ .dust = s },
        .dusk => |s| .{ .dusk = s },
        .it_sum => .it_sum,
        .ret, .unit => null,
    };
}

/// Which unit a settings-face column belongs to (either half).
pub fn unitRefOf(ref: Ref) ?fx.Unit {
    return switch (ref) {
        .ret, .unit => |u| u,
        else => null,
    };
}

// ------------------------------------------------------------ the layout
//
// THE SETTINGS FACE'S GEOMETRY, as one derivation both the view and its
// tests read. A block is a unit: its RETURN column, then its KNOB
// column. Every lane draws its label at +1 and its value RIGHT-aligned
// against its own end, so a lane is `label + gap + 5 + gap`.

pub const Layout = struct {
    /// the long labels fit (FEEDBACK, not FDBK)
    long: bool,
    ret_w: usize,
    unit_w: usize,

    pub fn blockW(self: Layout) usize {
        return self.ret_w + self.unit_w;
    }
    /// where a lane's label starts, and how wide it may be
    pub fn labelW(_: Layout, lane_w: usize) usize {
        return lane_w - 7;
    }
    /// ... and where its value does (5 wide, the console's widest cell:
    /// `-24.0`, `PLATE`, `20ms`)
    pub fn valueX(_: Layout, lane_w: usize) usize {
        return lane_w - 5;
    }
};

pub const VALUE_W: usize = 5;
/// The settings face's left margin — the scroll arrow's own column.
pub const SET_MARGIN: usize = 1;
/// ... and the air between two blocks (m64, s67). The blocks carry a
/// WASH of their unit's colour, so one unwashed column between them is
/// what makes four panels out of one continuous band — and it is what a
/// separator RULE would have cost, without putting furniture on a page
/// that already speaks in colour.
pub const SET_GAP: usize = 1;
pub const LAYOUT_SHORT = Layout{ .long = false, .ret_w = 10, .unit_w = 12 };
pub const LAYOUT_LONG = Layout{ .long = true, .ret_w = 12, .unit_w = 16 };

/// Wide enough for all four units in full words? Then say them in full
/// (m64, XI.2: *"else make the word labels longer"*). Below that the
/// console's own short labels, and below four blocks the face scrolls
/// like every other one.
pub fn layoutFor(w: usize) Layout {
    return if (w >= widthFor(LAYOUT_LONG, UNITS.len)) LAYOUT_LONG else LAYOUT_SHORT;
}

/// What `n` blocks of a layout occupy, gaps and margin included.
pub fn widthFor(l: Layout, n: usize) usize {
    return SET_MARGIN + n * l.blockW() + (n -| 1) * SET_GAP;
}

/// How many settings COLUMNS fit (two per unit, and a block never
/// splits — half a unit on the glass is a lie about what is there).
pub fn visibleBlocks(w: usize) usize {
    const l = layoutFor(w);
    // the last block needs no gap after it, so lend one and divide
    const room = (w -| SET_MARGIN) + SET_GAP;
    return @max(1, @min(UNITS.len, room / (l.blockW() + SET_GAP)));
}

/// Where block `i` of the visible run starts.
pub fn blockX(l: Layout, i: usize) usize {
    return SET_MARGIN + i * (l.blockW() + SET_GAP);
}

pub const Cursor = struct {
    strip: usize = 0,
    slot: usize = 0,
    /// what ENTER puts back on a send row it switched off — per unit,
    /// so turning a reverb send off and on again is the same reverb
    mem: [fx.N_UNITS]u8 = @splat(0),
};

pub fn clamp(cur: *Cursor, ctx: Ctx) void {
    var buf: [MAX_STRIPS]Ref = undefined;
    const list = strips(ctx, &buf);
    if (list.len == 0) return;
    if (cur.strip >= list.len) cur.strip = list.len - 1;
    const ns = slotsOf(list[cur.strip]).len;
    if (cur.slot >= ns) cur.slot = ns - 1;
}

/// Movy-free key vocabulary (main.zig translates), the console's own
/// plus `all` — one send across every strip in the zone.
pub const Key = enum {
    left,
    right,
    up,
    down,
    hop_left,
    hop_right,
    inc,
    dec,
    inc_coarse,
    dec_coarse,
    enter,
    bypass, // 'b'
    mute, // 'm' — the strip's own mute (a knob column's is its bypass)
    solo, // 's' — the strip's solo, or the whole returns audition
    all, // 'a' — this send amount onto every strip of its kind
    zero, // '0'
};

pub const Action = union(enum) {
    moved,
    /// a strip's four sends, whole (the EQ's whole-state rule)
    sends: struct { ref: dsp.SendRef, v: [fx.N_UNITS]u8 },
    /// ... the same amount onto every send-capable strip
    sends_all: struct { unit: usize, v: u8 },
    delay: fx.Delay,
    reverb: fx.Reverb,
    chorus: fx.Chorus,
    drive: fx.Drive,
    /// SOLO THE RETURNS as a group — a glance, never saved
    ret_solo_all,
    /// ... and one return alone (the same glance, one bit of it)
    ret_solo: fx.Unit,
    /// a return's own MUTE — a glance too: the unit keeps running and
    /// keeps its tail, the mix just stops hearing it
    ret_mute: fx.Unit,
    /// what this unit's bar shows: what goes IN, or what comes back
    ret_meter: fx.Unit,
    /// The console's own facts, reached from the sends face too (M32's
    /// second sitting): a channel's mute is the SONG's bit, a chip's or
    /// the sum's is a glance — the same values `mixedit` returns, so
    /// main.zig answers them by the same road.
    chan_field: struct { chan: u8, val: u8 },
    chan_solo: u8,
    strip_mute: u8, // 0 = IT-SUM, 1..4 = chip + 1, 5..8 = DUST slot + 5
    strip_solo: u8,
};

pub const Vals = struct {
    room: *const dsp.Room,
    /// the song's packed pan bytes — bit 7 is a channel's own mute
    /// (null in the tests and in a chip-only session)
    chan_pan: ?*const [64]u8 = null,
};

fn nudged(v: u8, up: bool, coarse: bool, max: u8) u8 {
    const step: i16 = if (coarse) SEND_STEP_COARSE else SEND_STEP;
    const d: i16 = if (up) step else -step;
    return @intCast(std.math.clamp(@as(i16, v) + d, 0, @as(i16, max)));
}

fn nudgedI(v: i8, up: bool, coarse: bool, lo: i8, hi: i8) i8 {
    const step: i16 = if (coarse) SEND_STEP_COARSE else SEND_STEP;
    const d: i16 = if (up) step else -step;
    return @intCast(std.math.clamp(@as(i16, v) + d, @as(i16, lo), @as(i16, hi)));
}

fn nudgedRet(db: f32, up: bool, coarse: bool) f32 {
    const step: f32 = if (coarse) RET_STEP_COARSE else RET_STEP;
    return std.math.clamp(
        db + (if (up) step else -step),
        fx.RET_MIN_DB,
        fx.RET_MAX_DB,
    );
}

/// Walk an enum's values as a ring (the `.cycle` form kit's rule: a
/// switch answers SHIFT+arrows in BOTH directions — s59).
fn ringStep(comptime T: type, cur: T, up: bool) T {
    const n = @typeInfo(T).@"enum".fields.len;
    const i = @intFromEnum(cur);
    const next = if (up) (i + 1) % n else (i + n - 1) % n;
    return @enumFromInt(next);
}

fn ladderStep(l: []const u8, cur: u8, up: bool) u8 {
    if (up) {
        for (l) |v| {
            if (v > cur) return v;
        }
        return l[l.len - 1];
    }
    var i = l.len;
    while (i > 0) {
        i -= 1;
        if (l[i] < cur) return l[i];
    }
    return l[0];
}

pub fn key(cur: *Cursor, ctx: Ctx, vals: Vals, k: Key) ?Action {
    var buf: [MAX_STRIPS]Ref = undefined;
    const list = strips(ctx, &buf);
    if (list.len == 0) return null;
    if (cur.strip >= list.len) clamp(cur, ctx);
    const ref = list[cur.strip];
    const sl = slotsOf(ref);
    const slot = sl[@min(cur.slot, sl.len - 1)];
    const kn = &vals.room.fx;

    switch (k) {
        .left => {
            if (cur.strip > 0) cur.strip -= 1;
            clamp(cur, ctx);
            return .moved;
        },
        .right => {
            if (cur.strip + 1 < list.len) cur.strip += 1;
            clamp(cur, ctx);
            return .moved;
        },
        .hop_left => {
            cur.strip -|= @max(ctx.hop, 1);
            clamp(cur, ctx);
            return .moved;
        },
        .hop_right => {
            cur.strip = @min(cur.strip + @max(ctx.hop, 1), list.len - 1);
            clamp(cur, ctx);
            return .moved;
        },
        .up => {
            if (cur.slot > 0) cur.slot -= 1;
            return .moved;
        },
        .down => {
            if (cur.slot + 1 < sl.len) cur.slot += 1;
            return .moved;
        },
        // 'm' and 's' mean what they mean on the console — the strip
        // under the cursor. A RETURN is a strip, so they are its own
        // mute and solo; a unit's KNOB column has no strip, so there
        // they mean the two things a unit can be silenced by: its own
        // bypass, and the audition of the returns as a group.
        .mute => switch (ref) {
            .chan => |c| {
                const pans = vals.chan_pan orelse return null;
                return .{ .chan_field = .{
                    .chan = c,
                    .val = @intFromBool(pans[c] & ordedit.PAN_MUTE_BIT == 0),
                } };
            },
            .chip => |c| return .{ .strip_mute = c + 1 },
            .syn => |s| return .{ .strip_mute = mixedit.synStripIndex(s) },
            .dusk => |s| return .{ .strip_mute = mixedit.duskStripIndex(s) },
            .it_sum => return .{ .strip_mute = 0 },
            .ret => |u| return .{ .ret_mute = u },
            .unit => return key(cur, ctx, vals, .bypass), // mute = bypass
        },
        .solo => switch (ref) {
            .chan => |c| return .{ .chan_solo = c },
            .chip => |c| return .{ .strip_solo = c + 1 },
            .syn => |s| return .{ .strip_solo = mixedit.synStripIndex(s) },
            .dusk => |s| return .{ .strip_solo = mixedit.duskStripIndex(s) },
            .it_sum => return .{ .strip_solo = 0 },
            .ret => |u| return .{ .ret_solo = u },
            .unit => return .ret_solo_all,
        },
        .all => {
            const si = sendIndex(slot) orelse return null;
            const sref = sendRefOf(ref) orelse return null;
            return .{ .sends_all = .{
                .unit = si,
                .v = vals.room.sendsOf(sref)[si],
            } };
        },
        .enter, .bypass => {
            if (sendIndex(slot)) |si| {
                // ENTER on a send is OFF and BACK: the amount you had
                // is remembered, so an A/B costs no dialing
                const sref = sendRefOf(ref) orelse return null;
                var v = vals.room.sendsOf(sref);
                if (v[si] > 0) {
                    cur.mem[si] = v[si];
                    v[si] = 0;
                } else {
                    v[si] = if (cur.mem[si] > 0) cur.mem[si] else SEND_DEFAULT;
                }
                return .{ .sends = .{ .ref = sref, .v = v } };
            }
            if (isRetSlot(slot)) {
                // the rows that ARE switches answer for themselves; the
                // rest is the section rule — ENTER in the EQ is the
                // EQ's bypass, ENTER on the fader the UNIT's (a return
                // has no second switch of its own)
                return switch (slot) {
                    .ret_meter => .{ .ret_meter = ref.ret },
                    .ret_mute => .{ .ret_mute = ref.ret },
                    .ret_solo => .{ .ret_solo = ref.ret },
                    else => retEdit(ref.ret, kn, if (slot == .ret_lvl) .bypass else .eq_toggle),
                };
            }
            // anywhere in a knob column, ENTER/'b' is THAT unit's bypass
            return switch (unitOf(slot).?) {
                .delay => blk: {
                    var d = kn.delay;
                    d.on = !d.on;
                    break :blk .{ .delay = d };
                },
                .reverb => blk: {
                    var r = kn.reverb;
                    r.on = !r.on;
                    break :blk .{ .reverb = r };
                },
                .chorus => blk: {
                    var c = kn.chorus;
                    c.on = !c.on;
                    break :blk .{ .chorus = c };
                },
                .drive => blk: {
                    var v = kn.drive;
                    v.on = !v.on;
                    break :blk .{ .drive = v };
                },
            };
        },
        .zero => {
            if (sendIndex(slot)) |si| {
                const sref = sendRefOf(ref) orelse return null;
                var v = vals.room.sendsOf(sref);
                if (v[si] == 0) return null;
                cur.mem[si] = v[si];
                v[si] = 0;
                return .{ .sends = .{ .ref = sref, .v = v } };
            }
            if (isRetSlot(slot)) return switch (slot) {
                // a glance has no born value to go back to
                .ret_meter, .ret_mute, .ret_solo => null,
                .ret_lvl => retEdit(ref.ret, kn, .lvl_zero),
                .ret_eq => retEdit(ref.ret, kn, .eq_zero),
                else => retEdit(ref.ret, kn, .{ .band_zero = bandOf(slot) }),
            };
            // '0' on a unit knob is ITS default, on a state row the
            // whole unit's — armed only, a dead unit stays put (the
            // DYN tower's rule)
            return zeroOf(slot, kn);
        },
        .inc, .dec, .inc_coarse, .dec_coarse => {
            const up = k == .inc or k == .inc_coarse;
            const coarse = k == .inc_coarse or k == .dec_coarse;
            if (sendIndex(slot)) |si| {
                const sref = sendRefOf(ref) orelse return null;
                var v = vals.room.sendsOf(sref);
                v[si] = nudged(v[si], up, coarse, fx.SEND_MAX);
                return .{ .sends = .{ .ref = sref, .v = v } };
            }
            if (isRetSlot(slot)) return switch (slot) {
                // a bool's nudge is a flip (the mute rows' rule)
                .ret_meter, .ret_mute, .ret_solo, .ret_eq => key(cur, ctx, vals, .enter),
                .ret_lvl => retEdit(ref.ret, kn, .{ .lvl = .{ .up = up, .coarse = coarse } }),
                else => retEdit(ref.ret, kn, .{ .band = .{
                    .which = bandOf(slot),
                    .up = up,
                    .coarse = coarse,
                } }),
            };
            return nudgeKnob(slot, kn, up, coarse);
        },
    }
}

fn bandOf(slot: Slot) u2 {
    return switch (slot) {
        .ret_lo => 0,
        .ret_mid => 1,
        else => 2,
    };
}

// ------------------------------------------------- the return's edits
//
// Every return row's edit, written ONCE against the three fields a
// return has (the unit's own switch, its level, its EQ) and wrapped per
// unit — the four knob structs are different types, the return inside
// them is the same fact.

const RetEdit = union(enum) {
    /// the UNIT's bypass (the return's own switch is the unit's)
    bypass,
    lvl: struct { up: bool, coarse: bool },
    lvl_zero,
    eq_toggle,
    band: struct { which: u2, up: bool, coarse: bool },
    eq_zero,
    band_zero: u2,
};

fn bandPtr(e: *dsp.Eq, which: u2) *f32 {
    return switch (which) {
        0 => &e.lo_db,
        1 => &e.mid_db,
        else => &e.hi_db,
    };
}

/// Apply an edit to one return's three fields; false = the knob is dead
/// and refuses (the fader's own rule: '0' on a bypassed stage is a
/// no-op, not an arming).
fn applyRet(on: *bool, db: *f32, eq: *dsp.Eq, ed: RetEdit) bool {
    switch (ed) {
        .bypass => on.* = !on.*,
        .lvl => |n| {
            on.* = true; // dialing the return ARMS the unit
            db.* = nudgedRet(db.*, n.up, n.coarse);
        },
        .lvl_zero => {
            if (!on.*) return false;
            db.* = 0;
        },
        .eq_toggle => eq.on = !eq.on,
        .band => |n| {
            eq.on = true; // ... and dialing a band ARMS the EQ
            const step: f32 = if (n.coarse) dsp.EQ_STEP_COARSE else dsp.EQ_STEP;
            const p = bandPtr(eq, n.which);
            p.* = std.math.clamp(
                p.* + (if (n.up) step else -step),
                -dsp.EQ_DB_RAIL,
                dsp.EQ_DB_RAIL,
            );
        },
        .eq_zero => {
            if (!eq.on) return false;
            eq.lo_db = 0;
            eq.mid_db = 0;
            eq.hi_db = 0;
        },
        .band_zero => |which| {
            if (!eq.on) return false;
            bandPtr(eq, which).* = 0;
        },
    }
    return true;
}

fn retEdit(u: fx.Unit, kn: *const fx.Knobs, ed: RetEdit) ?Action {
    switch (u) {
        .delay => {
            var d = kn.delay;
            if (!applyRet(&d.on, &d.ret_db, &d.ret_eq, ed)) return null;
            return .{ .delay = d };
        },
        .reverb => {
            var r = kn.reverb;
            if (!applyRet(&r.on, &r.ret_db, &r.ret_eq, ed)) return null;
            return .{ .reverb = r };
        },
        .chorus => {
            var c = kn.chorus;
            if (!applyRet(&c.on, &c.ret_db, &c.ret_eq, ed)) return null;
            return .{ .chorus = c };
        },
        .drive => {
            var v = kn.drive;
            if (!applyRet(&v.on, &v.ret_db, &v.ret_eq, ed)) return null;
            return .{ .drive = v };
        },
    }
}

/// Every unit knob's nudge, in its own dialect. Dialing ARMS the unit
/// (arm-by-shaping) — the state rows flip instead, a bool's nudge.
fn nudgeKnob(slot: Slot, kn: *const fx.Knobs, up: bool, coarse: bool) ?Action {
    switch (slot) {
        .d_state => {
            var d = kn.delay;
            d.on = !d.on;
            return .{ .delay = d };
        },
        .d_time, .d_sync, .d_fdbk, .d_tone, .d_mode, .d_width, .d_torev, .d_duck => {
            var d = kn.delay;
            d.on = true;
            switch (slot) {
                .d_time => if (d.sync) {
                    d.rows2 = ladderStep(&fx.ROWS2_LADDER, d.rows2, up);
                } else {
                    const step: i32 = if (coarse) 50 else 5;
                    d.ms = @intCast(std.math.clamp(
                        @as(i32, d.ms) + (if (up) step else -step),
                        @as(i32, fx.MS_MIN),
                        @as(i32, fx.MS_MAX),
                    ));
                },
                .d_sync => d.sync = !d.sync,
                .d_fdbk => d.fdbk = nudged(d.fdbk, up, coarse, 95),
                .d_tone => d.tone = nudgedI(d.tone, up, coarse, -50, 50),
                .d_mode => d.mode = ringStep(fx.DelayMode, d.mode, up),
                .d_width => d.width = nudged(d.width, up, coarse, 100),
                .d_torev => d.to_rev = nudged(d.to_rev, up, coarse, 100),
                .d_duck => d.duck = nudged(d.duck, up, coarse, 100),
                else => unreachable,
            }
            return .{ .delay = d };
        },
        .r_state => {
            var r = kn.reverb;
            r.on = !r.on;
            return .{ .reverb = r };
        },
        .r_space, .r_decay, .r_damp, .r_pre, .r_width, .r_locut, .r_duck => {
            var r = kn.reverb;
            r.on = true;
            switch (slot) {
                .r_space => r.space = ringStep(fx.Space, r.space, up),
                .r_decay => r.decay = nudged(r.decay, up, coarse, 100),
                .r_damp => r.damp = nudged(r.damp, up, coarse, 100),
                .r_pre => r.pre_ms = nudged(r.pre_ms, up, coarse, 200),
                .r_width => r.width = nudged(r.width, up, coarse, 100),
                .r_locut => r.locut = nudged(r.locut, up, coarse, 100),
                .r_duck => r.duck = nudged(r.duck, up, coarse, 100),
                else => unreachable,
            }
            return .{ .reverb = r };
        },
        .c_state => {
            var c = kn.chorus;
            c.on = !c.on;
            return .{ .chorus = c };
        },
        .c_rate, .c_depth, .c_voices, .c_spread, .c_fdbk, .c_tone, .c_duck => {
            var c = kn.chorus;
            c.on = true;
            switch (slot) {
                .c_rate => c.rate = nudged(c.rate, up, coarse, 100),
                .c_depth => c.depth = nudged(c.depth, up, coarse, 100),
                .c_voices => c.voices = if (up)
                    @min(c.voices + 1, 4)
                else
                    @max(c.voices, 3) - 1,
                .c_spread => c.spread = nudged(c.spread, up, coarse, 100),
                .c_fdbk => c.fdbk = nudgedI(c.fdbk, up, coarse, -95, 95),
                .c_tone => c.tone = nudgedI(c.tone, up, coarse, -50, 50),
                .c_duck => c.duck = nudged(c.duck, up, coarse, 100),
                else => unreachable,
            }
            return .{ .chorus = c };
        },
        .v_state => {
            var v = kn.drive;
            v.on = !v.on;
            return .{ .drive = v };
        },
        .v_shape, .v_drive, .v_tone, .v_bits, .v_rate, .v_duck => {
            var v = kn.drive;
            v.on = true;
            // BITS and RATE are CRUSH's, so dialing one PICKS CRUSH —
            // arm-by-shaping, the same rule that arms a bypassed fader
            // when you nudge it. Without this the two rows read `-` and
            // answer nothing on the other three shapes, which is a knob
            // that looks broken (m64: *"I can not change parameters
            // BITS, RATE"*, s65).
            if ((slot == .v_bits or slot == .v_rate) and v.shape != .crush)
                v.shape = .crush;
            switch (slot) {
                .v_shape => v.shape = ringStep(fx.Shape, v.shape, up),
                .v_drive => v.drive = nudged(v.drive, up, coarse, 100),
                .v_tone => v.tone = nudgedI(v.tone, up, coarse, -50, 50),
                .v_bits => v.bits = if (up) @min(v.bits + 1, 16) else @max(v.bits, 2) - 1,
                .v_rate => v.rate_div = ladderStep(&RATE_LADDER, v.rate_div, up),
                .v_duck => v.duck = nudged(v.duck, up, coarse, 100),
                else => unreachable,
            }
            return .{ .drive = v };
        },
        else => return null,
    }
}

/// '0' — the born value of this knob, or of the whole unit on a state
/// row. A bypassed unit refuses (a dead knob stays where it is).
fn zeroOf(slot: Slot, kn: *const fx.Knobs) ?Action {
    const u = unitOf(slot) orelse return null;
    if (!kn.isOn(u)) return null;
    switch (u) {
        .delay => {
            var d = kn.delay;
            const def = fx.Delay{};
            switch (slot) {
                .d_state => return .{ .delay = .{ .on = true } },
                .d_time => {
                    d.rows2 = def.rows2;
                    d.ms = def.ms;
                },
                .d_sync => d.sync = def.sync,
                .d_fdbk => d.fdbk = def.fdbk,
                .d_tone => d.tone = def.tone,
                .d_mode => d.mode = def.mode,
                .d_width => d.width = def.width,
                .d_torev => d.to_rev = def.to_rev,
                .d_duck => d.duck = def.duck,
                else => unreachable,
            }
            return .{ .delay = d };
        },
        .reverb => {
            var r = kn.reverb;
            const def = fx.Reverb{};
            switch (slot) {
                .r_state => return .{ .reverb = .{ .on = true } },
                .r_space => r.space = def.space,
                .r_decay => r.decay = def.decay,
                .r_damp => r.damp = def.damp,
                .r_pre => r.pre_ms = def.pre_ms,
                .r_width => r.width = def.width,
                .r_locut => r.locut = def.locut,
                .r_duck => r.duck = def.duck,
                else => unreachable,
            }
            return .{ .reverb = r };
        },
        .chorus => {
            var c = kn.chorus;
            const def = fx.Chorus{};
            switch (slot) {
                .c_state => return .{ .chorus = .{ .on = true } },
                .c_rate => c.rate = def.rate,
                .c_depth => c.depth = def.depth,
                .c_voices => c.voices = def.voices,
                .c_spread => c.spread = def.spread,
                .c_fdbk => c.fdbk = def.fdbk,
                .c_tone => c.tone = def.tone,
                .c_duck => c.duck = def.duck,
                else => unreachable,
            }
            return .{ .chorus = c };
        },
        .drive => {
            var v = kn.drive;
            const def = fx.Drive{};
            switch (slot) {
                .v_state => return .{ .drive = .{ .on = true } },
                .v_shape => v.shape = def.shape,
                .v_drive => v.drive = def.drive,
                .v_tone => v.tone = def.tone,
                .v_bits => v.bits = def.bits,
                .v_rate => v.rate_div = def.rate_div,
                .v_duck => v.duck = def.duck,
                else => unreachable,
            }
            return .{ .drive = v };
        },
    }
}

// ------------------------------------------------------------- the faces

/// A row's own label — every column here is SELF-LABELED (the DYN
/// tower's rule: the left gutter names the COMMON strip shape, and
/// these rows are not it). The sends face's four rows ARE common, so
/// they keep their gutter labels.
pub fn slotLabel(slot: Slot) []const u8 {
    return switch (slot) {
        .send_dly => "A DLY",
        .send_rev => "B REV",
        .send_cho => "C CHO",
        .send_drv => "D DRV",
        .ret_meter => "MTR",
        .ret_lvl => "LVL",
        .ret_mute => "MUT",
        .ret_solo => "SOL",
        .ret_eq => "EQ",
        .ret_lo => "LO",
        .ret_mid => "MID",
        .ret_hi => "HI",
        .d_state => "DELAY",
        .d_time => "TIME",
        .d_sync => "SYNC",
        .d_fdbk => "FDBK",
        .d_tone => "TONE",
        .d_mode => "MODE",
        .d_width => "WIDTH",
        .d_torev => ">REV",
        .r_state => "REVRB",
        .r_space => "SPACE",
        .r_decay => "DECAY",
        .r_damp => "DAMP",
        .r_pre => "PRE",
        .r_width => "WIDTH",
        .r_locut => "LOCUT",
        .c_state => "CHORS",
        .c_rate => "RATE",
        .c_depth => "DEPTH",
        .c_voices => "VOICE",
        .c_spread => "SPRD",
        .c_fdbk => "FDBK",
        .c_tone => "TONE",
        .v_state => "DRIVE",
        .v_shape => "SHAPE",
        .v_drive => "AMT",
        .v_tone => "TONE",
        .v_bits => "BITS",
        .v_rate => "RATE",
        .d_duck, .r_duck, .c_duck, .v_duck => "DUCK",
    };
}

/// ... and the same row when there is room to say it (XI.2): the words
/// the short cells had to swallow. A row whose short label is already
/// the whole word answers with it.
pub fn slotLabelLong(slot: Slot) []const u8 {
    return switch (slot) {
        .ret_meter => "METER",
        .ret_lvl => "LEVEL",
        // MUT and SOL keep the console's own gutter words even here:
        // their VALUES are `MUTE` and `SOLO`, and a row that reads
        // "MUTE  MUTE" says one thing twice
        .ret_lo => "LOW",
        .ret_hi => "HIGH",
        .d_fdbk, .c_fdbk => "FEEDBACK",
        .d_torev => "TO REVERB",
        .r_state => "REVERB",
        .r_damp => "DAMPING",
        .r_pre => "PRE-DELAY",
        .r_locut => "LOW CUT",
        .c_state => "CHORUS",
        .c_voices => "VOICES",
        .c_spread => "SPREAD",
        .v_drive => "AMOUNT",
        else => slotLabel(slot),
    };
}

pub fn labelOf(slot: Slot, long: bool) []const u8 {
    return if (long) slotLabelLong(slot) else slotLabel(slot);
}

/// The unit's own name, for the page's headings.
pub fn unitName(u: fx.Unit) []const u8 {
    return switch (u) {
        .delay => "DELAY",
        .reverb => "REVERB",
        .chorus => "CHORUS",
        .drive => "DRIVE",
    };
}

fn pct(out: *[8]u8, v: u8) []const u8 {
    return std.fmt.bufPrint(out, "{d}", .{v}) catch "?";
}

fn signed(out: *[8]u8, v: i8) []const u8 {
    if (v > 0) return std.fmt.bufPrint(out, "+{d}", .{v}) catch "?";
    return std.fmt.bufPrint(out, "{d}", .{v}) catch "?";
}

/// A row's VALUE, in its knob's own dialect. Five characters at most —
/// every lane's value field. The rows backed by a session GLANCE (the
/// meter's mode, the return's mute and solo) answer "" and the view
/// draws them: they are not in the room, exactly like a chip strip's
/// mute on the console face.
pub fn valueText(kn: *const fx.Knobs, u: ?fx.Unit, slot: Slot, out: *[8]u8) []const u8 {
    if (isRetSlot(slot)) {
        const unit = u orelse return "";
        const e = kn.retEqOf(unit);
        return switch (slot) {
            .ret_lvl => retText(kn.retDb(unit), out),
            .ret_eq => if (e.on) "ON" else "BYP",
            .ret_lo, .ret_mid, .ret_hi => blk: {
                const db = switch (slot) {
                    .ret_lo => e.lo_db,
                    .ret_mid => e.mid_db,
                    else => e.hi_db,
                };
                var bb: [6]u8 = undefined;
                const txt = mixedit.bandText(db, &bb);
                @memcpy(out[0..txt.len], txt);
                break :blk out[0..txt.len];
            },
            else => "", // MTR / MUT / SOL — the session's, not the room's
        };
    }
    return switch (slot) {
        .send_dly, .send_rev, .send_cho, .send_drv => "",
        .d_state => if (kn.delay.on) "ON" else "BYP",
        .d_time => if (kn.delay.sync)
            rowsText(kn.delay.rows2, out)
        else
            std.fmt.bufPrint(out, "{d}ms", .{kn.delay.ms}) catch "?",
        .d_sync => if (kn.delay.sync) "ROWS" else "MS",
        .d_fdbk => pct(out, kn.delay.fdbk),
        .d_tone => signed(out, kn.delay.tone),
        .d_mode => switch (kn.delay.mode) {
            .mono => "MONO",
            .wide => "WIDE",
            .ping => "PING",
        },
        .d_width => pct(out, kn.delay.width),
        .d_torev => pct(out, kn.delay.to_rev),
        .d_duck => pct(out, kn.delay.duck),
        .r_state => if (kn.reverb.on) "ON" else "BYP",
        .r_space => switch (kn.reverb.space) {
            .room => "ROOM",
            .plate => "PLATE",
            .hall => "HALL",
        },
        .r_decay => pct(out, kn.reverb.decay),
        .r_damp => pct(out, kn.reverb.damp),
        .r_pre => std.fmt.bufPrint(out, "{d}ms", .{kn.reverb.pre_ms}) catch "?",
        .r_width => pct(out, kn.reverb.width),
        .r_locut => pct(out, kn.reverb.locut),
        .r_duck => pct(out, kn.reverb.duck),
        .c_state => if (kn.chorus.on) "ON" else "BYP",
        .c_rate => pct(out, kn.chorus.rate),
        .c_depth => pct(out, kn.chorus.depth),
        .c_voices => pct(out, kn.chorus.voices),
        .c_spread => pct(out, kn.chorus.spread),
        .c_fdbk => signed(out, kn.chorus.fdbk),
        .c_tone => signed(out, kn.chorus.tone),
        .c_duck => pct(out, kn.chorus.duck),
        .v_state => if (kn.drive.on) "ON" else "BYP",
        .v_shape => switch (kn.drive.shape) {
            .soft => "SOFT",
            .hard => "HARD",
            .fold => "FOLD",
            .crush => "CRUSH",
        },
        .v_drive => pct(out, kn.drive.drive),
        .v_tone => signed(out, kn.drive.tone),
        // BITS and RATE belong to CRUSH: on the other shapes they are
        // not dimmed, they are ABSENT (nothing reads them)
        .v_bits => if (kn.drive.shape == .crush) pct(out, kn.drive.bits) else "-",
        .v_rate => if (kn.drive.shape == .crush)
            std.fmt.bufPrint(out, "1/{d}", .{kn.drive.rate_div}) catch "?"
        else
            "-",
        .v_duck => pct(out, kn.drive.duck),
        else => unreachable, // the return rows left above
    };
}

/// The delay's synced time, in the tracker's own unit: whole rows, or
/// halves when the ladder is between them.
pub fn rowsText(rows2: u8, out: *[8]u8) []const u8 {
    if (rows2 % 2 == 0)
        return std.fmt.bufPrint(out, "{d}R", .{rows2 / 2}) catch "?";
    return std.fmt.bufPrint(out, "{d}.5R", .{rows2 / 2}) catch "?";
}

pub fn retText(db: f32, out: *[8]u8) []const u8 {
    if (db >= 0) return std.fmt.bufPrint(out, "+{d:.1}", .{db}) catch "?";
    return std.fmt.bufPrint(out, "{d:.1}", .{db}) catch "?";
}

// ------------------------------------------------------------------ tests

const t = std.testing;

fn testCtx() Ctx {
    return .{
        .it_channels = 3,
        .chips = .{ true, false, true, false },
        .has_module = true,
    };
}

fn setCtx() Ctx {
    var c = testCtx();
    c.face = .settings;
    return c;
}

test "the sends face: every send-capable strip, and nothing pinned" {
    var buf: [MAX_STRIPS]Ref = undefined;
    const ctx = testCtx();
    const list = strips(ctx, &buf);
    try t.expectEqual(@as(usize, 6), list.len); // 3 CH + 2 chips + sum
    try t.expect(list[5] == .it_sum);
    // MASTER and DYN are absent: you cannot send the mix into itself
    for (list) |r| try t.expect(sendRefOf(r) != null);
}

test "the settings face: each unit's RETURN, then its KNOBS" {
    var buf: [MAX_STRIPS]Ref = undefined;
    const list = strips(setCtx(), &buf);
    try t.expectEqual(@as(usize, 8), list.len);
    for (UNITS, 0..) |u, i| {
        try t.expectEqual(u, list[i * 2].ret);
        try t.expectEqual(u, list[i * 2 + 1].unit);
    }
    // the face never depends on the song: four units, always
    var empty = Ctx{ .face = .settings };
    try t.expectEqual(@as(usize, 8), strips(empty, &buf).len);
    empty.face = .sends;
    try t.expectEqual(@as(usize, 0), strips(empty, &buf).len);
}

test "the zones: the IT-SUM is a SENDING strip, and a unit is one stop" {
    var zbuf: [screens.MAX_ZONES]usize = undefined;
    const ctx = testCtx(); // 3 CH + 2 chips + sum
    const starts = zoneStarts(ctx, &zbuf);
    // three stops, and the third is the SUM ALONE — lumping it with the
    // units made ALT+RIGHT land one strip short of them while the
    // receipt said it had arrived (m64's report, s65)
    try t.expectEqualSlices(usize, &.{ 0, 3, 5 }, starts);
    var buf: [MAX_STRIPS]Ref = undefined;
    const list = strips(ctx, &buf);
    try t.expect(list[starts[2]] == .it_sum);
    // an empty run is not a zone: an SWM-only session has chips and
    // nothing else
    const swm_only = Ctx{ .chips = .{ true, false, false, false } };
    try t.expectEqualSlices(usize, &.{0}, zoneStarts(swm_only, &zbuf));
    // ... and the settings face jumps unit to unit, landing on returns
    const s = zoneStarts(setCtx(), &zbuf);
    try t.expectEqualSlices(usize, &.{ 0, 2, 4, 6 }, s);
    const sl = strips(setCtx(), &buf);
    for (s) |at| try t.expect(sl[at] == .ret);
}

test "TAB walks console -> sends -> settings -> out" {
    try t.expectEqual(@as(?u8, 1), tabNext(0));
    try t.expectEqual(@as(?u8, null), tabNext(1));
}

test "the layout: four blocks, and the words grow when they fit" {
    // the 80x24 floor: short labels, and not every unit at once
    const narrow = layoutFor(80);
    try t.expect(!narrow.long);
    try t.expectEqual(@as(usize, 22), narrow.blockW());
    try t.expectEqual(@as(usize, 3), visibleBlocks(80));
    // 92 columns is where the fourth block lands (4 x 22 + 3 gaps + 1)
    try t.expectEqual(@as(usize, 92), widthFor(LAYOUT_SHORT, 4));
    try t.expectEqual(@as(usize, 4), visibleBlocks(92));
    try t.expectEqual(@as(usize, 3), visibleBlocks(91));
    try t.expect(!layoutFor(115).long);
    // ... and 116 is where the full words do
    const wide = layoutFor(120);
    try t.expect(wide.long);
    try t.expectEqual(@as(usize, 28), wide.blockW());
    try t.expectEqual(@as(usize, 116), widthFor(LAYOUT_LONG, 4));
    try t.expectEqual(@as(usize, 4), visibleBlocks(120));
    // ... and every block lands where the width says it does
    try t.expectEqual(SET_MARGIN, blockX(wide, 0));
    try t.expectEqual(widthFor(wide, 4) - wide.blockW(), blockX(wide, 3));
    // every lane: label at +1, value 5 wide against the end
    try t.expectEqual(@as(usize, 5), wide.labelW(wide.ret_w));
    try t.expectEqual(@as(usize, 7), wide.valueX(wide.ret_w));
    try t.expectEqual(@as(usize, 9), wide.labelW(wide.unit_w));
    try t.expectEqual(@as(usize, 11), wide.valueX(wide.unit_w));
    // ... and no label ever outgrows the lane it is drawn in
    for (std.enums.values(Slot)) |s| {
        if (sendIndex(s) != null) continue;
        const lane_w = if (isRetSlot(s)) LAYOUT_LONG.ret_w else LAYOUT_LONG.unit_w;
        try t.expect(slotLabelLong(s).len <= LAYOUT_LONG.labelW(lane_w));
        const short_w = if (isRetSlot(s)) LAYOUT_SHORT.ret_w else LAYOUT_SHORT.unit_w;
        try t.expect(slotLabel(s).len <= LAYOUT_SHORT.labelW(short_w));
    }
}

test "a send nudges, remembers, and comes back" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };

    // CH01's DELAY send
    const a = key(&cur, ctx, vals, .inc).?;
    try t.expectEqual(@as(u8, 1), a.sends.v[0]);
    try t.expectEqual(@as(u8, 0), a.sends.ref.chan);
    room.chan_send[0][0] = 40;
    const b = key(&cur, ctx, vals, .inc_coarse).?;
    try t.expectEqual(@as(u8, 50), b.sends.v[0]);
    // ENTER switches it off and REMEMBERS 40...
    const c = key(&cur, ctx, vals, .enter).?;
    try t.expectEqual(@as(u8, 0), c.sends.v[0]);
    room.chan_send[0][0] = 0;
    // ... and puts it back
    const d = key(&cur, ctx, vals, .enter).?;
    try t.expectEqual(@as(u8, 40), d.sends.v[0]);
    // a send that was never dialed comes back at the default
    cur.slot = 1; // the REVERB send
    const e = key(&cur, ctx, vals, .enter).?;
    try t.expectEqual(SEND_DEFAULT, e.sends.v[1]);
    try t.expectEqual(@as(u8, 0), e.sends.v[0]); // the others ride along
}

test "the sends address every strip kind" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };

    cur.strip = 4; // chip 2 (chip 1 is parked)
    cur.slot = 2; // the CHORUS send
    const a = key(&cur, ctx, vals, .inc).?;
    try t.expectEqual(@as(u8, 2), a.sends.ref.chip);
    try t.expectEqual(@as(u8, 1), a.sends.v[2]);

    cur.strip = 5; // IT-SUM: one knob puts the whole PCM side in
    const b = key(&cur, ctx, vals, .inc_coarse).?;
    try t.expect(b.sends.ref == .it_sum);
    try t.expectEqual(@as(u8, 10), b.sends.v[2]);

    // ... and the settings face has no sends at all
    var scur = Cursor{};
    try t.expect(key(&scur, setCtx(), vals, .all) == null);
}

test "'a' puts this send on every strip at once" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    room.chan_send[0][1] = 55;
    const vals = Vals{ .room = &room };
    cur.slot = 1; // the REVERB send on CH01
    const a = key(&cur, ctx, vals, .all).?;
    try t.expectEqual(@as(usize, 1), a.sends_all.unit);
    try t.expectEqual(@as(u8, 55), a.sends_all.v);
}

test "the delay's knobs: nudging ARMS, TIME walks rows, MODE is a ring" {
    var cur = Cursor{};
    const ctx = setCtx();
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };
    cur.strip = 1; // the DELAY's knobs
    cur.slot = 1; // TIME
    const a = key(&cur, ctx, vals, .inc).?;
    try t.expect(a.delay.on); // arm-by-shaping
    try t.expectEqual(@as(u8, 8), a.delay.rows2); // 3 rows -> 4
    const b = key(&cur, ctx, vals, .dec).?;
    try t.expectEqual(@as(u8, 4), b.delay.rows2); // ... and back to 2
    // SYNC off, and TIME is milliseconds with its own step
    cur.slot = 2;
    const c = key(&cur, ctx, vals, .inc).?;
    try t.expect(!c.delay.sync);
    room.fx.delay.sync = false;
    cur.slot = 1;
    try t.expectEqual(@as(u16, 380), key(&cur, ctx, vals, .inc).?.delay.ms);
    try t.expectEqual(@as(u16, 325), key(&cur, ctx, vals, .dec_coarse).?.delay.ms);
    // MODE rings both ways (the s59 rule)
    cur.slot = 5;
    try t.expectEqual(fx.DelayMode.mono, key(&cur, ctx, vals, .inc).?.delay.mode);
    try t.expectEqual(fx.DelayMode.wide, key(&cur, ctx, vals, .dec).?.delay.mode);
    // the state row: ENTER, 'b' and a nudge all flip it
    cur.slot = 0;
    try t.expect(key(&cur, ctx, vals, .enter).?.delay.on);
    try t.expect(key(&cur, ctx, vals, .bypass).?.delay.on);
    try t.expect(key(&cur, ctx, vals, .inc).?.delay.on);
    // ... and the reducer never mutates the room
    try t.expect(!room.fx.delay.on);
}

test "'0' is the born value, and a bypassed unit refuses it" {
    var cur = Cursor{};
    const ctx = setCtx();
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };
    cur.strip = 7; // the DRIVE's knobs
    cur.slot = 2; // AMT
    try t.expect(key(&cur, ctx, vals, .zero) == null); // bypassed: no
    room.fx.drive = .{ .on = true, .drive = 90, .bits = 3 };
    try t.expectEqual(@as(u8, 30), key(&cur, ctx, vals, .zero).?.drive.drive);
    // a state row resets the WHOLE unit, still armed
    cur.slot = 0;
    const z = key(&cur, ctx, vals, .zero).?;
    try t.expect(z.drive.on);
    try t.expectEqual(@as(u8, 8), z.drive.bits);
    // CRUSH's ladder is octaves
    room.fx.drive.shape = .crush;
    cur.slot = 5;
    try t.expectEqual(@as(u8, 2), key(&cur, ctx, vals, .inc).?.drive.rate_div);
}

test "BITS and RATE belong to CRUSH, so dialing one PICKS it" {
    var cur = Cursor{};
    const ctx = setCtx();
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };
    cur.strip = 7; // the DRIVE's knobs
    cur.slot = 4; // BITS — and the born shape is SOFT, which never reads it
    const a = key(&cur, ctx, vals, .inc).?;
    try t.expectEqual(fx.Shape.crush, a.drive.shape); // arm-by-shaping
    try t.expectEqual(@as(u8, 9), a.drive.bits);
    try t.expect(a.drive.on);
    cur.slot = 5; // RATE, the same rule
    const b = key(&cur, ctx, vals, .inc).?;
    try t.expectEqual(fx.Shape.crush, b.drive.shape);
    try t.expectEqual(@as(u8, 2), b.drive.rate_div);
    // ... and once CRUSH is the shape, the ring still walks off it
    room.fx.drive.shape = .crush;
    cur.slot = 1; // SHAPE
    try t.expectEqual(fx.Shape.soft, key(&cur, ctx, vals, .inc).?.drive.shape);
    // the OTHER knobs never touch the shape
    room.fx.drive.shape = .fold;
    cur.slot = 2; // AMT
    try t.expectEqual(fx.Shape.fold, key(&cur, ctx, vals, .inc).?.drive.shape);
    // and the face follows: `-` until the shape reads them, then a value
    var vb: [8]u8 = undefined;
    var kn = fx.Knobs{};
    try t.expectEqualStrings("-", valueText(&kn, .drive, .v_bits, &vb));
    kn.drive.shape = .crush;
    try t.expectEqualStrings("8", valueText(&kn, .drive, .v_bits, &vb));
}

test "m and s reach the console's own facts, and the units answer their way" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    var pans: [64]u8 = @splat(32);
    const vals = Vals{ .room = &room, .chan_pan = &pans };

    // a CH strip: the SONG's own mute bit, the mixer's value shape
    const a = key(&cur, ctx, vals, .mute).?;
    try t.expectEqual(@as(u8, 0), a.chan_field.chan);
    try t.expectEqual(@as(u8, 1), a.chan_field.val);
    pans[0] |= ordedit.PAN_MUTE_BIT;
    try t.expectEqual(@as(u8, 0), key(&cur, ctx, vals, .mute).?.chan_field.val);
    try t.expectEqual(@as(u8, 0), key(&cur, ctx, vals, .solo).?.chan_solo);

    // a chip and the IT-SUM are GLANCES, numbered as the console
    // numbers them (0 = the sum, 1..4 = chip + 1)
    cur.strip = 3; // chip 0
    try t.expectEqual(@as(u8, 1), key(&cur, ctx, vals, .mute).?.strip_mute);
    cur.strip = 5; // IT-SUM
    try t.expectEqual(@as(u8, 0), key(&cur, ctx, vals, .mute).?.strip_mute);
    try t.expectEqual(@as(u8, 0), key(&cur, ctx, vals, .solo).?.strip_solo);

    // a KNOB column has no strip: 'm' is the unit's BYPASS and 's' the
    // audition of all four returns
    var scur = Cursor{ .strip = 3 }; // the REVERB's knobs
    const sctx = setCtx();
    try t.expect(key(&scur, sctx, vals, .mute).?.reverb.on);
    try t.expect(key(&scur, sctx, vals, .solo).? == .ret_solo_all);
    // ... while its RETURN answers with its own two, per unit
    scur.strip = 2;
    try t.expectEqual(fx.Unit.reverb, key(&scur, sctx, vals, .mute).?.ret_mute);
    try t.expectEqual(fx.Unit.reverb, key(&scur, sctx, vals, .solo).?.ret_solo);
}

test "the chorus and the reverb speak their own dialects" {
    var cur = Cursor{};
    const ctx = setCtx();
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };
    cur.strip = 5; // the CHORUS's knobs
    cur.slot = 3; // VOICES: 2..4, no wrap
    room.fx.chorus.voices = 4;
    try t.expectEqual(@as(u8, 4), key(&cur, ctx, vals, .inc).?.chorus.voices);
    room.fx.chorus.voices = 2;
    try t.expectEqual(@as(u8, 2), key(&cur, ctx, vals, .dec).?.chorus.voices);
    cur.slot = 5; // FDBK is SIGNED — negative is the hollow one
    try t.expectEqual(@as(i8, -1), key(&cur, ctx, vals, .dec).?.chorus.fdbk);

    cur.strip = 3; // the REVERB's
    cur.slot = 1; // SPACE rings ROOM/PLATE/HALL
    try t.expectEqual(fx.Space.hall, key(&cur, ctx, vals, .inc).?.reverb.space);
}

test "the return strip: the level is the unit's own dB, and dialing arms it" {
    var cur = Cursor{ .strip = 2 }; // the REVERB's RETURN
    const ctx = setCtx();
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };

    cur.slot = 1; // LVL — the row that used to be RET, in the tower
    const a = key(&cur, ctx, vals, .dec).?;
    try t.expectEqual(@as(f32, -0.5), a.reverb.ret_db);
    try t.expect(a.reverb.on); // dialing the return arms the unit
    try t.expectEqual(@as(f32, 3.0), key(&cur, ctx, vals, .inc_coarse).?.reverb.ret_db);
    // ENTER on the fader is the UNIT's bypass — a return has no second
    // switch, and that IS the switch
    try t.expect(key(&cur, ctx, vals, .enter).?.reverb.on);
    // '0' goes back to unity, and refuses while the unit is dead
    room.fx.reverb.ret_db = -6;
    try t.expect(key(&cur, ctx, vals, .zero) == null);
    room.fx.reverb.on = true;
    try t.expectEqual(@as(f32, 0), key(&cur, ctx, vals, .zero).?.reverb.ret_db);
}

test "the return strip: its EQ is the console's, band for band" {
    var cur = Cursor{ .strip = 0 }; // the DELAY's RETURN
    const ctx = setCtx();
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };

    cur.slot = 5; // LO
    const a = key(&cur, ctx, vals, .inc).?;
    try t.expect(a.delay.ret_eq.on); // arm-by-shaping, the console's rule
    try t.expectEqual(@as(f32, 1), a.delay.ret_eq.lo_db);
    room.fx.delay.ret_eq = .{ .on = true, .lo_db = 4, .mid_db = -2, .hi_db = 3 };
    try t.expectEqual(@as(f32, 7), key(&cur, ctx, vals, .inc_coarse).?.delay.ret_eq.lo_db);
    // ENTER anywhere in the EQ section is ITS bypass, bands and all
    const b = key(&cur, ctx, vals, .enter).?;
    try t.expect(!b.delay.ret_eq.on);
    try t.expectEqual(@as(f32, 4), b.delay.ret_eq.lo_db);
    // '0' flattens one band from a band row, all three from the state
    try t.expectEqual(@as(f32, 0), key(&cur, ctx, vals, .zero).?.delay.ret_eq.lo_db);
    cur.slot = 4; // EQ
    const c = key(&cur, ctx, vals, .zero).?;
    try t.expectEqual(@as(f32, 0), c.delay.ret_eq.mid_db);
    try t.expectEqual(@as(f32, 0), c.delay.ret_eq.hi_db);
    try t.expect(c.delay.ret_eq.on); // flat, still armed
    // ... and a bypassed EQ refuses it
    room.fx.delay.ret_eq.on = false;
    try t.expect(key(&cur, ctx, vals, .zero) == null);
    // the band rail is the console's own
    room.fx.delay.ret_eq = .{ .on = true, .hi_db = dsp.EQ_DB_RAIL };
    cur.slot = 7; // HI
    try t.expectEqual(dsp.EQ_DB_RAIL, key(&cur, ctx, vals, .inc).?.delay.ret_eq.hi_db);
}

test "the return strip: the three glance rows never touch the room" {
    var cur = Cursor{ .strip = 6 }; // the DRIVE's RETURN
    const ctx = setCtx();
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };

    cur.slot = 0; // MTR — what the bar shows
    try t.expectEqual(fx.Unit.drive, key(&cur, ctx, vals, .enter).?.ret_meter);
    try t.expectEqual(fx.Unit.drive, key(&cur, ctx, vals, .inc).?.ret_meter);
    try t.expect(key(&cur, ctx, vals, .zero) == null);
    cur.slot = 2; // MUT
    try t.expectEqual(fx.Unit.drive, key(&cur, ctx, vals, .enter).?.ret_mute);
    cur.slot = 3; // SOL
    try t.expectEqual(fx.Unit.drive, key(&cur, ctx, vals, .dec).?.ret_solo);
}

test "the cursor crosses the seam and clamps its depth" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };
    // down the send rows: four, and no further
    var i: usize = 0;
    while (i < 8) : (i += 1) _ = key(&cur, ctx, vals, .down);
    try t.expectEqual(@as(usize, 3), cur.slot); // clamped at D DRV

    // on the settings face a return is 8 deep and the DRIVE's knobs 7
    var scur = Cursor{ .strip = 6, .slot = 7 };
    const sctx = setCtx();
    _ = key(&scur, sctx, vals, .right);
    try t.expectEqual(@as(usize, 7), scur.strip);
    try t.expectEqual(@as(usize, 6), scur.slot); // clamped into the knobs
    // ... and the walk never leaves the list
    while (i < 40) : (i += 1) _ = key(&scur, sctx, vals, .right);
    try t.expectEqual(@as(usize, 7), scur.strip);
}

test "the faces read as the page prints them" {
    var buf: [8]u8 = undefined;
    var kn = fx.Knobs{};
    try t.expectEqualStrings("BYP", valueText(&kn, .delay, .d_state, &buf));
    try t.expectEqualStrings("3R", valueText(&kn, .delay, .d_time, &buf));
    kn.delay.rows2 = 3;
    try t.expectEqualStrings("1.5R", valueText(&kn, .delay, .d_time, &buf));
    kn.delay.rows2 = 8;
    try t.expectEqualStrings("4R", valueText(&kn, .delay, .d_time, &buf));
    kn.delay.sync = false;
    try t.expectEqualStrings("375ms", valueText(&kn, .delay, .d_time, &buf));
    try t.expectEqualStrings("PLATE", valueText(&kn, .reverb, .r_space, &buf));
    // the return's own rows, and the value a glance leaves to the view
    try t.expectEqualStrings("+0.0", valueText(&kn, .reverb, .ret_lvl, &buf));
    kn.reverb.ret_db = -12.5;
    try t.expectEqualStrings("-12.5", valueText(&kn, .reverb, .ret_lvl, &buf));
    try t.expectEqualStrings("BYP", valueText(&kn, .reverb, .ret_eq, &buf));
    kn.reverb.ret_eq = .{ .on = true, .lo_db = -3 };
    try t.expectEqualStrings("ON", valueText(&kn, .reverb, .ret_eq, &buf));
    try t.expectEqualStrings("-3", valueText(&kn, .reverb, .ret_lo, &buf));
    try t.expectEqualStrings("", valueText(&kn, .reverb, .ret_mute, &buf));
    // ... and every value fits the cell the layout gives it
    for (std.enums.values(Slot)) |s| {
        if (sendIndex(s) != null) continue;
        for (UNITS) |u| try t.expect(valueText(&kn, u, s, &buf).len <= VALUE_W);
    }
}
