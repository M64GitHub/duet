//! THE SEND FX PAGE (M32) — the console's second face. One page, the
//! mixer's own geometry: the same strips scroll on the left carrying
//! four SEND rows, and TWO UNIT TOWERS are PINNED at the right edge.
//! TAB walks which pair is pinned (the console, FX 1/2, FX 2/2, out),
//! so four units fit without a fourth screen and the sends never leave
//! the glass while you dial one.
//!
//! Two layers, the house convention: the TEXT face carries every value
//! and state (amounts, dB, ON/BYP, the resolved echo time) so
//! `--dump-screen --page mixfx` sees the whole page; the PIXEL face is
//! the meters — each strip's own level beside FOUR THIN FEED LANES,
//! one per unit, showing what that strip is actually pouring in (the
//! chip strip's three ADSR minis, one idea over), and each tower's
//! IN/RETURN pair. The meter zone's text cells stay TRANSPARENT
//! (ch == 0) — a space would punch a hole in the pixels (GOTCHAS).
//!
//! The reducer behind the keys is `fxedit.zig`; main.zig applies its
//! values through the same `.mixer` scope every console knob uses.

const std = @import("std");
const movy = @import("movy");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const fx = @import("../audio/fx.zig");
const fxedit = @import("fxedit.zig");
const mixerview = @import("mixerview.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

pub const STRIP_W: usize = 9; // the console's own strip width
pub const TOWER_W: usize = 11; // ... and a unit tower's, wider for its words
pub const GUTTER: usize = 6; // "A DLY " — the send rows name themselves
const TITLE_ROW: usize = 3;
const ZONE_TOP: usize = 5;

fn slotRow0(h: usize) usize {
    return h - (fxedit.SLOT_ROWS + 2); // the slot rows, the rule, the footer
}

/// The page's strip context — the console's, plus which pair is pinned.
pub fn ctxOf(st: *const hud.State) fxedit.Ctx {
    const m = mixerview.ctxOf(st);
    return .{
        .it_channels = m.it_channels,
        .chips = m.chips,
        .has_module = m.has_module,
        .hop = m.hop,
        .group = st.fx_group,
    };
}

pub fn visibleStrips(st: *const hud.State, w: usize) usize {
    const pin_w = fxedit.pinnedCount(ctxOf(st)) * TOWER_W + 1;
    if (w <= GUTTER + pin_w + STRIP_W) return 1;
    return (w - GUTTER - pin_w) / STRIP_W;
}

/// CURSOR-FOLLOW (IX.7's law: the derivation belongs to a road every
/// cursor move takes, not to one key handler) — run once a frame and
/// from the dump path, exactly like the console's.
pub fn clampScroll(st: *hud.State, w: usize) void {
    const ctx = ctxOf(st);
    var buf: [fxedit.MAX_STRIPS]fxedit.Ref = undefined;
    const n_scroll = fxedit.strips(ctx, &buf).len - fxedit.pinnedCount(ctx);
    const vis = @min(visibleStrips(st, w), n_scroll);
    if (st.fx_cur.strip < n_scroll) {
        if (st.fx_cur.strip < st.fx_scroll) st.fx_scroll = st.fx_cur.strip;
        if (st.fx_cur.strip >= st.fx_scroll + vis)
            st.fx_scroll = st.fx_cur.strip + 1 - vis;
    }
    if (st.fx_scroll + vis > n_scroll) st.fx_scroll = n_scroll -| vis;
}

fn stripName(st: *const hud.State, ref: fxedit.Ref, buf: *[12]u8) []const u8 {
    return switch (ref) {
        .chan => |c| std.fmt.bufPrint(buf, "CH{d:0>2}", .{c + 1}) catch "CH",
        .chip => |c| std.fmt.bufPrint(buf, "SID{d}", .{c + 1}) catch "SID",
        .it_sum => "IT SUM",
        .unit => |u| blk: {
            _ = st;
            break :blk fxedit.unitName(u);
        },
    };
}

/// A strip's live level, the console's own meters (M32 reads them, it
/// does not publish a second set: a send is the strip's level times an
/// amount, and both numbers are already here).
fn stripLevel(st: *const hud.State, ref: fxedit.Ref) f32 {
    return switch (ref) {
        .chan => |c| if (c < st.mix_ch_level.len) st.mix_ch_level[c] else 0,
        .chip => |c| st.mix_chip_level[c],
        .it_sum => st.mix_sum_level,
        .unit => 0,
    };
}

/// What the strip is ACTUALLY sending: the console's own amount, with
/// the GRID's over it where a pattern wrote one (M33). The page draws
/// the automated number in the DUET colour — the knob you see stays
/// the knob you hear, and where it moved on its own, it says so.
fn sendsOf(st: *const hud.State, ref: fxedit.Ref) [fx.N_UNITS]u8 {
    const sref = fxedit.sendRefOf(ref) orelse return @splat(0);
    const room = st.mix_room.sendsOf(sref);
    return switch (sref) {
        .chan => |c| fx.autoChan(&st.mix_auto, c, room),
        .chip => |c| fx.autoChip(&st.mix_auto, c, room),
        .it_sum => room, // no column pours into the sum: nothing to write it
    };
}

/// ... and WHICH of the four the grid is driving right now.
fn autoMask(st: *const hud.State, ref: fxedit.Ref) [fx.N_UNITS]bool {
    var out: [fx.N_UNITS]bool = @splat(false);
    if (!st.mix_auto.any) return out;
    const sref = fxedit.sendRefOf(ref) orelse return out;
    const over: [fx.N_UNITS]u8 = switch (sref) {
        .chan => |c| if (c < fx.AUTO_CHANNELS) st.mix_auto.chan[c] else @splat(fx.AUTO_NONE),
        .chip => |c| if (c < fx.AUTO_CHIPS) st.mix_auto.chip[c] else @splat(fx.AUTO_NONE),
        .it_sum => @splat(fx.AUTO_NONE),
    };
    for (over, 0..) |v, i| out[i] = v != fx.AUTO_NONE;
    return out;
}

/// The 3-cell glance bar beside a send's number: the value is the
/// truth, the bar is the shape (one fact per widget — the bar says
/// "roughly this much", the digits say exactly).
fn barCell(v: u8, i: usize) u21 {
    const filled = @as(usize, v) * 3 / 100;
    const rem = @as(usize, v) * 3 % 100;
    if (i < filled) return '█';
    if (i == filled and rem >= 50) return '▌';
    return '·';
}

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    const h = c.h;
    hud.drawHeader(c, st);

    const ctx = ctxOf(st);
    var sbuf: [fxedit.MAX_STRIPS]fxedit.Ref = undefined;
    const list = fxedit.strips(ctx, &sbuf);
    const pin = fxedit.pinnedCount(ctx);
    const n_scroll = list.len - pin;
    const vis = @min(visibleStrips(st, c.w), n_scroll);
    const first = @min(st.fx_scroll, n_scroll -| vis);
    const pin_x = c.w - pin * TOWER_W;
    const r0 = slotRow0(h);

    // the send-row gutter: the letter, then the unit it feeds
    for (0..fx.N_UNITS) |i| {
        const slot: fxedit.Slot = @enumFromInt(i);
        c.putStr(0, r0 + i, fxedit.slotLabel(slot), theme.FX_INK[i], theme.bg);
    }

    if (first > 0) c.put(GUTTER - 1, TITLE_ROW, '<', theme.accent, theme.bg);
    if (first + vis < n_scroll)
        c.put(pin_x - 1, TITLE_ROW, '>', theme.accent, theme.bg);

    var i: usize = 0;
    while (i < vis) : (i += 1) {
        drawStrip(c, st, list[first + i], first + i, GUTTER + i * STRIP_W);
    }
    var p: usize = 0;
    while (p < pin) : (p += 1) {
        drawTower(c, st, list[n_scroll + p], n_scroll + p, pin_x + p * TOWER_W);
    }
    var y: usize = TITLE_ROW;
    while (y < h - 2) : (y += 1) c.put(pin_x - 1, y, '│', theme.sep, theme.bg);

    footer(c, st, list);
}

fn drawStrip(
    c: *TextCanvas,
    st: *const hud.State,
    ref: fxedit.Ref,
    list_idx: usize,
    x: usize,
) void {
    const selected = st.fx_cur.strip == list_idx;
    var nbuf: [12]u8 = undefined;
    const name = stripName(st, ref, &nbuf);
    const nx = x + (STRIP_W -| name.len) / 2;
    c.putStr(
        nx,
        TITLE_ROW,
        name,
        if (selected) theme.accent_hot else theme.text,
        theme.bg,
    );
    c.putRepeat(x, TITLE_ROW + 1, STRIP_W - 1, '─', theme.sep, theme.bg);

    const r0 = slotRow0(c.h);
    const sends = sendsOf(st, ref);
    const driven = autoMask(st, ref);
    for (sends, 0..) |v, si| {
        const on_cursor = selected and st.fx_cur.slot == si;
        const fg = if (on_cursor)
            theme.cursor_fg
        else if (driven[si])
            theme.fx_duet // the GRID is writing this one (M33)
        else if (v > 0) theme.FX_INK[si] else theme.text_dim;
        const bg = if (on_cursor) theme.cursor_bg else theme.bg;
        var cell: [STRIP_W]u8 = @splat(' ');
        var vb: [4]u8 = undefined;
        const txt = std.fmt.bufPrint(&vb, "{d}", .{v}) catch "?";
        @memcpy(cell[4 - txt.len .. 4], txt);
        c.putStr(x, r0 + si, &cell, fg, bg);
        // the glance bar, one cell at a time (putStr is byte-wise, so
        // anything multi-byte has to be a `put` — GOTCHAS § movy)
        for (0..3) |bi| {
            c.put(x + 5 + bi, r0 + si, barCell(v, bi), fg, bg);
        }
    }
}

fn drawTower(
    c: *TextCanvas,
    st: *const hud.State,
    ref: fxedit.Ref,
    list_idx: usize,
    x: usize,
) void {
    const u = ref.unit;
    const ui = @intFromEnum(u);
    const selected = st.fx_cur.strip == list_idx;
    const name = fxedit.unitName(u);
    const on = st.mix_room.fx.isOn(u);
    c.putStr(
        x + 1,
        TITLE_ROW,
        name,
        if (selected) theme.accent_hot else theme.FX_INK[ui],
        theme.bg,
    );
    // the send LETTER over its own tower, so the row on the left and
    // the tower on the right are visibly the same thing
    c.put(x + TOWER_W - 2, TITLE_ROW, @as(u21, 'A') + @as(u21, @intCast(ui)), theme.FX_INK[ui], theme.bg);
    c.putRepeat(x, TITLE_ROW + 1, TOWER_W - 1, '─', theme.sep, theme.bg);

    const r0 = slotRow0(c.h);
    const slots = fxedit.slotsOf(ref);
    for (slots, 0..) |slot, row| {
        var vb: [8]u8 = undefined;
        const txt = fxedit.valueText(&st.mix_room.fx, slot, &vb);
        const label = fxedit.slotLabel(slot);
        const on_cursor = selected and st.fx_cur.slot == row;
        var cell: [TOWER_W]u8 = @splat(' ');
        @memcpy(cell[0..label.len], label);
        // usize, SPELLED OUT: `@min` against a comptime bound narrows
        // its result (5 fits a u3), and `6 + n` then overflows that u3
        // at n = 2 — the mixer's own trap, sixth sighting (GOTCHAS)
        const n: usize = @min(txt.len, cell.len - 6);
        @memcpy(cell[6 .. 6 + n], txt[0..n]);
        if (on_cursor) {
            c.putStr(x, r0 + row, &cell, theme.cursor_fg, theme.cursor_bg);
        } else {
            c.putStr(x, r0 + row, cell[0..6], theme.text_dim, theme.bg);
            c.putStr(
                x + 6,
                r0 + row,
                cell[6..],
                if (on) theme.text else theme.text_dim,
                theme.bg,
            );
        }
    }
}

fn footer(c: *TextCanvas, st: *const hud.State, list: []const fxedit.Ref) void {
    c.putRepeat(0, c.h - 2, c.w, '─', theme.sep, theme.bg);
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    var hbuf: [160]u8 = undefined;
    const hint: []const u8 = blk: {
        if (st.fx_cur.strip >= list.len) break :blk "";
        const ref = list[st.fx_cur.strip];
        const sl = fxedit.slotsOf(ref);
        const slot = sl[@min(st.fx_cur.slot, sl.len - 1)];
        break :blk hintFor(st, slot, &hbuf);
    };
    c.putStr(1, c.h - 1, hint, theme.text, theme.header_bg);
    const tw = hud.drawTimeChip(c, st);
    // the tag says where TAB goes NEXT — the page teaches its own cycle
    const tag: []const u8 = if (st.fx_group == 0)
        "FX 1/2  TAB: chorus+drive"
    else
        "FX 2/2  TAB: back to the mixer";
    _ = hud.drawFooterTag(c, tag, 1 + hint.len, tw);
}

/// Every slot's own sentence: what it does, which key moves it. A
/// number that means a TIME says what it is in milliseconds here,
/// because rows only mean something against the song's tempo (s64).
fn hintFor(st: *const hud.State, slot: fxedit.Slot, buf: []u8) []const u8 {
    return switch (slot) {
        .send_dly => "this strip into the DELAY  +/- 1  a all strips  m/s mute/solo",
        .send_rev => "this strip into the REVERB  +/- 1  a all strips  m/s mute/solo",
        .send_cho => "this strip into the CHORUS  +/- 1  a all strips  m/s mute/solo",
        .send_drv => "this strip into the DRIVE  +/- 1  a all strips  m/s mute/solo",
        .d_state => "the ECHO  ENTER/b/m bypass  s hears the returns alone",
        .d_time => std.fmt.bufPrint(
            buf,
            "echo time - {d} ms at this tempo  +/- walks the rows",
            .{st.fx_time_ms},
        ) catch "echo time  +/- walks the rows",
        .d_sync => "ROWS follows the song's speed/tempo - MS is free-running",
        .d_fdbk => "how much of each repeat feeds the next  (95 max)",
        .d_tone => "the repeats' colour: minus darker, plus thinner",
        .d_mode => "MONO centred - WIDE two taps apart - PING bounces L/R",
        .d_width => "how far apart the taps sit: 0 centred, 100 hard L/R",
        .d_torev => "pour the echo into the REVERB too  -  0 keeps them apart",
        .d_duck => "the echo bows under the dry mix while it is loud  0 = never",
        .d_ret => "how loud the echo comes back  +/- 0.5 dB  0 = unity",
        .r_state => "the ROOM  ENTER/b/m bypass  s hears the returns alone",
        .r_space => "ROOM small and quick - PLATE the classic - HALL long, wide",
        .r_decay => "how long the tail rings, 0.25 s to 12 s",
        .r_damp => "how fast the highs leave the tail: more = darker room",
        .r_pre => "silence before the tail starts - keeps the attack clear",
        .r_width => "how wide the tail sits: 0 mono, 100 full stereo",
        .r_locut => "take the bottom off the tail so the bass stays clean",
        .r_duck => "the tail bows under the dry mix while it is loud  0 = never",
        .r_ret => "how loud the room comes back  +/- 0.5 dB  0 = unity",
        .c_state => "the CHORUS  ENTER/b/m bypass  s hears the returns alone",
        .c_rate => "how fast the voices sweep, 0.05 to 8 Hz",
        .c_depth => "how far they sweep - deep and slow is the wide one",
        .c_voices => "2, 3 or 4 sweeping copies - more is thicker and softer",
        .c_spread => "how far apart the voices sit in the stereo picture",
        .c_fdbk => "past about 40 it stops being a chorus and flanges",
        .c_tone => "the colour of what feeds back: minus darker, plus thinner",
        .c_duck => "the chorus bows under the dry mix while it is loud",
        .c_ret => "how loud the chorus comes back  +/- 0.5 dB  0 = unity",
        .v_state => "DISTORTION on a bus  ENTER/b/m bypass  s hears it alone",
        .v_shape => "SOFT saturates  HARD clips  FOLD turns back  CRUSH is the C64",
        .v_drive => "how hard it is pushed into the shape",
        .v_tone => "tame the fizz (minus) or thin the mud (plus), after the shape",
        .v_bits => "bits left: 8 is a sampler, 4 a toy - dialing picks CRUSH",
        .v_rate => "hold every Nth sample - 1/8 is an old digi player, picks CRUSH",
        .v_duck => "the dirt bows under the dry mix while it is loud",
        .v_ret => "how loud the dirt comes back  +/- 0.5 dB  0 = unity",
    };
}

// -------------------------------------------------------------- pixels

fn bar(
    f: *movy.Frame,
    x: i32,
    w: i32,
    top_px: i32,
    bot_px: i32,
    level: f32,
    lo: theme.V3,
    hi: theme.V3,
) void {
    const zone: f32 = @floatFromInt(bot_px - top_px);
    var gy: i32 = top_px;
    while (gy < bot_px) : (gy += 1) {
        const gfrac = @as(f32, @floatFromInt(bot_px - gy)) / zone;
        const gcol = theme.mixV3(lo, hi, gfrac).scale(theme.mix_ghost);
        var gx: i32 = x;
        while (gx < x + w) : (gx += 1) f.px(gx, gy, gcol);
    }
    const lv = std.math.pow(f32, std.math.clamp(level, 0, 1), theme.mix_gamma);
    const n: i32 = @intFromFloat(lv * zone);
    if (n <= 0) return;
    var yy: i32 = bot_px - n;
    while (yy < bot_px) : (yy += 1) {
        const frac = @as(f32, @floatFromInt(bot_px - yy)) / zone;
        const col = theme.mixV3(lo, hi, frac);
        var xx: i32 = x;
        while (xx < x + w) : (xx += 1) f.px(xx, yy, col);
    }
    const tip = theme.mixV3(lo, hi, lv).scale(theme.mix_glow_top);
    var xx: i32 = x;
    while (xx < x + w) : (xx += 1) f.gpx(xx, bot_px - n, tip);
}

pub fn drawPixels(f: *movy.Frame, st: *const hud.State) void {
    if (st.page() != .mixer_fx) return;
    const w: usize = @intCast(f.w);
    const rows: usize = @intCast(@divTrunc(f.h, 2));
    if (rows < 20) return;

    const ctx = ctxOf(st);
    var sbuf: [fxedit.MAX_STRIPS]fxedit.Ref = undefined;
    const list = fxedit.strips(ctx, &sbuf);
    const pin = fxedit.pinnedCount(ctx);
    const n_scroll = list.len - pin;
    const vis = @min(visibleStrips(st, w), n_scroll);
    const first = @min(st.fx_scroll, n_scroll -| vis);
    const pin_x = w - pin * TOWER_W;

    const top_px: i32 = @intCast(ZONE_TOP * 2);
    const bot_px: i32 = @intCast((slotRow0(rows) - 1) * 2);

    var i: usize = 0;
    while (i < vis) : (i += 1) {
        const ref = list[first + i];
        const x: i32 = @intCast(GUTTER + i * STRIP_W);
        const sid = ref == .chip;
        const lvl = stripLevel(st, ref);
        bar(
            f,
            x + 1,
            3,
            top_px,
            bot_px,
            lvl,
            if (sid) theme.STRIP_SID_LO else theme.STRIP_PCM_LO,
            if (sid) theme.STRIP_SID_HI else theme.STRIP_PCM_HI,
        );
        // FOUR FEED LANES: what this strip is actually pouring into
        // each unit — its own level times its own amount, which is
        // exactly the signal the tap adds to the bus
        const sends = sendsOf(st, ref);
        for (sends, 0..) |amt, u| {
            if (amt == 0) continue;
            const feed = lvl * @as(f32, @floatFromInt(amt)) / 100.0;
            bar(
                f,
                x + 5 + @as(i32, @intCast(u)),
                theme.fx_feed_w,
                top_px,
                bot_px,
                feed,
                theme.FX_LO[u],
                theme.FX_HI[u],
            );
        }
    }
    var p: usize = 0;
    while (p < pin) : (p += 1) {
        const u = @intFromEnum(list[n_scroll + p].unit);
        const x: i32 = @intCast(pin_x + p * TOWER_W);
        // IN (thin, what the sends deliver) beside RETURN (wide, what
        // comes back) — a unit that is fed but silent is a bypass you
        // can SEE
        bar(f, x + 1, 2, top_px, bot_px, st.fx_in_level[u], theme.FX_LO[u], theme.FX_HI[u]);
        bar(f, x + 5, 4, top_px, bot_px, st.fx_ret_level[u], theme.FX_LO[u], theme.FX_HI[u]);
    }
}
