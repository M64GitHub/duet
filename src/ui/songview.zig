//! SONG — the arrange screen, and the only one that shows the WHOLE
//! piece. Two panels under one cursor (ordedit.zig owns the rules):
//!
//!   THE ORDER LIST — which pattern plays at which position, plus the
//!   three facts a list of pattern numbers never tells you: how LONG
//!   each one is, WHEN it starts, and WHAT is playing in it. That last
//!   column is a per-pattern density strip, one cell per live grid
//!   column, PCM in ice and SID in amber — so the arrangement reads as
//!   a MAP (here the SID enters, here the drums drop out) instead of a
//!   column of numbers you have to open one at a time.
//!
//!   THE CHANNELS — volume, pan and mute for the columns the grid
//!   draws. IT needs a 2x32 panning grid because IT has 64 channels;
//!   the rig gives us the handful that are live, so this is one short
//!   scrollable table and the layout question dissolves. The SID half
//!   is on it as ONE READ-ONLY ROW PER CHIP: `chan_pan`/`chan_vol` do
//!   nothing for a SID voice, so the row shows the RIG's pan and says
//!   where it is edited rather than offering a switch that lies.
//!
//! Both panels are live against a running transport — main.zig bumps
//! `Player.chan_setup_gen` after a write, so a pan you drag moves the
//! sound you are hearing. F7 plays from the selected order.

const std = @import("std");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const widgets = @import("widgets.zig");
const ordedit = @import("ordedit.zig");
const sidrig = @import("../sid/rig.zig");
const itf = @import("../it/format.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

pub const TOP: usize = 4; // header (3) + the column line
const BOTTOM: usize = 4; // hint, summary, separator, footer

// --- the order panel's columns, as offsets from its left edge ---------
const ORD_X: usize = 1; // "000"
const PAT_X: usize = 5; // "05" / "+++" / "---"
const LEN_X: usize = 9; // "064"
const TIME_X: usize = 13; // "0:00" .. "99:59"
const STRIP_X: usize = 19; // the density strip
const PANEL_A: usize = 2; // the panel's own left edge (col 2 = the gutter)

// --- the channel panel's columns --------------------------------------
const CH_W: usize = 30;
const CH_VOL: usize = 6;
const CH_PAN: usize = 11;
const CH_ROOM: usize = 16;
const ROOM_W: usize = 9;
const CH_MUTE: usize = 26;

pub fn listHeight(rows: usize) usize {
    return if (rows > TOP + BOTTOM) rows - TOP - BOTTOM else 1;
}

/// WHERE THE SECOND PANEL GOES, or null when it does not fit. It hugs
/// the density strip and never overflows: a panel that is not drawn is
/// not focusable either, which is the same rule the cockpit's hidden
/// widgets follow one level down.
pub fn channelX(w: usize, strip_w: usize) ?usize {
    const a_end = PANEL_A + STRIP_X + strip_w + 2;
    if (w < a_end + CH_W + 1) return null;
    return @min(a_end, w - CH_W - 1);
}

/// How many strip cells there is room for, given the panel that has to
/// sit beside them. The strip is the first thing to shrink — the
/// numbers never go.
pub fn stripWidth(st: *const hud.State, w: usize) usize {
    const want = st.rig.colCount() + @as(usize, if (st.sidChanCount() > 0) 1 else 0);
    if (w < PANEL_A + STRIP_X + 4) return 0;
    const room = w - PANEL_A - STRIP_X - 2;
    // leave the channel panel its space when the terminal can hold both
    const shared = if (room > CH_W + 2) room - CH_W - 2 else room;
    return @min(want, @max(shared, 0));
}

/// WHAT THE PAGE OFFERS THE CURSOR — built HERE, and by main.zig's key
/// path through this same function, because the draw and the keys have
/// to agree about it. (They did not, once: the hint line built a partial
/// Ctx of its own and so never knew whether SHIFT+N would place an
/// existing pattern or make a new one — it always said "make".)
pub fn ctxFor(st: *const hud.State, m: *const itf.Module, cols: usize) ordedit.Ctx {
    const strip = stripWidth(st, cols);
    return .{
        .n_orders = m.orders.len,
        .n_pcm = st.rig.it_channels,
        .has_channels = channelX(cols, strip) != null,
        .can_grow = m.ordersCanGrow(),
        .next_unused = firstUnusedPattern(m),
        .max_pattern = @intCast(@min(m.patterns.len -| 1, ordedit.MAX_PATTERN)),
        .can_add_pattern = m.patterns.len < m.patterns_buf.len,
    };
}

/// The lowest pattern the order list does not place anywhere — what
/// SHIFT+N reaches for before it makes a new one, and what the summary
/// line's "unused" count is counting. null = every pattern is in the
/// song.
pub fn firstUnusedPattern(m: *const itf.Module) ?u8 {
    var used: [256]bool = @splat(false);
    for (m.orders) |o| {
        if (o <= ordedit.MAX_PATTERN and o < m.patterns.len) used[o] = true;
    }
    for (0..@min(m.patterns.len, 254)) |p| {
        if (!used[p]) return @intCast(p);
    }
    return null;
}

/// THE SONG'S CLOCK — walked once per draw, the way the PLAYER walks it,
/// so the number on screen is the number you hear.
///
/// A module's speed/tempo are only the clock the song STARTS on: `Axx`
/// sets the speed and `Txx` the tempo as it plays, and a piece that
/// changes them drifts a long way from the naive product. Following them
/// turned `beyond_the_network`'s estimate from 45:07 into **41:32** —
/// and 41 minutes is what `HANDOFF.md` has always said that file is.
/// `Cxx` ends its pattern early, the other common shortener.
///
/// What it deliberately does NOT follow, and why: `Bxx` (the order walk
/// stays LINEAR, so the estimate is one pass through the list and always
/// terminates — a song that loops to the top would otherwise never
/// finish being measured), `SBx` pattern loops, and `Txx` SLIDES. Each
/// of those needs a simulation, and each is rarer than the drift it
/// would remove.
///
/// Cost: one pass over every referenced pattern's cells — 0.9 ms on the
/// worst file in the corpus (179 patterns), once per frame and only
/// while this screen is open.
pub const Timeline = struct {
    /// Seconds at which each order position starts.
    start: [itf.ORDERS_CAP + 8]f32 = @splat(0),
    total: f32 = 0,
    /// The position the song stops on (the `---`, or a pattern that is
    /// not there). Everything at or after it is not in the song.
    ends: usize = 0,
    /// The clock CHANGED en route, so naming one is a lie.
    varies: bool = false,
};

const FX_A: u8 = 1; // Axx — set speed
const FX_C: u8 = 3; // Cxx — break to the next pattern
const FX_T: u8 = 20; // Txx — set tempo (>= $20; slides are not followed)

pub fn timelineOf(m: *const itf.Module) Timeline {
    var tl = Timeline{};
    var speed: f32 = @floatFromInt(@max(m.speed, 1));
    var tempo: f32 = @floatFromInt(@max(m.tempo, 32));
    tl.ends = m.orders.len;
    var clock: f32 = 0;
    for (m.orders, 0..) |o, i| {
        if (i < tl.start.len) tl.start[i] = clock;
        // the END mark and a pattern that is not there both stop the
        // song — the player's own reading of either
        if (o == ordedit.END or (o <= ordedit.MAX_PATTERN and o >= m.patterns.len)) {
            tl.ends = i;
            break;
        }
        if (o >= ordedit.SKIP) continue; // +++ costs no time
        const pat = &m.patterns[o];
        var row: usize = 0;
        while (row < pat.rows) : (row += 1) {
            var brk = false;
            var chan: usize = 0;
            while (chan < itf.MAX_CHANNELS) : (chan += 1) {
                const cur = pat.at(row, chan);
                switch (cur.fx) {
                    FX_A => if (cur.fxparam > 0) {
                        speed = @floatFromInt(cur.fxparam);
                        tl.varies = true;
                    },
                    FX_T => if (cur.fxparam >= 0x20) {
                        tempo = @floatFromInt(cur.fxparam);
                        tl.varies = true;
                    },
                    FX_C => brk = true,
                    else => {},
                }
            }
            clock += speed * 2.5 / tempo;
            if (brk) break;
        }
    }
    tl.total = clock;
    return tl;
}

fn patRows(m: *const itf.Module, o: u8) usize {
    return if (o < m.patterns.len) m.patterns[o].rows else 0;
}

/// mm:ss into a 5-wide field.
fn timeText(secs: f32, out: []u8) []const u8 {
    if (secs < 0) return "  -  ";
    const s: usize = @intFromFloat(@min(secs, 359999.0));
    return std.fmt.bufPrint(out, "{d}:{d:0>2}", .{ s / 60, s % 60 }) catch "  -  ";
}

/// How dense column `chan` is in pattern `o`, as a shade. Notes, not
/// cells: an FX-only column is not what "this is playing here" means.
fn density(m: *const itf.Module, o: u8, chan: usize) u21 {
    if (o >= m.patterns.len) return ' ';
    const pat = &m.patterns[o];
    if (pat.rows == 0) return '\u{00b7}';
    var n: usize = 0;
    var row: usize = 0;
    while (row < pat.rows) : (row += 1) {
        if (pat.at(row, chan).note != 0) n += 1;
    }
    if (n == 0) return '\u{00b7}'; // ·
    const pct = (n * 100) / pat.rows;
    if (pct < 12) return '\u{2591}'; // ░
    if (pct < 35) return '\u{2592}'; // ▒
    return '\u{2593}'; // ▓
}

/// Has this pattern already appeared earlier in the list? Later uses
/// print dim, so a verse/chorus/verse/chorus shape reads as one.
fn isRepeat(orders: []const u8, idx: usize) bool {
    if (idx >= orders.len or orders[idx] > ordedit.MAX_PATTERN) return false;
    for (orders[0..idx]) |o| {
        if (o == orders[idx]) return true;
    }
    return false;
}

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    const w = c.w;
    const h = c.h;
    var buf: [128]u8 = undefined;

    hud.drawHeader(c, st);

    const m = st.module orelse {
        c.putStr(3, 4, "(no IT song loaded)", theme.text_dim, theme.bg);
        if (st.swm != null)
            c.putStr(3, 6, "TAB for the SID song's order lists", theme.text_dim, theme.bg);
        footer(c, st, null);
        return;
    };

    const strip_w = stripWidth(st, w);
    const bx = channelX(w, strip_w);
    const visible = listHeight(h);
    const tl = timelineOf(m);

    drawOrders(c, st, m, &tl, strip_w, visible, &buf);
    if (bx) |x| drawChannels(c, st, m, x, visible, &buf);

    // ---- the two lines that explain the screen -------------------------
    const ctx = ctxFor(st, m, w);
    var hbuf: [192]u8 = undefined;
    c.putStr(3, h - 4, ordedit.hint(st.song, ctx, w, &hbuf), theme.text_dim, theme.bg);
    drawSummary(c, m, &tl, h - 3, &buf);
    footer(c, st, ctx);
}

fn drawOrders(
    c: *TextCanvas,
    st: *const hud.State,
    m: *const itf.Module,
    tl: *const Timeline,
    strip_w: usize,
    visible: usize,
    buf: []u8,
) void {
    const x0 = PANEL_A;
    c.putStr(x0 + ORD_X, 3, "ORD", theme.chan_hdr, theme.bg);
    c.putStr(x0 + PAT_X, 3, "PAT", theme.chan_hdr, theme.bg);
    c.putStr(x0 + LEN_X, 3, "LEN", theme.chan_hdr, theme.bg);
    c.putStr(x0 + TIME_X, 3, "TIME", theme.chan_hdr, theme.bg);
    if (strip_w > 0) drawStripRuler(c, st, x0 + STRIP_X, 3, strip_w);

    const total = m.orders.len;
    var first: usize = 0;
    if (total > visible and st.song.order > visible / 2)
        first = @min(st.song.order - visible / 2, total - visible);

    var i: usize = 0;
    while (i < visible) : (i += 1) {
        const idx = first + i;
        if (idx >= total) break;
        const y = TOP + i;
        const o = m.orders[idx];
        const on_cursor = idx == st.song.order;
        const focused = on_cursor and st.song.panel == .orders;
        const on_playhead = st.playing and idx == st.play_order;
        const rbg = if (on_cursor)
            theme.cursor_row_bg
        else if (on_playhead)
            theme.playhead_bg
        else
            theme.bg;
        if (on_cursor or on_playhead)
            c.putRepeat(x0, y, STRIP_X + strip_w + 1, ' ', theme.text, rbg);
        if (on_playhead) c.put(x0 - 1, y, '>', theme.accent_hot, theme.bg);

        // ORD
        const num = std.fmt.bufPrint(buf, "{d:0>3}", .{idx}) catch "";
        c.putStr(x0 + ORD_X, y, num, if (on_cursor) theme.rownum_beat else theme.rownum, rbg);

        // PAT — the cell the cursor edits
        var ob: [4]u8 = undefined;
        const txt = ordedit.orderText(o, &ob);
        const bad = o <= ordedit.MAX_PATTERN and o >= m.patterns.len;
        const pbg = if (focused)
            (if (st.blink_on) theme.cursor_bg else theme.cursor_bg_blink)
        else
            rbg;
        if (focused) c.putRepeat(x0 + PAT_X, y, 3, ' ', theme.text, pbg);
        const pfg = if (focused)
            theme.cursor_fg
        else if (bad)
            theme.accent_pink // names a pattern that is not there: the song ENDS here
        else if (o > ordedit.MAX_PATTERN)
            theme.text_dim
        else if (isRepeat(m.orders, idx))
            theme.text_dim // a section coming round again
        else
            theme.text_bright;
        c.putStr(x0 + PAT_X, y, txt, pfg, pbg);

        if (o > ordedit.MAX_PATTERN) {
            // a mark has no length and no time of its own
            c.putStr(x0 + LEN_X, y, "  -", theme.dots, rbg);
            c.putStr(x0 + TIME_X, y, "   - ", theme.dots, rbg);
            continue;
        }

        // past where the song stops, nothing has a time — it never plays
        const ended = idx >= tl.ends;
        const rows = patRows(m, o);
        const len = std.fmt.bufPrint(buf, "{d:0>3}", .{rows}) catch "";
        c.putStr(x0 + LEN_X, y, len, theme.text_dim, rbg);
        var tb: [8]u8 = undefined;
        c.putStr(
            x0 + TIME_X,
            y,
            if (ended) "  -  " else timeText(tl.start[@min(idx, tl.start.len - 1)], &tb),
            if (ended) theme.dots else theme.text_dim,
            rbg,
        );

        if (strip_w > 0) drawStrip(c, st, m, o, x0 + STRIP_X, y, strip_w, rbg);
    }

    if (total > visible)
        widgets.scrollbar(c, x0 + STRIP_X + strip_w, TOP, visible, total, visible, first);
}

/// The strip's header: each column's own last digit, PCM then SID —
/// the tracker convention, and the only thing that fits over one cell.
fn drawStripRuler(c: *TextCanvas, st: *const hud.State, x: usize, y: usize, w: usize) void {
    var drawn: usize = 0;
    var col: usize = 0;
    const n = st.rig.colCount();
    var gapped = false;
    while (col < n and drawn < w) : (col += 1) {
        const chan = st.rig.colChan(col) orelse continue;
        const sid = st.isSidChan(chan);
        if (sid and !gapped) { // one space between the two halves
            gapped = true;
            drawn += 1;
            if (drawn >= w) break;
        }
        const d: u8 = '0' + @as(u8, @intCast((col + 1) % 10));
        c.put(x + drawn, y, d, if (sid) theme.sid_hdr else theme.chan_hdr, theme.bg);
        drawn += 1;
    }
    // NO SILENT CAPS: a wide rig past the strip's room says so, rather
    // than letting the map read as "that is all of them"
    if (col < n and w > 0)
        c.put(x + w - 1, y, '\u{00bb}', theme.accent_hot, theme.bg); // »
}

fn drawStrip(
    c: *TextCanvas,
    st: *const hud.State,
    m: *const itf.Module,
    o: u8,
    x: usize,
    y: usize,
    w: usize,
    bg: theme.Rgb,
) void {
    var drawn: usize = 0;
    var col: usize = 0;
    const n = st.rig.colCount();
    var gapped = false;
    while (col < n and drawn < w) : (col += 1) {
        const chan = st.rig.colChan(col) orelse continue;
        const sid = st.isSidChan(chan);
        if (sid and !gapped) {
            gapped = true;
            drawn += 1;
            if (drawn >= w) break;
        }
        const g = density(m, o, chan);
        const fg = if (g == '\u{00b7}')
            theme.dots
        else if (sid)
            theme.sid_hdr
        else
            theme.ins_col;
        c.put(x + drawn, y, g, fg, bg);
        drawn += 1;
    }
}

fn drawChannels(
    c: *TextCanvas,
    st: *const hud.State,
    m: *const itf.Module,
    x: usize,
    visible: usize,
    buf: []u8,
) void {
    c.putStr(x, 3, "CH", theme.chan_hdr, theme.bg);
    c.putStr(x + CH_VOL, 3, "VOL", theme.chan_hdr, theme.bg);
    c.putStr(x + CH_PAN, 3, "PAN", theme.chan_hdr, theme.bg);
    c.putStr(x + CH_ROOM, 3, "ROOM", theme.chan_hdr, theme.bg);

    const n_pcm: usize = st.rig.it_channels;
    const chips = st.rig.activeCount();
    // the SID rows are a FOOTER for the table, not part of it — they
    // never scroll and they follow the last PCM row directly, so a
    // four-column duet reads as seven lines and not as two clusters
    // with a hole between them
    const chip_rows: usize = if (chips > 0) chips + 2 else 0;
    const pcm_room = visible -| chip_rows;
    var first: usize = 0;
    if (n_pcm > pcm_room and st.song.col > pcm_room / 2)
        first = @min(st.song.col - pcm_room / 2, n_pcm - pcm_room);
    const pcm_drawn = @min(n_pcm -| first, pcm_room);

    var lbuf: [4]u8 = undefined;
    var i: usize = 0;
    while (i < pcm_room) : (i += 1) {
        const col = first + i;
        if (col >= n_pcm) break;
        const chan = st.rig.colChan(col) orelse continue;
        const y = TOP + i;
        const on_cursor = st.song.panel == .channels and col == st.song.col;
        const rbg = if (on_cursor) theme.cursor_row_bg else theme.bg;
        if (on_cursor) c.putRepeat(x, y, CH_W - 1, ' ', theme.text, rbg);

        const muted = m.chan_pan[chan] & ordedit.PAN_MUTE_BIT != 0;
        const base = if (muted) theme.text_dim else theme.text;
        c.putStr(x, y, st.rig.label(@intCast(chan), &lbuf), theme.chan_hdr, rbg);

        const vol = @min(m.chan_vol[chan], ordedit.VOL_MAX);
        cell(c, x + CH_VOL, y, 3, std.fmt.bufPrint(buf, "{d: >3}", .{vol}) catch "",
            on_cursor and st.song.field == .vol, st.blink_on, base, rbg);

        var pb: [5]u8 = undefined;
        cell(c, x + CH_PAN, y, 4, ordedit.panText(m.chan_pan[chan], &pb),
            on_cursor and st.song.field == .pan, st.blink_on, base, rbg);

        drawRoom(c, x + CH_ROOM, y, m.chan_pan[chan], vol, muted, rbg);

        if (muted) {
            cell(c, x + CH_MUTE, y, 4, "MUTE",
                on_cursor and st.song.field == .mute, st.blink_on, theme.accent_pink, rbg);
        } else {
            cell(c, x + CH_MUTE, y, 4, if (on_cursor and st.song.field == .mute) " on " else "    ",
                on_cursor and st.song.field == .mute, st.blink_on, theme.dots, rbg);
        }
    }

    if (chips == 0) return;
    const cy = TOP + pcm_drawn;
    c.putRepeat(x, cy, CH_W - 1, '\u{00b7}', theme.dots, theme.bg);
    var ci: usize = 0;
    var drawn: usize = 0;
    while (ci < st.rig.chips.len and drawn < chips) : (ci += 1) {
        const chip = st.rig.chips[ci];
        if (chip.model == null) continue;
        const y = cy + 1 + drawn;
        drawn += 1;
        if (y >= TOP + visible) break;
        const name = std.fmt.bufPrint(buf, "{d}:1-3", .{ci + 1}) catch "";
        c.putStr(x, y, name, theme.sid_hdr, theme.bg);
        c.putStr(x + CH_VOL, y, " --", theme.dots, theme.bg);
        var pbuf: [5]u8 = undefined;
        c.putStr(x + CH_PAN, y, chipPan(chip.pan, &pbuf), theme.text_dim, theme.bg);
        drawRoom(c, x + CH_ROOM, y, chipPanByte(chip.pan), ordedit.VOL_MAX, false, theme.bg);
        c.putStr(x + CH_MUTE, y, "rig", theme.text_dim, theme.bg);
    }
    // one line saying where the SID half's pan actually lives, so the
    // read-only rows are an answer rather than an omission
    const ny = cy + 1 + drawn;
    if (ny < TOP + visible)
        c.putStr(x, ny, "SID pan is the RIG's - PROJECT page", theme.text_dim, theme.bg);
}

/// A focusable value cell: inverts under the cursor, blinking like every
/// other edit cursor in the tracker.
fn cell(
    c: *TextCanvas,
    x: usize,
    y: usize,
    w: usize,
    s: []const u8,
    focused: bool,
    blink: bool,
    fg: theme.Rgb,
    bg: theme.Rgb,
) void {
    const cbg = if (focused)
        (if (blink) theme.cursor_bg else theme.cursor_bg_blink)
    else
        bg;
    if (focused) c.putRepeat(x, y, w, ' ', theme.text, cbg);
    c.putStr(x, y, s, if (focused) theme.cursor_fg else fg, cbg);
}

/// THE ROOM: where this column sits in the stereo field, drawn rather
/// than numbered. The bar's LENGTH is its volume, so a quiet channel
/// panned hard right reads as a short mark on the right — which is what
/// it sounds like.
fn drawRoom(
    c: *TextCanvas,
    x: usize,
    y: usize,
    raw_pan: u8,
    vol: u8,
    muted: bool,
    bg: theme.Rgb,
) void {
    const pan = raw_pan & 0x7F;
    c.putRepeat(x, y, ROOM_W, '\u{00b7}', theme.dots, bg);
    if (muted or vol == 0) return;
    if (pan == ordedit.PAN_SURROUND) { // surround is everywhere at once
        c.putRepeat(x, y, ROOM_W, '\u{2550}', theme.pink_dim, bg); // ═
        return;
    }
    const p = @min(pan, ordedit.PAN_MAX);
    const centre = (ROOM_W - 1) * @as(usize, p) / ordedit.PAN_MAX;
    // width follows volume: full level spans three cells, a quiet
    // channel one — so a soft pad and a loud lead read differently
    // even when they sit in the same place
    const half: usize = 1 + @as(usize, vol) / 48;
    const lo = centre -| (half - 1);
    const hi = @min(centre + half - 1, ROOM_W - 1);
    var i = lo;
    while (i <= hi) : (i += 1)
        c.put(x + i, y, '\u{2588}', theme.accent, bg); // █
}

fn chipPan(pan: i8, buf: *[5]u8) []const u8 {
    if (pan == 0) return "  C ";
    const mag: u16 = @abs(@as(i16, pan));
    return std.fmt.bufPrint(buf, "{c}{d: >3}", .{
        @as(u8, if (pan < 0) 'L' else 'R'), mag,
    }) catch "  ? ";
}

/// The rig's -100..100 pan on the channel table's own 0..64 line, so the
/// ROOM bar means the same thing on every row of the table.
fn chipPanByte(pan: i8) u8 {
    const v = @divTrunc((@as(i32, pan) + 100) * ordedit.PAN_MAX, 200);
    return @intCast(std.math.clamp(v, 0, @as(i32, ordedit.PAN_MAX)));
}

/// THE SONG'S VITAL STATISTICS. "unused" is IT's Alt-U as a FACT on
/// screen instead of a search command — the number you want while
/// arranging is "is there anything I forgot to place", and a screen that
/// knows it should say it.
fn drawSummary(
    c: *TextCanvas,
    m: *const itf.Module,
    tl: *const Timeline,
    y: usize,
    buf: []u8,
) void {
    var used: [256]bool = @splat(false);
    for (m.orders[0..@min(tl.ends, m.orders.len)]) |o| {
        if (o <= ordedit.MAX_PATTERN and o < m.patterns.len) used[o] = true;
    }
    var unused: usize = 0;
    for (0..m.patterns.len) |p| {
        if (!used[p]) unused += 1;
    }
    var tb: [8]u8 = undefined;
    // the starting clock is worth naming only while it IS the clock: a
    // song that runs Axx/Txx has no single one, and saying "at 6/125"
    // there would be the lie the whole timeline exists to stop telling
    const s = if (tl.varies)
        (std.fmt.bufPrint(buf, "{d} orders  {d} patterns  {d} unused  -  " ++
            "total {s}  (Axx/Txx followed)", .{
            m.orders.len, m.patterns.len, unused, timeText(tl.total, &tb),
        }) catch "")
    else
        (std.fmt.bufPrint(buf, "{d} orders  {d} patterns  {d} unused  -  " ++
            "total {s} at {d}/{d}", .{
            m.orders.len, m.patterns.len, unused, timeText(tl.total, &tb),
            m.speed,      m.tempo,
        }) catch "");
    c.putStr(3, y, s, theme.text_dim, theme.bg);
}

fn footer(c: *TextCanvas, st: *const hud.State, ctx: ?ordedit.Ctx) void {
    c.putRepeat(0, c.h - 2, c.w, '\u{2500}', theme.sep, theme.bg);
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    c.putStr(1, c.h - 1, st.keyHint(), theme.text, theme.header_bg);
    const tw = hud.drawTimeChip(c, st);
    const tag: []const u8 = if (ctx) |x|
        (if (x.has_channels)
            "[song: LEFT/RIGHT cross to the channels  F7 plays from here]"
        else
            "[song: widen the window for the channel table]")
    else
        "[song: order list]";
    if (tag.len + 1 + tw < c.w)
        c.putStr(c.w - tag.len - 1 - tw, c.h - 1, tag, theme.text_dim, theme.header_bg);
}
