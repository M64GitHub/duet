//! SONG — the arrange screen, and the only one that shows the WHOLE
//! piece. Two panels under one cursor (ordedit.zig owns the rules):
//!
//!   THE ORDER LIST — which pattern plays at which position, plus the
//!   three facts a list of pattern numbers never tells you: how LONG
//!   each one is, WHEN it starts, and WHAT is playing in it. That last
//!   column is a per-pattern density strip drawn in the PIXEL layer —
//!   one half-block per live grid column, coloured along a gradient,
//!   PCM cold and SID warm — so the arrangement reads as a MAP (here
//!   the SID enters, here the drums drop out) instead of a column of
//!   numbers you have to open one at a time. `--dump-screen` cannot see
//!   it; `--page song --shot` is its picture, the same deal the
//!   waveform and the visualizers have.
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
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const movy = @import("movy");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const widgets = @import("widgets.zig");
const ordedit = @import("ordedit.zig");
const sidrig = duet.sid.rig;
const itf = duet.it.format;
const TextCanvas = @import("canvas.zig").TextCanvas;

pub const TOP: usize = hud.BODY_TOP + 1; // the header band + the column line
const BOTTOM: usize = 3; // hint, summary, footer (XXVIII A5: no rule)

// --- the order panel's columns, as offsets from its left edge ---------
const ORD_X: usize = 1; // "000"
const PAT_X: usize = 5; // "05" / "+++" / "---"
const LEN_X: usize = 9; // "064"
const TIME_X: usize = 13; // "0:00" .. "99:59"
const STRIP_X: usize = 19; // the density strip
const PANEL_A: usize = 2; // the panel's own left edge (col 2 = the gutter)

// --- the channel panel's columns (s61: the MIXER FACE) ----------------
//
// One fact per widget, which is what the old table did not have: the
// ROOM field carried the pan in its POSITION and the volume in its
// WIDTH at the same time, on a field of dots, and sixteen centred
// channels drew sixteen identical `···███···`. Now VOL owns the level
// and ROOM owns the place — a rail with a centre tick and one marker,
// wide enough to be worth reading.
//
// THE LEVEL IS A NUMBER, NOT A BAR, and the detour is worth recording:
// a bar column was built twice (glyphs, then a pixel ribbon on the
// density strip's own ramp) and thrown away both times, because THE
// DATA MAKES IT A WALL. Every channel of a fresh song sits at 64, so
// sixteen rows of "full" is a solid rectangle whichever layer draws it
// — the same wall the dots had been, in a brighter colour. The level
// grades the NUMBER's ink instead (dim at silence, bright at full):
// one thin glyph triple per row, no rectangle, and the deviation from
// full is what the eye catches, which is the thing worth catching.
// Levels that MOVE belong to THE MIXER (M17), which has meters.
const CH_W: usize = 32;
const CH_VOL: usize = 5;
const CH_PAN: usize = 9;
const CH_ROOM: usize = 14;
const ROOM_W: usize = 13;
const CH_MUTE: usize = 28;

/// WHICH CHANNEL ROWS THE TABLE IS SHOWING — the scroll window, and how
/// many rows the SID footer takes off the bottom of it. One place, so
/// the scroll rule reads as a rule instead of as six lines in the
/// middle of the drawing.
const ChanRows = struct {
    first: usize = 0,
    pcm_room: usize = 0,
    pcm_drawn: usize = 0,
    chips: usize = 0,
};

fn chanRows(st: *const hud.State, visible: usize) ChanRows {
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
    return .{
        .first = first,
        .pcm_room = pcm_room,
        .pcm_drawn = @min(n_pcm -| first, pcm_room),
        .chips = chips,
    };
}

pub fn listHeight(rows: usize) usize {
    return if (rows > TOP + BOTTOM) rows - TOP - BOTTOM else 1;
}

/// WHERE THE SECOND PANEL GOES, or null when it does not fit. It hugs
/// the density strip and never overflows: a panel that is not drawn is
/// not focusable either, which is the same rule the cockpit's hidden
/// widgets follow one level down.
pub fn channelX(w: usize, strip_w: usize) ?usize {
    // three columns of gutter: the seam (s61) stands in the MIDDLE one,
    // with clear air on both sides — a rule touching the strip reads as
    // the strip's border instead of as the boundary between two panels
    const a_end = PANEL_A + STRIP_X + strip_w + 3;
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
    const shared = if (room > CH_W + 3) room - CH_W - 3 else room;
    return @min(want, @max(shared, 0));
}

/// The cells the strip needs from rig column `off` on: one per column,
/// and one more for the gap before the first SID column when the SID
/// half is in that range.
fn stripCells(st: *const hud.State, off: usize) usize {
    var cells: usize = 0;
    var gapped = false;
    var col = off;
    while (col < st.rig.colCount()) : (col += 1) {
        const chan = st.rig.colChan(col) orelse continue;
        if (st.isSidChan(chan) and !gapped) {
            gapped = true;
            cells += 1;
        }
        cells += 1;
    }
    return cells;
}

/// THE STRIP'S SCROLL (s169): the first column it may start at with its
/// last column still on screen — 0 when the whole rig fits.
pub fn stripMaxOff(st: *const hud.State, w: usize) usize {
    const sw = stripWidth(st, w);
    if (sw == 0) return 0;
    var off: usize = 0;
    while (off < st.rig.colCount() and stripCells(st, off) > sw) off += 1;
    return off;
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
        .n_chips = st.rig.activeCount(),
        .has_channels = channelX(cols, strip) != null,
        .can_grow = m.ordersCanGrow(),
        .next_unused = firstUnusedPattern(m),
        .from_here = st.key(.play_resume),
        .next_empty = firstEmptyPattern(m),
        .max_pattern = @intCast(@min(m.patterns.len -| 1, ordedit.MAX_PATTERN)),
        .strip_max_off = stripMaxOff(st, cols),
        .strip_cols = st.rig.colCount(),
    };
}

/// The lowest pattern the order list does not place anywhere — what
/// SHIFT+N reaches for before it makes a new one, and what the summary
/// line's "unused" count is counting. null = every pattern is in the
/// song.
pub fn firstUnusedPattern(m: *const itf.Module) ?u8 {
    return firstUnplaced(m, false);
}

/// ... and the lowest one that is EMPTY as well, where DUPLICATE AS NEW puts
/// its copy. A pattern nothing plays can still hold notes (the save report
/// lists those), and a copy must never land on them.
pub fn firstEmptyPattern(m: *const itf.Module) ?u8 {
    return firstUnplaced(m, true);
}

fn firstUnplaced(m: *const itf.Module, empty: bool) ?u8 {
    var used: [256]bool = @splat(false);
    for (m.orders) |o| {
        if (o <= ordedit.MAX_PATTERN and o < m.patterns.len) used[o] = true;
    }
    for (m.patterns[0..@min(m.patterns.len, 254)], 0..) |*pat, p| {
        if (!used[p] and (!empty or pat.isBlank())) return @intCast(p);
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
/// and 41 minutes is what the battery has always said that file is
/// (internal_docs/BATTERY.md; tools/it-ab.sh skips it for exactly this length).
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
    /// The position the song stops on — the `---`, or the end of the
    /// list. Everything at or after it is not in the song. An entry
    /// OUTSIDE the pattern span does not stop it: it is skipped like
    /// `+++` (C5a, and the player reads it the same way).
    ends: usize = 0,
    /// The clock CHANGED en route, so naming one is a lie.
    varies: bool = false,
};

const FX_A: u8 = 1; // Axx — set speed
const FX_C: u8 = 3; // Cxx — break to the next pattern
const FX_T: u8 = 20; // Txx — set tempo (>= $20; slides are not followed)

/// `sd_mask` is the SID columns' bit set, and skipping them is not an
/// optimization — an SD cell's `fx` is a SID-WIZARD byte, not an IT
/// effect (the SW-in-IT dialect), so `fx == 1` there is SW slide-up and
/// not `Axx`. Reading one as a speed change made co3-demo's order list
/// claim 0:04 per pattern instead of 0:07.
pub fn timelineOf(m: *const itf.Module, sd_mask: u64) Timeline {
    var tl = Timeline{};
    var speed: f32 = @floatFromInt(@max(m.speed, 1));
    var tempo: f32 = @floatFromInt(@max(m.tempo, 32));
    tl.ends = m.orders.len;
    const span = m.patternSpan();
    var clock: f32 = 0;
    for (m.orders, 0..) |o, i| {
        if (i < tl.start.len) tl.start[i] = clock;
        // the END mark stops the song — the player's own reading of it
        if (o == ordedit.END) {
            tl.ends = i;
            break;
        }
        if (o >= ordedit.SKIP) continue; // +++ costs no time
        // ... and an entry outside the pattern span IS a `+++` (C5a):
        // it names a pattern the file does not have, so it costs no
        // time either. The old test asked `>= m.patterns.len`, which
        // the slot law makes unreachable, so this clock used to spend a
        // whole empty pattern on every such entry — the same 30.65 s
        // the render spent on `green azid.it`.
        if (o >= span) continue;
        const pat = &m.patterns[o];
        var row: usize = 0;
        while (row < pat.rows) : (row += 1) {
            var brk = false;
            var chan: usize = 0;
            while (chan < itf.MAX_CHANNELS) : (chan += 1) {
                if ((sd_mask >> @intCast(chan)) & 1 != 0) continue; // a SID column speaks SW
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

/// How dense column `chan` is in pattern `o`, in 0..1 — NOTES, not
/// cells, because an FX-only column is not what "this is playing here"
/// means. A quarter of the rows carrying a note already reads as full:
/// past that the difference is between busy and busier, and the low end
/// is where the strip earns its place.
pub const DENSITY_FULL: f32 = 0.25;

pub fn density(m: *const itf.Module, o: u8, chan: usize) f32 {
    if (o >= m.patterns.len) return 0;
    const pat = &m.patterns[o];
    if (pat.rows == 0) return 0;
    var n: usize = 0;
    var row: usize = 0;
    while (row < pat.rows) : (row += 1) {
        if (pat.at(row, chan).note != 0) n += 1;
    }
    if (n == 0) return 0;
    const q = @as(f32, @floatFromInt(n)) /
        (@as(f32, @floatFromInt(pat.rows)) * DENSITY_FULL);
    return @min(q, 1.0);
}

/// The first order position the window shows. Shared by the text pass
/// and the PIXEL pass, because the strip has to line up with the rows it
/// belongs to and two copies of a scroll calculation is one too many.
pub fn firstVisible(sel: usize, total: usize, visible: usize) usize {
    if (total <= visible or sel <= visible / 2) return 0;
    return @min(sel - visible / 2, total - visible);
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
        c.putStr(3, TOP, "(no IT song loaded)", theme.text_dim, theme.bg);
        if (st.swm != null)
            c.putStr(3, TOP + 2, "TAB for the SID song's order lists", theme.text_dim, theme.bg);
        footer(c, st, null);
        return;
    };

    const strip_w = stripWidth(st, w);
    const bx = channelX(w, strip_w);
    const visible = listHeight(h);
    const tl = timelineOf(m, st.sid_mask);

    drawOrders(c, st, m, &tl, strip_w, visible, &buf);
    if (bx) |x| {
        // THE SEAM (s61): the two panels sat side by side with nothing
        // between them, so the right one read as loose text beside the
        // list rather than as a panel of its own. A hairline from the
        // header row down, fading as it goes — the project page's
        // chapter rule, stood up.
        widgets.panelRule(c, x -| 2, TOP - 1, visible + 1);
        drawChannels(c, st, m, x, visible, &buf);
    }

    // ---- the two lines that explain the screen -------------------------
    const ctx = ctxFor(st, m, w);
    var hbuf: [192]u8 = undefined;
    // sized for the room it actually has: the line starts at column 3,
    // so handing it the full width cut its last words off the edge
    widgets.putJoined(c, 3, h - 3, ordedit.hint(st.song, ctx, w -| 4, &hbuf), theme.text_dim);
    drawSummary(c, m, &tl, h - 2, &buf);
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
    c.putStr(x0 + ORD_X, TOP - 1, "ORD", theme.chan_hdr, theme.bg);
    c.putStr(x0 + PAT_X, TOP - 1, "PAT", theme.chan_hdr, theme.bg);
    c.putStr(x0 + LEN_X, TOP - 1, "LEN", theme.chan_hdr, theme.bg);
    c.putStr(x0 + TIME_X, TOP - 1, "TIME", theme.chan_hdr, theme.bg);
    if (strip_w > 0) drawStripRuler(c, st, x0 + STRIP_X, TOP - 1, strip_w);

    const total = m.orders.len;
    const first = firstVisible(st.song.order, total, visible);
    const span = m.patternSpan(); // once per draw, not once per row

    var i: usize = 0;
    while (i < visible) : (i += 1) {
        const idx = first + i;
        if (idx >= total) break;
        const y = TOP + i;
        const o = m.orders[idx];
        const on_cursor = idx == st.song.order;
        const focused = on_cursor and st.song.panel == .orders and !st.song.on_ruler;
        const on_playhead = st.playing and idx == st.play_order;
        const rbg = if (on_cursor)
            theme.cursor_row_bg
        else if (on_playhead)
            theme.playhead_bg
        else
            theme.bg;
        // the row wash STOPS at the strip: those cells stay transparent
        // so the pixel layer shows through (a space is opaque, and an
        // opaque space is a hole punched in the map)
        if (on_cursor or on_playhead)
            c.putRepeat(x0, y, STRIP_X - 1, ' ', theme.text, rbg);
        if (on_playhead) c.put(x0 - 1, y, '>', theme.accent_hot, theme.bg);

        // ORD — hex, like everything numbered on this screen (s48)
        const num = std.fmt.bufPrint(buf, "{X:0>2}", .{idx}) catch "";
        c.putStr(x0 + ORD_X, y, num, if (on_cursor) theme.rownum_beat else theme.rownum, rbg);

        // PAT — the cell the cursor edits
        var ob: [4]u8 = undefined;
        const txt = ordedit.orderText(o, &ob);
        // NAMES NOTHING (C5a): a number at or past the song's pattern
        // span. It is not an error and it does not end the song — the
        // transport skips it like a `+++` — but it is worth SEEING,
        // because nothing else on the screen says the position is
        // silent. The test used to ask `>= m.patterns.len`, which the
        // slot law makes unreachable for any byte a u8 can hold, and
        // the colour it guarded had never once been drawn.
        const bad = o <= ordedit.MAX_PATTERN and o >= span;
        const pbg = if (focused)
            theme.focus_bg
        else
            rbg;
        if (focused) c.putRepeat(x0 + PAT_X, y, 3, ' ', theme.text, pbg);
        const pfg = if (focused)
            theme.focus_fg
        else if (bad)
            theme.accent_pink // names a pattern the song does not have
        else if (o > ordedit.MAX_PATTERN)
            theme.text_dim
        else if (isRepeat(m.orders, idx))
            theme.text_dim // a section coming round again
        else
            theme.text_bright;
        c.putStr(x0 + PAT_X, y, txt, pfg, pbg);

        if (o > ordedit.MAX_PATTERN or bad) {
            // a mark has no length and no time of its own — and nor
            // does a position that names nothing, which is the same
            // thing spelled in decimal (C5a)
            c.putStr(x0 + LEN_X, y, "  -", theme.dots, rbg);
            c.putStr(x0 + TIME_X, y, "   - ", theme.dots, rbg);
            continue;
        }

        // past where the song stops, nothing has a time — it never plays
        const ended = idx >= tl.ends;
        const rows = patRows(m, o);
        const len = std.fmt.bufPrint(buf, "{X:0>2}", .{rows}) catch "";
        c.putStr(x0 + LEN_X, y, len, theme.text_dim, rbg);
        var tb: [8]u8 = undefined;
        c.putStr(
            x0 + TIME_X,
            y,
            if (ended) "  -  " else timeText(tl.start[@min(idx, tl.start.len - 1)], &tb),
            if (ended) theme.dots else theme.text_dim,
            rbg,
        );

        // the strip itself is PIXELS (drawPixels below) — nothing is
        // written into these cells at all
    }

    if (total > visible)
        widgets.scrollbar(c, x0 + STRIP_X + strip_w, TOP, visible, total, visible, first);
}

/// The strip's header: each column's own last digit, PCM then SID —
/// the tracker convention, and the only thing that fits over one cell.
fn drawStripRuler(c: *TextCanvas, st: *const hud.State, x: usize, y: usize, w: usize) void {
    var drawn: usize = 0;
    // s169: the strip scrolls — it starts at the cursor's column, and
    // the ruler wears the focus look while the keys are on it
    const off = @min(st.song.strip_off, st.rig.colCount());
    var col: usize = off;
    const n = st.rig.colCount();
    var gapped = false;
    const on = st.song.on_ruler;
    if (on) c.putRepeat(x, y, w, ' ', theme.focus_fg, theme.focus_bg);
    const rbg = if (on) theme.focus_bg else theme.bg;
    while (col < n and drawn < w) : (col += 1) {
        const chan = st.rig.colChan(col) orelse continue;
        const sid = st.isSidChan(chan);
        if (sid and !gapped) { // one space between the two halves
            gapped = true;
            drawn += 1;
            if (drawn >= w) break;
        }
        const d: u8 = '0' + @as(u8, @intCast((col + 1) % 10));
        c.put(x + drawn, y, d, if (on) theme.focus_fg else if (sid) theme.sid_hdr else theme.chan_hdr, rbg);
        drawn += 1;
    }
    // NO SILENT CAPS: a wide rig past the strip's room says so, rather
    // than letting the map read as "that is all of them" — on both
    // sides once it scrolls
    const mark = if (on) theme.focus_fg else theme.accent_hot;
    if (col < n and w > 0)
        c.put(x + w - 1, y, '\u{00bb}', mark, rbg); // »
    if (off > 0 and w > 0)
        c.put(x, y, '\u{00ab}', mark, rbg); // «
}

/// THE DENSITY STRIP, in the PIXEL layer (m64, session 24).
///
/// Four ANSI shades were four steps; this is a gradient, and a colour
/// can say PCM-or-SID at the same time as it says how much. Each cell is
/// a HALF BLOCK — the lower pixel carries the value, the upper one keeps
/// the empty-lane colour — so the map reads as a lane of small blocks,
/// one per order position, instead of a solid column you count rows
/// down. Busy sections bloom into the glow buffer; quiet ones do not.
///
/// The text pass leaves these cells transparent, which is the whole
/// contract between the two: `TextCanvas` cells with `ch == 0` let the
/// pixels through, and a SPACE is opaque.
pub fn drawPixels(f: *movy.Frame, st: *const hud.State) void {
    if (st.page() != .song) return;
    const m = st.module orelse return;
    const w: usize = @intCast(f.w);
    const rows: usize = @intCast(@divTrunc(f.h, 2));
    const strip_w = stripWidth(st, w);
    if (strip_w == 0 or rows <= TOP + BOTTOM) return;

    const visible = listHeight(rows);
    const total = m.orders.len;
    const first = firstVisible(st.song.order, total, visible);
    const x0: i32 = @intCast(PANEL_A + STRIP_X);

    var i: usize = 0;
    while (i < visible) : (i += 1) {
        const idx = first + i;
        if (idx >= total) break;
        const y: i32 = @intCast((TOP + i) * 2);
        const o = m.orders[idx];
        const playable = o <= ordedit.MAX_PATTERN and o < m.patterns.len;

        var drawn: usize = 0;
        var col: usize = @min(st.song.strip_off, st.rig.colCount()); // s169: scrolled
        const n = st.rig.colCount();
        var gapped = false;
        while (col < n and drawn < strip_w) : (col += 1) {
            const chan = st.rig.colChan(col) orelse continue;
            const sid = st.isSidChan(chan);
            if (sid and !gapped) { // one empty cell between the halves
                gapped = true;
                drawn += 1;
                if (drawn >= strip_w) break;
            }
            const px = x0 + @as(i32, @intCast(drawn));
            drawn += 1;
            // the LANE is always drawn, so a mark or a silent column
            // still reads as part of the map rather than as a hole
            f.px(px, y, theme.STRIP_SLOT);
            if (!playable) {
                f.px(px, y + 1, theme.STRIP_SLOT);
                continue;
            }
            const q = density(m, o, chan);
            const cv = theme.stripRamp(q, sid);
            f.px(px, y + 1, cv);
            f.px(px, y, theme.mixV3(theme.STRIP_SLOT, cv, theme.strip_top));
            if (q > 0) f.gpx(px, y + 1, cv.scale(theme.strip_glow * q));
        }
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
    c.putStr(x, TOP - 1, "CH", theme.chan_hdr, theme.bg);
    c.putStr(x + CH_VOL, TOP - 1, "VOL", theme.chan_hdr, theme.bg);
    c.putStr(x + CH_PAN, TOP - 1, "PAN", theme.chan_hdr, theme.bg);
    c.putStr(x + CH_ROOM, TOP - 1, "STEREO", theme.chan_hdr, theme.bg);

    const n_pcm: usize = st.rig.it_channels;
    const r = chanRows(st, visible);
    const chips = r.chips;
    const first = r.first;
    const pcm_drawn = r.pcm_drawn;

    var lbuf: [5]u8 = undefined;
    var i: usize = 0;
    while (i < r.pcm_room) : (i += 1) {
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
        // the number's INK is the level: a pulled-down channel recedes,
        // a full one stands up, and a column of them reads as a mix
        // without a single bar being drawn
        const vfg = if (muted) theme.text_dim else theme.mix(
            theme.dots,
            theme.text_bright,
            @as(f32, @floatFromInt(vol)) / @as(f32, @floatFromInt(ordedit.VOL_MAX)),
        );
        cell(c, x + CH_VOL, y, 3, std.fmt.bufPrint(buf, "{d: >3}", .{vol}) catch "",
            on_cursor and st.song.field == .vol, vfg, rbg);

        var pb: [5]u8 = undefined;
        cell(c, x + CH_PAN, y, 4, ordedit.panText(m.chan_pan[chan], &pb),
            on_cursor and st.song.field == .pan, base, rbg);

        drawRoom(c, x + CH_ROOM, y, m.chan_pan[chan], muted, rbg, theme.accent);

        if (muted) {
            cell(c, x + CH_MUTE, y, 4, "MUTE",
                on_cursor and st.song.field == .mute, theme.mute_red, rbg);
        } else {
            // an idle mute cell draws NOTHING: four spaces are four
            // opaque cells, and an opaque cell is a black hole punched
            // in the page's backdrop (the same rule the order list's
            // row wash follows around the density strip)
            cell(c, x + CH_MUTE, y, 4, if (on_cursor and st.song.field == .mute) " on " else "",
                on_cursor and st.song.field == .mute, theme.dots, rbg);
        }
    }

    if (chips == 0) return;
    // THE SID HALF's own rows, under a labelled rule rather than the row
    // of dots that used to sit there (m64, s61) — the table has two
    // kinds of row in it, and a chapter line says so where a dotted
    // fence only said "something changes here"
    const cy = TOP + pcm_drawn;
    widgets.sectionRule(c, x, cy, CH_W - 1, " SID ");
    var ci: usize = 0;
    var drawn: usize = 0;
    while (ci < st.rig.chips.len and drawn < chips) : (ci += 1) {
        const chip = st.rig.chips[ci];
        if (chip.model == null) continue;
        const y = cy + 1 + drawn;
        const row = n_pcm + drawn; // the cursor's own index for this row
        drawn += 1;
        if (y >= TOP + visible) break;
        const on_cursor = st.song.panel == .channels and row == st.song.col;
        const rbg = if (on_cursor) theme.cursor_row_bg else theme.bg;
        if (on_cursor) c.putRepeat(x, y, CH_W - 1, ' ', theme.text, rbg);
        const name = std.fmt.bufPrint(buf, "SID {d}", .{ci + 1}) catch "";
        c.putStr(x, y, name, theme.sid_hdr, rbg);
        // a chip has no per-voice volume and no mute of its own —
        // `chan_vol`/`chan_pan` mean nothing to a SID voice — so those
        // two columns say so plainly instead of offering a switch that
        // would lie. Its PLACE is DUET's, and editable right here (s61).
        c.putStr(x + CH_VOL, y, " --", theme.dots, rbg);
        var pbuf: [5]u8 = undefined;
        cell(c, x + CH_PAN, y, 4, chipPan(chip.pan, &pbuf),
            on_cursor and st.song.field == .pan, theme.text, rbg);
        drawRoom(c, x + CH_ROOM, y, chipPanByte(chip.pan), false, rbg, theme.sid_hdr);
        // nothing in the MUTE column: the row is editable now, so the
        // `rig` tag that used to sit there has nothing left to warn about
    }
    // ... and the one thing these rows still cannot do, in words a
    // first-time reader owns (m64, s61: "our users are not familiar with
    // 'the rig' and 'the room'")
    const ny = cy + 1 + drawn;
    if (ny < TOP + visible)
        widgets.putJoined(c, x, ny, "chip type (6581/8580) is on the PROJECT page", theme.text_dim);
}

/// A focusable value cell: the focus look under the cursor (XXVIII A1 —
/// steady, like every field outside the grid).
fn cell(
    c: *TextCanvas,
    x: usize,
    y: usize,
    w: usize,
    s: []const u8,
    focused: bool,
    fg: theme.Rgb,
    bg: theme.Rgb,
) void {
    const cbg = if (focused)
        theme.focus_bg
    else
        bg;
    if (focused) c.putRepeat(x, y, w, ' ', theme.text, cbg);
    c.putStr(x, y, s, if (focused) theme.focus_fg else fg, cbg);
}

/// THE ROOM: where this column sits in the stereo field, drawn rather
/// than numbered — the PAN number one column left says the same thing
/// exactly, and this says it at a glance down the table.
///
/// A RAIL WITH A CENTRE TICK, and one marker on it (s61). What was here
/// before was a field of dots with a 1-3 cell block on it whose WIDTH
/// carried the volume — two facts in one widget, and on a fresh duet
/// sixteen channels drew sixteen identical `···███···`. A mark means
/// nothing without the line it is a mark ON: the rail gives the eye the
/// span, the tick gives it centre, and the level moved to its own bar.
/// The marker wears the row's identity — ice for a PCM channel, ember
/// for a chip — so the column also says WHAT is standing where.
fn drawRoom(
    c: *TextCanvas,
    x: usize,
    y: usize,
    raw_pan: u8,
    muted: bool,
    bg: theme.Rgb,
    ink: theme.Rgb,
) void {
    const pan = raw_pan & 0x7F;
    c.putRepeat(x, y, ROOM_W, 0x2500, theme.dots, bg); // ─
    c.put(x + ROOM_W / 2, y, 0x253C, theme.phrase_len, bg); // ┼ centre
    if (pan == ordedit.PAN_SURROUND) { // surround is everywhere at once
        c.putRepeat(x, y, ROOM_W, 0x2550, theme.pink_dim, bg); // ═
        return;
    }
    const p = @min(pan, ordedit.PAN_MAX);
    const at = (ROOM_W - 1) * @as(usize, p) / ordedit.PAN_MAX;
    // a MUTED channel keeps its place, dimmed: where it sits is still
    // true, and it is what you are about to un-mute into
    c.put(x + at, y, 0x2588, if (muted) theme.text_dim else ink, bg); // █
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
///
/// M27 sharpened both numbers. "patterns" is the CONTENT count, never
/// the 254-slot address space (which is the same for every song and
/// therefore says nothing), and "unused" counts only patterns that HOLD
/// something and no order position names — the empty ones are not
/// forgotten, they were never written.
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
    const n_pat = m.patternCount();
    var unused: usize = 0;
    for (0..n_pat) |p| {
        if (!used[p] and !m.patterns[p].isBlank()) unused += 1;
    }
    var tb: [8]u8 = undefined;
    // the starting clock is worth naming only while it IS the clock: a
    // song that runs Axx/Txx has no single one, and saying "at 6/125"
    // there would be the lie the whole timeline exists to stop telling
    const s = if (tl.varies)
        (std.fmt.bufPrint(buf, "{d} orders" ++ widgets.DOT ++ "{d} patterns" ++ widgets.DOT ++
            "{d} unused" ++ widgets.DOT ++ "total {s}  (Axx/Txx followed)", .{
            m.orders.len, n_pat, unused, timeText(tl.total, &tb),
        }) catch "")
    else
        (std.fmt.bufPrint(buf, "{d} orders" ++ widgets.DOT ++ "{d} patterns" ++ widgets.DOT ++
            "{d} unused" ++ widgets.DOT ++ "total {s} at {d}/{d}", .{
            m.orders.len, n_pat, unused, timeText(tl.total, &tb),
            m.speed,      m.tempo,
        }) catch "");
    widgets.putJoined(c, 3, y, s, theme.text_dim);
}

fn footer(c: *TextCanvas, st: *const hud.State, ctx: ?ordedit.Ctx) void {
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    c.putStr(1, c.h - 1, st.keyHint(), theme.text, theme.header_bg);
    const tw = hud.drawTimeChip(c, st);
    const tag: []const u8 = if (ctx) |x|
        (if (x.has_channels)
            // the \u{25b8} line under the list already ends with "F7 plays
            // from here", so this one names the crossing and stops
            "LEFT/RIGHT to the channels"
        else
            "widen the window for the channel table")
    else
        "the order list";
    hud.drawCommandsTag(c, tag, 1 + st.keyHint().len, tw);
}

// ------------------------------------------------------------------ tests

const t = std.testing;

test "density: notes per row, saturating at a quarter of them" {
    const m = try itf.Module.createSeeded(t.allocator, "d");
    defer m.deinit();
    const pat = &m.patterns[0]; // 64 rows
    try t.expectEqual(@as(f32, 0), density(m, 0, 0));

    // 4 notes in 64 rows = a quarter of DENSITY_FULL
    for ([_]usize{ 0, 8, 16, 24 }) |r|
        pat.cells[r * itf.MAX_CHANNELS] = .{ .note = 61 };
    try t.expectApproxEqAbs(@as(f32, 0.25), density(m, 0, 0), 0.001);

    // a note on every row saturates rather than running off the ramp
    for (0..64) |r| pat.cells[r * itf.MAX_CHANNELS + 1] = .{ .note = 61 };
    try t.expectEqual(@as(f32, 1.0), density(m, 0, 1));

    // FX with no note is not "playing here"
    pat.cells[3 * itf.MAX_CHANNELS + 2] = .{ .fx = 1, .fxparam = 6 };
    try t.expectEqual(@as(f32, 0), density(m, 0, 2));
    // ... and a pattern that is not there is not a crash
    try t.expectEqual(@as(f32, 0), density(m, 99, 0));
}

test "the strip ramp: dark lane at zero, hotter with density, PCM != SID" {
    try t.expectEqual(theme.STRIP_SLOT, theme.stripRamp(0, false));
    try t.expectEqual(theme.STRIP_SLOT, theme.stripRamp(0, true));
    const dim = theme.stripRamp(0.1, false);
    const hot = theme.stripRamp(1.0, false);
    try t.expect(hot.b > dim.b and hot.g > dim.g); // it brightens
    try t.expectEqual(theme.STRIP_PCM_HI, hot);
    // the two halves stay tellable apart at every level: SID is warm
    // (red over blue), PCM cold (blue over red)
    for ([_]f32{ 0.15, 0.5, 1.0 }) |q| {
        const pcm = theme.stripRamp(q, false);
        const sid = theme.stripRamp(q, true);
        try t.expect(pcm.b > pcm.r);
        try t.expect(sid.r > sid.b);
    }
}

// THE BUG THE STRIP FOUND (session 24): an SD cell's `fx` is a
// SID-WIZARD byte, not an IT effect, so reading `fx == 1` there as Axx
// set the song's speed from a SW slide-up parameter — co3-demo's order
// list claimed 0:04 a pattern instead of 0:07.
test "timeline: SID columns speak SW, so their fx is not Axx" {
    const m = try itf.Module.createSeeded(t.allocator, "tl");
    defer m.deinit();
    m.speed = 6;
    m.tempo = 125;
    try m.initOrders(&[_]u8{ 0, 0xFF });
    const rows: f32 = 64;
    const want = rows * 6.0 * 2.5 / 125.0; // 7.68 s

    const plain = timelineOf(m, 0);
    try t.expectApproxEqAbs(want, plain.total, 0.001);
    try t.expect(!plain.varies);

    // an SW big-FX $01 with value $30 sits on channel 52 (the SD home)
    m.patterns[0].cells[52] = .{ .note = 49, .fx = 1, .fxparam = 0x30 };
    const sd_mask: u64 = @as(u64, 1) << 52;
    const masked = timelineOf(m, sd_mask);
    try t.expectApproxEqAbs(want, masked.total, 0.001); // untouched
    try t.expect(!masked.varies);
    // ... and without the mask it IS read as Axx — speed 6 becomes
    // "speed $30", eight times slower, which is the bug
    try t.expect(timelineOf(m, 0).total > want * 7);

    // a real Axx on an IT column still counts
    m.patterns[0].cells[0] = .{ .fx = 1, .fxparam = 3 };
    const halved = timelineOf(m, sd_mask);
    try t.expectApproxEqAbs(want / 2.0, halved.total, 0.001);
    try t.expect(halved.varies); // so the summary stops naming one clock
}

test "timeline: the END mark stops the clock, +++ costs nothing" {
    const m = try itf.Module.createSeeded(t.allocator, "tl2");
    defer m.deinit();
    m.speed = 6;
    m.tempo = 125;
    try m.materializePattern(1);
    try m.initOrders(&[_]u8{ 0, 0xFE, 1, 0xFF, 0 });
    const one = 64.0 * 6.0 * 2.5 / 125.0;
    const tl = timelineOf(m, 0);
    try t.expectEqual(@as(usize, 3), tl.ends); // the '---'
    try t.expectApproxEqAbs(@as(f32, 0), tl.start[0], 0.001);
    try t.expectApproxEqAbs(one, tl.start[1], 0.001); // +++ takes no time...
    try t.expectApproxEqAbs(one, tl.start[2], 0.001); // ... so 1 and 2 agree
    try t.expectApproxEqAbs(one * 2, tl.total, 0.001); // the order past --- is not in the song
}

test "the strip window follows the cursor and clamps at both ends" {
    try t.expectEqual(@as(usize, 0), firstVisible(0, 100, 10));
    try t.expectEqual(@as(usize, 0), firstVisible(5, 100, 10));
    try t.expectEqual(@as(usize, 15), firstVisible(20, 100, 10)); // centred
    try t.expectEqual(@as(usize, 90), firstVisible(99, 100, 10)); // pinned
    try t.expectEqual(@as(usize, 0), firstVisible(3, 4, 10)); // it all fits
}
