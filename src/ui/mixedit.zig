//! THE MIXER CORE (M17, I.3b) — the console's strips and slots as a
//! pure movy-free reducer in the patedit/ordedit mold: the cursor lives
//! with the caller, effects come back as VALUES, and the unit tests run
//! from the player test root with no terminal anywhere near them.
//!
//! THE SHAPE (the ratified design, DESIGN.md M17):
//!
//! - ONE ROW OF STRIPS, ONE CURSOR. `CH01..CHnn` (the live IT columns)
//!   then the live chips scroll on the left; the OUTPUT SECTION —
//!   IT-SUM, then MASTER — is PINNED at the right edge. The reducer
//!   only sees the LIST (pin order = list order): LEFT/RIGHT walk
//!   strips straight across the seam, the SPLIT idiom, no second focus.
//! - EVERY KNOB IS BOUND TO ITS OWNER. A CH strip's VOL/PAN/MUTE are
//!   the SONG's numbers (chan_vol/chan_pan — the same facts the song
//!   screen edits, same `.channels` undo, IT units 0..64). The room's
//!   knobs — IT-SUM/chip/MASTER faders — speak dB and ride the `.zon`
//!   (scope `.mixer`). SOLO and strip mutes are glances.
//! - NUDGING A BYPASSED FADER ARMS IT (envedit's arm-by-shaping rule:
//!   dialing a knob IS the intent to hear it). ENTER/'b' toggle bypass
//!   explicitly; '0' recenters an armed fader to 0 dB.
//! - THE EQ (I.3c): every strip carries the uniform 3-band section —
//!   the EQ state row (ENTER/'b'/nudge toggle bypass; '0' = flat) over
//!   LO/MID/HI band rows (nudge in whole dB, arm-by-nudge, '0' zeroes
//!   the band). One action carries the WHOLE new `dsp.Eq`, so an
//!   arm-plus-nudge is one record and one gesture.
//!
//! main.zig applies the returned values through the SAME paths every
//! other editor uses: `applyChanFieldByChan` (undo + gen + masks),
//! `publishMixMasks` for glances, and `.mixer`-scope pushes + a
//! `room_gen` bump for the room's own knobs.

const std = @import("std");
const dsp = @import("../audio/dsp.zig");
const ordedit = @import("ordedit.zig");

pub const MAX_STRIPS = 52 + 4 + 2; // PCM cap + chips + IT-SUM + MASTER

pub const FADER_MIN_DB: f32 = -60.0;
pub const FADER_MAX_DB: f32 = 12.0;
pub const FADER_STEP: f32 = 0.5;
pub const FADER_STEP_COARSE: f32 = 3.0;
pub const CHIP_PAN_STEP: i8 = 5;

pub const StripRef = union(enum) {
    chan: u8, // a live IT column (channel index — columns are channels here)
    chip: u8, // a live chip (0..3)
    it_sum,
    master,
};

/// The slots a strip's cursor can stand on, top to bottom.
pub const Slot = enum { vol, pan, fader, mute, solo, eq, eq_lo, eq_mid, eq_hi };

pub const Ctx = struct {
    it_channels: u8 = 0, // live PCM columns (0 = no module)
    chips: [4]bool = @splat(false),
    has_module: bool = false,
};

/// Build the strip list: channels, chips, then the pinned output
/// section — IT-SUM, MASTER. List order IS walk order; the VIEW pins
/// the tail to the right edge.
pub fn strips(ctx: Ctx, buf: *[MAX_STRIPS]StripRef) []StripRef {
    var n: usize = 0;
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
    if (ctx.has_module) {
        buf[n] = .it_sum;
        n += 1;
    }
    buf[n] = .master;
    n += 1;
    return buf[0..n];
}

/// How many strips of the list belong to the PIN (the output section).
pub fn pinnedCount(ctx: Ctx) usize {
    return if (ctx.has_module) 2 else 1;
}

pub fn slotsOf(ref: StripRef) []const Slot {
    return switch (ref) {
        .chan => &.{ .vol, .pan, .mute, .solo, .eq, .eq_lo, .eq_mid, .eq_hi },
        .chip => &.{ .fader, .pan, .mute, .solo, .eq, .eq_lo, .eq_mid, .eq_hi },
        .it_sum => &.{ .fader, .mute, .solo, .eq, .eq_lo, .eq_mid, .eq_hi },
        .master => &.{ .fader, .eq, .eq_lo, .eq_mid, .eq_hi },
    };
}

pub const Cursor = struct {
    strip: usize = 0,
    slot: usize = 0,
};

pub fn clamp(cur: *Cursor, ctx: Ctx) void {
    var buf: [MAX_STRIPS]StripRef = undefined;
    const list = strips(ctx, &buf);
    if (cur.strip >= list.len) cur.strip = list.len - 1;
    const ns = slotsOf(list[cur.strip]).len;
    if (cur.slot >= ns) cur.slot = ns - 1;
}

/// Movy-free key vocabulary (main.zig translates).
pub const Key = enum {
    left,
    right,
    up,
    down,
    inc, // '+' / '='
    dec, // '-'
    inc_coarse, // SHIFT+UP (the value, big steps)
    dec_coarse, // SHIFT+DOWN
    enter, // toggle: bypass on faders, flip on M/S
    bypass, // 'b' — same as enter on a fader
    mute, // 'm' — the CURSOR'S STRIP, from any slot
    solo, // 's'
    zero, // '0' — an armed fader back to 0 dB
};

/// Effects, as values. Every payload carries the NEW absolute state —
/// the apply site reads the old one for undo (rule 2: a record is a
/// patch, and the old value is one dereference away there).
pub const Action = union(enum) {
    moved,
    /// the song's own numbers (vol/pan/mute) — the .channels path
    chan_field: struct { chan: u8, field: ordedit.ChanField, val: u8 },
    chan_solo: u8, // glance toggle
    /// the room's knobs — .mixer scope, room_gen
    sum_fader: dsp.Fader,
    chip_fader: struct { chip: u8, f: dsp.Fader },
    master_fader: dsp.Fader,
    chip_pan: struct { chip: u8, pan: i8 }, // the rig's fact
    /// the room's EQs (I.3c) — the WHOLE new state travels, so an
    /// arm-plus-nudge is one value, one record, one gesture
    chan_eq: struct { chan: u8, eq: dsp.Eq },
    sum_eq: dsp.Eq,
    chip_eq: struct { chip: u8, eq: dsp.Eq },
    master_eq: dsp.Eq,
    /// strip glances: 0 = IT-SUM, 1..4 = chip+1
    strip_mute: u8,
    strip_solo: u8,
};

/// What the reducer needs to read to compute new values.
pub const Vals = struct {
    chan_vol: *const [64]u8,
    chan_pan: *const [64]u8,
    room: *const dsp.Room,
    chip_pan: [4]i8 = @splat(0),
};

fn nudgedFader(f: dsp.Fader, delta: f32) dsp.Fader {
    // dialing a bypassed fader ARMS it — arm-by-shaping (envedit's
    // rule): you moved the knob because you want to hear it. An armed
    // one keeps its dialed value as the nudge base either way.
    return .{
        .on = true,
        .db = std.math.clamp(f.db + delta, FADER_MIN_DB, FADER_MAX_DB),
    };
}

fn faderOf(vals: Vals, ref: StripRef) dsp.Fader {
    return switch (ref) {
        .it_sum => vals.room.it_sum.fader,
        .master => vals.room.master.fader,
        .chip => |c| vals.room.chips[c].fader,
        .chan => .{},
    };
}

fn faderAct(ref: StripRef, f: dsp.Fader) Action {
    return switch (ref) {
        .it_sum => .{ .sum_fader = f },
        .master => .{ .master_fader = f },
        .chip => |c| .{ .chip_fader = .{ .chip = c, .f = f } },
        .chan => unreachable,
    };
}

fn eqOf(vals: Vals, ref: StripRef) dsp.Eq {
    return switch (ref) {
        .chan => |c| vals.room.chan_eq[c],
        .chip => |c| vals.room.chips[c].eq,
        .it_sum => vals.room.it_sum.eq,
        .master => vals.room.master.eq,
    };
}

fn eqAct(ref: StripRef, e: dsp.Eq) Action {
    return switch (ref) {
        .chan => |c| .{ .chan_eq = .{ .chan = c, .eq = e } },
        .chip => |c| .{ .chip_eq = .{ .chip = c, .eq = e } },
        .it_sum => .{ .sum_eq = e },
        .master => .{ .master_eq = e },
    };
}

/// The band a cursor slot names, as its field in the knobs.
fn bandPtr(e: *dsp.Eq, slot: Slot) *f32 {
    return switch (slot) {
        .eq_lo => &e.lo_db,
        .eq_mid => &e.mid_db,
        .eq_hi => &e.hi_db,
        else => unreachable,
    };
}

pub fn key(cur: *Cursor, ctx: Ctx, vals: Vals, k: Key) ?Action {
    var buf: [MAX_STRIPS]StripRef = undefined;
    const list = strips(ctx, &buf);
    if (cur.strip >= list.len) clamp(cur, ctx);
    const ref = list[cur.strip];
    const sl = slotsOf(ref);
    const slot = sl[@min(cur.slot, sl.len - 1)];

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
        .up => {
            if (cur.slot > 0) cur.slot -= 1;
            return .moved;
        },
        .down => {
            if (cur.slot + 1 < sl.len) cur.slot += 1;
            return .moved;
        },
        .mute => return switch (ref) {
            .chan => |c| .{ .chan_field = .{
                .chan = c,
                .field = .mute,
                .val = @intFromBool(vals.chan_pan[c] & ordedit.PAN_MUTE_BIT == 0),
            } },
            .chip => |c| .{ .strip_mute = c + 1 },
            .it_sum => .{ .strip_mute = 0 },
            .master => null, // the master has no mute — it is the room
        },
        .solo => return switch (ref) {
            .chan => |c| .{ .chan_solo = c },
            .chip => |c| .{ .strip_solo = c + 1 },
            .it_sum => .{ .strip_solo = 0 },
            .master => null,
        },
        .inc, .dec, .inc_coarse, .dec_coarse => {
            const coarse = k == .inc_coarse or k == .dec_coarse;
            const up_dir = k == .inc or k == .inc_coarse;
            switch (slot) {
                .vol => {
                    const c = ref.chan;
                    const d: i16 = if (coarse) 8 else 1;
                    return .{ .chan_field = .{
                        .chan = c,
                        .field = .vol,
                        .val = ordedit.nudge(
                            vals.chan_vol[c],
                            if (up_dir) d else -d,
                            ordedit.VOL_MAX,
                        ),
                    } };
                },
                .pan => switch (ref) {
                    .chan => |c| {
                        const raw = vals.chan_pan[c] & 0x7f;
                        const d: i16 = if (coarse) 8 else 1;
                        // a nudge leaves SURROUND onto the 0..64 line
                        const base: u8 = if (raw == ordedit.PAN_SURROUND) 32 else raw;
                        return .{ .chan_field = .{
                            .chan = c,
                            .field = .pan,
                            .val = ordedit.nudge(
                                base,
                                if (up_dir) d else -d,
                                ordedit.PAN_MAX,
                            ),
                        } };
                    },
                    .chip => |c| {
                        const d: i8 = if (coarse) 20 else CHIP_PAN_STEP;
                        const cur_pan: i16 = vals.chip_pan[c];
                        return .{ .chip_pan = .{
                            .chip = c,
                            .pan = @intCast(std.math.clamp(
                                cur_pan + (if (up_dir) d else -d),
                                -100,
                                100,
                            )),
                        } };
                    },
                    else => return null,
                },
                .fader => {
                    const step: f32 = if (coarse) FADER_STEP_COARSE else FADER_STEP;
                    return faderAct(ref, nudgedFader(
                        faderOf(vals, ref),
                        if (up_dir) step else -step,
                    ));
                },
                .mute => return key(cur, ctx, vals, .mute),
                .solo => return key(cur, ctx, vals, .solo),
                // a bool's nudge is a flip (the mute rows' rule)
                .eq => return key(cur, ctx, vals, .enter),
                .eq_lo, .eq_mid, .eq_hi => {
                    // dialing a band ARMS the EQ — arm-by-shaping,
                    // the fader's own rule
                    const step: f32 = if (coarse) dsp.EQ_STEP_COARSE else dsp.EQ_STEP;
                    var e = eqOf(vals, ref);
                    e.on = true;
                    const band = bandPtr(&e, slot);
                    band.* = std.math.clamp(
                        band.* + (if (up_dir) step else -step),
                        -dsp.EQ_DB_RAIL,
                        dsp.EQ_DB_RAIL,
                    );
                    return eqAct(ref, e);
                },
            }
        },
        .enter, .bypass => switch (slot) {
            .fader => {
                var f = faderOf(vals, ref);
                f.on = !f.on;
                return faderAct(ref, f);
            },
            .mute => return key(cur, ctx, vals, .mute),
            .solo => return key(cur, ctx, vals, .solo),
            // anywhere in the EQ section, ENTER/'b' is ITS bypass —
            // the dialed bands ride along for the A/B (the .zon keeps
            // a bypassed-but-dialed EQ on purpose)
            .eq, .eq_lo, .eq_mid, .eq_hi => {
                var e = eqOf(vals, ref);
                e.on = !e.on;
                return eqAct(ref, e);
            },
            else => return null,
        },
        .zero => switch (slot) {
            .fader => {
                var f = faderOf(vals, ref);
                if (!f.on) return null; // a dead knob stays where it is
                f.db = 0;
                return faderAct(ref, f);
            },
            .eq => {
                var e = eqOf(vals, ref);
                if (!e.on) return null;
                e.lo_db = 0; // flat, still armed — the whole section
                e.mid_db = 0;
                e.hi_db = 0;
                return eqAct(ref, e);
            },
            .eq_lo, .eq_mid, .eq_hi => {
                var e = eqOf(vals, ref);
                if (!e.on) return null;
                bandPtr(&e, slot).* = 0;
                return eqAct(ref, e);
            },
            else => return null,
        },
    }
}

/// A fader's face: "BYP" when off, else the signed dB with one decimal.
pub fn faderText(f: dsp.Fader, out: *[6]u8) []const u8 {
    if (!f.on) return "BYP";
    if (f.db >= 0) return std.fmt.bufPrint(out, "+{d:.1}", .{f.db}) catch "?";
    return std.fmt.bufPrint(out, "{d:.1}", .{f.db}) catch "?";
}

/// An EQ band's face: signed whole dB ("+2", "-12", "+0") — the
/// console's steps are integers, so the cell stays narrow. The EQ
/// state row itself is "ON"/"BYP" text (state as text, the s27 rule);
/// the view dims the bands while bypassed but the WORDS carry it.
pub fn bandText(db: f32, out: *[6]u8) []const u8 {
    const i: i32 = @intFromFloat(@round(db));
    if (i >= 0) return std.fmt.bufPrint(out, "+{d}", .{i}) catch "?";
    return std.fmt.bufPrint(out, "{d}", .{i}) catch "?";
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

test "strips: channels, chips, then the pinned output section" {
    var buf: [MAX_STRIPS]StripRef = undefined;
    const list = strips(testCtx(), &buf);
    try t.expectEqual(@as(usize, 7), list.len); // 3 CH + 2 chips + sum + master
    try t.expectEqual(@as(u8, 0), list[0].chan);
    try t.expectEqual(@as(u8, 2), list[2].chan);
    try t.expectEqual(@as(u8, 0), list[3].chip);
    try t.expectEqual(@as(u8, 2), list[4].chip); // parked chip 1 skipped
    try t.expect(list[5] == .it_sum);
    try t.expect(list[6] == .master);
    try t.expectEqual(@as(usize, 2), pinnedCount(testCtx()));

    // an SWM-only session: no CH strips, no IT-SUM — chips + MASTER
    var buf2: [MAX_STRIPS]StripRef = undefined;
    const l2 = strips(.{ .chips = .{ true, false, false, false } }, &buf2);
    try t.expectEqual(@as(usize, 2), l2.len);
    try t.expect(l2[0] == .chip);
    try t.expect(l2[1] == .master);
}

test "the cursor walks strips across the seam and clamps slots" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    const vols: [64]u8 = @splat(64);
    const pans: [64]u8 = @splat(32);
    const vals = Vals{ .chan_vol = &vols, .chan_pan = &pans, .room = &room };

    // CH strip has 8 slots (vol..eq_hi); walk down to the bottom band,
    // then RIGHT onto the master at the far end keeps the cursor legal
    // (5 slots there: fader + the EQ section)
    var d: usize = 0;
    while (d < 9) : (d += 1) _ = key(&cur, ctx, vals, .down);
    try t.expectEqual(@as(usize, 7), cur.slot); // clamped at eq_hi
    var i: usize = 0;
    while (i < 10) : (i += 1) _ = key(&cur, ctx, vals, .right);
    try t.expectEqual(@as(usize, 6), cur.strip); // clamped at MASTER
    try t.expectEqual(@as(usize, 4), cur.slot); // its own eq_hi
}

test "the song's numbers come back as chan_field values" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    var vols: [64]u8 = @splat(64);
    vols[0] = 60;
    var pans: [64]u8 = @splat(32);
    pans[1] = ordedit.PAN_SURROUND;
    const vals = Vals{ .chan_vol = &vols, .chan_pan = &pans, .room = &room };

    const a = key(&cur, ctx, vals, .inc).?;
    try t.expectEqual(@as(u8, 61), a.chan_field.val); // vol 60 + 1
    const b = key(&cur, ctx, vals, .dec_coarse).?;
    try t.expectEqual(@as(u8, 52), b.chan_field.val); // vol 60 - 8

    // pan on CH02: a nudge leaves surround onto the line
    _ = key(&cur, ctx, vals, .right);
    _ = key(&cur, ctx, vals, .down);
    const c = key(&cur, ctx, vals, .inc).?;
    try t.expectEqual(ordedit.ChanField.pan, c.chan_field.field);
    try t.expectEqual(@as(u8, 33), c.chan_field.val);

    // 'm' from ANY slot mutes the strip's channel (toggle: unmuted -> 1)
    const m = key(&cur, ctx, vals, .mute).?;
    try t.expectEqual(@as(u8, 1), m.chan_field.val);
}

test "faders: nudge ARMS a bypassed one; enter toggles; zero recenters" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    room.chips[2].fader = .{ .on = false, .db = -4.0 }; // dialed, bypassed
    const vols: [64]u8 = @splat(64);
    const pans: [64]u8 = @splat(32);
    const vals = Vals{ .chan_vol = &vols, .chan_pan = &pans, .room = &room };

    cur.strip = 4; // chip 2's strip
    const a = key(&cur, ctx, vals, .inc).?; // arm-by-shaping
    try t.expect(a.chip_fader.f.on);
    try t.expectEqual(@as(f32, -3.5), a.chip_fader.f.db);
    try t.expectEqual(@as(u8, 2), a.chip_fader.chip);

    cur.strip = 5; // IT-SUM
    const b = key(&cur, ctx, vals, .enter).?; // toggle on from virgin
    try t.expect(b.sum_fader.on);
    try t.expectEqual(@as(f32, 0.0), b.sum_fader.db);

    room.master.fader = .{ .on = true, .db = 7.5 };
    cur.strip = 6; // MASTER
    const c = key(&cur, ctx, vals, .zero).?;
    try t.expect(c.master_fader.on);
    try t.expectEqual(@as(f32, 0.0), c.master_fader.db);
    // the reducer never mutates the room — values come back for the
    // apply site, so a second nudge still reads the UNAPPLIED 7.5
    const d = key(&cur, ctx, vals, .inc_coarse).?;
    try t.expectEqual(@as(f32, 10.5), d.master_fader.db);
    // and the rails clamp: +12 is the ceiling
    room.master.fader.db = 11.0;
    const e = key(&cur, ctx, vals, .inc_coarse).?;
    try t.expectEqual(@as(f32, 12.0), e.master_fader.db);
}

test "EQ: nudging a band ARMS it, rails clamp, ENTER is bypass, 0 flattens" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    const vols: [64]u8 = @splat(64);
    const pans: [64]u8 = @splat(32);
    const vals = Vals{ .chan_vol = &vols, .chan_pan = &pans, .room = &room };

    // CH01, down to eq_lo (slot 5): the first nudge arms AND dials
    cur.slot = 5;
    const a = key(&cur, ctx, vals, .inc).?;
    try t.expect(a.chan_eq.eq.on);
    try t.expectEqual(@as(f32, 1.0), a.chan_eq.eq.lo_db);
    try t.expectEqual(@as(u8, 0), a.chan_eq.chan);

    // rails: a dialed room clamps at +-12 (coarse steps included)
    room.chan_eq[0] = .{ .on = true, .lo_db = 11.0 };
    const b = key(&cur, ctx, vals, .inc_coarse).?;
    try t.expectEqual(dsp.EQ_DB_RAIL, b.chan_eq.eq.lo_db);

    // ENTER anywhere in the section toggles ITS bypass, values ride
    const c = key(&cur, ctx, vals, .enter).?;
    try t.expect(!c.chan_eq.eq.on);
    try t.expectEqual(@as(f32, 11.0), c.chan_eq.eq.lo_db);

    // '0' on a band zeroes THAT band (armed only)...
    room.chan_eq[0] = .{ .on = true, .lo_db = 4.0, .hi_db = -2.0 };
    const d = key(&cur, ctx, vals, .zero).?;
    try t.expectEqual(@as(f32, 0.0), d.chan_eq.eq.lo_db);
    try t.expectEqual(@as(f32, -2.0), d.chan_eq.eq.hi_db);
    // ...on the EQ row it flattens the whole section, still armed
    cur.slot = 4;
    const e = key(&cur, ctx, vals, .zero).?;
    try t.expect(e.chan_eq.eq.on);
    try t.expectEqual(@as(f32, 0.0), e.chan_eq.eq.hi_db);
    // and a bypassed EQ refuses the zero — a dead knob stays put
    room.chan_eq[0].on = false;
    try t.expect(key(&cur, ctx, vals, .zero) == null);
    // a nudge ON the state row is the toggle (a bool's nudge flips)
    const f = key(&cur, ctx, vals, .inc).?;
    try t.expect(f.chan_eq.eq.on);
}

test "EQ: every strip kind returns its own action, MID/HI bands address" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    room.chips[2].eq = .{ .on = true, .mid_db = -1.0 };
    const vols: [64]u8 = @splat(64);
    const pans: [64]u8 = @splat(32);
    const vals = Vals{ .chan_vol = &vols, .chan_pan = &pans, .room = &room };

    cur.strip = 4; // chip 2 (parked chip 1 skipped)
    cur.slot = 6; // eq_mid
    const a = key(&cur, ctx, vals, .dec).?;
    try t.expectEqual(@as(u8, 2), a.chip_eq.chip);
    try t.expectEqual(@as(f32, -2.0), a.chip_eq.eq.mid_db);

    cur.strip = 5; // IT-SUM: slots fader,mute,solo,eq,lo,mid,hi
    cur.slot = 6; // eq_hi
    const b = key(&cur, ctx, vals, .inc_coarse).?;
    try t.expect(b.sum_eq.on);
    try t.expectEqual(@as(f32, 3.0), b.sum_eq.hi_db);

    cur.strip = 6; // MASTER: fader,eq,lo,mid,hi
    cur.slot = 2; // eq_lo
    const c = key(&cur, ctx, vals, .dec).?;
    try t.expect(c.master_eq.on);
    try t.expectEqual(@as(f32, -1.0), c.master_eq.lo_db);
    // the reducer never mutates the room — the same nudge again still
    // reads the UNAPPLIED virgin master EQ
    const d = key(&cur, ctx, vals, .dec).?;
    try t.expectEqual(@as(f32, -1.0), d.master_eq.lo_db);
}

test "strip glances: chips and the IT-SUM mute/solo as masks, master refuses" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    const vols: [64]u8 = @splat(64);
    const pans: [64]u8 = @splat(32);
    const vals = Vals{ .chan_vol = &vols, .chan_pan = &pans, .room = &room };

    cur.strip = 3; // chip 0
    try t.expectEqual(@as(u8, 1), key(&cur, ctx, vals, .mute).?.strip_mute);
    cur.strip = 4; // chip 2
    try t.expectEqual(@as(u8, 3), key(&cur, ctx, vals, .solo).?.strip_solo);
    cur.strip = 5; // IT-SUM
    try t.expectEqual(@as(u8, 0), key(&cur, ctx, vals, .mute).?.strip_mute);
    cur.strip = 6; // MASTER: no mute — null, so the caller can signpost
    try t.expect(key(&cur, ctx, vals, .mute) == null);
}
