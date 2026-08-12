//! THE SEND FX PAGE (M32) — the console's second face, as a pure
//! movy-free reducer in the mixedit/patedit mold: the cursor lives with
//! the caller, effects come back as VALUES, and the unit tests run from
//! the player test root with no terminal anywhere near them.
//!
//! THE SHAPE:
//!
//! - THE SAME STRIPS, FOUR ROWS. `CH01..CHnn`, the live chips and the
//!   IT-SUM scroll on the left exactly as they do on the mixer, and each
//!   one carries four SEND amounts — A DELAY · B REVERB · C CHORUS ·
//!   D DRIVE, 0..100. MASTER and DYN are absent: you cannot send the mix
//!   into itself.
//! - TWO UNIT TOWERS ARE PINNED at the right edge, and TAB walks which
//!   PAIR is pinned: the console, then FX 1/2 (DELAY · REVERB), then
//!   FX 2/2 (CHORUS · DRIVE), then back to the console. That is the
//!   instrument page's own TAB cycle — it walks its sections and then
//!   leaves — and it is why four units need no fourth screen.
//! - THE SENDS STAY VISIBLE ON BOTH PAGES. Whichever pair is pinned, all
//!   four send rows are on screen, so dialing a unit never hides what is
//!   feeding it.
//! - EVERY KNOB IS THE ROOM'S. Sends and unit knobs alike ride the
//!   `.zon` under scope `.mixer` (the console's own), speak their own
//!   dialect, and are BORN at the values `fx.zig` calls virgin.
//! - NUDGING A BYPASSED UNIT ARMS IT (envedit's arm-by-shaping rule, the
//!   fader's and the EQ's): dialing a knob IS the intent to hear it.

const std = @import("std");
const dsp = @import("../audio/dsp.zig");
const fx = @import("../audio/fx.zig");
const ordedit = @import("ordedit.zig"); // PAN_MUTE_BIT — the song's own mute
const screens = @import("screens.zig");

pub const MAX_STRIPS = 52 + 4 + 1 + 2; // channels + chips + IT-SUM + 2 towers

/// The two towers each page pins, in page order.
pub const GROUPS = [2][2]fx.Unit{
    .{ .delay, .reverb },
    .{ .chorus, .drive },
};
pub const N_GROUPS = GROUPS.len;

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
    it_sum,
    /// a pinned unit tower (the page's own two)
    unit: fx.Unit,
};

/// The slots a cursor can stand on. The four send rows are shared by
/// every strip; each unit tower has its own list.
pub const Slot = enum {
    send_dly,
    send_rev,
    send_cho,
    send_drv,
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
    d_ret,
    // REVERB
    r_state,
    r_space,
    r_decay,
    r_damp,
    r_pre,
    r_width,
    r_locut,
    r_duck,
    r_ret,
    // CHORUS
    c_state,
    c_rate,
    c_depth,
    c_voices,
    c_spread,
    c_fdbk,
    c_tone,
    c_duck,
    c_ret,
    // DRIVE
    v_state,
    v_shape,
    v_drive,
    v_tone,
    v_bits,
    v_rate,
    v_duck,
    v_ret,
};

const SEND_SLOTS = [_]Slot{ .send_dly, .send_rev, .send_cho, .send_drv };
const DELAY_SLOTS = [_]Slot{
    .d_state, .d_time,  .d_sync,  .d_fdbk, .d_tone,
    .d_mode,  .d_width, .d_torev, .d_duck, .d_ret,
};
const REVERB_SLOTS = [_]Slot{
    .r_state, .r_space, .r_decay, .r_damp, .r_pre,
    .r_width, .r_locut, .r_duck,  .r_ret,
};
const CHORUS_SLOTS = [_]Slot{
    .c_state, .c_rate,   .c_depth, .c_voices, .c_spread,
    .c_fdbk,  .c_tone,   .c_duck,  .c_ret,
};
const DRIVE_SLOTS = [_]Slot{
    .v_state, .v_shape, .v_drive, .v_tone,
    .v_bits,  .v_rate,  .v_duck,  .v_ret,
};

/// The tallest tower — the page's slot band, and the mixer's own 8 plus
/// the two rows the delay's stereo needs.
pub const SLOT_ROWS: usize = DELAY_SLOTS.len;

pub fn slotsOf(ref: Ref) []const Slot {
    return switch (ref) {
        .chan, .chip, .it_sum => &SEND_SLOTS,
        .unit => |u| switch (u) {
            .delay => &DELAY_SLOTS,
            .reverb => &REVERB_SLOTS,
            .chorus => &CHORUS_SLOTS,
            .drive => &DRIVE_SLOTS,
        },
    };
}

/// Which unit a tower slot belongs to (the view dims by section, and
/// ENTER anywhere in a tower is THAT unit's bypass).
pub fn unitOf(slot: Slot) ?fx.Unit {
    return switch (slot) {
        .send_dly, .send_rev, .send_cho, .send_drv => null,
        .d_state, .d_time, .d_sync, .d_fdbk, .d_tone, .d_mode, .d_width, .d_torev, .d_duck, .d_ret => .delay,
        .r_state, .r_space, .r_decay, .r_damp, .r_pre, .r_width, .r_locut, .r_duck, .r_ret => .reverb,
        .c_state, .c_rate, .c_depth, .c_voices, .c_spread, .c_fdbk, .c_tone, .c_duck, .c_ret => .chorus,
        .v_state, .v_shape, .v_drive, .v_tone, .v_bits, .v_rate, .v_duck, .v_ret => .drive,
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
    has_module: bool = false,
    hop: u8 = 1,
    /// which pair of towers is pinned (0 or 1)
    group: u8 = 0,
};

/// The strip list: the send-capable strips, then this page's two
/// towers. List order IS walk order; the VIEW pins the tail.
pub fn strips(ctx: Ctx, buf: *[MAX_STRIPS]Ref) []Ref {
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
    for (GROUPS[@min(ctx.group, N_GROUPS - 1)]) |u| {
        buf[n] = .{ .unit = u };
        n += 1;
    }
    return buf[0..n];
}

pub fn pinnedCount(_: Ctx) usize {
    return 2; // the two towers, always
}

/// THE ZONES (IX.4's gesture, this page's own FOUR runs): the CH
/// strips, the chips, the IT-SUM, then the towers. An empty run is not
/// a zone.
///
/// The console's third zone is its OUTPUT SECTION, and the obvious
/// translation — "the sum and the towers" — is wrong here: the IT-SUM
/// is a SENDING STRIP like every channel and chip (one knob for the
/// whole PCM side), while the towers are the units those sends feed.
/// Lumping them made ALT+RIGHT land on the sum while the receipt said
/// THE UNITS, which is m64's *"it does not jump over into the FX
/// sections"* exactly: the jump worked, the destination was one strip
/// short (s65).
pub fn zoneStarts(ctx: Ctx, out: *[screens.MAX_ZONES]usize) []const usize {
    const runs = [_]usize{
        if (ctx.has_module) @min(ctx.it_channels, 52) else 0,
        blk: {
            var c: usize = 0;
            for (ctx.chips) |on| {
                if (on) c += 1;
            }
            break :blk c;
        },
        if (ctx.has_module) 1 else 0, // the IT-SUM, its own stop
        pinnedCount(ctx), // the two unit towers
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

/// TAB's walk: the console, FX 1/2, FX 2/2, and back out. `null` means
/// "leave this page" — main.zig lands on the mixer.
pub fn tabNext(group: u8) ?u8 {
    return if (group + 1 < N_GROUPS) group + 1 else null;
}

/// Where a strip's sends live in the room.
pub fn sendRefOf(ref: Ref) ?dsp.SendRef {
    return switch (ref) {
        .chan => |c| .{ .chan = c },
        .chip => |c| .{ .chip = c },
        .it_sum => .it_sum,
        .unit => null,
    };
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
    mute, // 'm' — the strip's own mute (a tower's is its bypass)
    solo, // 's' — the strip's solo, or a tower's RETURN audition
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
    /// SOLO THE RETURNS — a glance, never saved
    ret_solo,
    /// The console's own facts, reached from this page too (M32's
    /// second sitting): a channel's mute is the SONG's bit, a chip's or
    /// the sum's is a glance — the same values `mixedit` returns, so
    /// main.zig answers them by the same road.
    chan_field: struct { chan: u8, val: u8 },
    chan_solo: u8,
    strip_mute: u8, // 0 = IT-SUM, 1..4 = chip + 1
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
        // under the cursor — and on a UNIT TOWER, where there is no
        // strip, they mean the two things a unit can be silenced by:
        // its own bypass, and an audition of the returns alone.
        .mute => switch (ref) {
            .chan => |c| {
                const pans = vals.chan_pan orelse return null;
                return .{ .chan_field = .{
                    .chan = c,
                    .val = @intFromBool(pans[c] & ordedit.PAN_MUTE_BIT == 0),
                } };
            },
            .chip => |c| return .{ .strip_mute = c + 1 },
            .it_sum => return .{ .strip_mute = 0 },
            .unit => return key(cur, ctx, vals, .bypass), // mute = bypass
        },
        .solo => switch (ref) {
            .chan => |c| return .{ .chan_solo = c },
            .chip => |c| return .{ .strip_solo = c + 1 },
            .it_sum => return .{ .strip_solo = 0 },
            .unit => return .ret_solo,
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
            // anywhere in a tower, ENTER/'b' is THAT unit's bypass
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
            return nudgeKnob(slot, kn, up, coarse);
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
        .d_time, .d_sync, .d_fdbk, .d_tone, .d_mode, .d_width, .d_torev, .d_duck, .d_ret => {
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
                .d_ret => d.ret_db = nudgedRet(d.ret_db, up, coarse),
                else => unreachable,
            }
            return .{ .delay = d };
        },
        .r_state => {
            var r = kn.reverb;
            r.on = !r.on;
            return .{ .reverb = r };
        },
        .r_space, .r_decay, .r_damp, .r_pre, .r_width, .r_locut, .r_duck, .r_ret => {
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
                .r_ret => r.ret_db = nudgedRet(r.ret_db, up, coarse),
                else => unreachable,
            }
            return .{ .reverb = r };
        },
        .c_state => {
            var c = kn.chorus;
            c.on = !c.on;
            return .{ .chorus = c };
        },
        .c_rate, .c_depth, .c_voices, .c_spread, .c_fdbk, .c_tone, .c_duck, .c_ret => {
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
                .c_ret => c.ret_db = nudgedRet(c.ret_db, up, coarse),
                else => unreachable,
            }
            return .{ .chorus = c };
        },
        .v_state => {
            var v = kn.drive;
            v.on = !v.on;
            return .{ .drive = v };
        },
        .v_shape, .v_drive, .v_tone, .v_bits, .v_rate, .v_duck, .v_ret => {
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
                .v_ret => v.ret_db = nudgedRet(v.ret_db, up, coarse),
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
                .d_ret => d.ret_db = def.ret_db,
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
                .r_ret => r.ret_db = def.ret_db,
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
                .c_ret => c.ret_db = def.ret_db,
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
                .v_ret => v.ret_db = def.ret_db,
                else => unreachable,
            }
            return .{ .drive = v };
        },
    }
}

// ------------------------------------------------------------- the faces

/// A tower row's own label — the tower is SELF-LABELED (the DYN tower's
/// rule: the left gutter names the COMMON strip shape, and these rows
/// are not it).
pub fn slotLabel(slot: Slot) []const u8 {
    return switch (slot) {
        .send_dly => "A DLY",
        .send_rev => "B REV",
        .send_cho => "C CHO",
        .send_drv => "D DRV",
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
        .v_shape => "TYPE",
        .v_drive => "AMT",
        .v_tone => "TONE",
        .v_bits => "BITS",
        .v_rate => "RATE",
        .d_duck, .r_duck, .c_duck, .v_duck => "DUCK",
        .d_ret, .r_ret, .c_ret, .v_ret => "RET",
    };
}

/// The unit tower's own name, for the page's headings.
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

/// A tower row's VALUE, in its knob's own dialect. Five characters at
/// most — the tower's value field.
pub fn valueText(kn: *const fx.Knobs, slot: Slot, out: *[8]u8) []const u8 {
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
        .d_ret => retText(kn.delay.ret_db, out),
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
        .r_ret => retText(kn.reverb.ret_db, out),
        .c_state => if (kn.chorus.on) "ON" else "BYP",
        .c_rate => pct(out, kn.chorus.rate),
        .c_depth => pct(out, kn.chorus.depth),
        .c_voices => pct(out, kn.chorus.voices),
        .c_spread => pct(out, kn.chorus.spread),
        .c_fdbk => signed(out, kn.chorus.fdbk),
        .c_tone => signed(out, kn.chorus.tone),
        .c_duck => pct(out, kn.chorus.duck),
        .c_ret => retText(kn.chorus.ret_db, out),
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
        .v_ret => retText(kn.drive.ret_db, out),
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

test "strips: the send-capable ones, then this page's two towers" {
    var buf: [MAX_STRIPS]Ref = undefined;
    var ctx = testCtx();
    const list = strips(ctx, &buf);
    try t.expectEqual(@as(usize, 8), list.len); // 3 CH + 2 chips + sum + 2
    try t.expect(list[5] == .it_sum);
    try t.expectEqual(fx.Unit.delay, list[6].unit);
    try t.expectEqual(fx.Unit.reverb, list[7].unit);
    // ... and the second page pins the OTHER two, same strips
    ctx.group = 1;
    const l2 = strips(ctx, &buf);
    try t.expectEqual(@as(usize, 8), l2.len);
    try t.expectEqual(fx.Unit.chorus, l2[6].unit);
    try t.expectEqual(fx.Unit.drive, l2[7].unit);
    // MASTER and DYN are absent: you cannot send the mix into itself
    for (l2) |r| try t.expect(r != .unit or r.unit != .delay);
}

test "the zones: the IT-SUM is a SENDING strip, the towers are their own" {
    var zbuf: [screens.MAX_ZONES]usize = undefined;
    const ctx = testCtx(); // 3 CH + 2 chips + sum + 2 towers
    const starts = zoneStarts(ctx, &zbuf);
    // four stops, and the third is the SUM ALONE — lumping it with the
    // towers made ALT+RIGHT land one strip short of the units while the
    // receipt said it had arrived (m64's report, s65)
    try t.expectEqualSlices(usize, &.{ 0, 3, 5, 6 }, starts);
    var buf: [MAX_STRIPS]Ref = undefined;
    const list = strips(ctx, &buf);
    try t.expect(list[starts[2]] == .it_sum);
    try t.expect(list[starts[3]] == .unit);
    // an empty run is not a zone: an SWM-only session has chips and
    // towers and nothing else
    const swm_only = Ctx{ .chips = .{ true, false, false, false } };
    const s2 = zoneStarts(swm_only, &zbuf);
    try t.expectEqualSlices(usize, &.{ 0, 1 }, s2);
}

test "TAB walks console -> 1/2 -> 2/2 -> out" {
    try t.expectEqual(@as(?u8, 1), tabNext(0));
    try t.expectEqual(@as(?u8, null), tabNext(1));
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

test "the sends address every strip kind, and the towers have none" {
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

    cur.strip = 6; // the DELAY tower — its slots are knobs, not sends
    cur.slot = 0;
    try t.expect(key(&cur, ctx, vals, .all) == null);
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
    const ctx = testCtx();
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };
    cur.strip = 6; // the DELAY tower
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
    var ctx = testCtx();
    ctx.group = 1;
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };
    cur.strip = 7; // the DRIVE tower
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
    var ctx = testCtx();
    ctx.group = 1;
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };
    cur.strip = 7; // the DRIVE tower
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
    cur.slot = 1; // TYPE
    try t.expectEqual(fx.Shape.soft, key(&cur, ctx, vals, .inc).?.drive.shape);
    // the OTHER knobs never touch the shape
    room.fx.drive.shape = .fold;
    cur.slot = 2; // AMT
    try t.expectEqual(fx.Shape.fold, key(&cur, ctx, vals, .inc).?.drive.shape);
    // and the face follows: `-` until the shape reads them, then a value
    var vb: [8]u8 = undefined;
    var kn = fx.Knobs{};
    try t.expectEqualStrings("-", valueText(&kn, .v_bits, &vb));
    kn.drive.shape = .crush;
    try t.expectEqualStrings("8", valueText(&kn, .v_bits, &vb));
}

test "m and s reach the console's own facts, and a tower answers its way" {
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

    // a TOWER has no strip: 'm' is the unit's BYPASS and 's' is the
    // audition of the returns
    cur.strip = 6; // the DELAY tower
    try t.expect(key(&cur, ctx, vals, .mute).?.delay.on);
    try t.expect(key(&cur, ctx, vals, .solo).? == .ret_solo);
}

test "the chorus and the reverb speak their own dialects" {
    var cur = Cursor{};
    var ctx = testCtx();
    ctx.group = 1;
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };
    cur.strip = 6; // CHORUS
    cur.slot = 3; // VOICES: 2..4, no wrap
    room.fx.chorus.voices = 4;
    try t.expectEqual(@as(u8, 4), key(&cur, ctx, vals, .inc).?.chorus.voices);
    room.fx.chorus.voices = 2;
    try t.expectEqual(@as(u8, 2), key(&cur, ctx, vals, .dec).?.chorus.voices);
    cur.slot = 5; // FDBK is SIGNED — negative is the hollow one
    try t.expectEqual(@as(i8, -1), key(&cur, ctx, vals, .dec).?.chorus.fdbk);

    ctx.group = 0;
    cur.strip = 7; // REVERB
    cur.slot = 1; // SPACE rings ROOM/PLATE/HALL
    try t.expectEqual(fx.Space.hall, key(&cur, ctx, vals, .inc).?.reverb.space);
    cur.slot = 8; // RET, in the fader's own dB steps
    try t.expectEqual(@as(f32, -0.5), key(&cur, ctx, vals, .dec).?.reverb.ret_db);
    try t.expectEqual(@as(f32, 3.0), key(&cur, ctx, vals, .inc_coarse).?.reverb.ret_db);
}

test "the cursor crosses the seam and clamps its depth" {
    var cur = Cursor{};
    const ctx = testCtx();
    var room: dsp.Room = .{};
    const vals = Vals{ .room = &room };
    // down the send rows, then right into the towers: 4 slots become 10
    var i: usize = 0;
    while (i < 8) : (i += 1) _ = key(&cur, ctx, vals, .down);
    try t.expectEqual(@as(usize, 3), cur.slot); // clamped at D DRV
    while (i < 20) : (i += 1) _ = key(&cur, ctx, vals, .right);
    try t.expectEqual(@as(usize, 7), cur.strip); // the REVERB tower
    try t.expectEqual(@as(usize, 3), cur.slot);
    // ... and back left, the tower's depth clamps to the four sends
    cur.slot = 8;
    _ = key(&cur, ctx, vals, .left);
    _ = key(&cur, ctx, vals, .left);
    try t.expectEqual(@as(usize, 3), cur.slot);
}

test "the faces read as the page prints them" {
    var buf: [8]u8 = undefined;
    var kn = fx.Knobs{};
    try t.expectEqualStrings("BYP", valueText(&kn, .d_state, &buf));
    try t.expectEqualStrings("3R", valueText(&kn, .d_time, &buf));
    kn.delay.rows2 = 3;
    try t.expectEqualStrings("1.5R", valueText(&kn, .d_time, &buf));
    kn.delay.rows2 = 8;
    try t.expectEqualStrings("4R", valueText(&kn, .d_time, &buf));
    kn.delay.sync = false;
    try t.expectEqualStrings("375ms", valueText(&kn, .d_time, &buf));
    try t.expectEqualStrings("PING", valueText(&kn, .d_mode, &buf));
    try t.expectEqualStrings("+0.0", valueText(&kn, .d_ret, &buf));
    // BITS and RATE are ABSENT unless the shape reads them
    try t.expectEqualStrings("-", valueText(&kn, .v_bits, &buf));
    kn.drive.shape = .crush;
    try t.expectEqualStrings("8", valueText(&kn, .v_bits, &buf));
    try t.expectEqualStrings("1/1", valueText(&kn, .v_rate, &buf));
}
