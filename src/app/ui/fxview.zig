//! THE CONSOLE'S TWO FX FACES (M32, reshaped in XI.2) — TAB walks the
//! mixer, then these, then back out.
//!
//! THE SENDS (`--page mixfx`) is the mixer's own geometry with the send
//! rows in the gutter: the same strips scroll on the left, each
//! carrying four amounts, and NOTHING is pinned — the units moved to
//! the face next door, so every column the terminal has goes to the
//! strips. Four MINI METERS at the right edge say what the four units
//! are doing with what they are being poured (a summary, no knobs).
//!
//! FX AND RETURN SETTINGS (`--page mixfx2`) is one BLOCK per unit, four
//! side by side, each block two columns: the unit's RETURN STRIP on the
//! left — its own bar, then the console's rows (level, mute, solo, EQ)
//! — and the unit's KNOBS on the right. m64's shape, XI.2: *"the level
//! bar and below it the EQ settings, so it looks similar like a mixer
//! strip, directly next to it (right) the FX parameters"*.
//!
//! Two layers, the house convention: the TEXT face carries every value
//! and state (amounts, dB, ON/BYP, the resolved echo time) so
//! `--dump-screen` sees the whole page; the PIXEL face is the meters.
//! The meter zone's text cells stay TRANSPARENT (ch == 0) — a space
//! would punch a hole in the pixels (GOTCHAS).
//!
//! The reducer behind the keys is `fxedit.zig`; main.zig applies its
//! values through the same `.mixer` scope every console knob uses.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const movy = @import("movy");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const fx = duet.audio.fx;
const fxedit = @import("fxedit.zig");
const mixerview = @import("mixerview.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

pub const STRIP_W: usize = 9; // the console's own strip width
pub const GUTTER: usize = 6; // "A DLY " — the send rows name themselves
/// The sends face's right edge: one mini meter per unit, and the letter
/// over it. No knobs — the settings face owns those.
pub const MINI_W: usize = 2;
pub const MINI_PIN: usize = fx.N_UNITS * MINI_W + 2;
const TITLE_ROW: usize = 3;
const ZONE_TOP: usize = 5;
/// The return strip's bar, in cells (the console's own is 3 — this one
/// is the block's anchor, so it gets one more).
const RET_BAR_W: i32 = 4;

pub fn faceOf(st: *const hud.State) fxedit.Face {
    return fxedit.faceOf(st.fx_face);
}

fn slotRow0(h: usize, face: fxedit.Face) usize {
    return h - (fxedit.slotRows(face) + 2); // the rows, the rule, the footer
}

/// The page's strip context — the console's, plus which face this is.
pub fn ctxOf(st: *const hud.State) fxedit.Ctx {
    const m = mixerview.ctxOf(st);
    return .{
        .it_channels = m.it_channels,
        .chips = m.chips,
        .syn = m.syn, // XIII.b+: DUST's armed slots send too
        .dusk = m.dusk, // XIV.b+: ... and DUSK's
        .has_module = m.has_module,
        .hop = m.hop,
        .face = faceOf(st),
    };
}

/// The cursor this face walks with (XI.2: each face keeps its own).
pub fn cursorOf(st: *hud.State) *fxedit.Cursor {
    return if (faceOf(st) == .sends) &st.fx_cur else &st.fxset_cur;
}

pub fn cursorOfConst(st: *const hud.State) fxedit.Cursor {
    return if (faceOf(st) == .sends) st.fx_cur else st.fxset_cur;
}

pub fn visibleStrips(st: *const hud.State, w: usize) usize {
    if (faceOf(st) == .settings) return fxedit.visibleBlocks(w) * 2;
    if (w <= GUTTER + MINI_PIN + STRIP_W) return 1;
    return (w - GUTTER - MINI_PIN) / STRIP_W;
}

/// CURSOR-FOLLOW (IX.7's law: the derivation belongs to a road every
/// cursor move takes, not to one key handler) — run once a frame and
/// from the dump path, exactly like the console's. On the settings
/// face the step is a BLOCK: half a unit on the glass is a lie about
/// what is there.
pub fn clampScroll(st: *hud.State, w: usize) void {
    const ctx = ctxOf(st);
    var buf: [fxedit.MAX_STRIPS]fxedit.Ref = undefined;
    const n = fxedit.strips(ctx, &buf).len;
    if (n == 0) return;
    if (ctx.face == .settings) {
        const blocks = n / 2;
        const vis = @min(fxedit.visibleBlocks(w), blocks);
        const cur_block = st.fxset_cur.strip / 2;
        var first = st.fxset_scroll / 2;
        if (cur_block < first) first = cur_block;
        if (cur_block >= first + vis) first = cur_block + 1 - vis;
        if (first + vis > blocks) first = blocks - vis;
        st.fxset_scroll = first * 2;
        return;
    }
    const vis = @min(visibleStrips(st, w), n);
    if (st.fx_cur.strip < n) {
        if (st.fx_cur.strip < st.fx_scroll) st.fx_scroll = st.fx_cur.strip;
        if (st.fx_cur.strip >= st.fx_scroll + vis)
            st.fx_scroll = st.fx_cur.strip + 1 - vis;
    }
    if (st.fx_scroll + vis > n) st.fx_scroll = n -| vis;
}

fn stripName(ref: fxedit.Ref, buf: *[12]u8) []const u8 {
    return switch (ref) {
        .chan => |c| std.fmt.bufPrint(buf, "CH{d:0>2}", .{c + 1}) catch "CH",
        .chip => |c| std.fmt.bufPrint(buf, "SID{d}", .{c + 1}) catch "SID",
        // the s93 rename — every strip wears its synth's own name
        .syn => |s| std.fmt.bufPrint(buf, "DUST{d}", .{s + 1}) catch "DUST",
        .dusk => |s| std.fmt.bufPrint(buf, "DUSK{d}", .{s + 1}) catch "DUSK",
        .it_sum => "IT SUM",
        .ret, .unit => |u| fxedit.unitName(u),
    };
}

/// A strip's live level, the console's own meters (M32 reads them, it
/// does not publish a second set: a send is the strip's level times an
/// amount, and both numbers are already here).
fn stripLevel(st: *const hud.State, ref: fxedit.Ref) f32 {
    return switch (ref) {
        .chan => |c| if (c < st.mix_ch_level.len) st.mix_ch_level[c] else 0,
        .chip => |c| st.mix_chip_level[c],
        .syn => |s| st.mix_syn_level[s],
        .dusk => |s| st.mix_dusk_level[s],
        .it_sum => st.mix_sum_level,
        .ret, .unit => 0,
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
        // a DUSK column has no send letters yet either (XIV.f), so on
        // both synth strips the knob IS the whole truth
        .dust, .dusk => room,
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
        .dust, .dusk, .it_sum => @splat(fx.AUTO_NONE),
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
    hud.drawHeader(c, st);
    if (faceOf(st) == .settings) drawSettings(c, st) else drawSends(c, st);
}

// ------------------------------------------------------------ the sends

fn drawSends(c: *TextCanvas, st: *const hud.State) void {
    const h = c.h;
    const ctx = ctxOf(st);
    var sbuf: [fxedit.MAX_STRIPS]fxedit.Ref = undefined;
    const list = fxedit.strips(ctx, &sbuf);
    const vis = @min(visibleStrips(st, c.w), list.len);
    const first = @min(st.fx_scroll, list.len -| vis);
    const pin_x = c.w - MINI_PIN;
    const r0 = slotRow0(h, .sends);

    // the send-row gutter: the letter, then the unit it feeds — DIM
    // while that unit is bypassed, so a send pouring into nothing says
    // so where you are dialing it (XI.2, the price of unpinning)
    for (0..fx.N_UNITS) |i| {
        const slot: fxedit.Slot = @enumFromInt(i);
        const u: fx.Unit = @enumFromInt(i);
        c.putStr(
            0,
            r0 + i,
            fxedit.slotLabel(slot),
            if (st.mix_room.fx.isOn(u)) theme.FX_INK[i] else theme.text_dim,
            theme.bg,
        );
    }

    // the LEFT arrow now; the right one after the seam, whose cell it
    // shares (see mixerview — the rule used to paint over it)
    if (first > 0) c.put(GUTTER - 1, TITLE_ROW, '<', theme.accent, theme.bg);

    var i: usize = 0;
    while (i < vis) : (i += 1) {
        drawStrip(c, st, list[first + i], first + i, GUTTER + i * STRIP_W);
    }

    // the mini meters: the units' own letters over the bars the pixel
    // layer draws under them (IN thin, RETURN wide)
    for (0..fx.N_UNITS) |u| {
        c.put(
            pin_x + 1 + u * MINI_W,
            TITLE_ROW,
            @as(u21, 'A') + @as(u21, @intCast(u)),
            if (st.mix_room.fx.isOn(@enumFromInt(u))) theme.FX_INK[u] else theme.text_dim,
            theme.bg,
        );
    }
    c.putRepeat(pin_x + 1, TITLE_ROW + 1, fx.N_UNITS * MINI_W, '─', theme.sep, theme.bg);
    var y: usize = TITLE_ROW;
    while (y < h - 2) : (y += 1) c.put(pin_x - 1, y, '│', theme.sep, theme.bg);
    if (first + vis < list.len)
        c.put(pin_x - 1, TITLE_ROW, '>', theme.accent, theme.bg);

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
    const name = stripName(ref, &nbuf);
    const nx = x + (STRIP_W -| name.len) / 2;
    c.putStr(
        nx,
        TITLE_ROW,
        name,
        if (selected) theme.accent_hot else theme.text,
        theme.bg,
    );
    c.putRepeat(x, TITLE_ROW + 1, STRIP_W - 1, '─', theme.sep, theme.bg);

    const r0 = slotRow0(c.h, .sends);
    const sends = sendsOf(st, ref);
    const driven = autoMask(st, ref);
    for (sends, 0..) |v, si| {
        const on_cursor = selected and st.fx_cur.slot == si;
        const fg = if (on_cursor)
            theme.cursor_fg
        else if (driven[si])
            theme.fx_duet // the GRID is writing this one (M33)
            // a strip pouring NOTHING into this unit is a value nobody
            // is reading — grey, like every other dead one (s67), and
            // its glance dots go with it
        else if (v > 0) theme.FX_INK[si] else theme.value_off;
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

// --------------------------------------------------------- the settings

fn drawSettings(c: *TextCanvas, st: *const hud.State) void {
    const ctx = ctxOf(st);
    var sbuf: [fxedit.MAX_STRIPS]fxedit.Ref = undefined;
    const list = fxedit.strips(ctx, &sbuf);
    const lay = fxedit.layoutFor(c.w);
    const blocks = list.len / 2;
    const vis = @min(fxedit.visibleBlocks(c.w), blocks);
    const first = @min(st.fxset_scroll / 2, blocks -| vis);

    if (first > 0) c.put(0, TITLE_ROW, '<', theme.accent, theme.bg);
    if (first + vis < blocks)
        c.put(c.w - 1, TITLE_ROW, '>', theme.accent, theme.bg);

    var b: usize = 0;
    while (b < vis) : (b += 1) {
        drawBlock(c, st, first + b, fxedit.blockX(lay, b), lay);
    }
    // THE SEAM, in the METER ZONE only (m64, s67): a hairline in the
    // column between two blocks, hanging from the lane rules and fading
    // out by the row the parameters start on — where the blocks' own
    // WASH takes the separating over. The song page's seam, one screen
    // over, doing the same job for the same reason.
    b = 1;
    while (b < vis) : (b += 1) {
        seam(
            c,
            fxedit.blockX(lay, b) -| 1,
            TITLE_ROW,
            slotRow0(c.h, .settings) -| TITLE_ROW,
        );
    }
    footer(c, st, list);
}

/// THE SEAM between two blocks: a hairline down the meter zone that is
/// spent by the row the parameters start on, where each block's own
/// WASH takes the separating over. It fades LINEARLY over its whole
/// length rather than borrowing `widgets.panelRule`'s curve — that one
/// is tuned to a rule under a heading (solid for its first 45 %, gone
/// by two thirds), and this one has to still be legible most of the way
/// down and land on nothing exactly where the text begins.
fn seam(c: *TextCanvas, x: usize, y0: usize, h: usize) void {
    var i: usize = 0;
    while (i < h) : (i += 1) {
        const q = @as(f32, @floatFromInt(i)) /
            @as(f32, @floatFromInt(@max(h -| 1, 1)));
        c.put(x, y0 + i, 0x2502, theme.mix(theme.sep, theme.bg, q), theme.bg); // │
    }
}

/// One unit: its RETURN STRIP, then its KNOBS.
fn drawBlock(
    c: *TextCanvas,
    st: *const hud.State,
    block: usize,
    x: usize,
    lay: fxedit.Layout,
) void {
    const u = fxedit.UNITS[block];
    const ui = @intFromEnum(u);
    const on = st.mix_room.fx.isOn(u);
    const cur = st.fxset_cur;

    // the block's name, centred over both lanes, with the SEND LETTER
    // beside it — the row on the sends face and the block here are
    // visibly the same thing
    const name = fxedit.unitName(u);
    const nx = x + (lay.blockW() -| (name.len + 2)) / 2;
    c.putStr(
        nx,
        TITLE_ROW,
        name,
        if (cur.strip / 2 == block) theme.accent_hot else theme.FX_INK[ui],
        theme.bg,
    );
    c.put(
        nx + name.len + 1,
        TITLE_ROW,
        @as(u21, 'A') + @as(u21, @intCast(ui)),
        theme.FX_INK[ui],
        theme.bg,
    );
    // the left lane's rule says what the lane IS (the word inside the
    // rule, the savereport's own trick)
    c.putRepeat(x, TITLE_ROW + 1, lay.ret_w - 1, '─', theme.sep, theme.bg);
    c.putStr(x + 1, TITLE_ROW + 1, "RETURN", theme.text_dim, theme.bg);
    // ... and it runs the lane's FULL width, so it lands against the
    // seam on its right exactly as the return's rule does on its left
    // (m64's eye, s67: one character, and the block closes)
    c.putRepeat(x + lay.ret_w, TITLE_ROW + 1, lay.unit_w, '─', theme.sep, theme.bg);

    const r0 = slotRow0(c.h, .settings);
    // THE BLOCK'S WASH: the whole band first, so a block is a rectangle
    // and not a staircase where one lane's list is shorter than the
    // other's. The rows draw over it carrying the same background.
    const wash = theme.fxBg(ui);
    for (0..fxedit.slotRows(.settings)) |row| {
        c.putRepeat(x, r0 + row, lay.blockW(), ' ', theme.text_dim, wash);
    }
    // the RETURN lane
    const eq = st.mix_room.fx.retEqOf(u);
    for (fxedit.slotsOf(.{ .ret = u }), 0..) |slot, row| {
        var vb: [8]u8 = undefined;
        const txt = retValueText(st, u, slot, &vb);
        const state_col: ?theme.Rgb = switch (slot) {
            .ret_mute => if (st.fx_ret_mute[ui]) theme.mute_red else null,
            .ret_solo => if (st.fx_solo[ui]) theme.solo_green else null,
            else => null,
        };
        // a dead stage's values recede — but the WORDS carry the state
        // ("BYP"), colour is never the only channel (the s27 rule), and
        // a SECTION'S OWN WORD is never dimmed: it is the news.
        const dim = switch (slot) {
            .ret_lvl => !on,
            .ret_lo, .ret_mid, .ret_hi => !eq.on,
            else => false,
        };
        drawRow(c, .{
            .x = x,
            .y = r0 + row,
            .lane_w = lay.ret_w,
            .label = fxedit.labelOf(slot, lay.long),
            .value = txt,
            .on_cursor = cur.strip == block * 2 and cur.slot == row,
            .dim = dim,
            .ink = state_col,
            .bg = wash,
        });
    }
    // ... and the KNOBS, whose STATE row wears the unit's own colour on
    // its name (m64, s67) — the block says which effect it is twice,
    // once at the top and once on the switch you reach for
    for (fxedit.slotsOf(.{ .unit = u }), 0..) |slot, row| {
        var vb: [8]u8 = undefined;
        const is_state = fxedit.isStateSlot(slot);
        drawRow(c, .{
            .x = x + lay.ret_w,
            .y = r0 + row,
            .lane_w = lay.unit_w,
            .label = fxedit.labelOf(slot, lay.long),
            .value = fxedit.valueText(&st.mix_room.fx, u, slot, &vb),
            .on_cursor = cur.strip == block * 2 + 1 and cur.slot == row,
            .dim = !on and !is_state,
            .ink = null,
            .label_ink = if (is_state) theme.FX_INK[ui] else null,
            .bg = wash,
        });
    }
}

/// The return rows the ROOM does not hold: the three glances, in the
/// console's own words (`MUTE`/`on`, `SOLO`/`-`).
fn retValueText(
    st: *const hud.State,
    u: fx.Unit,
    slot: fxedit.Slot,
    buf: *[8]u8,
) []const u8 {
    const ui = @intFromEnum(u);
    return switch (slot) {
        .ret_meter => if (st.fx_meter_out[ui]) "OUT" else "IN",
        .ret_mute => if (st.fx_ret_mute[ui]) "MUTE" else "on",
        .ret_solo => if (st.fx_solo[ui]) "SOLO" else "-",
        else => fxedit.valueText(&st.mix_room.fx, u, slot, buf),
    };
}

const Row = struct {
    x: usize,
    y: usize,
    lane_w: usize,
    label: []const u8,
    value: []const u8,
    on_cursor: bool,
    dim: bool,
    /// a state colour that beats the dim rule (MUTED red, SOLO green)
    ink: ?theme.Rgb,
    /// the unit's own colour on ITS name (the state row's label)
    label_ink: ?theme.Rgb = null,
    /// the block's wash — every cell in a unit's band carries it, which
    /// is what tells the four blocks apart (null = the scheme's page)
    bg: ?theme.Rgb = null,
};

/// One self-labeled row: the label at +1, the value right against the
/// lane's end, and the cell padded so the cursor reads as a block
/// rather than a word (the DYN tower's shape, one lane wider).
fn drawRow(c: *TextCanvas, r: Row) void {
    const bg = r.bg orelse theme.bg;
    var cell: [32]u8 = @splat(' ');
    const w = @min(r.lane_w, cell.len);
    const lab_w = w - 7;
    const ln = @min(r.label.len, lab_w);
    @memcpy(cell[1 .. 1 + ln], r.label[0..ln]);
    const vx = w - 5;
    const vn = @min(r.value.len, @as(usize, 5));
    @memcpy(cell[vx .. vx + vn], r.value[0..vn]);
    if (r.on_cursor) {
        c.putStr(r.x, r.y, cell[0..w], theme.cursor_fg, theme.cursor_bg);
        return;
    }
    c.putStr(r.x, r.y, cell[0..vx], r.label_ink orelse theme.text_dim, bg);
    // a dead value goes GREY, not label-blue: an address and a number
    // that wear one ink are a wall of text (s67)
    c.putStr(
        r.x + vx,
        r.y,
        cell[vx..w],
        r.ink orelse (if (r.dim) theme.value_off else theme.text),
        bg,
    );
}

// ----------------------------------------------------------- the footer

fn footer(c: *TextCanvas, st: *const hud.State, list: []const fxedit.Ref) void {
    c.putRepeat(0, c.h - 2, c.w, '─', theme.sep, theme.bg);
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    var hbuf: [160]u8 = undefined;
    const cur = cursorOfConst(st);
    const hint: []const u8 = blk: {
        if (cur.strip >= list.len) break :blk "";
        const sl = fxedit.slotsOf(list[cur.strip]);
        const slot = sl[@min(cur.slot, sl.len - 1)];
        break :blk hintFor(st, slot, &hbuf);
    };
    c.putStr(1, c.h - 1, hint, theme.text, theme.header_bg);
    const tw = hud.drawTimeChip(c, st);
    // the tag says where TAB goes NEXT — the page teaches its own cycle
    const tag: []const u8 = if (faceOf(st) == .sends)
        "THE SENDS  TAB: the FX and their returns"
    else
        "FX + RETURNS  TAB: back to the mixer";
    _ = hud.drawFooterTag(c, tag, 1 + hint.len, tw);
}

/// Every slot's own sentence: what it does, which key moves it. A
/// number that means a TIME says what it is in milliseconds here,
/// because rows only mean something against the song's tempo (s64).
fn hintFor(st: *const hud.State, slot: fxedit.Slot, buf: []u8) []const u8 {
    // A SEND POURING INTO A BYPASSED UNIT is the one thing this face
    // can no longer show you by pointing at the unit, so it says it
    // (XI.2 — the sends and the units are one TAB apart now).
    if (fxedit.sendIndex(slot)) |si| {
        const u: fx.Unit = @enumFromInt(si);
        if (!st.mix_room.fx.isOn(u)) return std.fmt.bufPrint(
            buf,
            "this strip into the {s} - which is BYPASSED: TAB to switch it on",
            .{fxedit.unitName(u)},
        ) catch "this strip into a BYPASSED unit";
    }
    return switch (slot) {
        .send_dly => "this strip into the DELAY  +/- 1  a all strips  m/s mute/solo",
        .send_rev => "this strip into the REVERB  +/- 1  a all strips  m/s mute/solo",
        .send_cho => "this strip into the CHORUS  +/- 1  a all strips  m/s mute/solo",
        .send_drv => "this strip into the DRIVE  +/- 1  a all strips  m/s mute/solo",
        .ret_meter => "the bar above: IN what the sends pour in, OUT what comes back",
        .ret_lvl => "how loud this effect comes back  +/- 0.5 dB  0 = unity",
        .ret_mute => "drop what comes back - the effect keeps running, tail and all",
        .ret_solo => "hear this return alone: the dry drops, the sends keep feeding",
        .ret_eq => "shape what comes back, before the level  ENTER/b bypass",
        .ret_lo => "the bottom of what comes back  +/- 1 dB  SH+UP/DN 3",
        .ret_mid => "the middle of what comes back  +/- 1 dB  SH+UP/DN 3",
        .ret_hi => "the top of what comes back  +/- 1 dB  SH+UP/DN 3",
        .d_state => "the ECHO  ENTER/b/m bypass  s hears all four returns alone",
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
        .r_state => "the ROOM  ENTER/b/m bypass  s hears all four returns alone",
        .r_space => "ROOM small and quick - PLATE the classic - HALL long, wide",
        .r_decay => "how long the tail rings, 0.25 s to 12 s",
        .r_damp => "how fast the highs leave the tail: more = darker room",
        .r_pre => "silence before the tail starts - keeps the attack clear",
        .r_width => "how wide the tail sits: 0 mono, 100 full stereo",
        .r_locut => "take the bottom off the tail so the bass stays clean",
        .r_duck => "the tail bows under the dry mix while it is loud  0 = never",
        .c_state => "the CHORUS  ENTER/b/m bypass  s hears all four returns alone",
        .c_rate => "how fast the voices sweep, 0.05 to 8 Hz",
        .c_depth => "how far they sweep - deep and slow is the wide one",
        .c_voices => "2, 3 or 4 sweeping copies - more is thicker and softer",
        .c_spread => "how far apart the voices sit in the stereo picture",
        .c_fdbk => "past about 40 it stops being a chorus and flanges",
        .c_tone => "the colour of what feeds back: minus darker, plus thinner",
        .c_duck => "the chorus bows under the dry mix while it is loud",
        .v_state => "DISTORTION on a bus  ENTER/b/m bypass  s hears the returns",
        .v_shape => "SOFT saturates  HARD clips  FOLD turns back  CRUSH is the C64",
        .v_drive => "how hard it is pushed into the shape",
        .v_tone => "tame the fizz (minus) or thin the mud (plus), after the shape",
        .v_bits => "bits left: 8 is a sampler, 4 a toy - dialing picks CRUSH",
        .v_rate => "hold every Nth sample - 1/8 is an old digi player, picks CRUSH",
        .v_duck => "the dirt bows under the dry mix while it is loud",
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
    const face = faceOf(st);
    const top_px: i32 = @intCast(ZONE_TOP * 2);
    const bot_px: i32 = @intCast((slotRow0(rows, face) - 1) * 2);

    if (face == .settings) {
        const lay = fxedit.layoutFor(w);
        const vis = @min(fxedit.visibleBlocks(w), fxedit.UNITS.len);
        const first = @min(st.fxset_scroll / 2, fxedit.UNITS.len -| vis);
        var b: usize = 0;
        while (b < vis) : (b += 1) {
            const u = first + b;
            const x: i32 = @intCast(fxedit.blockX(lay, b));
            // ONE bar per return, and its own row says which signal it
            // is (m64's setting: IN or OUT, per unit)
            const lvl = if (st.fx_meter_out[u]) st.fx_ret_level[u] else st.fx_in_level[u];
            const off: i32 = @intCast((lay.ret_w - @as(usize, @intCast(RET_BAR_W))) / 2);
            bar(f, x + off, RET_BAR_W, top_px, bot_px, lvl, theme.FX_LO[u], theme.FX_HI[u]);
        }
        return;
    }

    const ctx = ctxOf(st);
    var sbuf: [fxedit.MAX_STRIPS]fxedit.Ref = undefined;
    const list = fxedit.strips(ctx, &sbuf);
    const vis = @min(visibleStrips(st, w), list.len);
    const first = @min(st.fx_scroll, list.len -| vis);
    const pin_x = w - MINI_PIN;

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
    // the mini meters: IN (thin) beside RETURN (wide), per unit — a
    // unit that is fed but silent is a bypass you can SEE, and it is
    // the only thing this face still says about the units themselves
    for (0..fx.N_UNITS) |u| {
        const x: i32 = @intCast(pin_x + 1 + u * MINI_W);
        bar(f, x, 1, top_px, bot_px, st.fx_in_level[u], theme.FX_LO[u], theme.FX_HI[u]);
        bar(f, x + 1, 1, top_px, bot_px, st.fx_ret_level[u], theme.FX_LO[u], theme.FX_HI[u]);
    }
}
