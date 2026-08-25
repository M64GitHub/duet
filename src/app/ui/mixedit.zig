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
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const dsp = duet.audio.dsp;
const ordedit = @import("ordedit.zig");
const screens = @import("screens.zig"); // THE ZONES — shared with the grid

pub const MAX_STRIPS = 52 + 4 + 4 + 8 + 3; // PCM cap + chips + DUST + DUSK + IT-SUM/MASTER/DYN

pub const FADER_MIN_DB: f32 = -60.0;
pub const FADER_MAX_DB: f32 = 12.0;
pub const FADER_STEP: f32 = 0.5;
pub const FADER_STEP_COARSE: f32 = 3.0;
pub const CHIP_PAN_STEP: i8 = 5;

// the DYN tower's knob steps (the ranges are dsp.zig's rails)
pub const THR_STEP: f32 = 1.0;
pub const THR_STEP_COARSE: f32 = 6.0;
pub const MK_STEP: f32 = 0.5;
pub const MK_STEP_COARSE: f32 = 3.0;
pub const CEIL_STEP: f32 = 0.1; // mastering ceilings live at -0.3
pub const CEIL_STEP_COARSE: f32 = 1.0;

/// The stepped knobs walk LADDERS, the SSL way — musical rungs, not
/// float soup. A hand-edited `.zon` value between rungs loads, clamps
/// and PLAYS exactly; the next nudge snaps onto the ladder.
pub const RATIO_LADDER = [_]f32{ 1.5, 2, 3, 4, 6, 8, 10, 20 };
pub const ATK_LADDER = [_]f32{ 0.1, 0.3, 1, 3, 10, 30 }; // ms
pub const REL_LADDER = [_]f32{ 50, 100, 200, 400, 800, 1600 }; // ms

pub const StripRef = union(enum) {
    chan: u8, // a live IT column (channel index — columns are channels here)
    chip: u8, // a live chip (0..3)
    /// An ARMED DUST slot (0..3), XIII.b+. It is rig, so it stands in
    /// the rig zone — after the chips, before the pinned output. Its
    /// rows are a chip strip's exactly, PAN included: DUST's pan is a
    /// MIX fact and lives in the room (DESIGN-DUST §5.5).
    syn: u8,
    /// An ARMED DUSK slot (0..7), XIV.b+ — the same rows one bank over
    /// (the walk order is the SETUP ladder's: DUST's four, then
    /// DUSK's eight), except the pot: a DUSK slot is a STEREO source,
    /// so its PAN row is a BALANCE over that stereo — the far side
    /// attenuates, nothing ever boosts (DESIGN-DUSK §8's strip-chain
    /// law). Same key gestures, same rails, its own room fact
    /// (`dusk_bal`) and its own undo address.
    dusk: u8,
    it_sum,
    master,
    /// THE DYN TOWER (I.3e): the master chain's comp + limiter as one
    /// pinned unit strip at the far right — the signal's own end. Its
    /// rows are TWO SECTIONS (the CH strip's own idiom): the comp over
    /// the limiter, self-labeled cells (the gutter names the COMMON
    /// strip shape, which these rows are not).
    dyn,
};

/// The slots a strip's cursor can stand on, top to bottom.
pub const Slot = enum {
    vol,
    pan,
    fader,
    mute,
    solo,
    eq,
    eq_lo,
    eq_mid,
    eq_hi,
    // the DYN tower (I.3e)
    comp, // the comp section's state row (ENTER/b = bypass)
    comp_thr,
    comp_rat,
    comp_atk,
    comp_rel,
    comp_mk,
    lim, // the limiter section's state row
    lim_ceil,
};

pub const Ctx = struct {
    it_channels: u8 = 0, // live PCM columns (0 = no module)
    chips: [4]bool = @splat(false),
    /// The ARMED DUST slots (XIII.b+) — a parked one has no strip, the
    /// way a parked chip has none.
    syn: [4]bool = @splat(false),
    /// ... and the ARMED DUSK slots (XIV.b+), the same law.
    dusk: [8]bool = @splat(false),
    has_module: bool = false,
    /// THE CH-HOP (the pattern grid's own stride, `.chan_hop`): how
    /// many strips Ctrl+Left/Right jump. A 60-channel console is
    /// unreachable one step at a time — the same problem the pattern
    /// page solved, solved the same way.
    hop: u8 = 1,
};

/// Build the strip list: channels, chips, then the pinned output
/// section — IT-SUM, MASTER, DYN (signal order, ending at the right
/// edge). List order IS walk order; the VIEW pins the tail.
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
    buf[n] = .master;
    n += 1;
    buf[n] = .dyn;
    n += 1;
    return buf[0..n];
}

/// How many strips of the list belong to the PIN (the output section).
pub fn pinnedCount(ctx: Ctx) usize {
    return if (ctx.has_module) 3 else 2;
}

/// THE CONSOLE'S ZONES (IX.4, m64: *"on the MIXER page we can go 3
/// parts: IT channels, SID channels, master"*). The strip list already
/// IS those runs in that order, so this only names where each one
/// starts — and an EMPTY run is not a zone, or ALT+RIGHT on a chipless
/// song would stop at a boundary with nothing behind it. Which is also
/// why DUST's four (XIII.b+) cost nothing until a slot is armed.
pub fn zoneStarts(ctx: Ctx, out: *[screens.MAX_ZONES]usize) []const usize {
    const runs = [_]usize{
        if (ctx.has_module) @min(ctx.it_channels, 52) else 0, // the CH strips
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
        pinnedCount(ctx), // IT-SUM / MASTER / DYN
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

pub fn slotsOf(ref: StripRef) []const Slot {
    return switch (ref) {
        .chan => &.{ .vol, .pan, .mute, .solo, .eq, .eq_lo, .eq_mid, .eq_hi },
        .chip, .syn, .dusk => &.{ .fader, .pan, .mute, .solo, .eq, .eq_lo, .eq_mid, .eq_hi },
        .it_sum => &.{ .fader, .mute, .solo, .eq, .eq_lo, .eq_mid, .eq_hi },
        .master => &.{ .fader, .eq, .eq_lo, .eq_mid, .eq_hi },
        .dyn => &.{
            .comp, .comp_thr, .comp_rat, .comp_atk, .comp_rel, .comp_mk,
            .lim,  .lim_ceil,
        },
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
    hop_left, // CTRL+LEFT — ctx.hop strips at once (the CH-HOP)
    hop_right, // CTRL+RIGHT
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
    syn_fader: struct { slot: u8, f: dsp.Fader },
    dusk_fader: struct { slot: u8, f: dsp.Fader },
    master_fader: dsp.Fader,
    chip_pan: struct { chip: u8, pan: i8 }, // the rig's fact
    /// ... and DUST's, which is the ROOM's (XIII.b+, m64's ruling)
    syn_pan: struct { slot: u8, pan: i8 },
    /// DUSK's pot is a BALANCE over the slot's own stereo (§8's
    /// strip-chain law) — same gesture, its own room fact and record
    dusk_bal: struct { slot: u8, bal: i8 },
    /// the room's EQs (I.3c) — the WHOLE new state travels, so an
    /// arm-plus-nudge is one value, one record, one gesture
    chan_eq: struct { chan: u8, eq: dsp.Eq },
    sum_eq: dsp.Eq,
    chip_eq: struct { chip: u8, eq: dsp.Eq },
    syn_eq: struct { slot: u8, eq: dsp.Eq },
    dusk_eq: struct { slot: u8, eq: dsp.Eq },
    master_eq: dsp.Eq,
    /// the master dynamics (I.3e) — the EQ's whole-state rule
    master_comp: dsp.Comp,
    master_lim: dsp.Lim,
    /// strip glances: 0 = IT-SUM, 1..4 = chip+1, 5..8 = DUST slot+5,
    /// 9..16 = DUSK slot+9
    strip_mute: u8,
    strip_solo: u8,
};

/// The glance index of a DUST slot's strip (the numbering above, in one
/// place — the mask composer and the receipts both read it).
pub fn synStripIndex(slot: u8) u8 {
    return 5 + slot;
}

/// ... and a DUSK slot's, one bank past DUST's four.
pub fn duskStripIndex(slot: u8) u8 {
    return 9 + slot;
}

/// How many strip glances exist (the arrays and the solo mask size).
pub const N_STRIP_GLANCES = 17;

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

// the DYN tower reaches none of these — its slots are its own; the
// .dyn arms below are the type's proof, not a path

fn faderOf(vals: Vals, ref: StripRef) dsp.Fader {
    return switch (ref) {
        .it_sum => vals.room.it_sum.fader,
        .master => vals.room.master.fader,
        .chip => |c| vals.room.chips[c].fader,
        .syn => |s| vals.room.dust[s].fader,
        .dusk => |s| vals.room.dusk[s].fader,
        .chan, .dyn => .{},
    };
}

fn faderAct(ref: StripRef, f: dsp.Fader) Action {
    return switch (ref) {
        .it_sum => .{ .sum_fader = f },
        .master => .{ .master_fader = f },
        .chip => |c| .{ .chip_fader = .{ .chip = c, .f = f } },
        .syn => |s| .{ .syn_fader = .{ .slot = s, .f = f } },
        .dusk => |s| .{ .dusk_fader = .{ .slot = s, .f = f } },
        .chan, .dyn => unreachable,
    };
}

fn eqOf(vals: Vals, ref: StripRef) dsp.Eq {
    return switch (ref) {
        .chan => |c| vals.room.chan_eq[c],
        .chip => |c| vals.room.chips[c].eq,
        .syn => |s| vals.room.dust[s].eq,
        .dusk => |s| vals.room.dusk[s].eq,
        .it_sum => vals.room.it_sum.eq,
        .master => vals.room.master.eq,
        .dyn => .{},
    };
}

fn eqAct(ref: StripRef, e: dsp.Eq) Action {
    return switch (ref) {
        .chan => |c| .{ .chan_eq = .{ .chan = c, .eq = e } },
        .chip => |c| .{ .chip_eq = .{ .chip = c, .eq = e } },
        .syn => |s| .{ .syn_eq = .{ .slot = s, .eq = e } },
        .dusk => |s| .{ .dusk_eq = .{ .slot = s, .eq = e } },
        .it_sum => .{ .sum_eq = e },
        .master => .{ .master_eq = e },
        .dyn => unreachable,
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

/// Step onto the next ladder rung: up takes the smallest rung above
/// the current value, down the largest below — so a hand-edited value
/// between rungs steps to its neighbours, never across them.
fn ladderStep(l: []const f32, cur: f32, up: bool) f32 {
    if (up) {
        for (l) |v| {
            if (v > cur + 1e-4) return v;
        }
        return l[l.len - 1];
    }
    var i = l.len;
    while (i > 0) {
        i -= 1;
        if (l[i] < cur - 1e-4) return l[i];
    }
    return l[0];
}

/// Which DYN section a slot belongs to (the view dims by section).
pub fn isCompSlot(slot: Slot) bool {
    return switch (slot) {
        .comp, .comp_thr, .comp_rat, .comp_atk, .comp_rel, .comp_mk => true,
        else => false,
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
        // the CH-HOP: ctx.hop strips at a stride, clamped at the ends
        // (the pattern grid's own gesture — no wrap, the pin is the
        // far wall)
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
        .mute => return switch (ref) {
            .chan => |c| .{ .chan_field = .{
                .chan = c,
                .field = .mute,
                .val = @intFromBool(vals.chan_pan[c] & ordedit.PAN_MUTE_BIT == 0),
            } },
            .chip => |c| .{ .strip_mute = c + 1 },
            .syn => |s| .{ .strip_mute = synStripIndex(s) },
            .dusk => |s| .{ .strip_mute = duskStripIndex(s) },
            .it_sum => .{ .strip_mute = 0 },
            .master, .dyn => null, // the output end has no mute — it is the room
        },
        .solo => return switch (ref) {
            .chan => |c| .{ .chan_solo = c },
            .chip => |c| .{ .strip_solo = c + 1 },
            .syn => |s| .{ .strip_solo = synStripIndex(s) },
            .dusk => |s| .{ .strip_solo = duskStripIndex(s) },
            .it_sum => .{ .strip_solo = 0 },
            .master, .dyn => null,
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
                    // the same pot, the other owner: a SYN strip's pan
                    // is the ROOM's, so the value comes back for the
                    // `.mixer` scope and not for the rig (XIII.b+)
                    .syn => |s| {
                        const d: i8 = if (coarse) 20 else CHIP_PAN_STEP;
                        const cur_pan: i16 = vals.room.dust_pan[s];
                        return .{ .syn_pan = .{
                            .slot = s,
                            .pan = @intCast(std.math.clamp(
                                cur_pan + (if (up_dir) d else -d),
                                -100,
                                100,
                            )),
                        } };
                    },
                    // ... and a DUSK strip's is a BALANCE (§8's law):
                    // one gesture, the same rails, its own meaning —
                    // the far side attenuates instead of the source
                    // re-panning
                    .dusk => |s| {
                        const d: i8 = if (coarse) 20 else CHIP_PAN_STEP;
                        const cur_bal: i16 = vals.room.dusk_bal[s];
                        return .{ .dusk_bal = .{
                            .slot = s,
                            .bal = @intCast(std.math.clamp(
                                cur_bal + (if (up_dir) d else -d),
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
                .comp, .lim => return key(cur, ctx, vals, .enter),
                // dialing any dynamics knob ARMS its section — the
                // same arm-by-shaping rule as every fader and band
                .comp_thr, .comp_rat, .comp_atk, .comp_rel, .comp_mk => {
                    var c = vals.room.comp;
                    c.on = true;
                    switch (slot) {
                        .comp_thr => c.thr_db = std.math.clamp(
                            c.thr_db + (if (up_dir) @as(f32, 1) else -1) *
                                (if (coarse) THR_STEP_COARSE else THR_STEP),
                            dsp.COMP_THR_MIN,
                            0,
                        ),
                        .comp_rat => c.ratio = ladderStep(&RATIO_LADDER, c.ratio, up_dir),
                        .comp_atk => c.atk_ms = ladderStep(&ATK_LADDER, c.atk_ms, up_dir),
                        .comp_rel => c.rel_ms = ladderStep(&REL_LADDER, c.rel_ms, up_dir),
                        .comp_mk => c.mk_db = std.math.clamp(
                            c.mk_db + (if (up_dir) @as(f32, 1) else -1) *
                                (if (coarse) MK_STEP_COARSE else MK_STEP),
                            0,
                            dsp.COMP_MK_MAX,
                        ),
                        else => unreachable,
                    }
                    return .{ .master_comp = c };
                },
                .lim_ceil => {
                    var l = vals.room.lim;
                    l.on = true;
                    l.ceil_db = std.math.clamp(
                        l.ceil_db + (if (up_dir) @as(f32, 1) else -1) *
                            (if (coarse) CEIL_STEP_COARSE else CEIL_STEP),
                        dsp.LIM_CEIL_MIN,
                        0,
                    );
                    // the 0.1 walk must not drift off the tenths grid
                    l.ceil_db = @round(l.ceil_db * 10.0) / 10.0;
                    return .{ .master_lim = l };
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
            // the same section rule on the DYN tower: ENTER/'b' on any
            // comp row is the COMP's bypass, on any lim row the LIM's
            .comp, .comp_thr, .comp_rat, .comp_atk, .comp_rel, .comp_mk => {
                var c = vals.room.comp;
                c.on = !c.on;
                return .{ .master_comp = c };
            },
            .lim, .lim_ceil => {
                var l = vals.room.lim;
                l.on = !l.on;
                return .{ .master_lim = l };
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
            // '0' is THE NEUTRAL wherever it lands, and on a pan pot the
            // neutral is the centre (XIII.b+: the SYN strip's pot and the
            // chip's are one gesture, so they answer the same key)
            .pan => switch (ref) {
                .chan => |c| {
                    if (vals.chan_pan[c] & 0x7f == 32) return null;
                    return .{ .chan_field = .{ .chan = c, .field = .pan, .val = 32 } };
                },
                .chip => |c| {
                    if (vals.chip_pan[c] == 0) return null;
                    return .{ .chip_pan = .{ .chip = c, .pan = 0 } };
                },
                .syn => |s| {
                    if (vals.room.dust_pan[s] == 0) return null;
                    return .{ .syn_pan = .{ .slot = s, .pan = 0 } };
                },
                .dusk => |s| {
                    if (vals.room.dusk_bal[s] == 0) return null;
                    return .{ .dusk_bal = .{ .slot = s, .bal = 0 } };
                },
                else => return null,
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
            // '0' on the dynamics means THE DEFAULT (the born value) —
            // a compressor knob's neutral is not 0. Section rows reset
            // the whole section, knob rows just their knob; still
            // armed, and a dead section refuses (the fader's rule).
            .comp => {
                if (!vals.room.comp.on) return null;
                return .{ .master_comp = .{ .on = true } };
            },
            .comp_thr, .comp_rat, .comp_atk, .comp_rel, .comp_mk => {
                var c = vals.room.comp;
                if (!c.on) return null;
                const d = dsp.Comp{};
                switch (slot) {
                    .comp_thr => c.thr_db = d.thr_db,
                    .comp_rat => c.ratio = d.ratio,
                    .comp_atk => c.atk_ms = d.atk_ms,
                    .comp_rel => c.rel_ms = d.rel_ms,
                    .comp_mk => c.mk_db = d.mk_db,
                    else => unreachable,
                }
                return .{ .master_comp = c };
            },
            .lim => {
                if (!vals.room.lim.on) return null;
                return .{ .master_lim = .{ .on = true } };
            },
            .lim_ceil => {
                var l = vals.room.lim;
                if (!l.on) return null;
                l.ceil_db = (dsp.Lim{}).ceil_db;
                return .{ .master_lim = l };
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

/// A DYN knob's face, per knob dialect — THR whole dB ("-18"), the
/// ladder knobs plain numbers ("1.5", "10", "1600"), MK signed tenths
/// ("+2.5"), CEIL signed tenths ("-0.3"). Max 5 chars: the tower's
/// value field.
pub fn dynValText(slot: Slot, v: f32, out: *[6]u8) []const u8 {
    return switch (slot) {
        .comp_thr => std.fmt.bufPrint(out, "{d}", .{
            @as(i32, @intFromFloat(@round(v))),
        }) catch "?",
        .comp_mk => if (v >= 0)
            std.fmt.bufPrint(out, "+{d}", .{v}) catch "?"
        else
            std.fmt.bufPrint(out, "{d}", .{v}) catch "?",
        .lim_ceil => std.fmt.bufPrint(out, "{d}", .{v}) catch "?",
        else => std.fmt.bufPrint(out, "{d}", .{v}) catch "?",
    };
}

/// A DYN section state cell: "BYP", "ON" — or the LIVE gain reduction
/// ("-4.2") while it is working, the GR meter's text twin. A number
/// can only mean ON, so the state stays readable in every dump.
pub fn dynStateText(on: bool, gr_db: f32, out: *[6]u8) []const u8 {
    if (!on) return "BYP";
    if (gr_db > 0.05)
        return std.fmt.bufPrint(out, "-{d:.1}", .{gr_db}) catch "ON";
    return "ON";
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
    try t.expectEqual(@as(usize, 8), list.len); // 3 CH + 2 chips + sum + master + dyn
    try t.expectEqual(@as(u8, 0), list[0].chan);
    try t.expectEqual(@as(u8, 2), list[2].chan);
    try t.expectEqual(@as(u8, 0), list[3].chip);
    try t.expectEqual(@as(u8, 2), list[4].chip); // parked chip 1 skipped
    try t.expect(list[5] == .it_sum);
    try t.expect(list[6] == .master);
    try t.expect(list[7] == .dyn); // the signal's end, at the far right
    try t.expectEqual(@as(usize, 3), pinnedCount(testCtx()));

    // an SWM-only session: no CH strips, no IT-SUM — chips + MASTER + DYN
    var buf2: [MAX_STRIPS]StripRef = undefined;
    const l2 = strips(.{ .chips = .{ true, false, false, false } }, &buf2);
    try t.expectEqual(@as(usize, 3), l2.len);
    try t.expect(l2[0] == .chip);
    try t.expect(l2[1] == .master);
    try t.expect(l2[2] == .dyn);
}

test "the cursor walks strips across the seam and clamps slots" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    const vols: [64]u8 = @splat(64);
    const pans: [64]u8 = @splat(32);
    const vals = Vals{ .chan_vol = &vols, .chan_pan = &pans, .room = &room };

    // CH strip has 8 slots (vol..eq_hi); walk down to the bottom band,
    // then RIGHT to the far end: the cursor clamps its depth at each
    // strip it crosses (IT-SUM's 7, then the master's 5) and lands on
    // the DYN tower still at that depth — slot 4, the comp's REL row
    var d: usize = 0;
    while (d < 9) : (d += 1) _ = key(&cur, ctx, vals, .down);
    try t.expectEqual(@as(usize, 7), cur.slot); // clamped at eq_hi
    var i: usize = 0;
    while (i < 10) : (i += 1) _ = key(&cur, ctx, vals, .right);
    try t.expectEqual(@as(usize, 7), cur.strip); // clamped at DYN
    try t.expectEqual(@as(usize, 4), cur.slot);
    // and the tower's own depth exists: DOWN reaches the ceiling row
    var d2: usize = 0;
    while (d2 < 9) : (d2 += 1) _ = key(&cur, ctx, vals, .down);
    try t.expectEqual(@as(usize, 7), cur.slot); // lim_ceil
    // one strip LEFT is the master, whose 5 slots clamp the depth
    _ = key(&cur, ctx, vals, .left);
    try t.expectEqual(@as(usize, 6), cur.strip);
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

test "the CH-HOP jumps strips at its stride and clamps at the walls" {
    var cur = Cursor{};
    var ctx = testCtx(); // 8 strips: 3 CH + 2 chips + sum + master + dyn
    ctx.hop = 4;
    var room: dsp.Room = .{};
    const vols: [64]u8 = @splat(64);
    const pans: [64]u8 = @splat(32);
    const vals = Vals{ .chan_vol = &vols, .chan_pan = &pans, .room = &room };

    _ = key(&cur, ctx, vals, .hop_right).?;
    try t.expectEqual(@as(usize, 4), cur.strip); // chip 2's strip
    _ = key(&cur, ctx, vals, .hop_right);
    try t.expectEqual(@as(usize, 7), cur.strip); // clamped at DYN, no wrap
    _ = key(&cur, ctx, vals, .hop_left);
    try t.expectEqual(@as(usize, 3), cur.strip);
    _ = key(&cur, ctx, vals, .hop_left);
    try t.expectEqual(@as(usize, 0), cur.strip); // clamped at CH01
    // a hop of 0 still moves one (a stride of zero is a dead key)
    ctx.hop = 0;
    _ = key(&cur, ctx, vals, .hop_right);
    try t.expectEqual(@as(usize, 1), cur.strip);
}

test "the DYN tower: nudges arm and step in each knob's own dialect" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    const vols: [64]u8 = @splat(64);
    const pans: [64]u8 = @splat(32);
    const vals = Vals{ .chan_vol = &vols, .chan_pan = &pans, .room = &room };

    cur.strip = 7; // the DYN tower
    cur.slot = 1; // THR
    const a = key(&cur, ctx, vals, .dec).?; // arm-by-shaping
    try t.expect(a.master_comp.on);
    try t.expectEqual(@as(f32, -19.0), a.master_comp.thr_db);
    const a2 = key(&cur, ctx, vals, .dec_coarse).?;
    try t.expectEqual(@as(f32, -24.0), a2.master_comp.thr_db);

    // RATIO walks the ladder: 2 up is 3, 2 down is 1.5 (and clamps)
    cur.slot = 2;
    try t.expectEqual(@as(f32, 3.0), key(&cur, ctx, vals, .inc).?.master_comp.ratio);
    try t.expectEqual(@as(f32, 1.5), key(&cur, ctx, vals, .dec).?.master_comp.ratio);
    room.comp.ratio = 20;
    try t.expectEqual(@as(f32, 20.0), key(&cur, ctx, vals, .inc).?.master_comp.ratio);
    room.comp.ratio = 5; // a hand-edited .zon value between rungs
    try t.expectEqual(@as(f32, 6.0), key(&cur, ctx, vals, .inc).?.master_comp.ratio);
    try t.expectEqual(@as(f32, 4.0), key(&cur, ctx, vals, .dec).?.master_comp.ratio);
    room.comp.ratio = 2;

    // ATK and REL are ladders too; MK clamps at its 0..24 rails
    cur.slot = 3;
    try t.expectEqual(@as(f32, 30.0), key(&cur, ctx, vals, .inc).?.master_comp.atk_ms);
    cur.slot = 4;
    try t.expectEqual(@as(f32, 100.0), key(&cur, ctx, vals, .dec).?.master_comp.rel_ms);
    cur.slot = 5;
    try t.expectEqual(@as(f32, 0.0), key(&cur, ctx, vals, .dec).?.master_comp.mk_db);
    try t.expectEqual(@as(f32, 3.0), key(&cur, ctx, vals, .inc_coarse).?.master_comp.mk_db);

    // the limiter's ceiling: tenths, its own coarse, its own rails
    cur.slot = 7;
    const c = key(&cur, ctx, vals, .dec).?;
    try t.expect(c.master_lim.on);
    try t.expectEqual(@as(f32, -0.4), c.master_lim.ceil_db);
    // the reducer never mutates the room: the next nudge still reads
    // the unapplied -0.3, and the tenths stay on their grid in f32
    const c2 = key(&cur, ctx, vals, .inc).?;
    try t.expectEqual(@as(f32, -0.2), c2.master_lim.ceil_db);
    room.lim.ceil_db = -12.0;
    try t.expectEqual(@as(f32, -12.0), key(&cur, ctx, vals, .dec_coarse).?.master_lim.ceil_db);
}

test "the DYN tower: ENTER is the section's bypass, 0 is the default" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    const vols: [64]u8 = @splat(64);
    const pans: [64]u8 = @splat(32);
    const vals = Vals{ .chan_vol = &vols, .chan_pan = &pans, .room = &room };

    cur.strip = 7;
    cur.slot = 4; // deep in the comp section (REL)
    const a = key(&cur, ctx, vals, .enter).?; // toggle COMP from any of its rows
    try t.expect(a.master_comp.on);
    cur.slot = 6; // the LIM state row
    const b = key(&cur, ctx, vals, .enter).?;
    try t.expect(b.master_lim.on);
    // a nudge on a state row is the toggle (the EQ state row's rule)
    cur.slot = 0;
    try t.expect(key(&cur, ctx, vals, .inc).?.master_comp.on);

    // '0': a knob row back to ITS default, the section row to all of
    // them — armed only; a dead section refuses
    room.comp = .{ .on = true, .thr_db = -30, .ratio = 8, .mk_db = 4 };
    cur.slot = 1;
    try t.expectEqual(@as(f32, -18.0), key(&cur, ctx, vals, .zero).?.master_comp.thr_db);
    cur.slot = 0;
    const z = key(&cur, ctx, vals, .zero).?;
    try t.expect(z.master_comp.on);
    try t.expectEqual(@as(f32, 2.0), z.master_comp.ratio);
    try t.expectEqual(@as(f32, 0.0), z.master_comp.mk_db);
    room.comp.on = false;
    try t.expect(key(&cur, ctx, vals, .zero) == null);
    // and the reducer never mutates the room (the master fader's pin)
    try t.expectEqual(@as(f32, -30.0), room.comp.thr_db);
    // m/s on the tower refuse like the master's (it is the room)
    try t.expect(key(&cur, ctx, vals, .mute) == null);
    try t.expect(key(&cur, ctx, vals, .solo) == null);
}

// ---- XIII.b+ — THE SYN STRIPS ---------------------------------------

test "SYN strips: armed slots stand between the chips and the output" {
    var ctx = testCtx(); // 3 CH + chips 0,2 + sum + master + dyn
    ctx.syn = .{ true, false, false, true };
    var buf: [MAX_STRIPS]StripRef = undefined;
    const list = strips(ctx, &buf);
    try t.expectEqual(@as(usize, 10), list.len);
    try t.expectEqual(@as(u8, 0), list[5].syn); // right after the chips
    try t.expectEqual(@as(u8, 3), list[6].syn); // parked slots skipped
    try t.expect(list[7] == .it_sum);
    // ... and they are a ZONE of their own (ALT+arrows), which costs
    // nothing while no slot is armed
    var zbuf: [screens.MAX_ZONES]usize = undefined;
    try t.expectEqualSlices(usize, &.{ 0, 3, 5, 7 }, zoneStarts(ctx, &zbuf));
    try t.expectEqualSlices(usize, &.{ 0, 3, 5 }, zoneStarts(testCtx(), &zbuf));
    // a SYN strip walks a chip strip's rows exactly
    try t.expectEqualSlices(
        Slot,
        slotsOf(.{ .chip = 0 }),
        slotsOf(.{ .syn = 0 }),
    );
}

test "SYN strips: fader, EQ, the ROOM's pan, and the glance indices" {
    var cur = Cursor{};
    var ctx = testCtx();
    ctx.syn = .{ true, false, false, false };
    var room: dsp.Room = .{};
    const vols: [64]u8 = @splat(64);
    const pans: [64]u8 = @splat(32);
    const vals = Vals{ .chan_vol = &vols, .chan_pan = &pans, .room = &room };

    cur.strip = 5; // SYN1
    // the fader: arm-by-shaping, the room's own knob
    const a = key(&cur, ctx, vals, .inc).?;
    try t.expect(a.syn_fader.f.on);
    try t.expectEqual(@as(u8, 0), a.syn_fader.slot);
    try t.expectEqual(@as(f32, 0.5), a.syn_fader.f.db);

    // the PAN is the STRIP'S (m64's ruling): it comes back as a room
    // value, in the chip pot's own steps, and clamps at the rails
    cur.slot = 1;
    const b = key(&cur, ctx, vals, .dec).?;
    try t.expectEqual(@as(i8, -CHIP_PAN_STEP), b.syn_pan.pan);
    room.dust_pan[0] = -95;
    try t.expectEqual(@as(i8, -100), key(&cur, ctx, vals, .dec_coarse).?.syn_pan.pan);
    // '0' centres a pan pot, and refuses when it is already centred
    try t.expectEqual(@as(i8, 0), key(&cur, ctx, vals, .zero).?.syn_pan.pan);
    room.dust_pan[0] = 0;
    try t.expect(key(&cur, ctx, vals, .zero) == null);

    // mute/solo are the strip glances, past the chips' four
    try t.expectEqual(@as(u8, 5), key(&cur, ctx, vals, .mute).?.strip_mute);
    try t.expectEqual(@as(u8, 5), key(&cur, ctx, vals, .solo).?.strip_solo);

    // and the EQ addresses its own slot
    cur.slot = 6; // eq_mid
    const e = key(&cur, ctx, vals, .inc_coarse).?;
    try t.expect(e.syn_eq.eq.on);
    try t.expectEqual(@as(u8, 0), e.syn_eq.slot);
    try t.expectEqual(dsp.EQ_STEP_COARSE, e.syn_eq.eq.mid_db);
}

// ---- XIV.b+ — THE DUSK STRIPS ---------------------------------------

test "DUSK strips: armed slots stand after DUST's, before the output" {
    var ctx = testCtx(); // 3 CH + chips 0,2 + sum + master + dyn
    ctx.syn = .{ true, false, false, false };
    ctx.dusk = .{ true, false, false, true, false, false, false, true };
    var buf: [MAX_STRIPS]StripRef = undefined;
    const list = strips(ctx, &buf);
    try t.expectEqual(@as(usize, 12), list.len);
    try t.expectEqual(@as(u8, 0), list[5].syn); // DUST first (the ladder)
    try t.expectEqual(@as(u8, 0), list[6].dusk); // then DUSK's armed
    try t.expectEqual(@as(u8, 3), list[7].dusk); // parked slots skipped
    try t.expectEqual(@as(u8, 7), list[8].dusk);
    try t.expect(list[9] == .it_sum);
    // the DUSK run is a ZONE of its own (ALT+arrows) — five runs when
    // everything is armed, and nothing while no slot is
    var zbuf: [screens.MAX_ZONES]usize = undefined;
    try t.expectEqualSlices(usize, &.{ 0, 3, 5, 6, 9 }, zoneStarts(ctx, &zbuf));
    // a DUSK strip walks a chip strip's rows exactly
    try t.expectEqualSlices(Slot, slotsOf(.{ .chip = 0 }), slotsOf(.{ .dusk = 0 }));
    // ... and the glance indices sit one bank past DUST's
    try t.expectEqual(@as(u8, 9), duskStripIndex(0));
    try t.expectEqual(@as(u8, 16), duskStripIndex(7));
}

test "DUSK strips: fader, EQ, and the BALANCE pot (the room's own law)" {
    var cur = Cursor{};
    var ctx = testCtx();
    ctx.dusk[0] = true;
    var room: dsp.Room = .{};
    const vols: [64]u8 = @splat(64);
    const pans: [64]u8 = @splat(32);
    const vals = Vals{ .chan_vol = &vols, .chan_pan = &pans, .room = &room };

    cur.strip = 5; // DUSK1 (3 CH + 2 chips)
    // the fader: arm-by-shaping, the room's own knob
    const a = key(&cur, ctx, vals, .inc).?;
    try t.expect(a.dusk_fader.f.on);
    try t.expectEqual(@as(u8, 0), a.dusk_fader.slot);
    try t.expectEqual(@as(f32, 0.5), a.dusk_fader.f.db);

    // the BALANCE: the pan row's gesture, DUSK's own fact — chip-pot
    // steps, the rails clamp, '0' centres and refuses when centred
    cur.slot = 1;
    const b = key(&cur, ctx, vals, .dec).?;
    try t.expectEqual(@as(i8, -CHIP_PAN_STEP), b.dusk_bal.bal);
    room.dusk_bal[0] = 95;
    try t.expectEqual(@as(i8, 100), key(&cur, ctx, vals, .inc_coarse).?.dusk_bal.bal);
    try t.expectEqual(@as(i8, 0), key(&cur, ctx, vals, .zero).?.dusk_bal.bal);
    room.dusk_bal[0] = 0;
    try t.expect(key(&cur, ctx, vals, .zero) == null);

    // mute/solo are the strip glances, one bank past DUST's four
    try t.expectEqual(@as(u8, 9), key(&cur, ctx, vals, .mute).?.strip_mute);
    try t.expectEqual(@as(u8, 9), key(&cur, ctx, vals, .solo).?.strip_solo);

    // and the EQ addresses its own slot
    cur.slot = 6; // eq_mid
    const e = key(&cur, ctx, vals, .inc_coarse).?;
    try t.expect(e.dusk_eq.eq.on);
    try t.expectEqual(@as(u8, 0), e.dusk_eq.slot);
    try t.expectEqual(dsp.EQ_STEP_COARSE, e.dusk_eq.eq.mid_db);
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
